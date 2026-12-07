#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "JBOPrefsPrivate.h"

@interface JBOrganizer : NSObject

// 入口：把根页里的第三方设置项按来源分组，插入「归类」入口
+ (void)organizeRootController:(PSListController *)root;

// 延迟重试（设置加载第三方 App 是异步的，多打几枪保证吃到完整列表）
+ (void)scheduleOrganize:(PSListController *)root;

// 分类页面取数据
+ (NSArray<PSSpecifier *> *)specifiersForCategory:(NSString *)category;

@end

// 三个分类页面（PSSpecifier 的 detail 必须是类，不能是实例）
@interface JBCategoryController : PSListController
- (NSString *)jboCategory;
@end

@interface JBTweakListController : JBCategoryController
@end

@interface JBAppListController : JBCategoryController
@end

@interface JBSystemListController : JBCategoryController
@end
