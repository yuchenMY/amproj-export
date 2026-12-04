// 猫鹤 AM · 跨动态库共享的 24 小时离线租约独立验签器。
// 任何单个 dylib（AMProjExport / AMHomeUI）均可独立核验钥匙串内由服务端 P-256 私钥签发的租约，
// 防止抽取单个 dylib 注入第三方包直接白嫖。
#ifndef AM_DEVICE_LEASE_VERIFIER_H
#define AM_DEVICE_LEASE_VERIFIER_H

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include <math.h>

static NSString *const AMDeviceAuthorizationStateDidChangeNotification = @"AMDeviceAuthorizationStateDidChangeNotification";

static NSString *am_dlv_keychainService(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    return bid.length ? [bid stringByAppendingString:@".device-auth.v1"] : @"com.ayakameow.am.device-auth.v1";
}

static NSDictionary *am_dlv_loadStoredLeaseRecord(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: am_dlv_keychainService(),
        (__bridge id)kSecAttrAccount: @"lease",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    NSData *data = CFBridgingRelease(result);
    if (!data.length) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
}

static NSData *am_dlv_issuerPoint(void) {
    static const uint8_t point[65] = {
        0x04,
        0x01, 0xfc, 0x18, 0x36, 0x92, 0xfb, 0xd9, 0x2a, 0xbc, 0x9d, 0xad, 0x47, 0x44, 0x78, 0x75, 0x7e,
        0xc2, 0x7d, 0x48, 0xca, 0x3e, 0x52, 0x54, 0x35, 0x47, 0xa0, 0xbe, 0x92, 0x0a, 0x64, 0x28, 0xe1,
        0x5e, 0xb6, 0x73, 0x26, 0x2b, 0x98, 0xa2, 0xc3, 0xa4, 0xd4, 0x58, 0x7e, 0x5d, 0x08, 0x11, 0xd0,
        0x1b, 0x03, 0xcb, 0x61, 0xf4, 0xfc, 0xaa, 0x18, 0xec, 0x77, 0xc2, 0x44, 0x10, 0xa7, 0x08, 0xf8,
    };
    return [NSData dataWithBytes:point length:sizeof(point)];
}

static NSString *am_dlv_profileTeam(void) {
    static NSString *cachedTeam = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL *url = [NSBundle.mainBundle URLForResource:@"embedded" withExtension:@"mobileprovision"];
        NSData *data = url ? [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:nil] : nil;
        if (!data.length) return;
        NSData *start = [@"<?xml" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *end = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange a = [data rangeOfData:start options:0 range:NSMakeRange(0, data.length)];
        NSRange b = [data rangeOfData:end options:NSDataSearchBackwards range:NSMakeRange(0, data.length)];
        if (a.location == NSNotFound || b.location == NSNotFound || b.location < a.location) return;
        id profile = [NSPropertyListSerialization propertyListWithData:[data subdataWithRange:NSMakeRange(a.location, NSMaxRange(b) - a.location)]
                                                               options:NSPropertyListImmutable format:nil error:nil];
        if (![profile isKindOfClass:NSDictionary.class] || ![profile[@"TeamIdentifier"] isKindOfClass:NSArray.class]) return;
        id team = [profile[@"TeamIdentifier"] firstObject];
        if ([team isKindOfClass:NSString.class] && [team length]) cachedTeam = [team copy];
    });
    return cachedTeam;
}

static NSString *am_dlv_b64url(NSData *bytes) {
    NSString *encoded = [bytes base64EncodedStringWithOptions:0];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [encoded stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSData *am_dlv_unb64url(NSString *value) {
    if (!value.length || value.length % 4 == 1) return nil;
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
    if ([value rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    NSString *base64 = [[value stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSUInteger padding = (4 - (base64.length % 4)) % 4;
    base64 = [base64 stringByPaddingToLength:base64.length + padding withString:@"=" startingAtIndex:0];
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    return decoded && [am_dlv_b64url(decoded) isEqualToString:value] ? decoded : nil;
}

static NSString *am_dlv_currentDeviceKeyId(void) {
    for (NSNumber *useSE in @[@YES, @NO]) {
        NSMutableDictionary *query = [@{
            (__bridge id)kSecClass: (__bridge id)kSecClassKey,
            (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate,
            (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
            (__bridge id)kSecAttrApplicationTag: [(useSE.boolValue ? @"com.ayakameow.am.authorization.p256.v1" : @"com.ayakameow.am.authorization.p256.kc.v1") dataUsingEncoding:NSUTF8StringEncoding],
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
            (__bridge id)kSecReturnRef: @YES,
        } mutableCopy];
        if (useSE.boolValue) query[(__bridge id)kSecAttrTokenID] = (__bridge id)kSecAttrTokenIDSecureEnclave;
        CFTypeRef result = NULL;
        if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) continue;
        SecKeyRef priv = (SecKeyRef)result;
        SecKeyRef pub = SecKeyCopyPublicKey(priv);
        CFRelease(priv);
        if (!pub) continue;
        NSData *point = CFBridgingRelease(SecKeyCopyExternalRepresentation(pub, NULL));
        CFRelease(pub);
        if (point.length != 65) continue;
        static const unsigned char prefix[] = {
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d,
            0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01,
            0x07, 0x03, 0x42, 0x00,
        };
        NSMutableData *spki = [NSMutableData dataWithBytes:prefix length:sizeof(prefix)];
        [spki appendData:point];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(spki.bytes, (CC_LONG)spki.length, digest);
        return am_dlv_b64url([NSData dataWithBytes:digest length:sizeof(digest)]);
    }
    return nil;
}

static BOOL am_dlv_verifyStoredLeaseUncached(void) {
    NSDictionary *rec = am_dlv_loadStoredLeaseRecord();
    NSString *token = [rec[@"lease"] isKindOfClass:NSString.class] ? rec[@"lease"] : nil;
    NSString *deviceId = [rec[@"deviceId"] isKindOfClass:NSString.class] ? rec[@"deviceId"] : nil;
    NSString *channel = [rec[@"channel"] isKindOfClass:NSString.class] ? rec[@"channel"] : nil;
    NSString *teamId = am_dlv_profileTeam();
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    if (!token.length || token.length > 2048 || !deviceId.length || !teamId.length || !bundleId.length ||
        ![@[@"production", @"beta", @"owner"] containsObject:channel]) return NO;

    NSArray<NSString *> *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 3 || ![parts[0] isEqualToString:@"meow-device-lease-v1"] || parts[2].length > 112) return NO;
    NSData *payload = am_dlv_unb64url(parts[1]);
    NSData *signature = am_dlv_unb64url(parts[2]);
    if (!payload || !signature) return NO;

    NSDictionary *attrs = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
        (__bridge id)kSecAttrKeySizeInBits: @256,
    };
    SecKeyRef issuer = SecKeyCreateWithData((__bridge CFDataRef)am_dlv_issuerPoint(), (__bridge CFDictionaryRef)attrs, NULL);
    if (!issuer) return NO;
    NSData *message = [[NSString stringWithFormat:@"%@.%@", parts[0], parts[1]] dataUsingEncoding:NSUTF8StringEncoding];
    BOOL verified = SecKeyVerifySignature(issuer, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
        (__bridge CFDataRef)message, (__bridge CFDataRef)signature, NULL);
    CFRelease(issuer);
    if (!verified) return NO;

    id parsed = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *claims = parsed;
    if (![claims[@"v"] isEqual:@1] || ![@"cat-am-ios" isEqual:claims[@"aud"]] ||
        ![deviceId isEqual:claims[@"deviceId"]] || ![teamId isEqual:claims[@"teamId"]] ||
        ![bundleId isEqual:claims[@"bundleId"]] || ![channel isEqual:claims[@"channel"]]) return NO;
    double issued = [claims[@"issuedAt"] isKindOfClass:NSNumber.class] ? [claims[@"issuedAt"] doubleValue] : -1;
    double expires = [claims[@"expiresAt"] isKindOfClass:NSNumber.class] ? [claims[@"expiresAt"] doubleValue] : -1;
    double now = NSDate.date.timeIntervalSince1970;
    if (!isfinite(now) || issued <= 0 || issued > now + 300.0 || expires <= now || expires - issued != 86400) return NO;

    NSString *keyId = am_dlv_currentDeviceKeyId();
    return keyId.length > 0 && [keyId isEqual:claims[@"keyId"]];
}

__attribute__((unused)) static BOOL AMDeviceLeaseVerifyStoredCached(BOOL forceRefresh) {
    static BOOL cachedValid = NO;
    static NSTimeInterval cachedAt = 0;
    static dispatch_once_t observerOnce;
    dispatch_once(&observerOnce, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:AMDeviceAuthorizationStateDidChangeNotification
                                                        object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
            cachedAt = 0;
        }];
    });
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (!forceRefresh && cachedValid && (now - cachedAt) < 30.0) return YES;
    cachedValid = am_dlv_verifyStoredLeaseUncached();
    cachedAt = now;
    return cachedValid;
}

#endif
