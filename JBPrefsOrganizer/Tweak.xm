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
// 思路：不重建任何设置页，只重排 PSUIPrefsListController 的 _specifiers。
//   1. 等系统把根页 specifier 数组建完（拦截第三方设置加载 + viewWillAppear）
//   2. 按 PSSpecifier.detail 反查 bundle 路径，分出：
//        插件  <jbroot>/Library/PreferenceBundles/...
//        系统  /System/Library/PreferenceBundles/...
//        应用  /var/containers/Bundle/Application/...
//   3. 把对应行从根页摘掉，塞进三个自建分类控制器（对象原样搬，detail 不变，
//      所以点进去仍是插件自己的设置页）
//   4. 在根页原位置插入「归类」分组 + 插件 / 应用 / 系统应用入口
//
// 设置面板改完发 Darwin 通知，本进程 reloadSpecifiers 重新构建后再次归类。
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
        [JBOrganizer scheduleOrganize:root];
    });
}

#pragma mark - 第三方设置加载（私有方法，运行时判空再挂）

static void (*_jboOrigLoadThirdParty)(id, SEL, id) = NULL;

static void _jboHookLoadThirdParty(id self, SEL _cmd, id completion) {
    if (_jboOrigLoadThirdParty) _jboOrigLoadThirdParty(self, _cmd, completion);
    PSListController *root = JBOResolveListController(self);
    if (!root) return;
    _jboRootController = root;
    [JBOrganizer scheduleOrganize:root];
}

static void (*_jboOrigLoadThirdParty16)(id, SEL, id, BOOL, id) = NULL;

static void _jboHookLoadThirdParty16(id self, SEL _cmd, id apps, BOOL clip, id completion) {
    if (_jboOrigLoadThirdParty16) _jboOrigLoadThirdParty16(self, _cmd, apps, clip, completion);
    PSListController *root = JBOResolveListController(self);
    if (!root) return;
    _jboRootController = root;
    [JBOrganizer scheduleOrganize:root];
}

static void JBOInstallPrivateHook(void) {
    Class cls = objc_getClass("PSUIPrefsListController");
    if (!cls) return;

    SEL sel = sel_registerName("_loadThirdPartySpecifiersWithCompletion:");
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        NSLog(@"[季伯归类] 未找到 _loadThirdPartySpecifiersWithCompletion:，靠 viewWillAppear 兜底");
        return;
    }
    MSHookMessageEx(cls, sel, (IMP)_jboHookLoadThirdParty, (IMP *)&_jboOrigLoadThirdParty);

    // iOS 16+ 换成带 shouldAddAppClipSpecifier 的版本，两个都挂上，哪个存在走哪个
    SEL sel16 = sel_registerName("_reallyLoadThirdPartySpecifiersForApps:shouldAddAppClipSpecifier:withCompletion:");
    Method method16 = class_getInstanceMethod(cls, sel16);
    if (method16) {
        MSHookMessageEx(cls, sel16, (IMP)_jboHookLoadThirdParty16, (IMP *)&_jboOrigLoadThirdParty16);
    }
}

#pragma mark - 根页 hook

%hook PSUIPrefsListController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    _jboRootController = JBOResolveListController(self);
    [JBOrganizer scheduleOrganize:_jboRootController];
}

- (void)reloadSpecifiers {
    %orig;
    [JBOrganizer scheduleOrganize:(PSListController *)self];
}

%end

%hook PSUIPrefsRootController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    _jboRootController = JBOResolveListController(self);
    [JBOrganizer scheduleOrganize:_jboRootController];
}

%end

#pragma mark - 入口

%ctor {
    JBOInstallPrivateHook();

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    JBOHandleReloadNotification,
                                    (__bridge CFStringRef)[NSString stringWithUTF8String:JBO_RELOAD_NOTE],
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
