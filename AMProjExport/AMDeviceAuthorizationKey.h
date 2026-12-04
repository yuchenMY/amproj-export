#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 返回内置的 65 字节未压缩 P-256 签发公钥点（0x04 || X || Y）。私钥仅保存在服务端。
NSData *AMDeviceAuthorizationPinnedIssuerPoint(void);

/// 读取本机 embedded.mobileprovision 的 TeamIdentifier 和原始文件 SHA-256（小写 hex）。
BOOL AMDeviceAuthorizationReadEmbeddedProfile(NSString * _Nullable * _Nullable teamIdOut,
    NSString * _Nullable * _Nullable sha256HexOut);

/// 读取本机 P-256 公钥。优先使用 Secure Enclave 硬件密钥；仅在硬件不支持 SE 时回退到 ThisDeviceOnly 钥匙串密钥。
/// 私钥不离开设备。钥匙串不可用时返回 nil，并提供错误。
NSDictionary<NSString *, NSString *> * _Nullable AMDeviceAuthorizationPublicJWK(NSError * _Nullable * _Nullable error);

/// 用本机私钥签署授权服务器的挑战，返回 SHA-256 ECDSA 的 DER 签名。
/// 输入须为 1 至 1024 字节。密钥尚未创建时会先持久创建，失败返回 nil。
NSData * _Nullable AMDeviceAuthorizationSignChallenge(NSData *challenge, NSError * _Nullable * _Nullable error);

/// 用应用内预置的签发公钥验证 24 小时授权，并与本机已有密钥、宿主和安装身份匹配。
/// 此函数只读设备密钥。任一身份不匹配、签名无效或过期时返回 NO。
BOOL AMDeviceAuthorizationVerifyLease(NSString *token, NSData *issuerPoint,
    NSString *deviceId, NSString *teamId, NSString *channel, NSDate *now);

/// 同上，但在验证成功时额外输出过期时间戳（Unix 秒），供客户端判断是否提前后台静默续签。
BOOL AMDeviceAuthorizationVerifyLeaseWithExpiry(NSString *token, NSData *issuerPoint,
    NSString *deviceId, NSString *teamId, NSString *channel, NSDate *now,
    NSTimeInterval * _Nullable expiresAtOut);

NS_ASSUME_NONNULL_END
