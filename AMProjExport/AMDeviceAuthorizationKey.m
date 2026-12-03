#import "AMDeviceAuthorizationKey.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include <math.h>

static NSData *AMDeviceKeyTag(void) {
    return [@"com.ayakameow.am.authorization.p256.v1" dataUsingEncoding:NSUTF8StringEncoding];
}

static NSError *AMDeviceKeyStatus(OSStatus status) {
    return [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
}

static SecKeyRef AMDeviceKeyCopyExisting(OSStatus *status) CF_RETURNS_RETAINED {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassKey,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate,
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrTokenID: (__bridge id)kSecAttrTokenIDSecureEnclave,
        (__bridge id)kSecAttrApplicationTag: AMDeviceKeyTag(),
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
        (__bridge id)kSecReturnRef: @YES,
    };
    CFTypeRef result = NULL;
    *status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    return *status == errSecSuccess ? (SecKeyRef)result : NULL;
}

static SecKeyRef AMDeviceKeyCopyOrCreate(NSError **error) CF_RETURNS_RETAINED {
    // Serialize generation to avoid generating multiple private keys on concurrent first use.
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        OSStatus status = errSecSuccess;
        SecKeyRef existing = AMDeviceKeyCopyExisting(&status);
        if (existing) return existing;
        if (status != errSecItemNotFound) {
            if (error) *error = AMDeviceKeyStatus(status);
            return NULL;
        }
        CFErrorRef failure = NULL;
        SecAccessControlRef access = SecAccessControlCreateWithFlags(kCFAllocatorDefault,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, kSecAccessControlPrivateKeyUsage, &failure);
        if (!access) {
            NSError *keyError = CFBridgingRelease(failure);
            if (error) *error = keyError;
            return NULL;
        }
        NSDictionary *attributes = @{
            (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
            (__bridge id)kSecAttrKeySizeInBits: @256,
            (__bridge id)kSecAttrTokenID: (__bridge id)kSecAttrTokenIDSecureEnclave,
            (__bridge id)kSecPrivateKeyAttrs: @{
                (__bridge id)kSecAttrIsPermanent: @YES,
                (__bridge id)kSecAttrApplicationTag: AMDeviceKeyTag(),
                (__bridge id)kSecAttrAccessControl: (__bridge id)access,
            },
        };
        SecKeyRef key = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, &failure);
        CFRelease(access);
        NSError *keyError = CFBridgingRelease(failure);
        if (!key && error) *error = keyError;
        return key;
    }
}

static NSString *AMDeviceKeyBase64URL(NSData *bytes) {
    NSString *encoded = [bytes base64EncodedStringWithOptions:0];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [encoded stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSData *AMDeviceKeyPublicPoint(SecKeyRef deviceKey, NSError **error) {
    SecKeyRef publicKey = SecKeyCopyPublicKey(deviceKey);
    if (!publicKey) {
        if (error) *error = AMDeviceKeyStatus(errSecInvalidKeyRef);
        return nil;
    }
    CFErrorRef failure = NULL;
    NSData *external = CFBridgingRelease(SecKeyCopyExternalRepresentation(publicKey, &failure));
    CFRelease(publicKey);
    NSError *keyError = CFBridgingRelease(failure);
    const UInt8 *point = external.bytes;
    if (external.length != 65 || point[0] != 0x04) {
        if (error) *error = keyError ?: AMDeviceKeyStatus(errSecDecode);
        return nil;
    }
    return external;
}

NSDictionary<NSString *, NSString *> *AMDeviceAuthorizationPublicJWK(NSError **error) {
    SecKeyRef deviceKey = AMDeviceKeyCopyOrCreate(error);
    if (!deviceKey) return nil;
    NSData *external = AMDeviceKeyPublicPoint(deviceKey, error);
    CFRelease(deviceKey);
    if (!external) return nil;
    return @{
        @"kty": @"EC",
        @"crv": @"P-256",
        @"x": AMDeviceKeyBase64URL([external subdataWithRange:NSMakeRange(1, 32)]),
        @"y": AMDeviceKeyBase64URL([external subdataWithRange:NSMakeRange(33, 32)]),
    };
}

static NSData *AMDeviceKeyDecodeBase64URL(NSString *value) {
    if (!value.length || value.length % 4 == 1) return nil;
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
    if ([value rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    NSString *base64 = [[value stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSUInteger padding = (4 - (base64.length % 4)) % 4;
    base64 = [base64 stringByPaddingToLength:base64.length + padding withString:@"=" startingAtIndex:0];
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    return decoded && [AMDeviceKeyBase64URL(decoded) isEqualToString:value] ? decoded : nil;
}

static NSString *AMDeviceKeyID(NSData *point) {
    // DER SubjectPublicKeyInfo prefix for id-ecPublicKey on prime256v1.
    static const unsigned char prefix[] = {
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d,
        0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01,
        0x07, 0x03, 0x42, 0x00,
    };
    if (point.length != 65) return nil;
    NSMutableData *spki = [NSMutableData dataWithBytes:prefix length:sizeof(prefix)];
    [spki appendData:point];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(spki.bytes, (CC_LONG)spki.length, digest);
    return AMDeviceKeyBase64URL([NSData dataWithBytes:digest length:sizeof(digest)]);
}

static BOOL AMDeviceKeyNumericDate(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    double seconds = [value doubleValue];
    return isfinite(seconds) && seconds >= 0 && seconds <= 9007199254740991.0 && floor(seconds) == seconds;
}

BOOL AMDeviceAuthorizationVerifyLease(NSString *token, NSData *issuerPoint,
    NSString *deviceId, NSString *teamId, NSString *channel, NSDate *now) {
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    if (!token.length || token.length > 2048 || issuerPoint.length != 65 || !deviceId.length ||
        !teamId.length || !bundleId.length || !channel.length || !now ||
        ![@[@"production", @"beta", @"owner"] containsObject:channel]) return NO;
    NSArray<NSString *> *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 3 || ![parts[0] isEqualToString:@"meow-device-lease-v1"] || parts[2].length > 112) return NO;
    NSData *payload = AMDeviceKeyDecodeBase64URL(parts[1]);
    NSData *signature = AMDeviceKeyDecodeBase64URL(parts[2]);
    if (!payload || !signature) return NO;

    NSDictionary *attributes = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
        (__bridge id)kSecAttrKeySizeInBits: @256,
    };
    SecKeyRef issuer = SecKeyCreateWithData((__bridge CFDataRef)issuerPoint, (__bridge CFDictionaryRef)attributes, NULL);
    if (!issuer) return NO;
    NSData *message = [[NSString stringWithFormat:@"%@.%@", parts[0], parts[1]] dataUsingEncoding:NSUTF8StringEncoding];
    BOOL verified = SecKeyVerifySignature(issuer, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
        (__bridge CFDataRef)message, (__bridge CFDataRef)signature, NULL);
    CFRelease(issuer);
    if (!verified) return NO;

    id parsed = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *claims = parsed;
    if (!AMDeviceKeyNumericDate(claims[@"v"]) || ![claims[@"v"] isEqual:@1] ||
        ![@"cat-am-ios" isEqual:claims[@"aud"]] || ![deviceId isEqual:claims[@"deviceId"]] ||
        ![teamId isEqual:claims[@"teamId"]] || ![bundleId isEqual:claims[@"bundleId"]] ||
        ![channel isEqual:claims[@"channel"]] || !AMDeviceKeyNumericDate(claims[@"issuedAt"]) ||
        !AMDeviceKeyNumericDate(claims[@"expiresAt"])) return NO;
    double issued = [claims[@"issuedAt"] doubleValue];
    double expires = [claims[@"expiresAt"] doubleValue];
    double timestamp = now.timeIntervalSince1970;
    if (!isfinite(timestamp) || issued > timestamp || expires <= timestamp || expires - issued != 86400) return NO;

    OSStatus status = errSecSuccess;
    SecKeyRef key = AMDeviceKeyCopyExisting(&status);
    if (!key) return NO;
    NSString *keyId = AMDeviceKeyID(AMDeviceKeyPublicPoint(key, NULL));
    CFRelease(key);
    return [keyId isEqual:claims[@"keyId"]];
}

NSData *AMDeviceAuthorizationSignChallenge(NSData *challenge, NSError **error) {
    if (!challenge.length || challenge.length > 1024) {
        if (error) *error = AMDeviceKeyStatus(errSecParam);
        return nil;
    }
    SecKeyRef key = AMDeviceKeyCopyOrCreate(error);
    if (!key) return nil;
    CFErrorRef failure = NULL;
    NSData *signature = CFBridgingRelease(SecKeyCreateSignature(key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
        (__bridge CFDataRef)challenge, &failure));
    CFRelease(key);
    NSError *keyError = CFBridgingRelease(failure);
    if (!signature && error) *error = keyError;
    return signature;
}
