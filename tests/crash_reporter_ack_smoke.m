// 猫鹤 AM · 崩溃日志旧 unclean_exit 迁移清理与真实崩溃原子确认落盘验证。
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <assert.h>
#include <stdio.h>
#include <time.h>

static NSString *gCacheDir = nil;
static NSString *gLibraryDir = nil;

static NSString *AMProjCrashCacheDirectory(void) { return gCacheDir; }
static NSString *AMProjCrashLibraryDirectory(void) { return gLibraryDir; }

// AMPROJ_CRASH_ACK_HELPERS

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *root = @(argv[1]);
        gCacheDir = [root stringByAppendingPathComponent:@"Caches"];
        gLibraryDir = [root stringByAppendingPathComponent:@"Library"];
        NSFileManager *fm = NSFileManager.defaultManager;
        assert([fm createDirectoryAtPath:gCacheDir withIntermediateDirectories:YES attributes:nil error:nil]);
        assert([fm createDirectoryAtPath:gLibraryDir withIntermediateDirectories:YES attributes:nil error:nil]);

        NSString *reportPath = AMProjCrashPathForName(AMProjCrashReportName);

        // 1. 旧 unclean_exit 识别为误报，不是真实崩溃
        NSString *unclean = @"猫鹤AM 崩溃报告\nkind=unclean_exit\ntime=100\n";
        assert([unclean writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(AMProjCrashReportIsUncleanExit(reportPath));
        assert(!AMProjCrashReportIsRealCrash(reportPath));

        // 2. demo 报告不是真实崩溃
        NSString *demo = @"猫鹤AM 崩溃报告\nkind=demo\ntime=101\n";
        assert([demo writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(!AMProjCrashReportIsUncleanExit(reportPath));
        assert(!AMProjCrashReportIsRealCrash(reportPath));

        // 3. 真实 signal 崩溃：初始未确认 -> 原子确认后永久已确认且不删除原文件
        NSString *realCrash1 = @"猫鹤AM 崩溃报告\nkind=signal\nsignal=11\ntime=200\n";
        assert([realCrash1 writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(!AMProjCrashReportIsUncleanExit(reportPath));
        assert(AMProjCrashReportIsRealCrash(reportPath));
        assert(!AMProjCrashIsReportAcknowledged(reportPath));

        AMProjCrashMarkReportAcknowledged(reportPath, @"defer");
        assert(AMProjCrashIsReportAcknowledged(reportPath));
        // 原真实日志仍完整保留，可供账户页手动入口随时查看/发送
        assert([fm fileExistsAtPath:reportPath]);
        assert(AMProjCrashReportIsRealCrash(reportPath));
        assert([fm fileExistsAtPath:AMProjCrashPersistentPathForName(AMProjCrashAckFileName)]);

        // 4. 新一次真实 exception 崩溃覆盖后指纹变化 -> 重新需要提示
        NSString *realCrash2 = @"猫鹤AM 崩溃报告\nkind=exception\nexception=NSRangeException\ntime=300\n";
        assert([realCrash2 writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(AMProjCrashReportIsRealCrash(reportPath));
        assert(!AMProjCrashIsReportAcknowledged(reportPath));

        AMProjCrashMarkReportAcknowledged(reportPath, @"dismiss");
        assert(AMProjCrashIsReportAcknowledged(reportPath));

        puts("CRASH_REPORTER_ACK_PASS");
    }
    return 0;
}
