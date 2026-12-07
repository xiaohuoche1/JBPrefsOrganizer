#import "JBOrganizer.h"
#import "JBCommon.h"
#import "JBOPrefsPrivate.h"

@implementation JBCategoryController

- (NSString *)jboCategory {
	return nil;
}

- (id)specifiers {
	NSArray *cached = [JBOrganizer specifiersForCategory:[self jboCategory]];
	PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@""];
	if (!cached.count) {
		return @[ group, [PSSpecifier groupSpecifierWithName:@"这一组暂时是空的"] ];
	}
	NSMutableArray *list = [NSMutableArray arrayWithObject:group];
	[list addObjectsFromArray:cached];
	return list;
}

- (void)viewDidLoad {
	[super viewDidLoad];
	if (!self.title.length) {
		NSString *category = [self jboCategory];
		if ([category isEqualToString:JBOCategoryTweak])       self.title = JBOString(@"JBOTweakTitle", @"插件");
		else if ([category isEqualToString:JBOCategoryApp])    self.title = JBOString(@"JBOAppsTitle", @"应用");
		else if ([category isEqualToString:JBOCategorySystem]) self.title = JBOString(@"JBOSystemTitle", @"系统应用");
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
