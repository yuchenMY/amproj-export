// 猫鹤 AM · 跨端 .amproj 导出真实编译运行验证（含嵌套编组、字体、manifest 与旧版/Android 严格解析）。
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#include <assert.h>
#include <stdio.h>
#import "AMProjArchiveWriter.h"
#import "AMProjImportArchive.h"

static NSString *gTestHomeDir = nil;

#define NSHomeDirectory() (gTestHomeDir)

static void amproj_debugEvent(NSString *event, NSDictionary *payload) {
    (void)event;
    (void)payload;
}
static void amproj_logCriticalEvent(NSString *event, NSDictionary *payload) {
    (void)event;
    (void)payload;
}
static NSURL *amproj_exportPhotoAsset(NSString *reference) {
    (void)reference;
    return nil;
}

@interface AMExportSmokeFileManager : NSFileManager @end
@implementation AMExportSmokeFileManager
- (NSArray<NSURL *> *)URLsForDirectory:(NSSearchPathDirectory)directory
                             inDomains:(NSSearchPathDomainMask)domainMask {
    (void)domainMask;
    NSURL *home = [NSURL fileURLWithPath:gTestHomeDir isDirectory:YES];
    if (directory == NSLibraryDirectory) {
        return @[[home URLByAppendingPathComponent:@"Library" isDirectory:YES]];
    }
    if (directory == NSCachesDirectory) {
        return @[[[home URLByAppendingPathComponent:@"Library" isDirectory:YES]
            URLByAppendingPathComponent:@"Caches" isDirectory:YES]];
    }
    if (directory == NSApplicationSupportDirectory) {
        return @[[[home URLByAppendingPathComponent:@"Library" isDirectory:YES]
            URLByAppendingPathComponent:@"Application Support" isDirectory:YES]];
    }
    if (directory == NSDocumentDirectory) {
        return @[[home URLByAppendingPathComponent:@"Documents" isDirectory:YES]];
    }
    return @[home];
}
@end

static NSFileManager *AMExportSmokeManager(void) {
    static AMExportSmokeFileManager *mgr;
    if (!mgr) mgr = [AMExportSmokeFileManager new];
    return mgr;
}

// AMPROJ_EXPORT_PRODUCTION_HELPERS

static NSString *sha1Upper(NSData *data) {
    unsigned char d[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, d);
    NSMutableString *hex = [NSMutableString stringWithCapacity:40];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02X", d[i]];
    return hex;
}

static void writeFile(NSURL *url, NSData *data) {
    assert([NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([data writeToURL:url atomically:YES]);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        gTestHomeDir = @(argv[1]);
        NSURL *home = [NSURL fileURLWithPath:gTestHomeDir isDirectory:YES];
        NSURL *depsDir = [[home URLByAppendingPathComponent:@"Library" isDirectory:YES]
            URLByAppendingPathComponent:@"project-dependencies" isDirectory:YES];
        NSURL *dlfontsDir = [[home URLByAppendingPathComponent:@"Library" isDirectory:YES]
            URLByAppendingPathComponent:@"dlfonts" isDirectory:YES];
        NSURL *docsDir = [home URLByAppendingPathComponent:@"Documents" isDirectory:YES];

        NSData *video1 = [@"FAKE_MP4_VIDEO_ONE_PAYLOAD_123456" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *video2 = [@"FAKE_MP4_VIDEO_TWO_NESTED_GROUP_7890" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *img1 = [@"FAKE_PNG_IMAGE_PAYLOAD_ABCDEF" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *font1 = [@"FAKE_TTF_FONT_PAYLOAD_XYZ" dataUsingEncoding:NSUTF8StringEncoding];

        NSString *shaV1 = sha1Upper(video1);
        NSString *shaV2 = sha1Upper(video2);
        NSString *shaImg1 = sha1Upper(img1);
        NSString *shaFont1 = sha1Upper(font1);

        // 模拟真实 iOS 865 工程磁盘布局（类似第二幕1(2).amproj：大写 .MP4 在 Library/project-dependencies）
        NSURL *v1URL = [depsDir URLByAppendingPathComponent:[shaV1 stringByAppendingString:@".MP4"]];
        NSURL *v2URL = [depsDir URLByAppendingPathComponent:[shaV2 stringByAppendingString:@".MP4"]];
        NSURL *imgURL = [docsDir URLByAppendingPathComponent:@"cover.PNG"];
        NSURL *fontURL = [dlfontsDir URLByAppendingPathComponent:@"MyCustomFont.TTF"];
        writeFile(v1URL, video1);
        writeFile(v2URL, video2);
        writeFile(imgURL, img1);
        writeFile(fontURL, font1);

        // 模拟包含顶层媒体 + file:// 媒体 + 字体 + 嵌套编组(<embedScene>)的真实工程 XML
        NSString *xml = [NSString stringWithFormat:
            @"<?xml version='1.0' encoding='UTF-8' ?>\n"
            @"<scene title=\"第二幕1.2\" width=\"1920\" height=\"1080\" fps=\"30\">\n"
            @"  <media uri=\"am-internal:///%@.MP4\" type=\"video/mp4\"/>\n"
            @"  <media uri=\"%@\" type=\"image/png\"/>\n"
            @"  <shape id=\"1\" fillType=\"media\" fillVideo=\"am-internal:///%@.MP4\"/>\n"
            @"  <shape id=\"2\" fillType=\"media\" fillImage=\"%@\"/>\n"
            @"  <text id=\"3\" font=\"imported?name=MyCustomFont.TTF\"/>\n"
            @"  <embedScene id=\"4\" label=\"编组 1\">\n"
            @"    <scene title=\"组内\" width=\"1920\" height=\"1080\">\n"
            @"      <media uri=\"am-internal:///%@.MP4\" type=\"video/mp4\"/>\n"
            @"      <shape id=\"10\" fillType=\"media\" fillVideo=\"am-internal:///%@.MP4\"/>\n"
            @"    </scene>\n"
            @"  </embedScene>\n"
            @"</scene>\n",
            shaV1, imgURL.absoluteString, shaV1, imgURL.absoluteString, shaV2, shaV2];

        NSURL *xmlURL = [[home URLByAppendingPathComponent:@"Library" isDirectory:YES]
            URLByAppendingPathComponent:@"project.xml"];
        NSData *xmlData = [xml dataUsingEncoding:NSUTF8StringEncoding];
        writeFile(xmlURL, xmlData);

        NSError *err = nil;
        NSDictionary *prepared = amproj_collectResourcesAndRewriteXML(xmlData, xmlURL, &err);
        assert(prepared != nil && err == nil);

        NSData *outXMLData = prepared[@"xml"];
        NSDictionary<NSString *, NSURL *> *resources = prepared[@"resources"];
        NSString *outXML = [[NSString alloc] initWithData:outXMLData encoding:NSUTF8StringEncoding];
        assert(outXML.length > 0);
        assert(resources.count == 4);

        // 1. 零残留 am-internal:/// / file:// / imported?name=
        assert([outXML rangeOfString:@"am-internal:" options:NSCaseInsensitiveSearch].location == NSNotFound);
        assert([outXML rangeOfString:@"file://" options:NSCaseInsensitiveSearch].location == NSNotFound);
        assert([outXML rangeOfString:@"imported?name=" options:NSCaseInsensitiveSearch].location == NSNotFound);

        // 2. 根 <scene> 有 type="project"，且嵌套 <embedScene><scene> 未被篡改
        assert([outXML containsString:@"title=\"第二幕1.2\""]);
        assert([outXML containsString:@"type=\"project\""]);
        assert(![outXML containsString:@"title=\"组内\" width=\"1920\" height=\"1080\" type=\"project\""]);

        // 3. 全部媒体（含嵌套编组）均为标准 amproj:<SHA1>.<lowercase_ext> 且 <media> 带有大写 sig
        NSString *expV1 = [NSString stringWithFormat:@"amproj:%@.mp4", shaV1];
        NSString *expV2 = [NSString stringWithFormat:@"amproj:%@.mp4", shaV2];
        NSString *expImg = [NSString stringWithFormat:@"amproj:%@.png", shaImg1];
        NSString *expFont = [NSString stringWithFormat:@"amproj:%@.ttf", shaFont1];
        assert([outXML containsString:expV1]);
        assert([outXML containsString:expV2]);
        assert([outXML containsString:expImg]);
        assert([outXML containsString:expFont]);
        NSString *sigV1 = [NSString stringWithFormat:@"sig=\"%@\"", shaV1];
        NSString *sigV2 = [NSString stringWithFormat:@"sig=\"%@\"", shaV2];
        NSString *sigImg1 = [NSString stringWithFormat:@"sig=\"%@\"", shaImg1];
        assert([outXML containsString:sigV1]);
        assert([outXML containsString:sigV2]);
        assert([outXML containsString:sigImg1]);

        // 4. 真实写出 .amproj ZIP 并用 AMProjPrepareNativeImport 回环校验完整性
        NSURL *archiveURL = [home URLByAppendingPathComponent:@"out.amproj"];
        NSDictionary *zipMetrics = nil;
        assert(AMProjZIPWriteProjectArchive(archiveURL, outXMLData, resources, &zipMetrics, &err));
        assert([zipMetrics[@"crc_verified"] boolValue]);
        assert([zipMetrics[@"manifest_verified"] boolValue]);
        assert([zipMetrics[@"entry_count"] unsignedIntegerValue] == 6);
        assert([zipMetrics[@"xml_count"] unsignedIntegerValue] == 1);
        assert([zipMetrics[@"manifest_count"] unsignedIntegerValue] == 1);

        NSURL *workDir = [home URLByAppendingPathComponent:@"import_verify" isDirectory:YES];
        NSURL *nativeXML = nil;
        NSDictionary *prepMetrics = nil;
        assert(AMProjPrepareNativeImport(archiveURL, workDir, &nativeXML, &prepMetrics, &err));
        assert([prepMetrics[@"resource_count"] unsignedIntegerValue] == 4);
        assert([prepMetrics[@"manifest_verified"] boolValue]);
        assert([prepMetrics[@"manifest_verified_resource_count"] unsignedIntegerValue] == 4);
        assert([prepMetrics[@"missing_reference_count"] unsignedIntegerValue] == 0);
        assert([prepMetrics[@"missing_media_signature_count"] unsignedIntegerValue] == 0);
        assert([prepMetrics[@"rewritten_media_signature_count"] unsignedIntegerValue] == 0);
        assert([prepMetrics[@"rewritten_project_scene_count"] unsignedIntegerValue] == 0);

        // 5. 缺件必须直接失败，禁止产出缺素材假成功包
        NSString *brokenXML = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
            @"<scene title=\"缺件\" width=\"1920\" height=\"1080\" fps=\"30\">\n"
            @"  <media uri=\"am-internal:///AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA.MP4\" type=\"video/mp4\"/>\n"
            @"</scene>\n";
        NSError *missingErr = nil;
        NSDictionary *brokenPrepared = amproj_collectResourcesAndRewriteXML(
            [brokenXML dataUsingEncoding:NSUTF8StringEncoding], xmlURL, &missingErr);
        assert(brokenPrepared == nil && missingErr != nil && missingErr.code == 22);

        puts("PROJECT_EXPORT_CROSS_PLATFORM_PASS");
    }
    return 0;
}
