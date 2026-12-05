// 猫鹤 AM · 真实 CommonCrypto、效果临时文件与 Bundle 失败路径验证。
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#include <assert.h>
#include <stdio.h>

// Match Apple's CommonCryptorSPI.h ABI, including AAD and a value tag length.
extern CCCryptorStatus CCCryptorGCMOneshotEncrypt(CCAlgorithm, const void *, size_t,
    const void *, size_t, const void *, size_t, const void *, size_t,
    void *, void *, size_t);
extern CCCryptorStatus CCCryptorGCMOneshotDecrypt(CCAlgorithm, const void *, size_t,
    const void *, size_t, const void *, size_t, const void *, size_t,
    void *, const void *, size_t);
// AMPROJ_CRYPTO_DECLARATIONS

static NSURL *root, *caches, *cloudResource, *bundleResource, *bundledEffectsDir;
static NSData *contentKey;
static NSArray<NSURL *> *cloudResources;
static BOOL AMCloudServingCacheWiped = NO;
static BOOL testAuthorized = YES;

@interface AMContentTestFileManager : NSFileManager @end
@implementation AMContentTestFileManager
- (NSArray<NSURL *> *)URLsForDirectory:(NSSearchPathDirectory)directory
                            inDomains:(NSSearchPathDomainMask)domains {
    assert(directory == NSCachesDirectory);
    return @[caches];
}
@end
static NSFileManager *AMTestManager(void) {
    static AMContentTestFileManager *manager;
    if (!manager) manager = [AMContentTestFileManager new];
    return manager;
}
static NSURL *AMCloudPluginsRootURL(void) { return root; }
static NSURL *AMCloudPluginsBundledEffectsURL(void) { return bundledEffectsDir; }
static BOOL AMCloudPluginsIsAuthorizedForServing(void) { return testAuthorized; }
static NSData *AMCloudPluginsContentKey(void) { return contentKey; }
static NSError *AMCloudPluginsValidationError(NSString *message) {
    return [NSError errorWithDomain:@"Test" code:1
        userInfo:@{NSLocalizedDescriptionKey: message}];
}
static BOOL AMCloudPluginsEnterBundleHook(void) { return YES; }
static void AMCloudPluginsLeaveBundleHook(void) {}
static NSString *AMCloudPluginsRelativeDirectory(NSString *directory) { return directory; }
static NSURL *AMCloudPluginsActiveDirectoryURL(NSString *directory) { return root; }
static NSArray<NSURL *> *AMCloudPluginsFiles(NSURL *directory, NSString *extension) {
    return cloudResources ?: @[];
}
static NSURL *AMCloudPluginsResourceURL(NSString *name, NSString *extension, NSString *directory) {
    return cloudResource;
}
static BOOL AMCloudPluginsShouldUseCloudResource(NSURL *cloud, NSURL *bundle) { return cloud != nil; }
static NSArray *AMCloudOriginalBundleURLs(id bundle, SEL selector, NSString *extension, NSString *directory) {
    return bundleResource ? @[bundleResource] : @[];
}
static NSURL *AMCloudOriginalBundleURL(id bundle, SEL selector, NSString *name, NSString *extension, NSString *directory) {
    return bundleResource;
}
static NSArray *AMCloudOriginalBundlePaths(id bundle, SEL selector, NSString *extension, NSString *directory) {
    return bundleResource ? @[bundleResource.path] : @[];
}
static NSString *AMCloudOriginalBundlePath(id bundle, SEL selector, NSString *name, NSString *extension, NSString *directory) {
    return bundleResource.path;
}

// AMPROJ_CONTENT_FUNCTIONS

static NSData *hex(NSString *value) {
    NSMutableData *data = [NSMutableData data];
    for (NSUInteger i = 0; i < value.length; i += 2) {
        unsigned number = 0;
        [[NSScanner scannerWithString:[value substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&number];
        unsigned char byte = number;
        [data appendBytes:&byte length:1];
    }
    return data;
}
static void writeData(NSData *data, NSURL *URL) {
    assert([AMTestManager() createDirectoryAtURL:URL.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([data writeToURL:URL atomically:YES]);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        NSURL *temporary = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        root = [temporary URLByAppendingPathComponent:@"plugins" isDirectory:YES];
        caches = [temporary URLByAppendingPathComponent:@"caches" isDirectory:YES];
        contentKey = [NSMutableData dataWithLength:32];
        // AES-256-GCM zero key/IV/plaintext: verify interoperability, not only round trips.
        NSMutableData *vector = [[@"AMPE1" dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        [vector appendData:[NSMutableData dataWithLength:12]];
        [vector appendData:hex(@"cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919")];
        assert([AMCloudPluginsDecryptContentData(vector, nil) isEqual:[NSMutableData dataWithLength:16]]);
        NSData *xml = [@"<effect id='com.autfeng.effects.Lens-gxbc' thumb='thumb/Lens.png'/>"
            dataUsingEncoding:NSUTF8StringEncoding];
        NSData *thumbnail = hex(@"89504e470d0a1a0a");
        NSData *stored = AMCloudPluginsEncryptContentData(xml, nil);
        assert(stored.length == xml.length + 33);
        assert(AMCloudPluginsContentDataIsEncrypted(stored));
        assert([AMCloudPluginsDecryptContentData(stored, nil) isEqual:xml]);
        assert(![AMCloudPluginsEncryptContentData(xml, nil) isEqual:stored]);
        assert(!AMCloudPluginsDecryptContentData(xml, nil));
        NSMutableData *corrupt = [stored mutableCopy];
        ((unsigned char *)corrupt.mutableBytes)[corrupt.length - 1] ^= 1;
        NSError *error = nil;
        assert(!AMCloudPluginsDecryptContentData(corrupt, &error) && error);
        contentKey = [NSMutableData dataWithLength:32];
        ((unsigned char *)((NSMutableData *)contentKey).mutableBytes)[0] = 1;
        assert(!AMCloudPluginsDecryptContentData(stored, nil));
        contentKey = [NSMutableData dataWithLength:32];
        cloudResource = [root URLByAppendingPathComponent:@"catalog/BuiltinEffects/lens.xml"];
        writeData(stored, cloudResource);
        NSURL *cloudThumbnail = [cloudResource.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"thumb/Lens.png"];
        NSData *storedThumbnail = AMCloudPluginsEncryptContentData(thumbnail, nil);
        writeData(storedThumbnail, cloudThumbnail);
        assert([AMCloudPluginsReadContentData(cloudResource) isEqual:xml]);
        assert(![AMTestManager() fileExistsAtPath:caches.path]);
        NSURL *served = AMCloudPluginsServingURLForCloudURL(cloudResource);
        assert(served && ![served isEqual:cloudResource]);
        assert([[NSData dataWithContentsOfURL:served] isEqual:xml]);
        NSURL *servedThumbnail = [served.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"thumb/Lens.png"];
        assert([[NSData dataWithContentsOfURL:servedThumbnail] isEqual:thumbnail]);
        assert([[NSData dataWithContentsOfURL:cloudThumbnail] isEqual:storedThumbnail]);
        assert([[AMTestManager() attributesOfItemAtPath:served.path error:nil][NSFilePosixPermissions] unsignedIntValue] == 0600);
        assert([AMCloudPluginsServingURLForCloudURL(cloudResource) isEqual:served]);
        assert([[NSData dataWithContentsOfURL:cloudResource] isEqual:stored]);
        AMCloudPluginsWipeServingCache();
        assert(![AMTestManager() fileExistsAtPath:served.path]);
        // 退后台清空后，未授权时禁止恢复；授权有效回前台时原路径无损还原（含缩略图）。
        testAuthorized = NO;
        AMCloudPluginsRestoreServingCacheIfNeeded();
        assert(![AMTestManager() fileExistsAtPath:served.path]);
        assert(![AMTestManager() fileExistsAtPath:servedThumbnail.path]);
        testAuthorized = YES;
        AMCloudPluginsRestoreServingCacheIfNeeded();
        assert([[NSData dataWithContentsOfURL:served] isEqual:xml]);
        assert([[NSData dataWithContentsOfURL:servedThumbnail] isEqual:thumbnail]);
        assert([AMCloudPluginsServingURLForCloudURL(cloudResource) isEqual:served]);
        // 验证平级缩略图（毛刺效果/像素故障/Glitch/光学补偿真实形态）与 ./ 前缀及 BuiltinEffects/ 前缀。
        NSURL *flatXML = [root URLByAppendingPathComponent:@"catalog/BuiltinEffects/autfeng-burr.xml"];
        NSURL *flatPNG = [root URLByAppendingPathComponent:@"catalog/BuiltinEffects/autfeng-mcxg.png"];
        NSData *flatXMLPlain = [@"<effect id='com.autfeng.effects.burr' thumb='autfeng-mcxg.png'/>"
            dataUsingEncoding:NSUTF8StringEncoding];
        writeData(AMCloudPluginsEncryptContentData(flatXMLPlain, nil), flatXML);
        writeData(AMCloudPluginsEncryptContentData(thumbnail, nil), flatPNG);
        NSURL *servedFlat = AMCloudPluginsServingURLForCloudURL(flatXML);
        assert(servedFlat && ![servedFlat isEqual:flatXML]);
        NSURL *servedFlatThumb = [servedFlat.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"autfeng-mcxg.png"];
        assert([[NSData dataWithContentsOfURL:servedFlatThumb] isEqual:thumbnail]);
        AMCloudPluginsWipeServingCache();
        assert(![AMTestManager() fileExistsAtPath:servedFlatThumb.path]);
        AMCloudPluginsRestoreServingCacheIfNeeded();
        assert([[NSData dataWithContentsOfURL:servedFlatThumb] isEqual:thumbnail]);
        // 竞态验证：冷装/清缓存时明文 XML + 已加密 PNG，或明文 XML+PNG 随后后台原地加密，
        // Serving 路径仍稳定在 Caches 明文副本，绝不回落到被原地加密成 AMPE1 的源目录。
        NSURL *raceXML = [root URLByAppendingPathComponent:@"catalog/BuiltinEffects/race.xml"];
        NSURL *racePNG = [root URLByAppendingPathComponent:@"catalog/BuiltinEffects/race.png"];
        NSData *raceXMLPlain = [@"<effect id='com.autfeng.effects.race' thumb='./race.png'/>"
            dataUsingEncoding:NSUTF8StringEncoding];
        writeData(raceXMLPlain, raceXML);
        writeData(AMCloudPluginsEncryptContentData(thumbnail, nil), racePNG);
        NSURL *servedRace = AMCloudPluginsServingURLForCloudURL(raceXML);
        assert(servedRace && ![servedRace isEqual:raceXML]);
        NSURL *servedRaceThumb = [servedRace.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"race.png"];
        assert([[NSData dataWithContentsOfURL:servedRaceThumb] isEqual:thumbnail]);
        // 原地加密 raceXML 后，明文哈希目录键保持完全一致。
        writeData(AMCloudPluginsEncryptContentData(raceXMLPlain, nil), raceXML);
        assert([AMCloudPluginsServingURLForCloudURL(raceXML) isEqual:servedRace]);
        AMCloudPluginsClearServedRegistry();
        NSData *updatedThumbnail = hex(@"89504e470d0a1a0a00");
        writeData(AMCloudPluginsEncryptContentData(updatedThumbnail, nil), cloudThumbnail);
        NSURL *updatedThumbXML = AMCloudPluginsServingURLForCloudURL(cloudResource);
        assert(![updatedThumbXML isEqual:served]);
        NSURL *updatedThumbURL = [updatedThumbXML.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"thumb/Lens.png"];
        assert([[NSData dataWithContentsOfURL:updatedThumbURL] isEqual:updatedThumbnail]);
        writeData(corrupt, cloudThumbnail);
        NSURL *noThumbXML = AMCloudPluginsServingURLForCloudURL(cloudResource);
        assert([[NSData dataWithContentsOfURL:noThumbXML] isEqual:xml]);
        assert(![AMTestManager() fileExistsAtPath:[noThumbXML.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"thumb/Lens.png"].path]);
        NSData *updated = [@"<effect id='updated'/>" dataUsingEncoding:NSUTF8StringEncoding];
        writeData(AMCloudPluginsEncryptContentData(updated, nil), cloudResource);
        NSURL *newServed = AMCloudPluginsServingURLForCloudURL(cloudResource);
        assert(![newServed isEqual:served]);
        assert([[NSData dataWithContentsOfURL:newServed] isEqual:updated]);
        NSURL *outside = [cloudResource.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"outside.png"];
        writeData(storedThumbnail, outside);
        NSData *escaping = [@"<effect id='unsafe-thumb' thumb='../outside.png'/>"
            dataUsingEncoding:NSUTF8StringEncoding];
        writeData(AMCloudPluginsEncryptContentData(escaping, nil), cloudResource);
        NSURL *servedEscaping = AMCloudPluginsServingURLForCloudURL(cloudResource);
        assert([[NSData dataWithContentsOfURL:servedEscaping] isEqual:escaping]);
        assert(![AMTestManager() fileExistsAtPath:
            [servedEscaping.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent
                URLByAppendingPathComponent:@"outside.png"].path]);
        bundleResource = [temporary URLByAppendingPathComponent:@"bundle/lens.xml"];
        writeData(xml, bundleResource);
        assert([AMCloudPluginsServingURLForCloudURL(bundleResource) isEqual:bundleResource]);
        // 云根目录下的明文文件也必须经 Serving 副本交付，避免后台加密竞态。
        writeData(xml, cloudResource);
        NSURL *servedPlainCloud = AMCloudPluginsServingURLForCloudURL(cloudResource);
        assert(servedPlainCloud && ![servedPlainCloud isEqual:cloudResource]);
        assert([[NSData dataWithContentsOfURL:servedPlainCloud] isEqual:xml]);
        writeData(corrupt, cloudResource);
        assert(!AMCloudPluginsServingURLForCloudURL(cloudResource));
        assert(!AMCloudPluginsReadContentData(cloudResource));
        cloudResources = @[cloudResource];
        assert([AMCloudBundleURLsHook(NSBundle.mainBundle, NULL, @"xml", @"BuiltinEffects") isEqual:@[bundleResource]]);
        assert([AMCloudBundlePathsHook(NSBundle.mainBundle, NULL, @"xml", @"BuiltinEffects") isEqual:@[bundleResource.path]]);
        assert([AMCloudBundleURLHook(NSBundle.mainBundle, NULL, @"lens", @"xml", @"BuiltinEffects") isEqual:bundleResource]);
        assert([AMCloudBundlePathHook(NSBundle.mainBundle, NULL, @"lens", @"xml", @"BuiltinEffects") isEqual:bundleResource.path]);
        for (NSUInteger length = 5; length <= 33; length++) {
            writeData([stored subdataWithRange:NSMakeRange(0, length)], cloudResource);
            assert(!AMCloudPluginsServingURLForCloudURL(cloudResource));
            assert([AMCloudBundleURLsHook(NSBundle.mainBundle, NULL, @"xml", @"BuiltinEffects") isEqual:@[bundleResource]]);
        }
        writeData(stored, cloudResource);
        NSArray *available = AMCloudBundleURLsHook(NSBundle.mainBundle, NULL, @"xml", @"BuiltinEffects");
        assert(available.count == 1 && ![available.firstObject isEqual:bundleResource]);
        assert([[NSData dataWithContentsOfURL:available.firstObject] isEqual:xml]);
        writeData(corrupt, cloudResource);
        bundleResource = nil;
        assert(!AMCloudBundleURLsHook(NSBundle.mainBundle, NULL, @"xml", @"BuiltinEffects").count);
        assert(!AMCloudBundleURLHook(NSBundle.mainBundle, NULL, @"lens", @"xml", @"BuiltinEffects"));
        AMCloudPluginsWipeServingCache();
        NSURL *blocked = [caches URLByAppendingPathComponent:@"AMCloudPluginsServe"];
        writeData(xml, blocked);
        writeData(stored, cloudResource);
        assert(!AMCloudPluginsServingURLForCloudURL(cloudResource));
        assert([[NSData dataWithContentsOfURL:cloudResource] isEqual:stored]);
        puts("CLOUD_PLUGIN_CONTENT_PASS");
    }
    return 0;
}
