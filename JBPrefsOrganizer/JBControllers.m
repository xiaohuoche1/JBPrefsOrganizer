#import "JBOrganizer.h"
#import "JBCommon.h"
#import "JBOPrefsPrivate.h"

@implementation JBCategoryController

- (NSString *)jboCategory {
	return nil;
}

// 分类页的数据不是从 plist 读的，而是整理时缓存下来的原始 specifier。
// 关键：不能只重写 -specifiers 取值方法 —— PSListController 的表格数据源读的是 _specifiers 实例变量，
// 只重写取值方法就会出现「标题有数量、列表全空」。
- (NSArray *)jboBuildSpecifiers {
	NSArray *cached = [JBOrganizer specifiersForCategory:[self jboCategory]];
	NSMutableArray *list = [NSMutableArray array];
	[list addObject:[PSSpecifier groupSpecifierWithName:@""]];
	if (cached.count) {
		[list addObjectsFromArray:cached];
		[list addObject:[PSSpecifier groupSpecifierWithName:[NSString stringWithFormat:@"共 %lu 项", (unsigned long)cached.count]]];
	} else {
		[list addObject:[PSSpecifier groupSpecifierWithName:@"这一组暂时是空的，回上一页稍等再进来"]];
	}
	return list;
}

- (void)jboRefresh {
	NSArray *list = [self jboBuildSpecifiers];
	if ([self respondsToSelector:@selector(setSpecifiers:)]) {
		self.specifiers = [list mutableCopy];
	}
	if ([self respondsToSelector:@selector(reloadSpecifiers)]) {
		[self reloadSpecifiers];
	}
}

- (void)viewDidLoad {
	[super viewDidLoad];
	[self jboRefresh];
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	// 标题跟当前设置走：入口行上的「（N）」可能是在旧设置下生成的
	NSString *category = [self jboCategory];
	if ([category isEqualToString:JBOCategoryTweak])       self.title = JBOString(@"JBOTweakTitle", @"插件");
	else if ([category isEqualToString:JBOCategoryApp])    self.title = JBOString(@"JBOAppsTitle", @"应用");
	else if ([category isEqualToString:JBOCategorySystem]) self.title = JBOString(@"JBOSystemTitle", @"系统应用");
	[self jboRefresh];
}

@end

@implementation JBTweakListController
- (NSString *)jboCategory { return JBOCategoryTweak; }
@end

@implementation JBAppListController
- (NSString *)jboCategory { return JBOCategoryApp; }
@end

@implementation JBSystemListController
- (NSString *)jboCategory { return JBOCategorySystem; }
@end
