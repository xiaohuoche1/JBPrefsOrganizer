#import "JBOrganizer.h"
#import "JBCommon.h"
#import "JBOPrefsPrivate.h"

@implementation JBCategoryController

- (NSString *)jboCategory {
	return nil;
}

// 分类页的数据不是从 plist 读的，而是整理时缓存下来的原始 specifier。
// 两个坑：
//   1) 表格数据源读的是 _specifiers 实例变量，只重写 -specifiers 取值方法不行；
//   2) PSListController 建表发生在 loadView 里，这时 specifiers 必须已经有内容，
//      否则会得到一个没有表格的空白页。所以要先塞数据再 super loadView。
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

- (void)jboUpdateTitle {
	NSString *category = [self jboCategory];
	if ([category isEqualToString:JBOCategoryTweak])       self.title = JBOString(@"JBOTweakTitle", @"插件");
	else if ([category isEqualToString:JBOCategoryApp])    self.title = JBOString(@"JBOAppsTitle", @"应用");
	else if ([category isEqualToString:JBOCategorySystem]) self.title = JBOString(@"JBOSystemTitle", @"系统应用");
}

- (void)loadView {
	self.specifiers = [[self jboBuildSpecifiers] mutableCopy];
	[super loadView];

	// 兜底：万一父类没建出表格（无 plist 的自建控制器在部分版本会只给一个白页），自己补一张
	if (![self.view isKindOfClass:[UITableView class]]) {
		UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
		tv.dataSource = self;
		tv.delegate = self;
		tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		self.view = tv;
		if ([self respondsToSelector:@selector(setTable:)]) self.table = tv;
		if ([self respondsToSelector:@selector(setTableView:)]) self.tableView = tv;
	}
	[self jboUpdateTitle];
}

- (void)viewDidLoad {
	[super viewDidLoad];
	[self jboUpdateTitle];
	if ([self respondsToSelector:@selector(reloadSpecifiers)]) {
		[self reloadSpecifiers];
	}
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	[self jboUpdateTitle];
	self.specifiers = [[self jboBuildSpecifiers] mutableCopy];
	if ([self respondsToSelector:@selector(reloadSpecifiers)]) {
		[self reloadSpecifiers];
	}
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
