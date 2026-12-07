#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <substrate.h>
#import "JBCommon.h"
#import "JBOrganizer.h"
#import "JBOPrefsPrivate.h"

// ============================================================================
// 季伯归类 —— 设置页插件归类
//
// 做法参考 PreferenceOrganizer2（开源）：不逐条 remove/insert，而是在
// PSUIPrefsListController 每次重排表格（reloadSpecifiers）之前，把整张
// specifier 表重新算一遍，属于插件 / 应用 / 系统应用的入口整体摘下，
// 再把三个归类入口插回原位。这样第三方入口分几批到达都能一次收干净。
// ============================================================================

static __weak PSListController *_jboRootController = nil;

// 16.x 的根页是 PSUIPrefsRootController（导航控制器），真正带 specifier 的是它下面的
// PSUIPrefsListController。拿错对象会给导航控制器发 reloadSpecifiers → unrecognized selector。
static PSListController *JBOResolveListController(id obj) {
    if (!obj) return nil;
    Class psList = objc_getClass("PSListController");
    if (psList && [obj isKindOfClass:psList] && [obj respondsToSelector:@selector(specifiers)]) {
        return (PSListController *)obj;
    }
    if ([obj isKindOfClass:[UINavigationController class]]) {
        UINavigationController *nav = (UINavigationController *)obj;
        for (UIViewController *vc in nav.viewControllers) {
            if ([vc isKindOfClass:psList] && [vc respondsToSelector:@selector(specifiers)]) {
                return (PSListController *)vc;
            }
        }
        id top = nav.topViewController;
        if ([top isKindOfClass:psList] && [top respondsToSelector:@selector(specifiers)]) {
            return (PSListController *)top;
        }
    }
    id content = nil;
    @try { content = [obj valueForKey:@"contentController"]; } @catch (id e) { content = nil; }
    if ([content isKindOfClass:psList] && [content respondsToSelector:@selector(specifiers)]) {
        return (PSListController *)content;
    }
    return nil;
}

#pragma mark - 设置变更通知

static void JBOHandleReloadNotification(CFNotificationCenterRef center,
                                        void *observer,
                                        CFNotificationName name,
                                        const void *object,
                                        CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        PSListController *root = JBOResolveListController(_jboRootController);
        if (!root) return;
        if ([root respondsToSelector:@selector(reloadSpecifiers)]) {
            [root reloadSpecifiers];
        }
    });
}

#pragma mark - 根页 hook

static BOOL _jboInsideReload = NO;

%hook PSUIPrefsListController

// 父类重排完再归类，改完的数组需要再刷一次表；用标志位防重入
- (void)reloadSpecifiers {
    if (_jboInsideReload) {
        %orig;
        return;
    }
    _jboInsideReload = YES;
    %orig;
    _jboInsideReload = NO;

    _jboRootController = (PSListController *)self;
    if ([JBOrganizer organizeRoot:(PSListController *)self]) {
        _jboInsideReload = YES;
        %orig;
        _jboInsideReload = NO;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    _jboRootController = (PSListController *)self;
    [JBOrganizer organizeRoot:(PSListController *)self];
    %orig;
}

%end

%hook PSUIPrefsRootController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    _jboRootController = JBOResolveListController(self);
    if (_jboRootController) [JBOrganizer organizeRoot:_jboRootController];
}

%end

#pragma mark - 入口

%ctor {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    JBOHandleReloadNotification,
                                    (__bridge CFStringRef)[NSString stringWithUTF8String:JBO_RELOAD_NOTE],
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
