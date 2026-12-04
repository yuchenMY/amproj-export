#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * Project downloads can be large enough that the receiving side must stage
 * them off the main thread. The completion reports only whether staging
 * finished and the source download can be released; it is not an import
 * completion from Alight Motion.
 */
typedef void (^AMCloudImportCompletion)(BOOL staged, NSError * _Nullable error);
typedef BOOL (^AMCloudImportHandler)(NSURL *fileURL, NSString *filename,
                                     NSURL *cleanupURL);
typedef void (^AMCloudImportAsyncHandler)(NSURL *fileURL, NSString *filename,
                                          NSURL *cleanupURL,
                                          AMCloudImportCompletion completion);
typedef void (^AMCloudAuthorizationCompletion)(BOOL allowed,
                                                NSError * _Nullable error);

/// 构造期仅恢复与当前 Keychain token 匹配的云插件资源 Hook，不触碰 UIKit UI。
FOUNDATION_EXPORT void AMCloudSyncInstallPluginHooksEarly(void);
FOUNDATION_EXPORT void AMCloudSyncInstall(AMCloudImportHandler importHandler);
FOUNDATION_EXPORT void AMCloudSyncInstallAsync(AMCloudImportAsyncHandler importHandler);
/// 展示本地导入引擎已确认的结果；可从任意线程调用，排队等待前台弹窗结束。
/// 暂存/入队不构成成功，调用方只能在落盘校验完成或确认重复内容后调用。
FOUNDATION_EXPORT void AMCloudSyncShowImportResult(NSString *title, NSString *message);
FOUNDATION_EXPORT NSArray<UIActivity *> *AMCloudSyncUploadActivities(
    NSURL *fileURL, NSString *projectTitle, UIViewController *presenter);
/// 仅判断当前设备是否保存了账户令牌，不检查会员、功能权限或设备授权。
FOUNDATION_EXPORT BOOL AMCloudSyncHasLoggedInAccount(void);
/// 打开现有网页账户中心供用户登录，可从任意线程调用。
FOUNDATION_EXPORT void AMCloudSyncShowAccountLoginFrom(
    UIViewController * _Nullable presenter);
/// 把崩溃日志提交成工单（与 App 内正常提交工单同一条链路）。
/// 需要已登录猫鹤账户；回调固定回主线程。
FOUNDATION_EXPORT void AMCloudSubmitCrashTicket(
    NSString *title, NSString *summary, NSString *logPath,
    void (^ _Nullable completion)(BOOL ok, NSString * _Nullable message));
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
/// 上传用户确认过的性能日志，复用工单 API；回调在主线程，返回真实工单号。
/// 同一采集在当前登录会话内重试时复用已创建工单，不把令牌写入日志。
FOUNDATION_EXPORT void AMCloudSubmitPerformanceTicket(
    NSString *captureID, NSData *report,
    void (^completion)(BOOL ok, NSString * _Nullable ticketID, NSString * _Nullable message));
#endif
/// 将已生成的 .amproj 交给 AutFeng Hub 云工程选择器，由用户选择新建或覆盖工程。
FOUNDATION_EXPORT void AMCloudSyncBeginUploadFile(
    NSURL *fileURL, NSString *projectTitle, UIViewController *presenter);
/// 在导入、导出或云端插件下载的最终入口向服务端校验 iOS 权限和设备绑定。
FOUNDATION_EXPORT void AMCloudAuthorizeFeature(
    NSString *feature, UIViewController * _Nullable presenter,
    AMCloudAuthorizationCompletion completion);
/// 仅在主线程把原生账户展示目标替换为猫鹤账户控制器。
/// 返回 nil 表示未命中或无法安全创建替换控制器，由调用方走原生路径。
FOUNDATION_EXPORT UIViewController * _Nullable
AMCloudSyncReplacementForNativeAccountPresentation(
    UIViewController *presenter, UIViewController *controller);
/// 在保留 UINavigationController 原始入栈语义的前提下替换账户控制器。
FOUNDATION_EXPORT UIViewController * _Nullable
AMCloudSyncReplacementForNativeAccountPush(
    UINavigationController *navigationController, UIViewController *controller);

NS_ASSUME_NONNULL_END
