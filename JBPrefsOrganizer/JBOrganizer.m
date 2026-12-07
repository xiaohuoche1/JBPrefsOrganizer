#import "JBOrganizer.h"
#import "JBCommon.h"
#import "JBOPrefsPrivate.h"
#import <objc/runtime.h>

static NSMutableArray *_jbTweaks = nil;
static NSMutableArray *_jbApps = nil;
static NSMutableArray *_jbSystem = nil;
static BOOL _jbOrganizing = NO;


// PSSpecifier 在部分系统版本上没有 isGroupSpecifier，直接发消息会 unrecognized selector 崩掉设置 App。
// 这里按「方法存在才调用 → cell 是否为 PSGroupCell → isGroup 属性」三级兜底，全部用运行时 C API，不做盲发消息。
static BOOL JBOIsGroupSpecifier(id spec) {
	if (!spec) return NO;
	SEL sel = NSSelectorFromString(@"isGroupSpecifier");
	Method m = class_getInstanceMethod(object_getClass(spec), sel);
	if (m) {
		BOOL (*imp)(id, SEL) = (BOOL (*)(id, SEL))method_getImplementation(m);
		return imp(spec, sel);
	}
	id cell = [spec propertyForKey:@"cell"];
	Class groupCell = objc_getClass("PSGroupCell");
	if (cell && object_isClass(cell) && (Class)cell == groupCell) return YES;
	id isGroup = [spec propertyForKey:@"isGroup"];
	if ([isGroup respondsToSelector:@selector(boolValue)]) return [isGroup boolValue];
	return NO;
}

@implementation JBOrganizer

#pragma mark - 分类判定

// 从 PSSpecifier 反查它所属的 bundle 路径：
//   插件   <jbroot>/Library/PreferenceBundles/xxx.bundle
//   系统   /System/Library/PreferenceBundles/xxx.bundle
//   应用   /private/var/containers/Bundle/Application/.../XXX.app
+ (NSString *)categoryForSpecifier:(PSSpecifier *)spec {
	if (!spec || JBOIsGroupSpecifier(spec)) return nil;

	NSString *path = nil;

	id detail = [spec propertyForKey:@"detail"];
	if (detail && object_isClass(detail)) {
		// detail 是 Class（PSLinkCell 靠它 push 下一级设置页）
		path = [NSBundle bundleForClass:(Class)detail].bundlePath;
	}

	// 少数插件入口只挂 PSBundleController，没有 detail
	if (!path.length) {
		id bundle = [spec propertyForKey:@"bundle"];
		if ([bundle respondsToSelector:@selector(bundle)]) {
			id inner = [bundle performSelector:@selector(bundle)];
			if ([inner respondsToSelector:@selector(bundlePath)]) path = [inner bundlePath];
		}
	}

	if (!path.length) {
		id p = [spec propertyForKey:@"bundlePath"];
		if ([p isKindOfClass:[NSString class]]) path = p;
	}
	if (!path.length) {
		id p = [spec propertyForKey:@"path"];
		if ([p isKindOfClass:[NSString class]]) path = p;
	}
	if (![path isKindOfClass:[NSString class]] || !path.length) return nil;

	// 先判插件：rootless 的 /var/jb/Library/... 同样会命中
	if ([path rangeOfString:@"/Library/PreferenceBundles/"].location != NSNotFound) {
		if ([path rangeOfString:@"/System/Library/"].location != NSNotFound) return nil;
		return JBOCategoryTweak;
	}
	if ([path rangeOfString:@"/System/Library/"].location != NSNotFound) {
		return JBOCategorySystem;
	}
	if ([path rangeOfString:@"/Containers/"].location != NSNotFound) {
		return JBOCategoryApp;
	}
	if ([path rangeOfString:@"/Applications/"].location != NSNotFound) {
		return JBOCategoryApp;
	}
	return nil;
}

+ (BOOL)shouldGroupCategory:(NSString *)category {
	if ([category isEqualToString:JBOCategoryTweak])  return JBOBool(@"JBOGroupTweaks", YES);
	if ([category isEqualToString:JBOCategoryApp])    return JBOBool(@"JBOGroupApps", YES);
	if ([category isEqualToString:JBOCategorySystem]) return JBOBool(@"JBOGroupSystem", NO);
	return NO;
}

#pragma mark - 图标

+ (UIImage *)iconNamed:(NSString *)name {
	static NSMutableDictionary *cache = nil;
	if (!cache) cache = [NSMutableDictionary dictionary];
	UIImage *img = cache[name];
	if (img) return img;

	NSString *bundlePath = JBOJBRootPath(@"Library/PreferenceBundles/JBPrefsOrganizerPrefs.bundle");
	NSString *path = [bundlePath stringByAppendingPathComponent:name];
	UIImage *raw = [UIImage imageWithContentsOfFile:path];
	if (raw.CGImage) img = [UIImage imageWithCGImage:raw.CGImage scale:3.0 orientation:raw.imageOrientation];
	if (img) cache[name] = img;
	return img;
}

#pragma mark - 主流程

+ (void)scheduleOrganize:(PSListController *)root {
	if (!root) return;
	// 设置 App 的第三方入口是异步补进来的，多打几枪保证吃到完整列表
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[JBOrganizer organizeRootController:root];
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.70 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[JBOrganizer organizeRootController:root];
	});
}

+ (BOOL)hasMarkerInSpecifiers:(NSArray *)specs {
	for (PSSpecifier *s in specs) {
		if ([s propertyForKey:@"jboMarker"]) return YES;
	}
	return NO;
}

+ (void)organizeRootController:(PSListController *)root {
	if (!root || _jbOrganizing) return;
	if (!JBOBool(@"JBOEnabled", YES)) return;

	NSArray *specs = nil;
	if ([root respondsToSelector:@selector(specifiers)]) specs = [root specifiers];
	if (![specs isKindOfClass:[NSArray class]] || !specs.count) return;
	if ([self hasMarkerInSpecifiers:specs]) return;   // 已经整理过

	_jbOrganizing = YES;
	@try {
		[self _organize:root specs:specs];
	} @catch (id e) {
		NSLog(@"[季伯归类] 整理中止：%@", e);
	}
	_jbOrganizing = NO;
}

+ (void)_organize:(PSListController *)root specs:(NSArray *)specs {
	NSMutableArray *tweaks = [NSMutableArray array];
	NSMutableArray *apps = [NSMutableArray array];
	NSMutableArray *system = [NSMutableArray array];
	NSMutableArray *kept = [NSMutableArray arrayWithCapacity:specs.count];

	for (PSSpecifier *s in specs) {
		NSString *category = [self categoryForSpecifier:s];
		if (category && [self shouldGroupCategory:category]) {
			if ([category isEqualToString:JBOCategoryTweak])       [tweaks addObject:s];
			else if ([category isEqualToString:JBOCategoryApp])    [apps addObject:s];
			else if ([category isEqualToString:JBOCategorySystem]) [system addObject:s];
		} else {
			[kept addObject:s];
		}
	}

	if (!tweaks.count && !apps.count && !system.count) return;

	_jbTweaks = tweaks;
	_jbApps = apps;
	_jbSystem = system;

	[self removeEmptyGroups:kept];

	// 组装「归类」入口：一个分组 + 最多三行
	NSMutableArray *entries = [NSMutableArray array];
	PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@""];
	[group setProperty:@"jbo-group" forKey:@"identifier"];
	[group setProperty:@YES forKey:@"jboMarker"];
	[entries addObject:group];

	BOOL showCount = JBOBool(@"JBOShowCount", YES);

	if (tweaks.count) {
		NSString *title = JBOString(@"JBOTweakTitle", @"插件");
		[entries addObject:[self linkSpecifier:JBOCategoryTweak
		                                 title:title
		                                 count:tweaks.count
		                              showCount:showCount
		                                 detail:[JBTweakListController class]
		                                   icon:@"JBOTweaks"]];
	}
	if (apps.count) {
		NSString *title = JBOString(@"JBOAppsTitle", @"应用");
		[entries addObject:[self linkSpecifier:JBOCategoryApp
		                                 title:title
		                                 count:apps.count
		                              showCount:showCount
		                                 detail:[JBAppListController class]
		                                   icon:@"JBOApps"]];
	}
	if (system.count) {
		NSString *title = JBOString(@"JBOSystemTitle", @"系统应用");
		[entries addObject:[self linkSpecifier:JBOCategorySystem
		                                 title:title
		                                 count:system.count
		                              showCount:showCount
		                                 detail:[JBSystemListController class]
		                                   icon:@"JBOSystem"]];
	}

	NSUInteger index = (JBOInt(@"JBOPosition", 0) == 0) ? [self topInsertIndex:kept] : kept.count;
	NSIndexSet *set = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(index, entries.count)];
	[kept insertObjects:entries atIndexes:set];

	if ([root respondsToSelector:@selector(setSpecifiers:)]) {
		[root setSpecifiers:kept];
	}

	NSLog(@"[季伯归类] 已归类：插件 %lu / 应用 %lu / 系统 %lu，插入位置 %lu",
	      (unsigned long)tweaks.count, (unsigned long)apps.count, (unsigned long)system.count, (unsigned long)index);
}

+ (PSSpecifier *)linkSpecifier:(NSString *)category
                          title:(NSString *)title
                          count:(NSUInteger)count
                     showCount:(BOOL)showCount
                        detail:(Class)detail
                          icon:(NSString *)iconName {
	NSString *label = showCount ? [NSString stringWithFormat:@"%@（%lu）", title, (unsigned long)count] : title;
	PSSpecifier *link = [PSSpecifier preferenceSpecifierNamed:label
	                                                    target:nil
	                                                       set:NULL
	                                                       get:NULL
	                                                    detail:detail
	                                                      cell:PSLinkCell
	                                                      edit:NULL];
	[link setProperty:@YES forKey:@"jboMarker"];
	[link setProperty:category forKey:@"jboCategory"];
	UIImage *icon = [self iconNamed:iconName];
	if (icon) [link setProperty:icon forKey:@"icon"];
	return link;
}

// 删掉「本来有行、被我们搬空」的分组头，避免留下空白灰条
+ (void)removeEmptyGroups:(NSMutableArray *)arr {
	NSUInteger i = 0;
	while (i < arr.count) {
		PSSpecifier *s = arr[i];
		if (!JBOIsGroupSpecifier(s)) { i++; continue; }

		NSUInteger j = i + 1;
		while (j < arr.count && !JBOIsGroupSpecifier(arr[j])) j++;
		if (j == i + 1) {   // 后面紧跟分组头或已到末尾 → 空组
			[arr removeObjectAtIndex:i];
			continue;
		}
		i = j;
	}
}

// 顶部插入点：Apple 账户分组之后；找不到就放在第二个分组之前
+ (NSUInteger)topInsertIndex:(NSArray *)arr {
	NSUInteger n = arr.count;
	for (NSUInteger i = 0; i < n; i++) {
		PSSpecifier *s = arr[i];
		id ident = [s propertyForKey:@"identifier"];
		if ([ident isKindOfClass:[NSString class]] &&
		    [ident rangeOfString:@"APPLE_ACCOUNT" options:NSCaseInsensitiveSearch].location != NSNotFound) {
			NSUInteger j = i + 1;
			while (j < n && !JBOIsGroupSpecifier(arr[j])) j++;
			return j;
		}
	}

	NSUInteger groups = 0;
	for (NSUInteger i = 0; i < n; i++) {
		if (JBOIsGroupSpecifier(arr[i])) {
			groups++;
			if (groups == 2) return i;   // 通用分组之后
		}
	}
	return 0;
}

+ (NSArray<PSSpecifier *> *)specifiersForCategory:(NSString *)category {
	if ([category isEqualToString:JBOCategoryTweak])  return _jbTweaks ?: @[];
	if ([category isEqualToString:JBOCategoryApp])    return _jbApps ?: @[];
	if ([category isEqualToString:JBOCategorySystem]) return _jbSystem ?: @[];
	return @[];
}

@end
