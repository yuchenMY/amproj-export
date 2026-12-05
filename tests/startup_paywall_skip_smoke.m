// 猫鹤 AM · Build 865 开局转圈页零闪烁独立跳过与防残留透明挡板回归验证。
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#include <assert.h>
#include <stdio.h>

typedef NS_ENUM(NSInteger, UIModalPresentationStyle) {
    UIModalPresentationFullScreen = 0,
    UIModalPresentationOverFullScreen = 5,
};

@interface UIColor : NSObject
+ (instancetype)clearColor;
+ (instancetype)blackColor;
@end
@implementation UIColor
+ (instancetype)clearColor {
    static UIColor *c;
    if (!c) c = [UIColor new];
    return c;
}
+ (instancetype)blackColor {
    static UIColor *c;
    if (!c) c = [UIColor new];
    return c;
}
@end

@interface UIWindow : NSObject
@property (nonatomic, assign) BOOL hidden;
@property (nonatomic, assign) double alpha;
@end
@implementation UIWindow
- (instancetype)init {
    if ((self = [super init])) {
        _alpha = 1.0;
    }
    return self;
}
@end

@interface UIView : NSObject
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic, assign) BOOL hidden;
@property (nonatomic, assign) double alpha;
@property (nonatomic, strong) UIColor *backgroundColor;
@property (nonatomic, assign) BOOL userInteractionEnabled;
@end
@implementation UIView
- (instancetype)init {
    if ((self = [super init])) {
        _alpha = 1.0;
        _userInteractionEnabled = YES;
        _backgroundColor = UIColor.blackColor;
    }
    return self;
}
@end

@interface UIViewController : NSObject
@property (nonatomic, strong) UIView *view;
@property (nonatomic, weak) UIViewController *presentingViewController;
@property (nonatomic, strong) UIViewController *presentedViewController;
@property (nonatomic, copy) NSArray<UIViewController *> *childViewControllers;
@property (nonatomic, assign) UIModalPresentationStyle modalPresentationStyle;
@property (nonatomic, assign) BOOL blockDismiss;
@property (nonatomic, assign) NSInteger dismissCount;
- (UIView *)viewIfLoaded;
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion;
@end
@implementation UIViewController
- (instancetype)init {
    if ((self = [super init])) {
        _view = [UIView new];
        _childViewControllers = @[];
        _modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}
- (UIView *)viewIfLoaded { return self.view; }
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion {
    (void)flag;
    self.dismissCount++;
    if (!self.blockDismiss && self.presentedViewController) {
        UIViewController *p = self.presentedViewController;
        p.presentingViewController = nil;
        p.view.window = nil;
        self.presentedViewController = nil;
    }
    if (completion) completion();
}
@end

@interface UINavigationController : UIViewController
@property (nonatomic, copy) NSArray<UIViewController *> *viewControllers;
@property (nonatomic, readonly) UIViewController *visibleViewController;
@end
@implementation UINavigationController
- (UIViewController *)visibleViewController { return self.viewControllers.lastObject; }
@end

@interface AlightMotionMainNC : UINavigationController @end
@implementation AlightMotionMainNC @end
@interface AlightMotionMainVC : UIViewController @end
@implementation AlightMotionMainVC @end
@interface PaywallLoadingScreenViewController : UIViewController @end
@implementation PaywallLoadingScreenViewController @end
@interface CloudCardsTiersPaywallViewController : UIViewController @end
@implementation CloudCardsTiersPaywallViewController @end
@interface ExportProgressViewController : UIViewController @end
@implementation ExportProgressViewController @end
@interface ProjectEditViewController : UIViewController @end
@implementation ProjectEditViewController @end
@interface UIAlertController : UIViewController @end
@implementation UIAlertController @end

typedef NS_ENUM(NSUInteger, AMProjStartupPaywallState) {
    AMProjStartupPaywallStateIdle = 0,
    AMProjStartupPaywallStateArmed,
    AMProjStartupPaywallStatePresentationSeen,
    AMProjStartupPaywallStateOuterPresented,
    AMProjStartupPaywallStateDismissRequested,
    AMProjStartupPaywallStateVerifying,
    AMProjStartupPaywallStateFallbackVisible,
    AMProjStartupPaywallStateMainVisible,
};

static BOOL gBuild865 = YES;
static AMProjStartupPaywallState amproj_startupPaywallState = AMProjStartupPaywallStateArmed;
static CFAbsoluteTime amproj_startupPaywallStartedAt = 0;
static CFAbsoluteTime amproj_startupPaywallTailSuppressionUntil = 0;
static NSUInteger amproj_startupPaywallDismissFailures = 0;
static BOOL amproj_startupPaywallDismissInFlight = NO;
static BOOL amproj_startupPaywallOuterPresentedRecorded = NO;
static NSUInteger amproj_startupPaywallDismissSequence = 0;
static NSUInteger amproj_startupPaywallGeneration = 0;
static __weak UIViewController *amproj_startupPaywallOuter = nil;
static __weak UIViewController *amproj_startupPaywallSuppressedRetryOuter = nil;
static __weak UIViewController *amproj_startupPaywallPresenter = nil;

static UIWindow *gTestWindow = nil;
static UIViewController *gTestRoot = nil;
static NSInteger gOrigPresentCount = 0;
static BOOL gLastPresentAnimated = YES;
static NSInteger gReconcileCalls = 0;
static NSInteger gRemoveFallbackCalls = 0;
static NSMutableArray<NSString *> *gEvents = nil;

static BOOL amproj_runtimeIsBuild865(void) { return gBuild865; }
static void amproj_startupPaywallEvent(NSString *name, NSDictionary<NSString *, id> *extra) {
    (void)extra;
    [gEvents addObject:name ?: @""];
}
static void amproj_removeStartupPaywallFallbackButton(void) { gRemoveFallbackCalls++; }
static void amproj_markStartupPaywallOuterPresented(UIViewController *outer, NSString *source) {
    (void)source;
    if (outer == amproj_startupPaywallOuter && outer.presentingViewController && outer.viewIfLoaded.window) {
        amproj_startupPaywallOuterPresentedRecorded = YES;
        amproj_startupPaywallState = AMProjStartupPaywallStateOuterPresented;
    }
}
static void amproj_markStartupMainVisible(NSString *source, NSUInteger verifiedAfterMS) {
    (void)source;
    (void)verifiedAfterMS;
    amproj_startupPaywallState = AMProjStartupPaywallStateMainVisible;
    amproj_startupPaywallDismissInFlight = NO;
}
static void amproj_reconcileStartupPaywall(NSUInteger generation, NSString *source) {
    (void)generation;
    (void)source;
    gReconcileCalls++;
}

static void stub_orig_presentVC(id selfObj, SEL _cmd, UIViewController *controller,
                                BOOL animated, void (^completion)(void)) {
    (void)_cmd;
    gOrigPresentCount++;
    gLastPresentAnimated = animated;
    UIViewController *presenter = (UIViewController *)selfObj;
    presenter.presentedViewController = controller;
    controller.presentingViewController = presenter;
    controller.view.window = gTestWindow;
    if (completion) completion();
}
static void (*orig_presentVC)(id, SEL, UIViewController *, BOOL, void (^)(void)) = stub_orig_presentVC;

static void amproj_startupPaywallSnapshot(BOOL *mainVisibleOut,
                                          BOOL *paywallVisibleOut,
                                          UIWindow *__autoreleasing *mainWindowOut,
                                          UIViewController *__autoreleasing *paywallOut);

// AMPROJ_STARTUP_PAYWALL_HELPERS

static void amproj_startupPaywallSnapshot(BOOL *mainVisibleOut,
                                          BOOL *paywallVisibleOut,
                                          UIWindow *__autoreleasing *mainWindowOut,
                                          UIViewController *__autoreleasing *paywallOut) {
    BOOL mainNC = NO, mainVC = NO, paywall = NO;
    UIViewController *foundPaywall = nil;
    amproj_inspectStartupController(gTestRoot, gTestWindow, [NSMutableSet set],
                                    &mainNC, &mainVC, &paywall, &foundPaywall);
    // 测试桩类名不含模块前缀，补充识别测试用主控制器。
    if (gTestRoot && gTestRoot.view.window == gTestWindow && !gTestRoot.view.hidden) {
        mainNC = YES;
        mainVC = YES;
    }
    if (mainVisibleOut) *mainVisibleOut = mainNC && mainVC;
    if (paywallVisibleOut) *paywallVisibleOut = paywall;
    if (mainWindowOut) *mainWindowOut = gTestWindow;
    if (paywallOut) *paywallOut = foundPaywall;
}

static void drainMainQueue(void) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

int main(void) {
    @autoreleasepool {
        gEvents = [NSMutableArray array];
        gTestWindow = [UIWindow new];
        AlightMotionMainNC *mainNC = [AlightMotionMainNC new];
        mainNC.view.window = gTestWindow;
        AlightMotionMainVC *mainVC = [AlightMotionMainVC new];
        mainVC.view.window = gTestWindow;
        mainNC.viewControllers = @[mainVC];
        gTestRoot = mainNC;

        // 1. 非目标正常页面（导出加载页、编辑器、原生弹窗）：绝不拦截、不改动视图属性。
        ExportProgressViewController *exportVC = [ExportProgressViewController new];
        BOOL handledExport = amproj_handle865StartupPaywallPresentation(mainNC, NULL, exportVC, nil);
        assert(!handledExport);
        assert(!exportVC.view.hidden);
        assert(exportVC.view.alpha == 1.0);
        assert(exportVC.view.userInteractionEnabled);
        assert(exportVC.modalPresentationStyle == UIModalPresentationFullScreen);

        UIAlertController *alert = [UIAlertController new];
        BOOL handledAlert = amproj_handle865StartupPaywallPresentation(mainNC, NULL, alert, nil);
        assert(!handledAlert);
        assert(!alert.view.hidden && alert.view.userInteractionEnabled);

        ProjectEditViewController *editVC = [ProjectEditViewController new];
        BOOL handledEdit = amproj_handle865StartupPaywallPresentation(mainNC, NULL, editVC, nil);
        assert(!handledEdit);

        // 2. 冷启动首次弹出 PaywallLoadingScreenView（无动画透明覆盖层 + 隐藏视图 -> 立即 dismiss 离场）
        PaywallLoadingScreenViewController *loadingVC = [PaywallLoadingScreenViewController new];
        __block BOOL origCompletionCalled = NO;
        BOOL handledFirst = amproj_handle865StartupPaywallPresentation(mainNC, NULL, loadingVC, ^{
            origCompletionCalled = YES;
        });
        assert(handledFirst);
        assert(gOrigPresentCount == 1);
        assert(!gLastPresentAnimated);
        assert(loadingVC.modalPresentationStyle == UIModalPresentationOverFullScreen);
        assert(loadingVC.view.hidden == YES);
        assert(loadingVC.view.alpha == 0.0);
        assert(loadingVC.view.backgroundColor == UIColor.clearColor);
        assert(loadingVC.view.userInteractionEnabled == NO);
        assert(origCompletionCalled);

        drainMainQueue();
        assert(mainNC.dismissCount == 1);
        assert(mainNC.presentedViewController == nil);
        assert(loadingVC.presentingViewController == nil);
        assert(loadingVC.view.window == nil);
        assert(amproj_startupPaywallState == AMProjStartupPaywallStateMainVisible);
        assert(amproj_startupPaywallTailSuppressionUntil > CFAbsoluteTimeGetCurrent());

        // 3. 15 秒尾窗内重试弹出 PaywallLoadingScreenView 或 CloudCardsTiersPaywallView -> 直接压制且异步执行 completion
        PaywallLoadingScreenViewController *retryVC = [PaywallLoadingScreenViewController new];
        __block BOOL retryCompletionCalled = NO;
        BOOL handledRetry = amproj_handle865StartupPaywallPresentation(mainNC, NULL, retryVC, ^{
            retryCompletionCalled = YES;
        });
        assert(handledRetry);
        assert(gOrigPresentCount == 1);
        drainMainQueue();
        assert(retryCompletionCalled);

        CloudCardsTiersPaywallViewController *childPaywall = [CloudCardsTiersPaywallViewController new];
        __block BOOL childCompletionCalled = NO;
        BOOL handledChild = amproj_handle865StartupPaywallPresentation(mainNC, NULL, childPaywall, ^{
            childCompletionCalled = YES;
        });
        assert(handledChild);
        assert(gOrigPresentCount == 1);
        drainMainQueue();
        assert(childCompletionCalled);

        // 4. 超过尾窗后进入稳态：不再拦截
        amproj_startupPaywallTailSuppressionUntil = CFAbsoluteTimeGetCurrent() - 1.0;
        PaywallLoadingScreenViewController *lateVC = [PaywallLoadingScreenViewController new];
        BOOL handledLate = amproj_handle865StartupPaywallPresentation(mainNC, NULL, lateVC, nil);
        assert(!handledLate);

        // 5. 失败退场路径：若 dismiss 失效，隐形外层仍被快照识别为 paywallVisible==YES，不残留隐形挡板，兜底恢复可见可点
        amproj_startupPaywallState = AMProjStartupPaywallStateArmed;
        amproj_startupPaywallTailSuppressionUntil = 0;
        mainNC.blockDismiss = YES;
        gReconcileCalls = 0;
        PaywallLoadingScreenViewController *stuckVC = [PaywallLoadingScreenViewController new];
        BOOL handledStuck = amproj_handle865StartupPaywallPresentation(mainNC, NULL, stuckVC, nil);
        assert(handledStuck);
        drainMainQueue();
        // 因为 dismiss 被阻止，stuckVC 仍在窗口上 -> 快照必须判定 paywallVisible == YES，不误标 MainVisible！
        BOOL mv = NO, pv = NO;
        UIViewController *found = nil;
        amproj_startupPaywallSnapshot(&mv, &pv, nil, &found);
        assert(pv == YES);
        assert(found == stuckVC);
        assert(amproj_startupPaywallState != AMProjStartupPaywallStateMainVisible);
        assert(gReconcileCalls >= 1);

        // 触发兜底恢复后必须立即恢复可见与交互，杜绝隐形挡板
        amproj_restoreHiddenStartupPaywallIfNeeded(stuckVC);
        assert(stuckVC.view.hidden == NO);
        assert(stuckVC.view.alpha == 1.0);
        assert(stuckVC.view.userInteractionEnabled == YES);
        mainNC.blockDismiss = NO;
        [mainNC dismissViewControllerAnimated:NO completion:nil];

        // 6. 非 Build 865 放行
        gBuild865 = NO;
        amproj_startupPaywallState = AMProjStartupPaywallStateArmed;
        PaywallLoadingScreenViewController *non865VC = [PaywallLoadingScreenViewController new];
        assert(!amproj_handle865StartupPaywallPresentation(mainNC, NULL, non865VC, nil));

        puts("STARTUP_PAYWALL_SKIP_PASS");
    }
    return 0;
}
