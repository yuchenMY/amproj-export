#import "AMCloudSync.h"
#import "AMCloudPlugins.h"
#import "AMProjCrashReporter.h"
#import "AMDebugTransport.h"
#import "AMEditorCustomization.h"
#import "AMEditorPerformance.h"
#import "AMProjV865ProjectFlow.h"
#import "AMCloudTabPolicy.h"
#import "AMClientRelease.h"
#import "AMClientPackageIdentity.h"
#import "AMDeviceAuthorization.h"
#import "AMDeviceLeaseVerifier.h"
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
#import "AMProjBetaDiagnostics.h"
#import "AMProjPerformancePolicy.h"
#endif

#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <WebKit/WebKit.h>
#import <os/log.h>
#import <objc/runtime.h>
#include <math.h>

static NSString *const AMCloudAPIBase = @"https://am.meowcr.cn/api";
static NSString *const AMCloudKeychainService = @"com.ayakameow.ambeta.amproj-cloud";
static NSString *const AMCloudKeychainAccount = @"bearer-token";
static NSString *const AMCloudDeviceKeychainAccount = @"ios-device-id";
static NSString *const AMCloudErrorDomain = @"com.ayakameow.amproj.cloud";
static NSString *const AMCloudAccountEntryIdentifier = @"AMCloudAccountEntry";
static NSString *const AMCloudTokenChangedNotification = @"AMCloudTokenChangedNotification";
static NSString *const AMCloudAvatarChangedNotification = @"AMCloudAvatarChangedNotification";
static NSString *const AMHomeUIShowAccountNotification = @"AMHomeUIShowAccountNotification";
static NSString *const AMCloudAvatarCacheFilename = @"account-avatar.png";
static NSString *const AMCloudProjectDownloadRootDirectory = @"AMProjCloudDownloads";
static NSString *const AMCloudProjectRetryMarkerFilename = @".amproj-retry.plist";
static const NSTimeInterval AMCloudProjectRetryRetention = 24 * 60 * 60;
static const NSTimeInterval AMCloudProjectHandoffTimeout = 120.0;

typedef void (^AMCloudResult)(id _Nullable data, NSError * _Nullable error);
typedef void (^AMCloudDownloadProgress)(long long completedBytes, long long totalBytes);

static UIColor *AMCloudBrandColor(void) {
    return [UIColor colorWithRed:0.08 green:0.58 blue:0.55 alpha:1.0];
}

static UIColor *AMCloudBrandEndColor(void) {
    return [UIColor colorWithRed:0.22 green:0.64 blue:0.84 alpha:1.0];
}

@interface AMCloudGradientButton : UIButton
@end

@implementation AMCloudGradientButton
+ (Class)layerClass { return CAGradientLayer.class; }
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        CAGradientLayer *gradient = (CAGradientLayer *)self.layer;
        gradient.colors = @[(id)AMCloudBrandColor().CGColor,
                            (id)AMCloudBrandEndColor().CGColor];
        gradient.startPoint = CGPointMake(0, 0.5);
        gradient.endPoint = CGPointMake(1, 0.5);
        self.layer.cornerRadius = 16;
        self.layer.masksToBounds = YES;
    }
    return self;
}
@end

@interface AMCloudGradientProgressView : UIView
@property(nonatomic) CGFloat progress;
@property(nonatomic, strong) CALayer *trackLayer;
@property(nonatomic, strong) CAGradientLayer *fillLayer;
@end

@implementation AMCloudGradientProgressView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = @"云端插件下载进度";
        _trackLayer = [CALayer layer];
        _trackLayer.backgroundColor = [AMCloudBrandColor() colorWithAlphaComponent:0.12].CGColor;
        [self.layer addSublayer:_trackLayer];
        _fillLayer = [CAGradientLayer layer];
        _fillLayer.colors = @[(id)AMCloudBrandColor().CGColor,
                              (id)AMCloudBrandEndColor().CGColor];
        _fillLayer.startPoint = CGPointMake(0, 0.5);
        _fillLayer.endPoint = CGPointMake(1, 0.5);
        [self.layer addSublayer:_fillLayer];
    }
    return self;
}
- (void)setProgress:(CGFloat)progress {
    _progress = MIN(1, MAX(0, progress));
    self.accessibilityValue = [NSString stringWithFormat:@"%.0f%%", _progress * 100];
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat radius = CGRectGetHeight(self.bounds) / 2.0;
    self.trackLayer.frame = self.bounds;
    self.trackLayer.cornerRadius = radius;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.fillLayer.frame = CGRectMake(0, 0,
        CGRectGetWidth(self.bounds) * self.progress, CGRectGetHeight(self.bounds));
    self.fillLayer.cornerRadius = radius;
    [CATransaction commit];
}
@end

static NSString *AMCloudClassName(id object) {
    return object ? (NSStringFromClass([object class]) ?: @"") : @"";
}

static void AMCloudDiagnostic(NSString *name, NSDictionary *fields) {
    NSLog(@"[AMProjExport] %@ %@", name ?: @"cloud.account", fields ?: @{});
    [[AMDebugTransport shared] emitCriticalEvent:name fields:fields ?: @{}];
    // 插件同步链路的事件落一份文件面包屑（AFC 可读）：真机不连线也能
    // 回溯"下载了却看不见"这类问题的最后一步。
    static NSArray<NSString *> *cloudBreadcrumbEvents;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cloudBreadcrumbEvents = @[
            @"cloud.plugins.sync_begin", @"cloud.plugins.manifest_failed",
            @"cloud.plugins.catalog_up_to_date",
            @"cloud.plugins.runtime_reactivation_needed",
            @"cloud.plugins.runtime_reactivated",
            @"cloud.plugins.runtime_reactivation_failed",
            @"cloud.plugins.catalog_activation_failed",
            @"cloud.plugins.catalog_activated",
            @"cloud.plugins.catalog_repair_begin",
            @"cloud.plugins.catalog_repair_retry",
            @"cloud.plugins.catalog_repair_failed",
            @"cloud.plugins.empty_manifest_kept_installed",
            @"cloud.plugins.cleared", @"cloud.plugins.download_failed",
            @"cloud.plugins.install_failed", @"cloud.plugins.installed",
            @"cloud.plugins.session_activation_failed",
            @"cloud.plugins.up_to_date", @"support.crash_uploaded"];
    });
    if (![cloudBreadcrumbEvents containsObject:name]) return;
    @try {
        // 时间戳必须装箱为 NSNumber：%@ 遇到裸 double 会把位模式当对象
        // 指针调用 respondsToSelector，直接 EXC_BAD_ACCESS（r89 首次交付
        // 闪退的根因，.ips 栈顶实锤）。
        NSString *line = [NSString stringWithFormat:@"%@ %@\n",
            @([NSDate date].timeIntervalSince1970), name];
        NSString *path = [NSSearchPathForDirectoriesInDomains(
            NSCachesDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"AMProjExport.pluginlog"];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSData *existing = [NSData dataWithContentsOfFile:path];
        NSMutableData *merged = existing ? [existing mutableCopy]
                                         : [NSMutableData data];
        [merged appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        if (merged.length > 64 * 1024) {
            merged = [[merged subdataWithRange:
                NSMakeRange(merged.length - 48 * 1024, 48 * 1024)] mutableCopy];
        }
        [fm createFileAtPath:path contents:merged attributes:nil];
    } @catch (NSException *exception) {
        // 面包屑失败不影响主流程
    }
}

// This flag is deliberately opt-in. A com.autfeng item is otherwise a
// legitimate custom plugin and must continue through the normal catalog flow.
static BOOL AMCloudManifestItemIsOfficialAlias(NSDictionary *plugin) {
    if (![plugin isKindOfClass:NSDictionary.class]) return NO;
    NSString *kind = [plugin[@"kind"] isKindOfClass:NSString.class]
        ? [plugin[@"kind"] lowercaseString] : nil;
    if (!kind.length) {
        kind = [plugin[@"type"] isKindOfClass:NSString.class]
            ? [plugin[@"type"] lowercaseString] : @"custom_plugin";
    }
    if (![kind isEqualToString:@"custom_plugin"]) return NO;
    return [plugin[@"officialAlias"] boolValue] ||
        [plugin[@"official_alias"] boolValue];
}

static NSError *AMCloudError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:AMCloudErrorDomain code:code
                            userInfo:@{NSLocalizedDescriptionKey:
                                message.length ? message : @"云服务请求失败"}];
}

static void AMCloudCompleteOnMain(AMCloudResult completion, id data, NSError *error) {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(data, error);
    });
}

static void *AMCloudAuthQueueKey = &AMCloudAuthQueueKey;
static uint64_t AMCloudAuthGeneration = 1;
static BOOL AMCloudAuthInitialized = NO;

static dispatch_queue_t AMCloudAuthQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.ayakameow.amproj.cloud-auth",
                                      DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(queue, AMCloudAuthQueueKey,
                                    AMCloudAuthQueueKey, NULL);
    });
    return queue;
}

static NSURL *AMCloudProjectDownloadRootURL(void) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:
        NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return [support URLByAppendingPathComponent:AMCloudProjectDownloadRootDirectory
                                      isDirectory:YES];
}

static BOOL AMCloudProjectDownloadDirectoryIsDirectChild(NSURL *directory) {
    if (!directory.isFileURL || !directory.path.length) return NO;
    NSURL *root = AMCloudProjectDownloadRootURL();
    if (!root.path.length || ![directory.URLByDeletingLastPathComponent.path
                               isEqualToString:root.path]) return NO;
    return [[NSUUID alloc] initWithUUIDString:directory.lastPathComponent] != nil;
}

static NSDate *AMCloudProjectRetryExpiry(NSURL *directory) {
    if (!AMCloudProjectDownloadDirectoryIsDirectChild(directory)) return nil;
    NSURL *markerURL = [directory URLByAppendingPathComponent:
        AMCloudProjectRetryMarkerFilename isDirectory:NO];
    NSData *data = [NSData dataWithContentsOfURL:markerURL];
    if (!data.length) return nil;
    NSDictionary *marker = [NSPropertyListSerialization
        propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
    NSDate *expiry = [marker isKindOfClass:NSDictionary.class] ? marker[@"expiresAt"] : nil;
    return [expiry isKindOfClass:NSDate.class] ? expiry : nil;
}

// Failed cloud handoffs survive process death. Only UUID-named direct children
// with our marker are eligible for cleanup; this prevents a stale timer from
// deleting a directory that a later retry has extended.
static void AMCloudCleanupExpiredProjectDownloads(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            NSURL *root = AMCloudProjectDownloadRootURL();
            if (!root.path.length) return;
            NSArray<NSURL *> *entries = [NSFileManager.defaultManager
                contentsOfDirectoryAtURL:root
                includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
            NSDate *now = NSDate.date;
            for (NSURL *entry in entries) {
                NSNumber *isDirectory = nil;
                [entry getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
                NSDate *expiry = AMCloudProjectRetryExpiry(entry);
                if (isDirectory.boolValue && expiry &&
                    [expiry compare:now] != NSOrderedDescending) {
                    [NSFileManager.defaultManager removeItemAtURL:entry error:nil];
                }
            }
        } @catch (NSException *exception) {
            AMCloudDiagnostic(@"cloud.project_download_cleanup_exception", @{
                @"exception": exception.name ?: @"unknown",
                @"reason": exception.reason ?: @"unknown"
            });
        }
    });
}

// A 865 handoff first copies a verified cloud download into app-owned storage.
// Keep the original download directory when that staging step fails so a user
// can retry and diagnostics can still identify the failing file.
static void AMCloudRetainProjectDownloadForRetry(NSURL *cleanupURL,
                                                 NSString *filename,
                                                 NSString *reason) {
    if (!AMCloudProjectDownloadDirectoryIsDirectChild(cleanupURL)) {
        AMCloudDiagnostic(@"cloud.project_download_retention_skipped", @{
            @"filename": filename ?: @"project.amproj",
            @"reason": reason ?: @"invalid_cleanup_directory"
        });
        return;
    }
    NSDate *expiresAt = [NSDate dateWithTimeIntervalSinceNow:AMCloudProjectRetryRetention];
    NSDictionary *marker = @{
        @"expiresAt": expiresAt,
        @"filename": filename ?: @"project.amproj",
        @"reason": reason ?: @"handoff_failed"
    };
    NSData *markerData = [NSPropertyListSerialization dataWithPropertyList:marker
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    NSURL *markerURL = [cleanupURL URLByAppendingPathComponent:
        AMCloudProjectRetryMarkerFilename isDirectory:NO];
    BOOL markerWritten = markerData && [markerData writeToURL:markerURL
                                                        options:NSDataWritingAtomic
                                                          error:nil];
    AMCloudDiagnostic(@"cloud.project_download_retained", @{
        @"filename": filename ?: @"project.amproj",
        @"reason": reason ?: @"handoff_failed",
        @"retention_seconds": @(AMCloudProjectRetryRetention),
        @"marker_written": @(markerWritten)
    });
    if (!markerWritten) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                  (int64_t)(AMCloudProjectRetryRetention * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDate *currentExpiry = AMCloudProjectRetryExpiry(cleanupURL);
        if (!currentExpiry || [currentExpiry compare:NSDate.date] == NSOrderedDescending) {
            return;
        }
        NSError *cleanupError = nil;
        if (![NSFileManager.defaultManager removeItemAtURL:cleanupURL error:&cleanupError] &&
            cleanupError.code != NSFileNoSuchFileError) {
            AMCloudDiagnostic(@"cloud.project_download_retention_cleanup_failed", @{
                @"reason": cleanupError.localizedDescription ?: @"unknown"
            });
        }
    });
}

static dispatch_source_t AMCloudTrackDownloadTask(NSURLSessionDownloadTask *task,
                                                   long long fallbackTotal,
                                                   AMCloudDownloadProgress progress) {
    if (!task || !progress) return nil;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                      dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              200 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        long long total = task.countOfBytesExpectedToReceive;
        if (total <= 0) total = fallbackTotal;
        progress(MAX(0, task.countOfBytesReceived), MAX(0, total));
    });
    dispatch_resume(timer);
    return timer;
}

static void AMCloudAuthPerformSync(dispatch_block_t block) {
    if (!block) return;
    if (dispatch_get_specific(AMCloudAuthQueueKey)) {
        block();
    } else {
        dispatch_sync(AMCloudAuthQueue(), block);
    }
}

static void AMCloudAuthInitializeUnlocked(void) {
    if (AMCloudAuthInitialized) return;
    AMCloudAuthInitialized = YES;
    AMCloudPluginsSetAuthorizationGeneration(AMCloudAuthGeneration);
}

// Keychain 的访问组跟随签名团队：LCSign 换证书重签后旧 token 直接失联，
// 用户每次重装都被登出。token 镜像一份到 Library/（重装随数据迁移保留），
// Keychain 优先、文件兜底、读通后自愈回写。
static NSURL *AMCloudTokenMirrorURL(void) {
    NSURL *library = [NSFileManager.defaultManager
        URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    return [library URLByAppendingPathComponent:@"amproj-cloud-token"];
}

static void AMCloudWriteTokenMirror(NSString *token) {
    if (!token.length) return;
    NSURL *url = AMCloudTokenMirrorURL();
    [NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent
          withIntermediateDirectories:YES attributes:nil error:nil];
    [token writeToFile:url.path atomically:YES
           encoding:NSUTF8StringEncoding error:nil];
    [NSFileManager.defaultManager setAttributes:
        @{NSFilePosixPermissions: @0600} ofItemAtPath:url.path error:nil];
    // r90：登录凭据不进备份（防容器拷贝提取）。
    [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}

static NSString *AMCloudReadTokenMirror(void) {
    NSURL *url = AMCloudTokenMirrorURL();
    NSString *token = [NSString stringWithContentsOfURL:url
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    return token.length ? token : nil;
}

static void AMCloudReadAuthContext(NSString **token, uint64_t *generation,
                                   NSString **authorizationKey);
static void AMCloudQuietReauthAttempt(void);

// ── 授权心跳（24h TTL）────────────────────────────────────────
// 授权是导入导出与特效的唯一闸门（防二卖）。心跳语义：
//  · 登录/任一授权成功 → 记一次心跳；
//  · 心跳 24h 内 → 免网络放行（离线照常），并后台软续期；
//  · 心跳过期 → 必须实时续期，续期失败（你的服务器关停、后台停权限）
//    立即锁死导入导出与特效；未登录设备由插件系统天然锁死。
//  · 在线设备被停权限：后台软续期拿到明确拒绝时立刻锁，不等 TTL。
static const CFAbsoluteTime AMCloudAuthzHeartbeatTTL = 24.0 * 60.0 * 60.0;

static NSURL *AMCloudAuthzHeartbeatURL(void) {
    NSURL *library = [NSFileManager.defaultManager
        URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    return [library URLByAppendingPathComponent:@"amproj-authz-heartbeat"];
}

static CFAbsoluteTime AMCloudAuthzHeartbeatRead(void) {
    NSString *text = [NSString stringWithContentsOfURL:AMCloudAuthzHeartbeatURL()
        encoding:NSUTF8StringEncoding error:nil];
    return text.doubleValue;
}

static void AMCloudAuthzHeartbeatRefresh(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSString *value = [NSString stringWithFormat:@"%.3f", now];
    NSURL *url = AMCloudAuthzHeartbeatURL();
    [NSFileManager.defaultManager
        createDirectoryAtURL:url.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    [value writeToFile:url.path atomically:YES
        encoding:NSUTF8StringEncoding error:nil];
    AMCloudPluginsSetAuthorizationExpiry(now + AMCloudAuthzHeartbeatTTL);
}

static BOOL AMCloudAuthzHeartbeatFresh(void) {
    CFAbsoluteTime beat = AMCloudAuthzHeartbeatRead();
    return beat > 0 &&
        (CFAbsoluteTimeGetCurrent() - beat) < AMCloudAuthzHeartbeatTTL;
}

// 锁：授权代数归零 → 插件的代数校验全部失败，特效立即不可用。不销毁已装
// 状态，续期成功后按原代数恢复。
static void AMCloudLapsePluginAuthorization(void) {
    AMCloudPluginsSetAuthorizationExpiry(0);
    AMCloudPluginsSetAuthorizationGeneration(0);
}

static void AMCloudRestorePluginAuthorization(void) {
    NSString *token = nil;
    NSString *key = nil;
    uint64_t generation = 0;
    AMCloudReadAuthContext(&token, &generation, &key);
    if (!token.length) return;
    CFAbsoluteTime beat = AMCloudAuthzHeartbeatRead();
    if (beat > 0) {
        AMCloudPluginsSetAuthorizationExpiry(beat + AMCloudAuthzHeartbeatTTL);
    }
    AMCloudPluginsSetAuthorizationGeneration(generation);
    if (!AMEditorPerformanceIsEditorActive() || !AMCloudPluginsCurrentState()) {
        AMCloudPluginsRestoreInstalledReleaseForAuthorization(key, generation);
    } else {
        // 保留不重读磁盘 state/目录的性能优化，但异步恢复被后台清理过的原路径 serving 文件，
        // 避免「后台 wipe -> TTL 过期回前台被拒 -> 静默续权热恢复」后原生缓存的图标 URL 失效。
        AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(generation, YES);
    }
}

// 心跳执法：启动/回前台/定时调用。过期先锁再静默续期，成功自动恢复；
// 编辑器活跃且插件已在内存激活时，跳过主线程同步磁盘恢复，但仍保留过期断权、原路径 serving 恢复与静默撤权核验。
static void AMCloudEnforceAuthzHeartbeat(BOOL allowRemoteRefresh) {
    NSString *token = nil;
    uint64_t generation = 0;
    NSString *key = nil;
    AMCloudReadAuthContext(&token, &generation, &key);
    if (!token.length) return;
    CFAbsoluteTime beat = AMCloudAuthzHeartbeatRead();
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (beat > 0 && (now - beat) < AMCloudAuthzHeartbeatTTL) {
        AMCloudPluginsSetAuthorizationExpiry(beat + AMCloudAuthzHeartbeatTTL);
        if (!AMEditorPerformanceIsEditorActive() || !AMCloudPluginsCurrentState()) {
            AMCloudPluginsRestoreInstalledReleaseForAuthorization(key, generation);
        } else {
            AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(generation, YES);
        }
        if (allowRemoteRefresh) AMCloudQuietReauthAttempt();
        return;
    }
    AMCloudLapsePluginAuthorization();
    if (allowRemoteRefresh) AMCloudQuietReauthAttempt();
}

static void AMCloudEnforceForegroundAuthzHeartbeat(void) {
    static CFAbsoluteTime lastHeartbeatEnforce = 0;
    CFAbsoluteTime enforceNow = CFAbsoluteTimeGetCurrent();
    BOOL expired = !AMCloudAuthzHeartbeatFresh();
    // 心跳已过期时绝不受 300s 节流延迟，立即断权并触发静默续期；
    // 心跳有效时按 300s 周期执行轻量远端续权/撤权核验。
    if (expired || (enforceNow - lastHeartbeatEnforce) > 300.0) {
        lastHeartbeatEnforce = enforceNow;
        AMCloudEnforceAuthzHeartbeat(YES);
    }
}

static BOOL AMCloudWriteTokenUnlocked(NSString *token);

// token 读写都走 securityd 同步调用，且 blatantsPatch 会拦 SecItem*：LCSign
// 重签后 Keychain 访问组失联，旧逻辑每次读都做一次 SecItemAdd 自愈回写，
// 场景切换（截图切 app 等）的 10 秒看门狗预算被它烧光——真机 309 崩溃栈
// 顶就是 SecItemAdd。修法：进程内缓存 token（读不再进 Keychain）；自愈回写
// 整个进程最多调度一次且放在后台执行；Keychain 写失败一次即永久降级为纯
// 镜像存储。全部状态只在 auth queue 上访问。
static NSString *AMCloudCachedToken = nil;
static BOOL AMCloudTokenCacheLoaded = NO;
static BOOL AMCloudMirrorHealScheduled = NO;
static BOOL AMCloudKeychainWriteAvailable = YES;

static NSString *AMCloudReadTokenUnlocked(void) {
    if (AMCloudTokenCacheLoaded) return AMCloudCachedToken;
    AMCloudTokenCacheLoaded = YES;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: AMCloudKeychainService,
        (__bridge id)kSecAttrAccount: AMCloudKeychainAccount,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result) {
        NSData *data = CFBridgingRelease(result);
        NSString *token = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (token.length) {
            AMCloudCachedToken = token;
            return token;
        }
    }
    // Keychain 因重签换团队失联时的兜底：从 Library 镜像恢复。回写 Keychain
    // 只做一次、且不在读路径上同步执行——SecItemAdd 可能被破解层拖住数秒。
    NSString *mirrored = AMCloudReadTokenMirror();
    if (mirrored.length) {
        AMCloudCachedToken = mirrored;
        if (!AMCloudMirrorHealScheduled) {
            AMCloudMirrorHealScheduled = YES;
            NSString *healToken = [mirrored copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                AMCloudAuthPerformSync(^{
                    if (!AMCloudKeychainWriteAvailable) return;
                    BOOL healed = AMCloudWriteTokenUnlocked(healToken);
                    if (!healed) AMCloudKeychainWriteAvailable = NO;
                    AMCloudDiagnostic(@"cloud.token.restored_from_mirror", @{
                        @"keychain_written": @(healed)
                    });
                });
            });
        }
    }
    return mirrored;
}

static BOOL AMCloudWriteTokenUnlocked(NSString *token) {
    NSData *data = [token dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *identity = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: AMCloudKeychainService,
        (__bridge id)kSecAttrAccount: AMCloudKeychainAccount
    };
    NSDictionary *values = @{
        (__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrAccessible:
            (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    };
    OSStatus status = errSecSuccess;
    if (AMCloudKeychainWriteAvailable) {
        status = SecItemUpdate((__bridge CFDictionaryRef)identity,
                               (__bridge CFDictionaryRef)values);
        if (status == errSecItemNotFound) {
            NSMutableDictionary *insert = [identity mutableCopy];
            [insert addEntriesFromDictionary:values];
            status = SecItemAdd((__bridge CFDictionaryRef)insert, NULL);
        }
        if (status != errSecSuccess) {
            // Keychain 写在本签名环境下不可用（访问组失联/被破解层拖死），
            // 降级为纯镜像存储，后续写不再碰 securityd。
            AMCloudKeychainWriteAvailable = NO;
        }
    }
    AMCloudWriteTokenMirror(token);
    AMCloudCachedToken = token;
    AMCloudTokenCacheLoaded = YES;
    return status == errSecSuccess || !AMCloudKeychainWriteAvailable;
}

static OSStatus AMCloudDeleteTokenUnlocked(void) {
    AMCloudCachedToken = nil;
    AMCloudTokenCacheLoaded = YES;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: AMCloudKeychainService,
        (__bridge id)kSecAttrAccount: AMCloudKeychainAccount
    };
    if (!AMCloudKeychainWriteAvailable) return errSecSuccess;
    return SecItemDelete((__bridge CFDictionaryRef)query);
}

static NSString *AMCloudDeviceIdentifier(void);

// 插件目录状态绑定"稳定密钥"：过去绑 SHA256(会话token)，而 token 随登录/
// 心跳轮换——每次轮换都把已装目录判无效→清空→全量重下（老版本用户
// "一直循环下载"的根因，日志里单 IP 下载数万次）。改由设备标识派生，
// 登录态变化不再清目录。
static NSString *AMCloudStablePluginAuthorizationKey(void) {
    NSString *deviceId = AMCloudDeviceIdentifier();
    if (!deviceId.length) deviceId = @"unknown-device";
    NSData *data = [[NSString stringWithFormat:@"amproj-plugin-v1:%@", deviceId]
        dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

static NSString *AMCloudTokenAuthorizationKey(NSString *token) {
    if (!token.length) return @"";
    NSData *data = [token dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

static void AMCloudReadAuthContext(NSString **token, uint64_t *generation,
                                   NSString **authorizationKey) {
    __block NSString *currentToken = nil;
    __block uint64_t currentGeneration = 0;
    AMCloudAuthPerformSync(^{
        AMCloudAuthInitializeUnlocked();
        currentToken = AMCloudReadTokenUnlocked();
        currentGeneration = AMCloudAuthGeneration;
    });
    if (token) *token = currentToken;
    if (generation) *generation = currentGeneration;
    // 插件目录状态用稳定密钥（设备派生）：token 轮换不再使已装目录失效。
    if (authorizationKey) *authorizationKey = AMCloudStablePluginAuthorizationKey();
}

static NSString *AMCloudReadToken(void) {
    NSString *token = nil;
    AMCloudReadAuthContext(&token, NULL, NULL);
    return token;
}

static BOOL AMCloudAuthMatches(NSString *token, uint64_t generation) {
    __block BOOL matches = NO;
    AMCloudAuthPerformSync(^{
        AMCloudAuthInitializeUnlocked();
        NSString *currentToken = AMCloudReadTokenUnlocked();
        matches = AMCloudAuthGeneration == generation &&
            ((token.length && [currentToken isEqualToString:token]) ||
             (!token.length && !currentToken.length));
    });
    return matches;
}

static BOOL AMCloudCommitIfAuthMatches(NSString *token, uint64_t generation,
                                       dispatch_block_t commit) {
    __block BOOL committed = NO;
    AMCloudAuthPerformSync(^{
        AMCloudAuthInitializeUnlocked();
        if (AMCloudAuthGeneration != generation ||
            ![AMCloudReadTokenUnlocked() isEqualToString:token]) return;
        commit();
        committed = YES;
    });
    return committed;
}

static void AMCloudPostTokenChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:AMCloudTokenChangedNotification object:nil];
    });
}

static void AMCloudCleanupPluginsForAuth(NSString *token, uint64_t generation) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AMCloudPluginsRemoveAllIf(^BOOL{
            return AMCloudAuthMatches(token, generation);
        });
    });
}

static BOOL AMCloudWriteToken(NSString *token) {
    if (!token.length) return NO;
    __block BOOL stored = NO;
    __block BOOL changed = NO;
    __block uint64_t generation = 0;
    AMCloudAuthPerformSync(^{
        AMCloudAuthInitializeUnlocked();
        NSString *previousToken = AMCloudReadTokenUnlocked();
        stored = AMCloudWriteTokenUnlocked(token);
        changed = stored && ![previousToken isEqualToString:token];
        if (changed) {
            generation = ++AMCloudAuthGeneration;
            AMCloudPluginsSetAuthorizationGeneration(generation);
        }
    });
    if (changed) {
        AMCloudPostTokenChanged();
        AMCloudCleanupPluginsForAuth(token, generation);
    }
    return stored;
}

static BOOL AMCloudDeleteTokenMatching(NSString *expectedToken, BOOL requireMatch) {
    __block BOOL matched = NO;
    __block BOOL hadToken = NO;
    __block BOOL deleted = NO;
    __block OSStatus deleteStatus = errSecSuccess;
    __block uint64_t generation = 0;
    AMCloudAuthPerformSync(^{
        AMCloudAuthInitializeUnlocked();
        NSString *currentToken = AMCloudReadTokenUnlocked();
        matched = !requireMatch ||
            (expectedToken.length && [currentToken isEqualToString:expectedToken]);
        if (!matched) return;
        hadToken = currentToken.length > 0;
        if (hadToken) {
            deleteStatus = AMCloudDeleteTokenUnlocked();
            deleted = deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound;
            if (!deleted) return;
            generation = ++AMCloudAuthGeneration;
            AMCloudPluginsSetAuthorizationGeneration(generation);
        } else {
            deleted = YES;
            generation = AMCloudAuthGeneration;
        }
    });
    if (!matched || !deleted) {
        if (matched && deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound) {
            AMCloudDiagnostic(@"cloud.token.delete_failed", @{ @"status": @(deleteStatus) });
        }
        return NO;
    }
    if (hadToken) AMCloudPostTokenChanged();
    AMCloudCleanupPluginsForAuth(nil, generation);
    return YES;
}

static void AMCloudDeleteToken(void) {
    AMCloudDeleteTokenMatching(nil, NO);
}

static void AMCloudInvalidateToken(NSString *token) {
    if (!token.length) return;
    AMCloudDeleteTokenMatching(token, YES);
}

static void AMCloudInvalidateTokenForRequest(NSURLRequest *request) {
    NSString *authorization = [request valueForHTTPHeaderField:@"Authorization"];
    NSString *prefix = @"Bearer ";
    if (![authorization hasPrefix:prefix]) return;
    AMCloudInvalidateToken([authorization substringFromIndex:prefix.length]);
}

static BOOL AMCloudIsValidDeviceIdentifier(NSString *identifier) {
    if (![identifier isKindOfClass:NSString.class] || !identifier.length) return NO;
    NSUUID *UUID = [[NSUUID alloc] initWithUUIDString:identifier];
    return UUID != nil;
}

// 设备 ID 与登录 token 一样受重签换访问组影响：Keychain 读不到时从
// Library 镜像恢复，新生成时同步写镜像，保证服务器端"绑定设备"不漂移。
static NSURL *AMCloudDeviceMirrorURL(void) {
    NSURL *library = [NSFileManager.defaultManager
        URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    return [library URLByAppendingPathComponent:@"amproj-device-id"];
}

static NSString *AMCloudReadDeviceMirror(void) {
    return [NSString stringWithContentsOfURL:AMCloudDeviceMirrorURL()
                                    encoding:NSUTF8StringEncoding error:nil];
}

static void AMCloudWriteDeviceMirror(NSString *identifier) {
    if (!identifier.length) return;
    NSURL *url = AMCloudDeviceMirrorURL();
    [identifier writeToFile:url.path atomically:YES
                   encoding:NSUTF8StringEncoding error:nil];
    [NSFileManager.defaultManager setAttributes:
        @{NSFilePosixPermissions: @0600} ofItemAtPath:url.path error:nil];
}

static NSString *AMCloudDeviceIdentifier(void) {
    static NSString *cachedIdentifier = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *identity = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: AMCloudKeychainService,
            (__bridge id)kSecAttrAccount: AMCloudDeviceKeychainAccount
        };
        NSMutableDictionary *query = [identity mutableCopy];
        [query addEntriesFromDictionary:@{
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
        }];
        CFTypeRef result = NULL;
        OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (status == errSecSuccess && result) {
            NSData *data = CFBridgingRelease(result);
            NSString *stored = [[NSString alloc] initWithData:data
                                                      encoding:NSUTF8StringEncoding];
            if (AMCloudIsValidDeviceIdentifier(stored)) {
                NSUUID *storedUUID = [[NSUUID alloc] initWithUUIDString:stored];
                cachedIdentifier = storedUUID.UUIDString.lowercaseString;
                AMCloudWriteDeviceMirror(cachedIdentifier);
                return;
            }
        } else if (status != errSecItemNotFound) {
            if (result) CFRelease(result);
            AMCloudDiagnostic(@"cloud.device_id.read_failed", @{
                @"status": @(status)
            });
        }
        // Keychain 失联（重签换访问组）时从镜像恢复，避免设备绑定漂移。
        NSString *mirrored = AMCloudReadDeviceMirror();
        if (AMCloudIsValidDeviceIdentifier(mirrored)) {
            NSData *data = [mirrored dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *values = @{
                (__bridge id)kSecValueData: data,
                (__bridge id)kSecAttrAccessible:
                    (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            };
            NSMutableDictionary *insert = [identity mutableCopy];
            [insert addEntriesFromDictionary:values];
            OSStatus restoreStatus = SecItemAdd((__bridge CFDictionaryRef)insert, NULL);
            if (restoreStatus == errSecDuplicateItem) {
                restoreStatus = SecItemUpdate((__bridge CFDictionaryRef)identity,
                                              (__bridge CFDictionaryRef)values);
            }
            if (restoreStatus == errSecSuccess) {
                cachedIdentifier = mirrored.lowercaseString;
                return;
            }
        }

        NSString *candidate = NSUUID.UUID.UUIDString.lowercaseString;
        NSData *data = [candidate dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *values = @{
            (__bridge id)kSecValueData: data,
            (__bridge id)kSecAttrAccessible:
                (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        };
        OSStatus writeStatus = errSecSuccess;
        if (status == errSecSuccess) {
            writeStatus = SecItemUpdate((__bridge CFDictionaryRef)identity,
                                        (__bridge CFDictionaryRef)values);
        } else {
            NSMutableDictionary *insert = [identity mutableCopy];
            [insert addEntriesFromDictionary:values];
            writeStatus = SecItemAdd((__bridge CFDictionaryRef)insert, NULL);
            if (writeStatus == errSecDuplicateItem) {
                writeStatus = SecItemUpdate((__bridge CFDictionaryRef)identity,
                                            (__bridge CFDictionaryRef)values);
            }
        }
        if (writeStatus == errSecSuccess) {
            cachedIdentifier = candidate;
        } else {
            AMCloudDiagnostic(@"cloud.device_id.write_failed", @{
                @"status": @(writeStatus)
            });
        }
        if (cachedIdentifier.length) {
            AMCloudWriteDeviceMirror(cachedIdentifier);
        }
    });
    return cachedIdentifier;
}

static BOOL AMCloudIsTrustedAccountURL(NSURL *URL) {
    if (![URL isKindOfClass:NSURL.class]) return NO;
    BOOL defaultPort = !URL.port || URL.port.integerValue == 443;
    return [URL.scheme.lowercaseString isEqualToString:@"https"] &&
        [URL.host.lowercaseString isEqualToString:@"am.meowcr.cn"] &&
        !URL.user.length && !URL.password.length && defaultPort;
}

static NSString *AMCloudDeviceName(void) {
    NSString *name = UIDevice.currentDevice.name;
    return name.length ? name : (UIDevice.currentDevice.model ?: @"iOS Device");
}

static NSString *AMCloudSHA256(NSURL *URL, NSError **error) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:URL];
    if (!stream) {
        if (error) *error = AMCloudError(1, @"无法读取项目包");
        return nil;
    }
    [stream open];
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    uint8_t buffer[256 * 1024];
    NSInteger count = 0;
    while ((count = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        CC_SHA256_Update(&context, buffer, (CC_LONG)count);
    }
    NSError *streamError = stream.streamError;
    [stream close];
    if (count < 0 || streamError) {
        if (error) *error = streamError ?: AMCloudError(2, @"读取项目包失败");
        return nil;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString *AMCloudSafeFilename(NSString *name) {
    NSString *filename = name.lastPathComponent;
    if (!filename.length) filename = @"project.amproj";
    filename = [filename stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    filename = [filename stringByReplacingOccurrencesOfString:@"\\" withString:@"_"];
    NSString *extension = filename.pathExtension.lowercaseString;
    if (![extension isEqualToString:@"amproj"] && ![extension isEqualToString:@"xml"]) {
        filename = [filename stringByAppendingPathExtension:@"amproj"];
    }
    return filename;
}

static NSString *AMCloudUploadHeaderFilename(NSString *name) {
    NSString *filename = AMCloudSafeFilename(name);
    return [filename canBeConvertedToEncoding:NSASCIIStringEncoding]
        ? filename : [@"project" stringByAppendingPathExtension:filename.pathExtension];
}

// 只重试幂等下载的瞬时断连；校验错误、HTTP 错误和取消均不自动重试。
static BOOL AMCloudShouldRetryProjectDownload(NSError *error, NSUInteger attempt) {
    return attempt == 0 && [error.domain isEqualToString:NSURLErrorDomain] &&
        (error.code == NSURLErrorNetworkConnectionLost || error.code == NSURLErrorTimedOut);
}

// 下载校验和弹窗关闭都可能让出执行权；交给导入器前必须再次核对身份。
static BOOL AMCloudValidateProjectDownloadContext(NSDictionary *download,
                                                  NSString *token, uint64_t generation) {
    if (AMCloudAuthMatches(token, generation)) return YES;
    NSURL *directory = [download[@"cleanupURL"] isKindOfClass:NSURL.class]
        ? download[@"cleanupURL"] : nil;
    if (AMCloudProjectDownloadDirectoryIsDirectChild(directory)) {
        [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
    }
    return NO;
}

static NSString *AMCloudByteText(long long bytes) {
    NSByteCountFormatter *formatter = [NSByteCountFormatter new];
    formatter.countStyle = NSByteCountFormatterCountStyleFile;
    return [formatter stringFromByteCount:MAX(0, bytes)];
}

static NSString *AMCloudDateText(NSNumber *timestamp) {
    if (![timestamp isKindOfClass:NSNumber.class] || timestamp.longLongValue <= 0) return @"";
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm";
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp.doubleValue]];
}

static void AMCloudAfterAlertAction(dispatch_block_t block) {
    if (!block) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), block);
}

static UIViewController *AMCloudTopController(UIViewController *base) {
    UIViewController *controller = base;
    if (controller && !controller.viewIfLoaded.window) {
        controller = nil;
    }
    if (!controller) {
        UIWindow *fallbackWindow = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class] ||
                scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) {
                    controller = window.rootViewController;
                    break;
                }
                if (!fallbackWindow && !window.hidden && window.alpha > 0.01 &&
                    window.windowLevel == UIWindowLevelNormal) {
                    fallbackWindow = window;
                }
            }
            if (controller) break;
        }
        if (!controller) controller = fallbackWindow.rootViewController;
    }
    NSMutableSet<NSValue *> *visited = [NSMutableSet set];
    while (controller) {
        NSValue *identity = [NSValue valueWithPointer:(__bridge const void *)controller];
        if ([visited containsObject:identity]) break;
        [visited addObject:identity];
        UIViewController *next = controller.presentedViewController;
        if (!next && [controller isKindOfClass:UINavigationController.class]) {
            next = ((UINavigationController *)controller).visibleViewController;
        }
        if (!next && [controller isKindOfClass:UITabBarController.class]) {
            next = ((UITabBarController *)controller).selectedViewController;
        }
        if (!next || !next.viewIfLoaded.window) break;
        controller = next;
    }
    return controller.viewIfLoaded.window ? controller : nil;
}

static NSDictionary *AMCloudEnvelope(NSData *data, NSHTTPURLResponse *response,
                                     NSError **error) {
    NSDictionary *json = nil;
    if (data.length) {
        id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([value isKindOfClass:NSDictionary.class]) json = value;
    }
    NSInteger status = response.statusCode;
    NSNumber *code = [json[@"code"] isKindOfClass:NSNumber.class] ? json[@"code"] : nil;
    if (status < 200 || status >= 300) {
        NSString *message = [json[@"message"] isKindOfClass:NSString.class]
            ? json[@"message"] : nil;
        if (!message.length) message = [NSHTTPURLResponse localizedStringForStatusCode:status];
        if (error) *error = AMCloudError(status, message);
        return nil;
    }
    if (![json isKindOfClass:NSDictionary.class] || !code) {
        if (error) *error = AMCloudError(3, @"云服务返回了无效数据");
        return nil;
    }
    if (code.integerValue != 0) {
        NSString *message = [json[@"message"] isKindOfClass:NSString.class]
            ? json[@"message"] : @"云服务请求失败";
        if (error) *error = AMCloudError(code.integerValue, message);
        return nil;
    }
    id payload = json[@"data"];
    return [payload isKindOfClass:NSDictionary.class] ? payload : @{};
}

@interface AMCloudClient : NSObject
@property(nonatomic, strong) NSURLSession *session;
- (void)loginUsername:(NSString *)username password:(NSString *)password
             nickname:(NSString *)nickname registerAccount:(BOOL)registerAccount
           completion:(AMCloudResult)completion;
- (void)loadMe:(AMCloudResult)completion;
- (void)loadAvatarURL:(NSURL *)URL completion:(void (^)(NSData *data, NSError *error))completion;
- (void)logout:(AMCloudResult)completion;
- (void)activateIOSSession:(AMCloudResult)completion;
- (void)authorizeFeature:(NSString *)feature completion:(AMCloudResult)completion;
- (void)loadPluginManifest:(AMCloudResult)completion;
- (void)downloadPluginRelease:(NSDictionary *)release
                      progress:(AMCloudDownloadProgress)progress
                    completion:(AMCloudResult)completion;
- (void)downloadPluginItem:(NSDictionary *)plugin
                   progress:(AMCloudDownloadProgress)progress
                 completion:(AMCloudResult)completion;
- (void)loadProjects:(AMCloudResult)completion;
- (void)createProject:(NSString *)title completion:(AMCloudResult)completion;
- (void)uploadFile:(NSURL *)fileURL projectID:(NSString *)projectID
          filename:(NSString *)filename completion:(AMCloudResult)completion;
- (void)downloadProject:(NSDictionary *)project completion:(AMCloudResult)completion;
- (void)downloadProject:(NSDictionary *)project request:(NSURLRequest *)request
               attempt:(NSUInteger)attempt authToken:(NSString *)token
            generation:(uint64_t)generation completion:(AMCloudResult)completion;
- (void)loadVersions:(NSString *)projectID completion:(AMCloudResult)completion;
- (void)restoreProject:(NSString *)projectID versionID:(NSString *)versionID
             completion:(AMCloudResult)completion;
- (void)deleteProject:(NSString *)projectID completion:(AMCloudResult)completion;
@end

@implementation AMCloudClient

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *configuration =
            [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 60;
        configuration.timeoutIntervalForResource = 15 * 60;
        configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        configuration.HTTPAdditionalHeaders = @{ @"Accept": @"application/json" };
        _session = [NSURLSession sessionWithConfiguration:configuration];
    }
    return self;
}

- (NSMutableURLRequest *)requestMethod:(NSString *)method path:(NSString *)path
                                  body:(NSDictionary *)body authenticated:(BOOL)authenticated
                                 error:(NSError **)error {
    NSURL *URL = [NSURL URLWithString:[AMCloudAPIBase stringByAppendingString:path ?: @""]];
    if (!URL) {
        if (error) *error = AMCloudError(4, @"云服务地址无效");
        return nil;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = method;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSString *deviceIdentifier = AMCloudDeviceIdentifier();
    if (!deviceIdentifier.length) {
        if (error) {
            *error = AMCloudError(21,
                @"无法安全保存此设备标识，请解锁设备后重新打开应用");
        }
        return nil;
    }
    [request setValue:@"ios" forHTTPHeaderField:@"X-AM-Platform"];
    [request setValue:deviceIdentifier forHTTPHeaderField:@"X-AM-Device-ID"];
    AMClientReleaseAddHeaders(request);
    if (authenticated) {
        NSString *token = AMCloudReadToken();
        if (!token.length) {
            if (error) *error = AMCloudError(401, @"请先登录猫鹤账户");
            return nil;
        }
        [request setValue:[@"Bearer " stringByAppendingString:token]
       forHTTPHeaderField:@"Authorization"];
    }
    if (body) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:error];
        if (!data) return nil;
        request.HTTPBody = data;
        [request setValue:@"application/json; charset=utf-8"
       forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"%lu", (unsigned long)data.length]
       forHTTPHeaderField:@"Content-Length"];
    }
    return request;
}

- (void)performMethod:(NSString *)method path:(NSString *)path
                  body:(NSDictionary *)body authenticated:(BOOL)authenticated
            completion:(AMCloudResult)completion {
    NSError *requestError = nil;
    NSMutableURLRequest *request = [self requestMethod:method path:path body:body
                                          authenticated:authenticated error:&requestError];
    if (!request) {
        AMCloudCompleteOnMain(completion, nil, requestError);
        return;
    }
    [[self.session dataTaskWithRequest:request
                    completionHandler:^(NSData *data, NSURLResponse *rawResponse,
                                        NSError *networkError) {
        if (networkError) {
            AMCloudCompleteOnMain(completion, nil, networkError);
            return;
        }
        NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)rawResponse : nil;
        AMClientReleaseHandleResponse(rawResponse, data);
        NSError *responseError = nil;
        NSDictionary *payload = AMCloudEnvelope(data, response, &responseError);
        if (response.statusCode == 401 && authenticated) {
            AMCloudInvalidateTokenForRequest(request);
        }
        AMCloudCompleteOnMain(completion, payload, responseError);
    }] resume];
}

- (void)loginUsername:(NSString *)username password:(NSString *)password
             nickname:(NSString *)nickname registerAccount:(BOOL)registerAccount
           completion:(AMCloudResult)completion {
    NSString *deviceIdentifier = AMCloudDeviceIdentifier();
    if (!deviceIdentifier.length) {
        AMCloudCompleteOnMain(completion, nil, AMCloudError(21,
            @"无法安全保存此设备标识，请解锁设备后重新打开应用"));
        return;
    }
    NSMutableDictionary *body = [@{
        @"username": username ?: @"",
        @"password": password ?: @"",
        @"platform": @"ios",
        @"device_id": deviceIdentifier,
        @"device_name": AMCloudDeviceName()
    } mutableCopy];
    if (registerAccount) body[@"nickname"] = nickname.length ? nickname : username ?: @"";
    NSString *path = registerAccount ? @"/auth/register" : @"/auth/login";
    [self performMethod:@"POST" path:path body:body authenticated:NO
             completion:^(NSDictionary *data, NSError *error) {
        NSString *token = [data[@"token"] isKindOfClass:NSString.class] ? data[@"token"] : nil;
        if (!error && !token.length) error = AMCloudError(5, @"登录响应中没有令牌");
        if (!error && !AMCloudWriteToken(token)) error = AMCloudError(6, @"无法安全保存登录状态");
        if (completion) completion(data, error);
    }];
}

- (void)loadMe:(AMCloudResult)completion {
    [self performMethod:@"GET" path:@"/user/me" body:nil authenticated:YES completion:completion];
}

- (void)loadAvatarURL:(NSURL *)URL completion:(void (^)(NSData *data, NSError *error))completion {
    if (!URL || ![[URL.scheme lowercaseString] isEqualToString:@"https"]) {
        AMCloudCompleteOnMain(^(id data, NSError *error) {
            if (completion) completion(data, error);
        }, nil, AMCloudError(4, @"头像地址无效"));
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    request.timeoutInterval = 20;
    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data,
        NSURLResponse *rawResponse, NSError *error) {
        NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)rawResponse : nil;
        if (!error && (response.statusCode < 200 || response.statusCode >= 300)) {
            error = AMCloudError(response.statusCode, @"头像下载失败");
        }
        if (!error && (!data.length || data.length > 5 * 1024 * 1024)) {
            error = AMCloudError(4, @"头像文件无效或过大");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(error ? nil : data, error);
        });
    }] resume];
}

- (void)logout:(AMCloudResult)completion {
    NSString *logoutToken = AMCloudReadToken();
    [self performMethod:@"POST" path:@"/auth/logout" body:@{}
          authenticated:YES completion:^(id data, NSError *error) {
        AMCloudInvalidateToken(logoutToken);
        if (completion) completion(data, error);
    }];
}

- (void)activateIOSSession:(AMCloudResult)completion {
    NSString *deviceIdentifier = AMCloudDeviceIdentifier();
    if (!deviceIdentifier.length) {
        AMCloudCompleteOnMain(completion, nil, AMCloudError(21,
            @"无法安全保存此设备标识，请解锁设备后重新打开应用"));
        return;
    }
    [self performMethod:@"POST" path:@"/ios/session/activate" body:@{
        @"platform": @"ios",
        @"device_id": deviceIdentifier,
        @"device_name": AMCloudDeviceName()
    } authenticated:YES completion:completion];
}

- (void)authorizeFeature:(NSString *)feature completion:(AMCloudResult)completion {
    [self performMethod:@"POST" path:@"/ios/authorize"
                   body:@{ @"feature": feature ?: @"" }
          authenticated:YES completion:completion];
}

- (void)loadProjects:(AMCloudResult)completion {
    [self performMethod:@"GET" path:@"/cloud/projects" body:nil
          authenticated:YES completion:completion];
}

- (void)createProject:(NSString *)title completion:(AMCloudResult)completion {
    [self performMethod:@"POST" path:@"/cloud/projects"
                   body:@{ @"title": title ?: @"未命名工程" }
          authenticated:YES completion:completion];
}

- (void)uploadFile:(NSURL *)fileURL projectID:(NSString *)projectID
          filename:(NSString *)filename completion:(AMCloudResult)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *hashError = nil;
        NSString *sha256 = AMCloudSHA256(fileURL, &hashError);
        NSNumber *size = nil;
        [fileURL getResourceValue:&size forKey:NSURLFileSizeKey error:&hashError];
        if (!sha256.length || size.unsignedLongLongValue == 0 || hashError) {
            AMCloudCompleteOnMain(completion, nil,
                hashError ?: AMCloudError(7, @"项目包为空或不可读取"));
            return;
        }
        NSString *path = [NSString stringWithFormat:@"/cloud/projects/%@/upload", projectID];
        NSError *requestError = nil;
        NSMutableURLRequest *request = [self requestMethod:@"POST" path:path body:nil
                                              authenticated:YES error:&requestError];
        if (!request) {
            AMCloudCompleteOnMain(completion, nil, requestError);
            return;
        }
        request.timeoutInterval = 15 * 60;
        [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
        [request setValue:size.stringValue forHTTPHeaderField:@"Content-Length"];
        [request setValue:AMCloudUploadHeaderFilename(filename)
       forHTTPHeaderField:@"X-AMProj-Filename"];
        [request setValue:sha256 forHTTPHeaderField:@"X-AMProj-SHA256"];
        [[self.session uploadTaskWithRequest:request fromFile:fileURL
                          completionHandler:^(NSData *data, NSURLResponse *rawResponse,
                                              NSError *networkError) {
            if (networkError) {
                AMCloudCompleteOnMain(completion, nil, networkError);
                return;
            }
            NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
                ? (NSHTTPURLResponse *)rawResponse : nil;
            NSError *responseError = nil;
            NSDictionary *payload = AMCloudEnvelope(data, response, &responseError);
            if (response.statusCode == 401) {
                AMCloudInvalidateTokenForRequest(request);
            }
            AMCloudCompleteOnMain(completion, payload, responseError);
        }] resume];
    });
}

- (void)downloadProject:(NSDictionary *)project completion:(AMCloudResult)completion {
    NSString *projectID = [project[@"id"] isKindOfClass:NSString.class] ? project[@"id"] : nil;
    NSDictionary *version = [project[@"currentVersion"] isKindOfClass:NSDictionary.class]
        ? project[@"currentVersion"] : nil;
    if (!projectID.length || !version) {
        AMCloudCompleteOnMain(completion, nil, AMCloudError(8, @"该云工程还没有可下载版本"));
        return;
    }
    NSString *path = [NSString stringWithFormat:@"/cloud/projects/%@/download", projectID];
    NSString *token = nil;
    uint64_t generation = 0;
    AMCloudReadAuthContext(&token, &generation, NULL);
    NSError *requestError = nil;
    NSMutableURLRequest *request = [self requestMethod:@"GET" path:path body:nil
                                          authenticated:YES error:&requestError];
    if (!request) {
        AMCloudCompleteOnMain(completion, nil, requestError);
        return;
    }
    [self downloadProject:project request:request attempt:0 authToken:token
              generation:generation completion:completion];
}

- (void)downloadProject:(NSDictionary *)project request:(NSURLRequest *)request
               attempt:(NSUInteger)attempt authToken:(NSString *)token
            generation:(uint64_t)generation completion:(AMCloudResult)completion {
    if (!AMCloudAuthMatches(token, generation)) {
        AMCloudCompleteOnMain(completion, nil, AMCloudError(401, @"账户已切换，请重新下载"));
        return;
    }
    NSDictionary *version = project[@"currentVersion"];
    [[self.session downloadTaskWithRequest:request
                         completionHandler:^(NSURL *temporaryURL, NSURLResponse *rawResponse,
                                             NSError *networkError) {
        NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)rawResponse : nil;
        if (!AMCloudAuthMatches(token, generation)) {
            AMCloudCompleteOnMain(completion, nil, AMCloudError(401, @"账户已切换，请重新下载"));
            return;
        }
        if (networkError) {
            AMCloudDiagnostic(@"cloud.project_download_failed", @{
                @"domain": networkError.domain ?: @"", @"code": @(networkError.code),
                @"attempt": @(attempt), @"stage": @"download"
            });
            if (AMCloudShouldRetryProjectDownload(networkError, attempt)) {
                // 保持同一请求和身份快照，延迟重试前再次核对账户。
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC),
                               dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    [self downloadProject:project request:request attempt:attempt + 1
                                authToken:token generation:generation completion:completion];
                });
                return;
            }
            AMCloudCompleteOnMain(completion, nil, networkError);
            return;
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
            if (response.statusCode == 401) {
                AMCloudInvalidateTokenForRequest(request);
            }
            NSData *errorData = temporaryURL ? [NSData dataWithContentsOfURL:temporaryURL] : nil;
            NSError *responseError = nil;
            AMCloudEnvelope(errorData, response, &responseError);
            AMCloudCompleteOnMain(completion, nil,
                responseError ?: AMCloudError(response.statusCode, @"下载云工程失败"));
            return;
        }
        if (!temporaryURL) {
            AMCloudCompleteOnMain(completion, nil,
                AMCloudError(9, @"云服务没有返回下载文件"));
            return;
        }
        NSString *headerSHA = [response valueForHTTPHeaderField:@"X-AMProj-SHA256"];
        NSString *expectedSHA = [headerSHA isKindOfClass:NSString.class] ? headerSHA : nil;
        if (!expectedSHA.length) {
            expectedSHA = [version[@"sha256"] isKindOfClass:NSString.class]
                ? version[@"sha256"] : nil;
        }
        NSError *hashError = nil;
        NSString *actualSHA = AMCloudSHA256(temporaryURL, &hashError);
        NSNumber *actualSize = nil;
        [temporaryURL getResourceValue:&actualSize forKey:NSURLFileSizeKey error:&hashError];
        NSNumber *listedSize = [version[@"sizeBytes"] isKindOfClass:NSNumber.class]
            ? version[@"sizeBytes"] : nil;
        NSString *listedSHA = [version[@"sha256"] isKindOfClass:NSString.class]
            ? version[@"sha256"] : nil;
        long long responseSize = response.expectedContentLength;
        BOOL canUseListedSize = responseSize < 0 && listedSize &&
            (!expectedSHA.length || !listedSHA.length ||
             [expectedSHA caseInsensitiveCompare:listedSHA] == NSOrderedSame);
        BOOL sizeMismatch = responseSize >= 0
            ? responseSize != actualSize.longLongValue
            : (canUseListedSize && listedSize.longLongValue != actualSize.longLongValue);
        if (hashError || !actualSHA.length ||
            (expectedSHA.length && [actualSHA caseInsensitiveCompare:expectedSHA] != NSOrderedSame) ||
            sizeMismatch) {
            AMCloudCompleteOnMain(completion, nil,
                hashError ?: AMCloudError(9, @"下载文件校验失败，请重新下载"));
            return;
        }
        if (!AMCloudAuthMatches(token, generation)) {
            AMCloudCompleteOnMain(completion, nil, AMCloudError(401, @"账户已切换，请重新下载"));
            return;
        }
        NSURL *support = [NSFileManager.defaultManager URLsForDirectory:
            NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *directory = [[support URLByAppendingPathComponent:AMCloudProjectDownloadRootDirectory
                                                     isDirectory:YES]
            URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSError *fileError = nil;
        if (![NSFileManager.defaultManager createDirectoryAtURL:directory
                                     withIntermediateDirectories:YES attributes:nil
                                                          error:&fileError]) {
            AMCloudCompleteOnMain(completion, nil, fileError);
            return;
        }
        NSString *filename = [version[@"filename"] isKindOfClass:NSString.class]
            ? version[@"filename"] : [project[@"title"] stringByAppendingPathExtension:@"amproj"];
        filename = AMCloudSafeFilename(filename);
        NSURL *destination = [directory URLByAppendingPathComponent:filename];
        if (![NSFileManager.defaultManager moveItemAtURL:temporaryURL
                                                   toURL:destination error:&fileError]) {
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
            AMCloudCompleteOnMain(completion, nil, fileError);
            return;
        }
        [directory setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        AMCloudCompleteOnMain(completion,
            @{ @"url": destination, @"filename": filename,
               @"cleanupURL": directory, @"sha256": actualSHA }, nil);
    }] resume];
}

- (void)loadVersions:(NSString *)projectID completion:(AMCloudResult)completion {
    NSString *path = [NSString stringWithFormat:@"/cloud/projects/%@/versions", projectID];
    [self performMethod:@"GET" path:path body:nil authenticated:YES completion:completion];
}

- (void)restoreProject:(NSString *)projectID versionID:(NSString *)versionID
             completion:(AMCloudResult)completion {
    NSString *path = [NSString stringWithFormat:@"/cloud/projects/%@/restore", projectID];
    [self performMethod:@"POST" path:path body:@{ @"versionId": versionID ?: @"" }
          authenticated:YES completion:completion];
}

- (void)deleteProject:(NSString *)projectID completion:(AMCloudResult)completion {
    NSString *path = [NSString stringWithFormat:@"/cloud/projects/%@", projectID];
    [self performMethod:@"DELETE" path:path body:nil authenticated:YES completion:completion];
}

- (void)loadPluginManifest:(AMCloudResult)completion {
    [self performMethod:@"GET" path:@"/ios/plugins/manifest" body:nil
          authenticated:YES completion:completion];
}

- (void)downloadPluginRelease:(NSDictionary *)release
                      progress:(AMCloudDownloadProgress)progress
                    completion:(AMCloudResult)completion {
    NSString *releaseID = [release[@"id"] isKindOfClass:NSString.class]
        ? release[@"id"] : nil;
    NSString *expectedSHA = [release[@"sha256"] isKindOfClass:NSString.class]
        ? [release[@"sha256"] lowercaseString] : nil;
    NSNumber *expectedSize = [release[@"sizeBytes"] isKindOfClass:NSNumber.class]
        ? release[@"sizeBytes"] : nil;
    if (!releaseID.length || expectedSHA.length != 64 || expectedSize.longLongValue <= 0) {
        AMCloudCompleteOnMain(completion, nil,
            AMCloudError(22, @"云端插件版本信息不完整"));
        return;
    }
    NSString *path = [NSString stringWithFormat:@"/ios/plugins/releases/%@/download", releaseID];
    NSError *requestError = nil;
    NSMutableURLRequest *request = [self requestMethod:@"GET" path:path body:nil
                                          authenticated:YES error:&requestError];
    if (!request) {
        AMCloudCompleteOnMain(completion, nil, requestError);
        return;
    }
    request.timeoutInterval = 15 * 60;
    __block dispatch_source_t progressTimer = nil;
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithRequest:request
                         completionHandler:^(NSURL *temporaryURL, NSURLResponse *rawResponse,
                                             NSError *networkError) {
        if (progressTimer) {
            dispatch_source_cancel(progressTimer);
            progressTimer = nil;
        }
        NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)rawResponse : nil;
        if (networkError) {
            AMCloudCompleteOnMain(completion, nil, networkError);
            return;
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
            if (response.statusCode == 401) {
                AMCloudInvalidateTokenForRequest(request);
            }
            NSData *errorData = temporaryURL ? [NSData dataWithContentsOfURL:temporaryURL] : nil;
            NSError *responseError = nil;
            AMCloudEnvelope(errorData, response, &responseError);
            AMCloudCompleteOnMain(completion, nil,
                responseError ?: AMCloudError(response.statusCode, @"下载云端插件失败"));
            return;
        }
        NSError *hashError = nil;
        NSString *actualSHA = temporaryURL ? AMCloudSHA256(temporaryURL, &hashError) : nil;
        NSNumber *actualSize = nil;
        [temporaryURL getResourceValue:&actualSize forKey:NSURLFileSizeKey error:&hashError];
        if (progress && actualSize.longLongValue > 0) {
            AMCloudCompleteOnMain(^(id data, NSError *error) {
                progress(actualSize.longLongValue, expectedSize.longLongValue);
            }, nil, nil);
        }
        NSString *headerSHA = [[response valueForHTTPHeaderField:@"X-AM-Plugin-SHA256"]
            lowercaseString];
        BOOL headerMismatch = headerSHA.length &&
            [headerSHA caseInsensitiveCompare:expectedSHA] != NSOrderedSame;
        if (!temporaryURL || hashError || !actualSHA.length || headerMismatch ||
            [actualSHA caseInsensitiveCompare:expectedSHA] != NSOrderedSame ||
            actualSize.longLongValue != expectedSize.longLongValue) {
            AMCloudCompleteOnMain(completion, nil,
                hashError ?: AMCloudError(23, @"云端插件文件校验失败"));
            return;
        }
        NSURL *downloadsURL = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:@"AMCloudPluginDownloads" isDirectory:YES];
        NSError *fileError = nil;
        if (![NSFileManager.defaultManager createDirectoryAtURL:downloadsURL
                                    withIntermediateDirectories:YES attributes:nil
                                                         error:&fileError]) {
            AMCloudCompleteOnMain(completion, nil, fileError);
            return;
        }
        NSURL *destinationURL = [downloadsURL URLByAppendingPathComponent:
            [[NSUUID.UUID.UUIDString lowercaseString] stringByAppendingPathExtension:@"zip"]];
        if (![NSFileManager.defaultManager moveItemAtURL:temporaryURL
                                                   toURL:destinationURL error:&fileError]) {
            AMCloudCompleteOnMain(completion, nil, fileError);
            return;
        }
        AMCloudCompleteOnMain(completion, @{
            @"url": destinationURL,
            @"cleanup": destinationURL,
            @"release": release
        }, nil);
    }];
    progressTimer = AMCloudTrackDownloadTask(task, expectedSize.longLongValue, progress);
    [task resume];
}

- (void)downloadPluginItem:(NSDictionary *)plugin
                   progress:(AMCloudDownloadProgress)progress
                 completion:(AMCloudResult)completion {
    NSString *pluginID = [plugin[@"id"] isKindOfClass:NSString.class] ? plugin[@"id"] : nil;
    NSDictionary *version = [plugin[@"version"] isKindOfClass:NSDictionary.class]
        ? plugin[@"version"] : nil;
    NSString *versionID = [version[@"id"] isKindOfClass:NSString.class] ? version[@"id"] : nil;
    NSString *expectedSHA = [version[@"sha256"] isKindOfClass:NSString.class]
        ? [version[@"sha256"] lowercaseString] : nil;
    NSNumber *expectedSize = [version[@"sizeBytes"] isKindOfClass:NSNumber.class]
        ? version[@"sizeBytes"] : nil;
    if (!pluginID.length || !versionID.length || expectedSHA.length != 64 ||
        expectedSize.longLongValue <= 0) {
        AMCloudCompleteOnMain(completion, nil, AMCloudError(22, @"单插件版本信息不完整"));
        return;
    }
    NSString *path = [NSString stringWithFormat:
        @"/ios/plugins/items/%@/versions/%@/download", pluginID, versionID];
    NSError *requestError = nil;
    NSMutableURLRequest *request = [self requestMethod:@"GET" path:path body:nil
                                          authenticated:YES error:&requestError];
    if (!request) {
        AMCloudCompleteOnMain(completion, nil, requestError);
        return;
    }
    request.timeoutInterval = 15 * 60;
    __block dispatch_source_t progressTimer = nil;
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithRequest:request
                         completionHandler:^(NSURL *temporaryURL, NSURLResponse *rawResponse,
                                             NSError *networkError) {
        if (progressTimer) {
            dispatch_source_cancel(progressTimer);
            progressTimer = nil;
        }
        NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)rawResponse : nil;
        if (networkError) {
            AMCloudCompleteOnMain(completion, nil, networkError);
            return;
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
            if (response.statusCode == 401) {
                AMCloudInvalidateTokenForRequest(request);
            }
            NSData *errorData = temporaryURL ? [NSData dataWithContentsOfURL:temporaryURL] : nil;
            NSError *responseError = nil;
            AMCloudEnvelope(errorData, response, &responseError);
            AMCloudCompleteOnMain(completion, nil,
                responseError ?: AMCloudError(response.statusCode, @"下载单插件失败"));
            return;
        }
        NSError *hashError = nil;
        NSString *actualSHA = temporaryURL ? AMCloudSHA256(temporaryURL, &hashError) : nil;
        NSNumber *actualSize = nil;
        [temporaryURL getResourceValue:&actualSize forKey:NSURLFileSizeKey error:&hashError];
        if (progress && actualSize.longLongValue > 0) {
            AMCloudCompleteOnMain(^(id data, NSError *error) {
                progress(actualSize.longLongValue, expectedSize.longLongValue);
            }, nil, nil);
        }
        NSString *headerSHA = [[response valueForHTTPHeaderField:@"X-AM-Plugin-SHA256"]
            lowercaseString];
        if (!temporaryURL || hashError ||
            [actualSHA caseInsensitiveCompare:expectedSHA] != NSOrderedSame ||
            (headerSHA.length && [headerSHA caseInsensitiveCompare:expectedSHA] != NSOrderedSame) ||
            actualSize.longLongValue != expectedSize.longLongValue) {
            AMCloudCompleteOnMain(completion, nil,
                hashError ?: AMCloudError(23, @"单插件文件校验失败"));
            return;
        }
        NSURL *downloadsURL = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:@"AMCloudPluginItemDownloads" isDirectory:YES];
        NSError *fileError = nil;
        if (![NSFileManager.defaultManager createDirectoryAtURL:downloadsURL
                                    withIntermediateDirectories:YES attributes:nil
                                                         error:&fileError]) {
            AMCloudCompleteOnMain(completion, nil, fileError);
            return;
        }
        NSURL *destinationURL = [downloadsURL URLByAppendingPathComponent:
            [[NSUUID.UUID.UUIDString lowercaseString] stringByAppendingPathExtension:@"zip"]];
        if (![NSFileManager.defaultManager moveItemAtURL:temporaryURL
                                                   toURL:destinationURL error:&fileError]) {
            AMCloudCompleteOnMain(completion, nil, fileError);
            return;
        }
        AMCloudCompleteOnMain(completion, @{ @"url": destinationURL,
            @"cleanup": destinationURL, @"plugin": plugin }, nil);
    }];
    progressTimer = AMCloudTrackDownloadTask(task, expectedSize.longLongValue, progress);
    [task resume];
}

@end

@class AMCloudManager;
static NSString *AMCloudProjectDownloadTitle(NSDictionary *project);

@interface AMCloudAccountViewController : UITableViewController
@property(nonatomic, strong) AMCloudManager *manager;
@property(nonatomic, copy) NSDictionary *account;
@property(nonatomic, copy) NSDictionary *usage;
@property(nonatomic, copy) NSArray<NSDictionary *> *projects;
@property(nonatomic) BOOL authenticationPending;
@property(nonatomic) BOOL contentLoaded;
@property(nonatomic) BOOL authenticated;
- (void)reloadCloudData;
- (void)createCloudProject;
- (void)ensureAccountReady;
- (void)beginAuthentication;
- (void)resetAccountContent;
@end

@class AMCloudLibraryView;
static UIWindow *AMCloudActiveWindow(void);
static UIView *AMCloudProjectsView(void);
#if AMPROJ_BETA_DIAGNOSTICS
static void AMCloudCaptureLayoutProbe(NSString *phase, UIView *header, NSInteger selected);
static BOOL AMCloudProbeSavingHeaderSnapshot = NO;
static BOOL AMCloudProbeSnapshotWritten = NO;
static BOOL AMCloudLayoutProbeEnabled(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(
        NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    return [[NSFileManager defaultManager] fileExistsAtPath:
        [library stringByAppendingPathComponent:@"AMProjExport.cloudprobe"]];
}
#endif

@interface AMCloudManager : NSObject
@property(nonatomic, strong) AMCloudClient *client;
@property(nonatomic, copy) AMCloudImportHandler importHandler;
@property(nonatomic, copy) AMCloudImportAsyncHandler asyncImportHandler;
@property(nonatomic, weak) UIViewController *lastProjectsController;
@property(nonatomic, weak) UIViewController *accountController;
@property(nonatomic, strong) NSTimer *pluginSyncTimer;
@property(nonatomic) BOOL pluginSyncInstalled;
@property(nonatomic) BOOL pluginSyncInFlight;
@property(nonatomic) BOOL pluginSyncPending;
@property(nonatomic) NSUInteger pluginSyncFailureCount;
@property(nonatomic, copy) NSString *pluginSyncOperationID;
@property(nonatomic) BOOL pluginCatalogRepairAttempted;
@property(nonatomic, copy) NSString *pluginIOSSessionToken;
@property(nonatomic) BOOL pluginIOSSessionActivationInFlight;
@property(nonatomic, copy) NSString *pluginIOSSessionActivationOperationID;
@property(nonatomic, strong) UIView *pluginDownloadOverlay;
@property(nonatomic, copy) NSString *pluginDownloadNoticeOperationID;
@property(nonatomic, copy) NSString *pluginDownloadNoticeToken;
@property(nonatomic) uint64_t pluginDownloadNoticeGeneration;
@property(nonatomic, copy) NSString *pluginDownloadNoticeTitle;
@property(nonatomic, copy) NSString *pluginDownloadNoticeMessage;
@property(nonatomic) long long pluginDownloadExpectedBytes;
@property(nonatomic) long long pluginDownloadCompletedBytes;
@property(nonatomic) NSUInteger pluginDownloadCompletedItems;
@property(nonatomic) NSUInteger pluginDownloadTotalItems;
@property(nonatomic) BOOL pluginDownloadNoticeBusy;
@property(nonatomic) BOOL pluginDownloadNoticeSuppressed;
@property(nonatomic) NSUInteger pluginDownloadNoticeRetryCount;
@property(nonatomic) BOOL pluginDownloadRequiresRestart;
@property(nonatomic, strong) UIImage *accountAvatarImage;
@property(nonatomic, copy) NSString *accountAvatarURL;
@property(nonatomic, copy) NSString *accountAvatarRequestID;
@property(nonatomic) BOOL accountAvatarRefreshInFlight;
@property(nonatomic, strong) AMCloudLibraryView *embeddedLibrary;
@property(nonatomic, strong) AMCloudLibraryView *cachedLibrary;
@property(nonatomic) uint64_t cachedLibraryAuthGeneration;
@property(nonatomic, weak) UIView *embeddedHeader;
@property(nonatomic, strong) NSLayoutConstraint *embeddedCloudTopConstraint;
@property(nonatomic) CGRect cloudSubTabFrame;
@property(nonatomic, weak) UIView *cloudSubTabHost;
@property(nonatomic) CGRect cloudPillFrame;
@property(nonatomic) CGRect cloudPillHostBounds;
@property(nonatomic, weak) UIView *cloudPillHost;
@property(nonatomic) BOOL cloudTapTargetKnown;
@property(nonatomic) BOOL cloudTapTargetIsCloud;
@property(nonatomic) NSUInteger cloudSelectionGeneration;
@property(nonatomic) BOOL cloudForegroundRecoveryPending;
@property(nonatomic, weak) UIAlertController *cloudLibraryAlert;
@property(nonatomic) NSUInteger cloudLibraryAlertSelectionGeneration;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *importResultNotices;
@property(nonatomic) BOOL importResultRetryScheduled;
+ (instancetype)shared;
- (void)installWithImportHandler:(AMCloudImportHandler)importHandler;
- (void)installWithAsyncImportHandler:(AMCloudImportAsyncHandler)importHandler;
- (void)attachAccountEntryToController:(UIViewController *)controller;
extern BOOL AMProjStartSelfCloudUpload(void);
extern BOOL AMProjStartSelfCloudUploadWithMedia(BOOL includeMedia);

- (void)attachCloudBackupBannerToController:(UIViewController *)controller;
- (void)installCloudTabTapWatcher;
- (void)setCloudLibraryVisible:(BOOL)visible;
- (void)refreshWindowCloudOverlayVisibility;
- (void)mountCloudSubview:(UIView *)view inProjectsView:(UIView *)header row:(CGRect)row;
- (AMCloudLibraryView *)prepareCloudLibrary;
- (void)showPreparedCloudLibraryInProjectsView:(UIView *)header row:(CGRect)row;
- (void)repairKnownCloudTabForGeneration:(NSUInteger)generation;
- (void)scheduleCloudTabReconciliationForGeneration:(NSUInteger)generation verifiedCloudTap:(BOOL)verifiedCloudTap;
- (void)cloudSegmentSelectionDidChange;
- (void)showAccountEntry:(id)sender;
- (void)showAccountFrom:(UIViewController *)presenter;
- (void)refreshAccountAvatar;
- (void)applyAccountProfile:(NSDictionary *)profile;
- (void)showAuthenticationFrom:(UIViewController *)presenter
                     completion:(dispatch_block_t)completion;
- (void)beginUploadFile:(NSURL *)fileURL title:(NSString *)title
              presenter:(UIViewController *)presenter;
- (void)showActionsForProject:(NSDictionary *)project
                    presenter:(UIViewController *)presenter;
- (void)showError:(NSError *)error presenter:(UIViewController *)presenter;
@end

@interface AMCloudManager ()
- (UIViewController *)newAccountControllerForRoute:(NSString *)route;
- (void)showAuthenticationFrom:(UIViewController *)presenter
                     completion:(dispatch_block_t)completion
                    cancellation:(dispatch_block_t)cancellation;
- (UIAlertController *)busyAlert:(NSString *)title presenter:(UIViewController *)presenter;
- (void)rememberCloudLibraryAlert:(UIAlertController *)alert;
- (BOOL)keepsLibraryBehindOwnedAlert;
- (void)enqueueImportResultTitle:(NSString *)title message:(NSString *)message;
- (void)showNextImportResult;
- (void)showCredentialsFrom:(UIViewController *)presenter registerAccount:(BOOL)registerAccount
                  completion:(dispatch_block_t)completion;
- (void)chooseUploadTarget:(NSArray *)projects fileURL:(NSURL *)fileURL
                      title:(NSString *)title presenter:(UIViewController *)presenter;
- (void)promptCreateAndUpload:(NSURL *)fileURL title:(NSString *)title
                    presenter:(UIViewController *)presenter;
- (void)uploadFile:(NSURL *)fileURL title:(NSString *)title
         toProject:(NSDictionary *)project presenter:(UIViewController *)presenter;
- (void)downloadAndImportProject:(NSDictionary *)project
                       presenter:(UIViewController *)presenter;
- (void)showVersionsForProject:(NSDictionary *)project
                     presenter:(UIViewController *)presenter;
- (void)presentVersions:(NSArray *)versions project:(NSDictionary *)project
               presenter:(UIViewController *)presenter;
- (void)confirmRestoreVersion:(NSDictionary *)version project:(NSDictionary *)project
                    presenter:(UIViewController *)presenter;
- (void)confirmDeleteProject:(NSDictionary *)project
                   presenter:(UIViewController *)presenter;
- (void)reloadAccountControllerIfSupported;
- (void)syncPluginsNow:(NSString *)reason;
- (void)activateIOSSessionThenSyncPlugins:(NSString *)reason
                                    token:(NSString *)token
                              generation:(uint64_t)generation;
- (void)finishPluginSyncAllowingPending:(BOOL)allowPending;
- (void)beginPluginDownloadNoticeForRelease:(NSDictionary *)release
                                operationID:(NSString *)operationID
                                      token:(NSString *)token
                         authorizationGeneration:(uint64_t)authorizationGeneration;
- (void)finishPluginDownloadNoticeInstalled:(BOOL)installed
                                      state:(NSDictionary * _Nullable)state
                                      error:(NSError * _Nullable)error
                                  cancelled:(BOOL)cancelled
                                operationID:(NSString *)operationID;
- (void)showPluginDownloadNoticeIfPossible;
- (void)hidePluginDownloadNotice;
- (void)cancelPluginDownloadNotice;
- (void)cloudSegmentSelectionDidChange;
- (void)cloudBannerVisibilityTick;
- (void)cloudBannerVisibilityTickLoop;
- (void)updateCloudBackupBannerVisibilityForController:(UIViewController *)controller;
- (void)updateAccountEntryImage;
- (void)clearAccountAvatar;
- (void)loadCachedAccountAvatar;
// r89：磁盘持久化目录的重激活（失败则清目录走全量重建）。
- (void)activatePersistedCatalogAfterSync:(NSArray<NSDictionary *> *)plugins
                                 revision:(NSNumber *)revision
                                    token:(NSString *)token
                  authorizationGeneration:(uint64_t)authorizationGeneration
                         authorizationKey:(NSString *)authorizationKey
                              operationID:(NSString *)operationID;
- (void)syncPluginCatalog:(NSArray<NSDictionary *> *)plugins
                 revision:(NSNumber *)revision
                    token:(NSString *)token
  authorizationGeneration:(uint64_t)authorizationGeneration
         authorizationKey:(NSString *)authorizationKey
              operationID:(NSString *)operationID
      deferHeavyResources:(BOOL)deferHeavyResources;
- (void)downloadPluginCatalogItems:(NSArray<NSDictionary *> *)plugins
                             index:(NSUInteger)index
                             token:(NSString *)token
           authorizationGeneration:(uint64_t)authorizationGeneration
                      operationID:(NSString *)operationID
                        completion:(void (^)(NSError *error))completion;
@end

@interface AMCloudAccountWebViewController : UIViewController
    <WKNavigationDelegate, WKScriptMessageHandler>
@property(nonatomic, weak) AMCloudManager *manager;
@property(nonatomic, copy) NSString *route;
@property(nonatomic, copy) NSString *page;
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, strong) UIActivityIndicatorView *spinner;
- (void)loadAccountWebsiteWithToken:(NSString *)token activationError:(NSError *)error;
@end

@interface AMCloudWeakScriptMessageHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, weak) id<WKScriptMessageHandler> target;
+ (instancetype)handlerWithTarget:(id<WKScriptMessageHandler>)target;
@end

@interface AMCloudUploadActivity : UIActivity
@property(nonatomic, strong) NSURL *fileURL;
@property(nonatomic, copy) NSString *projectTitle;
@property(nonatomic, weak) UIViewController *sourcePresenter;
@end

@implementation AMCloudUploadActivity

- (NSString *)activityType { return @"com.ayakameow.amproj.cloud-upload"; }
- (NSString *)activityTitle { return @"备份到云端"; }
- (UIImage *)activityImage {
    if (@available(iOS 13.0, *)) return [UIImage systemImageNamed:@"cloud.and.arrow.up"];
    return nil;
}
- (UIActivityCategory)activityCategory { return UIActivityCategoryAction; }
- (BOOL)canPerformWithActivityItems:(NSArray *)activityItems { return self.fileURL != nil; }
- (void)prepareWithActivityItems:(NSArray *)activityItems { (void)activityItems; }
- (void)performActivity {
    NSURL *fileURL = self.fileURL;
    NSString *title = self.projectTitle;
    UIViewController *presenter = self.sourcePresenter;
    [self activityDidFinish:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        [[AMCloudManager shared] beginUploadFile:fileURL title:title presenter:presenter];
    });
}

@end

static const void *AMCloudProjectsOriginalIMPKey = &AMCloudProjectsOriginalIMPKey;

static BOOL AMCloudIsProjectsControllerClass(Class cls) {
    NSString *name = NSStringFromClass(cls);
    return [name hasSuffix:@"ProjectsVC"] || [name hasSuffix:@"ProjectsListVC"];
}

static BOOL AMCloudIsNativeAccountControllerClass(Class cls) {
    NSString *name = NSStringFromClass(cls);
    return [name isEqualToString:@"AlightMotion.MyAccountVC"] ||
        [name isEqualToString:@"_TtC12AlightMotion11MyAccountVC"];
}

static BOOL AMCloudContainsNativeAccountController(
    UIViewController *controller, NSUInteger depth) {
    if (!controller || depth > 8) return NO;
    if (AMCloudIsNativeAccountControllerClass(controller.class)) return YES;
    UIViewController *activeChild = nil;
    if ([controller isKindOfClass:UINavigationController.class]) {
        activeChild = ((UINavigationController *)controller).topViewController;
    } else if ([controller isKindOfClass:UITabBarController.class]) {
        activeChild = ((UITabBarController *)controller).selectedViewController;
    }
    return activeChild && activeChild != controller &&
        AMCloudContainsNativeAccountController(activeChild, depth + 1);
}

static IMP AMCloudOriginalProjectsViewDidAppear(Class cls) {
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        NSValue *value = objc_getAssociatedObject((id)current, AMCloudProjectsOriginalIMPKey);
        if (value) return value.pointerValue;
    }
    return NULL;
}

static void AMCloudProjectsViewDidAppear(id self, SEL selector, BOOL animated) {
    IMP original = AMCloudOriginalProjectsViewDidAppear(object_getClass(self));
    if (original) ((void (*)(id, SEL, BOOL))original)(self, selector, animated);
    if ([self isKindOfClass:UIViewController.class]) {
        [[AMCloudManager shared] attachAccountEntryToController:(UIViewController *)self];
    }
}

static void AMCloudInstallSegmentObserverHooks(void);
static void AMCloudInstallSubtabObserverHooks(void);

static void AMCloudInstallProjectsHooks(void) {
    // 仅执行一次全局类表扫描：重复在 applicationDidBecomeActive 遍历 4 万+ ObjC 类会卡死主线程 1 秒以上！
    static BOOL installedOnce = NO;
    if (installedOnce) return;
    installedOnce = YES;
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class __unsafe_unretained *classes =
        (__unsafe_unretained Class *)calloc((size_t)count, sizeof(Class));
    if (!classes) return;
    count = objc_getClassList(classes, count);
    SEL selector = @selector(viewDidAppear:);
    for (int index = 0; index < count; index++) {
        Class cls = classes[index];
        if (!AMCloudIsProjectsControllerClass(cls) ||
            ![cls isSubclassOfClass:UIViewController.class] ||
            objc_getAssociatedObject((id)cls, AMCloudProjectsOriginalIMPKey)) continue;
        Method method = class_getInstanceMethod(cls, selector);
        if (!method) continue;
        IMP original = method_getImplementation(method);
        if (original == (IMP)AMCloudProjectsViewDidAppear) continue;
        const char *types = method_getTypeEncoding(method);
        objc_setAssociatedObject((id)cls, AMCloudProjectsOriginalIMPKey,
            [NSValue valueWithPointer:original], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!class_addMethod(cls, selector, (IMP)AMCloudProjectsViewDidAppear, types)) {
            class_replaceMethod(cls, selector, (IMP)AMCloudProjectsViewDidAppear, types);
        }
    }
    free(classes);
    AMCloudInstallSegmentObserverHooks();
    AMCloudInstallSubtabObserverHooks();
}

// ── 云端子标签旁证信号 ────────────────────────────────────────
// 类过滤只用 C API：objc_getClassList 会返回纯 Swift 根类（根不是
// NSObject），对它们发 ObjC 消息会 unrecognized selector 崩溃。
static BOOL AMCloudClassIsNSObjectDerived(Class cls) {
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        if (current == [NSObject class]) return YES;
    }
    return NO;
}
// AM 的 cloudSubtabOpened 若以无参 @objc 方法暴露（埋点），挂纯观察：
// 触发即记时间戳，作为"云端子标签刚打开"的旁证。空态检测找不到内容时
// 靠它先把盖层亮出来（3 秒窗口），空态随后接棒。

static void *AMCloudSubtabOriginalIMPKey = &AMCloudSubtabOriginalIMPKey;

static IMP AMCloudOriginalSubtabOpened(Class cls) {
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        NSValue *value = objc_getAssociatedObject((id)current, AMCloudSubtabOriginalIMPKey);
        if (value) return value.pointerValue;
    }
    return NULL;
}

static void AMCloudSubtabOpenedHook(id self, SEL _cmd) {
    IMP original = AMCloudOriginalSubtabOpened(object_getClass(self));
    if (original) ((void (*)(id, SEL))original)(self, _cmd);
    [[AMCloudManager shared] cloudSegmentSelectionDidChange];
}

static void AMCloudInstallSubtabObserverHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SEL selector = NSSelectorFromString(@"cloudSubtabOpened");
        int count = objc_getClassList(NULL, 0);
        if (count <= 0) return;
        Class __unsafe_unretained *classes =
            (__unsafe_unretained Class *)calloc((size_t)count, sizeof(Class));
        if (!classes) return;
        count = objc_getClassList(classes, count);
        int matched = 0;
        for (int i = 0; i < count; i++) {
            Class cls = classes[i];
            if (!AMCloudClassIsNSObjectDerived(cls)) continue;
            Method method = class_getInstanceMethod(cls, selector);
            if (!method) continue;
            const char *types = method_getTypeEncoding(method);
            // 只挂无参 "v@:" 形态，防 ABI 猜测（含帧偏移的变体跳过）。
            if (!types || strcmp(types, "v@:") != 0) continue;
            if (objc_getAssociatedObject((id)cls, AMCloudSubtabOriginalIMPKey)) continue;
            IMP original = method_getImplementation(method);
            if (original == (IMP)AMCloudSubtabOpenedHook) continue;
            objc_setAssociatedObject((id)cls, AMCloudSubtabOriginalIMPKey,
                [NSValue valueWithPointer:original], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!class_addMethod(cls, selector, (IMP)AMCloudSubtabOpenedHook, types)) {
                class_replaceMethod(cls, selector, (IMP)AMCloudSubtabOpenedHook, types);
            }
            matched++;
            NSLog(@"[AMProjExport] observing %@.cloudSubtabOpened", NSStringFromClass(cls));
        }
        free(classes);
        NSLog(@"[AMProjExport] subtab observer install matched=%d", matched);
    });
}

// ── 子标签分段控件监听 ──────────────────────────────────────────
// AM 的"项目/您的模板/元素/云端"分段是自有的 AMSegmentedControl（Swift），
// setSelectedIndex: 是 @objc 方法。挂纯观察 hook：不改变 AM 行为，索引变化
// 时通知管理器刷新横幅可见性（横幅只在云端页显示）。

static void *AMCloudSegmentOriginalIMPKey = &AMCloudSegmentOriginalIMPKey;

static IMP AMCloudOriginalSegmentSetSelectedIndex(Class cls) {
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        NSValue *value = objc_getAssociatedObject((id)current, AMCloudSegmentOriginalIMPKey);
        if (value) return value.pointerValue;
    }
    return NULL;
}

static void AMCloudSegmentSetSelectedIndexHook(id self, SEL _cmd, NSInteger index) {
    IMP original = AMCloudOriginalSegmentSetSelectedIndex(object_getClass(self));
    if (original) {
        ((void (*)(id, SEL, NSInteger))original)(self, _cmd, index);
    }
    [[AMCloudManager shared] cloudSegmentSelectionDidChange];
}

static void AMCloudInstallSegmentObserverHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SEL selector = NSSelectorFromString(@"setSelectedIndex:");
        int count = objc_getClassList(NULL, 0);
        if (count <= 0) return;
        Class __unsafe_unretained *classes =
            (__unsafe_unretained Class *)calloc((size_t)count, sizeof(Class));
        if (!classes) return;
        count = objc_getClassList(classes, count);
        int matched = 0;
        for (int i = 0; i < count; i++) {
            Class cls = classes[i];
            NSString *name = NSStringFromClass(cls) ?: @"";
            if (![name containsString:@"AMSegmentedControl"] &&
                ![name containsString:@"AMSegmentControl"]) continue;
            if (!AMCloudClassIsNSObjectDerived(cls)) continue;
            Method method = class_getInstanceMethod(cls, selector);
            if (!method) continue;
            const char *types = method_getTypeEncoding(method);
            // types 形如 "v@:q"，第 4 位是首参类型；仅整数类型才挂，防 ABI 变化。
            if (!types || strlen(types) < 4) continue;
            char argType = types[3];
            if (argType != 'q' && argType != 'i' && argType != 'l' &&
                argType != 'I' && argType != 'Q') continue;
            if (objc_getAssociatedObject((id)cls, AMCloudSegmentOriginalIMPKey)) continue;
            IMP original = method_getImplementation(method);
            if (original == (IMP)AMCloudSegmentSetSelectedIndexHook) continue;
            objc_setAssociatedObject((id)cls, AMCloudSegmentOriginalIMPKey,
                [NSValue valueWithPointer:original], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!class_addMethod(cls, selector, (IMP)AMCloudSegmentSetSelectedIndexHook, types)) {
                class_replaceMethod(cls, selector, (IMP)AMCloudSegmentSetSelectedIndexHook, types);
            }
            NSLog(@"[AMProjExport] observing %@.setSelectedIndex:", name);
            matched++;
        }
        free(classes);
        NSLog(@"[AMProjExport] segment observer install matched=%d", matched);
    });
}

static UIView *AMCloudFindSegmentControl(UIView *view, NSInteger depth);

static void AMCloudAttachProjectsInControllerTree(UIViewController *controller,
                                                   NSMutableSet<NSValue *> *visited) {
    if (!controller) return;
    NSValue *identity = [NSValue valueWithPointer:(__bridge const void *)controller];
    if ([visited containsObject:identity]) return;
    [visited addObject:identity];
    // 865 的工程页类名不一定还叫 ProjectsVC：只要页面上有那条分段控件，
    // 就按工程页处理，否则云 tab 的整块替换永远不会被挂上去。
    // 但页面上有模态（新建工程 CreateVC、效果选择器、系统面板…）时跳过：
    // 用户看不见背后的贴片，而且这种"页面正在切换"的时刻去遍历视图树，
    // 正是 r137 之前 SIGSEGV 的现场（多份 .ips 的栈顶都在这次挂载里）。
    if (controller.presentedViewController == nil &&
        (AMCloudIsProjectsControllerClass(controller.class) ||
         AMCloudFindSegmentControl(controller.viewIfLoaded, 0) != nil)) {
        [[AMCloudManager shared] attachAccountEntryToController:controller];
    }
    for (UIViewController *child in controller.childViewControllers) {
        AMCloudAttachProjectsInControllerTree(child, visited);
    }
    AMCloudAttachProjectsInControllerTree(controller.presentedViewController, visited);
    if ([controller isKindOfClass:UINavigationController.class]) {
        for (UIViewController *child in ((UINavigationController *)controller).viewControllers) {
            AMCloudAttachProjectsInControllerTree(child, visited);
        }
    }
    if ([controller isKindOfClass:UITabBarController.class]) {
        for (UIViewController *child in ((UITabBarController *)controller).viewControllers) {
            AMCloudAttachProjectsInControllerTree(child, visited);
        }
    }
}

static void AMCloudAttachVisibleProjectsControllers(void) {
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
    CFTimeInterval diagnosticsStarted = AMProjBetaDiagnosticsBeginSpan();
#endif
    NSMutableSet<NSValue *> *visited = [NSMutableSet set];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden && window.alpha > 0.01) {
                AMCloudAttachProjectsInControllerTree(window.rootViewController, visited);
            }
        }
    }
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
    AMProjBetaDiagnosticsEndSpan(@"plugin.cloud_attach", diagnosticsStarted);
#endif
}

// 云 tab 里直接显示备份网页时，网页那套"站点外壳"（大标题、渐变配额卡、
// 统计格、维护公告）在 App 里显得很怪。这里注入一段样式把它压成 AM 自家
// 列表的样子：白底、系统字体、白卡配额外加一行分隔线列表。
static NSString *AMCloudBackupTabStyleScript(void) {
    return @"(function(){if(!document.body){return;}"
    "var css='"
    "html,body{background:#fff !important;color:#111 !important;"
    "font-family:-apple-system,sans-serif !important;}"
    ".af-topbar,.af-bottomnav,.af-tabbar,footer,.af-eyebrow,h1{display:none !important;}"
    "main#main{padding:0 !important;max-width:none !important;}"
    ".af-shell{max-width:none !important;margin:0 !important;padding:10px 16px 28px !important;}"
    ".bk-quota{background:#fff !important;color:#111 !important;"
    "border:1px solid #E6E8EC !important;border-radius:14px !important;"
    "padding:14px 16px !important;box-shadow:none !important;}"
    ".bk-quota .lbl{color:#8A8F98 !important;font-size:11px !important;}"
    ".bk-quota .num,.bk-quota .num .big{color:#111 !important;}"
    ".bk-bar{background:#F1F2F4 !important;height:6px !important;"
    "border-radius:3px !important;overflow:hidden !important;}"
    ".bk-bar .fill{background:#39C5BB !important;}"
    ".bk-quota .bk-foot{color:#8A8F98 !important;}"
    ".bk-stats,.bk-notice{display:none !important;}"
    "#projList{display:block !important;}"
    ".bk-proj{background:#fff !important;border:0 !important;"
    "border-bottom:1px solid #EFF0F2 !important;border-radius:0 !important;"
    "box-shadow:none !important;margin:0 !important;padding:12px 0 !important;}"
    ".bk-proj .t{font-size:16px !important;font-weight:600 !important;color:#111 !important;}"
    ".bk-proj .meta{font-size:12px !important;color:#8A8F98 !important;margin-top:2px !important;}"
    ".bk-acts{display:flex !important;gap:8px !important;margin-top:10px !important;}"
    ".bk-acts .af-btn{border-radius:9px !important;font-size:13px !important;}"
    "h2{font-size:15px !important;font-weight:600 !important;color:#111 !important;}"
    ".af-glass{background:#fff !important;border:1px solid #E6E8EC !important;"
    "box-shadow:none !important;}';"
    "var s=document.createElement('style');s.textContent=css;"
    "document.documentElement.appendChild(s);})();";
}

@implementation AMCloudAccountWebViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self.page isEqualToString:@"backup"] ? @"云端备份" : @"猫鹤账户";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    if ([self.route isEqualToString:@"modal"] ||
        [self.route isEqualToString:@"native_present"]) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                 target:self action:@selector(closeAccountWebsite)];
    }
    [self refreshCrashLogBarButton];

    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spinner];
    [NSLayoutConstraint activateConstraints:@[
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]
    ]];
    [self.spinner startAnimating];

    NSString *deviceIdentifier = AMCloudDeviceIdentifier();
    AMCloudDiagnostic(@"cloud.account.web_begin", @{
        @"route": self.route ?: @"",
        @"authenticated": @(AMCloudReadToken().length > 0),
        @"device_id": deviceIdentifier ?: @""
    });
    if (!deviceIdentifier.length) {
        [self.spinner stopAnimating];
        NSError *deviceError = AMCloudError(21,
            @"无法安全保存此设备标识，请解锁设备后重新打开应用");
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.manager showError:deviceError presenter:self];
        });
        return;
    }
    NSString *token = AMCloudReadToken();
    if (!token.length) {
        [self loadAccountWebsiteWithToken:nil activationError:nil];
        return;
    }
    if ([self.manager.pluginIOSSessionToken isEqualToString:token] ||
        self.manager.pluginIOSSessionActivationInFlight) {
        [self loadAccountWebsiteWithToken:token activationError:nil];
        return;
    }
    NSString *activationToken = token;
    __weak typeof(self) weakSelf = self;
    [self.manager.client activateIOSSession:^(__unused id data, NSError *error) {
        NSString *activeToken = AMCloudReadToken();
        BOOL activationIsCurrent = [activeToken isEqualToString:activationToken];
        if (!error && activationIsCurrent) {
            weakSelf.manager.pluginIOSSessionToken = activeToken;
            [weakSelf.manager syncPluginsNow:@"account_activation"];
        }
        NSError *activeError = activationIsCurrent || !activeToken.length ? error : nil;
        [weakSelf loadAccountWebsiteWithToken:activeToken activationError:activeError];
    }];
}

- (void)loadAccountWebsiteWithToken:(NSString *)token activationError:(NSError *)error {
    if (!self.viewIfLoaded || self.webView) return;
    NSString *deviceIdentifier = AMCloudDeviceIdentifier();
    if (!deviceIdentifier.length) {
        [self.spinner stopAnimating];
        [self.manager showError:AMCloudError(21,
            @"无法安全保存此设备标识，请解锁设备后重新打开应用") presenter:self];
        return;
    }
    NSDictionary *bootstrap = @{
        @"context": @{
            @"platform": @"ios",
            @"deviceId": deviceIdentifier,
            @"deviceName": AMCloudDeviceName()
        },
        @"token": token ?: @""
    };
    NSData *bootstrapData = [NSJSONSerialization dataWithJSONObject:bootstrap options:0 error:nil];
    NSString *bootstrapJSON = [[NSString alloc] initWithData:bootstrapData
                                                    encoding:NSUTF8StringEncoding] ?: @"{}";
    NSString *source = [NSString stringWithFormat:
        @"(function(){if(location.protocol!=='https:'||location.hostname!=='am.meowcr.cn'||"
         @"(location.port&&location.port!=='443')){return;}var b=%@;"
         @"window.AF_NATIVE_CONTEXT=b.context||{};"
         @"try{var k='am-native-account-bootstrapped';if(sessionStorage.getItem(k)!=='1'){"
         @"if(b.token){localStorage.setItem('af-token',b.token);}else{localStorage.removeItem('af-token');}"
         @"sessionStorage.setItem(k,'1');}}catch(e){}})();",
        bootstrapJSON];
    WKUserContentController *content = [WKUserContentController new];
    [content addUserScript:[[WKUserScript alloc] initWithSource:AMClientPackageRequestScript()
        injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES]];
    [content addUserScript:[[WKUserScript alloc] initWithSource:source
                                                 injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                              forMainFrameOnly:YES]];
    if ([self.page isEqualToString:@"backup"]) {
        [content addUserScript:[[WKUserScript alloc]
            initWithSource:AMCloudBackupTabStyleScript()
             injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
          forMainFrameOnly:YES]];
    }
#if AMPROJ_BETA_DIAGNOSTICS
    if (AMProjBetaDiagnosticsAvailable()) {
        [content addUserScript:[[WKUserScript alloc]
            initWithSource:AMProjBetaDiagnosticsAccountScript()
             injectionTime:WKUserScriptInjectionTimeAtDocumentEnd forMainFrameOnly:YES]];
    }
#endif
    [content addScriptMessageHandler:
        [AMCloudWeakScriptMessageHandler handlerWithTarget:self] name:@"amAccount"];
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.userContentController = content;
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKWebView *webView = [[WKWebView alloc] initWithFrame:CGRectZero
                                            configuration:configuration];
    webView.translatesAutoresizingMaskIntoConstraints = NO;
    webView.navigationDelegate = self;
    webView.customUserAgent = @"AutFengApp/ios AMProjCloud";
    self.webView = webView;
    [self.view insertSubview:webView belowSubview:self.spinner];
    [NSLayoutConstraint activateConstraints:@[
        [webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [webView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [webView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];
    NSString *pageName = [self.page isEqualToString:@"backup"] ? @"backup.html" : @"me.html";
    NSURL *URL = [NSURL URLWithString:
        [NSString stringWithFormat:@"https://am.meowcr.cn/%@?embed=1&platform=ios", pageName]];
    [webView loadRequest:[NSURLRequest requestWithURL:URL
                                         cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                     timeoutInterval:60]];

    if (error && (error.code == 401 || error.code == 403)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"iOS 设备需要重新登录"
                message:error.localizedDescription ?: @"当前设备登录状态已失效"
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                     style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    }
}

- (void)closeAccountWebsite {
    if (self.navigationController.presentingViewController &&
        self.navigationController.viewControllers.firstObject == self) {
        [self.navigationController dismissViewControllerAnimated:YES completion:nil];
    } else {
        [self.navigationController popViewControllerAnimated:YES];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshCrashLogBarButton];
}

- (void)refreshCrashLogBarButton {
    if (![self.page isEqualToString:@"backup"] && AMProjCrashReporterHasRealReport()) {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithTitle:@"崩溃日志" style:UIBarButtonItemStylePlain
                   target:self action:@selector(openSavedCrashLog)];
    } else {
        self.navigationItem.rightBarButtonItem = nil;
    }
}

- (void)openSavedCrashLog {
    AMProjCrashReporterPresentManualSheetFrom(self);
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (![message.name isEqualToString:@"amAccount"] ||
        ![message.body isKindOfClass:NSDictionary.class]) return;
    WKFrameInfo *frameInfo = message.frameInfo;
    WKSecurityOrigin *origin = frameInfo.securityOrigin;
    BOOL trustedOrigin = frameInfo.isMainFrame &&
        [origin.protocol.lowercaseString isEqualToString:@"https"] &&
        [origin.host.lowercaseString isEqualToString:@"am.meowcr.cn"] &&
        (origin.port == 0 || origin.port == 443);
    if (!trustedOrigin) {
        AMCloudDiagnostic(@"cloud.account.web_message_rejected", @{
            @"main_frame": @(frameInfo.isMainFrame),
            @"scheme": origin.protocol ?: @"",
            @"host": origin.host ?: @"",
            @"port": @(origin.port)
        });
        return;
    }
    NSDictionary *body = message.body;
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
    if ([body[@"type"] isEqualToString:@"diagGrant"] &&
        [self.webView.URL.path isEqualToString:@"/me.html"]) {
        NSDictionary *grant = [body[@"diagGrant"] isKindOfClass:NSDictionary.class]
            ? body[@"diagGrant"] : nil;
        BOOL enabled = [grant[@"enabled"] respondsToSelector:@selector(boolValue)]
            ? [grant[@"enabled"] boolValue] : NO;
        double remaining = [grant[@"remainingSeconds"] respondsToSelector:@selector(doubleValue)]
            ? [grant[@"remainingSeconds"] doubleValue] : 0;
        AMProjDiagnosticsSetTemporaryGrant(enabled, remaining);
        return;
    }
    if ([body[@"type"] isEqualToString:@"diagnostics"] &&
        [self.webView.URL.path isEqualToString:@"/me.html"] &&
        AMProjBetaDiagnosticsAvailable() &&
        AMProjDiagnosticsGrantActive()) {
        AMProjBetaDiagnosticsPresent(self);
        return;
    }
#endif
    if ([body[@"type"] isEqualToString:@"profile"]) {
        NSDictionary *profile = [body[@"user"] isKindOfClass:NSDictionary.class]
            ? body[@"user"] : nil;
        if (profile) [self.manager applyAccountProfile:profile];
        return;
    }
    if (![body[@"type"] isEqualToString:@"token"]) return;
    NSString *token = [body[@"token"] isKindOfClass:NSString.class] ? body[@"token"] : @"";
    BOOL stored = token.length ? AMCloudWriteToken(token) : YES;
    if (!token.length) AMCloudDeleteToken();
    AMCloudDiagnostic(@"cloud.account.web_token", @{
        @"present": @(token.length > 0), @"stored": @(stored)
    });
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *URL = navigationAction.request.URL;
    if ([URL.scheme.lowercaseString isEqualToString:@"amproj-handoff"]) {
        decisionHandler(WKNavigationActionPolicyCancel);
        [self handleHandoffURL:URL];
        return;
    }
    if (AMCloudIsTrustedAccountURL(URL)) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }

    BOOL mainNavigation = !navigationAction.targetFrame ||
        navigationAction.targetFrame.isMainFrame;
    AMCloudDiagnostic(@"cloud.account.web_navigation_rejected", @{
        @"url": URL.absoluteString ?: @"",
        @"main_frame": @(mainNavigation)
    });
    if (mainNavigation &&
        ([URL.scheme.lowercaseString isEqualToString:@"https"] ||
         [URL.scheme.lowercaseString isEqualToString:@"http"])) {
        [UIApplication.sharedApplication openURL:URL options:@{}
                               completionHandler:nil];
    }
    decisionHandler(WKNavigationActionPolicyCancel);
}

// handleHandoffURL 处理备份页里的 amproj-handoff:// 动作：
//   amproj-handoff://upload           发起备份新工程（打包->选择->上传自有云）
//   amproj-handoff://import?id=<uuid> 下载云工程并交给系统导入
- (void)handleHandoffURL:(NSURL *)URL {
    NSString *host = URL.host.lowercaseString ?: @"";
    if ([host isEqualToString:@"upload"]) {
        // web 备份页的"完整备份/仅工程"按钮带 ?media=full|project 直选；
        // 无参数时弹"云端备份方式"让选（与导出面板"上传到云端"同一入口）。
        NSString *media = nil;
        NSURLComponents *uploadComponents =
            [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *item in uploadComponents.queryItems) {
            if ([item.name isEqualToString:@"media"]) media = item.value.lowercaseString;
        }
        BOOL started = NO;
        if ([media isEqualToString:@"full"] || [media isEqualToString:@"project"]) {
            started = AMProjStartSelfCloudUploadWithMedia(
                [media isEqualToString:@"full"]);
        } else {
            started = AMProjStartSelfCloudUpload();
        }
        if (!started) {
            [self.manager showError:AMCloudError(40, @"当前界面无法发起备份，请重试")
                          presenter:self];
        }
        return;
    }
    if ([host isEqualToString:@"import"]) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO];
        NSString *projectID = nil;
        for (NSURLQueryItem *item in components.queryItems) {
            if ([item.name isEqualToString:@"id"]) projectID = item.value;
        }
        if (!projectID.length) return;
        __weak typeof(self) weakSelf = self;
        UIViewController *hostVC = self;
        [self.manager.client loadProjects:^(NSDictionary *data, NSError *error) {
            NSArray *projects = [data[@"projects"] isKindOfClass:NSArray.class]
                ? data[@"projects"] : @[];
            NSDictionary *match = nil;
            for (NSDictionary *project in projects) {
                if ([project[@"id"] isKindOfClass:NSString.class] &&
                    [project[@"id"] isEqualToString:projectID]) {
                    match = project;
                    break;
                }
            }
            if (!match) {
                [weakSelf.manager showError:AMCloudError(8, @"云工程不存在或已删除")
                                 presenter:hostVC];
                return;
            }
            [weakSelf.manager downloadAndImportProject:match presenter:hostVC];
        }];
        return;
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)navigation;
    [self.spinner stopAnimating];
    self.spinner.hidden = YES;
    AMCloudDiagnostic(@"cloud.account.web_loaded", @{
        @"url": webView.URL.absoluteString ?: @""
    });
    // 网页登录完成后再从同源 localStorage 读取一次 token。脚本消息仍是主通道，
    // 这里负责覆盖 WKWebView 首次挂载时偶发漏掉消息的情况。
    [webView evaluateJavaScript:
        @"(function(){try{return localStorage.getItem('af-token')||'';}catch(e){return '';}})();"
        completionHandler:^(id value, NSError *error) {
        NSString *token = [value isKindOfClass:NSString.class] ? value : @"";
        if (error || !token.length) return;
        BOOL stored = AMCloudWriteToken(token);
        BOOL verified = stored && [AMCloudReadToken() isEqualToString:token];
        AMCloudDiagnostic(@"cloud.account.web_token_recovered", @{
            @"stored": @(stored), @"verified": @(verified)
        });
    }];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation
       withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self.spinner stopAnimating];
    AMCloudDiagnostic(@"cloud.account.web_failed", @{
        @"error": error.localizedDescription ?: @""
    });
    [self.manager showError:error presenter:self];
}

- (void)dealloc {
    [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"amAccount"];
}

@end

@implementation AMCloudWeakScriptMessageHandler

+ (instancetype)handlerWithTarget:(id<WKScriptMessageHandler>)target {
    AMCloudWeakScriptMessageHandler *handler = [AMCloudWeakScriptMessageHandler new];
    handler.target = target;
    return handler;
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.target userContentController:userContentController didReceiveScriptMessage:message];
}

@end

@interface AMCloudLibraryView : UIView
@property(nonatomic, weak) AMCloudManager *manager;
- (void)reload;
- (void)refreshForPresentation;
@end
extern NSNotificationName const AMCloudLibraryDidChangeNotification;

@implementation AMCloudManager

+ (instancetype)shared {
    static AMCloudManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [AMCloudManager new];
        manager.client = [AMCloudClient new];
    });
    return manager;
}

- (void)installWithImportHandler:(AMCloudImportHandler)importHandler {
    self.importHandler = importHandler;
    self.asyncImportHandler = nil;
    AMCloudCleanupExpiredProjectDownloads();
    NSString *startupToken = nil;
    uint64_t startupGeneration = 0;
    NSString *startupAuthorizationKey = nil;
    AMCloudReadAuthContext(&startupToken, &startupGeneration,
                           &startupAuthorizationKey);
    if (!startupToken.length) {
        AMCloudPluginsRemoveAllIf(^BOOL{
            return AMCloudAuthMatches(nil, startupGeneration);
        });
    } else {
        AMCloudEnforceAuthzHeartbeat(NO);
    }
    AMCloudPluginsInstallBundleHooks();
    AMEditorCustomizationInstall();
    AMCloudInstallProjectsHooks();
    AMCloudAttachVisibleProjectsControllers();
    [NSNotificationCenter.defaultCenter
        addObserver:self selector:@selector(applicationDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification object:nil];
    // 后台保留已挂载内容，回前台先显示缓存，再异步更新列表。
    [NSNotificationCenter.defaultCenter
        addObserver:self selector:@selector(applicationDidEnterBackground:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (!self.pluginSyncInstalled) {
        self.pluginSyncInstalled = YES;
        [NSNotificationCenter.defaultCenter
            addObserver:self selector:@selector(pluginTokenChanged:)
                   name:AMCloudTokenChangedNotification object:nil];
        [NSNotificationCenter.defaultCenter
            addObserver:self selector:@selector(handleHomeAccountNotification:)
                   name:AMHomeUIShowAccountNotification object:nil];
        [NSNotificationCenter.defaultCenter
            addObserver:self selector:@selector(handleDeviceAuthorizationChanged:)
                   name:AMDeviceAuthorizationStateDidChangeNotification object:nil];
        self.pluginSyncTimer = [NSTimer scheduledTimerWithTimeInterval:60.0
            target:self selector:@selector(pluginSyncTimerFired:)
            userInfo:nil repeats:YES];
        self.pluginSyncTimer.tolerance = 10.0;
		if (startupToken.length) {
			[self loadCachedAccountAvatar];
			[self refreshAccountAvatar];
		} else {
			[self clearAccountAvatar];
		}
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            [self syncPluginsNow:@"install"];
        });
    }
    for (NSNumber *delay in @[@0, @1, @3]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            AMCloudInstallProjectsHooks();
            AMCloudAttachVisibleProjectsControllers();
            [self installCloudTabTapWatcher];
            if (delay.doubleValue == 0) [self prepareCloudLibrary];
            [self refreshWindowCloudOverlayVisibility];
        });
    }
}

- (void)installWithAsyncImportHandler:(AMCloudImportAsyncHandler)importHandler {
    [self installWithImportHandler:nil];
    self.asyncImportHandler = importHandler;
}

// r138：编辑��（工作台）、新建工程这类页面上不需要云贴片，
// 但每秒一次的巡检会做整窗截图（drawViewHierarchy）+ 两次全树遍历，
// 正好和用户感觉到的"工作台很卡"对上。这里在巡检入口先做一次廉价判断：
// 不是首页/工程页就整段跳过，并把贴片收起来。
// r153：A/B 开关。设备上存在 Library/AMProjExport.nocloud 时，
// 云贴片相关的一切（挂载、巡检、点击监听）都不工作——用来判断
// "编辑器卡顿"到底是我们的云 UI，还是 AM 自己渲染。
static BOOL AMCloudUIKitDisabled(void) {
    static BOOL disabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *library = [NSSearchPathForDirectoriesInDomains(
            NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
        NSString *flag = [library stringByAppendingPathComponent:@"AMProjExport.nocloud"];
        disabled = [[NSFileManager defaultManager] fileExistsAtPath:flag];
        // 也支持打包时在 Info.plist 里关掉（给 A/B 对照包用）：
        // AMProjCloudUIEnabled = false 时云 UI 整体不工作。
        id plistFlag = NSBundle.mainBundle.infoDictionary[@"AMProjCloudUIEnabled"];
        if ([plistFlag isKindOfClass:NSNumber.class] && ![plistFlag boolValue]) {
            disabled = YES;
        }
        if (disabled) NSLog(@"[AMProjExport] cloud UI disabled by flag");
    });
    return disabled;
}

static BOOL AMCloudOverlayWorkAllowed(void) {
    if (AMCloudUIKitDisabled()) return NO;
    UIApplication *application = UIApplication.sharedApplication;
    if (application.applicationState != UIApplicationStateActive) return NO;
    UIWindow *window = AMCloudActiveWindow();
    if (!window) return NO;
    UIViewController *top = AMCloudTopController(nil);
    if (!top) return NO;
    NSMutableString *names = [NSMutableString string];
    [names appendString:NSStringFromClass(top.class) ?: @""];
    if ([top isKindOfClass:UINavigationController.class]) {
        UIViewController *visible = ((UINavigationController *)top).visibleViewController;
        if (visible) [names appendFormat:@" %@", NSStringFromClass(visible.class) ?: @""];
        top = visible ?: top;
    }
    if ([top isKindOfClass:UITabBarController.class]) {
        UIViewController *selected = ((UITabBarController *)top).selectedViewController;
        if (selected) [names appendFormat:@" %@", NSStringFromClass(selected.class) ?: @""];
    }
    // 便宜的否决：编辑器 / 新建工程 / 效果面板 / 相册选择器里一律不工作。
    for (NSString *keyword in @[@"Editor", @"Workbench", @"CreateVC", @"EffectPicker",
                                @"DocumentPicker", @"PhotoPicker"]) {
        if ([names containsString:keyword]) return NO;
    }
    if (AMCloudProjectsView()) return YES;
    // 真正的判定：工程页才允许。目前最稳的判据就是"页面上有那条分段控件"。
    if (AMCloudIsProjectsControllerClass(top.class)) return YES;
    // 兜底：类名像工程/首页也放行，避免 865 换了类名后整块功能哑掉。
    for (NSString *keyword in @[@"Projects", @"Homepage"]) {
        if ([names containsString:keyword]) return YES;
    }
    UIView *view = top.viewIfLoaded;
    if (!view) return NO;
    return AMCloudFindSegmentControl(view, 0) != nil;
}

static void AMCloudHideWindowOverlayIfNeeded(void) {
    [[AMCloudManager shared] setCloudLibraryVisible:NO];
}

- (void)startCloudOverlayWatchdog {
    // 原生视图可能晚于前台通知恢复；只在本次恢复的一秒内重试，不常驻轮询。
    self.cloudForegroundRecoveryPending = YES;
    NSUInteger generation = self.cloudSelectionGeneration;
    [self reconcileForegroundCloudLibrary];
    for (NSNumber *delay in @[@0.12, @0.42, @1.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != self.cloudSelectionGeneration ||
                !self.cloudForegroundRecoveryPending ||
                UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
            if (delay.doubleValue == 1.0) self.cloudForegroundRecoveryPending = NO;
            [self reconcileForegroundCloudLibrary];
        });
    }
}

- (void)reconcileForegroundCloudLibrary {
    if ([self keepsLibraryBehindOwnedAlert]) return;
    if (!AMCloudOverlayWorkAllowed()) AMCloudHideWindowOverlayIfNeeded();
    else [self refreshWindowCloudOverlayVisibility];
}

- (void)applicationDidEnterBackground:(NSNotification *)notification {
    (void)notification;
    // 取消旧点击回调，但不能卸下用户离开前正在看的云列表。
    if (self.cloudLibraryAlertSelectionGeneration == self.cloudSelectionGeneration)
        self.cloudLibraryAlertSelectionGeneration++;
    self.cloudSelectionGeneration++;
    self.cloudTapTargetKnown = NO;
    self.cloudForegroundRecoveryPending = NO;
    AMCloudDiagnostic(@"cloud.library.background", @{@"mounted": @(self.embeddedLibrary.superview != nil)});
    [self cancelPluginDownloadNotice];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    // 无论编辑器是否活跃，回前台必须执行轻量心跳/过期断权与静默撤权核验；
    // 编辑器活跃期仅推迟首页云端 UI 挂载、类表扫描、头像解码和重资源下载，绝不跳过安全执法。
    AMCloudEnforceForegroundAuthzHeartbeat();
    if (AMEditorPerformanceIsEditorActive()) {
        [self syncPluginsNow:@"did_become_active_editor_authz"];
        return;
    }
#if AMPROJ_BETA_DIAGNOSTICS
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{ AMCloudCaptureLayoutProbe(@"foreground", nil, -2); });
#endif
    [self startCloudOverlayWatchdog];
    AMCloudInstallProjectsHooks();
    AMCloudAttachVisibleProjectsControllers();
    [self installCloudTabTapWatcher];
    [self showPluginDownloadNoticeIfPossible];
    [self syncPluginsNow:@"did_become_active"];
	[self refreshAccountAvatar];
}

- (void)pluginTokenChanged:(NSNotification *)notification {
    (void)notification;
    self.cloudSelectionGeneration++;
    self.cloudForegroundRecoveryPending = NO;
    [self setCloudLibraryVisible:NO];
    self.cachedLibrary = nil;
    self.cloudTapTargetKnown = NO;
    self.pluginSyncOperationID = nil;
    self.pluginSyncInFlight = NO;
    self.pluginSyncPending = NO;
    self.pluginIOSSessionToken = nil;
    self.pluginIOSSessionActivationInFlight = NO;
    self.pluginIOSSessionActivationOperationID = nil;
    [self cancelPluginDownloadNotice];
	if (!AMCloudReadToken().length) {
		[self clearAccountAvatar];
		return;
	}
	[self clearAccountAvatar];
	[self refreshAccountAvatar];
    [self syncPluginsNow:@"token_changed"];
}

- (NSURL *)accountAvatarCacheURL {
    NSURL *directory = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    return [directory URLByAppendingPathComponent:AMCloudAvatarCacheFilename isDirectory:NO];
}

- (void)loadCachedAccountAvatar {
    NSData *data = [NSData dataWithContentsOfURL:[self accountAvatarCacheURL]];
    UIImage *image = data.length ? [UIImage imageWithData:data scale:UIScreen.mainScreen.scale] : nil;
    if (image) {
        self.accountAvatarImage =
            [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        [self updateAccountEntryImage];
        [NSNotificationCenter.defaultCenter
            postNotificationName:AMCloudAvatarChangedNotification object:nil];
    }
}

- (UIImage *)circularAvatarImage:(UIImage *)source {
    if (!source || source.size.width <= 0 || source.size.height <= 0) return nil;
    CGFloat side = 30.0;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 0);
    CGRect bounds = CGRectMake(0, 0, side, side);
    [[UIBezierPath bezierPathWithOvalInRect:bounds] addClip];
    CGFloat scale = MAX(side / source.size.width, side / source.size.height);
    CGSize drawSize = CGSizeMake(source.size.width * scale, source.size.height * scale);
    CGRect drawRect = CGRectMake((side - drawSize.width) * 0.5,
                                 (side - drawSize.height) * 0.5,
                                 drawSize.width, drawSize.height);
    [source drawInRect:drawRect];
    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
	return [result imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

- (NSURL *)resolvedAvatarURL:(NSString *)value {
    NSString *text = [value isKindOfClass:NSString.class] ? [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
    if (!text.length) return nil;
    NSURL *URL = [NSURL URLWithString:text];
    if (!URL.scheme.length) URL = [NSURL URLWithString:text relativeToURL:[NSURL URLWithString:@"https://am.meowcr.cn"]].absoluteURL;
    if (![[URL.scheme lowercaseString] isEqualToString:@"https"]) return nil;
    NSString *host = URL.host.lowercaseString;
    if (![host isEqualToString:@"am.meowcr.cn"] &&
        ![host isEqualToString:@"q.qlogo.cn"] &&
        ![host hasSuffix:@".qlogo.cn"] &&
        ![host hasSuffix:@".qq.com"]) return nil;
    return URL;
}

- (void)applyAccountProfile:(NSDictionary *)profile {
    if (![profile isKindOfClass:NSDictionary.class] || !AMCloudReadToken().length) return;
    id rawValue = profile[@"avatarUrl"] ?: profile[@"avatar_url"];
    if (![rawValue isKindOfClass:NSString.class]) {
        NSDictionary *user = [profile[@"user"] isKindOfClass:NSDictionary.class]
            ? profile[@"user"] : nil;
        rawValue = user[@"avatarUrl"] ?: user[@"avatar_url"];
    }
    NSString *value = [rawValue isKindOfClass:NSString.class] ? rawValue : @"";
    NSURL *URL = [self resolvedAvatarURL:value];
    if (!URL) {
        [self clearAccountAvatar];
        return;
    }
    NSString *URLText = URL.absoluteString;
    if ([self.accountAvatarURL isEqualToString:URLText] && self.accountAvatarImage) {
        [self updateAccountEntryImage];
        return;
    }
    NSString *requestID = NSUUID.UUID.UUIDString;
    self.accountAvatarRequestID = requestID;
    __weak typeof(self) weakSelf = self;
    [self.client loadAvatarURL:URL completion:^(NSData *data, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || ![self.accountAvatarRequestID isEqualToString:requestID] || !AMCloudReadToken().length) return;
        UIImage *decoded = error ? nil : [UIImage imageWithData:data scale:UIScreen.mainScreen.scale];
        UIImage *image = [self circularAvatarImage:decoded];
        if (!image) return;
        self.accountAvatarURL = URLText;
        self.accountAvatarImage = image;
        NSData *cacheData = UIImagePNGRepresentation(image);
        NSError *cacheError = nil;
        BOOL cached = cacheData.length && [cacheData
            writeToURL:[self accountAvatarCacheURL]
               options:NSDataWritingAtomic error:&cacheError];
        AMCloudDiagnostic(@"cloud.avatar.cache_write", @{
            @"success": @(cached),
            @"bytes": @(cacheData.length),
            @"error": cacheError.localizedDescription ?: @""
        });
        [self updateAccountEntryImage];
        [NSNotificationCenter.defaultCenter
            postNotificationName:AMCloudAvatarChangedNotification object:nil];
        UIViewController *account = self.accountController;
        if ([account respondsToSelector:@selector(reloadCloudData)]) {
            [(AMCloudAccountViewController *)account reloadCloudData];
        }
    }];
}

- (void)refreshAccountAvatar {
    if (!AMCloudReadToken().length) {
        [self clearAccountAvatar];
        return;
    }
	if (self.accountAvatarRefreshInFlight) return;
	self.accountAvatarRefreshInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [self.client loadMe:^(NSDictionary *data, NSError *error) {
		weakSelf.accountAvatarRefreshInFlight = NO;
        if (!error && data) [weakSelf applyAccountProfile:data];
    }];
}

- (void)clearAccountAvatar {
    self.accountAvatarRequestID = NSUUID.UUID.UUIDString;
	self.accountAvatarRefreshInFlight = NO;
    self.accountAvatarURL = nil;
    self.accountAvatarImage = nil;
    [NSFileManager.defaultManager removeItemAtURL:[self accountAvatarCacheURL] error:nil];
    [self updateAccountEntryImage];
    [NSNotificationCenter.defaultCenter
        postNotificationName:AMCloudAvatarChangedNotification object:nil];
}

- (void)updateAccountEntryImage {
    AMCloudAttachVisibleProjectsControllers();
    UIViewController *controller = self.lastProjectsController;
    if (controller) [self attachAccountEntryToController:controller];
}

- (void)pluginSyncTimerFired:(NSTimer *)timer {
    (void)timer;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        [self syncPluginsNow:@"foreground_timer"];
    }
}

// 服务器 500/403 时不要每几秒重试一次（日志里能看到 3 秒一轮的轰炸），
// 改成 1 分钟起步的指数退避，上限 15 分钟。
- (void)schedulePluginSyncRetryAfterFailure {
    self.pluginSyncFailureCount += 1;
    NSUInteger steps = MIN(self.pluginSyncFailureCount, 4);
    NSTimeInterval delay = MIN(900.0, 60.0 * pow(2.0, (double)steps));
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf syncPluginsNow:@"retry_after_failure"];
    });
}

- (void)handleDeviceAuthorizationChanged:(NSNotification *)note {
    (void)note;
    if (AMDeviceAuthorizationIsAuthorized()) {
        [self syncPluginsNow:@"device_auth_unlocked"];
    }
}

- (void)syncPluginsNow:(NSString *)reason {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncPluginsNow:reason];
        });
        return;
    }
    if (!AMDeviceAuthorizationIsAuthorized()) {
        return;
    }
    // 编辑器活跃期保留轻量心跳/撤权与异步 manifest 状态检查（管理员停权立刻生效），
    // 仅推迟重资源下载、下载浮窗 UI 与非必要的重型目录安装，避免拖慢实时播放/拖动。
    BOOL lightweightEditorAuthz = AMEditorPerformanceIsEditorActive() &&
        ([reason isEqualToString:@"foreground_timer"] ||
         [reason isEqualToString:@"did_become_active_editor_authz"]);
    if ([reason isEqualToString:@"foreground_timer"] ||
        [reason isEqualToString:@"did_become_active_editor_authz"]) {
        AMCloudEnforceForegroundAuthzHeartbeat();
    }
    // 每轮同步（含回前台）都补一次下载提示：启动早期没有窗口时提示建不
    // 出来，回前台必须能接着显示（编辑器轻量化检查模式不弹浮窗）。
    if (!lightweightEditorAuthz && self.pluginDownloadNoticeBusy && !self.pluginDownloadOverlay) {
        [self showPluginDownloadNoticeIfPossible];
    }
    NSString *token = nil;
    NSString *authorizationKey = nil;
    uint64_t authorizationGeneration = 0;
    AMCloudReadAuthContext(&token, &authorizationGeneration, &authorizationKey);
    if (!token.length) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            AMCloudPluginsRemoveAllIf(^BOOL{
                return AMCloudAuthMatches(nil, authorizationGeneration);
            });
        });
        return;
    }
    if (self.pluginSyncInFlight) {
        if (![reason isEqualToString:@"foreground_timer"]) {
            self.pluginSyncPending = YES;
        }
        return;
    }
    if (![self.pluginIOSSessionToken isEqualToString:token]) {
        [self activateIOSSessionThenSyncPlugins:reason token:token
                                      generation:authorizationGeneration];
        return;
    }
    self.pluginSyncInFlight = YES;
    self.pluginCatalogRepairAttempted = NO;
    NSString *operationID = NSUUID.UUID.UUIDString;
    self.pluginSyncOperationID = operationID;
    AMCloudDiagnostic(@"cloud.plugins.sync_begin", @{ @"reason": reason ?: @"unknown" });
    __weak typeof(self) weakSelf = self;
    [self.client loadPluginManifest:^(NSDictionary *manifest, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
        if (!AMCloudAuthMatches(token, authorizationGeneration)) {
            [self finishPluginSyncAllowingPending:YES];
            return;
        }
        if (error) {
            [self schedulePluginSyncRetryAfterFailure];
            AMCloudDiagnostic(@"cloud.plugins.manifest_failed", @{
                @"reason": reason ?: @"unknown",
                @"error": error.localizedDescription ?: @""
            });
            [self finishPluginSyncAllowingPending:NO];
            return;
        }
        BOOL enabled = [manifest[@"enabled"] boolValue];
        if (enabled && lightweightEditorAuthz && !AMCloudAuthzHeartbeatFresh()) {
            // 心跳已过期且静默续期尚未成功前，保持已断权状态且不误废本地缓存目录。
            [self finishPluginSyncAllowingPending:NO];
            return;
        }
        NSNumber *protocolVersion = [manifest[@"protocolVersion"] isKindOfClass:NSNumber.class]
            ? manifest[@"protocolVersion"] : nil;
        NSArray<NSDictionary *> *plugins = [manifest[@"plugins"] isKindOfClass:NSArray.class]
            ? manifest[@"plugins"] : nil;
        if (enabled && protocolVersion.integerValue == 2 && plugins) {
            NSNumber *revision = [manifest[@"catalogRevision"] isKindOfClass:NSNumber.class]
                ? manifest[@"catalogRevision"] : @0;
            [self syncPluginCatalog:plugins revision:revision token:token
              authorizationGeneration:authorizationGeneration
                     authorizationKey:authorizationKey operationID:operationID
                  deferHeavyResources:lightweightEditorAuthz];
            return;
        }
        NSDictionary *release = [manifest[@"release"] isKindOfClass:NSDictionary.class]
            ? manifest[@"release"] : nil;
        if (!enabled || !release) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                BOOL cleared = AMCloudPluginsRemoveAllIf(^BOOL{
                    return AMCloudAuthMatches(token, authorizationGeneration);
                });
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
                    if (cleared) {
                        AMCloudDiagnostic(@"cloud.plugins.cleared", @{
                            @"reason": enabled ? @"no_published_release" : @"permission_disabled"
                        });
                    }
                    [self finishPluginSyncAllowingPending:YES];
                });
            });
            return;
        }
        NSString *releaseID = [release[@"id"] isKindOfClass:NSString.class]
            ? release[@"id"] : nil;
        NSString *sha256 = [release[@"sha256"] isKindOfClass:NSString.class]
            ? [release[@"sha256"] lowercaseString] : nil;
        NSDictionary *state = AMCloudPluginsCurrentState();
        if (![state[@"release_id"] isEqualToString:releaseID] ||
            ![[state[@"sha256"] lowercaseString] isEqualToString:sha256]) {
            AMCloudPluginsActivateInstalledRelease(
                releaseID, sha256, authorizationKey, authorizationGeneration);
            state = AMCloudPluginsCurrentState();
        }
        if (releaseID.length && sha256.length == 64 &&
            [state[@"release_id"] isEqualToString:releaseID] &&
            [[state[@"sha256"] lowercaseString] isEqualToString:sha256]) {
            AMCloudDiagnostic(@"cloud.plugins.up_to_date", @{
                @"release_id": releaseID,
                @"effect_count": state[@"effect_count"] ?: @0
            });
            [self finishPluginSyncAllowingPending:YES];
            return;
        }
        if (lightweightEditorAuthz && AMEditorPerformanceIsEditorActive()) {
            AMCloudDiagnostic(@"cloud.plugins.deferred_in_editor", @{
                @"release_id": releaseID ?: @"",
                @"reason": reason ?: @"unknown"
            });
            [self finishPluginSyncAllowingPending:NO];
            return;
        }
        [self beginPluginDownloadNoticeForRelease:release operationID:operationID
            token:token authorizationGeneration:authorizationGeneration];
        [self.client downloadPluginRelease:release progress:^(long long completedBytes,
                                                               long long totalBytes) {
            [self updatePluginDownloadNoticeCompletedBytes:completedBytes
                                                totalBytes:totalBytes
                                            completedItems:0 totalItems:1
                                              operationID:operationID];
        } completion:^(NSDictionary *download, NSError *downloadError) {
            NSURL *archiveURL = [download[@"url"] isKindOfClass:NSURL.class]
                ? download[@"url"] : nil;
            NSURL *cleanupURL = [download[@"cleanup"] isKindOfClass:NSURL.class]
                ? download[@"cleanup"] : archiveURL;
            if (![self.pluginSyncOperationID isEqualToString:operationID]) {
                if (cleanupURL) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:nil];
                    });
                }
                return;
            }
            if (!AMCloudAuthMatches(token, authorizationGeneration)) {
                if (cleanupURL) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:nil];
                    });
                }
                [self finishPluginDownloadNoticeInstalled:NO state:nil error:nil
                    cancelled:YES operationID:operationID];
                [self finishPluginSyncAllowingPending:YES];
                return;
            }
            if (downloadError || !archiveURL) {
                AMCloudDiagnostic(@"cloud.plugins.download_failed", @{
                    @"release_id": releaseID ?: @"",
                    @"error": downloadError.localizedDescription ?: @"missing download"
                });
                [self finishPluginDownloadNoticeInstalled:NO state:nil
                    error:downloadError ?: AMCloudError(24, @"云端插件下载失败")
                    cancelled:NO operationID:operationID];
                [self finishPluginSyncAllowingPending:NO];
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *installError = nil;
                BOOL tokenUnchanged = AMCloudAuthMatches(token, authorizationGeneration);
                BOOL installed = tokenUnchanged && AMCloudPluginsInstallArchive(
                    archiveURL, releaseID, sha256, authorizationKey,
                    authorizationGeneration, ^BOOL(dispatch_block_t commit) {
                        return AMCloudCommitIfAuthMatches(
                            token, authorizationGeneration, commit);
                    }, &installError);
                if (installed && !AMCloudAuthMatches(token, authorizationGeneration)) {
                    installed = NO;
                    tokenUnchanged = NO;
                }
                [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
                    if (installed) {
                        NSDictionary *newState = AMCloudPluginsCurrentState();
                        AMCloudDiagnostic(@"cloud.plugins.installed", @{
                            @"release_id": releaseID ?: @"",
                            @"effect_count": newState[@"effect_count"] ?: @0
                        });
                        [self finishPluginDownloadNoticeInstalled:YES state:newState
                            error:nil cancelled:NO operationID:operationID];
                    } else if (tokenUnchanged) {
                        AMCloudDiagnostic(@"cloud.plugins.install_failed", @{
                            @"release_id": releaseID ?: @"",
                            @"error": installError.localizedDescription ?: @"unknown"
                        });
                        [self finishPluginDownloadNoticeInstalled:NO state:nil
                            error:installError ?: AMCloudError(25, @"云端插件安装失败")
                            cancelled:NO operationID:operationID];
                    } else {
                        [self finishPluginDownloadNoticeInstalled:NO state:nil
                            error:nil cancelled:YES operationID:operationID];
                    }
                    [self finishPluginSyncAllowingPending:installed || !tokenUnchanged];
                });
            });
        }];
    }];
}

// r89：从磁盘持久化状态重建运行时激活态。state.json 校验通过即恢复可见；
// 校验失败（密钥/指纹/清单身份不符）则清掉目录，让下一轮 sync 走全量下载
// 重建——保证"已下载过但不显示"永远有出口。
- (void)activatePersistedCatalogAfterSync:(NSArray<NSDictionary *> *)plugins
                                 revision:(NSNumber *)revision
                                    token:(NSString *)token
                  authorizationGeneration:(uint64_t)authorizationGeneration
                         authorizationKey:(NSString *)authorizationKey
                              operationID:(NSString *)operationID {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL restored = AMCloudPluginsRestoreInstalledReleaseForAuthorization(
            authorizationKey, authorizationGeneration);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
            if (!AMCloudAuthMatches(token, authorizationGeneration)) {
                [self finishPluginSyncAllowingPending:YES];
                return;
            }
            if (restored) {
                AMCloudDiagnostic(@"cloud.plugins.runtime_reactivated", @{
                    @"plugin_count": @(plugins.count)
                });
                [self finishPluginSyncAllowingPending:YES];
                return;
            }
            // 持久化状态救不回来：清目录（保留 items 供对账），下一轮
            // sync 会用磁盘 item.json 零下载重建目录；items 也坏时才会
            // 真正重新下载。
            AMCloudDiagnostic(@"cloud.plugins.runtime_reactivation_failed", @{
                @"plugin_count": @(plugins.count)
            });
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                // 只废 catalog/state，绝不连 items/ 一起删：覆盖更新换 IPA
                // 之后走的就是这条路，以前 RemoveAllIf 会把已下载的插件包
                // 全删掉，导致下一轮 manifest 只能全量重下（223 个包，用户
                // 完全无感知）。保留 items 后 item.json 对账即可零下载重建。
                AMCloudPluginsInvalidateCatalogPreservingItemsIf(^BOOL{
                    return AMCloudAuthMatches(token, authorizationGeneration);
                });
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
                    self.pluginSyncPending = YES;
                    [self finishPluginSyncAllowingPending:YES];
                });
            });
        });
    });
}

- (void)syncPluginCatalog:(NSArray<NSDictionary *> *)plugins
                 revision:(NSNumber *)revision
                     token:(NSString *)token
   authorizationGeneration:(uint64_t)authorizationGeneration
          authorizationKey:(NSString *)authorizationKey
               operationID:(NSString *)operationID
       deferHeavyResources:(BOOL)deferHeavyResources {
    // Historical official mirrors are excluded only when the backend marks
    // them explicitly. This preserves all unmarked custom com.autfeng items.
    NSMutableArray<NSDictionary *> *visiblePlugins =
        [NSMutableArray arrayWithCapacity:plugins.count];
    for (NSDictionary *plugin in plugins ?: @[]) {
        if (AMCloudManifestItemIsOfficialAlias(plugin)) {
            AMCloudDiagnostic(@"cloud.plugins.official_alias_skipped", @{
                @"plugin_id": [plugin[@"id"] isKindOfClass:NSString.class]
                    ? plugin[@"id"] : @"",
                @"effect_id": [plugin[@"effectId"] isKindOfClass:NSString.class]
                    ? plugin[@"effectId"] : @""
            });
            continue;
        }
        [visiblePlugins addObject:plugin];
    }
    plugins = visiblePlugins;
    // 空清单保护：清单没有插件但本地还有已装目录（权限闪断/服务异常）时，
    // 绝不激活空目录把已装效果清零——只结束本轮同步并保住现状。
    NSDictionary *preState = AMCloudPluginsCurrentState();
    NSArray *preInstalled = [preState[@"plugins"] isKindOfClass:NSArray.class]
        ? preState[@"plugins"] : @[];
    if (plugins.count == 0 && preInstalled.count > 0) {
        AMCloudDiagnostic(@"cloud.plugins.empty_manifest_kept_installed", @{
            @"installed": @(preInstalled.count)
        });
        [self finishPluginSyncAllowingPending:YES];
        return;
    }
    NSDictionary *state = AMCloudPluginsCurrentState();
    NSArray *installed = [state[@"plugins"] isKindOfClass:NSArray.class] ? state[@"plugins"] : @[];
    NSMutableDictionary<NSString *, NSDictionary *> *installedByID = [NSMutableDictionary dictionary];
    for (NSDictionary *item in installed) {
        NSString *itemID = [item[@"id"] isKindOfClass:NSString.class] ? item[@"id"] : nil;
        if (itemID.length) installedByID[itemID] = item;
    }
    NSMutableArray<NSDictionary *> *pending = [NSMutableArray array];
	BOOL catalogMatches = installed.count == plugins.count;
    for (NSDictionary *plugin in plugins) {
        NSString *pluginID = [plugin[@"id"] isKindOfClass:NSString.class] ? plugin[@"id"] : nil;
        NSDictionary *version = [plugin[@"version"] isKindOfClass:NSDictionary.class]
            ? plugin[@"version"] : nil;
        NSString *versionID = [version[@"id"] isKindOfClass:NSString.class]
            ? version[@"id"] : nil;
        NSString *sha = [version[@"sha256"] isKindOfClass:NSString.class]
            ? [version[@"sha256"] lowercaseString] : nil;
        NSDictionary *local = pluginID.length ? installedByID[pluginID] : nil;
        if (!local && pluginID.length && versionID.length) {
            // 状态失效（授权代数/协议版本/底包指纹变化）不等于文件失效：
            // items/ 目录里装好的插件按 pluginID/versionID 落盘且带 item.json，
            // 直接拿它与清单对账，全部命中就零下载重建目录（升级/中断后续传）。
            NSDictionary *disk = AMCloudPluginsInstalledItemMetadataFromDisk(
                pluginID, versionID);
            if (disk) local = disk;
        }
        NSString *kind = [plugin[@"kind"] isKindOfClass:NSString.class]
            ? [plugin[@"kind"] lowercaseString] : @"custom_plugin";
        NSString *effectID = [plugin[@"effectId"] isKindOfClass:NSString.class]
            ? plugin[@"effectId"] : nil;
        NSString *targetPath = [plugin[@"targetPath"] isKindOfClass:NSString.class]
            ? plugin[@"targetPath"] : nil;
        BOOL legacyPathOverride = [plugin[@"legacyPathOverride"] boolValue] ||
            [plugin[@"legacy_path_override"] boolValue];
        NSString *localKind = [local[@"kind"] isKindOfClass:NSString.class]
            ? [local[@"kind"] lowercaseString] : @"custom_plugin";
        NSString *localEffectID = [local[@"effect_id"] isKindOfClass:NSString.class]
            ? local[@"effect_id"] : nil;
        NSString *localTargetPath = [local[@"target_path"] isKindOfClass:NSString.class]
            ? local[@"target_path"] : nil;
        BOOL localLegacyPathOverride = [local[@"legacyPathOverride"] boolValue] ||
            [local[@"legacy_path_override"] boolValue];
        if (![local[@"version_id"] isEqualToString:versionID] ||
            ![[local[@"sha256"] lowercaseString] isEqualToString:sha] ||
            ![localKind isEqualToString:kind] ||
            ![localEffectID isEqualToString:effectID] ||
            ![localTargetPath isEqualToString:targetPath] ||
            localLegacyPathOverride != legacyPathOverride) {
            [pending addObject:plugin];
			catalogMatches = NO;
        }
    }
    BOOL sameRevision = [state[@"protocol_version"] integerValue] ==
        AMCloudPluginsCatalogProtocolVersion &&
        [state[@"catalog_revision"] longLongValue] == revision.longLongValue;
	if (pending.count == 0 && sameRevision && catalogMatches) {
        AMCloudDiagnostic(@"cloud.plugins.catalog_up_to_date", @{
            @"plugin_count": @(plugins.count), @"catalog_revision": revision ?: @0
        });
        // r89 自愈：state.json 与清单一致不代表运行时已激活。权限闪断/
        // 指纹变化会让持久化激活失败并把内存态清空；这条路径以前直接
        // return，效果从此永远隐形且不再下载。这里若内存态丢失就重激活。
        NSDictionary *runtimeState = AMCloudPluginsCurrentState();
        if (![runtimeState[@"plugins"] isKindOfClass:NSArray.class] ||
            [runtimeState[@"plugins"] count] != plugins.count) {
            AMCloudDiagnostic(@"cloud.plugins.runtime_reactivation_needed", @{
                @"plugin_count": @(plugins.count),
                @"runtime_active": @(runtimeState != nil)
            });
            [self activatePersistedCatalogAfterSync:plugins revision:revision
                token:token authorizationGeneration:authorizationGeneration
              authorizationKey:authorizationKey operationID:operationID];
            return;
        }
        [self finishPluginSyncAllowingPending:YES];
        return;
    }
    if (pending.count > 0) {
        if (deferHeavyResources && AMEditorPerformanceIsEditorActive()) {
            // 权限仍然有效，但新插件下载与浮窗安装属于重资源操作，推迟到退出编辑器后再执行，不抢占播放资源。
            AMCloudDiagnostic(@"cloud.plugins.deferred_in_editor", @{
                @"pending_count": @(pending.count),
                @"catalog_revision": revision ?: @0
            });
            [self finishPluginSyncAllowingPending:NO];
            return;
        }
        long long totalBytes = 0;
        BOOL requiresRestart = NO;
        for (NSDictionary *plugin in pending) {
            NSDictionary *version = [plugin[@"version"] isKindOfClass:NSDictionary.class]
                ? plugin[@"version"] : nil;
            totalBytes += [version[@"sizeBytes"] longLongValue];
            NSString *kind = [plugin[@"kind"] isKindOfClass:NSString.class]
                ? [plugin[@"kind"] lowercaseString] : @"custom_plugin";
            requiresRestart = requiresRestart ||
                [kind isEqualToString:@"builtin_override"] ||
                [plugin[@"restartRequired"] boolValue];
        }
        NSDictionary *notice = @{ @"version": [NSString stringWithFormat:@"%lu 个插件",
            (unsigned long)pending.count], @"sizeBytes": @(totalBytes),
            @"restartRequired": @(requiresRestart) };
        [self beginPluginDownloadNoticeForRelease:notice operationID:operationID
            token:token authorizationGeneration:authorizationGeneration];
        self.pluginDownloadTotalItems = pending.count;
    }
    [self downloadPluginCatalogItems:pending index:0 token:token
      authorizationGeneration:authorizationGeneration operationID:operationID
        completion:^(NSError *downloadError) {
        if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
        if (downloadError || !AMCloudAuthMatches(token, authorizationGeneration)) {
            [self finishPluginDownloadNoticeInstalled:NO state:nil
                error:downloadError cancelled:!downloadError operationID:operationID];
            [self finishPluginSyncAllowingPending:downloadError == nil];
            return;
        }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *activationError = nil;
                BOOL activated = AMCloudPluginsActivateCatalog(
                plugins, revision, authorizationKey, authorizationGeneration,
                ^BOOL(dispatch_block_t commit) {
                    return AMCloudCommitIfAuthMatches(token, authorizationGeneration, commit);
                }, &activationError);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
                    if (!activated && !self.pluginCatalogRepairAttempted) {
                        self.pluginCatalogRepairAttempted = YES;
                        AMCloudDiagnostic(@"cloud.plugins.catalog_repair_reason", @{
                            @"error": activationError.localizedDescription ?: @""
                        });
                        NSError *originalError = activationError;
                        AMCloudDiagnostic(@"cloud.plugins.catalog_repair_begin", @{
                            @"plugin_count": @(plugins.count),
                            @"error": originalError.localizedDescription ?: @""
                        });
                        [self.pluginDownloadOverlay removeFromSuperview];
                        self.pluginDownloadOverlay = nil;
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                            BOOL cleared = AMCloudPluginsRemoveAllIf(^BOOL{
                                return AMCloudAuthMatches(token, authorizationGeneration);
                            });
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if (![self.pluginSyncOperationID isEqualToString:operationID]) return;
                                if (!AMCloudAuthMatches(token, authorizationGeneration)) {
                                    [self finishPluginDownloadNoticeInstalled:NO state:nil
                                        error:nil cancelled:YES operationID:operationID];
                                    [self finishPluginSyncAllowingPending:YES];
                                    return;
                                }
                                if (cleared) {
                                    AMCloudDiagnostic(@"cloud.plugins.catalog_repair_retry", @{
                                        @"plugin_count": @(plugins.count)
                                    });
                                    [self syncPluginCatalog:plugins revision:revision token:token
                                        authorizationGeneration:authorizationGeneration
                                        authorizationKey:authorizationKey operationID:operationID
                                             deferHeavyResources:deferHeavyResources];
                                    return;
                                }
                                AMCloudDiagnostic(@"cloud.plugins.catalog_repair_failed", @{
                                    @"error": originalError.localizedDescription ?: @""
                                });
                                [self finishPluginDownloadNoticeInstalled:NO state:nil
                                    error:originalError cancelled:NO operationID:operationID];
                                [self finishPluginSyncAllowingPending:NO];
                            });
                        });
                        return;
                    }
                    if (!activated) {
                        NSDictionary *failedState = AMCloudPluginsCurrentState();
                        if ([failedState[@"release_id"] isKindOfClass:NSString.class]) {
                            BOOL clearedLegacyRelease = AMCloudPluginsRemoveAllIf(^BOOL{
                                return AMCloudAuthMatches(token, authorizationGeneration);
                            });
                            if (clearedLegacyRelease) {
                                AMCloudDiagnostic(@"cloud.plugins.legacy_release_cleared", @{
                                    @"reason": @"catalog_activation_failed"
                                });
                            }
                        }
                    }
                    NSDictionary *newState = activated ? AMCloudPluginsCurrentState() : nil;
                    AMCloudDiagnostic(activated ? @"cloud.plugins.catalog_activated" :
                        @"cloud.plugins.catalog_activation_failed", @{
                    @"plugin_count": @(plugins.count),
                    @"error": activationError.localizedDescription ?: @""
                });
                [self finishPluginDownloadNoticeInstalled:activated state:newState
                    error:activationError cancelled:NO operationID:operationID];
                [self finishPluginSyncAllowingPending:activated];
            });
        });
    }];
}

- (void)activateIOSSessionThenSyncPlugins:(NSString *)reason
                                    token:(NSString *)token
                              generation:(uint64_t)generation {
    if (!token.length || !AMCloudAuthMatches(token, generation)) return;
    if (self.pluginIOSSessionActivationInFlight) return;
    NSString *operationID = NSUUID.UUID.UUIDString;
    self.pluginIOSSessionActivationInFlight = YES;
    self.pluginIOSSessionActivationOperationID = operationID;
    __weak typeof(self) weakSelf = self;
    [self.client activateIOSSession:^(id data, NSError *error) {
        (void)data;
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (![self.pluginIOSSessionActivationOperationID isEqualToString:operationID]) return;
        self.pluginIOSSessionActivationInFlight = NO;
        self.pluginIOSSessionActivationOperationID = nil;
        if (!AMCloudAuthMatches(token, generation)) return;
        if (error) {
            AMCloudDiagnostic(@"cloud.plugins.session_activation_failed", @{
                @"reason": reason ?: @"unknown",
                @"error": error.localizedDescription ?: @""
            });
            return;
        }
        self.pluginIOSSessionToken = token;
        [self syncPluginsNow:@"session_activation"];
    }];
}

- (void)downloadPluginCatalogItems:(NSArray<NSDictionary *> *)plugins
                             index:(NSUInteger)index
                             token:(NSString *)token
           authorizationGeneration:(uint64_t)authorizationGeneration
                      operationID:(NSString *)operationID
                        completion:(void (^)(NSError *error))completion {
    if (index >= plugins.count) {
        if (completion) completion(nil);
        return;
    }
    NSDictionary *plugin = plugins[index];
    NSDictionary *version = [plugin[@"version"] isKindOfClass:NSDictionary.class]
        ? plugin[@"version"] : nil;
    long long itemBytes = [version[@"sizeBytes"] longLongValue];
    __block long long lastReportedBytes = 0;
    [self.client downloadPluginItem:plugin progress:^(long long completedBytes,
                                                       long long totalBytes) {
        if (![self.pluginSyncOperationID isEqualToString:operationID] ||
            ![self.pluginDownloadNoticeOperationID isEqualToString:operationID] ||
            !AMCloudAuthMatches(token, authorizationGeneration)) return;
        long long delta = MAX(0, completedBytes - lastReportedBytes);
        lastReportedBytes = MAX(lastReportedBytes, completedBytes);
        self.pluginDownloadCompletedBytes += delta;
        [self updatePluginDownloadNoticeCompletedBytes:self.pluginDownloadCompletedBytes
                                            totalBytes:self.pluginDownloadExpectedBytes
                                        completedItems:index totalItems:plugins.count
                                          operationID:operationID];
    } completion:^(NSDictionary *download, NSError *error) {
        NSURL *archiveURL = [download[@"url"] isKindOfClass:NSURL.class] ? download[@"url"] : nil;
        NSURL *cleanupURL = [download[@"cleanup"] isKindOfClass:NSURL.class]
            ? download[@"cleanup"] : archiveURL;
        if (![self.pluginSyncOperationID isEqualToString:operationID] ||
            !AMCloudAuthMatches(token, authorizationGeneration)) {
            if (cleanupURL) [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:nil];
            if (completion) completion(AMCloudError(NSURLErrorCancelled, @"单插件同步已取消"));
            return;
        }
        if (error || !archiveURL) {
            if (cleanupURL) [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:nil];
            if (completion) completion(error ?: AMCloudError(24, @"单插件下载失败"));
            return;
        }
        NSDictionary *version = [plugin[@"version"] isKindOfClass:NSDictionary.class]
            ? plugin[@"version"] : nil;
        NSString *pluginID = [plugin[@"id"] isKindOfClass:NSString.class] ? plugin[@"id"] : nil;
        NSString *versionID = [version[@"id"] isKindOfClass:NSString.class] ? version[@"id"] : nil;
        NSString *sha = [version[@"sha256"] isKindOfClass:NSString.class]
            ? [version[@"sha256"] lowercaseString] : nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *installError = nil;
            BOOL installed = AMCloudPluginsInstallItemArchiveWithMetadata(
                archiveURL, pluginID, versionID, sha, plugin, &installError);
            [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!installed) {
                    if (completion) completion(installError ?: AMCloudError(25, @"单插件安装失败"));
                    return;
                }
                if (lastReportedBytes < itemBytes) {
                    self.pluginDownloadCompletedBytes += itemBytes - lastReportedBytes;
                }
                [self updatePluginDownloadNoticeCompletedBytes:self.pluginDownloadCompletedBytes
                                                    totalBytes:self.pluginDownloadExpectedBytes
                                                completedItems:index + 1 totalItems:plugins.count
                                                  operationID:operationID];
                [self downloadPluginCatalogItems:plugins index:index + 1 token:token
                  authorizationGeneration:authorizationGeneration operationID:operationID
                    completion:completion];
            });
        });
    }];
}

- (void)beginPluginDownloadNoticeForRelease:(NSDictionary *)release
                                operationID:(NSString *)operationID
                                      token:(NSString *)token
                         authorizationGeneration:(uint64_t)authorizationGeneration {
    if (!operationID.length || !token.length ||
        !AMCloudAuthMatches(token, authorizationGeneration)) return;
    NSNumber *size = [release[@"sizeBytes"] isKindOfClass:NSNumber.class]
        ? release[@"sizeBytes"] : nil;
    self.pluginDownloadNoticeOperationID = operationID;
    self.pluginDownloadNoticeToken = token;
    self.pluginDownloadNoticeGeneration = authorizationGeneration;
    self.pluginDownloadRequiresRestart = [release[@"restartRequired"] boolValue] ||
        [release[@"restart_required"] boolValue];
    self.pluginDownloadNoticeTitle = @"正在下载云端插件";
    self.pluginDownloadNoticeMessage = size.longLongValue > 0
        ? [NSString stringWithFormat:@"已准备下载 %@，下载完成后会自动安装。",
                                      AMCloudByteText(size.longLongValue)]
        : @"正在准备云端插件，下载完成后会自动安装。";
    if (self.pluginDownloadRequiresRestart) {
        self.pluginDownloadNoticeMessage = [self.pluginDownloadNoticeMessage
            stringByAppendingString:@"部分插件需要彻底关闭并重新打开 App 后生效。"];
    }
    self.pluginDownloadNoticeRetryCount = 0;
    self.pluginDownloadExpectedBytes = MAX(0, size.longLongValue);
    self.pluginDownloadCompletedBytes = 0;
    self.pluginDownloadCompletedItems = 0;
    self.pluginDownloadTotalItems = 1;
    self.pluginDownloadNoticeBusy = YES;
    self.pluginDownloadNoticeSuppressed = NO;
    [self showPluginDownloadNoticeIfPossible];
}

- (void)updatePluginDownloadNoticeCompletedBytes:(long long)completedBytes
                                      totalBytes:(long long)totalBytes
                                  completedItems:(NSUInteger)completedItems
                                      totalItems:(NSUInteger)totalItems
                                    operationID:(NSString *)operationID {
    if (![self.pluginDownloadNoticeOperationID isEqualToString:operationID] ||
        !self.pluginDownloadNoticeBusy) return;
    self.pluginDownloadCompletedBytes = MAX(0, completedBytes);
    if (totalBytes > 0) self.pluginDownloadExpectedBytes = totalBytes;
    self.pluginDownloadCompletedItems = completedItems;
    if (totalItems > 0) self.pluginDownloadTotalItems = totalItems;
    UIView *overlay = self.pluginDownloadOverlay;
    // 启动早期（或切后台）时还没有 key window，overlay 建不出来；以前这里
    // 直接 return，于是整轮下载直到结束都不会再弹——用户完全无感知。现在
    // 进度一到就把提示补上。
    if (!overlay) {
        [self showPluginDownloadNoticeIfPossible];
        return;
    }
    AMCloudGradientProgressView *progressView = [overlay viewWithTag:7311];
    UILabel *progressLabel = [overlay viewWithTag:7312];
    UILabel *message = [overlay viewWithTag:7313];
    if (!progressView || !progressLabel) return;
    CGFloat progress = self.pluginDownloadExpectedBytes > 0
        ? (CGFloat)self.pluginDownloadCompletedBytes /
          (CGFloat)self.pluginDownloadExpectedBytes : 0;
    progressView.progress = progress;
    NSString *bytes = self.pluginDownloadExpectedBytes > 0
        ? [NSString stringWithFormat:@"%@ / %@",
            AMCloudByteText(MIN(self.pluginDownloadCompletedBytes,
                                self.pluginDownloadExpectedBytes)),
            AMCloudByteText(self.pluginDownloadExpectedBytes)]
        : @"正在连接云端";
    NSString *items = self.pluginDownloadTotalItems > 1
        ? [NSString stringWithFormat:@" · %lu/%lu 个插件",
            (unsigned long)MIN(self.pluginDownloadCompletedItems,
                               self.pluginDownloadTotalItems),
            (unsigned long)self.pluginDownloadTotalItems] : @"";
    progressLabel.text = [bytes stringByAppendingString:items];
    if (message) {
        message.text = progress > 0
            ? [NSString stringWithFormat:@"正在下载，已完成 %.0f%%。安装完成前请保持软件运行。",
                                          MIN(progress, 1) * 100]
            : self.pluginDownloadNoticeMessage;
    }
}

- (void)finishPluginDownloadNoticeInstalled:(BOOL)installed
                                      state:(NSDictionary *)state
                                      error:(NSError *)error
                                  cancelled:(BOOL)cancelled
                                operationID:(NSString *)operationID {
    if (![self.pluginDownloadNoticeOperationID isEqualToString:operationID]) return;
    BOOL authenticationMatches = AMCloudAuthMatches(
        self.pluginDownloadNoticeToken, self.pluginDownloadNoticeGeneration);
    if (cancelled || !authenticationMatches) {
        [self cancelPluginDownloadNotice];
        return;
    }
    NSNumber *effectCount = [state[@"effect_count"] isKindOfClass:NSNumber.class]
        ? state[@"effect_count"] : nil;
    if (!installed) {
        static BOOL failureNoticeShown = NO;
        if (failureNoticeShown) {
            [self cancelPluginDownloadNotice];
            return;
        }
        failureNoticeShown = YES;
    }
    self.pluginDownloadNoticeBusy = NO;
    self.pluginDownloadNoticeSuppressed = NO;
    self.pluginDownloadNoticeTitle = installed
        ? @"云端插件下载完成" : @"云端插件下载失败";
    self.pluginDownloadNoticeMessage = installed
        ? (effectCount.unsignedIntegerValue > 0
            ? [NSString stringWithFormat:@"已安装 %@ 个插件效果，重新打开效果页面即可使用。",
                                          effectCount]
            : @"插件已经安装，重新打开效果页面即可使用。")
        : (error.localizedDescription ?: @"请检查网络后重新打开软件重试。");
    if (installed && self.pluginDownloadRequiresRestart) {
        self.pluginDownloadNoticeMessage = [NSString stringWithFormat:
            @"BuiltinEffects 云端修复已安装（%@ 个效果），请彻底关闭并重新打开应用后生效。",
            effectCount ?: @0];
    }
    self.pluginDownloadCompletedBytes = installed ? self.pluginDownloadExpectedBytes : 0;
    [self.pluginDownloadOverlay removeFromSuperview];
    self.pluginDownloadOverlay = nil;
    [self showPluginDownloadNoticeIfPossible];
}

- (void)showPluginDownloadNoticeIfPossible {
    if (!self.pluginDownloadNoticeOperationID.length ||
        (self.pluginDownloadNoticeBusy && self.pluginDownloadNoticeSuppressed) ||
        self.pluginDownloadOverlay) return;
    if (!AMCloudAuthMatches(self.pluginDownloadNoticeToken,
                            self.pluginDownloadNoticeGeneration)) {
        [self cancelPluginDownloadNotice];
        return;
    }
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
        if (window) break;
    }
    if (!window) {
        // 没有前台窗口就等一下再来：整轮下载可能几十分钟，提示必须能补上，
        // 否则用户全程不知道插件在下载、更不知道要重启才生效。
        if (self.pluginDownloadNoticeOperationID.length &&
            !self.pluginDownloadOverlay &&
            self.pluginDownloadNoticeRetryCount < 120) {
            self.pluginDownloadNoticeRetryCount += 1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self showPluginDownloadNoticeIfPossible];
            });
        }
        return;
    }
    self.pluginDownloadNoticeRetryCount = 0;

    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.24];
    UIView *panel = [UIView new];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.backgroundColor = [UIColor colorWithRed:0.96 green:0.995 blue:0.995 alpha:1.0];
    panel.layer.cornerRadius = 24;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 1;
    panel.layer.borderColor = [AMCloudBrandColor() colorWithAlphaComponent:0.18].CGColor;
    [overlay addSubview:panel];

    UIView *iconBadge = [UIView new];
    iconBadge.translatesAutoresizingMaskIntoConstraints = NO;
    iconBadge.backgroundColor = [AMCloudBrandColor() colorWithAlphaComponent:0.12];
    iconBadge.layer.cornerRadius = 26;
    [panel addSubview:iconBadge];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:
        self.pluginDownloadNoticeBusy ? @"arrow.down.circle.fill" :
        ([self.pluginDownloadNoticeTitle containsString:@"完成"] ? @"checkmark.circle.fill" :
                                                              @"exclamationmark.triangle.fill")]];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = self.pluginDownloadNoticeBusy ||
        [self.pluginDownloadNoticeTitle containsString:@"完成"]
        ? AMCloudBrandColor() : UIColor.systemRedColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [iconBadge addSubview:icon];

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.03 green:0.18 blue:0.18 alpha:1.0];
    title.textAlignment = NSTextAlignmentCenter;
    title.text = self.pluginDownloadNoticeTitle;
    UILabel *message = [UILabel new];
    message.translatesAutoresizingMaskIntoConstraints = NO;
    message.font = [UIFont systemFontOfSize:13];
    message.textColor = UIColor.secondaryLabelColor;
    message.textAlignment = NSTextAlignmentCenter;
    message.numberOfLines = 0;
    message.text = self.pluginDownloadNoticeMessage;
    message.tag = 7313;
    [panel addSubview:title];
    [panel addSubview:message];

    AMCloudGradientProgressView *progressView = [AMCloudGradientProgressView new];
    progressView.translatesAutoresizingMaskIntoConstraints = NO;
    progressView.tag = 7311;
    progressView.hidden = !self.pluginDownloadNoticeBusy;
    progressView.progress = self.pluginDownloadExpectedBytes > 0
        ? (CGFloat)self.pluginDownloadCompletedBytes /
          (CGFloat)self.pluginDownloadExpectedBytes : 0;
    [panel addSubview:progressView];
    UILabel *progressLabel = [UILabel new];
    progressLabel.translatesAutoresizingMaskIntoConstraints = NO;
    progressLabel.tag = 7312;
    progressLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    progressLabel.textColor = [AMCloudBrandColor() colorWithAlphaComponent:0.88];
    progressLabel.textAlignment = NSTextAlignmentCenter;
    progressLabel.hidden = !self.pluginDownloadNoticeBusy;
    progressLabel.text = self.pluginDownloadExpectedBytes > 0
        ? [NSString stringWithFormat:@"%@ / %@%@",
            AMCloudByteText(MIN(self.pluginDownloadCompletedBytes,
                                self.pluginDownloadExpectedBytes)),
            AMCloudByteText(self.pluginDownloadExpectedBytes),
            self.pluginDownloadTotalItems > 1
                ? [NSString stringWithFormat:@" · %lu/%lu 个插件",
                    (unsigned long)MIN(self.pluginDownloadCompletedItems,
                                       self.pluginDownloadTotalItems),
                    (unsigned long)self.pluginDownloadTotalItems] : @""]
        : @"正在连接云端";
    [panel addSubview:progressLabel];

    UIButton *button = self.pluginDownloadNoticeBusy
        ? [UIButton buttonWithType:UIButtonTypeSystem] : [AMCloudGradientButton new];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [button setTitle:self.pluginDownloadNoticeBusy ? @"后台继续下载" : @"知道了"
            forState:UIControlStateNormal];
    [button setTitleColor:self.pluginDownloadNoticeBusy ? AMCloudBrandColor() : UIColor.whiteColor
                 forState:UIControlStateNormal];
    if (self.pluginDownloadNoticeBusy) {
        button.backgroundColor = [AMCloudBrandColor() colorWithAlphaComponent:0.09];
        button.layer.cornerRadius = 16;
    }
    [button addTarget:self action:@selector(hidePluginDownloadNotice)
     forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:button];
    NSLayoutConstraint *panelWidth = [panel.widthAnchor constraintEqualToConstant:344];
    panelWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [panel.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [panel.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        panelWidth,
        [panel.widthAnchor constraintLessThanOrEqualToAnchor:overlay.widthAnchor multiplier:0.88],
        [iconBadge.topAnchor constraintEqualToAnchor:panel.topAnchor constant:22],
        [iconBadge.centerXAnchor constraintEqualToAnchor:panel.centerXAnchor],
        [iconBadge.widthAnchor constraintEqualToConstant:52],
        [iconBadge.heightAnchor constraintEqualToConstant:52],
        [icon.centerXAnchor constraintEqualToAnchor:iconBadge.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:iconBadge.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:28],
        [icon.heightAnchor constraintEqualToConstant:28],
        [title.topAnchor constraintEqualToAnchor:iconBadge.bottomAnchor constant:14],
        [title.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:22],
        [title.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-22],
        [message.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [message.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:24],
        [message.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-24],
        [progressView.topAnchor constraintEqualToAnchor:message.bottomAnchor constant:18],
        [progressView.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:24],
        [progressView.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-24],
        [progressView.heightAnchor constraintEqualToConstant:10],
        [progressLabel.topAnchor constraintEqualToAnchor:progressView.bottomAnchor constant:8],
        [progressLabel.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:24],
        [progressLabel.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-24],
        [button.topAnchor constraintEqualToAnchor:(self.pluginDownloadNoticeBusy ?
            progressLabel.bottomAnchor : message.bottomAnchor) constant:20],
        [button.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:24],
        [button.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-24],
        [button.heightAnchor constraintEqualToConstant:48],
        [button.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-22]
    ]];
    self.pluginDownloadOverlay = overlay;
    [window addSubview:overlay];
}

- (void)hidePluginDownloadNotice {
    [self.pluginDownloadOverlay removeFromSuperview];
    self.pluginDownloadOverlay = nil;
    if (self.pluginDownloadNoticeBusy) {
        self.pluginDownloadNoticeSuppressed = YES;
    } else {
        [self cancelPluginDownloadNotice];
    }
}

- (void)cancelPluginDownloadNotice {
    [self.pluginDownloadOverlay removeFromSuperview];
    self.pluginDownloadOverlay = nil;
    self.pluginDownloadNoticeOperationID = nil;
    self.pluginDownloadNoticeToken = nil;
    self.pluginDownloadNoticeGeneration = 0;
    self.pluginDownloadRequiresRestart = NO;
    self.pluginDownloadNoticeTitle = nil;
    self.pluginDownloadNoticeMessage = nil;
    self.pluginDownloadExpectedBytes = 0;
    self.pluginDownloadCompletedBytes = 0;
    self.pluginDownloadCompletedItems = 0;
    self.pluginDownloadTotalItems = 0;
    self.pluginDownloadNoticeBusy = NO;
    self.pluginDownloadNoticeSuppressed = NO;
    self.pluginDownloadNoticeRetryCount = 0;
}

- (void)finishPluginSyncAllowingPending:(BOOL)allowPending {
    self.pluginSyncInFlight = NO;
    self.pluginSyncOperationID = nil;
    if (allowPending) self.pluginSyncFailureCount = 0;
    if (!allowPending) {
        self.pluginSyncPending = NO;
        return;
    }
    if (!self.pluginSyncPending) return;
    self.pluginSyncPending = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        [self syncPluginsNow:@"pending"];
    });
}

- (void)attachAccountEntryToController:(UIViewController *)controller {
    if (!AMCloudIsProjectsControllerClass(controller.class)) return;
    if (controller.viewIfLoaded.window && !controller.viewIfLoaded.hidden &&
        controller.viewIfLoaded.alpha > 0.01) {
        self.lastProjectsController = controller;
    }
    NSArray<UIBarButtonItem *> *current = controller.navigationItem.rightBarButtonItems ?: @[];
    UIImage *image = self.accountAvatarImage;
    if (@available(iOS 13.0, *)) image = [UIImage systemImageNamed:@"person.crop.circle"];
	if (self.accountAvatarImage) image = self.accountAvatarImage;
    UIBarButtonItem *accountItem = image
        ? [[UIBarButtonItem alloc] initWithImage:image style:UIBarButtonItemStylePlain
                                         target:self action:@selector(showAccountEntry:)]
        : [[UIBarButtonItem alloc] initWithTitle:@"账户" style:UIBarButtonItemStylePlain
                                          target:self action:@selector(showAccountEntry:)];
    accountItem.accessibilityIdentifier = AMCloudAccountEntryIdentifier;
    accountItem.accessibilityLabel = @"猫鹤账户";
    NSMutableArray<UIBarButtonItem *> *updated = [current mutableCopy];
    if (updated.count) updated[0] = accountItem;
    else [updated addObject:accountItem];
    UIImage *cloudImage = nil;
    if (@available(iOS 13.0, *)) cloudImage = [UIImage systemImageNamed:@"cloud"];
    UIBarButtonItem *cloudItem = cloudImage
        ? [[UIBarButtonItem alloc] initWithImage:cloudImage style:UIBarButtonItemStylePlain
                                          target:self action:@selector(showCloudBackupManager:)]
        : [[UIBarButtonItem alloc] initWithTitle:@"备份" style:UIBarButtonItemStylePlain
                                           target:self action:@selector(showCloudBackupManager:)];
    cloudItem.accessibilityLabel = @"云端备份";
    [updated addObject:cloudItem];
    controller.navigationItem.rightBarButtonItems = updated;
	if (AMCloudReadToken().length && !self.accountAvatarImage && !self.accountAvatarRequestID.length) {
		[self refreshAccountAvatar];
	}
    AMCloudDiagnostic(@"cloud.account.entry_attached", @{
        @"controller": AMCloudClassName(controller),
        @"previous_item_count": @(current.count)
    });
    [self attachCloudBackupBannerToController:controller];
}

- (void)showAccountEntry:(id)sender {
    UIViewController *presenter = AMCloudTopController(nil) ?: self.lastProjectsController;
    AMCloudDiagnostic(@"cloud.account.tap", @{
        @"sender": AMCloudClassName(sender),
        @"presenter": AMCloudClassName(presenter),
        @"authenticated": @(AMCloudReadToken().length > 0)
    });
    if (AMCloudIsProjectsControllerClass(presenter.class)) {
        self.lastProjectsController = presenter;
    }
    [self showAccountFrom:presenter];
}



// showCloudBackupManager: 打开完全自有的云端备份管理器（自有界面 + 自有服务器数据，
// 不依赖 AM 官方的任何在线服务；AM 官方服务下线也不影响云工程功能）。
static char AMCloudBannerViewKey;

// "云端"子标签的本地化标题：与登录墙文案同在 AlightMotion_Homepage.bundle
// 的 Localizable_cloud 表，读不到时用中文兜底。
static NSString *AMCloudHomepageCloudTabTitle(void) {
    static NSString *cached;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *title = nil;
        NSString *homepagePath = [[[NSBundle mainBundle] bundlePath]
            stringByAppendingPathComponent:@"AlightMotion_Homepage.bundle"];
        NSBundle *homepage = homepagePath.length
            ? [NSBundle bundleWithPath:homepagePath] : nil;
        if (homepage) {
            title = [homepage localizedStringForKey:@"cloud_subtab_title"
                                              value:nil
                                              table:@"Localizable_cloud"];
            if ([title isEqualToString:@"cloud_subtab_title"]) title = nil;
        }
        if (!title.length) title = @"云端";
        cached = title;
    });
    return cached;
}

// 读取分段控件的标题数组：Swift 属性名不一定是 titles，逐个键试探。
static NSArray *AMCloudSegmentTitles(UIView *control) {
    for (NSString *key in @[@"titles", @"items", @"segmentTitles", @"allTitles",
                            @"labels"]) {
        @try {
            id titles = [control valueForKey:key];
            if ([titles isKindOfClass:NSArray.class] && ((NSArray *)titles).count > 1) {
                return titles;
            }
        } @catch (NSException *exception) {
            // KVC 未定义键 → 试下一个
        }
    }
    return nil;
}

// 判断一个视图是否像 AM 的子标签分段控件：UISegmentedControl 子类、
// 类名含 Segment/SubTab，或具备"可设 selectedIndex 且有标题数组"的能力。
static BOOL AMCloudViewLooksLikeSegmentControl(UIView *view) {
    if (!view) return NO;
    if ([view isKindOfClass:UISegmentedControl.class]) return YES;
    NSString *name = NSStringFromClass(view.class) ?: @"";
    if ([name containsString:@"AMSegmentedControl"] ||
        [name containsString:@"AMSegmentControl"] ||
        [name containsString:@"SegmentControl"] ||
        [name containsString:@"SubTab"]) return YES;
    if ([view respondsToSelector:NSSelectorFromString(@"setSelectedIndex:")]) {
        return AMCloudSegmentTitles(view) != nil;
    }
    return NO;
}

// 在视图树里找 AM 的分段控件（类名或能力探测，不再依赖特定命名）。
static UIView *AMCloudFindSegmentControl(UIView *view, NSInteger depth) {
    if (!view || depth > 14) return nil;
    if (AMCloudViewLooksLikeSegmentControl(view)) return view;
    for (UIView *child in view.subviews) {
        UIView *hit = AMCloudFindSegmentControl(child, depth + 1);
        if (hit) return hit;
    }
    return nil;
}

// 读取分段控件当前选中索引；读不到返回 -1。
static NSInteger AMCloudSegmentSelectedIndex(UIView *control) {
    if ([control respondsToSelector:@selector(selectedSegmentIndex)]) {
        return [(UISegmentedControl *)control selectedSegmentIndex];
    }
    @try {
        id value = [control valueForKey:@"selectedIndex"];
        if ([value respondsToSelector:@selector(integerValue)]) {
            return [value integerValue];
        }
    } @catch (NSException *exception) {
        // KVC 读不到走 NSInvocation
    }
    if ([control respondsToSelector:@selector(selectedIndex)]) {
        @try {
            NSMethodSignature *signature =
                [control methodSignatureForSelector:@selector(selectedIndex)];
            if (!signature || signature.numberOfArguments < 3) return -1;
            const char *returnType = [signature getArgumentTypeAtIndex:2];
            if (returnType[0] != 'q' && returnType[0] != 'i' &&
                returnType[0] != 'l' && returnType[0] != 'I') return -1;
            NSInvocation *invocation =
                [NSInvocation invocationWithMethodSignature:signature];
            [invocation setSelector:@selector(selectedIndex)];
            [invocation invokeWithTarget:control];
            NSInteger result = 0;
            [invocation getReturnValue:&result];
            return result;
        } @catch (NSException *exception) {
            return -1;
        }
    }
    return -1;
}

// 找出"云端"档位索引：优先用控件自身标题与 cloud_subtab_title 对比；
// 自定义控件读不到标题时按 AM 设计取最后一档；完全拿不到返回 -1。
static NSInteger AMCloudCloudSegmentIndex(UIView *control) {
    NSString *cloudTitle = AMCloudHomepageCloudTabTitle();
    if ([control respondsToSelector:@selector(numberOfSegments)]) {
        UISegmentedControl *segment = (UISegmentedControl *)control;
        NSInteger count = segment.numberOfSegments;
        if (count <= 0) return -1;
        if ([control respondsToSelector:@selector(titleForSegmentAtIndex:)]) {
            for (NSInteger i = 0; i < count; i++) {
                NSString *title = [segment titleForSegmentAtIndex:i] ?: @"";
                if ([title isEqualToString:cloudTitle] ||
                    (cloudTitle.length &&
                     [title containsString:cloudTitle])) return i;
            }
        }
        return count - 1;
    }
    @try {
        NSArray *titles = AMCloudSegmentTitles(control);
        if (titles.count > 0) {
            for (NSUInteger i = 0; i < titles.count; i++) {
                id candidate = titles[i];
                if ([candidate isKindOfClass:NSString.class] &&
                    ([(NSString *)candidate isEqualToString:cloudTitle] ||
                     (cloudTitle.length &&
                      [(NSString *)candidate containsString:cloudTitle]))) {
                    return (NSInteger)i;
                }
            }
            return (NSInteger)titles.count - 1;
        }
    } @catch (NSException *exception) {
        // 自定义控件没有 titles 属性 → 走 -1 降级
    }
    return -1;
}

// 云储存水位卡（p4 样式）：白底圆角卡，标题"云储存"+右侧已用/总量灰字，
// 下方细进度条随配额平滑填充。只在"云端"子标签页显示：分段控件索引变化
// 由 setSelectedIndex: 观察 hook 通知，横幅挂载与每次切换都会重新评估。
// ── 云端子页自有内容盖层 ──────────────────────────────────────
// 官方云列表永远是空的（官方云未登录），云端子标签这里换成自有备份页
// （backup.html：云储存 + 我的工程列表），上传到猫鹤云的项目一定看得到。
// 云储存条融合在页面里，原生浮层横幅取消；只在云端子页激活时显示。

// 无障碍元素取标签：SwiftUI 的 Text/Button 会暴露成 a11y 元素。
static NSString *AMCloudAccessibilityLabelOf(id element) {
    if (!element) return nil;
    @try {
        SEL sel = @selector(accessibilityLabel);
        if (![element respondsToSelector:sel]) return nil;
        return [element performSelector:sel];
    } @catch (NSException *exception) {
        return nil;
    }
}

// 无障碍特征：元素是否带"选中"态（SwiftUI 分段选中胶囊会带）。
static BOOL AMCloudAccessibilitySelected(id element) {
    if (!element) return NO;
    @try {
        SEL sel = @selector(accessibilityTraits);
        if (![element respondsToSelector:sel]) return NO;
        id value = [element performSelector:sel];
        if ([value isKindOfClass:NSNumber.class]) {
            return (((NSNumber *)value).unsignedLongLongValue &
                    UIAccessibilityTraitSelected) != 0;
        }
    } @catch (NSException *exception) {
    }
    return NO;
}

// 空态文本判定：必须同时含"没有项目"与云端字样（"没有项目上传到云端"）。
// 导出面板的"上传到云端 PRO"选项行不含"没有项目"，不会误判。
static BOOL AMCloudCloudEmptyStateText(NSString *text) {
    if (!text.length) return NO;
    NSString *folded = text.lowercaseString;
    BOOL hasProject = [text containsString:@"没有项目"] ||
        [text containsString:@"沒有項目"] ||
        [folded containsString:@"no projects"];
    BOOL hasCloud = [text containsString:@"云端"] ||
        [text containsString:@"雲端"] ||
        [folded containsString:@"cloud"];
    // 空态副标题本身就是"有没有云端"的强信号，单独命中即可；之前要求
    // 标题和副标题在同一串里，SwiftUI 拆成两个元素后就再也匹配不上了。
    BOOL cloudPhrase = [text containsString:@"上传到云端"] ||
        [text containsString:@"上傳到雲端"] ||
        [folded containsString:@"uploaded to the cloud"];
    return (hasProject && hasCloud) || cloudPhrase;
}

static BOOL AMCloudOfficialCloudContentOnScreen(UIView *view, NSInteger depth) {
    if (!view || depth > 16 || view.hidden || view.alpha < 0.05) return NO;
    if ([view isKindOfClass:UILabel.class]) {
        if (AMCloudCloudEmptyStateText([(UILabel *)view text])) return YES;
    }
    // SwiftUI 空态画布没有 UILabel：查无障碍标签与自定义 text 属性。
    if (AMCloudCloudEmptyStateText(view.accessibilityLabel) ||
        AMCloudCloudEmptyStateText(view.accessibilityIdentifier)) {
        return YES;
    }
    @try {
        id value = [view valueForKey:@"text"];
        if ([value isKindOfClass:NSString.class] &&
            AMCloudCloudEmptyStateText((NSString *)value)) return YES;
    } @catch (NSException *exception) {
        // 无 text 属性 → 忽略
    }
    // r137：这里原来还会遍历 SwiftUI 暴露的无障碍元素数组。那个数组在宿主
    // 视图上是现取现建的，页面切换中间读到正在重建的视图就是 SIGSEGV
    // （.ips 栈顶在相邻的 a11y 扫描函数里）。label / identifier / text 这几个
    // 单属性读取保留，数组枚举整段删除。
    NSString *name = NSStringFromClass(view.class) ?: @"";
    if (([name containsString:@"CloudProject"] ||
         [name containsString:@"CloudProjects"]) &&
        [view isKindOfClass:UIScrollView.class]) {
        return YES;
    }
    for (UIView *child in view.subviews) {
        if (AMCloudOfficialCloudContentOnScreen(child, depth + 1)) return YES;
    }
    return NO;
}

// 865 子标签由 SwiftUI 承载，点击只触发核对，实际选中状态决定是否嵌入。
static UIWindow *AMCloudActiveWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow && window.windowLevel == UIWindowLevelNormal) return window;
        }
    }
    return nil;
}

static UIView *AMCloudFindViewWithClassNameBudget(UIView *view, NSString *needle,
                                                NSInteger depth, NSUInteger *remaining) {
    if (!view || !*remaining || depth > 24 || view.hidden || view.alpha < 0.05) return nil;
    (*remaining)--;
    if ([NSStringFromClass(view.class) containsString:needle]) return view;
    for (UIView *child in view.subviews) {
        UIView *match = AMCloudFindViewWithClassNameBudget(child, needle, depth + 1, remaining);
        if (match) return match;
    }
    return nil;
}

static UIView *AMCloudFindViewWithClassName(UIView *view, NSString *needle, NSInteger depth) {
    NSUInteger remaining = 180;
    return AMCloudFindViewWithClassNameBudget(view, needle, depth, &remaining);
}

// 必须是前台真实可点的子标签。主导航、离屏缓存页和模态背后的页面均不能命中。
static UIView *AMCloudProjectsView(void) {
    UIWindow *window = AMCloudActiveWindow();
    if (!window) return nil;
    UIView *header = AMCloudFindViewWithClassName(window, @"Homepage15ProjectListView_", 0);
    if (!header || header.window != window ||
        ![NSStringFromClass(header.class) containsString:@"Homepage"]) return nil;
    CGRect frame = [header convertRect:header.bounds toView:window];
    if (CGRectGetWidth(frame) < 80 || CGRectGetHeight(frame) < 20 ||
        !CGRectContainsRect(window.bounds, frame)) return nil;
    for (NSNumber *fraction in @[@0.2, @0.5, @0.8]) {
        CGPoint point = CGPointMake(CGRectGetMinX(frame) +
            CGRectGetWidth(frame) * fraction.doubleValue, CGRectGetMidY(frame));
        UIView *hit = [window hitTest:point withEvent:nil];
        if (hit && (hit == header || [hit isDescendantOfView:header])) return header;
    }
    return nil;
}

// 只回读项目容器上部，不做整窗回读、不遍历 SwiftUI 无障碍树；仅由页面/点击事件调用。
static NSInteger AMCloudDetectCloudPillSelected(UIView *header, CGRect *tabFrame, CGRect *pillFrame) {
    if (!header) return -1;
    CGSize size = header.bounds.size;
    size.height = MIN(280, floor(size.height * 0.45));
    AMCloudManager *manager = AMCloudManager.shared;
    if (manager.embeddedHeader == header && manager.embeddedLibrary &&
        !CGRectIsEmpty(manager.cloudSubTabFrame))
        size.height = MIN(size.height, CGRectGetMaxY(manager.cloudSubTabFrame) + 4);
    if (size.width < 80 || size.height < 20 || size.width > 1500)
        return -1;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *snapshot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [UIColor.whiteColor setFill];
        UIRectFill((CGRect){CGPointZero, size});
        // 裁剪项目容器上部；保持原尺寸，不能把整个工程列表压缩进截图。
        [header drawViewHierarchyInRect:header.bounds afterScreenUpdates:NO];
        (void)context;
    }];
    CGImageRef image = snapshot.CGImage;
    if (!image) return -1;
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    size_t stride = width * 4;
    uint8_t *pixels = calloc(height, stride);
    if (!pixels) return -1;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, stride,
        space, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    NSInteger state = -1;
    CGRect detectedRow = CGRectZero;
    if (context) {
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
        CGContextRelease(context);
        size_t top = 0, bottom = 0, left = 0, right = 0;
        state = AMCloudSelectedPillGeometryRGBA(pixels, width, height, stride,
            &top, &bottom, &left, &right);
        if (state >= 0) detectedRow = CGRectMake(0, top, width, bottom - top);
        if (tabFrame) *tabFrame = detectedRow;
        BOOL hasCloudPill = state == 1 || (state == 0 && AMCloudUnselectedCloudPillRGBA(
            pixels, width, height, stride, top, bottom, &left, &right));
        if (pillFrame) *pillFrame = hasCloudPill ? CGRectMake(left, top, right - left, bottom - top) : CGRectZero;
    }
    free(pixels);
#if AMPROJ_BETA_DIAGNOSTICS
    if (AMCloudProbeSavingHeaderSnapshot && state >= 0) {
        // PNG 只保留已确认的标签行，不能把工程名称或上传卡片写入探针文件。
        CGImageRef cropped = !CGRectIsEmpty(detectedRow)
            ? CGImageCreateWithImageInRect(image, detectedRow) : NULL;
        NSString *path = [NSSearchPathForDirectoriesInDomains(
            NSCachesDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"AMProjExport.cloud-header.png"];
        if (cropped) {
            AMCloudProbeSnapshotWritten = [UIImagePNGRepresentation([UIImage imageWithCGImage:cropped])
                writeToFile:path atomically:YES];
            CGImageRelease(cropped);
        }
    }
#endif
    return state;
}

// 只在当前支持的原生项目视图内嵌入普通 UIView，不改动宿主控制器层级。
static BOOL AMCloudProjectContainerEligible(UIView *header) {
    NSString *headerName = NSStringFromClass(header.class) ?: @"";
    if (![headerName containsString:@"Homepage"] ||
        ![headerName containsString:@"ProjectListView"] ||
        !AMProjV865ProjectFlowIsRuntimeSupported()) return NO;
    return CGRectGetHeight(header.bounds) >= 320;
}

static CGRect AMCloudRowForVerifiedPill(UIView *projects, CGRect pill) {
    if (!projects || CGRectGetWidth(projects.bounds) < 80 || CGRectGetHeight(pill) < 20 ||
        !CGRectContainsRect(projects.bounds, pill)) return CGRectZero;
    return CGRectMake(CGRectGetMinX(projects.bounds), CGRectGetMinY(pill),
        CGRectGetWidth(projects.bounds), CGRectGetHeight(pill));
}

static BOOL AMCloudIsNativeSubTabTap(UIView *projects, UIView *hit, UIView *library,
                                     CGRect rowInWindow, CGPoint point) {
    if (!projects || !hit || (library &&
        (hit == library || [hit isDescendantOfView:library]))) return NO;
    return (hit == projects || [hit isDescendantOfView:projects]) &&
        CGRectContainsPoint(rowInWindow, point);
}

// 从命中视图向上找路由，编辑器和列表内操作不触发整窗子树搜索。
static UIView *AMCloudProjectAncestorForTap(UIView *hit, UIWindow *window, BOOL *mainTab) {
    if (mainTab) *mainTab = NO;
    if (!window || hit.window != window) return nil;
    NSUInteger depth = 0;
    for (UIView *view = hit; view && view != window && depth++ < 32; view = view.superview) {
        if ([NSStringFromClass(view.class) containsString:@"HomepageTabBarView"]) {
            if (mainTab) *mainTab = YES;
            return nil;
        }
        if (AMCloudProjectContainerEligible(view)) return view;
    }
    return nil;
}

#if AMPROJ_BETA_DIAGNOSTICS
static NSDictionary *AMCloudProbeView(UIView *view, UIWindow *window) {
    if (!view) return @{};
    return @{
        @"class": NSStringFromClass(view.class) ?: @"",
        @"frame": NSStringFromCGRect([view convertRect:view.bounds toView:window]),
        @"bounds": NSStringFromCGRect(view.bounds),
        @"hidden": @(view.hidden), @"alpha": @(view.alpha),
        @"interactive": @(view.userInteractionEnabled),
        @"in_window": @(view.window == window),
        @"owner": [view.nextResponder isKindOfClass:UIViewController.class]
            ? NSStringFromClass(view.nextResponder.class) : @""
    };
}

static UIView *AMCloudProbeTree(UIView *view, UIWindow *window, NSUInteger depth,
                              NSMutableArray *nodes) {
    if (!view || depth > 20 || nodes.count >= 180) return nil;
    NSMutableDictionary *node = [AMCloudProbeView(view, window) mutableCopy];
    node[@"depth"] = @(depth);
    [nodes addObject:node];
    if (view.hidden || view.alpha < 0.01) return nil;
    UIView *found = [NSStringFromClass(view.class) containsString:@"ProjectListView"]
        ? view : nil;
    for (UIView *child in view.subviews) {
        UIView *candidate = AMCloudProbeTree(child, window, depth + 1, nodes);
        if (!found) found = candidate;
        if (nodes.count >= 180) break;
    }
    return found;
}

// 仅本机显式 flag 启用，最多采集 12 次；不读取文字/工程/账户内容，不上传。
static void AMCloudCaptureLayoutProbe(NSString *phase, UIView *header, NSInteger selected) {
    static NSUInteger captures = 0;
    static CFTimeInterval lastCapture = 0;
    static BOOL capturing = NO;
    if (!NSThread.isMainThread || capturing || captures >= 12) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lastCapture < 0.35 || !AMCloudLayoutProbeEnabled() ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    NSString *topName = NSStringFromClass(AMCloudTopController(nil).class) ?: @"";
    for (NSString *excluded in @[@"Editor", @"EditVC", @"Workbench", @"CreateVC",
                                 @"EffectPicker", @"DocumentPicker", @"PhotoPicker",
                                 @"AMCloudAccount", @"AMPerfController"]) {
        if ([topName containsString:excluded]) return;
    }
    captures++; lastCapture = now;
    capturing = YES;
    @try {
    UIWindow *window = AMCloudActiveWindow();
    NSMutableArray *windows = [NSMutableArray array];
    UIWindow *inspectionWindow = window;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            [windows addObject:@{@"class": NSStringFromClass(candidate.class),
                @"key": @(candidate.isKeyWindow), @"level": @(candidate.windowLevel),
                @"hidden": @(candidate.hidden), @"frame": NSStringFromCGRect(candidate.frame),
                @"root": NSStringFromClass(candidate.rootViewController.class) ?: @""}];
            if (!window && (candidate.isKeyWindow ||
                (!inspectionWindow && !candidate.hidden && candidate.alpha > 0.01)))
                inspectionWindow = candidate;
        }
    }
    NSMutableArray *nodes = [NSMutableArray array];
    UIView *raw = AMCloudProbeTree(inspectionWindow, inspectionWindow, 0, nodes);
    if (header) raw = header;
    NSInteger rawSelected = -1;
    AMCloudProbeSnapshotWritten = NO;
    NSString *rawName = NSStringFromClass(raw.class) ?: @"";
    if ([rawName containsString:@"Homepage"] && [rawName containsString:@"ProjectListView"]) {
        AMCloudProbeSavingHeaderSnapshot = YES;
        @try { rawSelected = AMCloudDetectCloudPillSelected(raw, NULL, NULL); }
        @finally { AMCloudProbeSavingHeaderSnapshot = NO; }
    }
    NSMutableArray *chain = [NSMutableArray array];
    for (UIResponder *r = raw.nextResponder; r && chain.count < 30; r = r.nextResponder) {
        NSMutableDictionary *entry = [@{@"class": NSStringFromClass(r.class) ?: @""} mutableCopy];
        if ([r isKindOfClass:UIViewController.class]) {
            UIView *v = ((UIViewController *)r).viewIfLoaded;
            entry[@"view"] = AMCloudProbeView(v, inspectionWindow);
            entry[@"contains_header"] = @([raw isDescendantOfView:v]);
        }
        [chain addObject:entry];
    }
    NSMutableArray *hits = [NSMutableArray array];
    if (raw) {
        CGRect frame = [raw convertRect:raw.bounds toView:inspectionWindow];
        for (NSNumber *fraction in @[@0.2, @0.5, @0.8]) {
            CGPoint p = CGPointMake(CGRectGetMinX(frame) + CGRectGetWidth(frame) *
                fraction.doubleValue, CGRectGetMidY(frame));
            UIView *hit = [inspectionWindow hitTest:p withEvent:nil];
            [hits addObject:@{@"fraction": fraction,
                @"class": NSStringFromClass(hit.class) ?: @"",
                @"within_header": @(hit == raw || [hit isDescendantOfView:raw])}];
        }
    }
    NSDictionary *record = @{
        @"build": @AMPROJ_DIAGNOSTIC_BUILD_ID, @"phase": phase ?: @"",
        @"capture": @(captures), @"active": @(UIApplication.sharedApplication.applicationState),
        @"disabled": @(AMCloudUIKitDisabled()),
        @"watcher": @(objc_getAssociatedObject(window, &AMCloudBannerViewKey) != nil),
        @"window": AMCloudProbeView(window, window), @"scene_windows": windows,
        @"inspection_window": AMCloudProbeView(inspectionWindow, inspectionWindow),
        @"top": topName, @"raw_header": AMCloudProbeView(raw, inspectionWindow),
        @"header_valid": @(header != nil), @"selected": @(selected),
        @"raw_selected": @(rawSelected),
        @"snapshot_written": @(AMCloudProbeSnapshotWritten),
        @"host": AMCloudProjectContainerEligible(header) ? NSStringFromClass(header.class) : @"",
        @"hits": hits, @"responders": chain, @"views": nodes
    };
    NSString *path = [NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"AMProjExport.cloud-layout.json"];
    NSData *data = [NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingPrettyPrinted error:nil];
    if (data.length <= 128 * 1024) [data writeToFile:path atomically:YES];
    } @finally { capturing = NO; AMCloudProbeSavingHeaderSnapshot = NO; }
}
#endif

- (void)refreshWindowCloudOverlayVisibility {
    // 编辑器活跃时不刷新首页云端浮层，避免主线程遍历视图与 CoreGraphics 绘制毛刺。
    if (AMEditorPerformanceIsEditorActive()) {
        if (self.embeddedLibrary && !self.embeddedLibrary.hidden) {
            [self setCloudLibraryVisible:NO];
        }
        return;
    }
    AMClientReleasePresentIfNeeded();
    if (AMCloudUIKitDisabled()) { [self setCloudLibraryVisible:NO]; return; }
    // 后台返回的头像/网络回调不能因找不到活动窗口而拆掉已挂载内容。
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if ([self keepsLibraryBehindOwnedAlert]) return;
    if (self.cloudTapTargetKnown) {
        [self repairKnownCloudTabForGeneration:self.cloudSelectionGeneration];
        return;
    }
    UIView *header = AMCloudProjectsView();
    CGRect tabFrame = CGRectZero;
    CGRect pillFrame = CGRectZero;
    NSInteger state = AMCloudDetectCloudPillSelected(header, &tabFrame, &pillFrame);
    if (!CGRectIsEmpty(tabFrame) || self.cloudSubTabHost != header) {
        self.cloudSubTabFrame = tabFrame;
        self.cloudSubTabHost = header;
    }
    if (header && !CGRectIsEmpty(pillFrame)) {
        self.cloudPillFrame = pillFrame;
        self.cloudPillHost = header;
        self.cloudPillHostBounds = header.bounds;
    }
#if AMPROJ_BETA_DIAGNOSTICS
    AMCloudCaptureLayoutProbe(@"reconcile", header, state);
#endif
    if (header && AMCloudProjectContainerEligible(header)) [self prepareCloudLibrary];
    if (state < 0 && self.cloudForegroundRecoveryPending && header &&
        self.embeddedHeader == header && self.embeddedLibrary.superview == header) return;
    if (!header || !AMCloudTabAllowsDisplay((int)state,
        self.cloudTapTargetKnown, self.cloudTapTargetIsCloud)) {
        [self setCloudLibraryVisible:NO];
        return;
    }
    [self showPreparedCloudLibraryInProjectsView:header row:self.cloudSubTabFrame];
    if (self.cloudForegroundRecoveryPending && self.embeddedLibrary.superview == header) {
        self.cloudForegroundRecoveryPending = NO;
        AMCloudDiagnostic(@"cloud.library.foreground_restored", @{@"selected": @(state)});
    }
}

- (AMCloudLibraryView *)prepareCloudLibrary {
    if (AMCloudUIKitDisabled() || !AMCloudReadToken().length) return nil;
    uint64_t authGeneration = 0;
    AMCloudReadAuthContext(NULL, &authGeneration, NULL);
    if (!self.cachedLibrary || self.cachedLibraryAuthGeneration != authGeneration) {
        self.cachedLibrary = [[AMCloudLibraryView alloc] initWithFrame:CGRectZero];
        self.cachedLibrary.manager = self;
        self.cachedLibraryAuthGeneration = authGeneration;
    }
    [self.cachedLibrary refreshForPresentation];
    return self.cachedLibrary;
}

- (void)showPreparedCloudLibraryInProjectsView:(UIView *)header row:(CGRect)row {
    if (!AMCloudProjectContainerEligible(header) || CGRectIsEmpty(row)) return;
    if (self.embeddedLibrary && self.embeddedHeader == header && self.embeddedLibrary.superview == header) {
        self.embeddedCloudTopConstraint.constant = CGRectGetMaxY(row) + 8;
        return;
    }
    if (self.embeddedLibrary) [self setCloudLibraryVisible:NO];
    AMCloudLibraryView *library = [self prepareCloudLibrary] ?: [[AMCloudLibraryView alloc] initWithFrame:CGRectZero];
    library.manager = self;
    // Homepage 使用自己的浅色外观，不跟随系统深色把嵌入区变成黑底。
    library.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    [self mountCloudSubview:library inProjectsView:header row:row];
    self.embeddedLibrary = library;
    self.embeddedHeader = header;
    [library refreshForPresentation];
    NSLog(@"[AMProjExport] cloud tab embedded host=%@ header=%@ frame=%@",
          NSStringFromClass(header.class), NSStringFromClass(header.class),
          NSStringFromCGRect(self.cloudSubTabFrame));
}

- (void)mountCloudSubview:(UIView *)view inProjectsView:(UIView *)header row:(CGRect)row {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.clipsToBounds = YES;
    [header addSubview:view];
    NSLayoutYAxisAnchor *bottom = header.bottomAnchor;
    UIView *tabBar = AMCloudFindViewWithClassName(header.window, @"HomepageTabBarView", 0);
    if (tabBar && tabBar.window == header.window) {
        CGRect tabFrame = [tabBar convertRect:tabBar.bounds toView:header];
        CGRect headerFrame = row;
        if (CGRectGetMinY(tabFrame) > CGRectGetMaxY(headerFrame)) bottom = tabBar.topAnchor;
    }
    NSLayoutConstraint *top = [view.topAnchor constraintEqualToAnchor:header.topAnchor constant:CGRectGetMaxY(row) + 8];
    self.embeddedCloudTopConstraint = top;
    [NSLayoutConstraint activateConstraints:@[
        top,
        [view.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [view.bottomAnchor constraintEqualToAnchor:bottom],
    ]];
}

- (void)installCloudTabTapWatcher {
    if (AMCloudUIKitDisabled()) return;
    UIWindow *window = AMCloudActiveWindow();
    if (!window || objc_getAssociatedObject(window, &AMCloudBannerViewKey)) return;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleCloudTabTap:)];
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    tap.delegate = (id<UIGestureRecognizerDelegate>)self;
    [window addGestureRecognizer:tap];
    objc_setAssociatedObject(window, &AMCloudBannerViewKey, tap,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    (void)gestureRecognizer; (void)other;
    return YES;
}

- (void)handleCloudTabTap:(UITapGestureRecognizer *)recognizer {
    if (AMCloudUIKitDisabled()) return;
    UIWindow *window = AMCloudActiveWindow();
    if (recognizer.view != window) return;
    CGPoint point = [recognizer locationInView:window];
    UIView *hit = [window hitTest:point withEvent:nil];
    BOOL mainTab = NO;
    UIView *header = AMCloudProjectAncestorForTap(hit, window, &mainTab);
    if (!mainTab && !header) return;
    // 已识别后只监听原生标签行，自家云列表的上传/下载/账户操作不能触发卸载。
    CGRect candidate = header && self.cloudSubTabHost == header && !CGRectIsEmpty(self.cloudSubTabFrame)
        ? self.cloudSubTabFrame : CGRectMake(0, 0, CGRectGetWidth(header.bounds),
            MIN(280, floor(CGRectGetHeight(header.bounds) * 0.45)));
    CGRect rowInWindow = header ? [header convertRect:candidate toView:window] : CGRectZero;
    BOOL subTab = AMCloudIsNativeSubTabTap(header, hit, self.embeddedLibrary, rowInWindow, point);
    if (!mainTab && !subTab) return;
    self.cloudForegroundRecoveryPending = NO;
    BOOL knownPill = subTab && self.cloudPillHost == header &&
        CGRectEqualToRect(self.cloudPillHostBounds, header.bounds) && !CGRectIsEmpty(self.cloudPillFrame);
    self.cloudTapTargetKnown = mainTab || knownPill;
    self.cloudTapTargetIsCloud = knownPill && CGRectContainsPoint(
        [header convertRect:self.cloudPillFrame toView:window], point);
    // 离开时立即卸下，过渡中的旧云端胶囊不能把列表重新挂回来。
    if (!self.cloudTapTargetIsCloud) {
        [self setCloudLibraryVisible:NO];
    } else {
        // 已核验原生云端按钮：本次触摸内直接挂载，不等定时器或网络返回。
        CGRect verifiedRow = AMCloudRowForVerifiedPill(header, self.cloudPillFrame);
        self.cloudSubTabFrame = verifiedRow;
        self.cloudSubTabHost = header;
        [self showPreparedCloudLibraryInProjectsView:header row:verifiedRow];
    }
    NSUInteger generation = ++self.cloudSelectionGeneration;
#if AMPROJ_BETA_DIAGNOSTICS
    if (!knownPill) AMCloudCaptureLayoutProbe(@"tab_tap", header, -2);
#endif
    [self scheduleCloudTabReconciliationForGeneration:generation
        verifiedCloudTap:(knownPill && self.cloudTapTargetIsCloud)];
}

- (void)repairKnownCloudTabForGeneration:(NSUInteger)generation {
    if (generation != self.cloudSelectionGeneration) return;
    if ([self keepsLibraryBehindOwnedAlert]) return;
    if (!self.cloudTapTargetKnown || !self.cloudTapTargetIsCloud || AMCloudUIKitDisabled()) {
        [self setCloudLibraryVisible:NO];
        return;
    }
    UIView *header = AMCloudProjectsView();
    if (!header || header != self.cloudPillHost || !CGRectEqualToRect(header.bounds, self.cloudPillHostBounds)) {
        [self setCloudLibraryVisible:NO];
        return;
    }
    CGRect row = AMCloudRowForVerifiedPill(header, self.cloudPillFrame);
    [self showPreparedCloudLibraryInProjectsView:header row:row];
}

- (void)scheduleCloudTabReconciliationForGeneration:(NSUInteger)generation verifiedCloudTap:(BOOL)verifiedCloudTap {
    // 精确云端按钮只修复挂载；其他点击保留一次确认，覆盖原生未切换的留白点击。
    if (verifiedCloudTap) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self repairKnownCloudTabForGeneration:generation];
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 420 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (generation != self.cloudSelectionGeneration) return;
        if (verifiedCloudTap) {
            [self repairKnownCloudTabForGeneration:generation];
            self.cloudTapTargetKnown = NO;
        } else {
            self.cloudTapTargetKnown = NO;
            [self refreshWindowCloudOverlayVisibility];
        }
    });
}

- (void)setCloudLibraryVisible:(BOOL)visible {
    if (visible) { [self refreshWindowCloudOverlayVisibility]; return; }
    AMCloudLibraryView *library = self.embeddedLibrary;
    self.embeddedLibrary = nil;
    self.embeddedHeader = nil;
    self.embeddedCloudTopConstraint = nil;
    if (!library) return;
    [library removeFromSuperview];
}

- (void)attachCloudBackupBannerToController:(UIViewController *)controller {
    if (!controller.viewIfLoaded.window) return;
    AMClientReleaseBrowsingControllerVisible(controller);
    [self refreshWindowCloudOverlayVisibility];
}

- (void)cloudBackupBannerTapped:(id)sender {
    [self showCloudBackupManager:sender];
}

- (void)cloudSegmentSelectionDidChange {
    NSUInteger generation = self.cloudSelectionGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (generation == self.cloudSelectionGeneration)
            [self refreshWindowCloudOverlayVisibility];
    });
}

- (void)cloudBannerVisibilityTick {
    [self cloudSegmentSelectionDidChange];
}

- (void)cloudBannerVisibilityTickLoop {
    // 保留旧调用入口，不启动轮询。
}

- (void)updateCloudBackupBannerVisibilityForController:(UIViewController *)controller {
    if (controller.viewIfLoaded.window) [self refreshWindowCloudOverlayVisibility];
}

- (void)showCloudBackupManager:(id)sender {
    UIViewController *presenter = AMCloudTopController(nil) ?: self.lastProjectsController;
    if (!presenter) return;
    if (AMCloudIsProjectsControllerClass(presenter.class)) {
        self.lastProjectsController = presenter;
    }
    if (!AMCloudReadToken().length) {
        [self showAccountFrom:presenter];
        return;
    }
    [self presentCloudBackupManagerFrom:presenter];
}

- (void)presentCloudBackupManagerFrom:(UIViewController *)presenter {
    if (!AMDeviceAuthorizationIsAuthorized()) {
        AMDeviceAuthorizationPresentGateIfNeeded();
        return;
    }
    UIViewController *top = AMCloudTopController(presenter) ?: presenter;
    if (!top) return;
    AMCloudAccountWebViewController *backup = [AMCloudAccountWebViewController new];
    backup.manager = self;
    backup.page = @"backup";
    backup.route = @"modal";
    UINavigationController *navigation = [[UINavigationController alloc]
        initWithRootViewController:backup];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    [top presentViewController:navigation animated:YES completion:nil];
}

- (void)rememberCloudLibraryAlert:(UIAlertController *)alert {
    if (!self.embeddedLibrary || self.embeddedLibrary.superview != self.embeddedHeader) return;
    self.cloudLibraryAlert = alert;
    self.cloudLibraryAlertSelectionGeneration = self.cloudSelectionGeneration;
}

- (BOOL)keepsLibraryBehindOwnedAlert {
    UIView *header = self.embeddedHeader;
    UIWindow *window = AMCloudActiveWindow();
    BOOL mounted = self.embeddedLibrary && self.embeddedLibrary.superview == header &&
        header.window == window && window != nil;
    UIAlertController *alert = self.cloudLibraryAlert;
    BOOL visible = alert.presentingViewController && alert.viewIfLoaded.window == window;
    return AMCloudKeepMountedForOwnedAlert(mounted, visible,
        self.cloudLibraryAlertSelectionGeneration == self.cloudSelectionGeneration);
}

- (void)enqueueImportResultTitle:(NSString *)title message:(NSString *)message {
    if (!self.importResultNotices) self.importResultNotices = [NSMutableArray array];
    [self.importResultNotices addObject:@{@"title": title, @"message": message}];
    [self showNextImportResult];
}

- (void)showNextImportResult {
    if (!self.importResultNotices.count || self.importResultRetryScheduled) return;
    UIViewController *top = AMCloudTopController(nil);
    BOOL transitioning = NO;
    UIViewController *container = top;
    for (NSUInteger depth = 0; container && depth < 32; depth++) {
        if (container.isBeingPresented || container.isBeingDismissed || container.transitionCoordinator) {
            transitioning = YES;
            break;
        }
        container = container.parentViewController ?: container.presentingViewController;
    }
    // 不盖住授权、文件选择器或其他结果，也不通过 dismiss 抢走当前页面。
    BOOL ready = UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        top.viewIfLoaded.window && !transitioning &&
        !top.presentedViewController && ![top isKindOfClass:UIAlertController.class] &&
        ![top isKindOfClass:UIDocumentPickerViewController.class];
    if (!ready) {
        self.importResultRetryScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            self.importResultRetryScheduled = NO;
            [self showNextImportResult];
        });
        return;
    }
    NSDictionary *notice = self.importResultNotices.firstObject;
    [self.importResultNotices removeObjectAtIndex:0];
    [self refreshWindowCloudOverlayVisibility];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:notice[@"title"]
        message:notice[@"message"] preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            AMCloudAfterAlertAction(^{
                [weakSelf refreshWindowCloudOverlayVisibility];
                [weakSelf showNextImportResult];
            });
        }]];
    [self rememberCloudLibraryAlert:alert];
    [top presentViewController:alert animated:YES completion:nil];
    AMCloudDiagnostic(@"cloud.import_result_presented", @{@"result": notice[@"title"]});
}

- (UIAlertController *)busyAlert:(NSString *)title presenter:(UIViewController *)presenter {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:@"\n" preferredStyle:UIAlertControllerStyleAlert];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [alert.view addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:alert.view.centerXAnchor],
        [spinner.bottomAnchor constraintEqualToAnchor:alert.view.bottomAnchor constant:-18]
    ]];
    [spinner startAnimating];
    [self rememberCloudLibraryAlert:alert];
    [AMCloudTopController(presenter) presentViewController:alert animated:YES completion:nil];
    return alert;
}

- (void)showError:(NSError *)error presenter:(UIViewController *)presenter {
    UIViewController *top = AMCloudTopController(presenter);
    if (!top) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"云工程"
        message:error.localizedDescription ?: @"操作失败"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self rememberCloudLibraryAlert:alert];
    [top presentViewController:alert animated:YES completion:nil];
}

- (void)showAuthenticationFrom:(UIViewController *)presenter
                     completion:(dispatch_block_t)completion {
    [self showAuthenticationFrom:presenter completion:completion cancellation:nil];
}

- (void)showAuthenticationFrom:(UIViewController *)presenter
                     completion:(dispatch_block_t)completion
                    cancellation:(dispatch_block_t)cancellation {
    UIViewController *top = AMCloudTopController(presenter);
    AMCloudDiagnostic(@"cloud.account.auth_route", @{
        @"presenter": AMCloudClassName(presenter),
        @"top": AMCloudClassName(top)
    });
    if (!top) {
        AMCloudDiagnostic(@"cloud.account.route_failed", @{
            @"stage": @"authentication", @"reason": @"missing_presenter"
        });
        return;
    }
    UIAlertController *choice = [UIAlertController alertControllerWithTitle:@"猫鹤账户"
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [choice addAction:[UIAlertAction actionWithTitle:@"登录" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            AMCloudAfterAlertAction(^{
                [weakSelf showCredentialsFrom:top registerAccount:NO completion:completion];
            });
        }]];
    [choice addAction:[UIAlertAction actionWithTitle:@"注册" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            AMCloudAfterAlertAction(^{
                [weakSelf showCredentialsFrom:top registerAccount:YES completion:completion];
            });
        }]];
    [choice addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
        handler:^(__unused UIAlertAction *action) {
            AMCloudDiagnostic(@"cloud.account.auth_cancelled", @{
                @"presenter": AMCloudClassName(presenter)
            });
            if (cancellation) cancellation();
        }]];
    UIPopoverPresentationController *popover = choice.popoverPresentationController;
    if (popover) {
        popover.sourceView = top.view;
        popover.sourceRect = CGRectMake(CGRectGetMaxX(top.view.bounds) - 30, 30, 1, 1);
    }
    AMCloudDiagnostic(@"cloud.account.auth_present_begin", @{
        @"top": AMCloudClassName(top)
    });
    [top presentViewController:choice animated:YES completion:^{
        AMCloudDiagnostic(@"cloud.account.auth_present_completed", @{
            @"top": AMCloudClassName(top)
        });
    }];
}

- (void)showCredentialsFrom:(UIViewController *)presenter registerAccount:(BOOL)registerAccount
                  completion:(dispatch_block_t)completion {
    NSString *title = registerAccount ? @"注册猫鹤账户" : @"登录猫鹤账户";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"用户名";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.textContentType = UITextContentTypeUsername;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"密码";
        field.secureTextEntry = YES;
        field.textContentType = registerAccount
            ? UITextContentTypeNewPassword : UITextContentTypePassword;
    }];
    if (registerAccount) {
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = @"昵称（可选）";
            field.textContentType = UITextContentTypeNickname;
        }];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:registerAccount ? @"注册" : @"登录"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *username = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *password = alert.textFields.count > 1 ? alert.textFields[1].text : @"";
        NSString *nickname = alert.textFields.count > 2 ? alert.textFields[2].text : @"";
        if (!username.length || !password.length) {
            AMCloudAfterAlertAction(^{
                [weakSelf showError:AMCloudError(10, @"请输入用户名和密码")
                          presenter:presenter];
            });
            return;
        }
        AMCloudAfterAlertAction(^{
            UIAlertController *busy = [weakSelf busyAlert:
                registerAccount ? @"正在注册" : @"正在登录" presenter:presenter];
            [weakSelf.client loginUsername:username password:password nickname:nickname
                           registerAccount:registerAccount completion:^(id data, NSError *error) {
                (void)data;
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (error) [weakSelf showError:error presenter:presenter];
                    else if (completion) completion();
                }];
            }];
        });
    }]];
    [AMCloudTopController(presenter) presentViewController:alert animated:YES completion:nil];
}

- (UIViewController *)newAccountControllerForRoute:(NSString *)route {
    AMCloudDiagnostic(@"cloud.account.controller_create_begin", @{
        @"route": route ?: @""
    });
    AMCloudAccountWebViewController *account = [AMCloudAccountWebViewController new];
    account.manager = self;
    account.route = route ?: @"";
    self.accountController = account;
    AMCloudDiagnostic(@"cloud.account.controller_created", @{
        @"route": route ?: @"",
        @"controller": AMCloudClassName(account)
    });
    return account;
}

- (void)reloadAccountControllerIfSupported {
    UIViewController *account = self.accountController;
    if ([account respondsToSelector:@selector(reloadCloudData)]) {
        [(AMCloudAccountViewController *)account reloadCloudData];
    }
}

- (void)showAccountFrom:(UIViewController *)presenter {
    AMCloudDiagnostic(@"cloud.account.token_read_begin", @{
        @"route": @"modal"
    });
    BOOL authenticated = AMCloudReadToken().length > 0;
    AMCloudDiagnostic(@"cloud.account.token_read_end", @{
        @"route": @"modal",
        @"authenticated": @(authenticated)
    });
    AMCloudDiagnostic(@"cloud.account.top_controller_begin", @{
        @"route": @"modal",
        @"presenter": AMCloudClassName(presenter)
    });
    UIViewController *top = AMCloudTopController(presenter);
    AMCloudDiagnostic(@"cloud.account.top_controller_end", @{
        @"route": @"modal",
        @"top": AMCloudClassName(top)
    });
    AMCloudDiagnostic(@"cloud.account.route", @{
        @"presenter": AMCloudClassName(presenter),
        @"top": AMCloudClassName(top),
        @"authenticated": @(authenticated)
    });
    if (!top) {
        AMCloudDiagnostic(@"cloud.account.route_failed", @{
            @"stage": @"account", @"reason": @"missing_presenter"
        });
        return;
    }
    @try {
        UIViewController *account = [self newAccountControllerForRoute:@"modal"];
        UINavigationController *navigation = [[UINavigationController alloc]
            initWithRootViewController:account];
        navigation.modalPresentationStyle = UIModalPresentationAutomatic;
        AMCloudDiagnostic(@"cloud.account.present_begin", @{
            @"top": AMCloudClassName(top),
            @"navigation": AMCloudClassName(navigation)
        });
        [top presentViewController:navigation animated:YES completion:^{
            AMCloudDiagnostic(@"cloud.account.present_completed", @{
                @"top": AMCloudClassName(top),
                @"visible": AMCloudClassName(navigation.visibleViewController)
            });
        }];
        AMCloudDiagnostic(@"cloud.account.present_returned", @{
            @"top": AMCloudClassName(top)
        });
    } @catch (NSException *exception) {
        AMCloudDiagnostic(@"cloud.account.exception", @{
            @"stage": @"show_account",
            @"name": exception.name ?: @"",
            @"reason": exception.reason ?: @""
        });
    }
}

- (void)handleHomeAccountNotification:(NSNotification *)notification {
    (void)notification;
    [self showAccountFrom:AMCloudTopController(nil)];
}

- (void)beginUploadFile:(NSURL *)fileURL title:(NSString *)title
              presenter:(UIViewController *)presenter {
    if (!fileURL || ![NSFileManager.defaultManager isReadableFileAtPath:fileURL.path]) {
        [self showError:AMCloudError(11, @"导出的项目包已不可读取，请重新导出")
                presenter:presenter];
        return;
    }
    if (!AMCloudReadToken().length) {
        __weak typeof(self) weakSelf = self;
        [self showAuthenticationFrom:presenter completion:^{
            [weakSelf beginUploadFile:fileURL title:title presenter:presenter];
        }];
        return;
    }
    UIAlertController *busy = [self busyAlert:@"正在读取云工程" presenter:presenter];
    __weak typeof(self) weakSelf = self;
    [self.client loadProjects:^(NSDictionary *data, NSError *error) {
        [busy dismissViewControllerAnimated:YES completion:^{
            if (error) {
                UIViewController *top = AMCloudTopController(presenter);
                UIAlertController *failure = [UIAlertController
                    alertControllerWithTitle:@"无法读取云工程"
                    message:error.localizedDescription ?: @"读取失败"
                    preferredStyle:UIAlertControllerStyleAlert];
                [failure addAction:[UIAlertAction actionWithTitle:@"重试"
                    style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                        AMCloudAfterAlertAction(^{
                            [weakSelf beginUploadFile:fileURL title:title
                                           presenter:presenter];
                        });
                    }]];
                [failure addAction:[UIAlertAction actionWithTitle:@"取消"
                    style:UIAlertActionStyleCancel handler:nil]];
                [top presentViewController:failure animated:YES completion:nil];
                return;
            }
            [weakSelf chooseUploadTarget:data[@"projects"] fileURL:fileURL
                                   title:title presenter:presenter];
        }];
    }];
}

- (void)chooseUploadTarget:(NSArray *)projects fileURL:(NSURL *)fileURL
                      title:(NSString *)title presenter:(UIViewController *)presenter {
    UIViewController *top = AMCloudTopController(presenter);
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"备份到云端"
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"新建云工程" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            AMCloudAfterAlertAction(^{
                [weakSelf promptCreateAndUpload:fileURL title:title presenter:presenter];
            });
        }]];
    for (NSDictionary *project in [projects isKindOfClass:NSArray.class] ? projects : @[]) {
        NSString *projectTitle = [project[@"title"] isKindOfClass:NSString.class]
            ? project[@"title"] : @"未命名工程";
        [sheet addAction:[UIAlertAction actionWithTitle:projectTitle style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) {
                AMCloudAfterAlertAction(^{
                    [weakSelf uploadFile:fileURL title:title toProject:project presenter:presenter];
                });
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        popover.sourceView = top.view;
        popover.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds),
                                       CGRectGetMidY(top.view.bounds), 1, 1);
    }
    [top presentViewController:sheet animated:YES completion:nil];
}

- (void)promptCreateAndUpload:(NSURL *)fileURL title:(NSString *)title
                    presenter:(UIViewController *)presenter {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新建云工程"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"工程名称";
        field.text = title.length ? title : fileURL.lastPathComponent.stringByDeletingPathExtension;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"创建并上传" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
        NSString *name = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) name = @"未命名工程";
        AMCloudAfterAlertAction(^{
            UIAlertController *busy = [weakSelf busyAlert:@"正在创建云工程" presenter:presenter];
            [weakSelf.client createProject:name completion:^(NSDictionary *data, NSError *error) {
                [busy dismissViewControllerAnimated:YES completion:^{
                    NSDictionary *project = [data[@"project"] isKindOfClass:NSDictionary.class]
                        ? data[@"project"] : nil;
                    if (error || !project) {
                        [weakSelf showError:error ?: AMCloudError(12, @"创建云工程失败")
                                  presenter:presenter];
                    } else {
                        [weakSelf uploadFile:fileURL title:title toProject:project presenter:presenter];
                    }
                }];
            }];
        });
    }]];
    [AMCloudTopController(presenter) presentViewController:alert animated:YES completion:nil];
}

- (void)uploadFile:(NSURL *)fileURL title:(NSString *)title
          toProject:(NSDictionary *)project presenter:(UIViewController *)presenter {
    NSString *projectID = [project[@"id"] isKindOfClass:NSString.class] ? project[@"id"] : nil;
    if (!projectID.length) {
        [self showError:AMCloudError(13, @"云工程标识无效") presenter:presenter];
        return;
    }
    UIAlertController *busy = [self busyAlert:@"正在上传项目包" presenter:presenter];
    __weak typeof(self) weakSelf = self;
    [self.client uploadFile:fileURL projectID:projectID filename:fileURL.lastPathComponent
                 completion:^(id data, NSError *error) {
        (void)data;
        [busy dismissViewControllerAnimated:YES completion:^{
            if (error) {
                UIViewController *top = AMCloudTopController(presenter);
                UIAlertController *failure = [UIAlertController
                    alertControllerWithTitle:@"云工程上传失败"
                    message:error.localizedDescription ?: @"上传失败"
                    preferredStyle:UIAlertControllerStyleAlert];
                [failure addAction:[UIAlertAction actionWithTitle:@"重试"
                    style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                        AMCloudAfterAlertAction(^{
                            UIViewController *retryPresenter =
                                AMCloudTopController(presenter);
                            if (!retryPresenter) return;
                            if ([error.domain isEqualToString:AMCloudErrorDomain] &&
                                error.code == 401) {
                                [weakSelf showAuthenticationFrom:retryPresenter completion:^{
                                    AMCloudAuthorizeFeature(@"export", retryPresenter,
                                        ^(BOOL allowed, __unused NSError *authorizationError) {
                                            if (!allowed) return;
                                            [weakSelf uploadFile:fileURL title:title
                                                       toProject:project
                                                       presenter:retryPresenter];
                                        });
                                }];
                                return;
                            }
                            [weakSelf uploadFile:fileURL title:title
                                       toProject:project presenter:retryPresenter];
                        });
                    }]];
                [failure addAction:[UIAlertAction actionWithTitle:@"取消"
                    style:UIAlertActionStyleCancel handler:nil]];
                [top presentViewController:failure animated:YES completion:nil];
                return;
            }
            UIViewController *top = AMCloudTopController(presenter);
            UIAlertController *success = [UIAlertController alertControllerWithTitle:@"上传完成"
                message:[project[@"title"] isKindOfClass:NSString.class] ? project[@"title"] : title
                preferredStyle:UIAlertControllerStyleAlert];
            [success addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleDefault handler:nil]];
            [top presentViewController:success animated:YES completion:nil];
            [weakSelf reloadAccountControllerIfSupported];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:AMCloudLibraryDidChangeNotification object:nil];
        }];
    }];
}

- (void)showActionsForProject:(NSDictionary *)project
                    presenter:(UIViewController *)presenter {
    UIViewController *top = AMCloudTopController(presenter);
    NSString *title = [project[@"title"] isKindOfClass:NSString.class]
        ? project[@"title"] : @"云工程";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    if ([project[@"currentVersion"] isKindOfClass:NSDictionary.class]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"下载并导入" style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) {
                AMCloudAfterAlertAction(^{
                    [weakSelf downloadAndImportProject:project presenter:presenter];
                });
            }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"版本历史" style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) {
                AMCloudAfterAlertAction(^{
                    [weakSelf showVersionsForProject:project presenter:presenter];
                });
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除云工程" style:UIAlertActionStyleDestructive
        handler:^(__unused UIAlertAction *action) {
            AMCloudAfterAlertAction(^{
                [weakSelf confirmDeleteProject:project presenter:presenter];
            });
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        popover.sourceView = top.view;
        popover.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds),
                                       CGRectGetMidY(top.view.bounds), 1, 1);
    }
    [top presentViewController:sheet animated:YES completion:nil];
}

- (void)downloadAndImportProject:(NSDictionary *)project
                       presenter:(UIViewController *)presenter {
    UIAlertController *busy = [self busyAlert:AMCloudProjectDownloadTitle(project) presenter:presenter];
    NSString *requestToken = nil;
    uint64_t requestGeneration = 0;
    AMCloudReadAuthContext(&requestToken, &requestGeneration, NULL);
    __weak typeof(self) weakSelf = self;
    [self.client downloadProject:project completion:^(NSDictionary *data, NSError *error) {
        [busy dismissViewControllerAnimated:YES completion:^{
            [weakSelf refreshWindowCloudOverlayVisibility];
            if (!AMCloudValidateProjectDownloadContext(data, requestToken, requestGeneration)) {
                [weakSelf showError:AMCloudError(401, @"账户已切换，请重新选择云工程")
                         presenter:presenter];
                return;
            }
            if ([error.domain isEqualToString:NSURLErrorDomain]) {
                UIAlertController *failure = [UIAlertController alertControllerWithTitle:@"下载未完成"
                    message:@"网络连接中断或超时，工程尚未开始导入，请重试下载。"
                    preferredStyle:UIAlertControllerStyleAlert];
                [failure addAction:[UIAlertAction actionWithTitle:@"重试下载"
                    style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                        AMCloudAfterAlertAction(^{
                            if (!AMCloudAuthMatches(requestToken, requestGeneration)) {
                                [weakSelf showError:AMCloudError(401, @"账户已切换，请重新选择云工程")
                                         presenter:presenter];
                                return;
                            }
                            [weakSelf downloadAndImportProject:project presenter:presenter];
                        });
                    }]];
                [failure addAction:[UIAlertAction actionWithTitle:@"取消"
                    style:UIAlertActionStyleCancel handler:nil]];
                [weakSelf rememberCloudLibraryAlert:failure];
                [AMCloudTopController(presenter) presentViewController:failure
                    animated:YES completion:nil];
                return;
            }
            NSURL *URL = [data[@"url"] isKindOfClass:NSURL.class] ? data[@"url"] : nil;
            NSString *filename = [data[@"filename"] isKindOfClass:NSString.class]
                ? data[@"filename"] : @"project.amproj";
            NSURL *cleanupURL = [data[@"cleanupURL"] isKindOfClass:NSURL.class]
                ? data[@"cleanupURL"] : URL;
            AMCloudManager *manager = weakSelf;
            AMCloudImportAsyncHandler asyncHandler = manager.asyncImportHandler;
            if (!error && URL && asyncHandler) {
                __block BOOL completionCalled = NO;
                NSObject *completionLock = [NSObject new];
                void (^deliverHandoff)(BOOL, NSError *, BOOL) = ^(BOOL staged,
                                                                   NSError *handoffError,
                                                                   BOOL timedOut) {
                    @synchronized (completionLock) {
                        if (completionCalled) return;
                        completionCalled = YES;
                    }
                    if (timedOut) {
                        // The 865 flow may still have a delayed UIKit route queued.
                        // Invalidate it before presenting the retry error so a late
                        // main-queue callback cannot open a timed-out project.
                        AMProjV865ProjectFlowCancelDocument(URL);
                        AMCloudDiagnostic(@"cloud.project_handoff_timeout", @{
                            @"filename": filename ?: @"project.amproj",
                            @"timeout_seconds": @(AMCloudProjectHandoffTimeout)
                        });
                    }
                    void (^finishOnMain)(void) = ^{
                        @try {
                            AMCloudManager *strongSelf = manager;
                            if (!strongSelf) {
                                AMCloudDiagnostic(@"cloud.project_handoff_manager_deallocated", @{
                                    @"filename": filename ?: @"project.amproj",
                                    @"staged": @(staged)
                                });
                                return;
                            }
                            if (!staged) {
                                AMCloudRetainProjectDownloadForRetry(
                                    cleanupURL, filename, handoffError.localizedDescription);
                                [strongSelf showError:handoffError ?: AMCloudError(14,
                                    @"项目包未能安全暂存，下载文件已保留 24 小时")
                                          presenter:presenter];
                                return;
                            }
                            // 交接只表示暂存完成；保留嵌入页，最终结果由本地导入引擎报告。
                            AMCloudDiagnostic(@"cloud.project_handoff_staged", @{
                                @"filename": filename ?: @"project.amproj",
                                @"source_removed": @NO,
                                @"import_confirmed": @NO,
                                @"cleanup_pending": @YES
                            });
                            [strongSelf refreshWindowCloudOverlayVisibility];
                            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                NSError *cleanupError = nil;
                                BOOL sourceRemoved = !cleanupURL ||
                                    [NSFileManager.defaultManager removeItemAtURL:cleanupURL
                                                                  error:&cleanupError];
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    AMCloudDiagnostic(@"cloud.project_handoff_cleanup", @{
                                        @"filename": filename ?: @"project.amproj",
                                        @"source_removed": @(sourceRemoved),
                                        @"cleanup_error": cleanupError.localizedDescription ?: @""
                                    });
                                });
                            });
                        } @catch (NSException *exception) {
                            AMCloudDiagnostic(@"cloud.project_handoff_completion_exception", @{
                                @"filename": filename ?: @"project.amproj",
                                @"exception": exception.name ?: @"unknown",
                                @"reason": exception.reason ?: @"unknown"
                            });
                        }
                    };
                    if ([NSThread isMainThread]) {
                        finishOnMain();
                    } else {
                        dispatch_async(dispatch_get_main_queue(), finishOnMain);
                    }
                };
                AMCloudImportCompletion handoffCompletion = ^(BOOL staged,
                                                              NSError *handoffError) {
                    deliverHandoff(staged, handoffError, NO);
                };
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(AMCloudProjectHandoffTimeout * NSEC_PER_SEC)),
                               dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    deliverHandoff(NO, AMCloudError(15,
                        @"项目云端交接超时，下载文件已保留 24 小时"), YES);
                });
                @try {
                    asyncHandler(URL, filename, cleanupURL, handoffCompletion);
                } @catch (NSException *exception) {
                    AMCloudDiagnostic(@"cloud.project_handoff_exception", @{
                        @"filename": filename ?: @"project.amproj",
                        @"exception": exception.name ?: @"unknown",
                        @"reason": exception.reason ?: @"unknown"
                    });
                    handoffCompletion(NO, AMCloudError(14, @"项目包暂存时发生异常"));
                }
                return;
            }
            __block BOOL staged = NO;
            NSError *handoffError = error;
            AMCloudImportHandler importHandler = manager.importHandler;
            @try {
                staged = !handoffError && URL && importHandler
                    ? importHandler(URL, filename, cleanupURL) : NO;
            } @catch (NSException *exception) {
                AMCloudDiagnostic(@"cloud.project_handoff_exception", @{
                    @"filename": filename ?: @"project.amproj",
                    @"exception": exception.name ?: @"unknown",
                    @"reason": exception.reason ?: @"unknown"
                });
                handoffError = AMCloudError(14, @"项目包暂存时发生异常");
            }
            if (!staged) {
                AMCloudRetainProjectDownloadForRetry(
                    cleanupURL, filename, handoffError.localizedDescription);
                [manager showError:handoffError ?: AMCloudError(14, @"项目包未能安全暂存，下载文件已保留 24 小时")
                          presenter:presenter];
                return;
            }
            NSError *cleanupError = nil;
            BOOL sourceRemoved = !cleanupURL ||
                [NSFileManager.defaultManager removeItemAtURL:cleanupURL error:&cleanupError];
            AMCloudDiagnostic(@"cloud.project_handoff_staged", @{
                @"filename": filename ?: @"project.amproj",
                @"source_removed": @(sourceRemoved),
                @"import_confirmed": @NO,
                @"cleanup_error": cleanupError.localizedDescription ?: @""
            });
            [manager refreshWindowCloudOverlayVisibility];
        }];
    }];
}

- (void)showVersionsForProject:(NSDictionary *)project
                     presenter:(UIViewController *)presenter {
    NSString *projectID = [project[@"id"] isKindOfClass:NSString.class] ? project[@"id"] : nil;
    UIAlertController *busy = [self busyAlert:@"正在读取版本历史" presenter:presenter];
    __weak typeof(self) weakSelf = self;
    [self.client loadVersions:projectID completion:^(NSDictionary *data, NSError *error) {
        [busy dismissViewControllerAnimated:YES completion:^{
            if (error) {
                [weakSelf showError:error presenter:presenter];
                return;
            }
            [weakSelf presentVersions:data[@"versions"] project:project presenter:presenter];
        }];
    }];
}

- (void)presentVersions:(NSArray *)versions project:(NSDictionary *)project
               presenter:(UIViewController *)presenter {
    UIViewController *top = AMCloudTopController(presenter);
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"版本历史"
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *version in [versions isKindOfClass:NSArray.class] ? versions : @[]) {
        NSNumber *number = [version[@"versionNumber"] isKindOfClass:NSNumber.class]
            ? version[@"versionNumber"] : @0;
        NSNumber *size = [version[@"sizeBytes"] isKindOfClass:NSNumber.class]
            ? version[@"sizeBytes"] : @0;
        NSString *label = [NSString stringWithFormat:@"v%@ · %@ · %@", number,
            AMCloudDateText(version[@"createdAt"]), AMCloudByteText(size.longLongValue)];
        [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) {
                AMCloudAfterAlertAction(^{
                    [weakSelf confirmRestoreVersion:version project:project presenter:presenter];
                });
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        popover.sourceView = top.view;
        popover.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds),
                                       CGRectGetMidY(top.view.bounds), 1, 1);
    }
    [top presentViewController:sheet animated:YES completion:nil];
}

- (void)confirmRestoreVersion:(NSDictionary *)version project:(NSDictionary *)project
                    presenter:(UIViewController *)presenter {
    NSNumber *number = [version[@"versionNumber"] isKindOfClass:NSNumber.class]
        ? version[@"versionNumber"] : @0;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"恢复版本"
        message:[NSString stringWithFormat:@"将 v%@ 设为当前版本？", number]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
        AMCloudAfterAlertAction(^{
            NSString *projectID = project[@"id"];
            NSString *versionID = version[@"id"];
            UIAlertController *busy = [weakSelf busyAlert:@"正在恢复版本" presenter:presenter];
            [weakSelf.client restoreProject:projectID versionID:versionID
                                  completion:^(id data, NSError *error) {
                (void)data;
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (error) [weakSelf showError:error presenter:presenter];
                    else [weakSelf reloadAccountControllerIfSupported];
                }];
            }];
        });
    }]];
    [AMCloudTopController(presenter) presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDeleteProject:(NSDictionary *)project
                   presenter:(UIViewController *)presenter {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除云工程"
        message:@"云端工程及其全部版本将被移入删除状态，空间立即释放。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
        handler:^(__unused UIAlertAction *action) {
        AMCloudAfterAlertAction(^{
            UIAlertController *busy = [weakSelf busyAlert:@"正在删除云工程" presenter:presenter];
            [weakSelf.client deleteProject:project[@"id"] completion:^(id data, NSError *error) {
                (void)data;
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (error) [weakSelf showError:error presenter:presenter];
                    else [weakSelf reloadAccountControllerIfSupported];
                }];
            }];
        });
    }]];
    [AMCloudTopController(presenter) presentViewController:alert animated:YES completion:nil];
}

@end

@implementation AMCloudAccountViewController

- (void)viewDidLoad {
    AMCloudDiagnostic(@"cloud.account.view_load_enter", @{
        @"controller": AMCloudClassName(self)
    });
    [super viewDidLoad];
    AMCloudDiagnostic(@"cloud.account.view_load_super_returned", @{
        @"controller": AMCloudClassName(self)
    });
    self.title = @"猫鹤账户";
    self.account = @{};
    self.usage = @{};
    self.projects = @[];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self
        action:@selector(closeAccount)];
    UIBarButtonItem *refresh = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self
        action:@selector(reloadCloudData)];
    UIBarButtonItem *create = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self
        action:@selector(createCloudProject)];
    self.navigationItem.rightBarButtonItems = @[create, refresh];
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(reloadCloudData)
                  forControlEvents:UIControlEventValueChanged];
    AMCloudDiagnostic(@"cloud.account.view_load_configured", @{
        @"controller": AMCloudClassName(self),
        @"manager": AMCloudClassName(self.manager)
    });
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    AMCloudDiagnostic(@"cloud.account.view_did_appear", @{
        @"controller": AMCloudClassName(self),
        @"navigation": AMCloudClassName(self.navigationController),
        @"presenting": AMCloudClassName(self.presentingViewController)
    });
    [self refreshCrashLogRightBarItems];
    [self ensureAccountReady];
}

- (void)refreshCrashLogRightBarItems {
    UIBarButtonItem *refresh = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self
        action:@selector(reloadCloudData)];
    UIBarButtonItem *create = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self
        action:@selector(createCloudProject)];
    if (AMProjCrashReporterHasRealReport()) {
        UIBarButtonItem *crashLog = [[UIBarButtonItem alloc]
            initWithTitle:@"崩溃日志" style:UIBarButtonItemStylePlain
                   target:self action:@selector(openSavedCrashLog)];
        self.navigationItem.rightBarButtonItems = @[create, refresh, crashLog];
    } else {
        self.navigationItem.rightBarButtonItems = @[create, refresh];
    }
}

- (void)openSavedCrashLog {
    AMProjCrashReporterPresentManualSheetFrom(self);
}

- (void)ensureAccountReady {
    if (self.contentLoaded || self.authenticationPending) return;
    AMCloudDiagnostic(@"cloud.account.token_read_begin", @{
        @"route": @"controller"
    });
    BOOL authenticated = AMCloudReadToken().length > 0;
    AMCloudDiagnostic(@"cloud.account.token_read_end", @{
        @"route": @"controller",
        @"authenticated": @(authenticated)
    });
    self.authenticated = authenticated;
    [self.tableView reloadData];
    if (authenticated) {
        self.contentLoaded = YES;
        [self reloadCloudData];
        return;
    }

    [self beginAuthentication];
}

- (void)beginAuthentication {
    if (self.authenticationPending) return;

    self.authenticationPending = YES;
    self.authenticated = NO;
    self.contentLoaded = NO;
    [self resetAccountContent];
    __weak typeof(self) weakSelf = self;
    [self.manager showAuthenticationFrom:self completion:^{
        weakSelf.authenticationPending = NO;
        weakSelf.authenticated = YES;
        weakSelf.contentLoaded = YES;
        [weakSelf reloadCloudData];
    } cancellation:^{
        weakSelf.authenticationPending = NO;
        weakSelf.authenticated = NO;
        weakSelf.contentLoaded = NO;
        [weakSelf.tableView reloadData];
    }];
}

- (void)resetAccountContent {
    self.account = @{};
    self.usage = @{};
    self.projects = @[];
    [self.refreshControl endRefreshing];
    [self.tableView reloadData];
}

- (void)closeAccount {
    UINavigationController *navigation = self.navigationController;
    if (navigation.presentingViewController && navigation.viewControllers.firstObject == self) {
        [navigation dismissViewControllerAnimated:YES completion:nil];
    } else if (navigation) {
        [navigation popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)createCloudProject {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新建云工程"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"工程名称";
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"创建"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *title = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!title.length) return;
        AMCloudAfterAlertAction(^{
            UIAlertController *busy = [weakSelf.manager busyAlert:@"正在创建云工程"
                                                           presenter:weakSelf];
            [weakSelf.manager.client createProject:title completion:^(id data, NSError *error) {
                (void)data;
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (error) [weakSelf.manager showError:error presenter:weakSelf];
                    else [weakSelf reloadCloudData];
                }];
            }];
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)reloadCloudData {
    if (!self.authenticated || !AMCloudReadToken().length) {
        self.authenticated = NO;
        self.contentLoaded = NO;
        [self beginAuthentication];
        return;
    }
    AMCloudDiagnostic(@"cloud.account.reload_begin", @{
        @"controller": AMCloudClassName(self),
        @"manager": AMCloudClassName(self.manager),
        @"client": AMCloudClassName(self.manager.client)
    });
    [self.refreshControl beginRefreshing];
    NSString *requestToken = AMCloudReadToken();
    __weak typeof(self) weakSelf = self;
    [self.manager.client loadMe:^(NSDictionary *data, NSError *error) {
        AMCloudDiagnostic(@"cloud.account.reload_me_result", @{
            @"success": @(error == nil),
            @"error_code": @(error.code),
            @"controller_alive": @(weakSelf != nil)
        });
        if (error) {
            [weakSelf.refreshControl endRefreshing];
            if (error.code == 401) {
                AMCloudInvalidateToken(requestToken);
                NSString *activeToken = AMCloudReadToken();
                if (activeToken.length && ![activeToken isEqualToString:requestToken]) {
                    [weakSelf reloadCloudData];
                } else {
                    weakSelf.authenticated = NO;
                    weakSelf.contentLoaded = NO;
                    weakSelf.authenticationPending = NO;
                    [weakSelf beginAuthentication];
                }
            } else {
                [weakSelf.manager showError:error presenter:weakSelf];
            }
            return;
        }
        weakSelf.authenticated = YES;
        weakSelf.account = data;
        [weakSelf.tableView reloadData];
        [weakSelf.manager.client loadProjects:^(NSDictionary *projectsData,
                                                 NSError *projectsError) {
            AMCloudDiagnostic(@"cloud.account.reload_projects_result", @{
                @"success": @(projectsError == nil),
                @"error_code": @(projectsError.code),
                @"controller_alive": @(weakSelf != nil)
            });
            [weakSelf.refreshControl endRefreshing];
            if (projectsError) {
                [weakSelf.manager showError:projectsError presenter:weakSelf];
                return;
            }
            weakSelf.projects = [projectsData[@"projects"] isKindOfClass:NSArray.class]
                ? projectsData[@"projects"] : @[];
            weakSelf.usage = [projectsData[@"usage"] isKindOfClass:NSDictionary.class]
                ? projectsData[@"usage"] : @{};
            [weakSelf.tableView reloadData];
        }];
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    if (section < 2) return 1;
    return MAX(1, self.projects.count);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    if (section == 0) return @"猫鹤账户";
    if (section == 1) return @"云空间";
    return @"云端备份";
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *reuse = @"AMCloudCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                            reuseIdentifier:reuse];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.text = @"";
    cell.detailTextLabel.text = @"";
    if (indexPath.section == 0) {
        if (self.authenticationPending) {
            cell.textLabel.text = @"正在等待登录";
            cell.detailTextLabel.text = @"请在弹出的账户窗口中继续";
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (!self.authenticated) {
            cell.textLabel.text = @"登录或注册";
            cell.detailTextLabel.text = @"登录后管理账户与云端备份";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            NSString *nickname = [self.account[@"nickname"] isKindOfClass:NSString.class]
                ? self.account[@"nickname"] : self.account[@"username"];
            cell.textLabel.text = nickname.length ? nickname : @"已登录";
            NSString *username = [self.account[@"username"] isKindOfClass:NSString.class]
                ? self.account[@"username"] : @"";
            NSDictionary *vip = [self.account[@"vip"] isKindOfClass:NSDictionary.class]
                ? self.account[@"vip"] : nil;
            NSDictionary *iosAccess = [self.account[@"iosAccess"] isKindOfClass:NSDictionary.class]
                ? self.account[@"iosAccess"] : nil;
            if (iosAccess) {
                BOOL member = [iosAccess[@"membershipEnabled"] boolValue];
                BOOL permanent = [iosAccess[@"membershipPermanent"] boolValue];
                NSString *membership = member ? (permanent ? @"iOS 永久会员" : @"iOS 月卡") : @"iOS 未授权";
                NSNumber *days = [iosAccess[@"membershipDaysLeft"] isKindOfClass:NSNumber.class]
                    ? iosAccess[@"membershipDaysLeft"] : nil;
                if (member && !permanent && days.integerValue > 0) {
                    membership = [NSString stringWithFormat:@"%@ · 剩余 %ld 天", membership, (long)days.integerValue];
                } else if (!member && [iosAccess[@"membershipExpireAtText"] isKindOfClass:NSString.class] &&
                           [iosAccess[@"membershipExpireAtText"] length]) {
                    membership = [NSString stringWithFormat:@"iOS 月卡已过期 · %@", iosAccess[@"membershipExpireAtText"]];
                }
                cell.detailTextLabel.text = username.length
                    ? [NSString stringWithFormat:@"%@ · %@", username, membership]
                    : membership;
            } else {
                NSString *tier = [vip[@"tier"] isKindOfClass:NSString.class]
                    ? [vip[@"tier"] uppercaseString] : @"";
                cell.detailTextLabel.text = tier.length
                    ? [NSString stringWithFormat:@"%@ · %@", username, tier]
                    : (username.length ? username : @"账户资料尚未加载，可下拉刷新");
            }
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    } else if (indexPath.section == 1) {
        if (!self.authenticated) {
            cell.textLabel.text = @"登录后查看云空间";
            cell.detailTextLabel.text = @"";
        } else {
            long long used = [self.usage[@"usedBytes"] longLongValue];
            long long quota = [self.usage[@"quotaBytes"] longLongValue];
            cell.textLabel.text = [NSString stringWithFormat:@"%@ / %@",
                AMCloudByteText(used), AMCloudByteText(quota)];
            cell.detailTextLabel.text = quota > 0
                ? [NSString stringWithFormat:@"云端备份空间 · 可用 %@",
                    AMCloudByteText(quota > used ? quota - used : 0)]
                : @"当前会员未开通云空间";
        }
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (!self.authenticated) {
        cell.textLabel.text = @"登录后查看云端备份";
        cell.detailTextLabel.text = @"";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (!self.projects.count) {
        cell.textLabel.text = @"暂无云端备份";
        cell.detailTextLabel.text = @"导出工程包时选择「备份到云端」即可上传";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        NSDictionary *project = self.projects[indexPath.row];
        NSDictionary *version = [project[@"currentVersion"] isKindOfClass:NSDictionary.class]
            ? project[@"currentVersion"] : nil;
        cell.textLabel.text = [project[@"title"] isKindOfClass:NSString.class]
            ? project[@"title"] : @"未命名工程";
        if (version) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · %@ · %@",
                version[@"versionNumber"] ?: @0,
                AMCloudByteText([version[@"sizeBytes"] longLongValue]),
                AMCloudDateText(project[@"updatedAt"])];
        } else {
            cell.detailTextLabel.text = @"尚未上传项目包";
        }
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if (self.authenticationPending) return;
        if (!self.authenticated) {
            [self beginAuthentication];
            return;
        }
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"猫鹤账户"
            message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        [sheet addAction:[UIAlertAction actionWithTitle:@"退出登录" style:UIAlertActionStyleDestructive
            handler:^(__unused UIAlertAction *action) {
                AMCloudDiagnostic(@"cloud.account.logout_begin", @{
                    @"controller": AMCloudClassName(weakSelf)
                });
                [weakSelf.manager.client logout:^(__unused id data, NSError *error) {
                    AMCloudDiagnostic(@"cloud.account.logout_result", @{
                        @"success": @(error == nil),
                        @"error_code": @(error.code),
                        @"controller_alive": @(weakSelf != nil)
                    });
                    weakSelf.authenticated = NO;
                    weakSelf.authenticationPending = NO;
                    weakSelf.contentLoaded = NO;
                    [weakSelf resetAccountContent];
                    [weakSelf closeAccount];
                }];
            }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                                handler:nil]];
        UIPopoverPresentationController *popover = sheet.popoverPresentationController;
        if (popover) {
            UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
            popover.sourceView = cell;
            popover.sourceRect = cell.bounds;
        }
        [self presentViewController:sheet animated:YES completion:nil];
    } else if (indexPath.section == 2 && self.projects.count) {
        [self.manager showActionsForProject:self.projects[indexPath.row] presenter:self];
    }
}

@end


static void AMCloudQuietReauthAttempt(void) {
    static CFAbsoluteTime lastAttempt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // 90s 节流：600s 时服务器端修复后用户要等近 10 分钟才能自愈。
    if (now - lastAttempt < 90.0) return;
    lastAttempt = now;
    AMCloudManager *manager = [AMCloudManager shared];
    if (!manager) return;
    [manager.client authorizeFeature:@"session"
        completion:^(__unused id data, NSError *error) {
        if (!error) {
            AMCloudAuthzHeartbeatRefresh();
            dispatch_async(dispatch_get_main_queue(), ^{
                AMCloudRestorePluginAuthorization();
            });
            return;
        }
        BOOL networkFailure = [error.domain isEqualToString:NSURLErrorDomain];
        if ([error.domain isEqualToString:AMCloudErrorDomain] && error.code == 426) return;
        if (!networkFailure) {
            // 服务器明确拒绝（权限被停）：立刻锁，不等 TTL。
            dispatch_async(dispatch_get_main_queue(), ^{
                AMCloudLapsePluginAuthorization();
            });
        }
    }];
}

void AMCloudSyncInstallPluginHooksEarly(void) {
    NSString *token = nil;
    NSString *authorizationKey = nil;
    uint64_t authorizationGeneration = 0;
    AMCloudReadAuthContext(&token, &authorizationGeneration, &authorizationKey);
    AMCloudPluginsInstallBundleHooks();
    if (token.length) {
        AMCloudEnforceAuthzHeartbeat(NO);
    }
}

void AMCloudSyncInstall(AMCloudImportHandler importHandler) {
    [[AMCloudManager shared] installWithImportHandler:importHandler];
}

void AMCloudSyncInstallAsync(AMCloudImportAsyncHandler importHandler) {
    [[AMCloudManager shared] installWithAsyncImportHandler:importHandler];
}

void AMCloudSyncShowImportResult(NSString *title, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[AMCloudManager shared] enqueueImportResultTitle:title message:message];
    });
}

BOOL AMCloudSyncHasLoggedInAccount(void) {
    return AMCloudReadToken().length > 0;
}

void AMCloudSyncShowAccountLoginFrom(UIViewController *presenter) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMCloudSyncShowAccountLoginFrom(presenter);
        });
        return;
    }
    UIViewController *top = AMCloudTopController(presenter);
    if (!top) return;
    [[AMCloudManager shared] showAccountFrom:top];
}

// 崩溃日志 → 工单：与 App 里正常提交工单同一条链路
// （POST /support/tickets + POST /support/tickets/{id}/attachments），
// 只是正文由我们代为填写，附件是本地 crashreport。
// 没登录就明确告诉用户去登录，不做任何离线兜底。
void AMCloudSubmitCrashTicket(NSString *title, NSString *summary, NSString *logPath,
                              void (^completion)(BOOL ok, NSString *message)) {
    void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *message) {
        if (!completion) return;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, message); });
    };
    NSString *token = AMCloudReadToken();
    if (!token.length) {
        finish(NO, @"还没有登录猫鹤账户。登录后再点一次「上传日志」就行。");
        return;
    }
    NSString *deviceIdentifier = AMCloudDeviceIdentifier();
    if (!deviceIdentifier.length) {
        finish(NO, @"读取设备标识失败，请解锁设备后重试。");
        return;
    }
    NSData *logData = logPath.length ? [NSData dataWithContentsOfFile:logPath] : nil;
    if (!logData.length) {
        finish(NO, @"日志文件读不到了，可能已被系统清理。");
        return;
    }

    NSURLSessionConfiguration *configuration =
        [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = 90;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];

    void (^addIdentity)(NSMutableURLRequest *) = ^(NSMutableURLRequest *request) {
        AMClientReleaseAddHeaders(request);
        [request setValue:@"ios" forHTTPHeaderField:@"X-AM-Platform"];
        [request setValue:deviceIdentifier forHTTPHeaderField:@"X-AM-Device-ID"];
        [request setValue:[@"Bearer " stringByAppendingString:token]
       forHTTPHeaderField:@"Authorization"];
    };

    NSString *safeTitle = title.length ? title : @"猫鹤AM 崩溃日志";
    if (safeTitle.length > 60) safeTitle = [safeTitle substringToIndex:60];
    NSString *safeSummary = summary.length ? summary : @"App 内上传的崩溃日志";
    if (safeSummary.length > 1500) safeSummary = [safeSummary substringToIndex:1500];

    NSMutableURLRequest *ticketRequest = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[AMCloudAPIBase
            stringByAppendingString:@"/support/tickets"]]];
    ticketRequest.HTTPMethod = @"POST";
    addIdentity(ticketRequest);
    NSError *encodeError = nil;
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{
        @"category": @"bug",
        @"title": safeTitle,
        @"content": safeSummary
    } options:0 error:&encodeError];
    if (!body) {
        finish(NO, encodeError.localizedDescription ?: @"工单内容生成失败");
        return;
    }
    ticketRequest.HTTPBody = body;
    [ticketRequest setValue:@"application/json; charset=utf-8"
         forHTTPHeaderField:@"Content-Type"];

    [[session dataTaskWithRequest:ticketRequest
                completionHandler:^(NSData *data, NSURLResponse *rawResponse,
                                    NSError *networkError) {
        if (networkError) {
            finish(NO, networkError.localizedDescription ?: @"网络连接失败，稍后再试");
            return;
        }
        NSHTTPURLResponse *response = [rawResponse isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)rawResponse : nil;
        NSError *responseError = nil;
        NSDictionary *payload = AMCloudEnvelope(data, response, &responseError);
        if (!payload) {
            if (response.statusCode == 401) AMCloudInvalidateTokenForRequest(ticketRequest);
            finish(NO, responseError.localizedDescription ?: @"提交工单失败");
            return;
        }
        NSDictionary *ticket = [payload[@"ticket"] isKindOfClass:NSDictionary.class]
            ? payload[@"ticket"] : nil;
        NSString *ticketID = nil;
        id rawID = ticket[@"id"];
        if ([rawID isKindOfClass:NSNumber.class]) {
            ticketID = [(NSNumber *)rawID stringValue];
        } else if ([rawID isKindOfClass:NSString.class]) {
            ticketID = rawID;
        }
        if (!ticketID.length) {
            finish(NO, @"工单已创建，但没有拿到工单号，请联系管理员");
            return;
        }

        NSMutableURLRequest *attachRequest = [NSMutableURLRequest requestWithURL:
            [NSURL URLWithString:[AMCloudAPIBase
                stringByAppendingFormat:@"/support/tickets/%@/attachments", ticketID]]];
        attachRequest.HTTPMethod = @"POST";
        attachRequest.timeoutInterval = 60;
        addIdentity(attachRequest);
        NSString *filename = [NSString stringWithFormat:@"cat-crash-%lld.txt",
                              (long long)[NSDate date].timeIntervalSince1970];
        [attachRequest setValue:@"text/plain; charset=utf-8"
             forHTTPHeaderField:@"Content-Type"];
        [attachRequest setValue:filename forHTTPHeaderField:@"X-AM-Attach-Filename"];
        [attachRequest setValue:[NSString stringWithFormat:@"%lu",
                                 (unsigned long)logData.length]
             forHTTPHeaderField:@"Content-Length"];

        [[session uploadTaskWithRequest:attachRequest fromData:logData
                      completionHandler:^(NSData *attachData, NSURLResponse *attachRaw,
                                          NSError *attachError) {
            if (attachError) {
                finish(NO, [NSString stringWithFormat:
                    @"工单已提交（#%@），但日志附件上传失败：%@",
                    ticketID, attachError.localizedDescription ?: @"网络错误"]);
                return;
            }
            NSHTTPURLResponse *attachResponse =
                [attachRaw isKindOfClass:NSHTTPURLResponse.class]
                    ? (NSHTTPURLResponse *)attachRaw : nil;
            NSError *attachResponseError = nil;
            NSDictionary *attachPayload =
                AMCloudEnvelope(attachData, attachResponse, &attachResponseError);
            if (!attachPayload) {
                finish(NO, [NSString stringWithFormat:
                    @"工单已提交（#%@），但日志附件被拒绝：%@",
                    ticketID, attachResponseError.localizedDescription ?: @"服务端未接受"]);
                return;
            }
            AMCloudDiagnostic(@"support.crash_uploaded", @{ @"ticket": ticketID });
            finish(YES, [NSString stringWithFormat:
                @"日志已上传，工单号 #%@。\n我们已经收到，修好会随版本更新。", ticketID]);
        }] resume];
    }] resume];
}

#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
void AMCloudSubmitPerformanceTicket(NSString *captureID, NSData *report,
    void (^completion)(BOOL ok, NSString *ticketID, NSString *message)) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMCloudSubmitPerformanceTicket(captureID, report, completion);
        });
        return;
    }
    void (^finish)(BOOL, NSString *, NSString *) = ^(BOOL ok, NSString *ticket, NSString *message) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, ticket, message); });
    };
    NSString *ownerToken = AMCloudReadToken();
    if (!ownerToken.length) { finish(NO, nil, @"请先登录账户，再回到卡顿诊断上传。"); return; }
    if (![[NSUUID alloc] initWithUUIDString:captureID] || !report.length ||
        report.length > AMPROJ_PERF_MAX_BYTES) {
        finish(NO, nil, @"诊断日志无效或过大，请重新诊断。"); return;
    }
    // 仅驻留内存、仅绑定当前令牌的上传回执。账号改变后绝不复用旧工单。
    static NSMutableDictionary<NSString *, NSDictionary *> *receipts;
    if (!receipts) receipts = [NSMutableDictionary dictionary];
    NSDictionary *receipt = receipts[captureID];
    NSString *existingID = [receipt[@"owner"] isEqual:ownerToken] ? receipt[@"ticket"] : nil;
    AMCloudClient *client = AMCloudManager.shared.client;
    void (^attach)(NSString *) = ^(NSString *ticketID) {
        if (![AMCloudReadToken() isEqual:ownerToken]) {
            finish(NO, nil, @"登录账号已变化，请使用当前账号重新上传。"); return;
        }
        NSCharacterSet *notDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
        if (!ticketID.length || ticketID.length > 24 ||
            [ticketID rangeOfCharacterFromSet:notDigits].location != NSNotFound) {
            finish(NO, nil, @"服务端未返回有效工单号。"); return;
        }
        if (receipts.count >= 8 && !receipts[captureID]) [receipts removeAllObjects];
        receipts[captureID] = @{@"owner": ownerToken, @"ticket": ticketID};
        NSError *requestError = nil;
        NSMutableURLRequest *request = [client requestMethod:@"POST"
            path:[NSString stringWithFormat:@"/support/tickets/%@/attachments", ticketID]
            body:nil authenticated:YES error:&requestError];
        if (!request) { finish(NO, ticketID, requestError.localizedDescription); return; }
        request.timeoutInterval = 60;
        [request setValue:@"text/plain; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
        [request setValue:@"perf" forHTTPHeaderField:@"X-AM-Diagnostics-Mode"];
        [request setValue:[NSString stringWithFormat:@"cat-performance-%@.txt", captureID]
            forHTTPHeaderField:@"X-AM-Attach-Filename"];
        [[client.session uploadTaskWithRequest:request fromData:report
            completionHandler:^(NSData *data, NSURLResponse *raw, NSError *networkError) {
            NSHTTPURLResponse *response = [raw isKindOfClass:NSHTTPURLResponse.class] ? (id)raw : nil;
            NSError *error = networkError;
            NSDictionary *payload = error ? nil : AMCloudEnvelope(data, response, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![AMCloudReadToken() isEqual:ownerToken]) {
                    finish(NO, nil, @"登录账号已变化；本机日志已保留。"); return;
                }
                if (response.statusCode == 401) AMCloudInvalidateTokenForRequest(request);
                if (!payload) {
                    finish(NO, ticketID, [NSString stringWithFormat:@"工单 #%@ 已创建，附件未上传成功：%@。可重试。",
                        ticketID, error.localizedDescription ?: @"网络错误"]); return;
                }
                [receipts removeObjectForKey:captureID];
                finish(YES, ticketID, @"日志已上传。");
            });
        }] resume];
    };
    if (existingID.length) { attach(existingID); return; }
#if AMPROJ_BETA_DIAGNOSTICS
    NSString *ticketTitle = @"猫鹤AM Beta 卡顿诊断";
#else
    NSString *ticketTitle = @"猫鹤AM 操作与卡顿诊断";
#endif
    NSError *ticketReqError = nil;
    NSMutableURLRequest *ticketReq = [client requestMethod:@"POST" path:@"/support/tickets"
        body:@{@"category": @"bug", @"title": ticketTitle,
            @"content": [NSString stringWithFormat:@"用户主动采集并确认上传。采集编号：%@。设备、性能与脱敏操作记录见附件。", captureID]}
        authenticated:YES error:&ticketReqError];
    if (!ticketReq) { finish(NO, nil, ticketReqError.localizedDescription ?: @"创建诊断工单失败"); return; }
    [ticketReq setValue:@"perf" forHTTPHeaderField:@"X-AM-Diagnostics-Mode"];
    [[client.session dataTaskWithRequest:ticketReq
        completionHandler:^(NSData *data, NSURLResponse *raw, NSError *networkError) {
        NSHTTPURLResponse *response = [raw isKindOfClass:NSHTTPURLResponse.class] ? (id)raw : nil;
        NSError *error = networkError;
        NSDictionary *payload = error ? nil : AMCloudEnvelope(data, response, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (response.statusCode == 401) AMCloudInvalidateTokenForRequest(ticketReq);
            if (!payload) { finish(NO, nil, error.localizedDescription ?: @"创建诊断工单失败"); return; }
            id ticket = [payload[@"ticket"] isKindOfClass:NSDictionary.class] ? payload[@"ticket"][@"id"] : nil;
            NSString *ticketID = [ticket isKindOfClass:NSNumber.class] ? [ticket stringValue] :
                ([ticket isKindOfClass:NSString.class] ? ticket : nil);
            attach(ticketID);
        });
    }] resume];
}
#endif

void AMCloudAuthorizeFeature(NSString *feature, UIViewController *presenter,
                             AMCloudAuthorizationCompletion completion) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMCloudAuthorizeFeature(feature, presenter, completion);
        });
        return;
    }
    AMCloudManager *manager = [AMCloudManager shared];
    UIViewController *top = AMCloudTopController(presenter);
    void (^deny)(NSError *) = ^(NSError *error) {
        if (completion) completion(NO, error);
        AMCloudLapsePluginAuthorization();
        if (!top || top.presentedViewController) return;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"iOS 权限未通过"
            message:error.localizedDescription ?: @"请登录账户并联系管理员开通权限"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"打开账户"
            style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                [manager showAccountFrom:top];
            }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [top presentViewController:alert animated:YES completion:nil];
    };
    if (!AMCloudReadToken().length) {
        deny(AMCloudError(401, @"请先登录猫鹤账户；iOS 权限由管理员后台开通"));
        return;
    }
    // 心跳有效期内免网络放行；顺手后台软续期（明确拒绝立刻锁，网络失败
    // 不动——TTL 到期自然锁）。
    if (AMCloudAuthzHeartbeatFresh()) {
        AMCloudQuietReauthAttempt();
        if (completion) completion(YES, nil);
        return;
    }
    // 网络瞬断（蜂窝/Wi-Fi 切换、DNS 抖动）会以 NSURLErrorDomain 报
    // "似乎已断开与互联网的连接"，后台权限明明是开着的——先自动重试两次
    // 再报告，且文案如实区分网络失败与未授权。
    __block NSInteger networkRetriesLeft = 2;
    void (^attemptAuthorization)(void);
    __weak AMCloudManager *weakManager = manager;
    attemptAuthorization = ^{
        [weakManager.client authorizeFeature:feature
                                  completion:^(__unused id data, NSError *error) {
            BOOL networkFailure = error != nil &&
                [error.domain isEqualToString:NSURLErrorDomain];
            if (networkFailure && networkRetriesLeft > 0) {
                networkRetriesLeft--;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(1.5 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), attemptAuthorization);
                return;
            }
            if (error) {
                NSString *message = networkFailure
                    ? @"网络请求失败，请检查网络后重试"
                    : error.localizedDescription;
                os_log(OS_LOG_DEFAULT, "[AMProjExport] cloud authorize "
                       "%{public}@ failed domain=%{public}@ code=%ld",
                       feature ?: @"", error.domain ?: @"", (long)error.code);
                deny(AMCloudError(error.code, message));
                return;
            }
            os_log(OS_LOG_DEFAULT, "[AMProjExport] cloud authorize %{public}@ allowed",
                   feature ?: @"");
            AMCloudAuthzHeartbeatRefresh();
            AMCloudRestorePluginAuthorization();
            if (completion) completion(YES, nil);
        }];
    };
    attemptAuthorization();
}

UIViewController *AMCloudSyncReplacementForNativeAccountPresentation(
    UIViewController *presenter, UIViewController *controller) {
    if (![NSThread isMainThread] || !presenter || !controller ||
        !AMCloudContainsNativeAccountController(controller, 0)) {
        return nil;
    }
    NSLog(@"[AMProjExport] Replacing native account presentation: %@",
          NSStringFromClass(controller.class));
    AMCloudDiagnostic(@"cloud.account.native_present_intercepted", @{
        @"presenter": AMCloudClassName(presenter),
        @"controller": AMCloudClassName(controller)
    });
    @try {
        AMCloudDiagnostic(@"cloud.account.native_present_dispatch", @{
            @"presenter": AMCloudClassName(presenter)
        });
        AMCloudManager *manager = [AMCloudManager shared];
        if (AMCloudIsProjectsControllerClass(presenter.class)) {
            manager.lastProjectsController = presenter;
        }
        UIViewController *account =
            [manager newAccountControllerForRoute:@"native_present"];
        UINavigationController *navigation = [[UINavigationController alloc]
            initWithRootViewController:account];
        navigation.modalPresentationStyle = controller.modalPresentationStyle;
        AMCloudDiagnostic(@"cloud.account.native_present_replacement_ready", @{
            @"replacement": AMCloudClassName(navigation)
        });
        return navigation;
    } @catch (NSException *exception) {
        AMCloudDiagnostic(@"cloud.account.exception", @{
            @"stage": @"native_present_replacement",
            @"name": exception.name ?: @"",
            @"reason": exception.reason ?: @""
        });
        return nil;
    }
}

UIViewController *AMCloudSyncReplacementForNativeAccountPush(
    UINavigationController *navigationController, UIViewController *controller) {
    if (![NSThread isMainThread] || !navigationController || !controller ||
        !AMCloudContainsNativeAccountController(controller, 0)) {
        return nil;
    }
    NSLog(@"[AMProjExport] Replacing native account push: %@",
          NSStringFromClass(controller.class));
    AMCloudDiagnostic(@"cloud.account.native_push_intercepted", @{
        @"navigation": AMCloudClassName(navigationController),
        @"controller": AMCloudClassName(controller)
    });
    @try {
        UIViewController *presenter = navigationController.visibleViewController ?:
            navigationController;
        AMCloudDiagnostic(@"cloud.account.native_push_dispatch", @{
            @"presenter": AMCloudClassName(presenter)
        });
        AMCloudManager *manager = [AMCloudManager shared];
        if (AMCloudIsProjectsControllerClass(presenter.class)) {
            manager.lastProjectsController = presenter;
        }
        UIViewController *account =
            [manager newAccountControllerForRoute:@"native_push"];
        AMCloudDiagnostic(@"cloud.account.native_push_replacement_ready", @{
            @"replacement": AMCloudClassName(account)
        });
        return account;
    } @catch (NSException *exception) {
        AMCloudDiagnostic(@"cloud.account.exception", @{
            @"stage": @"native_push_replacement",
            @"name": exception.name ?: @"",
            @"reason": exception.reason ?: @""
        });
        return nil;
    }
}

NSArray<UIActivity *> *AMCloudSyncUploadActivities(
    NSURL *fileURL, NSString *projectTitle, UIViewController *presenter) {
    if (!fileURL) return @[];
    AMCloudUploadActivity *activity = [AMCloudUploadActivity new];
    activity.fileURL = fileURL;
    activity.projectTitle = projectTitle.length
        ? projectTitle : fileURL.lastPathComponent.stringByDeletingPathExtension;
    activity.sourcePresenter = presenter;
    return @[activity];
}

void AMCloudSyncBeginUploadFile(NSURL *fileURL, NSString *projectTitle,
                                UIViewController *presenter) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMCloudSyncBeginUploadFile(fileURL, projectTitle, presenter);
        });
        return;
    }
    [[AMCloudManager shared] beginUploadFile:fileURL
                                       title:projectTitle
                                   presenter:presenter];
}

// ── 云空间原生列表（云端 tab 的内容） ───────────────────────────────
// 只放两样东西：云空间用量 + 我们自己的备份工程列表。AM 官方的云空间
// 内容不再出现；未开通云空间的账号只看到一句提示。
NSNotificationName const AMCloudLibraryDidChangeNotification =
    @"AMCloudLibraryDidChangeNotification";

static NSString *AMCloudProjectFormat(NSDictionary *version) {
    NSString *name = [version[@"filename"] isKindOfClass:NSString.class]
        ? version[@"filename"] : nil;
    NSString *extension = name.pathExtension.lowercaseString;
    if ([extension isEqualToString:@"xml"]) return @"XML";
    if ([extension isEqualToString:@"amproj"]) return @"AMPROJ";
    return @"备份";
}

static NSString *AMCloudProjectDownloadTitle(NSDictionary *project) {
    NSDictionary *version = [project[@"currentVersion"] isKindOfClass:NSDictionary.class]
        ? project[@"currentVersion"] : nil;
    NSString *format = AMCloudProjectFormat(version);
    if ([format isEqualToString:@"XML"]) return @"正在下载 XML";
    if ([format isEqualToString:@"AMPROJ"]) return @"正在下载项目包";
    return @"正在下载备份";
}

@interface AMCloudBackupCell : UITableViewCell
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *kindLabel;
@property(nonatomic, strong) UILabel *metadataLabel;
@property(nonatomic, strong) UILabel *formatLabel;
@property(nonatomic, strong) UIView *formatBadge;
@property(nonatomic, strong) UIImageView *fileIcon;
@property(nonatomic, strong) UIView *iconBackground;
@property(nonatomic, strong) UIView *surface;
@end

@implementation AMCloudBackupCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:identifier])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    UIView *surface = [UIView new];
    surface.backgroundColor = UIColor.whiteColor;
    surface.layer.cornerRadius = 18;
    surface.clipsToBounds = YES;
    self.surface = surface;
    surface.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:surface];

    self.iconBackground = [UIView new];
    self.iconBackground.layer.cornerRadius = 12;
    self.fileIcon = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.fileIcon.contentMode = UIViewContentModeScaleAspectFit;
    self.titleLabel = [UILabel new];
    self.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline]
        scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]];
    self.titleLabel.adjustsFontForContentSizeCategory = YES;
    self.titleLabel.textColor = [UIColor colorWithRed:0.13 green:0.14 blue:0.23 alpha:1];
    self.titleLabel.numberOfLines = 2;
    self.kindLabel = [UILabel new];
    self.kindLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote]
        scaledFontForFont:[UIFont systemFontOfSize:12]];
    self.kindLabel.adjustsFontForContentSizeCategory = YES;
    UIColor *secondary = [UIColor colorWithRed:0.45 green:0.46 blue:0.50 alpha:1];
    self.kindLabel.textColor = secondary;
    self.metadataLabel = [UILabel new];
    self.metadataLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
    self.metadataLabel.adjustsFontForContentSizeCategory = YES;
    self.metadataLabel.textColor = secondary;
    self.formatBadge = [UIView new];
    self.formatLabel = [UILabel new];
    self.formatLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2]
        scaledFontForFont:[UIFont systemFontOfSize:9 weight:UIFontWeightMedium]];
    self.formatLabel.adjustsFontForContentSizeCategory = YES;
    self.formatLabel.textColor = secondary;
    self.formatLabel.textAlignment = NSTextAlignmentCenter;
    [self.formatLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                   forAxis:UILayoutConstraintAxisHorizontal];
    UIImageView *chevron = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"chevron.right"]];
    chevron.tintColor = UIColor.tertiaryLabelColor;
    chevron.contentMode = UIViewContentModeScaleAspectFit;
    for (UIView *view in @[self.iconBackground, self.titleLabel, self.kindLabel,
                          self.metadataLabel, self.formatBadge, chevron]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [surface addSubview:view];
    }
    self.fileIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [self.iconBackground addSubview:self.fileIcon];
    self.formatLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.formatBadge addSubview:self.formatLabel];
    [NSLayoutConstraint activateConstraints:@[
        [surface.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:5],
        [surface.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-5],
        [surface.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
        [surface.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
        [surface.heightAnchor constraintGreaterThanOrEqualToConstant:80],
        [self.iconBackground.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:14],
        [self.iconBackground.centerYAnchor constraintEqualToAnchor:surface.centerYAnchor],
        [self.iconBackground.widthAnchor constraintEqualToConstant:42],
        [self.iconBackground.heightAnchor constraintEqualToConstant:42],
        [self.fileIcon.centerXAnchor constraintEqualToAnchor:self.iconBackground.centerXAnchor],
        [self.fileIcon.centerYAnchor constraintEqualToAnchor:self.iconBackground.centerYAnchor],
        [self.fileIcon.widthAnchor constraintEqualToConstant:23],
        [self.fileIcon.heightAnchor constraintEqualToConstant:23],
        [self.titleLabel.leadingAnchor constraintEqualToAnchor:self.iconBackground.trailingAnchor constant:12],
        [self.titleLabel.topAnchor constraintEqualToAnchor:surface.topAnchor constant:12],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:self.formatBadge.leadingAnchor constant:-8],
        [self.kindLabel.leadingAnchor constraintEqualToAnchor:self.titleLabel.leadingAnchor],
        [self.kindLabel.topAnchor constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:4],
        [self.kindLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-10],
        [self.metadataLabel.leadingAnchor constraintEqualToAnchor:self.titleLabel.leadingAnchor],
        [self.metadataLabel.topAnchor constraintEqualToAnchor:self.kindLabel.bottomAnchor constant:3],
        [self.metadataLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-10],
        [self.metadataLabel.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-12],
        [self.formatBadge.topAnchor constraintEqualToAnchor:surface.topAnchor constant:14],
        [self.formatBadge.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-14],
        [self.formatBadge.heightAnchor constraintGreaterThanOrEqualToConstant:16],
        [self.formatLabel.leadingAnchor constraintEqualToAnchor:self.formatBadge.leadingAnchor constant:5],
        [self.formatLabel.trailingAnchor constraintEqualToAnchor:self.formatBadge.trailingAnchor constant:-5],
        [self.formatLabel.topAnchor constraintEqualToAnchor:self.formatBadge.topAnchor constant:1],
        [self.formatLabel.bottomAnchor constraintEqualToAnchor:self.formatBadge.bottomAnchor constant:-1],
        [chevron.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-14],
        [chevron.centerYAnchor constraintEqualToAnchor:self.kindLabel.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:7],
        [chevron.heightAnchor constraintEqualToConstant:12],
    ]];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    return self;
}
- (void)setHighlighted:(BOOL)highlighted animated:(BOOL)animated {
    [super setHighlighted:highlighted animated:animated];
    self.surface.backgroundColor = highlighted ? [UIColor colorWithWhite:0.98 alpha:1]
                                              : UIColor.whiteColor;
}
@end

@interface AMCloudLibraryView () <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic, strong) UITableView *tableView;
@property(nonatomic, strong) UIRefreshControl *refreshControl;
@property(nonatomic, strong) NSArray<NSDictionary *> *projects;
@property(nonatomic, strong) NSDictionary *usage;
@property(nonatomic, strong) UILabel *quotaValueLabel;
@property(nonatomic, strong) UILabel *quotaCaptionLabel;
@property(nonatomic, strong) UIView *quotaBarFill;
@property(nonatomic, strong) NSLayoutConstraint *quotaBarFillWidth;
@property(nonatomic, strong) UILabel *stateLabel;
@property(nonatomic, strong) UILabel *backupCountLabel;
@property(nonatomic) BOOL loading;
@property(nonatomic) BOOL contentLoaded;
@property(nonatomic) CFTimeInterval lastSuccessfulLoad;
@end

@implementation AMCloudLibraryView

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.965 alpha:1];
    self.projects = @[];
    self.usage = @{};
    [self buildHeader];
    [self buildTable];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(handleLibraryDidChange:)
            name:AMCloudLibraryDidChangeNotification object:nil];
    return self;
}

- (void)buildHeader {
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = UIColor.whiteColor;
    card.layer.cornerRadius = 18;
    card.clipsToBounds = YES;
    [self addSubview:card];

    UILabel *caption = [UILabel new];
    caption.translatesAutoresizingMaskIntoConstraints = NO;
    caption.text = @"云空间";
    caption.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    UIColor *secondary = [UIColor colorWithRed:0.45 green:0.46 blue:0.50 alpha:1];
    caption.textColor = secondary;

    UILabel *value = [UILabel new];
    value.translatesAutoresizingMaskIntoConstraints = NO;
    value.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = 0.75;
    value.textColor = [UIColor colorWithRed:0.13 green:0.14 blue:0.23 alpha:1];
    value.text = @"--";
    self.quotaValueLabel = value;

    UIView *track = [UIView new];
    track.translatesAutoresizingMaskIntoConstraints = NO;
    track.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1];
    track.layer.cornerRadius = 2;
    track.clipsToBounds = YES;

    self.quotaBarFill = [UIView new];
    self.quotaBarFill.translatesAutoresizingMaskIntoConstraints = NO;
    self.quotaBarFill.backgroundColor = AMCloudBrandColor();
    self.quotaBarFill.layer.cornerRadius = 3;
    [track addSubview:self.quotaBarFill];

    UILabel *caption2 = [UILabel new];
    caption2.translatesAutoresizingMaskIntoConstraints = NO;
    caption2.font = [UIFont systemFontOfSize:11];
    caption2.textColor = secondary;
    self.quotaCaptionLabel = caption2;

    UIButton *upload = [UIButton buttonWithType:UIButtonTypeSystem];
    upload.translatesAutoresizingMaskIntoConstraints = NO;
    [upload setTitle:@"上传备份" forState:UIControlStateNormal];
    upload.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [upload setTitleColor:[UIColor colorWithRed:0.04 green:0.47 blue:0.44 alpha:1]
                forState:UIControlStateNormal];
    upload.accessibilityLabel = @"上传备份";
    [upload addTarget:self action:@selector(onUpload) forControlEvents:UIControlEventTouchUpInside];

    UIView *uploadFill = [UIView new];
    uploadFill.translatesAutoresizingMaskIntoConstraints = NO;
    uploadFill.backgroundColor = [AMCloudBrandColor() colorWithAlphaComponent:0.08];
    uploadFill.layer.cornerRadius = 10;
    uploadFill.userInteractionEnabled = NO;
    for (UIView *view in @[caption, value, track, caption2, uploadFill, upload]) [card addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.topAnchor
                                       constant:12],
        [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
        [card.heightAnchor constraintEqualToConstant:104],

        [caption.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [caption.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [upload.topAnchor constraintEqualToAnchor:card.topAnchor constant:8],
        [upload.heightAnchor constraintEqualToConstant:44],
        [upload.widthAnchor constraintEqualToConstant:92],
        [upload.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        // 视觉色块收薄，按钮仍保留 44pt 的完整点击范围。
        [uploadFill.leadingAnchor constraintEqualToAnchor:upload.leadingAnchor],
        [uploadFill.trailingAnchor constraintEqualToAnchor:upload.trailingAnchor],
        [uploadFill.topAnchor constraintEqualToAnchor:upload.topAnchor constant:6],
        [uploadFill.bottomAnchor constraintEqualToAnchor:upload.bottomAnchor constant:-6],

        [value.topAnchor constraintEqualToAnchor:card.topAnchor constant:36],
        [value.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [value.trailingAnchor constraintLessThanOrEqualToAnchor:upload.leadingAnchor constant:-8],

        [track.topAnchor constraintEqualToAnchor:card.topAnchor constant:72],
        [track.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [track.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [track.heightAnchor constraintEqualToConstant:4],

        [caption2.topAnchor constraintEqualToAnchor:card.topAnchor constant:84],
        [caption2.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [caption2.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
    ]];
    self.quotaBarFillWidth = [self.quotaBarFill.widthAnchor constraintEqualToConstant:0];
    self.quotaBarFillWidth.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [self.quotaBarFill.leadingAnchor constraintEqualToAnchor:track.leadingAnchor],
        [self.quotaBarFill.topAnchor constraintEqualToAnchor:track.topAnchor],
        [self.quotaBarFill.bottomAnchor constraintEqualToAnchor:track.bottomAnchor],
    ]];
}

- (void)buildTable {
    UILabel *heading = [UILabel new];
    heading.text = @"云端备份";
    heading.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    heading.textColor = [UIColor colorWithRed:0.13 green:0.14 blue:0.23 alpha:1];
    UILabel *count = [UILabel new];
    count.font = [UIFont systemFontOfSize:12];
    count.textColor = [UIColor colorWithRed:0.45 green:0.46 blue:0.50 alpha:1];
    self.backupCountLabel = count;
    for (UILabel *label in @[heading, count]) {
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:label];
    }
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    table.translatesAutoresizingMaskIntoConstraints = NO;
    table.dataSource = self;
    table.delegate = self;
    table.rowHeight = UITableViewAutomaticDimension;
    table.estimatedRowHeight = 90;
    table.alwaysBounceVertical = YES;
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.tableFooterView = [UIView new];
    table.backgroundColor = UIColor.clearColor;
    [self addSubview:table];
    self.tableView = table;

    UILabel *state = [UILabel new];
    state.translatesAutoresizingMaskIntoConstraints = NO;
    state.textAlignment = NSTextAlignmentCenter;
    state.numberOfLines = 0;
    state.font = [UIFont systemFontOfSize:15];
    state.textColor = UIColor.secondaryLabelColor;
    state.text = @"正在加载云空间…";
    [self addSubview:state];
    self.stateLabel = state;

    UIRefreshControl *refresh = [UIRefreshControl new];
    [refresh addTarget:self action:@selector(reload) forControlEvents:UIControlEventValueChanged];
    [table addSubview:refresh];
    self.refreshControl = refresh;

    [NSLayoutConstraint activateConstraints:@[
        [table.topAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.topAnchor
                                        constant:152],
        [table.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
        [table.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
        [table.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [heading.topAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.topAnchor constant:132],
        [heading.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
        [count.centerYAnchor constraintEqualToAnchor:heading.centerYAnchor],
        [count.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20],
        [state.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [state.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [state.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor
                                                        constant:24],
    ]];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)handleLibraryDidChange:(NSNotification *)notification {
    (void)notification;
    [self reloadAndScrollTop];
}

- (void)reloadAndScrollTop {
    [self reload];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.projects.count) {
            [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]
                                  atScrollPosition:UITableViewScrollPositionTop animated:YES];
        }
    });
}

- (void)reload {
    if (self.loading) return;
    AMCloudManager *manager = self.manager;
    if (!manager) return;
    NSString *requestToken = nil;
    uint64_t requestGeneration = 0;
    AMCloudReadAuthContext(&requestToken, &requestGeneration, NULL);
    self.loading = YES;
    [manager.client loadProjects:^(NSDictionary *data, NSError *error) {
        self.loading = NO;
        [self.refreshControl endRefreshing];
        // 缓存只在同一登录代际内复用，旧请求不能覆盖退出或切号后的界面。
        if (!AMCloudAuthMatches(requestToken, requestGeneration)) return;
        if (error) {
            if (!self.contentLoaded) {
                self.stateLabel.text = @"云空间加载失败，请下拉重试";
                self.quotaCaptionLabel.text = @"连接失败";
                self.tableView.hidden = NO;
            }
            return;
        }
        self.projects = [data[@"projects"] isKindOfClass:NSArray.class]
            ? data[@"projects"] : @[];
        self.usage = [data[@"usage"] isKindOfClass:NSDictionary.class]
            ? data[@"usage"] : @{};
        self.contentLoaded = YES;
        self.lastSuccessfulLoad = CACurrentMediaTime();
        [self applyUsage];
        [self.tableView reloadData];
    }];
}

- (void)refreshForPresentation {
    if (!self.contentLoaded || CACurrentMediaTime() - self.lastSuccessfulLoad >= 30)
        [self reload];
}

- (void)applyUsage {
    long long used = [self.usage[@"usedBytes"] longLongValue];
    long long quota = [self.usage[@"quotaBytes"] longLongValue];
    self.backupCountLabel.text = [NSString stringWithFormat:@"%lu 个备份",
        (unsigned long)self.projects.count];
    if (quota <= 0) {
        self.backupCountLabel.text = @"";
        self.quotaValueLabel.attributedText = nil;
        self.quotaValueLabel.text = @"未开通";
        self.quotaCaptionLabel.text = @"当前账号未开通云空间";
        self.quotaBarFillWidth.constant = 0;
        self.projects = @[];
        self.stateLabel.text = @"当前账号未开通云空间";
        self.stateLabel.hidden = NO;
        self.tableView.hidden = YES;
        return;
    }
    NSMutableAttributedString *summary = [[NSMutableAttributedString alloc]
        initWithString:AMCloudByteText(used) attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: [UIColor colorWithRed:0.13 green:0.14 blue:0.23 alpha:1]}];
    [summary appendAttributedString:[[NSAttributedString alloc]
        initWithString:[NSString stringWithFormat:@" / %@", AMCloudByteText(quota)] attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:13],
            NSForegroundColorAttributeName: [UIColor colorWithRed:0.45 green:0.46 blue:0.50 alpha:1]}]];
    self.quotaValueLabel.attributedText = summary;
    self.quotaCaptionLabel.text = [NSString stringWithFormat:@"可用 %@",
        AMCloudByteText(quota > used ? quota - used : 0)];
    CGFloat ratio = quota > 0 ? MIN(1.0, (double)used / (double)quota) : 0;
    CGFloat trackWidth = MAX(0, CGRectGetWidth(self.bounds) - 64);
    self.quotaBarFillWidth.constant = trackWidth * ratio;
    self.tableView.hidden = NO;
    self.stateLabel.text = @"还没有备份工程\n点右上角「上传备份」上传一个";
    self.stateLabel.hidden = self.projects.count > 0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // 预取时视图尚未挂载；进度条应在拿到真实宽度后更新。
    long long quota = [self.usage[@"quotaBytes"] longLongValue];
    CGFloat ratio = quota > 0 ? MIN(1.0, (double)[self.usage[@"usedBytes"] longLongValue] / quota) : 0;
    CGFloat width = MAX(0, CGRectGetWidth(self.bounds) - 64) * ratio;
    if (fabs(self.quotaBarFillWidth.constant - width) > 0.5)
        self.quotaBarFillWidth.constant = width;
}

- (void)onUpload {
    extern BOOL AMProjStartSelfCloudUpload(void);
    if (!AMProjStartSelfCloudUpload()) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"无法开始上传"
            message:@"请回到项目页再试一次" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleCancel handler:nil]];
        [AMCloudTopController(nil) presentViewController:alert animated:YES completion:nil];
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.projects.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"AMCloudLibraryCell";
    AMCloudBackupCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[AMCloudBackupCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:identifier];
    }
    NSDictionary *project = self.projects[(NSUInteger)indexPath.row];
    NSString *title = [project[@"title"] isKindOfClass:NSString.class]
        ? project[@"title"] : @"未命名工程";
    cell.titleLabel.text = title;
    NSDictionary *version = [project[@"currentVersion"] isKindOfClass:NSDictionary.class]
        ? project[@"currentVersion"] : nil;
    long long size = [version[@"sizeBytes"] longLongValue];
    double created = [version[@"createdAt"] doubleValue];
    NSString *dateText = created > 0
        ? [NSDateFormatter localizedStringFromDate:
            [NSDate dateWithTimeIntervalSince1970:created]
                                        dateStyle:NSDateFormatterMediumStyle
                                        timeStyle:NSDateFormatterShortStyle] : @"";
    NSString *format = AMCloudProjectFormat(version);
    BOOL XML = [format isEqualToString:@"XML"];
    NSString *kind = XML ? @"仅工程" : [format isEqualToString:@"AMPROJ"] ? @"项目包" : @"备份";
    UIColor *tint = [UIColor colorWithRed:0.34 green:0.36 blue:0.44 alpha:1];
    cell.iconBackground.backgroundColor = [UIColor colorWithRed:0.945 green:0.95 blue:0.965 alpha:1];
    cell.fileIcon.tintColor = tint;
    cell.fileIcon.image = [UIImage systemImageNamed:[format isEqualToString:@"AMPROJ"]
        ? @"shippingbox" : @"doc.text"];
    cell.formatLabel.text = version ? format : @"";
    cell.formatBadge.hidden = !version;
    cell.kindLabel.text = version
        ? [NSString stringWithFormat:@"%@ · v%@", AMCloudByteText(size), version[@"versionNumber"] ?: @1]
        : @"尚未上传备份";
    cell.metadataLabel.text = version ? dateText : @"";
    cell.accessibilityLabel = [@[title, kind, format, cell.kindLabel.text ?: @"", cell.metadataLabel.text ?: @""]
        componentsJoinedByString:@"，"];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ((NSUInteger)indexPath.row >= self.projects.count) return;
    [self.manager downloadAndImportProject:self.projects[(NSUInteger)indexPath.row]
                                 presenter:AMCloudTopController(nil)];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ((NSUInteger)indexPath.row >= self.projects.count) return nil;
    NSDictionary *project = self.projects[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *more = [UIContextualAction contextualActionWithStyle:
        UIContextualActionStyleNormal title:@"更多"
        handler:^(__unused UIContextualAction *action, __unused UIView *view,
                  void (^completion)(BOOL)) {
        completion(YES);
        [weakSelf.manager showActionsForProject:project presenter:AMCloudTopController(nil)];
    }];
    more.backgroundColor = [UIColor colorWithWhite:0.55 alpha:1];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:
        UIContextualActionStyleDestructive title:@"删除"
        handler:^(__unused UIContextualAction *action, __unused UIView *view,
                  void (^completion)(BOOL)) {
        completion(YES);
        [weakSelf.manager showActionsForProject:project presenter:AMCloudTopController(nil)];
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove, more]];
}

@end

