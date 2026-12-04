#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 在动态库加载阶段安全安装设备授权监听（不触碰 UIKit 视图）。
void AMDeviceAuthorizationInstall(void);

/// 检查本机是否持有有效且经服务端 P-256 私钥签名的 24 小时设备租约（带短时内存缓存，<1ms）。
BOOL AMDeviceAuthorizationIsAuthorized(void);

/// 当本机未授权时，立即在前台浏览界面弹出不可跳过的居中设备确认弹窗。
void AMDeviceAuthorizationPresentGateIfNeeded(void);

NS_ASSUME_NONNULL_END
