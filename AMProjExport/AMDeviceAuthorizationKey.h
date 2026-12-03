#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Returns the public P-256 JWK from the app's device key. The private key stays in the Secure Enclave.
NSDictionary<NSString *, NSString *> * _Nullable AMDeviceAuthorizationPublicJWK(NSError * _Nullable * _Nullable error);

/// Signs the authorization server's challenge bytes using DER ECDSA P-256 with SHA-256.
NSData * _Nullable AMDeviceAuthorizationSignChallenge(NSData *challenge, NSError * _Nullable * _Nullable error);

/// The issuer point must come from the trusted application configuration, never the response.
/// The host identity and device record must come from the local signed installation context.
BOOL AMDeviceAuthorizationVerifyLease(NSString *token, NSData *issuerPoint,
    NSString *deviceId, NSString *teamId, NSString *channel, NSDate *now);

NS_ASSUME_NONNULL_END
