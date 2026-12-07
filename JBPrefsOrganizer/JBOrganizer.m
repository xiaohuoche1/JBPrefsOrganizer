#import "JBOrganizer.h"
#import "JBCommon.h"
#import "JBOPrefsPrivate.h"
#import <objc/runtime.h>

static NSMutableArray *_jbTweaks = nil;
static NSMutableArray *_jbApps = nil;
static NSMutableArray *_jbSystem = nil;
static BOOL _jbOrganizing = NO;
static NSUInteger _jboLastCount = 0;
static NSInteger _jboStablePolls = 0;
static NSTimeInterval _jboAbsorbUntil = 0;

static NSMutableArray *JBOBucket(NSString *category) {
	if ([category isEqualToString:JBOCategoryTweak])  return _jbTweaks;
	if ([category isEqualToString:JBOCategoryApp])    return _jbApps;
	if ([category isEqualToString:JBOCategorySystem]) return _jbSystem;
	return nil;
}

static void JBOAppendToBucket(NSString *category, NSArray *items) {
	if (!items.count) return;
	if ([category isEqualToString:JBOCategoryTweak]) {
		if (!_jbTweaks) _jbTweaks = [NSMutableArray array];
		[_jbTweaks addObjectsFromArray:items];
	} else if ([category isEqualToString:JBOCategoryApp]) {
		if (!_jbApps) _jbApps = [NSMutableArray array];
		[_jbApps addObjectsFromArray:items];
	} else if ([category isEqualToString:JBOCategorySystem]) {
		if (!_jbSystem) _jbSystem = [NSMutableArray array];
		[_jbSystem addObjectsFromArray:items];
	}
}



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
	} else if ([detail isKindOfClass:[NSString class]] && [detail length]) {
		Class cls = NSClassFromString(detail);
		if (cls) path = [NSBundle bundleForClass:cls].bundlePath;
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

	// 自己不进「插件」组，免得入口在组里自己指自己
	if ([path rangeOfString:@"JBPrefsOrganizerPrefs.bundle"].location != NSNotFound) return nil;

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

+ (NSString *)titleForCategory:(NSString *)category {
	if ([category isEqualToString:JBOCategoryTweak])  return JBOString(@"JBOTweakTitle", @"插件");
	if ([category isEqualToString:JBOCategoryApp])    return JBOString(@"JBOAppsTitle", @"应用");
	if ([category isEqualToString:JBOCategorySystem]) return JBOString(@"JBOSystemTitle", @"系统应用");
	return @"";
}

+ (NSString *)iconForCategory:(NSString *)category {
	if ([category isEqualToString:JBOCategoryTweak])  return @"JBOTweaks";
	if ([category isEqualToString:JBOCategoryApp])    return @"JBOApps";
	if ([category isEqualToString:JBOCategorySystem]) return @"JBOSystem";
	return nil;
}

// 第三方设置项是一批批异步补进来的。第一轮整理完后再进来的，继续收进缓存，
// 并同步入口行上的数量；原先没有入口的分类（例如插件第一轮一个都没抓到）这时补一行。
+ (BOOL)absorbLateSpecifiers:(PSListController *)root specs:(NSArray *)specs {
	NSMutableArray *lateTweaks = [NSMutableArray array];
	NSMutableArray *lateApps = [NSMutableArray array];
	NSMutableArray *lateSystem = [NSMutableArray array];

	for (PSSpecifier *s in specs) {
		if ([s propertyForKey:@"jboMarker"]) continue;
		NSString *category = [self categoryForSpecifier:s];
		if (!category || ![self shouldGroupCategory:category]) continue;
		NSMutableArray *bucket = JBOBucket(category);
		if (bucket && [bucket containsObject:s]) continue;
		if ([category isEqualToString:JBOCategoryTweak])       [lateTweaks addObject:s];
		else if ([category isEqualToString:JBOCategoryApp])    [lateApps addObject:s];
		else if ([category isEqualToString:JBOCategorySystem]) [lateSystem addObject:s];
	}

	if (!lateTweaks.count && !lateApps.count && !lateSystem.count) return NO;

	JBOAppendToBucket(JBOCategoryTweak, lateTweaks);
	JBOAppendToBucket(JBOCategoryApp, lateApps);
	JBOAppendToBucket(JBOCategorySystem, lateSystem);

	NSMutableArray *moved = [NSMutableArray array];
	[moved addObjectsFromArray:lateTweaks];
	[moved addObjectsFromArray:lateApps];
	[moved addObjectsFromArray:lateSystem];
	for (PSSpecifier *s in moved) {
		[root removeSpecifier:s animated:NO];
	}

	[self ensureCategoryLinks:root];
	NSLog(@"[季伯归类] 补收：插件 +%lu / 应用 +%lu / 系统 +%lu",
	      (unsigned long)lateTweaks.count, (unsigned long)lateApps.count, (unsigned long)lateSystem.count);
	return YES;
}

// 按当前缓存更新入口行数量；缺入口的分类补一行（插在归类分组头后面）
+ (void)ensureCategoryLinks:(PSListController *)root {
	NSArray *specs = [root specifiers];
	BOOL showCount = JBOBool(@"JBOShowCount", YES);
	NSMutableSet *present = [NSMutableSet set];
	NSMutableArray *changed = [NSMutableArray array];

	for (PSSpecifier *s in specs) {
		NSString *category = [s propertyForKey:@"jboCategory"];
		if (![category isKindOfClass:[NSString class]] || !category.length) continue;
		[present addObject:category];
		NSArray *bucket = JBOBucket(category);
		NSString *title = [self titleForCategory:category];
		NSString *label = showCount ? [NSString stringWithFormat:@"%@（%lu）", title, (unsigned long)bucket.count] : title;
		if (![label isEqualToString:s.name]) {
			[s setName:label];
			[changed addObject:s];
		}
	}

	NSUInteger groupIndex = NSNotFound;
	for (NSUInteger i = 0; i < specs.count; i++) {
		id flag = [specs[i] propertyForKey:@"jbo-group"];
		if (flag) { groupIndex = i; break; }
	}

	NSUInteger insertAt = (groupIndex == NSNotFound) ? NSNotFound : groupIndex + 1;
	NSArray *all = @[ JBOCategoryTweak, JBOCategoryApp, JBOCategorySystem ];
	for (NSString *category in all) {
		if ([present containsObject:category]) continue;
		NSMutableArray *bucket = JBOBucket(category);
		if (!bucket.count) continue;
		PSSpecifier *link = [self linkSpecifier:category
		                                 title:[self titleForCategory:category]
		                                 count:bucket.count
		                             showCount:showCount
		                                detail:([category isEqualToString:JBOCategoryTweak] ? [JBTweakListController class]
		                                      : [category isEqualToString:JBOCategoryApp] ? [JBAppListController class]
		                                      : [JBSystemListController class])
		                                  icon:[self iconForCategory:category]];
		if (insertAt == NSNotFound) {
			[root insertSpecifier:link atIndex:0 animated:NO];
			insertAt = 1;
		} else {
			[root insertSpecifier:link atIndex:insertAt animated:NO];
			insertAt++;
		}
	}

	if ([root respondsToSelector:@selector(reloadSpecifier:animated:)]) {
		for (PSSpecifier *s in changed) [root reloadSpecifier:s animated:NO];
	}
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
	[self scheduleOrganize:root attempt:0];
}

+ (void)scheduleOrganize:(PSListController *)root attempt:(NSInteger)attempt {
	if (!root) return;
	double delay = (attempt == 0) ? 0.2 : 0.5;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		BOOL settled = [JBOrganizer organizeRootController:root];
		if (!settled && attempt < 40) {
			[JBOrganizer scheduleOrganize:root attempt:attempt + 1];
		}
	});
}

+ (BOOL)hasMarkerInSpecifiers:(NSArray *)specs {
	for (PSSpecifier *s in specs) {
		if ([s propertyForKey:@"jboMarker"]) return YES;
	}
	return NO;
}

+ (BOOL)organizeRootController:(PSListController *)root {
	if (!root || _jbOrganizing) return YES;
	if (!JBOBool(@"JBOEnabled", YES)) return YES;

	NSArray *specs = nil;
	if ([root respondsToSelector:@selector(specifiers)]) specs = [root specifiers];
	if (![specs isKindOfClass:[NSArray class]] || !specs.count) return NO;   // 页面还没建好，过会儿再试
	if ([self hasMarkerInSpecifiers:specs]) {                             // 已经整理过：收掉后面补进来的入口
		BOOL added = NO;
		@try {
			added = [self absorbLateSpecifiers:root specs:specs];
		} @catch (id e) {
			NSLog(@"[季伯归类] 补收中止：%@", e);
		}
		// 第三方入口是分批进来的：首次整理后留一段吸收窗口，期间持续补收
		BOOL windowOpen = (CFAbsoluteTimeGetCurrent() < _jboAbsorbUntil);
		return (added || windowOpen) ? NO : YES;
	}

	// 第三方入口是一批批补进来的：数量连续两次不变才认为加载稳定，避免只归类了前几项
	if (specs.count != _jboLastCount) {
		_jboLastCount = specs.count;
		_jboStablePolls = 0;
		return NO;
	}
	_jboStablePolls++;
	if (_jboStablePolls < 2) return NO;
	_jboStablePolls = 0;

	_jbOrganizing = YES;
	BOOL settled = YES;
	@try {
		settled = [self _organize:root specs:specs];
	} @catch (id e) {
		NSLog(@"[季伯归类] 整理中止：%@", e);
	}
	_jbOrganizing = NO;
	return settled;
}

+ (BOOL)_organize:(PSListController *)root specs:(NSArray *)specs {
	NSMutableArray *tweaks = [NSMutableArray array];
	NSMutableArray *apps = [NSMutableArray array];
	NSMutableArray *system = [NSMutableArray array];

	for (PSSpecifier *s in specs) {
		NSString *category = [self categoryForSpecifier:s];
		if (!category || ![self shouldGroupCategory:category]) continue;
		if ([category isEqualToString:JBOCategoryTweak])       [tweaks addObject:s];
		else if ([category isEqualToString:JBOCategoryApp])    [apps addObject:s];
		else if ([category isEqualToString:JBOCategorySystem]) [system addObject:s];
	}

	// 第三方入口是异步补进来的，这会儿一个都没抓到说明还没加载完，交给外层重试
	if (!tweaks.count && !apps.count && !system.count) return NO;

	_jbTweaks = tweaks;
	_jbApps = apps;
	_jbSystem = system;

	NSMutableArray *entries = [NSMutableArray array];
	PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@""];
	[group setProperty:@"jbo-group" forKey:@"identifier"];
	[group setProperty:@YES forKey:@"jbo-group"];
	[group setProperty:@YES forKey:@"jboMarker"];
	[entries addObject:group];

	BOOL showCount = JBOBool(@"JBOShowCount", YES);

	if (tweaks.count) {
		[entries addObject:[self linkSpecifier:JBOCategoryTweak
		                                 title:JBOString(@"JBOTweakTitle", @"插件")
		                                 count:tweaks.count
		                              showCount:showCount
		                                 detail:[JBTweakListController class]
		                                   icon:@"JBOTweaks"]];
	}
	if (apps.count) {
		[entries addObject:[self linkSpecifier:JBOCategoryApp
		                                 title:JBOString(@"JBOAppsTitle", @"应用")
		                                 count:apps.count
		                              showCount:showCount
		                                 detail:[JBAppListController class]
		                                   icon:@"JBOApps"]];
	}
	if (system.count) {
		[entries addObject:[self linkSpecifier:JBOCategorySystem
		                                 title:JBOString(@"JBOSystemTitle", @"系统应用")
		                                 count:system.count
		                              showCount:showCount
		                                 detail:[JBSystemListController class]
		                                   icon:@"JBOSystem"]];
	}

	// 先把要搬走的行从根页摘掉，再清掉被搬空的分组头，最后在原位插入归类入口。
	// 这些 API 会让 PSListController 自己更新表格；直接 setSpecifiers: 只改数组不刷新。
	NSMutableArray *moved = [NSMutableArray array];
	[moved addObjectsFromArray:tweaks];
	[moved addObjectsFromArray:apps];
	[moved addObjectsFromArray:system];
	for (PSSpecifier *s in moved) {
		[root removeSpecifier:s animated:NO];
	}

	[self removeEmptyGroupsFromRoot:root];

	NSArray *current = [root specifiers];
	NSUInteger index = (JBOInt(@"JBOPosition", 0) == 0) ? [self topInsertIndex:current] : current.count;
	for (NSUInteger i = 0; i < entries.count; i++) {
		[root insertSpecifier:entries[i] atIndex:index + i animated:NO];
	}

	_jboAbsorbUntil = CFAbsoluteTimeGetCurrent() + 12.0;
	NSLog(@"[季伯归类] 已归类：插件 %lu / 应用 %lu / 系统 %lu，插入位置 %lu",
	      (unsigned long)tweaks.count, (unsigned long)apps.count, (unsigned long)system.count, (unsigned long)index);
	return YES;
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
+ (void)removeEmptyGroupsFromRoot:(PSListController *)root {
	NSArray *cur = [root specifiers];
	NSMutableArray *toRemove = [NSMutableArray array];
	for (NSUInteger i = 0; i < cur.count; i++) {
		if (!JBOIsGroupSpecifier(cur[i])) continue;
		BOOL isEmpty = (i + 1 >= cur.count) || JBOIsGroupSpecifier(cur[i + 1]);
		if (isEmpty) [toRemove addObject:cur[i]];
	}
	for (PSSpecifier *g in toRemove) {
		[root removeSpecifier:g animated:NO];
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
