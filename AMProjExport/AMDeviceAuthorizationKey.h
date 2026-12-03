#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 读取本机 P-256 公钥。首次调用会串行创建并持久保存 Secure Enclave 密钥。
/// 私钥不离开设备。不支持 Secure Enclave 或钥匙串不可用时返回 nil，并提供错误。
NSDictionary<NSString *, NSString *> * _Nullable AMDeviceAuthorizationPublicJWK(NSError * _Nullable * _Nullable error);

/// 用本机私钥签署授权服务器的挑战，返回 SHA-256 ECDSA 的 DER 签名。
/// 输入须为 1 至 1024 字节。密钥尚未创建时会先持久创建，失败返回 nil。
NSData * _Nullable AMDeviceAuthorizationSignChallenge(NSData *challenge, NSError * _Nullable * _Nullable error);

/// 用应用内预置的签发公钥验证 24 小时授权，并与本机已有密钥、宿主和安装身份匹配。
/// 此函数只读设备密钥。任一身份不匹配、签名无效或过期时返回 NO。
BOOL AMDeviceAuthorizationVerifyLease(NSString *token, NSData *issuerPoint,
    NSString *deviceId, NSString *teamId, NSString *channel, NSDate *now);

NS_ASSUME_NONNULL_END
