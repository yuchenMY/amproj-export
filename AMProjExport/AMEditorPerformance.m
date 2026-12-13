// 猫鹤 AM · 编辑器预览与分段预渲染引擎（v22）
// 核心保证：
// 1. 严格隔离导出（ShareVC / highQualityRendering / renderMode != preview 100% 原生透传，成片画质与错误上报零改动）。
// 2. 安全子类 Hook（class_addMethod + class_replaceMethod + isKindOfClass 校验），绝不污染 UIViewController/AVAsset 等基类。
// 3. 局部脏区失效同锁推进 generation 并重标保留区间，彻底阻断旧在途渲染/延迟编码写回旧画面。
// 4. 拖动只合并请求，始终保留原合成倍率。播放和定格复用原生尺寸的精确帧。
// 5. 零 CVPixelBufferPool 滞留 + Metal GPU 完成同步（v18/v19）：对每个 AMCompositorMetal 独立绑定其专属 MTLCommandQueue 提交 GPU Blit 到私有共享 MTLBuffer，待 GPU 完成回调后再解码入库；无法同步时严格 fail-closed 拒入库。
// 6. 彻底修复 AUDIT-08：真实手势结束清理与暂停态高清恢复解耦，拖动结束紧接播放不残留 gInteracting / gTimelineFastScrolling。
// 7. 退后台同步推进前台纪元、调度序号与缓存版本；自动续播严格受控，尊重所有用户/外设/切后台/片尾暂停。
// 8. v11-v19 闭合预渲染归属丢标、换项归零误 seek、后台重建来源校验、完备输出依赖指纹 amfc_v2、权威 XML 识别与非编辑画布保护。
// 9. 播放时不切换合成倍率。缓存覆盖率按工程帧率统计，不参与清晰度决策。
//    - 抑制磁盘恢复期 pre.start 并发抢跑（gDiskRestoreInFlight 让位握手），并在 mem>600MB 时将恢复上限收紧至 48MB 保片头；
//    - cache.park 80MB 截留强制 Tier 0 保片头 0..3s 连续锚点帧；
//    - 多工程有界磁盘快照池 snap_<fp16>.bin（最多 4 工程 / 总计 <=220MB mtime LRU，兼容读旧 snapshot_v2.bin 并自动迁移清理）；
//    - 补齐 Metal (comp, q) 二元组去重日志与 cacheBar.draw 动态覆盖追踪（每会话 <=8 条）。

#import "AMEditorPerformance.h"
#import "AMProjBetaDiagnostics.h"

#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <compression.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdatomic.h>
#import <sys/stat.h>
#import <sys/time.h>

static BOOL AMEditorPerfRuntimeIsBuild865(void) {
    static BOOL is865 = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *ver = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        is865 = [ver isKindOfClass:NSString.class] && [ver isEqualToString:@"865"];
    });
    return is865;
}

static _Atomic uint64_t gAuditMemoryFootprintOverrideBytes = 0;

static uint64_t AMEditorPerfMemoryFootprintBytes(void) {
    uint64_t overrideBytes = atomic_load(&gAuditMemoryFootprintOverrideBytes);
    if (overrideBytes > 0) {
        return overrideBytes;
    }
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.phys_footprint;
    }
    return 0;
}

// MARK: - 缓存帧节点（LZ4 压缩 + 720px 高清预览 + Cost-Aware 智能保活）

@interface AMCachedPreviewFrame : NSObject
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) size_t width;
@property (nonatomic, assign) size_t height;
@property (nonatomic, assign) size_t rawBytes;
@property (nonatomic, assign) BOOL compressed;
@property (nonatomic, assign) BOOL isDraftQuality;
@property (nonatomic, assign) BOOL fromRestoredSnapshot;
@property (nonatomic, assign) BOOL fromPreRender;
@property (nonatomic, strong) NSData *payload;
@property (nonatomic, assign) uint64_t lastUseSeq;
@property (nonatomic, assign) float renderCostMS;
@end

@implementation AMCachedPreviewFrame
@end

// MARK: - 渲染请求关联票据（捕获发起瞬间的版本、纪元与生产合成器 Metal 队列快照）

@interface AMCompositorMetalBinding : NSObject
@property (nonatomic, assign) int mode; // 0=unknown, 1=metal, -1=cpu/fallback
@property (nonatomic, weak, nullable) id<MTLCommandQueue> queue;
@property (nonatomic, weak, nullable) id<MTLDevice> device;
@property (nonatomic, copy, nullable) NSString *implName;
@end

@implementation AMCompositorMetalBinding
@end

@interface AMPreviewRequestTag : NSObject
@property (nonatomic, assign) uint64_t sessionID;
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) uint64_t preRenderToken;
@property (nonatomic, assign) uint64_t foregroundEpoch;
@property (nonatomic, assign) uint64_t scaleEpoch;
@property (nonatomic, assign) CFTimeInterval startedAt;
@property (nonatomic, assign) BOOL isDraft;
@property (nonatomic, assign) BOOL isPreRender;
@property (nonatomic, assign) BOOL tracksOrigInstr;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> metalQueue;
@property (nonatomic, strong, nullable) id<MTLDevice> metalDevice;
@property (nonatomic, assign) int metalMode;
@end

@implementation AMPreviewRequestTag
@end

// [GEMINI-AUDIT-01] 首次接收时固定的不可升级出生票据（排队重放绝不升级 generation）
@interface AMRequestIngressTicket : NSObject
@property (nonatomic, assign) uint64_t sessionID;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) uint64_t preRenderToken;
@property (nonatomic, assign) uint64_t foregroundEpoch;
@property (nonatomic, assign) BOOL isPreRender;
@end

@implementation AMRequestIngressTicket
@end

// v16: 播放/拖动期间延迟的 VideoManager file:// duration 完成回调封装（有界队列，绝不丢回调）
@interface AMDeferredDurationLoad : NSObject
@property (nonatomic, copy) void (^handler)(void);
@property (nonatomic, assign) uint64_t sessionID;
@property (nonatomic, copy) NSString *filename;
@end

@implementation AMDeferredDurationLoad
@end

// v17: 强输出依赖指纹绑定的不可变预渲染帧停靠快照（仅纯 NSData 与标量，绝不持有 AVPlayer/UIView/CVPixelBuffer）
@interface AMParkedFrameSnapshot : NSObject
@property (nonatomic, copy) NSString *fingerprint;
@property (nonatomic, copy) NSString *xmlPath;
@property (nonatomic, copy) NSString *xmlSHA256;
@property (nonatomic, copy) NSString *cloudDigest;
@property (nonatomic, copy) NSString *rendererDigest;
@property (nonatomic, copy) NSString *depDigest;
@property (nonatomic, copy) NSString *xmlDepsDigest;
@property (nonatomic, copy) NSArray<NSString *> *depPaths;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *avTrackPaths;
@property (nonatomic, assign) double fps;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) CGSize renderSize;
@property (nonatomic, assign) uint64_t totalBytes;
@property (nonatomic, copy) NSDictionary<NSNumber *, AMCachedPreviewFrame *> *frames;
@end

@implementation AMParkedFrameSnapshot
@end

static const void *kAMRequestTagAssocKey = &kAMRequestTagAssocKey;
static const void *kAMRequestIngressTicketKey = &kAMRequestIngressTicketKey;
static const void *kAMTimelineCacheBarAssocKey = &kAMTimelineCacheBarAssocKey;
static const void *kAMInstrBaseScaleAssocKey = &kAMInstrBaseScaleAssocKey;
static const void *kAMDraftSourceCompKey = &kAMDraftSourceCompKey;
static const void *kAMObjectOwnerSessionAssocKey = &kAMObjectOwnerSessionAssocKey;
static const void *kAMCompositorMetalBindingKey = &kAMCompositorMetalBindingKey;
static const void *kAMProjectAuthoritativeXMLPathKey = &kAMProjectAuthoritativeXMLPathKey;
static const void *kAMProjectAuthXMLShortDurKey = &kAMProjectAuthXMLShortDurKey;
static _Atomic BOOL gSessionCacheBarDrawLogged = false;
static _Atomic int32_t gSessionCacheBarDrawLogCount = 0;
static _Atomic int64_t gSessionCacheBarLastLoggedTotal = -1;
static _Atomic BOOL gSessionCacheBarReached15Logged = false;
static const int32_t kAMCacheBarMaxDrawLogsPerSession = 8;
static void AMEditorPerfTraceEvent(NSString *eventName, NSString * _Nullable extraDetail);

// MARK: - AE 风格时间线缓存进度条（翡翠绿高清缓存 #22E58B + 天青流畅缓存 #38BDF8）

@interface AMTimelineCacheBarView : UIView
@property (nonatomic, assign) double durationSeconds;
@property (nonatomic, assign) double fps;
@property (nonatomic, copy) NSArray<NSNumber *> *cachedFrames;
@property (nonatomic, copy) NSArray<NSNumber *> *draftCachedFrames;
@end

@implementation AMTimelineCacheBarView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.clipsToBounds = YES;
        self.layer.drawsAsynchronously = YES;
    }
    return self;
}

static void AMTimelineCacheBarDrawSegments(CGContextRef ctx,
                                           NSArray<NSNumber *> *frames,
                                           double totalFrames,
                                           CGFloat w,
                                           CGFloat h,
                                           CGColorRef color) {
    if (!frames.count) return;
    NSArray<NSNumber *> *sorted = [frames sortedArrayUsingSelector:@selector(compare:)];
    CGContextSetFillColorWithColor(ctx, color);
    int64_t segStart = -1;
    int64_t segEnd = -1;
    NSUInteger count = sorted.count;
    for (NSUInteger i = 0; i <= count; i++) {
        int64_t f = (i < count) ? sorted[i].longLongValue : -100;
        if (segStart < 0) {
            if (i < count) {
                segStart = f;
                segEnd = f;
            }
            continue;
        }
        if (i < count && f <= segEnd + 2) {
            segEnd = f;
            continue;
        }
        CGFloat x0 = (CGFloat)(MAX(0.0, (double)segStart / totalFrames) * w);
        CGFloat x1 = (CGFloat)(MIN(1.0, (double)(segEnd + 1) / totalFrames) * w);
        CGFloat segW = MAX(2.5, x1 - x0);
        CGContextFillRect(ctx, CGRectMake(x0, 0.5, MIN(segW, w - x0), MAX(1.5, h - 1.0)));
        if (i < count) {
            segStart = f;
            segEnd = f;
        }
    }
}

- (void)drawRect:(CGRect)rect {
    if (self.durationSeconds <= 0.05 || self.fps <= 0.5 ||
        (!self.cachedFrames.count && !self.draftCachedFrames.count)) {
        return;
    }
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGFloat w = CGRectGetWidth(rect);
    CGFloat h = CGRectGetHeight(rect);
    if (w < 8.0 || h < 1.0) return;

    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.0 alpha:0.40].CGColor);
    CGContextFillRect(ctx, rect);

    double totalFrames = MAX(1.0, self.durationSeconds * self.fps);
    // 先绘流畅播放缓存（亮天青），再叠绘高清/预渲染缓存（AE 翡翠绿）
    AMTimelineCacheBarDrawSegments(
        ctx, self.draftCachedFrames, totalFrames, w, h,
        [UIColor colorWithRed:0x38 / 255.0 green:0xBD / 255.0 blue:0xF8 / 255.0 alpha:0.85].CGColor);
    AMTimelineCacheBarDrawSegments(
        ctx, self.cachedFrames, totalFrames, w, h,
        [UIColor colorWithRed:0x22 / 255.0 green:0xE5 / 255.0 blue:0x8B / 255.0 alpha:0.96].CGColor);
    NSUInteger hqCount = self.cachedFrames.count;
    NSUInteger drfCount = self.draftCachedFrames.count;
    int64_t totalCount = (int64_t)(hqCount + drfCount);
    int32_t loggedCount = atomic_load(&gSessionCacheBarDrawLogCount);
    if (loggedCount < kAMCacheBarMaxDrawLogsPerSession) {
        BOOL firstDraw = !atomic_load(&gSessionCacheBarDrawLogged);
        int64_t lastTotal = atomic_load(&gSessionCacheBarLastLoggedTotal);
        BOOL crossed15 = (!atomic_load(&gSessionCacheBarReached15Logged) && totalCount >= 15);
        BOOL bigDelta = (lastTotal >= 0 && llabs(totalCount - lastTotal) >= 40);
        if (firstDraw || crossed15 || bigDelta) {
            atomic_store(&gSessionCacheBarDrawLogged, true);
            if (totalCount >= 15) {
                atomic_store(&gSessionCacheBarReached15Logged, true);
            }
            atomic_store(&gSessionCacheBarLastLoggedTotal, totalCount);
            int32_t seq = atomic_fetch_add(&gSessionCacheBarDrawLogCount, 1) + 1;
            AMEditorPerfTraceEvent(@"cacheBar.draw",
                                   [NSString stringWithFormat:@"w=%.0f h=%.1f hq=%lu drf=%lu n=%d",
                                    (double)w, (double)h,
                                    (unsigned long)hqCount,
                                    (unsigned long)drfCount,
                                    seq]);
        }
    }
}

@end

// MARK: - 全局状态与锁（严格锁序：gCacheLock 与 gLiveStateLock 绝不交叉嵌套！）

static os_unfair_lock gCacheLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gLiveStateLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gInstrScaleLock = OS_UNFAIR_LOCK_INIT;

static _Atomic BOOL gAppInForeground = true;
static _Atomic uint64_t gAppForegroundEpoch = 1;
static _Atomic BOOL gEditorActive = false;
static _Atomic BOOL gInteracting = false;
static _Atomic BOOL gTimelineFastScrolling = false;
static _Atomic BOOL gEditingParameter = false;
static _Atomic BOOL gExportActive = false;
static _Atomic BOOL gBypassCacheForNextRefresh = false;
static _Atomic BOOL gUserWantsPlayingFast = false;

// 快筛镜像（权威值由 gCacheLock 内的 gProjectSessionID / gCacheGenerationLocked / gPreRenderCancelTokenLocked 维护）
static _Atomic uint64_t gProjectSessionIDFast = 1;
static _Atomic uint64_t gCacheGenerationFast = 1;
static _Atomic uint64_t gPreRenderCancelTokenFast = 1;

static _Atomic int32_t gPendingEncodes = 0;
static _Atomic int32_t gActiveLiveRenders = 0;

// 性能诊断统计
static _Atomic uint64_t gStatCacheHits = 0;
// Playback-only counters, excluding interactive scrubs and paused display.
static _Atomic uint64_t gPlayHits = 0, gPlayMisses = 0, gPlayPreHits = 0, gPlayRestoredHits = 0;
static _Atomic uint64_t gRejectedFrameSizes = 0;
static _Atomic uint64_t gPreRenderCapacityToken = 0;
static _Atomic uint64_t gPlaybackReadbackSkips = 0;
static _Atomic uint64_t gDirectDecodes = 0;
static _Atomic(double) gCachePressureUntil = 0;
static _Atomic uint64_t gStatCacheMisses = 0;
static _Atomic uint64_t gStatCancelledScrub = 0;
static _Atomic uint64_t gStatPreRendered = 0;
static _Atomic uint64_t gStatPreRenderStored = 0;
static _Atomic uint64_t gStatPreRenderRejected = 0;
static _Atomic uint64_t gStatBgRebuildResumed = 0;
static _Atomic uint64_t gStatDraftApplied = 0;
static _Atomic uint64_t gStatInvalidatedFrames = 0;
static _Atomic uint64_t gStatMetalRenderCount = 0;
static _Atomic uint64_t gStatMetalRenderTotalUS = 0;
static _Atomic uint64_t gStatCacheBarLastCount = 0;
static _Atomic uint64_t gStatCacheMutationSeq = 0;
static _Atomic uint64_t gStatCacheBarLastMutSeq = 0;
static _Atomic uint64_t gStatErrorRecovered = 0;
static _Atomic uint64_t gStatStallRecovered = 0;
static _Atomic uint64_t gStatPoolFastCopy = 0;
static _Atomic int32_t gConsecutivePreviewFrameErrors = 0;

// 缓存字典与权威版本（仅在 gCacheLock 保护下读写）
static NSMutableDictionary<NSNumber *, AMCachedPreviewFrame *> *gFrameCache = nil;
static uint64_t gCacheBytesUsed = 0;
static uint64_t gCacheAccessSeq = 0;
static uint64_t gProjectSessionID = 1;
static uint64_t gCacheGenerationLocked = 1;
static uint64_t gPreRenderCancelTokenLocked = 1;
static double gCachedFPS = 30.0;
static double gCachedDurationSec = 0.0;
static CGSize gCachedRenderSize = {0, 0};
static int gDetectedScaleMode = 0; // 0=unknown, 1=float+double, 2=float+float, 3=double+double

// v17: 强输出依赖指纹与跨退出同工程缓存保留状态（全部严格在 gCacheLock 保护下读写，绝不与 gLiveStateLock 嵌套）
static NSString *gActiveProjectFingerprint = nil;
static NSString *gActiveProjectXMLName = nil;
static NSString *gActiveProjectXMLPath = nil;
static NSString *gActiveProjectBaselineXMLHash = nil;
static NSString *gActiveProjectCloudDigest = nil;
static NSString *gActiveProjectRendererDigest = nil;
static NSString *gActiveProjectDepDigest = nil;
static NSArray<NSString *> *gActiveProjectDepPaths = nil;
static NSString *gActiveProjectXMLDepsDigest = nil;
static NSDictionary<NSString *, NSString *> *gActiveProjectAVTrackPaths = nil;
static NSUInteger gActiveProjectEffectCount = 0;
static NSString *gLastObservedCloudEffectsDigest = nil;
static uint64_t gSessionBaseGeneration = 0;
static BOOL gSessionEditedSinceBaseline = NO;
static BOOL gSessionSnapshotRestored = NO;
static BOOL gSessionFingerprintResolveScheduled = NO;
static uint64_t gSessionFingerprintAttemptSeq = 0;
static int gSessionFingerprintRetryCount = 0;
static CFTimeInterval gLastFingerprintFailAt = 0.0;
static const int kAMMaxFingerprintAttemptsPerSession = 6;
static BOOL gSessionCurrentItemIsPlaceholder = NO;
static BOOL gSessionHasHydratedRealItem = NO;
static double gSessionPlaceholderDur = 0.0;
static CGSize gSessionPlaceholderSize = {0, 0};
static BOOL gSessionCacheBarAttachLogged = NO;
static BOOL gSessionCacheBarMissLogged = NO;
static AMParkedFrameSnapshot *gParkedCacheSnapshot = nil;
static NSString *gAuditProjectLibraryDirOverride = nil;
static NSString *gAuditDiskCacheDirOverride = nil;
static NSString *gAuditRendererIdentityOverride = nil;
static BOOL gAuditCloudEffectsStateProviderSet = NO;
static NSDictionary<NSString *, id> * _Nullable (^gAuditCloudEffectsStateProvider)(void) = nil;
static const double kAMStartupPlaceholderMaxDur = 0.25;
static _Atomic uint64_t gStatDeferredDurationLoads = 0;
static _Atomic uint64_t gStatRestoredFrames = 0;
static _Atomic uint64_t gStatMetalSyncBlits = 0;
static _Atomic uint64_t gStatMetalSyncDrops = 0;

// v20: 磁盘恢复并发让位标志与内存限流常量（独立叶锁原子同步计数与布尔标志，绝不嵌套 gCacheLock/gLiveStateLock）
static os_unfair_lock gDiskRestoreFlagLock = OS_UNFAIR_LOCK_INIT;
static _Atomic BOOL gDiskRestoreInFlight = false;
static int32_t gDiskRestoreInFlightCount = 0;
static _Atomic BOOL gPreRenderDeferredForDiskRestore = false;
static _Atomic BOOL gPreRenderDiskRestoreWaitLogged = false;
static const uint64_t kAMRestoreTightMemThreshold = 600ULL * 1024ULL * 1024ULL;
static const uint64_t kAMRestoreTightMaxBytes     = 48ULL * 1024ULL * 1024ULL;

// v20: 多工程有界磁盘快照池（snap_<fp16>.bin，最多 4 工程、总上限 220MB，叶锁保护最近写入路径）
static os_unfair_lock gDiskSnapPathLock = OS_UNFAIR_LOCK_INIT;
static NSString *gLastWrittenDiskSnapshotPath = nil;
static const NSUInteger kAMDiskSnapshotPoolMaxProjects   = 4;
static const uint64_t   kAMDiskSnapshotPoolMaxTotalBytes = 220ULL * 1024ULL * 1024ULL;

// v18/v19/v20: AMCompositorMetal 按合成器实例绑定命令队列同步与私有只读回传池（gMetalPoolLock 为叶锁，绝不嵌套 gCacheLock/gLiveStateLock）
typedef struct {
    uintptr_t compAddr;
    uintptr_t queueAddr;
} AMMetalLoggedBindingPair;

static os_unfair_lock gMetalPoolLock = OS_UNFAIR_LOCK_INIT;
static __weak id<MTLCommandQueue> gCompositorMetalQueue = nil;
static __weak id<MTLDevice> gCompositorMetalDevice = nil;
static id<MTLCommandQueue> gAuditMetalQueueOverride = nil;
static BOOL gAuditMetalQueueOverrideSet = NO;
static BOOL gAuditForceMetalFailClosed = NO;
static _Atomic int gDetectedMetalCompositor = 0; // 0=unknown, 1=metal, -1=cpu/fallback
static _Atomic BOOL gMetalQueueBindLogged = false;
static _Atomic BOOL gMetalQueueFailLogged = false;
static uintptr_t gMetalLoggedQueuePtrs[16] = {0};
static NSUInteger gMetalLoggedQueueCount = 0;
static AMMetalLoggedBindingPair gMetalLoggedBindings[16] = {{0, 0}};
static NSUInteger gMetalLoggedBindingCount = 0;
static NSMutableArray<id<MTLBuffer>> *gMetalReadbackPool = nil;

// v19: ProjectEditVC.viewDidLoad 权威工程 XML 路径同步捕获槽（仅在 viewDidLoad 当前线程栈内有效，其余路径单次 TLS 零开销跳过）
static _Thread_local void *tCapturedProjectXMLPathsPtr = NULL;

// v18: 默认关闭零开销的可控同帧像素对比与单特性旁路诊断探针（仅 /Library/Caches/AMProjExport.frameaudit 存在时激活）
static _Atomic BOOL gFrameAuditEnabled = false;
static _Atomic BOOL gFrameAuditBypassCache = false;
static _Atomic BOOL gFrameAuditBypassDraft = false;
static _Atomic BOOL gFrameAuditBypassPreRender = false;
static _Atomic BOOL gFrameAuditCaptureUnsynced = false;
static _Atomic int32_t gFrameAuditSessionDumps = 0;
static _Atomic BOOL gFrameAuditUnsyncedCaptured = false;
static os_unfair_lock gFrameAuditLock = OS_UNFAIR_LOCK_INIT;
static NSSet<NSNumber *> *gFrameAuditTargetFrames = nil;
static NSMutableSet<NSString *> *gFrameAuditSessionTags = nil;
static NSString *gFrameAuditOutDir = nil;
static NSString *gFrameAuditConfigPath = nil;

// 实时预览与在途栅栏状态（在 gLiveStateLock 保护下访问）
static __weak AVPlayer *gLivePlayer = nil;
static __weak AVPlayerItem *gLivePlayerItem = nil;
static __weak AVVideoComposition *gOrigVideoComp = nil;
static __weak id gOrigInstruction = nil;
static __weak AVVideoComposition *gDraftVideoComp = nil;
static __weak AVVideoComposition *gPreRenderVideoComp = nil;
static __weak UICollectionView *gActiveTimelineView = nil;
static __weak UIViewController *gActiveProjectEditVC = nil;
static __weak UIView *gActiveTimeScaleView = nil;
static AVAssetImageGenerator *gActivePreRenderGen = nil;
static _Atomic BOOL gPreRenderFrameInFlight = false;
static uint64_t gActivePreRenderRunToken = 0;
static uint64_t gActivePreRenderRunGen = 0;
static uint64_t gActivePreRenderRunFgEpoch = 0;
// 会话/前台纪元绑定的「等待空闲预渲染」一次性唤醒意图（仅在 gLiveStateLock 保护下读写）
static BOOL gPreRenderWaitingForIdle = NO;
static _Atomic BOOL gPreRenderWaitingForIdleFast = false;
static uint64_t gPreRenderWaitSessionID = 0;
static uint64_t gPreRenderWaitFgEpoch = 0;
static uint64_t gPreRenderWaitScheduleSeq = 0;
static int gPreRenderWaitRetryCount = 0;
static int gPreRenderLiveYieldRetryCount = 0;
static const int kAMPreRenderMaxWaitRetries = 3;
static CFTimeInterval gLastSeekTraceAt = 0;

static id gPendingScrubCompositor = nil;
static SEL gPendingScrubSel = NULL;
static AVAsynchronousVideoCompositionRequest *gPendingScrubRequest = nil;

// [GEMINI-AUDIT-01 / 02 / 07] 同一把 gLiveStateLock 互斥的会话归属、单槽排队、在途计数栅栏与切换门闩（物理零空档）
static uint64_t gActiveProjectSessionID = 0;
static uint64_t gLiveBoundSessionID = 0;
static int32_t gLiveRendersInFlightLocked = 0;
static int32_t gInFlightOrigInstrRenders = 0;
static uint64_t gScaleEpoch = 1;
static BOOL gScaleTransitionBarrierActive = NO;
static BOOL gDraftModeActive = NO;
static float gActiveScaledFactor = 1.0f;
static BOOL gPendingEnterDraft = NO;
static float gPendingTargetScale = 0.0f;
static BOOL gPendingTargetForPlayback = NO;
static BOOL gPendingRestoreFull = NO;
static BOOL gPendingRefreshOnRestore = NO;
static BOOL gInternalCompSwap = NO;
static double gRecentRenderRingMS[6] = {0};
static int gRecentRenderRingIdx = 0;
static int gRecentRenderRingCount = 0;
static void (*gAuditBeforeFenceLockHook)(void) = NULL;
static void (*gAuditDuringBarrierHook)(void) = NULL;
static void (*gAuditBeforeDispatchLockHook)(void) = NULL;
static BOOL (*gAuditActiveGestureOverride)(void) = NULL;
static NSProcessInfoThermalState (*gAuditThermalStateOverride)(void) = NULL;

static inline NSProcessInfoThermalState AMEditorPerfCurrentThermalState(void) {
    if (gAuditThermalStateOverride) {
        return gAuditThermalStateOverride();
    }
    return NSProcessInfo.processInfo.thermalState;
}

static CFTimeInterval gEditorEnteringAt = 0;
static CFTimeInterval gLastInteractionAt = 0;
static CFTimeInterval gLastExplicitEditAt = 0;
static CFTimeInterval gLastFullExplicitEditAt = 0;
static CFTimeInterval gLastScopedExplicitEditAt = 0;
static double gLastScopedEditStartSec = 0.0;
static double gLastScopedEditEndSec = 0.0;
static CFTimeInterval gLastScrollAt = 0;
static CFTimeInterval gLastScrubSeekAt = 0;
static CFTimeInterval gLastTimeScaleRedrawAt = 0;
static BOOL gTimeScaleRedrawPending = NO;
static CFTimeInterval gLastAutoResumeAt = 0;
static BOOL gUserWantsPlaying = NO;
static float gLastLivePlayRate = 0.0f;
static BOOL gInternalAutoResuming = NO;
static int gConsecutiveAutoResumes = 0;
static double gLastStallPlayheadSec = -1.0;

// SceneComp.updateComp 后台串行队列（!isMainThread）触发 pause + replaceCurrentItem + seekToTime:completionHandler:
// 精准匹配与有界无缝续播状态（均受 gLiveStateLock 保护；任意用户暂停/触控/编辑/退后台/片尾立即递增 gBgRebuildResumeSeq 取消）
static BOOL gBgPauseCandidateActive = NO;
static pthread_t gBgPauseThread;
static CFTimeInterval gBgPauseAt = 0;
static double gBgPausePlayheadSec = 0.0;
static float gBgPauseOrigRate = 1.0f;
static uint64_t gBgPauseSessionID = 0;
static uint64_t gBgPauseFgEpoch = 0;

static uint64_t gBgRebuildResumeSeq = 0;
static BOOL gBgRebuildAwaitingSeek = NO;
static BOOL gBgRebuildSeekIntercepted = NO;
static __weak AVPlayerItem *gBgRebuildTargetItem = nil;
static double gBgRebuildTargetSec = 0.0;
static float gBgRebuildResumeRate = 1.0f;
static uint64_t gBgRebuildSessionID = 0;
static uint64_t gBgRebuildFgEpoch = 0;
static pthread_t gBgRebuildOriginThread;
static BOOL gBgRebuildHasOriginThread = NO;
static CFTimeInterval gBgRebuildMatchedAt = 0;
static int gBgRebuildSeekRetryCount = 0;
static int gBgRebuildStatusWaitCount = 0;
static BOOL gBgRebuildInternalSeeking = NO;
static BOOL gBgRebuildInOrigCompletion = NO;
static pthread_t gBgRebuildOrigCompletionThread;
static int gConsecutiveBgRebuildResumes = 0;
static double gLastBgRebuildPlayheadSec = -1.0;
static double gBgRebuildWindowAnchorSec = -1.0;
static CFTimeInterval gLastReplaceItemAt = 0;
static NSMutableArray<AMDeferredDurationLoad *> *gDeferredDurationLoads = nil;
static const NSUInteger kAMMaxDeferredDurationLoads = 64;
static const uint64_t kAMParkedCacheMaxBytes = 80ULL * 1024ULL * 1024ULL;
static const uint64_t kAMDiskSnapshotMaxBytes = 84ULL * 1024ULL * 1024ULL;
static const uint32_t kAMDiskSnapshotMaxFrames = 2000;
static CGFloat gLastScrollOffsetX = 0;
static CGPoint gPreviewTouchStartPt = {0, 0};
static BOOL gPreviewTouchMovedInvalidateSent = NO;
static BOOL gPreviewGestureActiveEdit = NO;
static ptrdiff_t gPreviewTouchModeOffset = -1;
static ptrdiff_t gPreviewUndoBatchOffset = -1;
static BOOL gPreviewIvarOffsetsResolved = NO;
static CFTimeInterval gLastPerfLogAt = 0;
static uint64_t gDraftRestoreSeq = 0;
static uint64_t gPreRenderScheduleSeq = 0;
static _Atomic(double) gLastKnownPlayheadSec = 0.0;

// 目标 Hook 类指针（双重校验 isKindOfClass，防止误伤非目标类）
static Class gClsProjectEditVC = Nil;
static Class gClsEditingPanelVC = Nil;
static Class gClsShareVC = Nil;
static Class gClsTimelineView = Nil;
static Class gClsLayerThumbnailView = Nil;
static Class gClsProjectPreviewView = Nil;
static Class gClsTimeScaleView = Nil;
static Class gClsAMCompositor = Nil;

static dispatch_queue_t gEncodeQueue = nil;
static dispatch_queue_t gPreRenderQueue = nil;
static dispatch_queue_t gTraceQueue = nil;
static dispatch_queue_t gDiskCacheQueue = nil;
static NSString *gTraceLogPath = nil;
static CFTimeInterval gLastTracePeriodicAt = 0;

// 编解码复用缓冲区
static uint8_t *gEncodeCompScratch = NULL;
static size_t gEncodeCompScratchCap = 0;
static os_unfair_lock gDecodeScratchLock = OS_UNFAIR_LOCK_INIT;
static uint8_t *gDecodeScratch = NULL;
static size_t gDecodeScratchCap = 0;

// AMCompInstruction ivar 偏移
static ptrdiff_t gInstrRenderModeOffset = -1;
static ptrdiff_t gInstrRenderScaleOffset = -1;
static ptrdiff_t gInstrReverseScaleOffset = -1;
static BOOL gInstrOffsetsResolved = NO;

// 缓存预算与预览尺寸（受控内存 + 零池滞留，暂停即刻 100% 原画）
static const uint64_t kAMCacheMaxBytesNormal  = 128ULL * 1024ULL * 1024ULL; // 128 MB
static const uint64_t kAMCacheMaxBytesTight   = 64ULL * 1024ULL * 1024ULL;  // 64 MB
static const uint64_t kAMCacheMaxBytesMemWarn = 24ULL * 1024ULL * 1024ULL;  // 内存告警保活 24 MB 核心重帧
static const uint64_t kAMPreRenderMemCeil     = 760ULL * 1024ULL * 1024ULL; // 760 MB 物理内存红线
static const size_t   kAMCacheMaxLongEdge     = 720;                        // 720px 高清预览缓存
static const size_t   kAMCacheHotLongEdge     = 540;                        // 高热/高内存轻量预览缓存
static const float    kAMDraftRenderScaleHi   = 0.50f;                      // 重工程高速拖动/高负载草稿倍率（在途栅栏保护）
static const float    kAMDraftRenderScaleMid  = 0.65f;

// MARK: - 原始方法指针

static void (*orig_ProjectEditVC_viewDidLoad)(id, SEL) = NULL;
static void (*orig_ProjectEditVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_ProjectEditVC_viewDidDisappear)(id, SEL, BOOL) = NULL;
static BOOL (*orig_NSFileManager_fileExistsAtPath)(id, SEL, NSString *) = NULL;
static BOOL (*orig_NSFileManager_fileExistsAtPathIsDir)(id, SEL, NSString *, BOOL *) = NULL;
static void (*orig_EditingPanelVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_EditingPanelVC_viewDidDisappear)(id, SEL, BOOL) = NULL;
static void (*orig_ShareVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_ShareVC_viewDidDisappear)(id, SEL, BOOL) = NULL;
static void (*orig_AVPlayerLayer_setPlayer)(id, SEL, AVPlayer *) = NULL;
static void (*orig_AVPlayer_replaceItem)(id, SEL, AVPlayerItem *) = NULL;
static void (*orig_AVPlayer_setRate)(id, SEL, float) = NULL;
static void (*orig_AVPlayer_seek)(id, SEL, CMTime) = NULL;
static void (*orig_AVPlayer_seekComp)(id, SEL, CMTime, void (^)(BOOL)) = NULL;
static void (*orig_AVPlayer_seekTol)(id, SEL, CMTime, CMTime, CMTime) = NULL;
static void (*orig_AVPlayer_seekTolComp)(id, SEL, CMTime, CMTime, CMTime, void (^)(BOOL)) = NULL;
static void (*orig_AVPlayerItem_setVideoComp)(id, SEL, AVVideoComposition *) = NULL;
static void (*orig_AVURLAsset_loadValuesAsync)(id, SEL, NSArray<NSString *> *, void (^)(void)) = NULL;
static void (*orig_AMCompositor_startRequest)(id, SEL, AVAsynchronousVideoCompositionRequest *) = NULL;
static void (*orig_AVRequest_finishFrame)(id, SEL, CVPixelBufferRef) = NULL;
static void (*orig_AVRequest_finishCancel)(id, SEL) = NULL;
static void (*orig_AVRequest_finishError)(id, SEL, NSError *) = NULL;
static void (*orig_Timeline_scrollDidScroll)(id, SEL, UIScrollView *) = NULL;
static void (*orig_Timeline_scrollDidEndDrag)(id, SEL, UIScrollView *, BOOL) = NULL;
static void (*orig_Timeline_didSelect)(id, SEL, UICollectionView *, NSIndexPath *) = NULL;
static void (*orig_Timeline_setContentOffset)(id, SEL, CGPoint) = NULL;
static void (*orig_LayerThumb_prefetch)(id, SEL, UICollectionView *, NSArray<NSIndexPath *> *) = NULL;
static void (*orig_PreviewView_touchesBegan)(id, SEL, NSSet<UITouch *> *, UIEvent *) = NULL;
static void (*orig_PreviewView_touchesMoved)(id, SEL, NSSet<UITouch *> *, UIEvent *) = NULL;
static void (*orig_PreviewView_touchesEnded)(id, SEL, NSSet<UITouch *> *, UIEvent *) = NULL;
static void (*orig_PreviewView_touchesCancelled)(id, SEL, NSSet<UITouch *> *, UIEvent *) = NULL;
static void (*orig_PreviewView_onPan)(id, SEL, UIPanGestureRecognizer *) = NULL;
static void (*orig_PreviewView_onPinch)(id, SEL, UIPinchGestureRecognizer *) = NULL;
static void (*orig_PreviewView_onRotate)(id, SEL, UIRotationGestureRecognizer *) = NULL;
static id   (*orig_TimeScale_initFrame)(id, SEL, CGRect) = NULL;
static id   (*orig_TimeScale_initCoder)(id, SEL, NSCoder *) = NULL;
static void (*orig_TimeScale_setNeedsDisplay)(id, SEL) = NULL;
static BOOL (*orig_UISlider_beginTrack)(id, SEL, UITouch *, UIEvent *) = NULL;
static void (*orig_UISlider_endTrack)(id, SEL, UITouch *, UIEvent *) = NULL;
static void (*orig_UISlider_cancelTrack)(id, SEL, UIEvent *) = NULL;
static void (*orig_UIControl_sendAction)(id, SEL, SEL, id, UIEvent *) = NULL;

// MARK: - 前向声明

typedef struct {
    BOOL shouldWake;
    uint64_t sessionID;
    uint64_t fgEpoch;
    uint64_t scheduleSeq;
} AMPreRenderWakeTicket;

static void AMEditorPerfClearWaitingPreRenderLocked(void);
static AMPreRenderWakeTicket AMEditorPerfConsumeWaitingPreRenderWakeLocked(uint64_t curFgEpoch);
static void AMEditorPerfDispatchPreRenderWakeTicket(AMPreRenderWakeTicket ticket, double delaySec, NSString *sourceTag);
static void AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(NSString *sourceTag);
static void AMEditorPerfCancelPreRender(void);
static void AMEditorPerfSchedulePreRenderAfterIdleInternal(double delaySec, BOOL fromIdleWake);
static void AMEditorPerfSchedulePreRenderAfterIdle(double delaySec);
static void AMEditorPerfUpdateCacheBarOnMain(void);
static void AMEditorPerfScheduleDraftRestore(void);
static void AMEditorPerfPrepareFullResolutionScrub(void);
static void AMEditorPerfRequestRestoreFullResolution(BOOL triggerRefresh);
static void AMEditorPerfProcessPendingScaleTransitionsOnMain(void);
static void AMEditorPerfMaybeReportTelemetry(void);
static int64_t AMEditorPerfPlayWindowFrames(double fps);
static BOOL AMEditorPerfNativeFrameLocked(AMCachedPreviewFrame *entry);
static void AMEditorPerfTraceEvent(NSString *eventName, NSString * _Nullable extraDetail);
static void AMEditorPerfFlushPendingScrub(void);
static BOOL AMEditorPerfHasActiveUserGesture(void);
static void AMEditorPerfDrainPendingScrubIfIdle(void);
static void AMEditorPerfBindLiveItemForSession(AVPlayer * _Nullable player, AVPlayerItem * _Nullable item, uint64_t sessionID);
static void AMEditorPerfCancelPendingBgRebuildResumeLocked(void);
static void AMEditorPerfFlushDeferredDurationLoads(NSString *reason);
static void AMEditorPerfScheduleProjectFingerprintAndRestore(AVPlayerItem * _Nullable item,
                                                             AVVideoComposition * _Nullable vc,
                                                             UIViewController * _Nullable projectVC,
                                                             uint64_t sessionID,
                                                             uint64_t baseGen,
                                                             uint64_t attemptSeq,
                                                             uint64_t fgEpoch,
                                                             double fps,
                                                             double dur,
                                                             CGSize rsz);
static void AMEditorPerfArchiveCacheSnapshotIfSafe(BOOL forBackground);
static void AMEditorPerfDiscardAllPersistentSnapshotsForProject(NSString * _Nullable fingerprint,
                                                                NSString * _Nullable xmlPath);
static NSString *AMEditorPerfProjectLibraryDir(void);
static void AMEditorPerfOnCloudPluginsStateChanged(void);
static NSString *AMEditorPerfComputeRendererIdentityDigest(void);
static NSString * _Nullable AMEditorPerfComputeCloudEffectsIdentityDigest(BOOL *validOut);
static BOOL AMEditorPerfVerifyBaselineDependenciesStillMatch(NSString * _Nullable xmlPath,
                                                             NSString * _Nullable baselineXMLHash,
                                                             NSString * _Nullable baselineCloudDigest,
                                                             NSString * _Nullable baselineRendererDigest,
                                                             NSArray<NSString *> * _Nullable depPaths,
                                                             NSString * _Nullable baselineDepDigest,
                                                             NSString * _Nullable baselineXMLDepsDigest,
                                                             NSDictionary<NSString *, NSString *> * _Nullable avTrackPaths);
static void AMEditorPerfSafeHook(Class cls, SEL sel, IMP replacement, IMP *origOut);
static void hooked_AMCompositor_startRequest(id self, SEL _cmd, AVAsynchronousVideoCompositionRequest *request);
static void AMEditorPerfProbeCompositorMetalQueueResolved(id _Nullable compositor,
                                                          id<MTLCommandQueue> __autoreleasing * _Nullable queueOut,
                                                          id<MTLDevice> __autoreleasing * _Nullable deviceOut,
                                                          int * _Nullable modeOut);
static void AMEditorPerfProbeCompositorMetalQueue(id _Nullable compositor);
static void AMEditorPerfClearMetalReadbackPool(void);
static NSString * _Nullable AMEditorPerfAuthoritativeXMLPathForProjectVC(UIViewController * _Nullable vc);
static BOOL AMEditorPerfAssetHasRealMediaSegments(AVAsset * _Nullable asset);
static BOOL AMEditorPerfAuthoritativeXMLMatchesShortDuration(UIViewController * _Nullable vc, double dur);
static void AMEditorPerfReloadFrameAuditConfig(void);
static void AMEditorPerfDumpBGRAForAuditIfNeeded(NSString *tag, uint64_t sessionID, int64_t frameIndex,
                                                 const uint8_t *bytes, size_t width, size_t height,
                                                 size_t bytesPerRow, float scaleFactor, BOOL isDraft, BOOL isPreRender);
static BOOL AMEditorPerfIsStartupPlaceholderSession(void);

// MARK: - [GEMINI-AUDIT-01] 工程会话对象归属印记与视图层级归属校验（杜绝跨工程串味）

static uint64_t AMEditorPerfGetOwnerSession(id _Nullable obj) {
    if (!obj) return 0;
    NSNumber *num = objc_getAssociatedObject(obj, kAMObjectOwnerSessionAssocKey);
    return num ? num.unsignedLongLongValue : 0;
}

static BOOL AMEditorPerfClaimOwnerSession(id _Nullable obj, uint64_t sessionID) {
    if (!obj || sessionID == 0) return NO;
    uint64_t existing = AMEditorPerfGetOwnerSession(obj);
    if (existing != 0 && existing != sessionID) {
        return NO;
    }
    if (existing == 0) {
        objc_setAssociatedObject(obj, kAMObjectOwnerSessionAssocKey, @(sessionID), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return YES;
}

static BOOL AMEditorPerfLayerBelongsToActiveEditor(CALayer * _Nullable layer, uint64_t * _Nullable sessionIDOut) {
    if (!layer || !atomic_load(&gEditorActive)) return NO;
    os_unfair_lock_lock(&gLiveStateLock);
    UIViewController *activeVC = gActiveProjectEditVC;
    uint64_t activeSid = gActiveProjectSessionID;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!activeVC || activeSid == 0) return NO;
    UIView *rootView = activeVC.viewIfLoaded;
    if (!rootView) return NO;
    CALayer *targetRootLayer = rootView.layer;

    CALayer *cur = layer;
    for (int depth = 0; cur && depth < 32; depth++, cur = cur.superlayer) {
        if (cur == targetRootLayer) {
            if (sessionIDOut) *sessionIDOut = activeSid;
            return YES;
        }
        id del = cur.delegate;
        if ([del isKindOfClass:UIView.class]) {
            UIView *v = (UIView *)del;
            for (int vd = 0; v && vd < 32; vd++, v = v.superview) {
                if (v == rootView) {
                    if (sessionIDOut) *sessionIDOut = activeSid;
                    return YES;
                }
            }
        }
    }
    return NO;
}

// MARK: - 对外状态查询

BOOL AMEditorPerformanceIsEditorActive(void) {
    return atomic_load(&gEditorActive) ? YES : NO;
}

void AMEditorPerformanceMarkEditorEntering(void) {
    gEditorEnteringAt = CACurrentMediaTime();
}

BOOL AMEditorPerformanceIsEditorActiveOrEntering(void) {
    if (atomic_load(&gEditorActive)) return YES;
    CFTimeInterval t = gEditorEnteringAt;
    return (t > 0.0) && ((CACurrentMediaTime() - t) < 4.0);
}

// MARK: - AMCompInstruction 偏移解析与基准倍率管理

static void AMEditorPerfResolveInstructionOffsets(id instruction) {
    if (gInstrOffsetsResolved || !instruction) return;
    Class cls = object_getClass(instruction);
    NSString *name = NSStringFromClass(cls) ?: @"";
    if (![name containsString:@"AMCompInstruction"]) return;
    Ivar modeIvar = class_getInstanceVariable(cls, "renderMode");
    Ivar scaleIvar = class_getInstanceVariable(cls, "renderScale");
    Ivar revIvar = class_getInstanceVariable(cls, "reverseScale");
    if (modeIvar) gInstrRenderModeOffset = ivar_getOffset(modeIvar);
    if (scaleIvar) gInstrRenderScaleOffset = ivar_getOffset(scaleIvar);
    if (revIvar) gInstrReverseScaleOffset = ivar_getOffset(revIvar);
    gInstrOffsetsResolved = YES;
}

static BOOL AMEditorPerfInstructionIsPreviewMode(id instruction) {
    if (!instruction) return NO;
    AMEditorPerfResolveInstructionOffsets(instruction);
    if (gInstrRenderModeOffset <= 0) return YES;
    const uint8_t *base = (const uint8_t *)(__bridge const void *)instruction;
    uint8_t mode = base[gInstrRenderModeOffset];
    // Swift 枚举序：0 = preview, 1 = export, 2 = thumbnail
    return mode == 0;
}

static BOOL AMEditorPerfReadInstructionScales(id instruction, double *scaleOut, double *revOut) {
    if (!instruction || gInstrRenderScaleOffset <= 0 || gInstrReverseScaleOffset <= 0) return NO;
    const uint8_t *base = (const uint8_t *)(__bridge const void *)instruction;

    float scF = 0.0f;
    double rvD = 0.0;
    float rvF = 0.0f;
    memcpy(&scF, base + gInstrRenderScaleOffset, sizeof(float));
    memcpy(&rvD, base + gInstrReverseScaleOffset, sizeof(double));
    memcpy(&rvF, base + gInstrReverseScaleOffset, sizeof(float));

    if (isfinite(scF) && scF >= 0.05f && scF <= 4.0f) {
        if (isfinite(rvD) && rvD >= 0.05 && rvD <= 20.0 && fabs((double)scF * rvD - 1.0) < 0.08) {
            gDetectedScaleMode = 1;
            if (scaleOut) *scaleOut = (double)scF;
            if (revOut) *revOut = rvD;
            return YES;
        }
        if (isfinite(rvF) && rvF >= 0.05f && rvF <= 20.0f && fabs((double)scF * (double)rvF - 1.0) < 0.08) {
            gDetectedScaleMode = 2;
            if (scaleOut) *scaleOut = (double)scF;
            if (revOut) *revOut = (double)rvF;
            return YES;
        }
    }

    double scD = 0.0;
    memcpy(&scD, base + gInstrRenderScaleOffset, sizeof(double));
    if (isfinite(scD) && isfinite(rvD) && scD >= 0.05 && scD <= 4.0 &&
        rvD >= 0.05 && rvD <= 20.0 && fabs(scD * rvD - 1.0) < 0.08) {
        gDetectedScaleMode = 3;
        if (scaleOut) *scaleOut = scD;
        if (revOut) *revOut = rvD;
        return YES;
    }
    return NO;
}

static void AMEditorPerfWriteInstructionScales(id instruction, double sc, double rv) {
    if (!instruction || gInstrRenderScaleOffset <= 0 || gInstrReverseScaleOffset <= 0) return;
    uint8_t *base = (uint8_t *)(__bridge void *)instruction;
    if (gDetectedScaleMode == 1) {
        float scF = (float)sc;
        memcpy(base + gInstrRenderScaleOffset, &scF, sizeof(float));
        memcpy(base + gInstrReverseScaleOffset, &rv, sizeof(double));
    } else if (gDetectedScaleMode == 2) {
        float scF = (float)sc;
        float rvF = (float)rv;
        memcpy(base + gInstrRenderScaleOffset, &scF, sizeof(float));
        memcpy(base + gInstrReverseScaleOffset, &rvF, sizeof(float));
    } else if (gDetectedScaleMode == 3) {
        memcpy(base + gInstrRenderScaleOffset, &sc, sizeof(double));
        memcpy(base + gInstrReverseScaleOffset, &rv, sizeof(double));
    }
}

static BOOL AMEditorPerfBaseScalesForInstruction(id instruction, double *baseScaleOut, double *baseRevOut) {
    if (!instruction) return NO;
    os_unfair_lock_lock(&gInstrScaleLock);
    NSArray<NSNumber *> *cached = objc_getAssociatedObject(instruction, kAMInstrBaseScaleAssocKey);
    if (cached.count == 2) {
        double sc = cached[0].doubleValue;
        double rv = cached[1].doubleValue;
        os_unfair_lock_unlock(&gInstrScaleLock);
        if (baseScaleOut) *baseScaleOut = sc;
        if (baseRevOut) *baseRevOut = rv;
        return YES;
    }
    AMEditorPerfResolveInstructionOffsets(instruction);
    double sc = 0.0, rv = 0.0;
    BOOL ok = AMEditorPerfReadInstructionScales(instruction, &sc, &rv);
    if (ok) {
        objc_setAssociatedObject(instruction, kAMInstrBaseScaleAssocKey,
                                 @[@(sc), @(rv)], OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    os_unfair_lock_unlock(&gInstrScaleLock);
    if (ok) {
        if (baseScaleOut) *baseScaleOut = sc;
        if (baseRevOut) *baseRevOut = rv;
    }
    return ok;
}

// 必须在持有 gLiveStateLock 且 gInFlightOrigInstrRenders == 0 时调用！
// 提前在锁外完成 AMEditorPerfBaseScalesForInstruction 预热后，此处仅读取关联基准值并做 12 字节 memcpy，零锁序反转、零 TOCTOU 空档！
static void AMEditorPerfApplyFactorToInstructionsWhileHoldingLiveLock(NSArray * _Nullable instructions, float factor) {
    if (!instructions.count || !isfinite(factor) || factor < 0.2f || factor > 1.05f) return;
    for (id instr in instructions) {
        NSArray<NSNumber *> *cached = objc_getAssociatedObject(instr, kAMInstrBaseScaleAssocKey);
        if (cached.count == 2) {
            double targetSc = cached[0].doubleValue * (double)factor;
            double targetRv = cached[1].doubleValue / (double)factor;
            AMEditorPerfWriteInstructionScales(instr, targetSc, targetRv);
        }
    }
}

static BOOL AMEditorPerfPrewarmInstructionBases(AVVideoComposition * _Nullable comp) {
    if (!comp) return NO;
    BOOL anyOK = NO;
    for (id instr in comp.instructions) {
        if (AMEditorPerfInstructionIsPreviewMode(instr)) {
            if (AMEditorPerfBaseScalesForInstruction(instr, NULL, NULL)) {
                anyOK = YES;
            }
        }
    }
    return anyOK;
}

// MARK: - 分段 RAM 缓存核心（[GEMINI-AUDIT-01] 同锁版本演进与互斥提交）

static uint64_t AMEditorPerfCurrentCacheBudgetBytes(void) {
    if (CACurrentMediaTime() < atomic_load(&gCachePressureUntil)) return kAMCacheMaxBytesMemWarn;
    uint64_t fp = AMEditorPerfMemoryFootprintBytes();
    if (fp > 820ULL * 1024ULL * 1024ULL) return kAMCacheMaxBytesTight;
    return kAMCacheMaxBytesNormal;
}

// Once the last frame is on screen the next useful warm range is the start.
// This affects only cache selection and never seeks the player.
static int64_t AMEditorPerfWarmStartFrame(double pos, double fps, double duration) {
    if (!isfinite(pos) || pos < 0.0 || !isfinite(fps) || fps < 1.0 || fps > 120.0) return 0;
    if (isfinite(duration) && duration > 0.05 && pos >= duration) return 0;
    int64_t f = llround(pos * fps);
    if (isfinite(duration) && duration > 0.05 && f >= (int64_t)ceil(duration * fps - 1e-7) - 1) return 0;
    return MAX(0LL, f);
}

static BOOL AMEditorPerfFrameFitsSnapshot(AMCachedPreviewFrame *frame, CGSize size) {
    return frame.frameIndex >= 0 && !frame.isDraftQuality && frame.payload.length &&
           size.width > 1 && size.height > 1 && size.width <= 4096 && size.height <= 4096 &&
           frame.width == (size_t)llround(size.width) && frame.height == (size_t)llround(size.height);
}

typedef struct {
    int64_t cursor;
    int64_t forward;
    int64_t head;
    int64_t horizon;
} AMFrameRetentionWindow;

static AMFrameRetentionWindow AMEditorPerfRetentionWindow(double fps, double duration, double pos) {
    if (!isfinite(fps) || fps < 1.0 || fps > 120.0) fps = 30.0;
    return (AMFrameRetentionWindow){
        AMEditorPerfWarmStartFrame(pos, fps, duration), AMEditorPerfPlayWindowFrames(fps),
        llround(fps * 3.0), MIN(360LL, (int64_t)ceil(fps * 12.0))
    };
}

static int AMEditorPerfRetentionTier(int64_t frame, AMFrameRetentionWindow window) {
    int64_t offset = frame - window.cursor;
    if (offset >= 0 && offset < window.forward) return 3;
    if (frame >= 0 && frame <= window.head) return 2;
    if (offset >= 0 && offset < window.horizon) return 1;
    return 0;
}

// Keep the closest forward frames in sequence, then the opening, before sparse heavy frames.
static NSComparisonResult AMEditorPerfKeepOrder(AMCachedPreviewFrame *a, AMCachedPreviewFrame *b,
                                                AMFrameRetentionWindow window) {
    int64_t af = a.frameIndex, bf = b.frameIndex;
    int at = AMEditorPerfRetentionTier(af, window), bt = AMEditorPerfRetentionTier(bf, window);
    if (at != bt) return at > bt ? NSOrderedAscending : NSOrderedDescending;
    if (at == 0) {
        float ac = a.renderCostMS, bc = b.renderCostMS;
        if (!isfinite(ac)) ac = 0;
        if (!isfinite(bc)) bc = 0;
        if (ac != bc) return ac > bc ? NSOrderedAscending : NSOrderedDescending;
    }
    if (af == bf) return NSOrderedSame;
    return af < bf ? NSOrderedAscending : NSOrderedDescending;
}

static void AMEditorPerfEvictLockedToBudget(uint64_t budget) {
    if (gCacheBytesUsed <= budget || !gFrameCache.count) return;
    AMFrameRetentionWindow window = AMEditorPerfRetentionWindow(gCachedFPS, gCachedDurationSec, gLastKnownPlayheadSec);
    NSComparisonResult (^evictFirst)(AMCachedPreviewFrame *, AMCachedPreviewFrame *) =
        ^NSComparisonResult(AMCachedPreviewFrame *a, AMCachedPreviewFrame *b) {
            BOOL validA = a.generation == gCacheGenerationLocked && AMEditorPerfFrameFitsSnapshot(a, gCachedRenderSize);
            BOOL validB = b.generation == gCacheGenerationLocked && AMEditorPerfFrameFitsSnapshot(b, gCachedRenderSize);
            if (validA != validB) return validA ? NSOrderedDescending : NSOrderedAscending;
            return AMEditorPerfKeepOrder(b, a, window);
        };

    // Typically one new compressed frame displaces one old entry. Avoid sorting the whole
    // cache on every commit while holding the same lock used for playback lookups.
    AMCachedPreviewFrame *victim = nil;
    for (NSNumber *key in gFrameCache) {
        AMCachedPreviewFrame *entry = gFrameCache[key];
        if (!victim || evictFirst(entry, victim) == NSOrderedAscending) victim = entry;
    }
    if (!victim) return;
    [gFrameCache removeObjectForKey:@(victim.frameIndex)];
    gCacheBytesUsed -= MIN(gCacheBytesUsed, (uint64_t)victim.payload.length);
    if (gCacheBytesUsed <= budget) return;
    for (AMCachedPreviewFrame *item in [gFrameCache.allValues sortedArrayUsingComparator:evictFirst]) {
        if (gCacheBytesUsed <= budget) break;
        [gFrameCache removeObjectForKey:@(item.frameIndex)];
        gCacheBytesUsed -= MIN(gCacheBytesUsed, (uint64_t)item.payload.length);
    }
}

static void AMEditorPerfFreeScratchBuffers(void) {
    if (gEncodeQueue) {
        dispatch_async(gEncodeQueue, ^{
            if (gEncodeCompScratch) {
                free(gEncodeCompScratch);
                gEncodeCompScratch = NULL;
                gEncodeCompScratchCap = 0;
            }
        });
    }
    os_unfair_lock_lock(&gDecodeScratchLock);
    if (gDecodeScratch) {
        free(gDecodeScratch);
        gDecodeScratch = NULL;
        gDecodeScratchCap = 0;
    }
    os_unfair_lock_unlock(&gDecodeScratchLock);
}

static void AMEditorPerfClearCache(BOOL bumpGeneration) {
    if (bumpGeneration) {
        AMEditorPerfFlushPendingScrub();
    }
    os_unfair_lock_lock(&gCacheLock);
    if (bumpGeneration) {
        uint64_t ng = ++gCacheGenerationLocked;
        uint64_t nt = ++gPreRenderCancelTokenLocked;
        atomic_store(&gCacheGenerationFast, ng);
        atomic_store(&gPreRenderCancelTokenFast, nt);
    }
    uint64_t prevCount = gFrameCache.count;
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);

    if (prevCount > 0) {
        atomic_fetch_add(&gStatInvalidatedFrames, prevCount);
    }
    atomic_fetch_add(&gStatCacheMutationSeq, 1);
    AMEditorPerfUpdateCacheBarOnMain();
}

// [GEMINI-AUDIT-01] 局部区间失效：先取消预渲染与排队拖动槽，再在 gCacheLock 同锁内推进 generation 与 preRenderToken，
// 剔除脏区帧并将未受影响的已缓存帧原子重标至新 generation；任何编辑前已在途或排队的旧请求均无法升级票据或写回旧画面！
static void AMEditorPerfInvalidateTimeRange(double startSec, double endSec) {
    AMEditorPerfCancelPreRender();
    AMEditorPerfFlushPendingScrub();

    os_unfair_lock_lock(&gCacheLock);
    gSessionEditedSinceBaseline = YES;
    NSString *dirtyFP = gActiveProjectFingerprint;
    NSString *dirtyXML = gActiveProjectXMLPath;
    uint64_t newGen = ++gCacheGenerationLocked;
    uint64_t newTok = ++gPreRenderCancelTokenLocked;
    atomic_store(&gCacheGenerationFast, newGen);
    atomic_store(&gPreRenderCancelTokenFast, newTok);

    double fps = (gCachedFPS > 1.0) ? gCachedFPS : 30.0;
    int64_t f0 = (int64_t)floor(MAX(0.0, startSec) * fps) - 1;
    int64_t f1 = (int64_t)ceil(MAX(startSec, endSec) * fps) + 1;
    NSMutableArray<NSNumber *> *toRemove = [NSMutableArray array];
    for (NSNumber *key in gFrameCache) {
        int64_t idx = key.longLongValue;
        if (idx >= f0 && idx <= f1) {
            [toRemove addObject:key];
        } else {
            AMCachedPreviewFrame *kept = gFrameCache[key];
            if (kept) kept.generation = newGen;
        }
    }
    for (NSNumber *key in toRemove) {
        AMCachedPreviewFrame *item = gFrameCache[key];
        uint64_t sz = (uint64_t)item.payload.length;
        gCacheBytesUsed = (gCacheBytesUsed > sz) ? (gCacheBytesUsed - sz) : 0;
        [gFrameCache removeObjectForKey:key];
    }
    os_unfair_lock_unlock(&gCacheLock);

    if (dirtyFP.length || dirtyXML.length) {
        AMEditorPerfDiscardAllPersistentSnapshotsForProject(dirtyFP, dirtyXML);
    }

    if (toRemove.count > 0) {
        atomic_fetch_add(&gStatInvalidatedFrames, (uint64_t)toRemove.count);
        atomic_fetch_add(&gStatCacheMutationSeq, 1);
        AMEditorPerfUpdateCacheBarOnMain();
    }
}

// gCacheLock is held. The first frame can arrive before the composition is bound.
static BOOL AMEditorPerfMatchesRenderSizeLocked(size_t width, size_t height) {
    if (gCachedRenderSize.width <= 1 || gCachedRenderSize.height <= 1) return YES;
    return width == (size_t)llround(gCachedRenderSize.width) &&
           height == (size_t)llround(gCachedRenderSize.height);
}

static BOOL AMEditorPerfReadableFrameLocked(AMCachedPreviewFrame *entry, BOOL allowDraftQuality) {
    if (!entry || entry.generation != gCacheGenerationLocked || !entry.payload.length) return NO;
    if (entry.isDraftQuality) return allowDraftQuality;
    return AMEditorPerfMatchesRenderSizeLocked(entry.width, entry.height);
}

static AMCachedPreviewFrame * _Nullable AMEditorPerfLookupFrameFiltered(uint64_t sessionID,
                                                                        int64_t frameIndex,
                                                                        int64_t fuzzyRadius,
                                                                        BOOL allowDraftQuality) {
    os_unfair_lock_lock(&gCacheLock);
    uint64_t gen = gCacheGenerationLocked;
    if (gProjectSessionID != sessionID || !gFrameCache.count) {
        os_unfair_lock_unlock(&gCacheLock);
        return nil;
    }
    AMCachedPreviewFrame *hit = gFrameCache[@(frameIndex)];
    if (!AMEditorPerfReadableFrameLocked(hit, allowDraftQuality)) hit = nil;
    if (!hit && fuzzyRadius > 0) {
        for (int64_t d = 1; d <= fuzzyRadius; d++) {
            AMCachedPreviewFrame *c1 = gFrameCache[@(frameIndex + d)];
            if (AMEditorPerfReadableFrameLocked(c1, allowDraftQuality)) { hit = c1; break; }
            AMCachedPreviewFrame *c2 = gFrameCache[@(frameIndex - d)];
            if (AMEditorPerfReadableFrameLocked(c2, allowDraftQuality)) { hit = c2; break; }
        }
    }
    if (hit && hit.generation == gen) {
        hit.lastUseSeq = ++gCacheAccessSeq;
        os_unfair_lock_unlock(&gCacheLock);
        return hit;
    }
    os_unfair_lock_unlock(&gCacheLock);
    return nil;
}

static AMCachedPreviewFrame * _Nullable AMEditorPerfLookupFrame(uint64_t sessionID, int64_t frameIndex, int64_t fuzzyRadius) {
    return AMEditorPerfLookupFrameFiltered(sessionID, frameIndex, fuzzyRadius, YES);
}

// Caller holds gCacheLock. Old snapshots may contain resized frames marked as full quality.
static BOOL AMEditorPerfNativeFrameLocked(AMCachedPreviewFrame *entry) {
    return entry && !entry.isDraftQuality && entry.payload.length &&
           entry.generation == gCacheGenerationLocked &&
           gCachedRenderSize.width > 1 && gCachedRenderSize.height > 1 &&
           entry.width == (size_t)llround(gCachedRenderSize.width) &&
           entry.height == (size_t)llround(gCachedRenderSize.height);
}

static BOOL AMEditorPerfHasExactHighQualityFrame(uint64_t sessionID, int64_t frameIndex) {
    os_unfair_lock_lock(&gCacheLock);
    BOOL ok = (gProjectSessionID == sessionID);
    if (ok) {
        AMCachedPreviewFrame *hit = gFrameCache[@(frameIndex)];
        ok = AMEditorPerfNativeFrameLocked(hit);
    }
    os_unfair_lock_unlock(&gCacheLock);
    return ok;
}

static int64_t AMEditorPerfPlayWindowFrames(double fps) {
    if (!isfinite(fps) || fps < 10.0 || fps > 120.0) fps = 30.0;
    return (int64_t)ceil(fps * 1.5);
}

static int64_t AMEditorPerfContiguousNativeCount(uint64_t sid, int64_t start, int64_t limit) {
    if (!sid || start < 0 || limit <= 0) return 0;
    int64_t n = 0;
    os_unfair_lock_lock(&gCacheLock);
    if (gProjectSessionID == sid) {
        if (gCachedDurationSec > 0.05 && gCachedFPS > 1.0) {
            int64_t end = (int64_t)ceil(gCachedDurationSec * gCachedFPS - 1e-7);
            limit = MIN(limit, end - start);
        }
        while (n < limit && AMEditorPerfNativeFrameLocked(gFrameCache[@(start + n)])) n++;
    }
    os_unfair_lock_unlock(&gCacheLock);
    return n;
}

// Half-open interval [startFrame, endFrame), clipped to the actual duration.
static double AMEditorPerfForwardCacheHitRatio(uint64_t sessionID, int64_t startFrame, int64_t windowFrames) {
    if (sessionID == 0 || windowFrames <= 0) return 0.0;
    if (startFrame < 0) startFrame = 0;
    os_unfair_lock_lock(&gCacheLock);
    if (gProjectSessionID != sessionID || !gFrameCache.count) {
        os_unfair_lock_unlock(&gCacheLock);
        return 0.0;
    }
    int64_t endFrame = startFrame + windowFrames;
    if (gCachedDurationSec > 0.05 && gCachedFPS > 1.0) {
        int64_t frameCount = (int64_t)ceil(gCachedDurationSec * gCachedFPS - 1e-7);
        endFrame = MIN(endFrame, frameCount);
    }
    int64_t span = endFrame - startFrame;
    if (span <= 0) {
        os_unfair_lock_unlock(&gCacheLock);
        return 0.0;
    }
    int64_t hits = 0;
    for (int64_t f = startFrame; f < endFrame; f++) {
        AMCachedPreviewFrame *entry = gFrameCache[@(f)];
        if (AMEditorPerfNativeFrameLocked(entry)) {
            hits++;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);
    return (double)hits / (double)span;
}

static void AMEditorPerfBeginDiskRestoreInFlight(void) {
    os_unfair_lock_lock(&gDiskRestoreFlagLock);
    gDiskRestoreInFlightCount++;
    atomic_store(&gDiskRestoreInFlight, true);
    os_unfair_lock_unlock(&gDiskRestoreFlagLock);
    atomic_store(&gPreRenderDiskRestoreWaitLogged, false);
}

static void AMEditorPerfEndDiskRestoreInFlight(BOOL forceSchedulePreRender) {
    BOOL becameIdle = NO;
    os_unfair_lock_lock(&gDiskRestoreFlagLock);
    if (gDiskRestoreInFlightCount > 0) {
        gDiskRestoreInFlightCount--;
    }
    if (gDiskRestoreInFlightCount == 0) {
        atomic_store(&gDiskRestoreInFlight, false);
        becameIdle = YES;
    } else {
        atomic_store(&gDiskRestoreInFlight, true);
    }
    os_unfair_lock_unlock(&gDiskRestoreFlagLock);

    if (becameIdle) {
        atomic_store(&gPreRenderDiskRestoreWaitLogged, false);
        BOOL wasDeferred = atomic_exchange(&gPreRenderDeferredForDiskRestore, false);
        if ((wasDeferred || forceSchedulePreRender) &&
            atomic_load(&gAppInForeground) &&
            atomic_load(&gEditorActive) &&
            !atomic_load(&gExportActive) &&
            !atomic_load(&gUserWantsPlayingFast)) {
            AMEditorPerfSchedulePreRenderAfterIdle(0.45);
        }
    }
}

// 同锁原子提交验证函数（同时供真实编码与单元测试行为验证调用）
static BOOL AMEditorPerfTryCommitFrameEntry(AMCachedPreviewFrame *entry,
                                            uint64_t sessionID,
                                            uint64_t generation,
                                            uint64_t preRenderToken,
                                            uint64_t foregroundEpoch,
                                            BOOL fromPreRender,
                                            uint64_t budget) {
    if (!entry || !entry.payload.length) return NO;
    BOOL committed = NO;
    BOOL evictedOldFrames = NO;
    os_unfair_lock_lock(&gCacheLock);
    if (gFrameCache &&
        gProjectSessionID == sessionID &&
        gCacheGenerationLocked == generation &&
        (!fromPreRender || gPreRenderCancelTokenLocked == preRenderToken) &&
        atomic_load(&gAppForegroundEpoch) == foregroundEpoch &&
        atomic_load(&gAppInForeground) &&
        atomic_load(&gEditorActive) &&
        !atomic_load(&gExportActive)) {
        if (!entry.isDraftQuality && !AMEditorPerfMatchesRenderSizeLocked(entry.width, entry.height)) {
            atomic_fetch_add(&gRejectedFrameSizes, 1);
            os_unfair_lock_unlock(&gCacheLock);
            return NO;
        }
        NSUInteger countBefore = gFrameCache.count;
        AMCachedPreviewFrame *old = gFrameCache[@(entry.frameIndex)];
        // 降清缓存绝不覆盖同帧已有的高清缓存；高清缓存可随时覆盖升级降清缓存。
        if (old && old.generation == gCacheGenerationLocked && !old.isDraftQuality && entry.isDraftQuality) {
            os_unfair_lock_unlock(&gCacheLock);
            return NO;
        }
        if (old) {
            uint64_t osz = (uint64_t)old.payload.length;
            gCacheBytesUsed = (gCacheBytesUsed > osz) ? (gCacheBytesUsed - osz) : 0;
        }
        entry.fromPreRender = fromPreRender;
        entry.generation = gCacheGenerationLocked;
        entry.lastUseSeq = ++gCacheAccessSeq;
        gFrameCache[@(entry.frameIndex)] = entry;
        gCacheBytesUsed += (uint64_t)entry.payload.length;
        AMEditorPerfEvictLockedToBudget(budget);
        committed = (gFrameCache[@(entry.frameIndex)] == entry);
        evictedOldFrames = gFrameCache.count < countBefore;
        if (fromPreRender && !committed) atomic_store(&gPreRenderCapacityToken, preRenderToken);
    }
    os_unfair_lock_unlock(&gCacheLock);
    if (committed && fromPreRender) atomic_fetch_add(&gStatPreRenderStored, 1);
    if (committed || evictedOldFrames) {
        atomic_fetch_add(&gStatCacheMutationSeq, 1);
        AMEditorPerfUpdateCacheBarOnMain();
    }
    return committed;
}

// MARK: - v17 完备输出依赖强指纹的跨退出/跨进程缓存保留（含渲染器身份、云效果/插件版本与非音视频外部资源内容校验，fail-closed）

static NSString * _Nullable AMEditorPerfSHA256HexOfBytes(const void *bytes, size_t len) {
    if (!bytes && len > 0) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes ?: "", (CC_LONG)len, digest);
    static const char kHex[] = "0123456789abcdef";
    char out[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        out[i * 2] = kHex[(digest[i] >> 4) & 0x0F];
        out[i * 2 + 1] = kHex[digest[i] & 0x0F];
    }
    out[CC_SHA256_DIGEST_LENGTH * 2] = '\0';
    return [NSString stringWithUTF8String:out];
}

static NSString * _Nullable AMEditorPerfSHA256HexOfData(NSData * _Nullable data) {
    if (!data) return nil;
    return AMEditorPerfSHA256HexOfBytes(data.bytes, (size_t)data.length);
}

static NSString * _Nullable AMEditorPerfSHA256HexOfString(NSString * _Nullable str) {
    if (!str) return nil;
    NSData *d = [str dataUsingEncoding:NSUTF8StringEncoding];
    return d ? AMEditorPerfSHA256HexOfData(d) : nil;
}

static NSString * _Nullable AMEditorPerfSHA256HexOfFilePath(NSString * _Nullable path) {
    if (!path.length) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length < 32 || data.length > 16 * 1024 * 1024) return nil;
    return AMEditorPerfSHA256HexOfData(data);
}

static NSString * _Nullable AMEditorPerfMachOUUIDHexForHeader(const struct mach_header *hdr) {
    if (!hdr) return nil;
    const uint8_t *cmdPtr = NULL;
    uint32_t ncmds = 0;
    if (hdr->magic == MH_MAGIC_64) {
        const struct mach_header_64 *h64 = (const struct mach_header_64 *)hdr;
        ncmds = h64->ncmds;
        cmdPtr = (const uint8_t *)(h64 + 1);
    } else if (hdr->magic == MH_MAGIC) {
        ncmds = hdr->ncmds;
        cmdPtr = (const uint8_t *)(hdr + 1);
    } else {
        return nil;
    }
    for (uint32_t i = 0; i < ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (!lc->cmdsize) break;
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *uc = (const struct uuid_command *)lc;
            static const char kHex[] = "0123456789abcdef";
            char out[33];
            for (int b = 0; b < 16; b++) {
                out[b * 2] = kHex[(uc->uuid[b] >> 4) & 0x0F];
                out[b * 2 + 1] = kHex[uc->uuid[b] & 0x0F];
            }
            out[32] = '\0';
            return [NSString stringWithUTF8String:out];
        }
        cmdPtr += lc->cmdsize;
    }
    return nil;
}

static NSString *AMEditorPerfComputeBundledEffectsDigest(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *resURL = NSBundle.mainBundle.resourceURL;
        NSURL *fxURL = resURL ? [resURL URLByAppendingPathComponent:@"BuiltinEffects" isDirectory:YES] : nil;
        BOOL isDir = NO;
        if (!fxURL.path.length || ![NSFileManager.defaultManager fileExistsAtPath:fxURL.path isDirectory:&isDir] || !isDir) {
            cached = @"none";
            return;
        }
        NSString *rootPath = fxURL.URLByStandardizingPath.path;
        NSString *prefix = [rootPath stringByAppendingString:@"/"];
        NSMutableArray<NSString *> *entries = [NSMutableArray array];
        NSDirectoryEnumerator<NSURL *> *en = [NSFileManager.defaultManager
            enumeratorAtURL:fxURL
            includingPropertiesForKeys:@[NSURLIsRegularFileKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles
            errorHandler:nil];
        NSUInteger count = 0;
        for (NSURL *u in en) {
            if (count >= 4096) break;
            NSNumber *isReg = nil;
            if (![u getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] || !isReg.boolValue) continue;
            NSString *full = u.URLByStandardizingPath.path;
            if (![full hasPrefix:prefix]) continue;
            NSString *rel = [full substringFromIndex:prefix.length];
            struct stat st;
            if (stat(full.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode)) {
                [entries addObject:[NSString stringWithFormat:@"%@:%llu:%ld.%09ld",
                                    rel, (unsigned long long)st.st_size,
                                    (long)st.st_mtimespec.tv_sec, (long)st.st_mtimespec.tv_nsec]];
                count++;
            }
        }
        [entries sortUsingSelector:@selector(compare:)];
        cached = AMEditorPerfSHA256HexOfString([entries componentsJoinedByString:@"\n"]) ?: @"empty";
    });
    return cached ?: @"none";
}

static NSString *AMEditorPerfComputeRendererIdentityDigest(void) {
    if (gAuditRendererIdentityOverride.length > 0) {
        return AMEditorPerfSHA256HexOfString([@"audit_renderer|" stringByAppendingString:gAuditRendererIdentityOverride]) ?: @"";
    }
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *info = NSBundle.mainBundle.infoDictionary ?: @{};
        NSString *bundleID = [info[@"CFBundleIdentifier"] isKindOfClass:NSString.class] ? info[@"CFBundleIdentifier"] : @"";
        NSString *shortVer = [info[@"CFBundleShortVersionString"] isKindOfClass:NSString.class] ? info[@"CFBundleShortVersionString"] : @"";
        NSString *bundleVer = [info[@"CFBundleVersion"] isKindOfClass:NSString.class] ? info[@"CFBundleVersion"] : @"";
        NSString *relCode = info[@"AMProjReleaseCode"] ? [NSString stringWithFormat:@"%@", info[@"AMProjReleaseCode"]] : @"";
        NSString *relBuild = [info[@"AMProjReleaseBuild"] isKindOfClass:NSString.class] ? info[@"AMProjReleaseBuild"] : @"";
        NSString *relDate = [info[@"AMProjReleaseDate"] isKindOfClass:NSString.class] ? info[@"AMProjReleaseDate"] : @"";
        NSString *libProt = [info[@"AMLibraryProtection"] isKindOfClass:NSString.class] ? info[@"AMLibraryProtection"] : @"";
#ifdef AMPROJ_RELEASE_CODE
        long compiledRelCode = (long)(AMPROJ_RELEASE_CODE);
#else
        long compiledRelCode = 0;
#endif
#ifdef AMPROJ_CLIENT_BUILD_ID
        NSString *compiledBuild = @AMPROJ_CLIENT_BUILD_ID;
#else
        NSString *compiledBuild = @"dev";
#endif
#ifdef AMPROJ_CLIENT_RELEASE_DATE
        NSString *compiledDate = @AMPROJ_CLIENT_RELEASE_DATE;
#else
        NSString *compiledDate = @"0";
#endif
        NSString *osVer = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"";
        NSString *appUUID = AMEditorPerfMachOUUIDHexForHeader(_dyld_get_image_header(0)) ?: @"no_app_uuid";
        NSString *dylibUUID = @"no_dylib_uuid";
        Dl_info dlInfo;
        if (dladdr((const void *)&AMEditorPerformanceInstall, &dlInfo) != 0 && dlInfo.dli_fbase != NULL) {
            dylibUUID = AMEditorPerfMachOUUIDHexForHeader((const struct mach_header *)dlInfo.dli_fbase) ?: @"no_dylib_uuid";
        }
        NSString *bundledFx = AMEditorPerfComputeBundledEffectsDigest();
        NSString *raw = [NSString stringWithFormat:
            @"amfc_v2|bid=%@|sv=%@|bv=%@|rc=%@|rb=%@|rd=%@|lp=%@|crc=%ld|cb=%@|cd=%@|os=%@|au=%@|du=%@|bfx=%@",
            bundleID, shortVer, bundleVer, relCode, relBuild, relDate, libProt,
            compiledRelCode, compiledBuild, compiledDate, osVer, appUUID, dylibUUID, bundledFx];
        cached = AMEditorPerfSHA256HexOfString(raw) ?: @"";
    });
    return cached ?: @"";
}

static NSDictionary<NSString *, id> * _Nullable AMEditorPerfQueryLiveCloudPluginsState(void) {
    if (gAuditCloudEffectsStateProviderSet) {
        return gAuditCloudEffectsStateProvider ? gAuditCloudEffectsStateProvider() : nil;
    }
    typedef NSDictionary<NSString *, id> * _Nullable (*AMCloudStateFn)(void);
    static AMCloudStateFn sCloudStateFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sCloudStateFn = (AMCloudStateFn)dlsym(RTLD_DEFAULT, "AMCloudPluginsCurrentState");
    });
    return sCloudStateFn ? sCloudStateFn() : nil;
}

static NSString * _Nullable AMEditorPerfComputeCloudEffectsIdentityDigest(BOOL *validOut) {
    if (validOut) *validOut = NO;
    NSDictionary<NSString *, id> *state = AMEditorPerfQueryLiveCloudPluginsState();
    if (!state) {
        if (validOut) *validOut = YES;
        return AMEditorPerfSHA256HexOfString(@"amcloud_v2|state=none");
    }
    if (![state isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    id protoObj = state[@"protocol_version"];
    id revObj = state[@"catalog_revision"];
    NSString *releaseID = [state[@"release_id"] isKindOfClass:NSString.class] ? state[@"release_id"] : @"";
    NSString *releaseSHA = [state[@"sha256"] isKindOfClass:NSString.class] ? [state[@"sha256"] lowercaseString] : @"";
    NSString *bundledFP = [state[@"bundled_effects_fingerprint"] isKindOfClass:NSString.class]
        ? [state[@"bundled_effects_fingerprint"] lowercaseString] : @"";
    id countObj = state[@"effect_count"];
    id pluginsObj = state[@"plugins"];

    BOOL hasAnchor = (pluginsObj != nil) || (releaseID.length > 0) || (revObj != nil) || (releaseSHA.length > 0);
    if (!hasAnchor) {
        return nil;
    }

    NSMutableArray<NSString *> *pluginDescs = [NSMutableArray array];
    if (pluginsObj != nil) {
        if (![pluginsObj isKindOfClass:NSArray.class]) {
            return nil;
        }
        for (id item in (NSArray *)pluginsObj) {
            if (![item isKindOfClass:NSDictionary.class]) return nil;
            NSDictionary *p = (NSDictionary *)item;
            NSString *pid = [p[@"id"] isKindOfClass:NSString.class] ? p[@"id"] : @"";
            NSString *vid = [p[@"version_id"] isKindOfClass:NSString.class] ? p[@"version_id"] : @"";
            NSString *sha = [p[@"sha256"] isKindOfClass:NSString.class] ? [p[@"sha256"] lowercaseString] : @"";
            if (!pid.length || !vid.length || !sha.length) return nil;
            NSString *kind = [p[@"kind"] isKindOfClass:NSString.class] ? p[@"kind"] : @"custom_plugin";
            NSString *eid = [p[@"effect_id"] isKindOfClass:NSString.class] ? p[@"effect_id"] : @"";
            NSString *tp = [p[@"target_path"] isKindOfClass:NSString.class] ? p[@"target_path"] : @"";
            BOOL lpo = [p[@"legacy_path_override"] respondsToSelector:@selector(boolValue)] && [p[@"legacy_path_override"] boolValue];
            [pluginDescs addObject:[NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%d",
                                    pid, vid, sha, kind, eid, tp, lpo ? 1 : 0]];
        }
        [pluginDescs sortUsingSelector:@selector(compare:)];
    }

    NSMutableString *raw = [NSMutableString stringWithFormat:
        @"amcloud_v2|state=active|proto=%@|rev=%@|rel=%@|rsha=%@|bfp=%@|cnt=%@",
        protoObj ?: @"", revObj ?: @"", releaseID, releaseSHA, bundledFP, countObj ?: @""];
    for (NSString *desc in pluginDescs) {
        [raw appendFormat:@"|P:%@", desc];
    }
    NSString *digest = AMEditorPerfSHA256HexOfString(raw);
    if (digest.length == 64 && validOut) *validOut = YES;
    return digest;
}

static BOOL AMEditorPerfIsLargeAVExtension(NSString *extLower) {
    if (!extLower.length) return NO;
    return [extLower isEqualToString:@"mp4"] || [extLower isEqualToString:@"mov"] ||
           [extLower isEqualToString:@"m4v"] || [extLower isEqualToString:@"mp3"] ||
           [extLower isEqualToString:@"m4a"] || [extLower isEqualToString:@"wav"] ||
           [extLower isEqualToString:@"aac"] || [extLower isEqualToString:@"aiff"];
}

// 强内容指纹：对所有非音视频资源（字体 .ttf/.otf/.ttc、图片 .png/.jpg/.webp、配置/着色器等 <= 64MB）及 <= 16MB 音视频
// 执行 100% 全文件流式 SHA-256（仅占 64KB 栈/堆缓冲，杜绝同大小同秒替换碰撞）；
// 对 > 16MB 大视频执行 size + 纳秒级 mtime + inode + 首/中/尾各 256KB SHA-256；无法读取一律返回 nil（fail-closed）。
static NSString * _Nullable AMEditorPerfHashLocalDependencyFileWithCache(
    NSString * _Nullable path,
    BOOL isAVKind,
    NSMutableDictionary<NSString *, NSString *> * _Nullable callHashCache) {
    if (!path.length) return nil;
    NSString *cacheKey = nil;
    if (callHashCache) {
        cacheKey = [NSString stringWithFormat:@"%d:%@", isAVKind ? 1 : 0, path];
        NSString *hit = callHashCache[cacheKey];
        if (hit.length) return hit;
    }
    const char *cpath = path.fileSystemRepresentation;
    if (!cpath || !cpath[0]) return nil;

    struct stat st;
    if (stat(cpath, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    uint64_t fSize = (uint64_t)st.st_size;

    FILE *fp = fopen(cpath, "rb");
    if (!fp) return nil;

    static const char kHex[] = "0123456789abcdef";
    uint64_t fullLimit = isAVKind ? (16ULL * 1024ULL * 1024ULL) : (64ULL * 1024ULL * 1024ULL);
    BOOL fullHash = (fSize <= fullLimit);
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t *buf = (uint8_t *)malloc(65536);
    if (!buf) {
        fclose(fp);
        return nil;
    }

    BOOL ioOK = YES;
    if (fullHash) {
        uint64_t totalRead = 0;
        while (totalRead < fSize) {
            size_t want = (size_t)MIN((uint64_t)65536, fSize - totalRead);
            size_t got = fread(buf, 1, want, fp);
            if (got == 0) {
                ioOK = NO;
                break;
            }
            CC_SHA256_Update(&ctx, buf, (CC_LONG)got);
            totalRead += (uint64_t)got;
        }
        if (totalRead != fSize || ferror(fp)) ioOK = NO;
    } else {
        const uint64_t sampleSpan = 262144ULL; // 256 KB
        uint64_t offsets[3] = {
            0ULL,
            (fSize > sampleSpan) ? ((fSize - sampleSpan) / 2ULL) : 0ULL,
            (fSize > sampleSpan) ? (fSize - sampleSpan) : 0ULL
        };
        for (int s = 0; s < 3 && ioOK; s++) {
            if (fseeko(fp, (off_t)offsets[s], SEEK_SET) != 0) {
                ioOK = NO;
                break;
            }
            uint64_t remain = MIN(sampleSpan, fSize - offsets[s]);
            while (remain > 0) {
                size_t want = (size_t)MIN((uint64_t)65536, remain);
                size_t got = fread(buf, 1, want, fp);
                if (got == 0) {
                    ioOK = NO;
                    break;
                }
                CC_SHA256_Update(&ctx, buf, (CC_LONG)got);
                remain -= (uint64_t)got;
            }
        }
        if (ferror(fp)) ioOK = NO;
    }
    free(buf);
    fclose(fp);
    if (!ioOK) return nil;

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2] = kHex[(digest[i] >> 4) & 0x0F];
        hex[i * 2 + 1] = kHex[digest[i] & 0x0F];
    }
    hex[CC_SHA256_DIGEST_LENGTH * 2] = '\0';
    NSString *hexStr = [NSString stringWithUTF8String:hex];
    NSString *res = fullHash
        ? [NSString stringWithFormat:@"full:%llu:%@", (unsigned long long)fSize, hexStr]
        : [NSString stringWithFormat:@"sampled:%llu:%ld.%09ld:%llu:%@",
           (unsigned long long)fSize,
           (long)st.st_mtimespec.tv_sec,
           (long)st.st_mtimespec.tv_nsec,
           (unsigned long long)st.st_ino,
           hexStr];
    if (callHashCache && cacheKey && res.length) {
        callHashCache[cacheKey] = res;
    }
    return res;
}

static NSString * _Nullable AMEditorPerfHashLocalDependencyFile(NSString * _Nullable path, BOOL isAVKind) {
    return AMEditorPerfHashLocalDependencyFileWithCache(path, isAVKind, nil);
}

static BOOL AMEditorPerfIsSafeFlatFilename(NSString * _Nullable name) {
    if (!name.length || name.length > 255) return NO;
    if ([name isEqualToString:@"."] || [name isEqualToString:@".."] ||
        [name containsString:@"/"] || [name containsString:@"\\"] ||
        ![name.lastPathComponent isEqualToString:name]) {
        return NO;
    }
    return ([name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound);
}

static NSString * _Nullable AMEditorPerfExtractAMInternalFilename(NSString *ref) {
    NSURLComponents *comps = [NSURLComponents componentsWithString:ref];
    if (!comps || ![comps.scheme.lowercaseString isEqualToString:@"am-internal"] ||
        comps.host.length || comps.user.length || comps.password.length ||
        comps.port || comps.query != nil || comps.fragment != nil) {
        return nil;
    }
    NSString *p = comps.percentEncodedPath.stringByRemovingPercentEncoding ?: comps.path;
    while ([p hasPrefix:@"/"]) p = [p substringFromIndex:1];
    return (AMEditorPerfIsSafeFlatFilename(p) && p.pathExtension.length > 0) ? p : nil;
}

static NSString * _Nullable AMEditorPerfExtractImportedFontFilename(NSString *ref) {
    NSURLComponents *comps = [NSURLComponents componentsWithString:ref];
    if (!comps || comps.scheme.length || comps.host.length ||
        comps.user.length || comps.password.length || comps.port || comps.fragment != nil) {
        return nil;
    }
    NSString *p = comps.percentEncodedPath.stringByRemovingPercentEncoding ?: comps.path;
    while ([p hasPrefix:@"/"]) p = [p substringFromIndex:1];
    if (![p isEqualToString:@"imported"] || comps.queryItems.count != 1) return nil;
    NSURLQueryItem *q = comps.queryItems.firstObject;
    if (![q.name isEqualToString:@"name"] || !q.value.length) return nil;
    NSString *fn = q.value.stringByRemovingPercentEncoding ?: q.value;
    return AMEditorPerfIsSafeFlatFilename(fn) ? fn : nil;
}

@interface AMProjectDepXMLScanner : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *effectIDs;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *depKeys;
@property (nonatomic, assign) BOOL parseFailed;
@end

@implementation AMProjectDepXMLScanner
- (instancetype)init {
    self = [super init];
    if (self) {
        _effectIDs = [NSMutableOrderedSet orderedSet];
        _depKeys = [NSMutableOrderedSet orderedSet];
    }
    return self;
}

- (void)parser:(NSXMLParser *)parser
didStartElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName
    attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    (void)parser; (void)namespaceURI; (void)qName;
    if ([elementName caseInsensitiveCompare:@"effect"] == NSOrderedSame) {
        NSString *eid = [attributeDict[@"id"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (eid.length) [self.effectIDs addObject:eid];
    }
    static NSSet<NSString *> *sResourceAttrKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sResourceAttrKeys = [NSSet setWithArray:@[
            @"uri", @"src", @"source", @"fillimage", @"fillvideo",
            @"file", @"path", @"lut", @"shader", @"texture", @"mask"
        ]];
    });
    for (NSString *rawKey in attributeDict) {
        NSString *lk = rawKey.lowercaseString;
        if ([lk isEqualToString:@"xmlns"] || [lk hasPrefix:@"xmlns:"] || [lk hasPrefix:@"xsi:"]) continue;
        NSString *val = [attributeDict[rawKey] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!val.length) continue;
        if ([lk isEqualToString:@"font"]) {
            [self.depKeys addObject:[@"font|" stringByAppendingString:val]];
            continue;
        }
        if ([sResourceAttrKeys containsObject:lk]) {
            [self.depKeys addObject:[@"media|" stringByAppendingString:val]];
            continue;
        }
        NSString *low = val.lowercaseString;
        if ([low hasPrefix:@"am-internal:"] || [low hasPrefix:@"amproj:"] ||
            [low hasPrefix:@"file://"] || [low hasPrefix:@"phasset-"] ||
            [low hasPrefix:@"ph://"] || [low hasPrefix:@"assets-library://"] ||
            [low hasPrefix:@"imported?name="]) {
            [self.depKeys addObject:[@"attr|" stringByAppendingString:val]];
        }
    }
}

- (void)parser:(NSXMLParser *)parser parseErrorOccurred:(NSError *)parseError {
    (void)parser; (void)parseError;
    self.parseFailed = YES;
}
@end

static NSString * _Nullable AMEditorPerfFindFlatFileInSearchDirs(NSString *filename,
                                                                 NSArray<NSString *> *searchDirs,
                                                                 NSDictionary<NSString *, NSString *> * _Nullable avTrackPathsByLowerName) {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in searchDirs) {
        if (!dir.length) continue;
        NSString *candidate = [dir stringByAppendingPathComponent:filename];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:candidate isDirectory:&isDir] && !isDir) {
            return candidate;
        }
    }
    // 大小写不敏感兜底（仅查明确给定目录的浅层文件，不递归扫全盘）
    NSString *lowerTarget = filename.lowercaseString;
    if (avTrackPathsByLowerName && avTrackPathsByLowerName[lowerTarget].length) {
        NSString *avp = avTrackPathsByLowerName[lowerTarget];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:avp isDirectory:&isDir] && !isDir) {
            return avp;
        }
    }
    for (NSString *dir in searchDirs) {
        if (!dir.length) continue;
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *item in items) {
            if ([item caseInsensitiveCompare:filename] == NSOrderedSame) {
                NSString *candidate = [dir stringByAppendingPathComponent:item];
                BOOL isDir = NO;
                if ([fm fileExistsAtPath:candidate isDirectory:&isDir] && !isDir) {
                    return candidate;
                }
            }
        }
    }
    return nil;
}

static NSString * _Nullable AMEditorPerfComputeDepPathsDigestWithCache(
    NSArray<NSString *> *depPaths,
    NSMutableDictionary<NSString *, NSString *> * _Nullable callHashCache) {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:depPaths.count];
    for (NSString *p in depPaths) {
        BOOL isAV = AMEditorPerfIsLargeAVExtension(p.pathExtension.lowercaseString);
        NSString *h = AMEditorPerfHashLocalDependencyFileWithCache(p, isAV, callHashCache);
        if (!h.length) return nil;
        [parts addObject:[NSString stringWithFormat:@"%@=%@", p, h]];
    }
    return AMEditorPerfSHA256HexOfString([parts componentsJoinedByString:@"\n"]);
}

static NSString * _Nullable AMEditorPerfComputeDepPathsDigest(NSArray<NSString *> *depPaths) {
    return AMEditorPerfComputeDepPathsDigestWithCache(depPaths, nil);
}

static NSString * _Nullable AMEditorPerfResolveAndHashXMLDependenciesWithCache(
    NSData *xmlData,
    NSString *xmlPath,
    NSDictionary<NSString *, NSString *> * _Nullable avTrackPathsByLowerName,
    NSString *libDir,
    NSMutableDictionary<NSString *, NSString *> * _Nullable callHashCache,
    NSArray<NSString *> * __autoreleasing *resolvedPathsOut,
    NSUInteger *effectCountOut,
    NSString * __autoreleasing *failReasonOut) {
    if (resolvedPathsOut) *resolvedPathsOut = @[];
    if (effectCountOut) *effectCountOut = 0;
    if (failReasonOut) *failReasonOut = nil;
    if (!xmlData.length) {
        if (failReasonOut) *failReasonOut = @"empty_xml";
        return nil;
    }

    AMProjectDepXMLScanner *scanner = [[AMProjectDepXMLScanner alloc] init];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:xmlData];
    parser.shouldProcessNamespaces = NO;
    parser.shouldResolveExternalEntities = NO;
    parser.delegate = scanner;
    BOOL parsed = [parser parse];
    if (!parsed || scanner.parseFailed) {
        if (failReasonOut) *failReasonOut = @"xml_parse_failed";
        return nil;
    }
    if (effectCountOut) *effectCountOut = scanner.effectIDs.count;

    NSString *xmlDir = xmlPath.stringByDeletingLastPathComponent ?: @"";
    NSMutableArray<NSString *> *mediaDirs = [NSMutableArray array];
    NSMutableArray<NSString *> *fontDirs = [NSMutableArray array];
    void (^addDir)(NSMutableArray<NSString *> *, NSString *) = ^(NSMutableArray<NSString *> *arr, NSString *d) {
        if (d.length && ![arr containsObject:d]) [arr addObject:d];
    };
    if (libDir.length) {
        addDir(mediaDirs, [libDir stringByAppendingPathComponent:@"project-dependencies"]);
        addDir(mediaDirs, [libDir stringByAppendingPathComponent:@"dlfonts"]);
        addDir(mediaDirs, [libDir stringByAppendingPathComponent:@"Fonts"]);
        addDir(mediaDirs, libDir);
        addDir(mediaDirs, [libDir stringByAppendingPathComponent:@"amproj-deps-backup"]);

        addDir(fontDirs, [libDir stringByAppendingPathComponent:@"dlfonts"]);
        addDir(fontDirs, [libDir stringByAppendingPathComponent:@"Fonts"]);
        addDir(fontDirs, [libDir stringByAppendingPathComponent:@"project-dependencies"]);
        addDir(fontDirs, libDir);
        addDir(fontDirs, [libDir stringByAppendingPathComponent:@"amproj-deps-backup"]);
    }
    if (xmlDir.length) {
        addDir(mediaDirs, xmlDir);
        addDir(mediaDirs, [xmlDir stringByAppendingPathComponent:@"Media"]);
        addDir(mediaDirs, [xmlDir stringByAppendingPathComponent:@"Assets"]);
        addDir(mediaDirs, [xmlDir stringByAppendingPathComponent:@"Resources"]);
        addDir(fontDirs, xmlDir);
    }
    if (!gAuditProjectLibraryDirOverride.length) {
        NSString *docsDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docsDir.length) {
            addDir(mediaDirs, docsDir);
            addDir(fontDirs, [docsDir stringByAppendingPathComponent:@"Fonts"]);
            addDir(fontDirs, docsDir);
        }
    } else if (libDir.length) {
        NSString *siblingDocs = [libDir.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Documents"];
        BOOL isDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:siblingDocs isDirectory:&isDir] && isDir) {
            addDir(mediaDirs, siblingDocs);
            addDir(fontDirs, [siblingDocs stringByAppendingPathComponent:@"Fonts"]);
            addDir(fontDirs, siblingDocs);
        }
    }

    NSArray<NSString *> *sortedKeys = [scanner.depKeys.array sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *digestParts = [NSMutableArray arrayWithCapacity:sortedKeys.count + scanner.effectIDs.count];
    NSMutableOrderedSet<NSString *> *resolvedPaths = [NSMutableOrderedSet orderedSet];

    NSArray<NSString *> *sortedEffects = [scanner.effectIDs.array sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *eid in sortedEffects) {
        [digestParts addObject:[@"FX:" stringByAppendingString:eid]];
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *entry in sortedKeys) {
        NSRange sep = [entry rangeOfString:@"|"];
        if (sep.location == NSNotFound) continue;
        NSString *kind = [entry substringToIndex:sep.location];
        NSString *ref = [entry substringFromIndex:sep.location + 1];
        NSString *low = ref.lowercaseString;

        // 1) 无法本地内容校验的远端/相册引用 -> 严格 fail-closed 拒绝跨会话复用！
        if ([low hasPrefix:@"phasset-"] || [low hasPrefix:@"ph://"] ||
            [low hasPrefix:@"assets-library://"] || [low hasPrefix:@"http://"] ||
            [low hasPrefix:@"https://"]) {
            if (failReasonOut) *failReasonOut = @"unresolved_dep:external_uri";
            return nil;
        }

        // 2) am-internal:///<FILENAME>（图片/字体/视频/音频等全部容器依赖）
        if ([low hasPrefix:@"am-internal:"]) {
            NSString *fn = AMEditorPerfExtractAMInternalFilename(ref);
            if (!fn.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:invalid_am_internal";
                return nil;
            }
            NSString *found = AMEditorPerfFindFlatFileInSearchDirs(
                fn,
                [kind isEqualToString:@"font"] ? fontDirs : mediaDirs,
                avTrackPathsByLowerName);
            if (!found.length) {
                if (failReasonOut) *failReasonOut = [kind isEqualToString:@"font"]
                    ? @"unresolved_dep:am_internal_font" : @"unresolved_dep:am_internal_media";
                return nil;
            }
            BOOL isAV = AMEditorPerfIsLargeAVExtension(found.pathExtension.lowercaseString);
            NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(found, isAV, callHashCache);
            if (!fh.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:unreadable_am_internal";
                return nil;
            }
            [resolvedPaths addObject:found];
            [digestParts addObject:[NSString stringWithFormat:@"DEP:%@:%@=%@", kind, ref, fh]];
            continue;
        }

        // 3) imported?name=<FILENAME>（AM 导入自定义字体）
        NSString *importedFont = AMEditorPerfExtractImportedFontFilename(ref);
        if (importedFont.length || [low hasPrefix:@"imported?"]) {
            if (!importedFont.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:invalid_imported_font";
                return nil;
            }
            NSString *found = AMEditorPerfFindFlatFileInSearchDirs(importedFont, fontDirs, nil);
            if (!found.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:imported_font_missing";
                return nil;
            }
            NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(found, NO, callHashCache);
            if (!fh.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:imported_font_unreadable";
                return nil;
            }
            [resolvedPaths addObject:found];
            [digestParts addObject:[NSString stringWithFormat:@"DEP:font:%@=%@", ref, fh]];
            continue;
        }

        // 4) file:// 或绝对路径 /...
        if ([low hasPrefix:@"file://"] || [ref hasPrefix:@"/"]) {
            NSString *p = [low hasPrefix:@"file://"] ? [NSURL URLWithString:ref].path : ref;
            BOOL isDir = NO;
            if (!p.length || ![fm fileExistsAtPath:p isDirectory:&isDir] || isDir) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:file_missing";
                return nil;
            }
            BOOL isAV = AMEditorPerfIsLargeAVExtension(p.pathExtension.lowercaseString);
            NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(p, isAV, callHashCache);
            if (!fh.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:file_unreadable";
                return nil;
            }
            [resolvedPaths addObject:p];
            [digestParts addObject:[NSString stringWithFormat:@"DEP:%@:%@=%@", kind, ref, fh]];
            continue;
        }

        // 5) amproj:<rel>
        if ([low hasPrefix:@"amproj:"]) {
            NSString *rel = [ref substringFromIndex:7];
            if (!AMEditorPerfIsSafeFlatFilename(rel)) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:invalid_amproj";
                return nil;
            }
            NSString *found = AMEditorPerfFindFlatFileInSearchDirs(rel, mediaDirs, avTrackPathsByLowerName);
            if (!found.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:amproj_missing";
                return nil;
            }
            BOOL isAV = AMEditorPerfIsLargeAVExtension(found.pathExtension.lowercaseString);
            NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(found, isAV, callHashCache);
            if (!fh.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:amproj_unreadable";
                return nil;
            }
            [resolvedPaths addObject:found];
            [digestParts addObject:[NSString stringWithFormat:@"DEP:%@:%@=%@", kind, ref, fh]];
            continue;
        }

        // 6) font 属性（自定义字体文件名或系统字体族名）
        if ([kind isEqualToString:@"font"]) {
            NSString *ext = ref.pathExtension.lowercaseString;
            BOOL looksLikeFile = ([ext isEqualToString:@"ttf"] || [ext isEqualToString:@"otf"] ||
                                  [ext isEqualToString:@"ttc"] || [ext isEqualToString:@"woff"] ||
                                  [ext isEqualToString:@"woff2"] || [ref containsString:@"/"] ||
                                  [ref containsString:@"\\"] || [ref containsString:@":"] ||
                                  [ref containsString:@"?"]);
            if (looksLikeFile) {
                if (!AMEditorPerfIsSafeFlatFilename(ref)) {
                    if (failReasonOut) *failReasonOut = @"unresolved_dep:unsafe_font";
                    return nil;
                }
                NSString *found = AMEditorPerfFindFlatFileInSearchDirs(ref, fontDirs, nil);
                if (found.length) {
                    NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(found, NO, callHashCache);
                    if (!fh.length) {
                        if (failReasonOut) *failReasonOut = @"unresolved_dep:font_unreadable";
                        return nil;
                    }
                    [resolvedPaths addObject:found];
                    [digestParts addObject:[NSString stringWithFormat:@"DEP:font:%@=%@", ref, fh]];
                    continue;
                }
                NSString *bundled = [NSBundle.mainBundle pathForResource:ref.stringByDeletingPathExtension ofType:ext];
                if (bundled.length) {
                    [digestParts addObject:[NSString stringWithFormat:@"DEP:bundled_font:%@", ref]];
                    continue;
                }
                if (failReasonOut) *failReasonOut = @"unresolved_dep:font_missing";
                return nil;
            }
            // 无扩展名裸字体名：若容器字体目录中存在对应本地字体文件（如 dlfonts/MyFont.ttf），按本地文件哈希；否则按系统/内置字体名绑定（随 OS + App UUID 校验）
            NSString *localFont = nil;
            for (NSString *candName in @[ref, [ref stringByAppendingString:@".ttf"], [ref stringByAppendingString:@".otf"], [ref stringByAppendingString:@".ttc"]]) {
                localFont = AMEditorPerfFindFlatFileInSearchDirs(candName, fontDirs, nil);
                if (localFont.length) break;
            }
            if (localFont.length) {
                NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(localFont, NO, callHashCache);
                if (!fh.length) {
                    if (failReasonOut) *failReasonOut = @"unresolved_dep:local_font_unreadable";
                    return nil;
                }
                [resolvedPaths addObject:localFont];
                [digestParts addObject:[NSString stringWithFormat:@"DEP:font:%@=%@", ref, fh]];
            } else {
                [digestParts addObject:[NSString stringWithFormat:@"DEP:sysfont:%@", ref]];
            }
            continue;
        }

        // 7) 其他 media/attr 属性：未知 scheme 或带扩展名但找不到本地文件 -> fail-closed
        if ([ref containsString:@"://"]) {
            if (failReasonOut) *failReasonOut = @"unresolved_dep:unknown_scheme";
            return nil;
        }
        if (ref.pathExtension.length > 0 && AMEditorPerfIsSafeFlatFilename(ref)) {
            NSString *found = AMEditorPerfFindFlatFileInSearchDirs(ref, mediaDirs, avTrackPathsByLowerName);
            if (!found.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:media_missing";
                return nil;
            }
            BOOL isAV = AMEditorPerfIsLargeAVExtension(found.pathExtension.lowercaseString);
            NSString *fh = AMEditorPerfHashLocalDependencyFileWithCache(found, isAV, callHashCache);
            if (!fh.length) {
                if (failReasonOut) *failReasonOut = @"unresolved_dep:media_unreadable";
                return nil;
            }
            [resolvedPaths addObject:found];
            [digestParts addObject:[NSString stringWithFormat:@"DEP:%@:%@=%@", kind, ref, fh]];
        } else {
            [digestParts addObject:[NSString stringWithFormat:@"DEP:lit:%@:%@", kind, ref]];
        }
    }

    NSArray<NSString *> *sortedPaths = [resolvedPaths.array sortedArrayUsingSelector:@selector(compare:)];
    if (resolvedPathsOut) *resolvedPathsOut = sortedPaths;
    return AMEditorPerfSHA256HexOfString([digestParts componentsJoinedByString:@"\n"]);
}

static NSString * _Nullable AMEditorPerfResolveAndHashXMLDependencies(
    NSData *xmlData,
    NSString *xmlPath,
    NSDictionary<NSString *, NSString *> * _Nullable avTrackPathsByLowerName,
    NSString *libDir,
    NSArray<NSString *> * __autoreleasing *resolvedPathsOut,
    NSUInteger *effectCountOut,
    NSString * __autoreleasing *failReasonOut) {
    return AMEditorPerfResolveAndHashXMLDependenciesWithCache(
        xmlData, xmlPath, avTrackPathsByLowerName, libDir, nil,
        resolvedPathsOut, effectCountOut, failReasonOut);
}

static BOOL AMEditorPerfVerifyBaselineDependenciesStillMatch(NSString * _Nullable xmlPath,
                                                             NSString * _Nullable baselineXMLHash,
                                                             NSString * _Nullable baselineCloudDigest,
                                                             NSString * _Nullable baselineRendererDigest,
                                                             NSArray<NSString *> * _Nullable depPaths,
                                                             NSString * _Nullable baselineDepDigest,
                                                             NSString * _Nullable baselineXMLDepsDigest,
                                                             NSDictionary<NSString *, NSString *> * _Nullable avTrackPaths) {
    if (!xmlPath.length || baselineXMLHash.length != 64 ||
        baselineCloudDigest.length != 64 || baselineRendererDigest.length != 64 ||
        baselineDepDigest.length != 64 || baselineXMLDepsDigest.length != 64) {
        return NO;
    }
    NSData *xmlData = [NSData dataWithContentsOfFile:xmlPath options:NSDataReadingMappedIfSafe error:nil];
    if (!xmlData || xmlData.length < 32 || xmlData.length > 16 * 1024 * 1024) return NO;
    NSString *nowXML = AMEditorPerfSHA256HexOfData(xmlData);
    if (!nowXML || ![nowXML isEqualToString:baselineXMLHash]) return NO;

    NSString *nowRenderer = AMEditorPerfComputeRendererIdentityDigest();
    if (!nowRenderer || ![nowRenderer isEqualToString:baselineRendererDigest]) return NO;

    BOOL cloudValid = NO;
    NSString *nowCloud = AMEditorPerfComputeCloudEffectsIdentityDigest(&cloudValid);
    if (!cloudValid || !nowCloud || ![nowCloud isEqualToString:baselineCloudDigest]) return NO;

    // 单次复核调用栈内局部去重缓存（绝不跨调用缓存），避免对大视频集合重复哈希 2 遍
    NSMutableDictionary<NSString *, NSString *> *callHashCache = [NSMutableDictionary dictionaryWithCapacity:depPaths.count + 8];
    NSString *nowDep = AMEditorPerfComputeDepPathsDigestWithCache(depPaths ?: @[], callHashCache);
    if (!nowDep || ![nowDep isEqualToString:baselineDepDigest]) return NO;

    // 二次全量解析 XML 外部依赖（覆盖退后台期间新增同名本地字体等场景）
    NSString *nowXMLDeps = AMEditorPerfResolveAndHashXMLDependenciesWithCache(
        xmlData, xmlPath, avTrackPaths, AMEditorPerfProjectLibraryDir(), callHashCache, NULL, NULL, NULL);
    if (!nowXMLDeps || ![nowXMLDeps isEqualToString:baselineXMLDepsDigest]) return NO;

    return YES;
}

static NSString * _Nullable AMEditorPerfExtractXMLAttr(NSString *sceneTag, NSString *attrName) {
    if (!sceneTag.length || !attrName.length) return nil;
    NSString *dq = [NSString stringWithFormat:@" %@=\"", attrName];
    NSRange r = [sceneTag rangeOfString:dq];
    NSString *quote = @"\"";
    if (r.location == NSNotFound) {
        NSString *sq = [NSString stringWithFormat:@" %@='", attrName];
        r = [sceneTag rangeOfString:sq];
        quote = @"'";
    }
    if (r.location == NSNotFound) return nil;
    NSUInteger start = NSMaxRange(r);
    if (start >= sceneTag.length) return nil;
    NSRange endR = [sceneTag rangeOfString:quote options:0 range:NSMakeRange(start, sceneTag.length - start)];
    if (endR.location == NSNotFound) return nil;
    return [sceneTag substringWithRange:NSMakeRange(start, endR.location - start)];
}

static BOOL AMEditorPerfParseSceneHeaderFromPrefix(NSData *prefixData,
                                                   double *widthOut,
                                                   double *heightOut,
                                                   double *fpsOut,
                                                   double *totalTimeMSOut,
                                                   NSString * __autoreleasing *titleOut) {
    if (!prefixData.length) return NO;
    NSString *head = [[NSString alloc] initWithData:prefixData encoding:NSUTF8StringEncoding];
    if (!head.length) {
        head = [[NSString alloc] initWithData:prefixData encoding:NSISOLatin1StringEncoding];
    }
    if (!head.length) return NO;
    NSRange sceneStart = [head rangeOfString:@"<scene "];
    if (sceneStart.location == NSNotFound) return NO;
    NSRange sceneEnd = [head rangeOfString:@">" options:0 range:NSMakeRange(sceneStart.location, head.length - sceneStart.location)];
    if (sceneEnd.location == NSNotFound) return NO;
    NSString *tag = [head substringWithRange:NSMakeRange(sceneStart.location, sceneEnd.location - sceneStart.location + 1)];

    NSString *wStr = AMEditorPerfExtractXMLAttr(tag, @"width");
    NSString *hStr = AMEditorPerfExtractXMLAttr(tag, @"height");
    NSString *fStr = AMEditorPerfExtractXMLAttr(tag, @"fps");
    NSString *tStr = AMEditorPerfExtractXMLAttr(tag, @"totalTime");
    if (!wStr.length || !hStr.length || !fStr.length || !tStr.length) return NO;

    double w = wStr.doubleValue;
    double h = hStr.doubleValue;
    double f = fStr.doubleValue;
    double tt = tStr.doubleValue;
    if (!isfinite(w) || !isfinite(h) || !isfinite(f) || !isfinite(tt) || w <= 0 || h <= 0 || f <= 0 || tt <= 0) {
        return NO;
    }
    if (widthOut) *widthOut = w;
    if (heightOut) *heightOut = h;
    if (fpsOut) *fpsOut = f;
    if (totalTimeMSOut) *totalTimeMSOut = tt;
    if (titleOut) *titleOut = AMEditorPerfExtractXMLAttr(tag, @"title");
    return YES;
}

static NSString *AMEditorPerfDiskSnapshotDir(void) {
    if (gAuditDiskCacheDirOverride.length) {
        return gAuditDiskCacheDirOverride;
    }
    NSString *cachesDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return cachesDir.length ? [cachesDir stringByAppendingPathComponent:@"AMProjExportFrameCache"] : @"";
}

static NSString *AMEditorPerfLegacyDiskSnapshotV2Path(void) {
    NSString *dir = AMEditorPerfDiskSnapshotDir();
    return dir.length ? [dir stringByAppendingPathComponent:@"snapshot_v2.bin"] : @"";
}

static NSString *AMEditorPerfDiskSnapshotPathForFingerprint(NSString * _Nullable fingerprint) {
    NSString *dir = AMEditorPerfDiskSnapshotDir();
    if (!dir.length || fingerprint.length < 16) return @"";
    NSString *fp16 = [[fingerprint substringToIndex:16] lowercaseString];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"snap_%@.bin", fp16]];
}

static NSString *AMEditorPerfDiskSnapshotFilePath(void) {
    NSString *dir = AMEditorPerfDiskSnapshotDir();
    if (!dir.length) return @"";
    os_unfair_lock_lock(&gDiskSnapPathLock);
    NSString *last = gLastWrittenDiskSnapshotPath;
    os_unfair_lock_unlock(&gDiskSnapPathLock);
    if (last.length > 0 && [[last stringByDeletingLastPathComponent] isEqualToString:dir]) {
        return last;
    }
    return AMEditorPerfLegacyDiskSnapshotV2Path();
}

static NSString *AMEditorPerfLegacyDiskSnapshotV1Path(void) {
    NSString *dir = AMEditorPerfDiskSnapshotDir();
    return dir.length ? [dir stringByAppendingPathComponent:@"snapshot_v1.bin"] : @"";
}

static NSString *AMEditorPerfProjectLibraryDir(void) {
    if (gAuditProjectLibraryDirOverride.length) {
        return gAuditProjectLibraryDirOverride;
    }
    NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    return lib ?: @"";
}

static void AMEditorPerfCollectVisibleTextsFromView(UIView * _Nullable view,
                                                    int depth,
                                                    NSMutableSet<NSString *> *outSet) {
    if (!view || depth > 8 || outSet.count >= 48 || view.hidden || view.alpha < 0.01) return;
    if ([view isKindOfClass:UILabel.class]) {
        NSString *t = [((UILabel *)view).text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length >= 1 && t.length <= 128) {
            [outSet addObject:t];
        }
    }
    for (UIView *sub in view.subviews) {
        AMEditorPerfCollectVisibleTextsFromView(sub, depth + 1, outSet);
        if (outSet.count >= 48) break;
    }
}

static BOOL AMEditorPerfAssetHasRealMediaSegments(AVAsset * _Nullable asset) {
    if (!asset || ![asset respondsToSelector:@selector(tracks)]) return NO;
    NSArray *tracks = ((id (*)(id, SEL))objc_msgSend)(asset, @selector(tracks));
    if (![tracks isKindOfClass:NSArray.class] || !tracks.count) return NO;
    for (id tr in tracks) {
        if (!tr || ![tr respondsToSelector:@selector(segments)]) continue;
        NSArray *segs = ((id (*)(id, SEL))objc_msgSend)(tr, @selector(segments));
        if (![segs isKindOfClass:NSArray.class]) continue;
        for (id seg in segs) {
            if (!seg) continue;
            BOOL isEmpty = NO;
            if ([seg respondsToSelector:@selector(isEmpty)]) {
                isEmpty = ((BOOL (*)(id, SEL))objc_msgSend)(seg, @selector(isEmpty));
            }
            if (isEmpty) continue;
            NSURL *srcURL = nil;
            if ([seg respondsToSelector:@selector(sourceURL)]) {
                id u = ((id (*)(id, SEL))objc_msgSend)(seg, @selector(sourceURL));
                if ([u isKindOfClass:NSURL.class]) srcURL = (NSURL *)u;
            }
            if (!srcURL) continue;
            if (!srcURL.isFileURL || !srcURL.path.length) {
                return YES;
            }
            NSString *baseName = srcURL.lastPathComponent ?: @"";
            NSString *low = baseName.lowercaseString;
            if (baseName.length < 6 ||
                [low containsString:@"blank"] ||
                [low containsString:@"silence"] ||
                [low containsString:@"empty"]) {
                continue;
            }
            return YES;
        }
    }
    return NO;
}

static NSString *AMEditorPerfCanonicalDirPath(NSString * _Nullable dir) {
    if (!dir.length) return @"";
    NSString *p = [[dir stringByStandardizingPath] stringByResolvingSymlinksInPath];
    while (p.length > 1 && [p hasSuffix:@"/"]) {
        p = [p substringToIndex:p.length - 1];
    }
    return p ?: @"";
}

static void AMEditorPerfMaybeRecordProjectXMLPathDuringLoad(NSString * _Nullable path) {
    void *slot = tCapturedProjectXMLPathsPtr;
    if (__builtin_expect(slot == NULL, 1)) return;
    if (![path isKindOfClass:NSString.class] || path.length < 5) return;
    if (![path.pathExtension.lowercaseString isEqualToString:@"xml"]) return;
    // 防重入保护：标准化与符号链接解析期间暂时清空 TLS 槽
    tCapturedProjectXMLPathsPtr = NULL;
    @try {
        NSString *libDir = AMEditorPerfProjectLibraryDir();
        if (!libDir.length) return;
        NSString *stdPath = [path stringByStandardizingPath];
        NSString *canonParent = AMEditorPerfCanonicalDirPath([stdPath stringByDeletingLastPathComponent]);
        NSString *canonLib = AMEditorPerfCanonicalDirPath(libDir);
        if (!canonParent.length || !canonLib.length || ![canonParent isEqualToString:canonLib]) return;
        NSString *canonFull = [canonLib stringByAppendingPathComponent:stdPath.lastPathComponent];
        NSMutableOrderedSet<NSString *> *captured = (__bridge NSMutableOrderedSet<NSString *> *)slot;
        [captured addObject:canonFull];
    } @finally {
        tCapturedProjectXMLPathsPtr = slot;
    }
}

static NSString * _Nullable AMEditorPerfAuthoritativeXMLPathForProjectVC(UIViewController * _Nullable vc) {
    if (!vc) return nil;
    NSString *rawPath = objc_getAssociatedObject(vc, kAMProjectAuthoritativeXMLPathKey);
    if (![rawPath isKindOfClass:NSString.class] || !rawPath.length) {
        SEL testSel = NSSelectorFromString(@"am_authoritativeProjectXMLPath");
        if (testSel && [vc respondsToSelector:testSel]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(vc, testSel);
            if ([v isKindOfClass:NSString.class]) rawPath = (NSString *)v;
        }
    }
    if (![rawPath isKindOfClass:NSString.class] || !rawPath.length) return nil;
    if (![rawPath.pathExtension.lowercaseString isEqualToString:@"xml"]) return nil;
    NSString *libDir = AMEditorPerfProjectLibraryDir();
    if (!libDir.length) return nil;
    NSString *stdPath = [rawPath stringByStandardizingPath];
    NSString *canonParent = AMEditorPerfCanonicalDirPath([stdPath stringByDeletingLastPathComponent]);
    NSString *canonLib = AMEditorPerfCanonicalDirPath(libDir);
    if (!canonParent.length || !canonLib.length || ![canonParent isEqualToString:canonLib]) return nil;
    return [canonLib stringByAppendingPathComponent:stdPath.lastPathComponent];
}

static BOOL AMEditorPerfAuthoritativeXMLMatchesShortDuration(UIViewController * _Nullable vc, double dur) {
    if (!vc || dur <= 0.0 || dur > kAMStartupPlaceholderMaxDur) return NO;
    NSNumber *cachedDur = objc_getAssociatedObject(vc, kAMProjectAuthXMLShortDurKey);
    if (cachedDur) {
        double d = cachedDur.doubleValue;
        return (d > 0.0 && d <= kAMStartupPlaceholderMaxDur + 0.05 && fabs(d - dur) <= 0.05);
    }
    NSString *authPath = AMEditorPerfAuthoritativeXMLPathForProjectVC(vc);
    if (!authPath.length) return NO;
    double parsedDur = -1.0;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:authPath];
    if (fh) {
        NSData *prefix = [fh readDataOfLength:4096];
        [fh closeFile];
        double xw = 0, xh = 0, xfps = 0, xtt = 0;
        NSString *xtitle = nil;
        if (AMEditorPerfParseSceneHeaderFromPrefix(prefix, &xw, &xh, &xfps, &xtt, &xtitle) && xtt > 0.0) {
            parsedDur = xtt / 1000.0;
        }
    }
    objc_setAssociatedObject(vc, kAMProjectAuthXMLShortDurKey, @(parsedDur), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return (parsedDur > 0.0 && parsedDur <= kAMStartupPlaceholderMaxDur + 0.05 && fabs(parsedDur - dur) <= 0.05);
}

static NSString * _Nullable AMEditorPerfBuildCompStructureDigestWithCache(
    AVAsset * _Nullable asset,
    double fps,
    double dur,
    CGSize rsz,
    NSMutableArray<NSString *> *mediaNamesOut,
    NSMutableDictionary<NSString *, NSString *> * _Nullable avTrackPathsByLowerNameOut,
    NSMutableDictionary<NSString *, NSString *> * _Nullable callHashCache,
    BOOL *unverifiedOut) {
    if (unverifiedOut) *unverifiedOut = NO;
    // 确定性摘要：不依赖 Swift Dictionary 遍历顺序、动态 trackID 或临时 blank/silence 占位轨，
    // 且对每条真实音视频轨执行内容强哈希（不可校验 URL/不可读文件一律 fail-closed）。
    NSMutableString *sig = [NSMutableString stringWithFormat:@"rsz=%ldx%ld|fps=%ld|dur=%lld",
                            (long)llround(rsz.width),
                            (long)llround(rsz.height),
                            (long)llround(fps * 100.0),
                            (long long)llround(dur * 10.0)];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
    NSMutableSet<NSString *> *mediaDescriptors = [NSMutableSet set];

    if (asset && [asset respondsToSelector:@selector(tracks)]) {
        NSArray *tracks = ((id (*)(id, SEL))objc_msgSend)(asset, @selector(tracks));
        if ([tracks isKindOfClass:NSArray.class]) {
            for (id tr in tracks) {
                if (!tr || ![tr respondsToSelector:@selector(segments)]) continue;
                NSArray *segs = ((id (*)(id, SEL))objc_msgSend)(tr, @selector(segments));
                if (![segs isKindOfClass:NSArray.class]) continue;
                for (id seg in segs) {
                    if (!seg) continue;
                    BOOL isEmpty = NO;
                    if ([seg respondsToSelector:@selector(isEmpty)]) {
                        isEmpty = ((BOOL (*)(id, SEL))objc_msgSend)(seg, @selector(isEmpty));
                    }
                    if (isEmpty) continue;
                    NSURL *srcURL = nil;
                    if ([seg respondsToSelector:@selector(sourceURL)]) {
                        id u = ((id (*)(id, SEL))objc_msgSend)(seg, @selector(sourceURL));
                        if ([u isKindOfClass:NSURL.class]) srcURL = (NSURL *)u;
                    }
                    if (!srcURL) continue;
                    if (!srcURL.isFileURL || !srcURL.path.length) {
                        if (unverifiedOut) *unverifiedOut = YES;
                        return nil;
                    }
                    NSString *baseName = srcURL.lastPathComponent ?: @"";
                    NSString *low = baseName.lowercaseString;
                    if (baseName.length < 6 ||
                        [low containsString:@"blank"] ||
                        [low containsString:@"silence"] ||
                        [low containsString:@"empty"]) {
                        continue;
                    }
                    NSString *fileDigest = AMEditorPerfHashLocalDependencyFileWithCache(srcURL.path, YES, callHashCache);
                    if (!fileDigest.length) {
                        if (unverifiedOut) *unverifiedOut = YES;
                        return nil;
                    }
                    if (![seenNames containsObject:baseName]) {
                        [seenNames addObject:baseName];
                        [mediaNamesOut addObject:baseName];
                    }
                    if (avTrackPathsByLowerNameOut && !avTrackPathsByLowerNameOut[low]) {
                        avTrackPathsByLowerNameOut[low] = srcURL.path;
                    }
                    [mediaDescriptors addObject:[NSString stringWithFormat:@"%@=%@", baseName, fileDigest]];
                }
            }
        }
    }
    if (mediaDescriptors.count > 0) {
        NSArray<NSString *> *sorted = [mediaDescriptors.allObjects sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *desc in sorted) {
            [sig appendFormat:@"|M:%@", desc];
        }
    }
    return AMEditorPerfSHA256HexOfString(sig) ?: @"";
}

static NSString * _Nullable AMEditorPerfBuildCompStructureDigest(
    AVAsset * _Nullable asset,
    double fps,
    double dur,
    CGSize rsz,
    NSMutableArray<NSString *> *mediaNamesOut,
    NSMutableDictionary<NSString *, NSString *> * _Nullable avTrackPathsByLowerNameOut,
    BOOL *unverifiedOut) {
    return AMEditorPerfBuildCompStructureDigestWithCache(
        asset, fps, dur, rsz, mediaNamesOut, avTrackPathsByLowerNameOut, nil, unverifiedOut);
}

typedef struct __attribute__((packed)) {
    char magic[8];           // "AMFC0002"
    uint32_t version;        // 2
    uint32_t frameCount;
    double fps;
    double duration;
    double width;
    double height;
    char fingerprint[64];    // 64 ASCII hex chars (not NUL terminated)
} AMDiskSnapshotHeader;

typedef struct __attribute__((packed)) {
    int64_t frameIndex;
    uint32_t width;
    uint32_t height;
    uint32_t rawBytes;
    uint32_t payloadLen;
    uint32_t flags;          // bit 0: compressed, bit 1: isDraftQuality
    float renderCostMS;
} AMDiskSnapshotFrameHeader;

typedef struct __attribute__((packed)) {
    char magic[8];           // "AMFCEND2"
    uint32_t frameCount;
    uint64_t totalPayloadBytes;
    uint64_t fnvHash;
} AMDiskSnapshotTrailer;

static inline uint64_t AMEditorPerfFNV1aUpdate(uint64_t h, const uint8_t *bytes, size_t len) {
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)bytes[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static void AMEditorPerfPruneDiskSnapshotPool(NSString *dir, NSString * _Nullable keepFileName) {
    if (!dir.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
    if (!entries.count) return;

    NSMutableArray<NSDictionary *> *poolFiles = [NSMutableArray array];
    for (NSString *name in entries) {
        if ([name hasPrefix:@"snap_"] && [name hasSuffix:@".bin.tmp"]) {
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
            continue;
        }
        if (!([name hasPrefix:@"snap_"] && [name hasSuffix:@".bin"])) continue;
        NSString *fullPath = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(fullPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        BOOL isKeep = (keepFileName.length > 0 && [name isEqualToString:keepFileName]);
        [poolFiles addObject:@{
            @"name": name,
            @"path": fullPath,
            @"size": @((unsigned long long)st.st_size),
            @"sec": @((int64_t)st.st_mtimespec.tv_sec),
            @"nsec": @((int64_t)st.st_mtimespec.tv_nsec),
            @"keep": @(isKeep),
        }];
    }
    if (!poolFiles.count) return;

    [poolFiles sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL aKeep = [a[@"keep"] boolValue];
        BOOL bKeep = [b[@"keep"] boolValue];
        if (aKeep != bKeep) return aKeep ? NSOrderedAscending : NSOrderedDescending;
        int64_t aSec = [a[@"sec"] longLongValue];
        int64_t bSec = [b[@"sec"] longLongValue];
        if (aSec != bSec) return (aSec > bSec) ? NSOrderedAscending : NSOrderedDescending;
        int64_t aNSec = [a[@"nsec"] longLongValue];
        int64_t bNSec = [b[@"nsec"] longLongValue];
        if (aNSec != bNSec) return (aNSec > bNSec) ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"name"] compare:b[@"name"]];
    }];

    NSUInteger keptCount = 0;
    uint64_t keptBytes = 0;
    for (NSDictionary *item in poolFiles) {
        BOOL isKeep = [item[@"keep"] boolValue];
        uint64_t sz = [item[@"size"] unsignedLongLongValue];
        if (isKeep) {
            keptCount++;
            keptBytes += sz;
            continue;
        }
        if (keptCount < kAMDiskSnapshotPoolMaxProjects &&
            keptBytes + sz <= kAMDiskSnapshotPoolMaxTotalBytes) {
            keptCount++;
            keptBytes += sz;
        } else {
            [fm removeItemAtPath:item[@"path"] error:nil];
        }
    }
}

// 同一串行磁盘队列内比较快照。校验模式不保留帧，仅当旧快照覆盖更多帧时才扫描全文件。
static AMParkedFrameSnapshot * _Nullable AMEditorPerfScanSnapshot(NSString *filePath,
                                                                  NSString *expectedFP,
                                                                  uint64_t payloadBudget,
                                                                  NSUInteger replacingCount,
                                                                  NSSet<NSNumber *> * _Nullable warmPrefix);

static BOOL AMEditorPerfPreserveLargerSnapshot(AMParkedFrameSnapshot *snap, NSString *finalPath,
                                              NSArray<AMCachedPreviewFrame *> *kept) {
    NSUInteger replacingCount = kept.count;
    if (!replacingCount || replacingCount >= kAMDiskSnapshotMaxFrames) return NO;

    // A rapid reopen may only have hydrated part of a larger archive. Protect it unless
    // today's contiguous pre-render adds playback coverage missing from that archive.
    NSMutableSet<NSNumber *> *prefix = [NSMutableSet set];
    int64_t start = kept.firstObject.frameIndex;
    NSUInteger limit = (NSUInteger)AMEditorPerfPlayWindowFrames(snap.fps);
    BOOL containsFreshPreRender = NO;
    for (AMCachedPreviewFrame *frame in kept) {
        if (prefix.count >= limit || frame.frameIndex - start != (int64_t)prefix.count) break;
        [prefix addObject:@(frame.frameIndex)];
        if (frame.fromPreRender && !frame.fromRestoredSnapshot) containsFreshPreRender = YES;
    }
    if (!containsFreshPreRender || prefix.count < 4) prefix = nil;
    BOOL preserve = AMEditorPerfScanSnapshot(finalPath, snap.fingerprint, 0, replacingCount, prefix) != nil;
    if (!preserve) {
        NSString *legacy = AMEditorPerfLegacyDiskSnapshotV2Path();
        preserve = AMEditorPerfScanSnapshot(legacy, snap.fingerprint, 0, replacingCount, prefix) != nil;
        if (preserve && rename(legacy.fileSystemRepresentation, finalPath.fileSystemRepresentation) == 0) {
            AMEditorPerfPruneDiskSnapshotPool(finalPath.stringByDeletingLastPathComponent, finalPath.lastPathComponent);
        }
    }
    if (!preserve) return NO;
    // 快速重进时指纹核验也在磁盘队列上；撤回本次小快照，避免 RAM 命中遮住完整磁盘帧。
    os_unfair_lock_lock(&gCacheLock);
    if (gParkedCacheSnapshot == snap) gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    return YES;
}

static BOOL AMEditorPerfWriteSnapshotToDiskAtomic(AMParkedFrameSnapshot *snap, BOOL forBackground) {
    if (!snap || snap.fingerprint.length != 64 || !snap.frames.count) return NO;
    NSString *dir = AMEditorPerfDiskSnapshotDir();
    NSString *finalPath = AMEditorPerfDiskSnapshotPathForFingerprint(snap.fingerprint);
    if (!dir.length || !finalPath.length) return NO;

    __block _Atomic BOOL bgExpired = false;
    NSUInteger bgTaskID = 0;
    BOOL hasBgTask = NO;
    if (forBackground) {
        UIApplication *app = UIApplication.sharedApplication;
        SEL beginSel = NSSelectorFromString(@"beginBackgroundTaskWithName:expirationHandler:");
        if (app && [app respondsToSelector:beginSel]) {
            void (^expHandler)(void) = ^{
                atomic_store(&bgExpired, true);
            };
            bgTaskID = ((NSUInteger (*)(id, SEL, NSString *, void (^)(void)))objc_msgSend)(
                app, beginSel, @"AMProjExportFrameSnapshot", expHandler);
            hasBgTask = (bgTaskID != 0);
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    // 清理旧版 v1 遗留文件，杜绝旧 schema 残留
    NSString *legacyV1 = AMEditorPerfLegacyDiskSnapshotV1Path();
    if (legacyV1.length) [fm removeItemAtPath:legacyV1 error:nil];
    NSString *tmpPath = [finalPath stringByAppendingString:@".tmp"];
    [fm removeItemAtPath:tmpPath error:nil];

    BOOL ok = NO;
    NSArray<AMCachedPreviewFrame *> *sorted = [snap.frames.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(AMCachedPreviewFrame *a, AMCachedPreviewFrame *b) {
            // Parked copies carry the selection order, so a bounded read keeps the warm prefix.
            if (a.lastUseSeq != b.lastUseSeq) return a.lastUseSeq < b.lastUseSeq ? NSOrderedAscending : NSOrderedDescending;
            if (a.frameIndex < b.frameIndex) return NSOrderedAscending;
            if (a.frameIndex > b.frameIndex) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    NSMutableArray<AMCachedPreviewFrame *> *kept = [NSMutableArray arrayWithCapacity:MIN(sorted.count, (NSUInteger)kAMDiskSnapshotMaxFrames)];
    uint64_t accumBytes = sizeof(AMDiskSnapshotHeader) + sizeof(AMDiskSnapshotTrailer);
    for (AMCachedPreviewFrame *f in sorted) {
        if (kept.count >= kAMDiskSnapshotMaxFrames) break;
        if (!AMEditorPerfFrameFitsSnapshot(f, snap.renderSize) ||
            f.payload.length > 4096ULL * 4096ULL * 4ULL) continue;
        uint64_t need = sizeof(AMDiskSnapshotFrameHeader) + (uint64_t)f.payload.length;
        if (accumBytes + need > kAMDiskSnapshotMaxBytes) continue;
        accumBytes += need;
        [kept addObject:f];
    }
    BOOL preserved = AMEditorPerfPreserveLargerSnapshot(snap, finalPath, kept);
    FILE *fp = (preserved || !kept.count) ? NULL : fopen(tmpPath.fileSystemRepresentation, "wb");
    if (fp) {
        AMDiskSnapshotHeader hdr;
        memset(&hdr, 0, sizeof(hdr));
        memcpy(hdr.magic, "AMFC0002", 8);
        hdr.version = 2;
        hdr.fps = snap.fps;
        hdr.duration = snap.duration;
        hdr.width = snap.renderSize.width;
        hdr.height = snap.renderSize.height;
        const char *fpUTF8 = snap.fingerprint.UTF8String;
        if (fpUTF8 && strlen(fpUTF8) == 64) {
            memcpy(hdr.fingerprint, fpUTF8, 64);
        }

        hdr.frameCount = (uint32_t)kept.count;

        uint64_t hash = 14695981039346656037ULL;
        uint64_t payloadTotal = 0;
        ok = (hdr.frameCount > 0) && (fwrite(&hdr, sizeof(hdr), 1, fp) == 1);
        hash = AMEditorPerfFNV1aUpdate(hash, (const uint8_t *)&hdr, sizeof(hdr));

        for (AMCachedPreviewFrame *f in kept) {
            if (!ok || atomic_load(&bgExpired)) {
                ok = NO;
                break;
            }
            AMDiskSnapshotFrameHeader fh;
            fh.frameIndex = f.frameIndex;
            fh.width = (uint32_t)f.width;
            fh.height = (uint32_t)f.height;
            fh.rawBytes = (uint32_t)f.rawBytes;
            fh.payloadLen = (uint32_t)f.payload.length;
            fh.flags = (f.compressed ? 1u : 0u) | (f.isDraftQuality ? 2u : 0u) | (f.fromPreRender ? 4u : 0u);
            fh.renderCostMS = f.renderCostMS;
            if (fwrite(&fh, sizeof(fh), 1, fp) != 1 ||
                fwrite(f.payload.bytes, 1, f.payload.length, fp) != f.payload.length) {
                ok = NO;
                break;
            }
            hash = AMEditorPerfFNV1aUpdate(hash, (const uint8_t *)&fh, sizeof(fh));
            hash = AMEditorPerfFNV1aUpdate(hash, (const uint8_t *)f.payload.bytes, f.payload.length);
            payloadTotal += (uint64_t)f.payload.length;
        }

        if (ok && !atomic_load(&bgExpired)) {
            AMDiskSnapshotTrailer tr;
            memcpy(tr.magic, "AMFCEND2", 8);
            tr.frameCount = hdr.frameCount;
            tr.totalPayloadBytes = payloadTotal;
            tr.fnvHash = hash;
            ok = (fwrite(&tr, sizeof(tr), 1, fp) == 1) && (fflush(fp) == 0);
        }
        if (fclose(fp) != 0) ok = NO;
    }

    if (preserved) {
        ok = YES;
        AMEditorPerfTraceEvent(@"cache.disk_keep", @"reason=more_frames");
    } else if (ok && !atomic_load(&bgExpired)) {
        if (rename(tmpPath.fileSystemRepresentation, finalPath.fileSystemRepresentation) != 0) {
            ok = NO;
            [fm removeItemAtPath:tmpPath error:nil];
        } else {
            // 写入多工程新格式 snap_<fp16>.bin 成功后清理旧单槽 snapshot_v2.bin，并按 mtime LRU 裁剪超出配额的旧工程
            NSString *legacyV2 = AMEditorPerfLegacyDiskSnapshotV2Path();
            if (legacyV2.length) [fm removeItemAtPath:legacyV2 error:nil];
            os_unfair_lock_lock(&gDiskSnapPathLock);
            gLastWrittenDiskSnapshotPath = finalPath;
            os_unfair_lock_unlock(&gDiskSnapPathLock);
            AMEditorPerfPruneDiskSnapshotPool(dir, finalPath.lastPathComponent);
        }
    } else {
        [fm removeItemAtPath:tmpPath error:nil];
    }

    if (hasBgTask) {
        UIApplication *app = UIApplication.sharedApplication;
        SEL endSel = NSSelectorFromString(@"endBackgroundTask:");
        if (app && [app respondsToSelector:endSel]) {
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(app, endSel, bgTaskID);
        }
    }
    return ok;
}

static AMParkedFrameSnapshot * _Nullable AMEditorPerfScanSnapshot(NSString *filePath,
                                                                  NSString *expectedFP,
                                                                  uint64_t payloadBudget,
                                                                  NSUInteger replacingCount,
                                                                  NSSet<NSNumber *> * _Nullable warmPrefix) {
    if (!filePath.length || expectedFP.length != 64) return nil;

    FILE *fp = fopen(filePath.fileSystemRepresentation, "rb");
    if (!fp) return nil;

    AMDiskSnapshotHeader hdr;
    if (fread(&hdr, sizeof(hdr), 1, fp) != 1 ||
        memcmp(hdr.magic, "AMFC0002", 8) != 0 ||
        hdr.version != 2 ||
        !(hdr.width > 1 && hdr.width <= 4096 && hdr.height > 1 && hdr.height <= 4096) ||
        hdr.frameCount <= replacingCount ||
        hdr.frameCount > kAMDiskSnapshotMaxFrames) {
        fclose(fp);
        return nil;
    }
    const char *expUTF8 = expectedFP.UTF8String;
    if (!expUTF8 || strlen(expUTF8) != 64 || memcmp(hdr.fingerprint, expUTF8, 64) != 0) {
        fclose(fp);
        return nil;
    }

    uint64_t hash = AMEditorPerfFNV1aUpdate(14695981039346656037ULL, (const uint8_t *)&hdr, sizeof(hdr));
    uint64_t totalPayload = 0;
    uint64_t retainedPayload = 0;
    NSUInteger nativeFrames = 0;
    NSMutableSet<NSNumber *> *missing = [warmPrefix mutableCopy];
    uint8_t scratch[16 * 1024];
    NSMutableDictionary<NSNumber *, AMCachedPreviewFrame *> *frames = [NSMutableDictionary dictionaryWithCapacity:hdr.frameCount];
    BOOL corrupt = NO;

    for (uint32_t i = 0; i < hdr.frameCount; i++) {
        AMDiskSnapshotFrameHeader fh;
        if (fread(&fh, sizeof(fh), 1, fp) != 1) { corrupt = YES; break; }
        if (fh.payloadLen == 0 || fh.payloadLen > 4096ULL * 4096ULL * 4ULL ||
            fh.width == 0 || fh.height == 0 || fh.width > 4096 || fh.height > 4096 ||
            totalPayload + fh.payloadLen > kAMDiskSnapshotMaxBytes) {
            corrupt = YES;
            break;
        }
        hash = AMEditorPerfFNV1aUpdate(hash, (const uint8_t *)&fh, sizeof(fh));
        totalPayload += fh.payloadLen;
        // Always checksum the full stream, including discarded sizes and over-budget frames.
        BOOL native = fh.frameIndex >= 0 && !(fh.flags & 2u) &&
                      fh.width == (uint32_t)llround(hdr.width) && fh.height == (uint32_t)llround(hdr.height);
        if (native) {
            nativeFrames++;
            if (missing.count) [missing removeObject:@(fh.frameIndex)];
        }
        if (!native || retainedPayload + fh.payloadLen > payloadBudget) {
            for (size_t remaining = fh.payloadLen; remaining > 0;) {
                size_t chunk = MIN(remaining, sizeof(scratch));
                if (fread(scratch, 1, chunk, fp) != chunk) { corrupt = YES; break; }
                hash = AMEditorPerfFNV1aUpdate(hash, scratch, chunk);
                remaining -= chunk;
            }
            if (corrupt) break;
            continue;
        }
        NSMutableData *payload = [[NSMutableData alloc] initWithLength:fh.payloadLen];
        if (!payload) {
            fclose(fp);
            return nil;
        }
        if (fread(payload.mutableBytes, 1, fh.payloadLen, fp) != fh.payloadLen) {
            corrupt = YES;
            break;
        }
        hash = AMEditorPerfFNV1aUpdate(hash, (const uint8_t *)payload.bytes, fh.payloadLen);
        retainedPayload += fh.payloadLen;

        AMCachedPreviewFrame *entry = [AMCachedPreviewFrame new];
        entry.frameIndex = fh.frameIndex;
        entry.width = fh.width;
        entry.height = fh.height;
        entry.rawBytes = fh.rawBytes;
        entry.compressed = ((fh.flags & 1u) != 0);
        entry.isDraftQuality = ((fh.flags & 2u) != 0);
        entry.fromPreRender = ((fh.flags & 4u) != 0);
        entry.renderCostMS = fh.renderCostMS;
        entry.payload = payload;
        frames[@(fh.frameIndex)] = entry;
    }

    if (!corrupt) {
        AMDiskSnapshotTrailer tr;
        if (fread(&tr, sizeof(tr), 1, fp) != 1 ||
            memcmp(tr.magic, "AMFCEND2", 8) != 0 ||
            tr.frameCount != hdr.frameCount ||
            tr.totalPayloadBytes != totalPayload ||
            tr.fnvHash != hash) {
            corrupt = YES;
        }
    }
    fclose(fp);

    if (corrupt) {
        [NSFileManager.defaultManager removeItemAtPath:filePath error:nil];
        return nil;
    }
    if (missing.count || nativeFrames <= replacingCount || (!frames.count && !replacingCount)) return nil;

    AMParkedFrameSnapshot *snap = [AMParkedFrameSnapshot new];
    snap.fingerprint = expectedFP;
    snap.fps = hdr.fps;
    snap.duration = hdr.duration;
    snap.renderSize = CGSizeMake(hdr.width, hdr.height);
    snap.totalBytes = retainedPayload;
    snap.frames = frames;
    return snap;
}

static AMParkedFrameSnapshot * _Nullable AMEditorPerfReadSnapshotAtPathMatchingFingerprint(NSString *filePath,
                                                                                           NSString *expectedFP) {
    uint64_t footprint = AMEditorPerfMemoryFootprintBytes();
    uint64_t budget = kAMDiskSnapshotMaxBytes;
    if (footprint > kAMRestoreTightMemThreshold) {
        // 给对象和其他并发分配留余量，逼近 900 MiB 时不再读取新的帧载荷。
        const uint64_t ceiling = 880ULL * 1024ULL * 1024ULL;
        if (footprint >= ceiling) return nil;
        budget = MIN(kAMRestoreTightMaxBytes, ceiling - footprint);
    }
    return AMEditorPerfScanSnapshot(filePath, expectedFP, budget, 0, nil);
}

static AMParkedFrameSnapshot * _Nullable AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(NSString *expectedFP) {
    if (expectedFP.length != 64) return nil;
    // 1) 优先读取多工程快照池中对应 snap_<fp16>.bin，命中后刷新 mtime 维持真实 LRU 热度
    NSString *poolPath = AMEditorPerfDiskSnapshotPathForFingerprint(expectedFP);
    if (poolPath.length) {
        AMParkedFrameSnapshot *poolSnap = AMEditorPerfReadSnapshotAtPathMatchingFingerprint(poolPath, expectedFP);
        if (poolSnap) {
            utimes(poolPath.fileSystemRepresentation, NULL);
            return poolSnap;
        }
    }
    // 2) 向后兼容读取升级前残留的旧单槽 snapshot_v2.bin（严格校验完整 64 字节指纹与 FNV-1a）
    NSString *legacyV2 = AMEditorPerfLegacyDiskSnapshotV2Path();
    if (legacyV2.length) {
        return AMEditorPerfReadSnapshotAtPathMatchingFingerprint(legacyV2, expectedFP);
    }
    return nil;
}

static void AMEditorPerfDiscardAllPersistentSnapshotsForProject(NSString * _Nullable fingerprint,
                                                                NSString * _Nullable xmlPath) {
    os_unfair_lock_lock(&gCacheLock);
    if (gParkedCacheSnapshot) {
        BOOL sameFP = (fingerprint.length && [gParkedCacheSnapshot.fingerprint isEqualToString:fingerprint]);
        BOOL sameXML = (xmlPath.length && [gParkedCacheSnapshot.xmlPath isEqualToString:xmlPath]);
        if (sameFP || sameXML || (!fingerprint.length && !xmlPath.length)) {
            gParkedCacheSnapshot = nil;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);

    if (!gDiskCacheQueue) return;
    NSString *fpCopy = [fingerprint copy];
    dispatch_async(gDiskCacheQueue, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = AMEditorPerfDiskSnapshotDir();
        NSString *legacyV1 = AMEditorPerfLegacyDiskSnapshotV1Path();
        if (legacyV1.length) [fm removeItemAtPath:legacyV1 error:nil];
        if (!dir.length) return;

        NSString *legacyV2 = AMEditorPerfLegacyDiskSnapshotV2Path();
        if (!fpCopy.length) {
            // 全局失效（如云插件版本变更）：清空池内全部工程快照与旧单槽文件，并复位最近路径缓存
            if (legacyV2.length) [fm removeItemAtPath:legacyV2 error:nil];
            NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
            for (NSString *name in entries) {
                if ([name hasPrefix:@"snap_"] && ([name hasSuffix:@".bin"] || [name hasSuffix:@".bin.tmp"])) {
                    [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
                }
            }
            os_unfair_lock_lock(&gDiskSnapPathLock);
            gLastWrittenDiskSnapshotPath = nil;
            os_unfair_lock_unlock(&gDiskSnapPathLock);
            return;
        }

        // 精准失效单个工程：只删除匹配完整 64 字节指纹的 snap_<fp16>.bin（及匹配旧单槽），绝不误伤其他工程！
        void (^removeIfMatchesFP)(NSString *) = ^(NSString *path) {
            if (!path.length) return;
            FILE *f = fopen(path.fileSystemRepresentation, "rb");
            if (!f) return;
            AMDiskSnapshotHeader hdr;
            BOOL headerOK = (fread(&hdr, sizeof(hdr), 1, f) == 1 && memcmp(hdr.magic, "AMFC0002", 8) == 0);
            BOOL matches = (headerOK && fpCopy.length == 64 && memcmp(hdr.fingerprint, fpCopy.UTF8String, 64) == 0);
            fclose(f);
            if (matches || !headerOK) {
                [fm removeItemAtPath:path error:nil];
            }
        };
        if (fpCopy.length == 64) {
            removeIfMatchesFP(AMEditorPerfDiskSnapshotPathForFingerprint(fpCopy));
        }
        removeIfMatchesFP(legacyV2);
    });
}

static void AMEditorPerfOnCloudPluginsStateChanged(void) {
    BOOL cloudValid = NO;
    NSString *newCloudDigest = AMEditorPerfComputeCloudEffectsIdentityDigest(&cloudValid);

    os_unfair_lock_lock(&gCacheLock);
    BOOL isFirstCloudBaseline = (gLastObservedCloudEffectsDigest == nil && cloudValid && newCloudDigest.length == 64);
    BOOL isLaterCloudMutation = (!isFirstCloudBaseline &&
                                 (!cloudValid || !newCloudDigest.length ||
                                  ![gLastObservedCloudEffectsDigest isEqualToString:newCloudDigest]));
    BOOL hasLiveEditorOrCache = atomic_load(&gEditorActive) || gFrameCache.count > 0 || gActiveProjectFingerprint != nil;
    os_unfair_lock_unlock(&gCacheLock);

    if (!isFirstCloudBaseline && !isLaterCloudMutation) {
        return;
    }
    if (hasLiveEditorOrCache) {
        AMEditorPerfCancelPreRender();
        AMEditorPerfFlushPendingScrub();
    }

    BOOL firstActivation = NO;
    BOOL actuallyChanged = NO;
    BOOL clearLiveCache = NO;
    BOOL needRescheduleFP = NO;
    uint64_t clearedLiveCount = 0;
    uint64_t reschedSid = 0;
    uint64_t reschedBaseGen = 0;
    uint64_t reschedAttemptSeq = 0;
    uint64_t reschedFgEpoch = atomic_load(&gAppForegroundEpoch);
    double reschedFPS = 30.0;
    double reschedDur = 0.0;
    CGSize reschedRsz = CGSizeZero;

    os_unfair_lock_lock(&gCacheLock);
    if (gLastObservedCloudEffectsDigest == nil && cloudValid && newCloudDigest.length == 64) {
        // [P2-1] 冷启动首次云目录激活：
        // 1) 记录新云摘要基线，绝不误删磁盘上可能与该目录匹配的合法 snapshot_v2.bin（恢复仍严格校验 amfc_v2 全量指纹）；
        // 2) 必须立即使当前会话中云激活前产生的旧/未验证实时帧失效（清空 gFrameCache 并推进 generation/preRenderToken），
        //    防止旧帧跨首次云激活继续命中，并阻断旧 generation 异步编码/预渲染写入；
        // 3) 不误设 gSessionEditedSinceBaseline=YES，若当前处于未编辑真实工程会话则以新 generation 触发受控 FP 核验恢复！
        firstActivation = YES;
        gLastObservedCloudEffectsDigest = newCloudDigest;
        if (gParkedCacheSnapshot && ![gParkedCacheSnapshot.cloudDigest isEqualToString:newCloudDigest]) {
            gParkedCacheSnapshot = nil;
        }
        if (atomic_load(&gEditorActive) || gFrameCache.count > 0 || gActiveProjectFingerprint != nil) {
            clearLiveCache = YES;
            uint64_t ng = ++gCacheGenerationLocked;
            uint64_t nt = ++gPreRenderCancelTokenLocked;
            atomic_store(&gCacheGenerationFast, ng);
            atomic_store(&gPreRenderCancelTokenFast, nt);
            clearedLiveCount = gFrameCache.count;
            [gFrameCache removeAllObjects];
            gCacheBytesUsed = 0;
            if (!gSessionEditedSinceBaseline) {
                gSessionBaseGeneration = ng;
            }
            BOOL fpNeedsRefresh = (gActiveProjectFingerprint == nil ||
                                   ![gActiveProjectCloudDigest isEqualToString:newCloudDigest]);
            if (fpNeedsRefresh) {
                gActiveProjectFingerprint = nil;
                gActiveProjectXMLName = nil;
                gActiveProjectXMLPath = nil;
                gActiveProjectBaselineXMLHash = nil;
                gActiveProjectCloudDigest = nil;
                gActiveProjectRendererDigest = nil;
                gActiveProjectDepDigest = nil;
                gActiveProjectXMLDepsDigest = nil;
                gActiveProjectDepPaths = nil;
                gActiveProjectAVTrackPaths = nil;
                gSessionSnapshotRestored = NO;
                gSessionFingerprintResolveScheduled = NO;
                if (atomic_load(&gEditorActive) && !atomic_load(&gExportActive) && atomic_load(&gAppInForeground) &&
                    !gSessionEditedSinceBaseline && !gSessionCurrentItemIsPlaceholder &&
                    gCachedDurationSec > 0.1 && gCachedRenderSize.width > 1.0 && gCachedRenderSize.height > 1.0 &&
                    gSessionFingerprintRetryCount < kAMMaxFingerprintAttemptsPerSession) {
                    gSessionFingerprintResolveScheduled = YES;
                    gSessionFingerprintRetryCount++;
                    reschedAttemptSeq = ++gSessionFingerprintAttemptSeq;
                    reschedSid = gProjectSessionID;
                    reschedBaseGen = ng;
                    reschedFPS = gCachedFPS;
                    reschedDur = gCachedDurationSec;
                    reschedRsz = gCachedRenderSize;
                    needRescheduleFP = YES;
                }
            }
        }
    } else if (!cloudValid || !newCloudDigest.length ||
               ![gLastObservedCloudEffectsDigest isEqualToString:newCloudDigest]) {
        actuallyChanged = YES;
        gLastObservedCloudEffectsDigest = (cloudValid && newCloudDigest.length == 64) ? newCloudDigest : nil;
        gParkedCacheSnapshot = nil;
        if (gActiveProjectFingerprint != nil || gFrameCache.count > 0) {
            gSessionEditedSinceBaseline = YES;
            clearLiveCache = YES;
        }
    }
    os_unfair_lock_unlock(&gCacheLock);

    if (firstActivation) {
        if (clearLiveCache) {
            if (clearedLiveCount > 0) {
                atomic_fetch_add(&gStatInvalidatedFrames, clearedLiveCount);
            }
            atomic_fetch_add(&gStatCacheMutationSeq, 1);
            AMEditorPerfUpdateCacheBarOnMain();
        }
        if (needRescheduleFP) {
            os_unfair_lock_lock(&gLiveStateLock);
            AVPlayerItem *liveItem = (gLiveBoundSessionID == reschedSid) ? gLivePlayerItem : nil;
            AVVideoComposition *origComp = (gLiveBoundSessionID == reschedSid) ? gOrigVideoComp : nil;
            UIViewController *editVC = (gActiveProjectSessionID == reschedSid) ? gActiveProjectEditVC : nil;
            os_unfair_lock_unlock(&gLiveStateLock);
            AMEditorPerfScheduleProjectFingerprintAndRestore(
                liveItem, origComp, editVC, reschedSid, reschedBaseGen, reschedAttemptSeq, reschedFgEpoch,
                reschedFPS, reschedDur, reschedRsz);
        }
        AMEditorPerfTraceEvent(@"cache.cloud_inv",
                               [NSString stringWithFormat:@"ok=1 first=1 clear=%d cleared=%llu resched=%d",
                                clearLiveCache ? 1 : 0, (unsigned long long)clearedLiveCount, needRescheduleFP ? 1 : 0]);
        return;
    }

    if (!actuallyChanged) return;
    if (clearLiveCache) {
        AMEditorPerfCancelPreRender();
        AMEditorPerfClearCache(YES);
    }
    AMEditorPerfDiscardAllPersistentSnapshotsForProject(nil, nil);
    AMEditorPerfTraceEvent(@"cache.cloud_inv",
                           [NSString stringWithFormat:@"ok=%d first=0 clear=%d", cloudValid ? 1 : 0, clearLiveCache ? 1 : 0]);
}

static NSUInteger AMEditorPerfApplyRestoredSnapshotLocked(AMParkedFrameSnapshot *snap,
                                                          uint64_t expectedSid,
                                                          uint64_t expectedBaseGen,
                                                          double expectedFPS,
                                                          double expectedDur) {
    if (!snap || !snap.frames.count) return 0;
    if (gProjectSessionID != expectedSid ||
        gCacheGenerationLocked != expectedBaseGen ||
        gSessionEditedSinceBaseline ||
        !atomic_load(&gEditorActive) ||
        atomic_load(&gExportActive) ||
        !atomic_load(&gAppInForeground)) {
        return 0;
    }
    if (expectedFPS > 1.0 && snap.fps > 1.0 && fabs(snap.fps - expectedFPS) > 0.6) return 0;
    if (expectedDur > 0.1 && snap.duration > 0.1 && fabs(snap.duration - expectedDur) > 0.20) return 0;

    uint64_t budget = AMEditorPerfCurrentCacheBudgetBytes();
    uint64_t memNow = AMEditorPerfMemoryFootprintBytes();
    uint64_t restoreCap = budget;
    // Payloads already exist in the snapshot; limit how much the live cache retains.
    if (memNow > kAMRestoreTightMemThreshold && restoreCap > kAMRestoreTightMaxBytes) {
        restoreCap = kAMRestoreTightMaxBytes;
    }

    if (gCacheBytesUsed >= restoreCap) return 0;
    double effFPS = (expectedFPS > 1.0) ? expectedFPS : snap.fps;
    AMFrameRetentionWindow window = AMEditorPerfRetentionWindow(effFPS, expectedDur, gLastKnownPlayheadSec);
    NSArray<AMCachedPreviewFrame *> *ordered = [snap.frames.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(AMCachedPreviewFrame *a, AMCachedPreviewFrame *b) {
            return AMEditorPerfKeepOrder(a, b, window);
        }];

    NSUInteger restored = 0;
    for (AMCachedPreviewFrame *src in ordered) {
        if (!AMEditorPerfFrameFitsSnapshot(src, snap.renderSize) ||
            !AMEditorPerfFrameFitsSnapshot(src, gCachedRenderSize)) continue;
        NSNumber *key = @(src.frameIndex);
        if (gFrameCache[key] != nil) continue; // 绝不覆盖当前会话刚刚新渲染的帧
        uint64_t sz = (uint64_t)src.payload.length;
        if (gCacheBytesUsed + sz > restoreCap) continue;
        AMCachedPreviewFrame *copy = [AMCachedPreviewFrame new];
        copy.frameIndex = src.frameIndex;
        copy.generation = gCacheGenerationLocked;
        copy.width = src.width;
        copy.height = src.height;
        copy.rawBytes = src.rawBytes;
        copy.compressed = src.compressed;
        copy.isDraftQuality = src.isDraftQuality;
        copy.fromRestoredSnapshot = YES;
        copy.fromPreRender = src.fromPreRender;
        copy.payload = src.payload;
        copy.renderCostMS = src.renderCostMS;
        copy.lastUseSeq = ++gCacheAccessSeq;
        gFrameCache[key] = copy;
        gCacheBytesUsed += sz;
        restored++;
    }
    if (restored > 0) {
        AMEditorPerfEvictLockedToBudget(restoreCap);
        gSessionSnapshotRestored = YES;
    }
    return restored;
}

static void AMEditorPerfArchiveCacheSnapshotIfSafe(BOOL forBackground) {
    AMParkedFrameSnapshot *snap = nil;

    os_unfair_lock_lock(&gCacheLock);
    BOOL eligible = (!gSessionEditedSinceBaseline &&
                     gFrameCache.count >= 4 &&
                     gActiveProjectFingerprint.length == 64 &&
                     gActiveProjectXMLPath.length > 0 &&
                     gActiveProjectBaselineXMLHash.length == 64 &&
                     gActiveProjectCloudDigest.length == 64 &&
                     gActiveProjectRendererDigest.length == 64 &&
                     gActiveProjectDepDigest.length == 64 &&
                     gActiveProjectXMLDepsDigest.length == 64);
    if (eligible) {
        uint64_t curGen = gCacheGenerationLocked;
        NSMutableArray<AMCachedPreviewFrame *> *validFrames = [NSMutableArray arrayWithCapacity:gFrameCache.count];
        for (NSNumber *k in gFrameCache) {
            AMCachedPreviewFrame *f = gFrameCache[k];
            if (f.generation == curGen && AMEditorPerfFrameFitsSnapshot(f, gCachedRenderSize)) {
                [validFrames addObject:f];
            }
        }
        if (validFrames.count >= 4) {
            AMFrameRetentionWindow window = AMEditorPerfRetentionWindow(gCachedFPS, gCachedDurationSec, gLastKnownPlayheadSec);
            [validFrames sortUsingComparator:^NSComparisonResult(AMCachedPreviewFrame *a, AMCachedPreviewFrame *b) {
                return AMEditorPerfKeepOrder(a, b, window);
            }];
            NSMutableDictionary<NSNumber *, AMCachedPreviewFrame *> *dict = [NSMutableDictionary dictionaryWithCapacity:validFrames.count];
            uint64_t bytes = 0;
            for (AMCachedPreviewFrame *f in validFrames) {
                uint64_t sz = (uint64_t)f.payload.length;
                if (bytes + sz > kAMParkedCacheMaxBytes) continue;
                AMCachedPreviewFrame *cloned = [AMCachedPreviewFrame new];
                cloned.frameIndex = f.frameIndex;
                cloned.generation = 0;
                cloned.width = f.width;
                cloned.height = f.height;
                cloned.rawBytes = f.rawBytes;
                cloned.compressed = f.compressed;
                cloned.isDraftQuality = f.isDraftQuality;
                cloned.fromPreRender = f.fromPreRender;
                cloned.fromRestoredSnapshot = f.fromRestoredSnapshot;
                cloned.payload = f.payload;
                cloned.renderCostMS = f.renderCostMS;
                cloned.lastUseSeq = dict.count + 1;
                dict[@(f.frameIndex)] = cloned;
                bytes += sz;
            }
            if (dict.count >= 4) {
                snap = [AMParkedFrameSnapshot new];
                snap.fingerprint = gActiveProjectFingerprint;
                snap.xmlPath = gActiveProjectXMLPath;
                snap.xmlSHA256 = gActiveProjectBaselineXMLHash;
                snap.cloudDigest = gActiveProjectCloudDigest;
                snap.rendererDigest = gActiveProjectRendererDigest;
                snap.depDigest = gActiveProjectDepDigest;
                snap.xmlDepsDigest = gActiveProjectXMLDepsDigest;
                snap.depPaths = gActiveProjectDepPaths ?: @[];
                snap.avTrackPaths = gActiveProjectAVTrackPaths ?: @{};
                snap.fps = gCachedFPS;
                snap.duration = gCachedDurationSec;
                snap.renderSize = gCachedRenderSize;
                snap.totalBytes = bytes;
                snap.frames = dict;
            }
        }
    }
    if (forBackground) {
        // 退后台绝不在 RAM 中保留停靠缓存（防 Jetsam），只允许异步落盘
        gParkedCacheSnapshot = nil;
    } else if (snap && AMEditorPerfMemoryFootprintBytes() < 680ULL * 1024ULL * 1024ULL) {
        gParkedCacheSnapshot = snap;
    } else if (gSessionEditedSinceBaseline) {
        gParkedCacheSnapshot = nil;
    }
    os_unfair_lock_unlock(&gCacheLock);

    if (!snap) return;

    AMEditorPerfTraceEvent(@"cache.park",
                           [NSString stringWithFormat:@"bg=%d f=%lu cMB=%.1f fp=%@",
                            forBackground ? 1 : 0,
                            (unsigned long)snap.frames.count,
                            (double)snap.totalBytes / (1024.0 * 1024.0),
                            [snap.fingerprint substringToIndex:12]]);

    if (!gDiskCacheQueue) return;
    dispatch_async(gDiskCacheQueue, ^{
        // 写盘前二次校验全部输出依赖（XML + 字体/图片/媒体文件 + 云效果实现版本 + 渲染器身份）仍与会话基线 100% 一致
        if (!AMEditorPerfVerifyBaselineDependenciesStillMatch(
                snap.xmlPath, snap.xmlSHA256, snap.cloudDigest, snap.rendererDigest,
                snap.depPaths, snap.depDigest, snap.xmlDepsDigest, snap.avTrackPaths)) {
            os_unfair_lock_lock(&gCacheLock);
            if (gParkedCacheSnapshot && [gParkedCacheSnapshot.fingerprint isEqualToString:snap.fingerprint]) {
                gParkedCacheSnapshot = nil;
            }
            os_unfair_lock_unlock(&gCacheLock);
            AMEditorPerfTraceEvent(@"cache.disk_save",
                                   [NSString stringWithFormat:@"ok=0 bg=%d reason=dep_drift fp=%@",
                                    forBackground ? 1 : 0, [snap.fingerprint substringToIndex:12]]);
            return;
        }
        BOOL wrote = AMEditorPerfWriteSnapshotToDiskAtomic(snap, forBackground);
        AMEditorPerfTraceEvent(@"cache.disk_save",
                               [NSString stringWithFormat:@"ok=%d bg=%d f=%lu fp=%@",
                                wrote ? 1 : 0, forBackground ? 1 : 0,
                                (unsigned long)snap.frames.count,
                                [snap.fingerprint substringToIndex:12]]);
    });
}

static void AMEditorPerfScheduleProjectFingerprintAndRestore(AVPlayerItem * _Nullable item,
                                                             AVVideoComposition * _Nullable vc,
                                                             UIViewController * _Nullable projectVC,
                                                             uint64_t sessionID,
                                                             uint64_t baseGen,
                                                             uint64_t attemptSeq,
                                                             uint64_t fgEpoch,
                                                             double fps,
                                                             double dur,
                                                             CGSize rsz) {
    // [P2-3] 受控尝试序号保护：仅当会话与尝试序号仍匹配当前会话时，早退或暂时失败才安全复位 scheduled 标志，
    // 既允许依赖就绪后同会话恢复建 FP，又彻底杜绝旧异步任务误复位新会话标志！
    void (^resetScheduledIfCurrentAttempt)(void) = ^{
        os_unfair_lock_lock(&gCacheLock);
        if (gProjectSessionID == sessionID &&
            gSessionFingerprintAttemptSeq == attemptSeq &&
            gActiveProjectFingerprint == nil) {
            gSessionFingerprintResolveScheduled = NO;
        }
        os_unfair_lock_unlock(&gCacheLock);
    };

    if (!item || !vc || sessionID == 0 || dur <= 0.1 ||
        rsz.width <= 1.0 || rsz.height <= 1.0 || !gDiskCacheQueue) {
        resetScheduledIfCurrentAttempt();
        return;
    }
    AVAsset *asset = item.asset;
    if (!asset) {
        resetScheduledIfCurrentAttempt();
        return;
    }

    void (^dispatchResolve)(NSSet<NSString *> *visibleTitles, NSString * _Nullable authXMLPath) = ^(NSSet<NSString *> *visibleTitles, NSString * _Nullable authXMLPath) {
        dispatch_async(gDiskCacheQueue, ^{
            if (sessionID != atomic_load(&gProjectSessionIDFast) ||
                fgEpoch != atomic_load(&gAppForegroundEpoch) ||
                !atomic_load(&gAppInForeground) ||
                !atomic_load(&gEditorActive) ||
                atomic_load(&gExportActive)) {
                resetScheduledIfCurrentAttempt();
                return;
            }
            void (^failClosed)(NSString *) = ^(NSString *reason) {
                os_unfair_lock_lock(&gCacheLock);
                if (gProjectSessionID == sessionID && gSessionFingerprintAttemptSeq == attemptSeq) {
                    gActiveProjectFingerprint = nil;
                    gActiveProjectXMLName = nil;
                    gActiveProjectXMLPath = nil;
                    gActiveProjectBaselineXMLHash = nil;
                    gActiveProjectCloudDigest = nil;
                    gActiveProjectRendererDigest = nil;
                    gActiveProjectDepDigest = nil;
                    gActiveProjectXMLDepsDigest = nil;
                    gActiveProjectDepPaths = nil;
                    gActiveProjectAVTrackPaths = nil;
                    gActiveProjectEffectCount = 0;
                    gParkedCacheSnapshot = nil;
                    gSessionFingerprintResolveScheduled = NO;
                    gLastFingerprintFailAt = CACurrentMediaTime();
                }
                os_unfair_lock_unlock(&gCacheLock);
                AMEditorPerfTraceEvent(@"cache.fp_skip", reason ?: @"unknown");
            };

            NSMutableArray<NSString *> *mediaNames = [NSMutableArray array];
            NSMutableDictionary<NSString *, NSString *> *avTrackPathsByLowerName = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSString *> *callHashCache = [NSMutableDictionary dictionaryWithCapacity:32];
            BOOL compUnverified = NO;
            NSString *compDigest = AMEditorPerfBuildCompStructureDigestWithCache(
                asset, fps, dur, rsz, mediaNames, avTrackPathsByLowerName, callHashCache, &compUnverified);
            if (compUnverified || !compDigest.length) {
                failClosed(@"reason=comp_unverified");
                return;
            }

            NSString *libDir = AMEditorPerfProjectLibraryDir();
            if (!libDir.length) {
                failClosed(@"reason=no_lib_dir");
                return;
            }

            NSFileManager *fm = NSFileManager.defaultManager;
            NSDictionary *winner = nil;
            BOOL usedAuthIdentity = NO;

            // v19 (Codex P2 根治)：优先使用 ProjectEditVC.viewDidLoad 权威捕获的唯一工程 XML 路径。
            // 若编辑器对象已提供权威路径但校验不通过，严格 fail-closed，绝不降级扫盘猜错工程；
            // 同时彻底移除用非画布预览视口 rsz 宽高比裁决多候选 XML 的 tie-breaker，无法可靠唯一识别一律 fail-closed！
            if (authXMLPath.length > 0) {
                NSString *stdAuthPath = [authXMLPath stringByStandardizingPath];
                NSString *canonParent = AMEditorPerfCanonicalDirPath([stdAuthPath stringByDeletingLastPathComponent]);
                NSString *canonLib = AMEditorPerfCanonicalDirPath(libDir);
                NSString *resolvedAuthPath = (canonParent.length && [canonParent isEqualToString:canonLib])
                    ? [canonLib stringByAppendingPathComponent:stdAuthPath.lastPathComponent] : nil;
                BOOL isDir = NO;
                BOOL pathValid = resolvedAuthPath.length > 0 &&
                                 [resolvedAuthPath.pathExtension.lowercaseString isEqualToString:@"xml"] &&
                                 [fm fileExistsAtPath:resolvedAuthPath isDirectory:&isDir] && !isDir;
                if (pathValid) {
                    NSDictionary *attrs = [fm attributesOfItemAtPath:resolvedAuthPath error:nil];
                    unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
                    if (sz >= 64 && sz <= 16 * 1024 * 1024) {
                        NSData *fullData = [NSData dataWithContentsOfFile:resolvedAuthPath options:NSDataReadingMappedIfSafe error:nil];
                        if (fullData.length >= 64) {
                            NSData *prefix = (fullData.length > 4096) ? [fullData subdataWithRange:NSMakeRange(0, 4096)] : fullData;
                            double xw = 0, xh = 0, xfps = 0, xtt = 0;
                            NSString *xtitle = nil;
                            if (AMEditorPerfParseSceneHeaderFromPrefix(prefix, &xw, &xh, &xfps, &xtt, &xtitle) &&
                                fabs(xfps - fps) <= 1.0 &&
                                fabs((xtt / 1000.0) - dur) <= 0.18) {
                                BOOL allMediaHit = YES;
                                for (NSString *mName in mediaNames) {
                                    NSData *needle = [mName dataUsingEncoding:NSUTF8StringEncoding];
                                    if (needle.length && [fullData rangeOfData:needle options:0 range:NSMakeRange(0, fullData.length)].location == NSNotFound) {
                                        allMediaHit = NO;
                                        break;
                                    }
                                }
                                if (allMediaHit) {
                                    winner = @{
                                        @"name": resolvedAuthPath.lastPathComponent ?: @"",
                                        @"path": resolvedAuthPath,
                                        @"title": xtitle ?: @"",
                                        @"data": fullData
                                    };
                                    usedAuthIdentity = YES;
                                }
                            }
                        }
                    }
                }
                if (!winner) {
                    failClosed([NSString stringWithFormat:@"reason=auth_mismatch xml=%@ media=%lu rsz=%.0fx%.0f fps=%.1f dur=%.2f",
                                stdAuthPath.lastPathComponent ?: @"?",
                                (unsigned long)mediaNames.count,
                                (double)rsz.width, (double)rsz.height, fps, dur]);
                    return;
                }
            } else {
                NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:libDir error:nil];
                if (!entries.count) {
                    failClosed(@"reason=empty_lib_dir");
                    return;
                }

                NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
                NSUInteger scanned = 0;

                for (NSString *name in entries) {
                    if (scanned >= 256) break;
                    if (![name.pathExtension.lowercaseString isEqualToString:@"xml"]) continue;
                    NSString *fullPath = [libDir stringByAppendingPathComponent:name];
                    BOOL isDir = NO;
                    if (![fm fileExistsAtPath:fullPath isDirectory:&isDir] || isDir) continue;
                    NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
                    unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
                    if (sz < 64 || sz > 16 * 1024 * 1024) continue;
                    scanned++;

                    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:fullPath];
                    if (!fh) continue;
                    NSData *prefix = [fh readDataOfLength:4096];
                    [fh closeFile];

                    double xw = 0, xh = 0, xfps = 0, xtt = 0;
                    NSString *xtitle = nil;
                    if (!AMEditorPerfParseSceneHeaderFromPrefix(prefix, &xw, &xh, &xfps, &xtt, &xtitle)) {
                        continue;
                    }
                    if (fabs(xfps - fps) > 1.0) continue;
                    if (fabs((xtt / 1000.0) - dur) > 0.18) continue;

                    [candidates addObject:@{
                        @"name": name,
                        @"path": fullPath,
                        @"title": xtitle ?: @""
                    }];
                }

                // 若有真实音视频媒体文件名，要求全部命中 XML 全文（40 位 SHA-1 媒体名强锁定）
                NSMutableArray<NSDictionary *> *matched = [NSMutableArray array];
                for (NSDictionary *cand in candidates) {
                    NSData *fullData = [NSData dataWithContentsOfFile:cand[@"path"] options:NSDataReadingMappedIfSafe error:nil];
                    if (!fullData.length) continue;
                    BOOL allMediaHit = YES;
                    for (NSString *mName in mediaNames) {
                        NSData *needle = [mName dataUsingEncoding:NSUTF8StringEncoding];
                        if (needle.length && [fullData rangeOfData:needle options:0 range:NSMakeRange(0, fullData.length)].location == NSNotFound) {
                            allMediaHit = NO;
                            break;
                        }
                    }
                    if (allMediaHit) {
                        [matched addObject:@{
                            @"name": cand[@"name"],
                            @"path": cand[@"path"],
                            @"title": cand[@"title"],
                            @"data": fullData
                        }];
                    }
                }

                // 无音视频轨的纯矢量/图片工程：若界面已读到可见标题，要求候选非空标题匹配可见标题（防误绑定未落盘新工程）
                if (mediaNames.count == 0 && matched.count >= 1 && visibleTitles.count > 0) {
                    NSMutableArray<NSDictionary *> *titleChecked = [NSMutableArray array];
                    for (NSDictionary *m in matched) {
                        NSString *t = [m[@"title"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                        if (t.length && [visibleTitles containsObject:t]) {
                            [titleChecked addObject:m];
                        }
                    }
                    matched = titleChecked;
                }

                // 若仍有 >= 2 候选，仅允许用可靠可见标题唯一消歧；绝不使用非画布预览视口 rsz 宽高比作 tie-breaker！
                if (matched.count > 1 && visibleTitles.count > 0) {
                    NSMutableArray<NSDictionary *> *titleFiltered = [NSMutableArray array];
                    for (NSDictionary *m in matched) {
                        NSString *t = [m[@"title"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                        if (t.length && [visibleTitles containsObject:t]) {
                            [titleFiltered addObject:m];
                        }
                    }
                    if (titleFiltered.count == 1) {
                        matched = titleFiltered;
                    }
                }

                if (matched.count != 1) {
                    failClosed([NSString stringWithFormat:@"reason=%@ raw=%lu cands=%lu media=%lu rsz=%.0fx%.0f fps=%.1f dur=%.2f",
                                matched.count == 0 ? @"no_match" : @"ambiguous",
                                (unsigned long)candidates.count,
                                (unsigned long)matched.count,
                                (unsigned long)mediaNames.count,
                                (double)rsz.width, (double)rsz.height, fps, dur]);
                    return;
                }
                winner = matched.firstObject;
            }

            NSString *xmlName = winner[@"name"];
            NSString *xmlPath = winner[@"path"];
            NSData *xmlData = winner[@"data"];
            NSString *xmlHash = AMEditorPerfSHA256HexOfData(xmlData);
            if (xmlHash.length != 64) {
                failClosed(@"reason=xml_hash_failed");
                return;
            }

            // 1) 解析并内容校验 XML 中引用的全部外部资源（字体、图片、视频、音频等）；任一不可解析或不可读依赖严格 fail-closed！
            NSArray<NSString *> *resolvedDepPaths = nil;
            NSUInteger effectCount = 0;
            NSString *depFailReason = nil;
            NSString *xmlDepsDigest = AMEditorPerfResolveAndHashXMLDependenciesWithCache(
                xmlData, xmlPath, avTrackPathsByLowerName, libDir, callHashCache,
                &resolvedDepPaths, &effectCount, &depFailReason);
            if (xmlDepsDigest.length != 64) {
                failClosed([NSString stringWithFormat:@"reason=%@", depFailReason ?: @"unresolved_dep"]);
                return;
            }
            NSString *depPathsDigest = AMEditorPerfComputeDepPathsDigestWithCache(resolvedDepPaths ?: @[], callHashCache);
            if (depPathsDigest.length != 64) {
                failClosed(@"reason=dep_rehash_failed");
                return;
            }

            // 2) 采集实时云效果/插件实现版本摘要与渲染器/App/Dylib 代码身份摘要
            BOOL cloudValid = NO;
            NSString *cloudDigest = AMEditorPerfComputeCloudEffectsIdentityDigest(&cloudValid);
            if (!cloudValid || cloudDigest.length != 64) {
                failClosed(@"reason=cloud_unverified");
                return;
            }
            NSString *rendererDigest = AMEditorPerfComputeRendererIdentityDigest();
            if (rendererDigest.length != 64) {
                failClosed(@"reason=renderer_unverified");
                return;
            }

            NSString *fp = AMEditorPerfSHA256HexOfString(
                [NSString stringWithFormat:@"amfc_v2|%@|%@|%@|%@|%@|%@",
                 xmlName, xmlHash, compDigest, xmlDepsDigest, cloudDigest, rendererDigest]);
            if (fp.length != 64) {
                failClosed(@"reason=fp_hash_failed");
                return;
            }

            NSUInteger restoredFromRam = 0;
            BOOL needDiskTry = NO;
            BOOL committedFP = NO;
            os_unfair_lock_lock(&gCacheLock);
            if (gLastObservedCloudEffectsDigest == nil) {
                gLastObservedCloudEffectsDigest = cloudDigest;
            }
            if (gProjectSessionID == sessionID &&
                gSessionFingerprintAttemptSeq == attemptSeq &&
                gCacheGenerationLocked == baseGen &&
                !gSessionEditedSinceBaseline &&
                atomic_load(&gAppForegroundEpoch) == fgEpoch) {
                committedFP = YES;
                gActiveProjectFingerprint = fp;
                gActiveProjectXMLName = xmlName;
                gActiveProjectXMLPath = xmlPath;
                gActiveProjectBaselineXMLHash = xmlHash;
                gActiveProjectCloudDigest = cloudDigest;
                gActiveProjectRendererDigest = rendererDigest;
                gActiveProjectDepDigest = depPathsDigest;
                gActiveProjectXMLDepsDigest = xmlDepsDigest;
                gActiveProjectDepPaths = resolvedDepPaths ?: @[];
                gActiveProjectAVTrackPaths = [avTrackPathsByLowerName copy] ?: @{};
                gActiveProjectEffectCount = effectCount;
                if (gParkedCacheSnapshot) {
                    if ([gParkedCacheSnapshot.fingerprint isEqualToString:fp]) {
                        AMParkedFrameSnapshot *parked = gParkedCacheSnapshot;
                        gParkedCacheSnapshot = nil; // 转移所有权，不双倍占内存
                        restoredFromRam = AMEditorPerfApplyRestoredSnapshotLocked(parked, sessionID, baseGen, fps, dur);
                    } else {
                        // 切入不同工程或输出依赖已变：立刻释放旧工程 RAM 停靠快照！
                        gParkedCacheSnapshot = nil;
                        needDiskTry = !gSessionEditedSinceBaseline && !gSessionSnapshotRestored;
                    }
                } else {
                    needDiskTry = !gSessionEditedSinceBaseline && !gSessionSnapshotRestored;
                }
            }
            os_unfair_lock_unlock(&gCacheLock);
            if (!committedFP) {
                resetScheduledIfCurrentAttempt();
                return;
            }

            AMEditorPerfTraceEvent(@"cache.fp_ok",
                                   [NSString stringWithFormat:@"xml=%@ auth=%d deps=%lu fx=%lu fp=%@",
                                    xmlName.length > 8 ? [xmlName substringToIndex:8] : xmlName,
                                    usedAuthIdentity ? 1 : 0,
                                    (unsigned long)resolvedDepPaths.count,
                                    (unsigned long)effectCount,
                                    [fp substringToIndex:12]]);

            if (restoredFromRam > 0) {
                atomic_fetch_add(&gStatRestoredFrames, (uint64_t)restoredFromRam);
                atomic_fetch_add(&gStatCacheMutationSeq, 1);
                AMEditorPerfUpdateCacheBarOnMain();
                AMEditorPerfTraceEvent(@"cache.restore",
                                       [NSString stringWithFormat:@"src=ram f=%lu fp=%@",
                                        (unsigned long)restoredFromRam, [fp substringToIndex:12]]);
                return;
            }

            if (needDiskTry) {
                // v20: 仅当目标工程确实存在磁盘快照候选文件时才置 gDiskRestoreInFlight 抑制并发 pre.start，
                // 避免冷工程/失败 FP 重试误挡正常空闲预渲染！
                NSString *poolCand = AMEditorPerfDiskSnapshotPathForFingerprint(fp);
                NSString *legacyCand = AMEditorPerfLegacyDiskSnapshotV2Path();
                struct stat candSt;
                BOOL hasDiskCand = (poolCand.length > 0 && stat(poolCand.fileSystemRepresentation, &candSt) == 0 && S_ISREG(candSt.st_mode)) ||
                                   (legacyCand.length > 0 && stat(legacyCand.fileSystemRepresentation, &candSt) == 0 && S_ISREG(candSt.st_mode));
                if (hasDiskCand) {
                    AMEditorPerfBeginDiskRestoreInFlight();
                    NSUInteger restoredFromDisk = 0;
                    @try {
                        AMParkedFrameSnapshot *diskSnap = AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp);
                        if (diskSnap) {
                            os_unfair_lock_lock(&gCacheLock);
                            restoredFromDisk = AMEditorPerfApplyRestoredSnapshotLocked(diskSnap, sessionID, baseGen, fps, dur);
                            os_unfair_lock_unlock(&gCacheLock);
                            if (restoredFromDisk > 0) {
                                atomic_fetch_add(&gStatRestoredFrames, (uint64_t)restoredFromDisk);
                                atomic_fetch_add(&gStatCacheMutationSeq, 1);
                                AMEditorPerfUpdateCacheBarOnMain();
                                AMEditorPerfTraceEvent(@"cache.restore",
                                                       [NSString stringWithFormat:@"src=disk f=%lu fp=%@",
                                                        (unsigned long)restoredFromDisk, [fp substringToIndex:12]]);
                            }
                        }
                    } @finally {
                        AMEditorPerfEndDiskRestoreInFlight(restoredFromDisk > 0);
                    }
                }
            }
        });
    };

    if (projectVC && NSThread.isMainThread) {
        NSMutableSet<NSString *> *titles = [NSMutableSet set];
        if (projectVC.viewIfLoaded) {
            AMEditorPerfCollectVisibleTextsFromView(projectVC.viewIfLoaded, 0, titles);
        }
        NSString *authPath = AMEditorPerfAuthoritativeXMLPathForProjectVC(projectVC);
        dispatchResolve(titles, authPath);
    } else if (projectVC) {
        __weak UIViewController *weakVC = projectVC;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableSet<NSString *> *titles = [NSMutableSet set];
            UIViewController *vcStrong = weakVC;
            if (vcStrong && vcStrong.viewIfLoaded) {
                AMEditorPerfCollectVisibleTextsFromView(vcStrong.viewIfLoaded, 0, titles);
            }
            NSString *authPath = AMEditorPerfAuthoritativeXMLPathForProjectVC(vcStrong);
            dispatchResolve(titles, authPath);
        });
    } else {
        dispatchResolve([NSSet set], nil);
    }
}

// MARK: - v18: AMCompositorMetal 同队列同步回读、启动占位判定与可控同帧像素对比探针

static BOOL AMEditorPerfIsStartupPlaceholderSession(void) {
    os_unfair_lock_lock(&gCacheLock);
    BOOL isPH = gSessionCurrentItemIsPlaceholder;
    os_unfair_lock_unlock(&gCacheLock);
    return isPH;
}

static void AMEditorPerfSetAuditMetalQueueOverride(id<MTLCommandQueue> _Nullable queue, BOOL forceFailClosed) {
    os_unfair_lock_lock(&gMetalPoolLock);
    gAuditMetalQueueOverride = queue;
    gAuditMetalQueueOverrideSet = YES;
    gAuditForceMetalFailClosed = forceFailClosed;
    gCompositorMetalQueue = queue;
    gCompositorMetalDevice = queue ? queue.device : nil;
    os_unfair_lock_unlock(&gMetalPoolLock);
    atomic_store(&gDetectedMetalCompositor, (queue || forceFailClosed) ? 1 : -1);
}

static void AMEditorPerfClearAuditMetalQueueOverride(void) {
    os_unfair_lock_lock(&gMetalPoolLock);
    gAuditMetalQueueOverride = nil;
    gAuditMetalQueueOverrideSet = NO;
    gAuditForceMetalFailClosed = NO;
    gCompositorMetalQueue = nil;
    gCompositorMetalDevice = nil;
    gMetalLoggedQueueCount = 0;
    memset(gMetalLoggedQueuePtrs, 0, sizeof(gMetalLoggedQueuePtrs));
    gMetalLoggedBindingCount = 0;
    memset(gMetalLoggedBindings, 0, sizeof(gMetalLoggedBindings));
    [gMetalReadbackPool removeAllObjects];
    os_unfair_lock_unlock(&gMetalPoolLock);
    atomic_store(&gDetectedMetalCompositor, 0);
    atomic_store(&gMetalQueueBindLogged, false);
    atomic_store(&gMetalQueueFailLogged, false);
}

static void AMEditorPerfClearMetalReadbackPool(void) {
    os_unfair_lock_lock(&gMetalPoolLock);
    [gMetalReadbackPool removeAllObjects];
    os_unfair_lock_unlock(&gMetalPoolLock);
}

static id<MTLBuffer> _Nullable AMEditorPerfAcquireMetalReadbackBuffer(id<MTLDevice> device, size_t minLength) {
    if (!device || minLength == 0) return nil;
    id<MTLBuffer> reused = nil;
    os_unfair_lock_lock(&gMetalPoolLock);
    for (NSUInteger i = 0; i < gMetalReadbackPool.count; i++) {
        id<MTLBuffer> cand = gMetalReadbackPool[i];
        if (cand.device == device && cand.length >= minLength && cand.length <= minLength * 2) {
            reused = cand;
            [gMetalReadbackPool removeObjectAtIndex:i];
            break;
        }
    }
    os_unfair_lock_unlock(&gMetalPoolLock);
    if (reused) return reused;
    return [device newBufferWithLength:minLength options:MTLResourceStorageModeShared];
}

static void AMEditorPerfReturnMetalReadbackBuffer(id<MTLBuffer> _Nullable buf) {
    if (!buf) return;
    if (!atomic_load(&gAppInForeground) || !atomic_load(&gEditorActive)) return;
    if (CACurrentMediaTime() < atomic_load(&gCachePressureUntil)) return;
    os_unfair_lock_lock(&gMetalPoolLock);
    if (gMetalReadbackPool && gMetalReadbackPool.count < 2) {
        [gMetalReadbackPool addObject:buf];
    }
    os_unfair_lock_unlock(&gMetalPoolLock);
}

// 纯 C ObjC-Runtime 安全探测 Build 865 AMCompositor.compImpl (+0x8, Swift class-bound existential)
// -> _TtC12AlightMotion17AMCompositorMetal (纯 Swift 根类 SwiftObject) -> commandQueue (+0x18)。
// v19 (Codex 多合成器队列实证修复)：Build 865 每个 AMCompositorMetal 实例均独立调用 newCommandQueue，
// live 播放与 AVAssetImageGenerator 预渲染分属不同实例与队列！因此按 compositor 实例逐一绑定精确队列，
// 绝不跨合成器借用其他实例队列；任一 Metal/AlightMotion 合成器拿不到自身队列时严格 fail-closed！
static void AMEditorPerfProbeCompositorMetalQueueResolved(id _Nullable compositor,
                                                          id<MTLCommandQueue> __autoreleasing * _Nullable queueOut,
                                                          id<MTLDevice> __autoreleasing * _Nullable deviceOut,
                                                          int * _Nullable modeOut) {
    if (queueOut) *queueOut = nil;
    if (deviceOut) *deviceOut = nil;
    if (modeOut) *modeOut = 0;

    os_unfair_lock_lock(&gMetalPoolLock);
    BOOL forceFailClosed = gAuditForceMetalFailClosed;
    BOOL overrideSet = gAuditMetalQueueOverrideSet;
    id<MTLCommandQueue> overrideQ = gAuditMetalQueueOverride;
    os_unfair_lock_unlock(&gMetalPoolLock);

    if (forceFailClosed) {
        if (modeOut) *modeOut = 1;
        return;
    }
    if (overrideSet) {
        if (queueOut) *queueOut = overrideQ;
        if (deviceOut) *deviceOut = overrideQ ? overrideQ.device : nil;
        if (modeOut) *modeOut = overrideQ ? 1 : -1;
        return;
    }
    if (!compositor) {
        if (modeOut) *modeOut = atomic_load(&gDetectedMetalCompositor);
        return;
    }

    // 1) 优先读取当前 compositor 实例已缓存的专属绑定（仅当其专属队列仍存活或已确认为 Fallback/CPU 时直接复用）
    os_unfair_lock_lock(&gMetalPoolLock);
    AMCompositorMetalBinding *existing = objc_getAssociatedObject(compositor, kAMCompositorMetalBindingKey);
    id<MTLCommandQueue> existingQ = existing ? existing.queue : nil;
    id<MTLDevice> existingDev = existing ? existing.device : nil;
    int existingMode = existing ? existing.mode : 0;
    os_unfair_lock_unlock(&gMetalPoolLock);

    if (existingMode == 1 && existingQ && existingDev) {
        if (queueOut) *queueOut = existingQ;
        if (deviceOut) *deviceOut = existingDev;
        if (modeOut) *modeOut = 1;
        return;
    }
    if (existingMode == -1) {
        if (modeOut) *modeOut = -1;
        return;
    }

    Class compCls = object_getClass(compositor);
    const char *compClsName = compCls ? class_getName(compCls) : "";
    BOOL isAlightCompositor = (compClsName && (strstr(compClsName, "AlightMotion") != NULL ||
                                               strstr(compClsName, "AMCompositor") != NULL));

    void *implPtr = NULL;
    for (Class c = compCls; c != Nil; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, "compImpl");
        if (iv) {
            ptrdiff_t off = ivar_getOffset(iv);
            if (off > 0) {
                implPtr = *(void * const *)((const uint8_t *)(__bridge const void *)compositor + off);
            }
            break;
        }
    }

    if (!implPtr) {
        if (isAlightCompositor) {
            atomic_store(&gDetectedMetalCompositor, 1);
            if (modeOut) *modeOut = 1;
            if (!atomic_exchange(&gMetalQueueFailLogged, true)) {
                AMEditorPerfTraceEvent(@"metal.queue_fail",
                                       [NSString stringWithFormat:@"reason=no_impl comp=%p", (__bridge const void *)compositor]);
            }
        } else {
            AMCompositorMetalBinding *fb = [[AMCompositorMetalBinding alloc] init];
            fb.mode = -1;
            os_unfair_lock_lock(&gMetalPoolLock);
            objc_setAssociatedObject(compositor, kAMCompositorMetalBindingKey, fb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            os_unfair_lock_unlock(&gMetalPoolLock);
            if (atomic_load(&gDetectedMetalCompositor) == 0) {
                atomic_store(&gDetectedMetalCompositor, -1);
            }
            if (modeOut) *modeOut = -1;
        }
        return;
    }

    Class implCls = object_getClass((__bridge id)implPtr);
    const char *implName = implCls ? class_getName(implCls) : "";
    BOOL isMetalImpl = (implName && strstr(implName, "Metal") != NULL);
    BOOL isFallbackImpl = (implName && (strstr(implName, "Fallback") != NULL || strstr(implName, "CPU") != NULL));

    if (!isMetalImpl) {
        if (isFallbackImpl || !isAlightCompositor) {
            AMCompositorMetalBinding *fb = [[AMCompositorMetalBinding alloc] init];
            fb.mode = -1;
            fb.implName = implName ? [NSString stringWithUTF8String:implName] : @"";
            os_unfair_lock_lock(&gMetalPoolLock);
            objc_setAssociatedObject(compositor, kAMCompositorMetalBindingKey, fb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            os_unfair_lock_unlock(&gMetalPoolLock);
            if (atomic_load(&gDetectedMetalCompositor) == 0) {
                atomic_store(&gDetectedMetalCompositor, -1);
            }
            if (modeOut) *modeOut = -1;
        } else {
            atomic_store(&gDetectedMetalCompositor, 1);
            if (modeOut) *modeOut = 1;
            if (!atomic_exchange(&gMetalQueueFailLogged, true)) {
                AMEditorPerfTraceEvent(@"metal.queue_fail",
                                       [NSString stringWithFormat:@"reason=unknown_impl cls=%s comp=%p",
                                        implName ?: "?", (__bridge const void *)compositor]);
            }
        }
        return;
    }

    // 确认是 AMCompositorMetal：立刻锁定当前实例与全局模式为 Metal (1)，绝不回退未同步 CPU 锁读！
    atomic_store(&gDetectedMetalCompositor, 1);
    if (modeOut) *modeOut = 1;

    id<MTLCommandQueue> foundQueue = nil;
    for (Class c = implCls; c != Nil && !foundQueue; c = class_getSuperclass(c)) {
        Ivar qIvar = class_getInstanceVariable(c, "commandQueue");
        if (qIvar) {
            ptrdiff_t qOff = ivar_getOffset(qIvar);
            if (qOff > 0) {
                void *qPtr = *(void * const *)((const uint8_t *)implPtr + qOff);
                if (qPtr) {
                    Class qCls = object_getClass((__bridge id)qPtr);
                    if (qCls && class_conformsToProtocol(qCls, @protocol(MTLCommandQueue))) {
                        foundQueue = (__bridge id<MTLCommandQueue>)qPtr;
                    }
                }
            }
            break;
        }
    }

    if (foundQueue && foundQueue.device) {
        AMCompositorMetalBinding *bind = [[AMCompositorMetalBinding alloc] init];
        bind.mode = 1;
        bind.queue = foundQueue;
        bind.device = foundQueue.device;
        bind.implName = implName ? [NSString stringWithUTF8String:implName] : @"";

        BOOL shouldLogBinding = NO;
        NSUInteger qIdx = 0;
        NSUInteger bindIdx = 0;
        uintptr_t compAddr = (uintptr_t)(__bridge const void *)compositor;
        uintptr_t qAddr = (uintptr_t)(__bridge const void *)foundQueue;
        os_unfair_lock_lock(&gMetalPoolLock);
        objc_setAssociatedObject(compositor, kAMCompositorMetalBindingKey, bind, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCompositorMetalQueue = foundQueue;
        gCompositorMetalDevice = foundQueue.device;
        for (NSUInteger i = 0; i < gMetalLoggedQueueCount; i++) {
            if (gMetalLoggedQueuePtrs[i] == qAddr) {
                qIdx = i + 1;
                break;
            }
        }
        if (qIdx == 0) {
            if (gMetalLoggedQueueCount < 16) {
                gMetalLoggedQueuePtrs[gMetalLoggedQueueCount++] = qAddr;
                qIdx = gMetalLoggedQueueCount;
            } else {
                qIdx = gMetalLoggedQueueCount + 1;
            }
        }
        BOOL pairSeen = NO;
        for (NSUInteger i = 0; i < gMetalLoggedBindingCount; i++) {
            if (gMetalLoggedBindings[i].compAddr == compAddr &&
                gMetalLoggedBindings[i].queueAddr == qAddr) {
                pairSeen = YES;
                bindIdx = i + 1;
                break;
            }
        }
        if (!pairSeen && gMetalLoggedBindingCount < 16) {
            gMetalLoggedBindings[gMetalLoggedBindingCount].compAddr = compAddr;
            gMetalLoggedBindings[gMetalLoggedBindingCount].queueAddr = qAddr;
            gMetalLoggedBindingCount++;
            bindIdx = gMetalLoggedBindingCount;
            shouldLogBinding = YES;
        }
        os_unfair_lock_unlock(&gMetalPoolLock);

        if (queueOut) *queueOut = foundQueue;
        if (deviceOut) *deviceOut = foundQueue.device;
        if (shouldLogBinding) {
            atomic_store(&gMetalQueueBindLogged, true);
            AMEditorPerfTraceEvent(@"metal.queue_ok",
                                   [NSString stringWithFormat:@"impl=%s dev=%@ comp=%p q=%p qIdx=%lu bindIdx=%lu",
                                    implName ?: "?", foundQueue.device.name ?: @"?",
                                    (__bridge const void *)compositor,
                                    (__bridge const void *)foundQueue,
                                    (unsigned long)qIdx,
                                    (unsigned long)bindIdx]);
        }
    } else {
        if (!atomic_exchange(&gMetalQueueFailLogged, true)) {
            AMEditorPerfTraceEvent(@"metal.queue_fail",
                                   [NSString stringWithFormat:@"reason=no_queue impl=%s comp=%p",
                                    implName ?: "?", (__bridge const void *)compositor]);
        }
    }
}

static void AMEditorPerfProbeCompositorMetalQueue(id _Nullable compositor) {
    AMEditorPerfProbeCompositorMetalQueueResolved(compositor, NULL, NULL, NULL);
}

static void AMEditorPerfReloadFrameAuditConfig(void) {
    NSString *cfgPath = gFrameAuditConfigPath;
    if (!cfgPath.length || ![NSFileManager.defaultManager fileExistsAtPath:cfgPath]) {
        atomic_store(&gFrameAuditEnabled, false);
        atomic_store(&gFrameAuditBypassCache, false);
        atomic_store(&gFrameAuditBypassDraft, false);
        atomic_store(&gFrameAuditBypassPreRender, false);
        atomic_store(&gFrameAuditCaptureUnsynced, false);
        atomic_store(&gFrameAuditSessionDumps, 0);
        atomic_store(&gFrameAuditUnsyncedCaptured, false);
        os_unfair_lock_lock(&gFrameAuditLock);
        gFrameAuditTargetFrames = nil;
        [gFrameAuditSessionTags removeAllObjects];
        os_unfair_lock_unlock(&gFrameAuditLock);
        return;
    }

    NSString *raw = [NSString stringWithContentsOfFile:cfgPath encoding:NSUTF8StringEncoding error:nil];
    BOOL bypassCache = NO;
    BOOL bypassDraft = NO;
    BOOL bypassPre = NO;
    BOOL capUnsynced = NO;
    NSMutableSet<NSNumber *> *targets = [NSMutableSet set];

    for (NSString *lineRaw in [raw componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [lineRaw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [[line substringToIndex:eq.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString *v = [[line substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([k isEqualToString:@"bypass_cache"]) {
            bypassCache = (v.integerValue != 0);
        } else if ([k isEqualToString:@"bypass_draft"]) {
            bypassDraft = (v.integerValue != 0);
        } else if ([k isEqualToString:@"bypass_prerender"]) {
            bypassPre = (v.integerValue != 0);
        } else if ([k isEqualToString:@"capture_unsynced"]) {
            capUnsynced = (v.integerValue != 0);
        } else if ([k isEqualToString:@"dump_frames"]) {
            for (NSString *tok in [v componentsSeparatedByString:@","]) {
                NSString *t = [tok stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (t.length) {
                    [targets addObject:@(t.longLongValue)];
                }
            }
        }
    }
    if (!targets.count) {
        [targets addObject:@(0)];
    }

    if (gFrameAuditOutDir.length) {
        [NSFileManager.defaultManager createDirectoryAtPath:gFrameAuditOutDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    }

    os_unfair_lock_lock(&gFrameAuditLock);
    gFrameAuditTargetFrames = [targets copy];
    if (!gFrameAuditSessionTags) gFrameAuditSessionTags = [NSMutableSet set];
    [gFrameAuditSessionTags removeAllObjects];
    os_unfair_lock_unlock(&gFrameAuditLock);

    atomic_store(&gFrameAuditSessionDumps, 0);
    atomic_store(&gFrameAuditUnsyncedCaptured, false);
    atomic_store(&gFrameAuditBypassCache, bypassCache);
    atomic_store(&gFrameAuditBypassDraft, bypassDraft);
    atomic_store(&gFrameAuditBypassPreRender, bypassPre);
    atomic_store(&gFrameAuditCaptureUnsynced, capUnsynced);
    atomic_store(&gFrameAuditEnabled, true);

    AMEditorPerfTraceEvent(@"frameaudit.cfg",
                           [NSString stringWithFormat:@"bC=%d bD=%d bP=%d capU=%d nF=%lu",
                            bypassCache ? 1 : 0, bypassDraft ? 1 : 0, bypassPre ? 1 : 0,
                            capUnsynced ? 1 : 0, (unsigned long)targets.count]);
}

static BOOL AMEditorPerfIsAuditTargetFrame(int64_t frameIndex) {
    if (!atomic_load(&gFrameAuditEnabled)) return NO;
    os_unfair_lock_lock(&gFrameAuditLock);
    BOOL hit = [gFrameAuditTargetFrames containsObject:@(frameIndex)];
    os_unfair_lock_unlock(&gFrameAuditLock);
    return hit;
}

static BOOL AMEditorPerfShouldAuditFramePreview(NSString *tag, int64_t frameIndex) {
    if (!atomic_load(&gFrameAuditEnabled)) return NO;
    if (atomic_load(&gFrameAuditSessionDumps) >= 24) return NO;
    NSString *dedupKey = [NSString stringWithFormat:@"%@_f%lld", tag ?: @"?", (long long)frameIndex];
    os_unfair_lock_lock(&gFrameAuditLock);
    BOOL ok = [gFrameAuditTargetFrames containsObject:@(frameIndex)] &&
              ![gFrameAuditSessionTags containsObject:dedupKey];
    os_unfair_lock_unlock(&gFrameAuditLock);
    return ok;
}

static void AMEditorPerfDumpBGRAForAuditIfNeeded(NSString *tag,
                                                 uint64_t sessionID,
                                                 int64_t frameIndex,
                                                 const uint8_t *bytes,
                                                 size_t width,
                                                 size_t height,
                                                 size_t bytesPerRow,
                                                 float scaleFactor,
                                                 BOOL isDraft,
                                                 BOOL isPreRender) {
    if (!atomic_load(&gFrameAuditEnabled) || !bytes || width < 16 || height < 16 || bytesPerRow < width * 4) return;
    if (!gFrameAuditOutDir.length || !gTraceQueue) return;

    NSString *dedupKey = [NSString stringWithFormat:@"%@_f%lld", tag ?: @"?", (long long)frameIndex];
    os_unfair_lock_lock(&gFrameAuditLock);
    BOOL allow = [gFrameAuditTargetFrames containsObject:@(frameIndex)] &&
                 ![gFrameAuditSessionTags containsObject:dedupKey] &&
                 (atomic_load(&gFrameAuditSessionDumps) < 24);
    if (allow) {
        [gFrameAuditSessionTags addObject:dedupKey];
        atomic_fetch_add(&gFrameAuditSessionDumps, 1);
    }
    os_unfair_lock_unlock(&gFrameAuditLock);
    if (!allow) return;

    size_t tightStride = width * 4;
    size_t tightBytes = tightStride * height;
    NSMutableData *tight = [NSMutableData dataWithLength:tightBytes];
    uint8_t *dst = (uint8_t *)tight.mutableBytes;
    if (!dst) return;
    if (bytesPerRow == tightStride) {
        memcpy(dst, bytes, tightBytes);
    } else {
        for (size_t y = 0; y < height; y++) {
            memcpy(dst + y * tightStride, bytes + y * bytesPerRow, tightStride);
        }
    }

    NSString *outDir = gFrameAuditOutDir;
    NSString *safeTag = tag ?: @"frame";
    dispatch_async(gTraceQueue, ^{
        @autoreleasepool {
            const uint8_t *px = (const uint8_t *)tight.bytes;
            uint64_t totalPx = (uint64_t)width * (uint64_t)height;
            uint64_t alphaZero = 0;
            uint64_t blackOpaque = 0;
            uint64_t nonZero = 0;
            uint64_t leftAlphaZero = 0;
            uint64_t rightAlphaZero = 0;
            size_t halfW = width / 2;
            uint64_t leftTotal = (uint64_t)halfW * (uint64_t)height;
            uint64_t rightTotal = totalPx - leftTotal;

            for (size_t y = 0; y < height; y++) {
                const uint8_t *row = px + y * tightStride;
                for (size_t x = 0; x < width; x++) {
                    uint8_t b = row[x * 4 + 0];
                    uint8_t g = row[x * 4 + 1];
                    uint8_t r = row[x * 4 + 2];
                    uint8_t a = row[x * 4 + 3];
                    if (a == 0) {
                        alphaZero++;
                        if (x < halfW) leftAlphaZero++;
                        else rightAlphaZero++;
                    } else if (r <= 2 && g <= 2 && b <= 2) {
                        blackOpaque++;
                    }
                    if ((b | g | r | a) != 0) nonZero++;
                }
            }

            unsigned char digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256(px, (CC_LONG)MIN(tightBytes, (size_t)UINT32_MAX), digest);
            NSMutableString *shaShort = [NSMutableString stringWithCapacity:16];
            for (int i = 0; i < 8; i++) [shaShort appendFormat:@"%02x", digest[i]];

            NSString *pngName = [NSString stringWithFormat:@"s%llu_%@_f%lld_%zux%zu.png",
                                 (unsigned long long)sessionID, safeTag, (long long)frameIndex, width, height];
            NSString *pngPath = [outDir stringByAppendingPathComponent:pngName];
            BOOL pngOK = NO;
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)tight);
            if (cs && provider) {
                CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
                CGImageRef cgImg = CGImageCreate(width, height, 8, 32, tightStride, cs, bi,
                                                 provider, NULL, false, kCGRenderingIntentDefault);
                if (cgImg) {
                    NSURL *url = [NSURL fileURLWithPath:pngPath];
                    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
                        (__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
                    if (dest) {
                        CGImageDestinationAddImage(dest, cgImg, NULL);
                        pngOK = CGImageDestinationFinalize(dest);
                        CFRelease(dest);
                    }
                    CGImageRelease(cgImg);
                }
            }
            if (provider) CGDataProviderRelease(provider);
            if (cs) CGColorSpaceRelease(cs);

            NSString *logLine = [NSString stringWithFormat:
                @"%.3f sid=%llu tag=%@ f=%lld size=%zux%zu sc=%.2f drf=%d pre=%d "
                @"a0=%.2f%% leftA0=%.2f%% rightA0=%.2f%% blk=%.2f%% nz=%.2f%% sha=%@ png=%d file=%@\n",
                CFAbsoluteTimeGetCurrent(), (unsigned long long)sessionID, safeTag, (long long)frameIndex,
                width, height, scaleFactor, isDraft ? 1 : 0, isPreRender ? 1 : 0,
                totalPx ? (100.0 * (double)alphaZero / (double)totalPx) : 0.0,
                leftTotal ? (100.0 * (double)leftAlphaZero / (double)leftTotal) : 0.0,
                rightTotal ? (100.0 * (double)rightAlphaZero / (double)rightTotal) : 0.0,
                totalPx ? (100.0 * (double)blackOpaque / (double)totalPx) : 0.0,
                totalPx ? (100.0 * (double)nonZero / (double)totalPx) : 0.0,
                shaShort, pngOK ? 1 : 0, pngName];

            NSString *auditLog = [outDir stringByAppendingPathComponent:@"audit.log"];
            NSData *d = [logLine dataUsingEncoding:NSUTF8StringEncoding];
            if (d.length) {
                if (![NSFileManager.defaultManager fileExistsAtPath:auditLog]) {
                    [d writeToFile:auditLog atomically:YES];
                } else {
                    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:auditLog];
                    if (fh) {
                        @try {
                            [fh seekToEndOfFile];
                            [fh writeData:d];
                        } @catch (__unused NSException *ex) {
                        } @finally {
                            [fh closeFile];
                        }
                    }
                }
            }
        }
    });
}

// MARK: - 零 CVPixelBufferPool 滞留 + Metal 同队列同步编码与防错位解码

static void AMEditorPerfCompressAndCommitBGRAOnEncodeQueue(const uint8_t *srcBase,
                                                           size_t srcW,
                                                           size_t srcH,
                                                           size_t srcStride,
                                                           uint64_t sessionID,
                                                           int64_t frameIndex,
                                                           uint64_t generation,
                                                           uint64_t preRenderToken,
                                                           uint64_t foregroundEpoch,
                                                           BOOL fromPreRender,
                                                           float renderCostMS,
                                                           BOOL isDraftQuality) {
    if (!srcBase || srcW < 32 || srcH < 32 || srcW > 4096 || srcH > 4096 || srcStride < srcW * 4) return;
    uint64_t fp = AMEditorPerfMemoryFootprintBytes();
    BOOL hotOrTight = (fp > 560ULL * 1024ULL * 1024ULL) ||
                      (AMEditorPerfCurrentThermalState() >= NSProcessInfoThermalStateFair);
    size_t targetLongEdge = hotOrTight ? kAMCacheHotLongEdge : kAMCacheMaxLongEdge;
    size_t dstW = srcW;
    size_t dstH = srcH;
    size_t longEdge = MAX(srcW, srcH);
    if (isDraftQuality && longEdge > targetLongEdge) {
        double ratio = (double)targetLongEdge / (double)longEdge;
        dstW = MAX((size_t)32, ((size_t)llround(srcW * ratio)) & ~(size_t)1);
        dstH = MAX((size_t)32, ((size_t)llround(srcH * ratio)) & ~(size_t)1);
    }
    size_t dstStride = dstW * 4;
    size_t rawSize = dstStride * dstH;
    // A tightly packed readback stays valid on this queue through compression.
    // Only materialize an intermediate buffer for padding or a scrub resize.
    NSMutableData *rawCopy = nil;
    const uint8_t *rawBuf = srcBase;
    if (dstW != srcW || dstH != srcH || srcStride != dstStride) {
        rawCopy = [NSMutableData dataWithLength:rawSize];
        uint8_t *dst = rawCopy.mutableBytes;
        if (!dst) return;
        if (dstW == srcW && dstH == srcH) {
            for (size_t y = 0; y < dstH; y++) {
                memcpy(dst + y * dstStride, srcBase + y * srcStride, dstStride);
            }
        } else {
            vImage_Buffer vSrc = {(void *)srcBase, srcH, srcW, srcStride};
            vImage_Buffer vDst = {dst, dstH, dstW, dstStride};
            if (vImageScale_ARGB8888(&vSrc, &vDst, NULL, kvImageNoFlags) != kvImageNoError) return;
        }
        rawBuf = dst;
    }

    size_t compCap = rawSize + 1024;
    if (gEncodeCompScratchCap < compCap) {
        uint8_t *nb = (uint8_t *)realloc(gEncodeCompScratch, compCap);
        if (nb) {
            gEncodeCompScratch = nb;
            gEncodeCompScratchCap = compCap;
        }
    }
    NSData *payload = nil;
    BOOL isCompressed = NO;
    if (gEncodeCompScratch && gEncodeCompScratchCap >= compCap) {
        size_t cLen = compression_encode_buffer(
            gEncodeCompScratch, compCap, rawBuf, rawSize, NULL, COMPRESSION_LZ4);
        if (cLen > 0 && cLen < (size_t)(rawSize * 0.92)) {
            payload = [NSData dataWithBytes:gEncodeCompScratch length:cLen];
            isCompressed = YES;
        }
    }
    if (!payload) {
        payload = rawCopy ?: [NSData dataWithBytes:rawBuf length:rawSize];
    }

    AMCachedPreviewFrame *entry = [[AMCachedPreviewFrame alloc] init];
    entry.frameIndex = frameIndex;
    entry.generation = generation;
    entry.width = dstW;
    entry.height = dstH;
    entry.rawBytes = rawSize;
    entry.compressed = isCompressed;
    entry.isDraftQuality = isDraftQuality;
    entry.fromRestoredSnapshot = NO;
    entry.payload = payload;
    entry.renderCostMS = renderCostMS;

    uint64_t budget = AMEditorPerfCurrentCacheBudgetBytes();
    AMEditorPerfTryCommitFrameEntry(
        entry, sessionID, generation, preRenderToken, foregroundEpoch, fromPreRender, budget);
}

static void AMEditorPerfEncodeAndStorePixelBufferForCompositor(CVPixelBufferRef pixelBuffer,
                                                               uint64_t sessionID,
                                                               int64_t frameIndex,
                                                               uint64_t generation,
                                                               uint64_t preRenderToken,
                                                               uint64_t foregroundEpoch,
                                                               BOOL fromPreRender,
                                                               float renderCostMS,
                                                               BOOL isDraftQuality,
                                                               BOOL hasExplicitMetalBinding,
                                                               id<MTLCommandQueue> _Nullable explicitMetalQueue,
                                                               id<MTLDevice> _Nullable explicitMetalDevice,
                                                               int explicitMetalMode) {
    if (!pixelBuffer || !gEncodeQueue) return;
    if (CVPixelBufferGetPixelFormatType(pixelBuffer) != kCVPixelFormatType_32BGRA) return;
    if (AMEditorPerfIsStartupPlaceholderSession()) return;
    if (sessionID != atomic_load(&gProjectSessionIDFast)) return;
    if (generation != atomic_load(&gCacheGenerationFast)) return;
    if (fromPreRender && preRenderToken != atomic_load(&gPreRenderCancelTokenFast)) return;
    if (!atomic_load(&gAppInForeground) || foregroundEpoch != atomic_load(&gAppForegroundEpoch)) return;
    BOOL auditEnabled = atomic_load(&gFrameAuditEnabled);
    BOOL auditBypassStore = auditEnabled && atomic_load(&gFrameAuditBypassCache);
    NSString *auditTag = auditBypassStore
        ? @"native10"
        : (fromPreRender ? @"prerender" : (isDraftQuality ? @"draft" : @"live10"));
    BOOL needAuditDump = auditEnabled && AMEditorPerfShouldAuditFramePreview(auditTag, frameIndex);
    if (auditBypassStore && !needAuditDump) {
        return;
    }

    // Reject wrong-size live buffers before allocating a Metal texture or LZ4 scratch.
    // The commit gate rechecks dimensions after asynchronous completion.
    size_t pixelWidth = CVPixelBufferGetWidth(pixelBuffer);
    size_t pixelHeight = CVPixelBufferGetHeight(pixelBuffer);
    if (!isDraftQuality && !needAuditDump) {
        os_unfair_lock_lock(&gCacheLock);
        BOOL sizeOK = AMEditorPerfMatchesRenderSizeLocked(pixelWidth, pixelHeight);
        os_unfair_lock_unlock(&gCacheLock);
        if (!sizeOK) {
            atomic_fetch_add(&gRejectedFrameSizes, 1);
            return;
        }
    }
    BOOL playing = !fromPreRender && atomic_load(&gUserWantsPlayingFast);
    uint64_t footprint = AMEditorPerfMemoryFootprintBytes();
    BOOL pressure = CACurrentMediaTime() < atomic_load(&gCachePressureUntil);
    if (footprint > kAMPreRenderMemCeil ||
        (playing && !needAuditDump && (pressure ||
            (atomic_load(&gActiveLiveRenders) > 0 && (renderCostMS > 33.0f || footprint > 640ULL*1024*1024))))) {
        if (playing) atomic_fetch_add(&gPlaybackReadbackSkips, 1);
        return;
    }
    int32_t queued = atomic_fetch_add(&gPendingEncodes, 1);
    if (queued >= (playing ? 1 : 2) && !needAuditDump) {
        if (playing) atomic_fetch_add(&gPlaybackReadbackSkips, 1);
        atomic_fetch_sub(&gPendingEncodes, 1);
        return;
    }

    os_unfair_lock_lock(&gLiveStateLock);
    float currentScaleFactor = isDraftQuality ? gActiveScaledFactor : 1.0f;
    os_unfair_lock_unlock(&gLiveStateLock);

    id<MTLCommandQueue> metalQueue = nil;
    id<MTLDevice> metalDevice = nil;
    int metalMode = 0;
    BOOL forceFailClosed = NO;

    os_unfair_lock_lock(&gMetalPoolLock);
    forceFailClosed = gAuditForceMetalFailClosed;
    if (hasExplicitMetalBinding) {
        // v19: 严格仅使用生产该帧的 compositor 所绑定的专属 Metal 队列，绝不借用其他合成器的全局队列！
        metalMode = forceFailClosed ? 1 : explicitMetalMode;
        metalQueue = forceFailClosed ? nil : explicitMetalQueue;
        metalDevice = forceFailClosed ? nil : (explicitMetalDevice ?: (metalQueue ? metalQueue.device : nil));
    } else {
        metalQueue = forceFailClosed ? nil : (gAuditMetalQueueOverrideSet ? gAuditMetalQueueOverride : gCompositorMetalQueue);
        metalDevice = forceFailClosed ? nil : (metalQueue ? metalQueue.device : gCompositorMetalDevice);
        metalMode = atomic_load(&gDetectedMetalCompositor);
    }
    os_unfair_lock_unlock(&gMetalPoolLock);

    // 路径 A（真机 Build 865 默认）：Metal 异步合成器同队列 GPU Blit 同步回读。
    // 绝不对未完成渲染的 IOSurface 执行同步 CPU 锁读，拿不到同队列或 Blit 失败时严格 fail-closed 拒入库！
    if (metalMode != -1 || forceFailClosed) {
        size_t srcW = CVPixelBufferGetWidth(pixelBuffer);
        size_t srcH = CVPixelBufferGetHeight(pixelBuffer);

        // 可选可控审计对照：仅在明确启用 capture_unsynced=1 时抓 1 帧旧未同步 CPU 直读快照，绝不入库！
        if (auditEnabled &&
            atomic_load(&gFrameAuditCaptureUnsynced) &&
            !atomic_load(&gFrameAuditUnsyncedCaptured) &&
            AMEditorPerfIsAuditTargetFrame(frameIndex)) {
            if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                void *uBase = CVPixelBufferGetBaseAddress(pixelBuffer);
                size_t uStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
                if (uBase && srcW >= 32 && srcH >= 32) {
                    atomic_store(&gFrameAuditUnsyncedCaptured, true);
                    AMEditorPerfDumpBGRAForAuditIfNeeded(
                        @"unsynced", sessionID, frameIndex, (const uint8_t *)uBase,
                        srcW, srcH, uStride, currentScaleFactor, isDraftQuality, fromPreRender);
                }
                CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
            }
        }

        IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixelBuffer);
        if (!metalQueue || !metalDevice || !surface ||
            srcW < 32 || srcH < 32 || srcW > 4096 || srcH > 4096) {
            atomic_fetch_add(&gStatMetalSyncDrops, 1);
            atomic_fetch_sub(&gPendingEncodes, 1);
            return;
        }

        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:srcW
                                                                                       height:srcH
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> srcTex = [metalDevice newTextureWithDescriptor:desc iosurface:surface plane:0];
        size_t blitBytesPerRow = ((srcW * 4) + 255) & ~(size_t)255;
        size_t blitTotalBytes = blitBytesPerRow * srcH;
        id<MTLBuffer> readbackBuf = srcTex ? AMEditorPerfAcquireMetalReadbackBuffer(metalDevice, blitTotalBytes) : nil;
        id<MTLCommandBuffer> blitCmd = (srcTex && readbackBuf) ? [metalQueue commandBuffer] : nil;
        id<MTLBlitCommandEncoder> blit = blitCmd ? [blitCmd blitCommandEncoder] : nil;

        if (!srcTex || !readbackBuf || !blitCmd || !blit) {
            if (readbackBuf) AMEditorPerfReturnMetalReadbackBuffer(readbackBuf);
            atomic_fetch_add(&gStatMetalSyncDrops, 1);
            atomic_fetch_sub(&gPendingEncodes, 1);
            return;
        }

        [blit copyFromTexture:srcTex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(srcW, srcH, 1)
                     toBuffer:readbackBuf
            destinationOffset:0
       destinationBytesPerRow:blitBytesPerRow
     destinationBytesPerImage:blitTotalBytes];
        [blit endEncoding];

        [blitCmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            if (cb.status != MTLCommandBufferStatusCompleted) {
                AMEditorPerfReturnMetalReadbackBuffer(readbackBuf);
                atomic_fetch_add(&gStatMetalSyncDrops, 1);
                atomic_fetch_sub(&gPendingEncodes, 1);
                return;
            }
            dispatch_async(gEncodeQueue, ^{
                @autoreleasepool {
                    BOOL stillValid = (sessionID == atomic_load(&gProjectSessionIDFast)) &&
                                      (generation == atomic_load(&gCacheGenerationFast)) &&
                                      (!fromPreRender || preRenderToken == atomic_load(&gPreRenderCancelTokenFast)) &&
                                      (foregroundEpoch == atomic_load(&gAppForegroundEpoch)) &&
                                      atomic_load(&gAppInForeground) &&
                                      atomic_load(&gEditorActive) &&
                                      !atomic_load(&gExportActive);
                    const uint8_t *bufBytes = (const uint8_t *)readbackBuf.contents;
                    if (stillValid && bufBytes) {
                        if (needAuditDump) {
                            AMEditorPerfDumpBGRAForAuditIfNeeded(
                                auditTag, sessionID, frameIndex, bufBytes,
                                srcW, srcH, blitBytesPerRow, currentScaleFactor, isDraftQuality, fromPreRender);
                        }
                        if (!auditBypassStore) {
                            AMEditorPerfCompressAndCommitBGRAOnEncodeQueue(
                                bufBytes, srcW, srcH, blitBytesPerRow,
                                sessionID, frameIndex, generation, preRenderToken, foregroundEpoch,
                                fromPreRender, renderCostMS, isDraftQuality);
                        }
                        atomic_fetch_add(&gStatPoolFastCopy, 1);
                    }
                    AMEditorPerfReturnMetalReadbackBuffer(readbackBuf);
                    atomic_fetch_sub(&gPendingEncodes, 1);
                }
            });
        }];

        // 严格在 orig_AVRequest_finishFrame 之前排入同一串行 MTLCommandQueue：
        // 保证 GPU 顺序执行 Render(N) -> Blit(N -> 私有 readbackBuf) -> Render(N+1)，零撕裂、零 Pool 滞留！
        [blitCmd commit];
        atomic_fetch_add(&gStatMetalSyncBlits, 1);
        return;
    }

    // 路径 B（仅明确 CPU/Fallback 合成器或非 Metal 单测 Mock）：零 Pool 滞留同步快拷后异步压缩入库
    size_t srcW = 0;
    size_t srcH = 0;
    size_t tightStride = 0;
    NSMutableData *tightCopy = nil;

    if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        srcW = CVPixelBufferGetWidth(pixelBuffer);
        srcH = CVPixelBufferGetHeight(pixelBuffer);
        size_t srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
        void *srcBase = CVPixelBufferGetBaseAddress(pixelBuffer);
        if (srcBase && srcW >= 32 && srcH >= 32 && srcW <= 4096 && srcH <= 4096) {
            tightStride = srcW * 4;
            size_t tightBytes = tightStride * srcH;
            tightCopy = [NSMutableData dataWithLength:tightBytes];
            uint8_t *dst = (uint8_t *)tightCopy.mutableBytes;
            if (dst) {
                if (srcStride == tightStride) {
                    memcpy(dst, srcBase, tightBytes);
                } else {
                    for (size_t y = 0; y < srcH; y++) {
                        memcpy(dst + y * tightStride, (const uint8_t *)srcBase + y * srcStride, tightStride);
                    }
                }
                atomic_fetch_add(&gStatPoolFastCopy, 1);
            } else {
                tightCopy = nil;
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    }

    if (!tightCopy) {
        atomic_fetch_sub(&gPendingEncodes, 1);
        return;
    }

    dispatch_async(gEncodeQueue, ^{
        @autoreleasepool {
            if (sessionID == atomic_load(&gProjectSessionIDFast) &&
                generation == atomic_load(&gCacheGenerationFast) &&
                (!fromPreRender || preRenderToken == atomic_load(&gPreRenderCancelTokenFast)) &&
                foregroundEpoch == atomic_load(&gAppForegroundEpoch) &&
                atomic_load(&gAppInForeground) &&
                atomic_load(&gEditorActive) &&
                !atomic_load(&gExportActive)) {
                const uint8_t *rawBuf = (const uint8_t *)tightCopy.bytes;
                if (needAuditDump) {
                    AMEditorPerfDumpBGRAForAuditIfNeeded(
                        auditTag, sessionID, frameIndex, rawBuf,
                        srcW, srcH, tightStride, currentScaleFactor, isDraftQuality, fromPreRender);
                }
                if (!auditBypassStore) {
                    AMEditorPerfCompressAndCommitBGRAOnEncodeQueue(
                        rawBuf, srcW, srcH, tightStride,
                        sessionID, frameIndex, generation, preRenderToken, foregroundEpoch,
                        fromPreRender, renderCostMS, isDraftQuality);
                }
            }
            atomic_fetch_sub(&gPendingEncodes, 1);
        }
    });
}

static void AMEditorPerfEncodeAndStorePixelBufferWithQuality(CVPixelBufferRef pixelBuffer,
                                                             uint64_t sessionID,
                                                             int64_t frameIndex,
                                                             uint64_t generation,
                                                             uint64_t preRenderToken,
                                                             uint64_t foregroundEpoch,
                                                             BOOL fromPreRender,
                                                             float renderCostMS,
                                                             BOOL isDraftQuality) {
    AMEditorPerfEncodeAndStorePixelBufferForCompositor(
        pixelBuffer, sessionID, frameIndex, generation, preRenderToken, foregroundEpoch,
        fromPreRender, renderCostMS, isDraftQuality, NO, nil, nil, 0);
}

static void AMEditorPerfEncodeAndStorePixelBuffer(CVPixelBufferRef pixelBuffer,
                                                  uint64_t sessionID,
                                                  int64_t frameIndex,
                                                  uint64_t generation,
                                                  uint64_t preRenderToken,
                                                  uint64_t foregroundEpoch,
                                                  BOOL fromPreRender,
                                                  float renderCostMS) {
    AMEditorPerfEncodeAndStorePixelBufferWithQuality(
        pixelBuffer, sessionID, frameIndex, generation, preRenderToken, foregroundEpoch,
        fromPreRender, renderCostMS, NO);
}

static BOOL AMEditorPerfDecodeFrameIntoPixelBuffer(AMCachedPreviewFrame *entry,
                                                   CVPixelBufferRef dstBuffer) {
    if (!entry || !dstBuffer) return NO;
    if (CVPixelBufferGetPixelFormatType(dstBuffer) != kCVPixelFormatType_32BGRA) return NO;
    if (entry.width < 32 || entry.height < 32 || entry.width > 4096 || entry.height > 4096) return NO;
    if (entry.rawBytes != entry.width * entry.height * 4) return NO;
    if (!entry.isDraftQuality &&
        (entry.width != CVPixelBufferGetWidth(dstBuffer) ||
         entry.height != CVPixelBufferGetHeight(dstBuffer))) return NO;

    // A full, tightly packed BGRA destination can receive the lossless image directly.
    // Avoid both the global decode lock and a second full-frame memory copy.
    if (!entry.isDraftQuality && !atomic_load(&gFrameAuditEnabled) &&
        CVPixelBufferGetBytesPerRow(dstBuffer) == entry.width * 4) {
        if (CVPixelBufferLockBaseAddress(dstBuffer, 0) != kCVReturnSuccess) return NO;
        uint8_t *pixels = CVPixelBufferGetBaseAddress(dstBuffer);
        BOOL complete = NO;
        if (pixels && entry.payload.length) {
            if (entry.compressed) {
                complete = compression_decode_buffer(pixels, entry.rawBytes, entry.payload.bytes,
                                                     entry.payload.length, NULL, COMPRESSION_LZ4) == entry.rawBytes;
            } else if (entry.payload.length == entry.rawBytes) {
                memcpy(pixels, entry.payload.bytes, entry.rawBytes);
                complete = YES;
            }
        }
        CVPixelBufferUnlockBaseAddress(dstBuffer, 0);
        if (complete) atomic_fetch_add(&gDirectDecodes, 1);
        return complete;
    }

    os_unfair_lock_lock(&gDecodeScratchLock);
    const uint8_t *srcPixels = NULL;
    if (entry.compressed) {
        if (gDecodeScratchCap < entry.rawBytes) {
            uint8_t *nb = (uint8_t *)realloc(gDecodeScratch, entry.rawBytes);
            if (!nb) {
                os_unfair_lock_unlock(&gDecodeScratchLock);
                return NO;
            }
            gDecodeScratch = nb;
            gDecodeScratchCap = entry.rawBytes;
        }
        size_t outLen = compression_decode_buffer(
            gDecodeScratch, entry.rawBytes,
            entry.payload.bytes, entry.payload.length,
            NULL, COMPRESSION_LZ4);
        if (outLen != entry.rawBytes) {
            os_unfair_lock_unlock(&gDecodeScratchLock);
            return NO;
        }
        srcPixels = gDecodeScratch;
    } else {
        if (entry.payload.length < entry.rawBytes) {
            os_unfair_lock_unlock(&gDecodeScratchLock);
            return NO;
        }
        srcPixels = (const uint8_t *)entry.payload.bytes;
    }

    BOOL ok = NO;
    if (CVPixelBufferLockBaseAddress(dstBuffer, 0) == kCVReturnSuccess) {
        size_t dstW = CVPixelBufferGetWidth(dstBuffer);
        size_t dstH = CVPixelBufferGetHeight(dstBuffer);
        size_t dstStride = CVPixelBufferGetBytesPerRow(dstBuffer);
        void *dstBase = CVPixelBufferGetBaseAddress(dstBuffer);
        size_t srcStride = entry.width * 4;
        // 严格防画幅/视口错位守卫：宽高比偏差超过 2.5% 宁可 cache miss 走原生渲染，绝不拉伸变形！
        double srcAspect = (double)entry.width / (double)entry.height;
        double dstAspect = (dstH > 0) ? ((double)dstW / (double)dstH) : 0.0;
        BOOL aspectOK = (dstW >= 32 && dstH >= 32 && fabs(srcAspect - dstAspect) <= 0.025);
        if (dstBase && aspectOK) {
            if (dstW == entry.width && dstH == entry.height) {
                if (dstStride == srcStride) {
                    memcpy(dstBase, srcPixels, entry.rawBytes);
                } else {
                    for (size_t y = 0; y < dstH; y++) {
                        memcpy((uint8_t *)dstBase + y * dstStride,
                               srcPixels + y * srcStride,
                               srcStride);
                    }
                }
                ok = YES;
            } else {
                vImage_Buffer vSrc = {(void *)srcPixels, entry.height, entry.width, srcStride};
                vImage_Buffer vDst = {dstBase, dstH, dstW, dstStride};
                vImage_Error err = vImageScale_ARGB8888(&vSrc, &vDst, NULL, kvImageNoFlags);
                ok = (err == kvImageNoError);
            }
            if (ok && atomic_load(&gFrameAuditEnabled)) {
                NSString *hitTag = entry.fromRestoredSnapshot ? @"restorehit" : @"ramhit";
                AMEditorPerfDumpBGRAForAuditIfNeeded(
                    hitTag, atomic_load(&gProjectSessionIDFast), entry.frameIndex,
                    (const uint8_t *)dstBase, dstW, dstH, dstStride,
                    entry.isDraftQuality ? 0.50f : 1.0f, entry.isDraftQuality, NO);
            }
        }
        CVPixelBufferUnlockBaseAddress(dstBuffer, 0);
    }

    os_unfair_lock_unlock(&gDecodeScratchLock);
    return ok;
}

// MARK: - 时间线 AE 缓存进度条刷新

static void AMEditorPerfUpdateCacheBarOnMain(void) {
    static _Atomic BOOL scheduled = false;
    if (atomic_exchange(&scheduled, true)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        atomic_store(&scheduled, false);
        if (!atomic_load(&gAppInForeground) || !atomic_load(&gEditorActive)) return;

        os_unfair_lock_lock(&gLiveStateLock);
        UICollectionView *timeline = gActiveTimelineView;
        UIView *timeScale = gActiveTimeScaleView;
        AVPlayerItem *liveItem = gLivePlayerItem;
        id liveInstr = gOrigInstruction;
        os_unfair_lock_unlock(&gLiveStateLock);
        UIView *anchorView = (timeScale && timeScale.window) ? timeScale : timeline;
        if (!anchorView || !anchorView.window) {
            os_unfair_lock_lock(&gCacheLock);
            BOOL shouldLogMiss = (!gSessionCacheBarMissLogged && gFrameCache.count >= 4);
            if (shouldLogMiss) gSessionCacheBarMissLogged = YES;
            os_unfair_lock_unlock(&gCacheLock);
            if (shouldLogMiss) {
                AMEditorPerfTraceEvent(@"cacheBar.miss",
                                       [NSString stringWithFormat:@"ts=%d tl=%d",
                                        timeScale != nil ? 1 : 0, timeline != nil ? 1 : 0]);
            }
            return;
        }

        os_unfair_lock_lock(&gCacheLock);
        double dur = gCachedDurationSec;
        double fps = gCachedFPS;
        NSMutableArray<NSNumber *> *hqKeys = [NSMutableArray arrayWithCapacity:gFrameCache.count];
        NSMutableArray<NSNumber *> *draftKeys = [NSMutableArray arrayWithCapacity:gFrameCache.count];
        for (NSNumber *k in gFrameCache) {
            AMCachedPreviewFrame *entry = gFrameCache[k];
            if (!entry) continue;
            if (!AMEditorPerfNativeFrameLocked(entry)) {
                [draftKeys addObject:k];
            } else {
                [hqKeys addObject:k];
            }
        }
        os_unfair_lock_unlock(&gCacheLock);

        if (dur <= 0.05 && liveItem) {
            double d = CMTimeGetSeconds(liveItem.duration);
            if (!isfinite(d) || d <= 0.05) d = CMTimeGetSeconds(liveItem.asset.duration);
            if ((!isfinite(d) || d <= 0.05) && liveInstr &&
                [liveInstr respondsToSelector:@selector(timeRange)]) {
                CMTimeRange tr = ((CMTimeRange (*)(id, SEL))objc_msgSend)(liveInstr, @selector(timeRange));
                d = CMTimeGetSeconds(CMTimeRangeGetEnd(tr));
            }
            if (isfinite(d) && d > 0.05) {
                dur = d;
                os_unfair_lock_lock(&gCacheLock);
                gCachedDurationSec = d;
                os_unfair_lock_unlock(&gCacheLock);
            }
        }

        uint64_t totalCount = (uint64_t)(hqKeys.count + draftKeys.count);
        uint64_t curMutSeq = atomic_load(&gStatCacheMutationSeq);
        if (curMutSeq == atomic_load(&gStatCacheBarLastMutSeq) && totalCount > 0) return;
        atomic_store(&gStatCacheBarLastMutSeq, curMutSeq);
        atomic_store(&gStatCacheBarLastCount, totalCount);

        UIView *host = anchorView.superview ?: anchorView;
        AMTimelineCacheBarView *bar = objc_getAssociatedObject(host, kAMTimelineCacheBarAssocKey);
        if (!bar && totalCount > 0) {
            bar = [[AMTimelineCacheBarView alloc] initWithFrame:CGRectZero];
            bar.translatesAutoresizingMaskIntoConstraints = NO;
            [host addSubview:bar];
            NSLayoutConstraint *verticalPin = (anchorView == timeScale)
                ? [bar.bottomAnchor constraintEqualToAnchor:anchorView.bottomAnchor]
                : [bar.topAnchor constraintEqualToAnchor:anchorView.topAnchor];
            [NSLayoutConstraint activateConstraints:@[
                verticalPin,
                [bar.leadingAnchor constraintEqualToAnchor:anchorView.leadingAnchor],
                [bar.trailingAnchor constraintEqualToAnchor:anchorView.trailingAnchor],
                [bar.heightAnchor constraintEqualToConstant:3.5],
            ]];
            objc_setAssociatedObject(host, kAMTimelineCacheBarAssocKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!bar) return;
        bar.hidden = (totalCount == 0 || dur <= 0.05);
        bar.layer.zPosition = 999.0;
        bar.durationSeconds = dur;
        bar.fps = fps;
        bar.cachedFrames = hqKeys;
        bar.draftCachedFrames = draftKeys;
        if (host.subviews.lastObject != bar) {
            [host bringSubviewToFront:bar];
        }
        [bar setNeedsDisplay];
        if (totalCount > 0 && !bar.hidden) {
            os_unfair_lock_lock(&gCacheLock);
            BOOL shouldLogAttach = !gSessionCacheBarAttachLogged;
            if (shouldLogAttach) gSessionCacheBarAttachLogged = YES;
            os_unfair_lock_unlock(&gCacheLock);
            if (shouldLogAttach) {
                CGRect bf = bar.frame;
                CGRect af = anchorView.frame;
                AMEditorPerfTraceEvent(@"cacheBar.attach",
                                       [NSString stringWithFormat:@"anchor=%@ host=%@ af=%.0f,%.0f,%.0f,%.0f bf=%.0f,%.0f,%.0f,%.1f clip=%d hq=%lu drf=%lu",
                                        NSStringFromClass(anchorView.class) ?: @"?",
                                        NSStringFromClass(host.class) ?: @"?",
                                        (double)af.origin.x, (double)af.origin.y, (double)af.size.width, (double)af.size.height,
                                        (double)bf.origin.x, (double)bf.origin.y, (double)bf.size.width, (double)bf.size.height,
                                        host.clipsToBounds ? 1 : 0,
                                        (unsigned long)hqKeys.count, (unsigned long)draftKeys.count]);
            }
        }
    });
}

// MARK: - 选中图层时间区间估算（局部脏区失效）

static BOOL AMEditorPerfSelectedLayerTimeRange(double *startSecOut, double *endSecOut) {
    if (!NSThread.isMainThread) return NO;
    os_unfair_lock_lock(&gLiveStateLock);
    UICollectionView *timeline = gActiveTimelineView;
    os_unfair_lock_unlock(&gLiveStateLock);
    os_unfair_lock_lock(&gCacheLock);
    double dur = gCachedDurationSec;
    os_unfair_lock_unlock(&gCacheLock);
    if (!timeline || dur <= 0.1) return NO;

    NSArray<NSIndexPath *> *selected = timeline.indexPathsForSelectedItems;
    if (!selected.count) return NO;
    CGFloat contentW = timeline.contentSize.width;
    CGFloat viewW = CGRectGetWidth(timeline.bounds);
    CGFloat usableW = contentW - viewW;
    if (usableW < 40.0) return NO;

    double minT = dur;
    double maxT = 0.0;
    BOOL found = NO;
    for (NSIndexPath *ip in selected) {
        UICollectionViewLayoutAttributes *attr = [timeline layoutAttributesForItemAtIndexPath:ip];
        if (!attr || CGRectIsEmpty(attr.frame)) continue;
        CGFloat x0 = CGRectGetMinX(attr.frame) - viewW * 0.5;
        CGFloat x1 = CGRectGetMaxX(attr.frame) - viewW * 0.5;
        double t0 = MAX(0.0, MIN(dur, (double)(x0 / usableW) * dur));
        double t1 = MAX(t0, MIN(dur, (double)(x1 / usableW) * dur));
        if (t1 > t0 + 0.01) {
            minT = MIN(minT, t0);
            maxT = MAX(maxT, t1);
            found = YES;
        }
    }
    if (!found) return NO;
    if (startSecOut) *startSecOut = MAX(0.0, minT - 0.15);
    if (endSecOut) *endSecOut = MIN(dur, maxT + 0.15);
    return YES;
}

static void AMEditorPerfCancelPendingBgRebuildResumeLocked(void) {
    gBgPauseCandidateActive = NO;
    gBgRebuildAwaitingSeek = NO;
    gBgRebuildSeekIntercepted = NO;
    gBgRebuildTargetItem = nil;
    gBgRebuildTargetSec = 0.0;
    gBgRebuildSessionID = 0;
    gBgRebuildFgEpoch = 0;
    gBgRebuildHasOriginThread = NO;
    gBgRebuildMatchedAt = 0;
    gBgRebuildSeekRetryCount = 0;
    gBgRebuildStatusWaitCount = 0;
    ++gBgRebuildResumeSeq;
}

static void AMEditorPerfMaybeRefreshPausedFrameOnMain(AVPlayer * _Nullable player,
                                                      AVPlayerItem * _Nullable expectedItem) {
    if (!player || !expectedItem) return;
    if (!atomic_load(&gAppInForeground) || !atomic_load(&gEditorActive) || atomic_load(&gExportActive)) {
        return;
    }
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL safe = (player == gLivePlayer) &&
                (expectedItem == gLivePlayerItem) &&
                (player.currentItem == expectedItem) &&
                !gUserWantsPlaying &&
                !gBgPauseCandidateActive &&
                !gBgRebuildAwaitingSeek &&
                ((CACurrentMediaTime() - gLastReplaceItemAt) >= 0.45);
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!safe || player.rate >= 0.01f) return;

    CMTime cur = player.currentTime;
    double curSec = CMTimeGetSeconds(cur);
    // 绝不在 replaceCurrentItemWithPlayerItem: 临时把 currentTime 归零后，用 0.00 覆盖 SceneComp 的异步 seek！
    if (!CMTIME_IS_VALID(cur) || CMTIME_IS_INDEFINITE(cur)) return;
    if (curSec < 0.05 && gLastKnownPlayheadSec > 0.25 && !atomic_load(&gInteracting)) return;

    atomic_store(&gBypassCacheForNextRefresh, true);
    AMEditorPerfTraceEvent(@"perf.refresh_seek", [NSString stringWithFormat:@"to=%.2f", curSec]);
    if (orig_AVPlayer_seekTol) {
        orig_AVPlayer_seekTol(player, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                             cur, kCMTimeZero, kCMTimeZero);
    } else {
        [player seekToTime:cur toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    }
}

static void AMEditorPerfInvalidateAfterParameterEdit(void) {
    CFTimeInterval now = CACurrentMediaTime();
    gLastExplicitEditAt = now;
    os_unfair_lock_lock(&gLiveStateLock);
    AMEditorPerfCancelPendingBgRebuildResumeLocked();
    os_unfair_lock_unlock(&gLiveStateLock);
    os_unfair_lock_lock(&gCacheLock);
    gSessionEditedSinceBaseline = YES;
    NSString *dirtyFP = gActiveProjectFingerprint;
    NSString *dirtyXML = gActiveProjectXMLPath;
    os_unfair_lock_unlock(&gCacheLock);
    if (dirtyFP.length || dirtyXML.length) {
        AMEditorPerfDiscardAllPersistentSnapshotsForProject(dirtyFP, dirtyXML);
    }
    double s = 0, e = 0;
    if (AMEditorPerfSelectedLayerTimeRange(&s, &e)) {
        gLastScopedExplicitEditAt = now;
        gLastScopedEditStartSec = s;
        gLastScopedEditEndSec = e;
        AMEditorPerfInvalidateTimeRange(s, e);
    } else {
        gLastFullExplicitEditAt = now;
        AMEditorPerfClearCache(YES);
    }
}

static void AMEditorPerfInvalidateFullAfterStructuralEdit(void) {
    CFTimeInterval now = CACurrentMediaTime();
    gLastExplicitEditAt = now;
    gLastFullExplicitEditAt = now;
    os_unfair_lock_lock(&gLiveStateLock);
    AMEditorPerfCancelPendingBgRebuildResumeLocked();
    os_unfair_lock_unlock(&gLiveStateLock);
    os_unfair_lock_lock(&gCacheLock);
    gSessionEditedSinceBaseline = YES;
    NSString *dirtyFP = gActiveProjectFingerprint;
    NSString *dirtyXML = gActiveProjectXMLPath;
    os_unfair_lock_unlock(&gCacheLock);
    if (dirtyFP.length || dirtyXML.length) {
        AMEditorPerfDiscardAllPersistentSnapshotsForProject(dirtyFP, dirtyXML);
    }
    AMEditorPerfClearCache(YES);
}

// MARK: - [GEMINI-AUDIT-02] 同锁准入互斥 + 零在途检查 + 原子倍率写入（彻底消除 TOCTOU）

static BOOL AMEditorPerfDrainPendingScrubIfIdleReturningDispatched(void) {
    AVAsynchronousVideoCompositionRequest *queuedReq = nil;
    id queuedComp = nil;
    SEL queuedSel = NULL;
    os_unfair_lock_lock(&gLiveStateLock);
    if (!gScaleTransitionBarrierActive && gPendingScrubRequest && gLiveRendersInFlightLocked == 0) {
        queuedReq = gPendingScrubRequest;
        queuedComp = gPendingScrubCompositor;
        queuedSel = gPendingScrubSel;
        gPendingScrubRequest = nil;
        gPendingScrubCompositor = nil;
        gPendingScrubSel = NULL;
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (queuedReq && queuedComp && queuedSel) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            hooked_AMCompositor_startRequest(queuedComp, queuedSel, queuedReq);
        });
        return YES;
    }
    return NO;
}

static void AMEditorPerfDrainPendingScrubIfIdle(void) {
    (void)AMEditorPerfDrainPendingScrubIfIdleReturningDispatched();
}

static BOOL AMEditorPerfHasActiveUserGesture(void) {
    if (gAuditActiveGestureOverride) {
        return gAuditActiveGestureOverride();
    }
    if (!NSThread.isMainThread) return NO;
    os_unfair_lock_lock(&gLiveStateLock);
    UICollectionView *timeline = gActiveTimelineView;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (timeline && (timeline.isTracking || timeline.isDragging || timeline.isDecelerating)) {
        return YES;
    }
    return NO;
}

static double AMEditorPerfRecentRenderAverageMSLocked(void) {
    if (gRecentRenderRingCount <= 0) return 0.0;
    double sum = 0.0;
    for (int i = 0; i < gRecentRenderRingCount; i++) {
        sum += gRecentRenderRingMS[i];
    }
    return sum / (double)gRecentRenderRingCount;
}

static BOOL AMEditorPerfIsFullScale(CGFloat scale) {
    return isfinite(scale) && fabs(scale - 1.0) < 0.001;
}

static BOOL AMEditorPerfReleaseBarrierAndDrainQueuedScrubReturningDispatched(void) {
    os_unfair_lock_lock(&gLiveStateLock);
    gScaleTransitionBarrierActive = NO;
    gInternalCompSwap = NO;
    os_unfair_lock_unlock(&gLiveStateLock);
    return AMEditorPerfDrainPendingScrubIfIdleReturningDispatched();
}

static void AMEditorPerfReleaseBarrierAndDrainQueuedScrub(void) {
    (void)AMEditorPerfReleaseBarrierAndDrainQueuedScrubReturningDispatched();
}

static void AMEditorPerfProcessPendingScaleTransitionsOnMain(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfProcessPendingScaleTransitionsOnMain();
        });
        return;
    }

    // 阶段 1：读取切换意图快照（不修改任何共享指令）
    os_unfair_lock_lock(&gLiveStateLock);
    if (gInFlightOrigInstrRenders > 0 || gScaleTransitionBarrierActive) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }
    BOOL wantRestore = gPendingRestoreFull;
    BOOL wantDraft = !wantRestore && gPendingEnterDraft;
    float requestedScale = gPendingTargetScale;
    BOOL requestedForPlayback = gPendingTargetForPlayback;
    AVVideoComposition *snapOrigComp = gOrigVideoComp;
    uint64_t snapBoundSid = gLiveBoundSessionID;
    double recentAvgMS = AMEditorPerfRecentRenderAverageMSLocked();
    int recentCount = gRecentRenderRingCount;
    os_unfair_lock_unlock(&gLiveStateLock);

    if (!wantRestore && !wantDraft) {
        if (!AMEditorPerfDrainPendingScrubIfIdleReturningDispatched()) {
            AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(@"fence_noop");
        }
        return;
    }
    if (snapOrigComp) {
        AMEditorPerfPrewarmInstructionBases(snapOrigComp);
    }

    AVVideoComposition *preparedDraftComp = nil;
    float preparedTargetScale = 1.0f;
    if (wantDraft && snapOrigComp && snapBoundSid != 0) {
        uint64_t mCnt = atomic_load(&gStatMetalRenderCount);
        double avgMS = mCnt ? ((double)atomic_load(&gStatMetalRenderTotalUS) / (double)mCnt / 1000.0) : 30.0;
        double effectiveMS = (recentCount >= 4 && recentAvgMS > 1.0) ? recentAvgMS : avgMS;
        CGSize sz = snapOrigComp.renderSize;
        CGFloat maxEdge = MAX(sz.width, sz.height);
        BOOL eligible = requestedForPlayback
            ? (maxEdge >= 720.0 && requestedScale >= 0.45f && requestedScale < 0.96f)
            : (maxEdge >= 640.0 && !(mCnt >= 4 && effectiveMS < 20.0));
        if (eligible) {
            if (requestedScale >= 0.45f && requestedScale < 0.96f) {
                preparedTargetScale = requestedScale;
            } else {
                preparedTargetScale = (maxEdge >= 900.0) ? kAMDraftRenderScaleHi : kAMDraftRenderScaleMid;
            }
            AVMutableVideoComposition *mc = [snapOrigComp mutableCopy];
            if ([mc isKindOfClass:AVMutableVideoComposition.class]) {
                mc.renderScale = preparedTargetScale;
                AVVideoComposition *immDraft = nil;
                @try {
                    if ([mc respondsToSelector:@selector(copyWithZone:)]) {
                        immDraft = [mc copy];
                    }
                } @catch (__unused NSException *ex) {
                    immDraft = nil;
                }
                if (!immDraft) immDraft = mc;
                AMEditorPerfClaimOwnerSession(mc, snapBoundSid);
                AMEditorPerfClaimOwnerSession(immDraft, snapBoundSid);
                for (id dIns in immDraft.instructions) {
                    AMEditorPerfClaimOwnerSession(dIns, snapBoundSid);
                }
                preparedDraftComp = immDraft;
            }
        }
    }

    // 允许行为测试在此空档强制插入一条新在途渲染请求，验证阶段 2 同锁复核 100% 拦住写入！
    if (gAuditBeforeFenceLockHook) {
        gAuditBeforeFenceLockHook();
    }

    // 阶段 2：在 gLiveStateLock 同一互斥临界区内原子完成「零在途复核 + 倍率写入 + 开启准入门闩」！
    os_unfair_lock_lock(&gLiveStateLock);
    if (gInFlightOrigInstrRenders > 0 || gScaleTransitionBarrierActive) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }

    wantRestore = gPendingRestoreFull;
    BOOL wantRefresh = gPendingRefreshOnRestore;
    wantDraft = !wantRestore && gPendingEnterDraft;
    BOOL forPlaybackNow = gPendingTargetForPlayback;
    AVPlayer *player = gLivePlayer;
    AVPlayerItem *item = gLivePlayerItem;
    AVVideoComposition *origComp = gOrigVideoComp;
    BOOL wasDraft = gDraftModeActive;
    float curFactor = gActiveScaledFactor;
    BOOL wantsPlay = gUserWantsPlaying;

    if (wantRestore) {
        gPendingRestoreFull = NO;
        gPendingRefreshOnRestore = NO;
        gPendingEnterDraft = NO;
        gPendingTargetScale = 0.0f;
        gPendingTargetForPlayback = NO;
        ++gScaleEpoch;
        BOOL canRestore = wasDraft && origComp && item && snapBoundSid == gLiveBoundSessionID;
        if (canRestore) {
            // 与 gInFlightOrigInstrRenders == 0 处于同一把 gLiveStateLock 临界区内原子写回 1.0f，并开启门闩阻断新请求抢跑！
            AMEditorPerfApplyFactorToInstructionsWhileHoldingLiveLock(origComp.instructions, 1.0f);
            gScaleTransitionBarrierActive = YES;
            gInternalCompSwap = YES;
        }
        os_unfair_lock_unlock(&gLiveStateLock);

        BOOL drainedScrub = NO;
        BOOL restored = NO;
        if (canRestore) {
            if (gAuditDuringBarrierHook) {
                gAuditDuringBarrierHook();
            }
            // AVPlayerItem 可以复制合成。只有实际安装的合成恢复了原倍率和尺寸，才退出草稿态。
            AVVideoComposition *installed = nil;
            @try {
                item.videoComposition = origComp;
                installed = item.videoComposition;
            } @catch (__unused NSException *ex) {
                installed = nil;
            }
            BOOL valid = installed && AMEditorPerfIsFullScale(installed.renderScale) &&
                         CGSizeEqualToSize(installed.renderSize, origComp.renderSize);
            os_unfair_lock_lock(&gLiveStateLock);
            if (valid && item == gLivePlayerItem && gLiveBoundSessionID == snapBoundSid &&
                gOrigVideoComp == origComp && AMEditorPerfClaimOwnerSession(installed, snapBoundSid)) {
                restored = YES;
                for (id ins in installed.instructions) {
                    if (!AMEditorPerfClaimOwnerSession(ins, snapBoundSid)) {
                        restored = NO;
                        break;
                    }
                }
                if (restored) {
                    gOrigVideoComp = installed;
                    gOrigInstruction = installed.instructions.firstObject;
                    gDraftModeActive = NO;
                    gActiveScaledFactor = 1.0f;
                    gDraftVideoComp = nil;
                }
            }
            os_unfair_lock_unlock(&gLiveStateLock);
            drainedScrub = AMEditorPerfReleaseBarrierAndDrainQueuedScrubReturningDispatched();
        }
        if (wasDraft) {
            AMEditorPerfTraceEvent(restored ? @"scale.restore" : @"scale.restore_failed",
                                   restored ? @"factor=1.00" : @"reason=unverified_composition");
        }
        // 仅当确实从降清态切回原画且当前 item 未被 replaceCurrentItem 替换时，才刷新暂停定格帧！
        if (wantRefresh && restored) {
            AMEditorPerfMaybeRefreshPausedFrameOnMain(player, item);
        }
        if (!drainedScrub) {
            os_unfair_lock_lock(&gLiveStateLock);
            AMPreRenderWakeTicket preWake = AMEditorPerfConsumeWaitingPreRenderWakeLocked(atomic_load(&gAppForegroundEpoch));
            os_unfair_lock_unlock(&gLiveStateLock);
            if (preWake.shouldWake) {
                AMEditorPerfDispatchPreRenderWakeTicket(preWake, 0.06, @"fence_restore");
            }
        }
        return;
    }

    if (!wantDraft) {
        AMPreRenderWakeTicket preWake = AMEditorPerfConsumeWaitingPreRenderWakeLocked(atomic_load(&gAppForegroundEpoch));
        os_unfair_lock_unlock(&gLiveStateLock);
        BOOL drainedScrub = AMEditorPerfDrainPendingScrubIfIdleReturningDispatched();
        if (!drainedScrub && preWake.shouldWake) {
            AMEditorPerfDispatchPreRenderWakeTicket(preWake, 0.05, @"fence_idle");
        }
        return;
    }

    gPendingEnterDraft = NO;
    gPendingTargetScale = 0.0f;
    gPendingTargetForPlayback = NO;
    BOOL sameScaleAlready = wasDraft && (fabsf(curFactor - preparedTargetScale) < 0.03f);
    BOOL rateMismatch = forPlaybackNow ? (!wantsPlay) : (player.rate > 0.01f);
    if (sameScaleAlready || !preparedDraftComp || origComp != snapOrigComp || gLiveBoundSessionID != snapBoundSid ||
        !player || !item || !origComp || rateMismatch ||
        !atomic_load(&gEditorActive) || atomic_load(&gExportActive) || !atomic_load(&gAppInForeground)) {
        AMPreRenderWakeTicket preWake = AMEditorPerfConsumeWaitingPreRenderWakeLocked(atomic_load(&gAppForegroundEpoch));
        os_unfair_lock_unlock(&gLiveStateLock);
        BOOL drainedScrub = AMEditorPerfDrainPendingScrubIfIdleReturningDispatched();
        if (!drainedScrub && preWake.shouldWake) {
            AMEditorPerfDispatchPreRenderWakeTicket(preWake, 0.05, @"fence_skip");
        }
        return;
    }

    // 与 gInFlightOrigInstrRenders == 0 处于同一把 gLiveStateLock 临界区内原子写入预览倍率并开启门闩！
    AMEditorPerfApplyFactorToInstructionsWhileHoldingLiveLock(preparedDraftComp.instructions, preparedTargetScale);
    ++gScaleEpoch;
    gDraftVideoComp = preparedDraftComp;
    gDraftModeActive = YES;
    gActiveScaledFactor = preparedTargetScale;
    gScaleTransitionBarrierActive = YES;
    gInternalCompSwap = YES;
    os_unfair_lock_unlock(&gLiveStateLock);

    if (gAuditDuringBarrierHook) {
        gAuditDuringBarrierHook();
    }

    @try {
        item.videoComposition = preparedDraftComp;
        AVVideoComposition *installedDraft = item.videoComposition ?: preparedDraftComp;
        // 原合成是弱引用，临时合成在被替换前负责保活，避免拖动期间原合成提前销毁。
        if (installedDraft != origComp) {
            objc_setAssociatedObject(installedDraft, kAMDraftSourceCompKey, origComp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (installedDraft && installedDraft != preparedDraftComp) {
            os_unfair_lock_lock(&gLiveStateLock);
            if (gDraftVideoComp == preparedDraftComp && gLiveBoundSessionID == snapBoundSid) {
                AMEditorPerfClaimOwnerSession(installedDraft, snapBoundSid);
                for (id dIns in installedDraft.instructions) {
                    AMEditorPerfClaimOwnerSession(dIns, snapBoundSid);
                }
                gDraftVideoComp = installedDraft;
            }
            os_unfair_lock_unlock(&gLiveStateLock);
        }
        atomic_fetch_add(&gStatDraftApplied, 1);
        AMEditorPerfTraceEvent(forPlaybackNow ? @"scale.play_adapt" : @"scale.scrub_draft",
                               [NSString stringWithFormat:@"factor=%.2f", preparedTargetScale]);
    } @catch (__unused NSException *ex) {
        os_unfair_lock_lock(&gLiveStateLock);
        if (gInFlightOrigInstrRenders == 0 && origComp) {
            AMEditorPerfApplyFactorToInstructionsWhileHoldingLiveLock(origComp.instructions, 1.0f);
        }
        gDraftModeActive = NO;
        gActiveScaledFactor = 1.0f;
        gDraftVideoComp = nil;
        ++gScaleEpoch;
        os_unfair_lock_unlock(&gLiveStateLock);
    } @finally {
        BOOL drainedScrub = AMEditorPerfReleaseBarrierAndDrainQueuedScrubReturningDispatched();
        if (!drainedScrub) {
            os_unfair_lock_lock(&gLiveStateLock);
            AMPreRenderWakeTicket preWake = AMEditorPerfConsumeWaitingPreRenderWakeLocked(atomic_load(&gAppForegroundEpoch));
            os_unfair_lock_unlock(&gLiveStateLock);
            if (preWake.shouldWake) {
                AMEditorPerfDispatchPreRenderWakeTicket(preWake, 0.05, @"fence_release");
            }
        }
    }
}

#if defined(AM_EDITOR_PERF_TEST_DRAFT)
// 只供行为测试显式构造旧草稿，验证在途请求和原合成恢复的互斥。
static void AMEditorPerfRequestScale(float targetScale, BOOL forPlayback) {
    if (atomic_load(&gFrameAuditEnabled) && atomic_load(&gFrameAuditBypassDraft)) {
        return;
    }
    if (!forPlayback) {
        AMEditorPerfCancelPreRender();
    }
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL alreadyAtScale = gDraftModeActive &&
        (targetScale <= 0.01f || fabsf(gActiveScaledFactor - targetScale) < 0.03f);
    if (!alreadyAtScale) {
        gPendingEnterDraft = YES;
        gPendingTargetScale = targetScale;
        gPendingTargetForPlayback = forPlayback;
        gPendingRestoreFull = NO;
        if (gInFlightOrigInstrRenders > 0) {
            // 推进 epoch 使正在跑的旧帧完成后触发栅栏检查
            ++gScaleEpoch;
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfProcessPendingScaleTransitionsOnMain();
}

#endif

static void AMEditorPerfPrepareFullResolutionScrub(void) {
    // 不交换 AVPlayerItem 的合成，也不改写共享指令。高频拖动仍由请求准入处合并。
    AMEditorPerfCancelPreRender();
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL needsRestore = gDraftModeActive || gPendingEnterDraft || gPendingRestoreFull;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (needsRestore) AMEditorPerfRequestRestoreFullResolution(NO);
}

static void AMEditorPerfRequestRestoreFullResolution(BOOL triggerRefresh) {
    os_unfair_lock_lock(&gLiveStateLock);
    gPendingEnterDraft = NO;
    gPendingTargetScale = 0.0f;
    gPendingTargetForPlayback = NO;
    if (gDraftModeActive || gPendingRestoreFull) {
        gPendingRestoreFull = YES;
        if (triggerRefresh) gPendingRefreshOnRestore = YES;
        ++gScaleEpoch;
    } else if (triggerRefresh) {
        AVPlayer *snapPlayer = gLivePlayer;
        AVPlayerItem *snapItem = gLivePlayerItem;
        os_unfair_lock_unlock(&gLiveStateLock);
        __weak AVPlayer *weakP = snapPlayer;
        __weak AVPlayerItem *weakIt = snapItem;
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfMaybeRefreshPausedFrameOnMain(weakP, weakIt);
        });
        return;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfProcessPendingScaleTransitionsOnMain();
}

// [GEMINI-AUDIT-08] 严格拆分「真实手势结束清理交互态」与「暂停态恢复原画/空闲预渲染」：
// 拖动结束后 150ms 内立即开播，绝不因 gUserWantsPlaying 提前 return 而遗留 gInteracting/gTimelineFastScrolling；
// 若真实手势仍未结束，则正确让路并延后检查。
static void AMEditorPerfScheduleDraftRestore(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfScheduleDraftRestore();
        });
        return;
    }
    os_unfair_lock_lock(&gLiveStateLock);
    uint64_t seq = ++gDraftRestoreSeq;
    os_unfair_lock_unlock(&gLiveStateLock);
    uint64_t fgEpoch = atomic_load(&gAppForegroundEpoch);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (!atomic_load(&gAppInForeground) || atomic_load(&gAppForegroundEpoch) != fgEpoch) return;
        os_unfair_lock_lock(&gLiveStateLock);
        BOOL seqMatches = (seq == gDraftRestoreSeq);
        BOOL wantsPlaying = gUserWantsPlaying;
        UIView *tsView = gActiveTimeScaleView;
        BOOL needTSRedraw = gTimeScaleRedrawPending;
        os_unfair_lock_unlock(&gLiveStateLock);
        if (!seqMatches) return;

        // 真实手势仍在拖动/减速中：正确让路，保持交互标记并继续等待手势真正结束。
        if (AMEditorPerfHasActiveUserGesture()) {
            AMEditorPerfScheduleDraftRestore();
            return;
        }

        // 无论是否已经开始播放，真实手势既已结束就必须立刻清零交互标记并释放可能滞留的单槽请求！
        atomic_store(&gInteracting, false);
        atomic_store(&gTimelineFastScrolling, false);
        AMEditorPerfDrainPendingScrubIfIdle();

        // 若已开始播放，不打断播放流（不切回暂停刷新、不启动空闲预渲染、不冲刷播放期延迟加载）
        if (wantsPlaying) {
            return;
        }

        AMEditorPerfFlushDeferredDurationLoads(@"drag_end");

        os_unfair_lock_lock(&gLiveStateLock);
        gTimeScaleRedrawPending = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
        if (needTSRedraw && tsView) {
            if (orig_TimeScale_setNeedsDisplay) {
                orig_TimeScale_setNeedsDisplay(tsView, @selector(setNeedsDisplay));
            } else {
                [tsView setNeedsDisplay];
            }
        }
        AMEditorPerfRequestRestoreFullResolution(YES);
        AMEditorPerfSchedulePreRenderAfterIdle(0.22);
    });
}

// MARK: - AE 风格播放头附近后台分段预渲染（[GEMINI-AUDIT-04] 严格受前台纪元与取消令牌保护）

static void AMEditorPerfClearWaitingPreRenderLocked(void) {
    gPreRenderWaitingForIdle = NO;
    atomic_store(&gPreRenderWaitingForIdleFast, false);
    gPreRenderWaitSessionID = 0;
    gPreRenderWaitFgEpoch = 0;
    gPreRenderWaitScheduleSeq = 0;
    gPreRenderWaitRetryCount = 0;
}

static AMPreRenderWakeTicket AMEditorPerfConsumeWaitingPreRenderWakeLocked(uint64_t curFgEpoch) {
    AMPreRenderWakeTicket ticket = {NO, 0, 0, 0};
    if (!gPreRenderWaitingForIdle) {
        atomic_store(&gPreRenderWaitingForIdleFast, false);
        return ticket;
    }

    BOOL invalid = !atomic_load(&gAppInForeground) ||
                   (curFgEpoch != gPreRenderWaitFgEpoch) ||
                   !atomic_load(&gEditorActive) ||
                   atomic_load(&gExportActive) ||
                   atomic_load(&gInteracting) ||
                   atomic_load(&gEditingParameter) ||
                   gUserWantsPlaying ||
                   atomic_load(&gUserWantsPlayingFast) ||
                   gBgPauseCandidateActive ||
                   gBgRebuildAwaitingSeek ||
                   (gActiveProjectSessionID == 0) ||
                   (gLiveBoundSessionID != gActiveProjectSessionID) ||
                   (gPreRenderWaitSessionID != gLiveBoundSessionID) ||
                   (gPreRenderWaitScheduleSeq != gPreRenderScheduleSeq) ||
                   (gActivePreRenderGen != nil) ||
                   (gLivePlayer == nil) ||
                   (gLivePlayerItem == nil) ||
                   (gOrigVideoComp == nil);
    if (invalid) {
        AMEditorPerfClearWaitingPreRenderLocked();
        return ticket;
    }

    BOOL stillBusy = (gLiveRendersInFlightLocked > 0) ||
                     (gInFlightOrigInstrRenders > 0) ||
                     (gPendingScrubRequest != nil) ||
                     gScaleTransitionBarrierActive ||
                     gDraftModeActive ||
                     gPendingEnterDraft ||
                     gPendingRestoreFull;
    if (stillBusy) {
        return ticket;
    }

    ticket.shouldWake = YES;
    ticket.sessionID = gPreRenderWaitSessionID;
    ticket.fgEpoch = gPreRenderWaitFgEpoch;
    ticket.scheduleSeq = gPreRenderWaitScheduleSeq;
    // 一次性消费等待标志（保留 gPreRenderWaitRetryCount 受控上限，防止刷新帧产生无界重挂）
    gPreRenderWaitingForIdle = NO;
    atomic_store(&gPreRenderWaitingForIdleFast, false);
    gPreRenderWaitSessionID = 0;
    gPreRenderWaitFgEpoch = 0;
    gPreRenderWaitScheduleSeq = 0;
    return ticket;
}

static void AMEditorPerfDispatchPreRenderWakeTicket(AMPreRenderWakeTicket ticket, double delaySec, NSString *sourceTag) {
    if (!ticket.shouldWake) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&gAppInForeground) ||
            atomic_load(&gAppForegroundEpoch) != ticket.fgEpoch ||
            !atomic_load(&gEditorActive) ||
            atomic_load(&gExportActive) ||
            atomic_load(&gInteracting) ||
            atomic_load(&gEditingParameter) ||
            atomic_load(&gUserWantsPlayingFast) ||
            AMEditorPerfHasActiveUserGesture()) {
            return;
        }
        os_unfair_lock_lock(&gLiveStateLock);
        BOOL stillValid = (gActiveProjectSessionID == ticket.sessionID) &&
                          (gLiveBoundSessionID == ticket.sessionID) &&
                          (gPreRenderScheduleSeq == ticket.scheduleSeq) &&
                          !gUserWantsPlaying &&
                          !gBgPauseCandidateActive &&
                          !gBgRebuildAwaitingSeek &&
                          (gActivePreRenderGen == nil) &&
                          (gLivePlayer != nil) &&
                          (gLivePlayer.rate <= 0.01f);
        os_unfair_lock_unlock(&gLiveStateLock);
        if (!stillValid) return;

        AMEditorPerfTraceEvent(@"pre.wake", [NSString stringWithFormat:@"src=%@", sourceTag ?: @"?"]);
        AMEditorPerfSchedulePreRenderAfterIdleInternal(delaySec, YES);
    });
}

// 供不经过 AMEditorPerfCleanupRequest 的终结路径（单槽重放缓存命中 / 取消 / 失效）在热路径零锁开销下受控消费空闲等待意图
static void AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(NSString *sourceTag) {
    if (!atomic_load(&gPreRenderWaitingForIdleFast)) return;
    os_unfair_lock_lock(&gLiveStateLock);
    AMPreRenderWakeTicket preWake = AMEditorPerfConsumeWaitingPreRenderWakeLocked(atomic_load(&gAppForegroundEpoch));
    os_unfair_lock_unlock(&gLiveStateLock);
    if (preWake.shouldWake) {
        AMEditorPerfDispatchPreRenderWakeTicket(preWake, 0.05, sourceTag);
    }
}

static void AMEditorPerfCancelPreRender(void) {
    os_unfair_lock_lock(&gCacheLock);
    uint64_t nt = ++gPreRenderCancelTokenLocked;
    atomic_store(&gPreRenderCancelTokenFast, nt);
    os_unfair_lock_unlock(&gCacheLock);

    os_unfair_lock_lock(&gLiveStateLock);
    AVAssetImageGenerator *gen = gActivePreRenderGen;
    gActivePreRenderGen = nil;
    gPreRenderVideoComp = nil;
    gActivePreRenderRunToken = 0;
    AMEditorPerfClearWaitingPreRenderLocked();
    ++gPreRenderScheduleSeq;
    os_unfair_lock_unlock(&gLiveStateLock);

    if (gen) {
        [gen cancelAllCGImageGeneration];
    }
}

static void AMEditorPerfSchedulePreRenderAfterIdle(double delaySec) {
    AMEditorPerfSchedulePreRenderAfterIdleInternal(delaySec, NO);
}

static void AMEditorPerfSchedulePreRenderAfterIdleInternal(double delaySec, BOOL fromIdleWake) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfSchedulePreRenderAfterIdleInternal(delaySec, fromIdleWake);
        });
        return;
    }
    if (!atomic_load(&gAppInForeground) || !atomic_load(&gEditorActive) || atomic_load(&gExportActive)) {
        return;
    }
    if (atomic_load(&gFrameAuditEnabled) && atomic_load(&gFrameAuditBypassPreRender)) {
        return;
    }

    os_unfair_lock_lock(&gLiveStateLock);
    if (!fromIdleWake) {
        AMEditorPerfClearWaitingPreRenderLocked();
        gPreRenderLiveYieldRetryCount = 0;
    } else {
        gPreRenderWaitingForIdle = NO;
        atomic_store(&gPreRenderWaitingForIdleFast, false);
        gPreRenderWaitSessionID = 0;
        gPreRenderWaitFgEpoch = 0;
        gPreRenderWaitScheduleSeq = 0;
    }
    uint64_t schedSeq = ++gPreRenderScheduleSeq;
    os_unfair_lock_unlock(&gLiveStateLock);
    uint64_t schedFgEpoch = atomic_load(&gAppForegroundEpoch);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // [GEMINI-AUDIT-04] 退后台或经历过前后台切换后，旧 dispatch_after 闭包 100% 立即作废！
        if (!atomic_load(&gAppInForeground) ||
            atomic_load(&gAppForegroundEpoch) != schedFgEpoch ||
            !atomic_load(&gEditorActive) ||
            atomic_load(&gExportActive) ||
            atomic_load(&gInteracting) ||
            atomic_load(&gEditingParameter) ||
            atomic_load(&gUserWantsPlayingFast) ||
            AMEditorPerfHasActiveUserGesture()) {
            return;
        }
        if (atomic_load(&gDiskRestoreInFlight)) {
            atomic_store(&gPreRenderDeferredForDiskRestore, true);
            if (!atomic_load(&gDiskRestoreInFlight)) {
                if (atomic_exchange(&gPreRenderDeferredForDiskRestore, false)) {
                    AMEditorPerfSchedulePreRenderAfterIdle(0.45);
                }
                return;
            }
            if (!atomic_exchange(&gPreRenderDiskRestoreWaitLogged, true)) {
                AMEditorPerfTraceEvent(@"pre.wait", @"reason=disk_restore");
            }
            return;
        }
        CFTimeInterval quietFor = CACurrentMediaTime() - gLastInteractionAt;
        if (quietFor < 0.18) {
            os_unfair_lock_lock(&gLiveStateLock);
            BOOL latest = (schedSeq == gPreRenderScheduleSeq);
            os_unfair_lock_unlock(&gLiveStateLock);
            if (latest) AMEditorPerfSchedulePreRenderAfterIdleInternal(0.20 - quietFor, fromIdleWake);
            return;
        }

        os_unfair_lock_lock(&gLiveStateLock);
        if (schedSeq != gPreRenderScheduleSeq ||
            gLiveBoundSessionID == 0 ||
            gLiveBoundSessionID != gActiveProjectSessionID ||
            gUserWantsPlaying ||
            gBgPauseCandidateActive ||
            gBgRebuildAwaitingSeek ||
            gActivePreRenderGen != nil) {
            os_unfair_lock_unlock(&gLiveStateLock);
            return;
        }
        uint64_t boundSid = gLiveBoundSessionID;
        AVPlayer *player = gLivePlayer;
        AVPlayerItem *item = gLivePlayerItem;
        AVVideoComposition *origComp = gOrigVideoComp;
        BOOL isDraftOrFence = gDraftModeActive || gPendingEnterDraft || gPendingRestoreFull || gScaleTransitionBarrierActive;
        int32_t liveInF = gLiveRendersInFlightLocked;
        int32_t origInF = gInFlightOrigInstrRenders;
        int32_t inFlight = origInF + liveInF;
        BOOL hasPendingScrub = (gPendingScrubRequest != nil);

        if (!player || !item || !origComp || player.rate > 0.01f || atomic_load(&gUserWantsPlayingFast)) {
            os_unfair_lock_unlock(&gLiveStateLock);
            return;
        }
        if (isDraftOrFence || inFlight > 0 || hasPendingScrub) {
            // [P2 修复] idle deadline 到达时仍有最后实时帧在途或倍率栅栏未释放：
            // 同一把 gLiveStateLock 内登记与会话+前台纪元绑定的「等待空闲」一次性唤醒意图（有界 <= 3 次，零 busy loop），
            // 待最后在途帧完成（CleanupRequest）或倍率栅栏释放时受控唤醒一次！
            BOOL registeredWait = NO;
            int waitRetry = gPreRenderWaitRetryCount;
            if (gPreRenderWaitRetryCount < kAMPreRenderMaxWaitRetries &&
                atomic_load(&gAppInForeground) &&
                atomic_load(&gAppForegroundEpoch) == schedFgEpoch &&
                atomic_load(&gEditorActive) &&
                !atomic_load(&gExportActive) &&
                !atomic_load(&gInteracting) &&
                !atomic_load(&gEditingParameter)) {
                gPreRenderWaitingForIdle = YES;
                atomic_store(&gPreRenderWaitingForIdleFast, true);
                gPreRenderWaitSessionID = boundSid;
                gPreRenderWaitFgEpoch = schedFgEpoch;
                gPreRenderWaitScheduleSeq = schedSeq;
                gPreRenderWaitRetryCount++;
                waitRetry = gPreRenderWaitRetryCount;
                registeredWait = YES;
            }
            os_unfair_lock_unlock(&gLiveStateLock);
            if (registeredWait) {
                AMEditorPerfTraceEvent(@"pre.wait",
                                       [NSString stringWithFormat:@"inF=%d/%d drf=%d pScrub=%d r=%d",
                                        liveInF, origInF, isDraftOrFence ? 1 : 0, hasPendingScrub ? 1 : 0, waitRetry]);
            }
            return;
        }
        AMEditorPerfClearWaitingPreRenderLocked();
        os_unfair_lock_unlock(&gLiveStateLock);

        NSProcessInfoThermalState thermalAtStart = AMEditorPerfCurrentThermalState();
        BOOL criticalThermal = (thermalAtStart >= NSProcessInfoThermalStateCritical);
        uint64_t memCeil = criticalThermal
            ? (kAMPreRenderMemCeil - 80ULL * 1024ULL * 1024ULL) : kAMPreRenderMemCeil;
        if (AMEditorPerfMemoryFootprintBytes() > memCeil) return;

        if (AMEditorPerfIsStartupPlaceholderSession()) return;
        AVAsset *asset = item.asset;
        if (!asset) return;
        double durationSec = CMTimeGetSeconds(item.duration);
        if (!isfinite(durationSec) || durationSec <= 0.1) {
            durationSec = CMTimeGetSeconds(asset.duration);
        }
        if (!isfinite(durationSec) || durationSec <= 0.1) return;

        CMTime fd = origComp.frameDuration;
        double fps = (CMTIME_IS_VALID(fd) && fd.value > 0 && fd.timescale > 0)
            ? ((double)fd.timescale / (double)fd.value) : 30.0;
        if (!isfinite(fps) || fps < 10.0 || fps > 120.0) fps = 30.0;

        double curSec = CMTimeGetSeconds(player.currentTime);
        if (!isfinite(curSec) || curSec < 0.0) curSec = gLastKnownPlayheadSec;
        curSec = MAX(0.0, MIN(durationSec, curSec));
        gLastKnownPlayheadSec = curSec;

        os_unfair_lock_lock(&gCacheLock);
        if (gProjectSessionID != boundSid) {
            os_unfair_lock_unlock(&gCacheLock);
            return;
        }
        uint64_t sessionID = gProjectSessionID;
        uint64_t gen = gCacheGenerationLocked;
        uint64_t token = ++gPreRenderCancelTokenLocked;
        atomic_store(&gPreRenderCancelTokenFast, token);
        if (durationSec > 0.05) gCachedDurationSec = durationSec;
        gCachedFPS = fps;
        os_unfair_lock_unlock(&gCacheLock);

        int64_t curFrame = AMEditorPerfWarmStartFrame(curSec, fps, durationSec);
        int64_t maxFrame = (int64_t)ceil(durationSec * fps - 1e-7) - 1;
        // Warm one dense interval. Filling distant anchors before nearby holes
        // forces expensive frames out just before playback reaches them.
        int64_t span = criticalThermal ? MIN(45LL, AMEditorPerfPlayWindowFrames(fps))
                                       : MIN(360LL, (int64_t)ceil(fps * 12.0));
        int64_t endFrame = MIN(maxFrame + 1, curFrame + span);
        if (endFrame <= curFrame) return;
        int64_t ready = AMEditorPerfContiguousNativeCount(sessionID, curFrame, endFrame - curFrame);
        if (ready >= endFrame - curFrame) return;
        // Construct the range without walking the cache on the main queue for every frame.
        // The worker rechecks each target against the current generation before rendering.
        NSRange targets = NSMakeRange((NSUInteger)(curFrame + ready),
                                     (NSUInteger)(endFrame - curFrame - ready));

        AVMutableVideoComposition *preComp = [origComp mutableCopy];
        if (![preComp isKindOfClass:AVMutableVideoComposition.class]) return;
        preComp.renderScale = 1.0f;
        // 关键修复：AVAssetImageGenerator.videoComposition 是 @property (copy)！
        // 若直接传 AVMutableVideoComposition，[preComp copy] 会分配全新不可变实例并丢弃关联对象 kAMObjectOwnerSessionAssocKey，
        // 导致 100% 后台预渲染帧被 compOwnedByCurrent 拒绝入库！
        // 先显式 copy 固化为不可变 AVVideoComposition 并登记归属，赋值后再读回实际安装的实例做二次归属登记！
        AVVideoComposition *immPreComp = nil;
        @try {
            if ([preComp respondsToSelector:@selector(copyWithZone:)]) {
                immPreComp = [preComp copy];
            }
        } @catch (__unused NSException *ex) {
            immPreComp = nil;
        }
        if (!immPreComp) immPreComp = preComp;
        AMEditorPerfClaimOwnerSession(preComp, sessionID);
        AMEditorPerfClaimOwnerSession(immPreComp, sessionID);
        for (id pIns in immPreComp.instructions) {
            AMEditorPerfClaimOwnerSession(pIns, sessionID);
        }

        AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
        @try {
            generator.videoComposition = immPreComp;
        } @catch (__unused NSException *ex) {
            return;
        }
        AVVideoComposition *installedPreComp = generator.videoComposition ?: immPreComp;
        AMEditorPerfClaimOwnerSession(installedPreComp, sessionID);
        for (id pIns in installedPreComp.instructions) {
            AMEditorPerfClaimOwnerSession(pIns, sessionID);
        }
        generator.appliesPreferredTrackTransform = YES;
        // v18: 禁用 AVAssetImageGenerator 内部 maximumSize 缩放，令其严格以原生 1.0 renderSize 出图，
        // 原始像素无损压缩，压力大时只缩短缓存区间。
        generator.maximumSize = CGSizeZero;
        generator.requestedTimeToleranceBefore = kCMTimeZero;
        generator.requestedTimeToleranceAfter = kCMTimeZero;

        os_unfair_lock_lock(&gLiveStateLock);
        BOOL stillCommitSafe = (schedSeq == gPreRenderScheduleSeq) &&
                               (gActiveProjectSessionID == sessionID) &&
                               (gLiveBoundSessionID == sessionID) &&
                               !gUserWantsPlaying &&
                               !gBgPauseCandidateActive &&
                               !gBgRebuildAwaitingSeek &&
                               !gDraftModeActive &&
                               !gPendingEnterDraft &&
                               !gPendingRestoreFull &&
                               !gScaleTransitionBarrierActive &&
                               (gLiveRendersInFlightLocked == 0) &&
                               (gInFlightOrigInstrRenders == 0) &&
                               (gActivePreRenderGen == nil) &&
                               !atomic_load(&gDiskRestoreInFlight) &&
                               atomic_load(&gAppInForeground) &&
                               (atomic_load(&gAppForegroundEpoch) == schedFgEpoch) &&
                               atomic_load(&gEditorActive) &&
                               !atomic_load(&gExportActive) &&
                               !atomic_load(&gInteracting) &&
                               !atomic_load(&gEditingParameter);
        if (!stillCommitSafe) {
            BOOL blockedByRestore = atomic_load(&gDiskRestoreInFlight);
            os_unfair_lock_unlock(&gLiveStateLock);
            if (blockedByRestore) {
                atomic_store(&gPreRenderDeferredForDiskRestore, true);
                if (!atomic_load(&gDiskRestoreInFlight) &&
                    atomic_exchange(&gPreRenderDeferredForDiskRestore, false)) {
                    AMEditorPerfSchedulePreRenderAfterIdle(0.45);
                }
            }
            return;
        }
        // 防御性确保共享指令处于 1.0f 原画倍率（此时持有 gLiveStateLock 且 gInFlightOrigInstrRenders == 0）
        AMEditorPerfApplyFactorToInstructionsWhileHoldingLiveLock(origComp.instructions, 1.0f);
        gActivePreRenderGen = generator;
        gPreRenderVideoComp = installedPreComp;
        gActivePreRenderRunToken = token;
        gActivePreRenderRunGen = gen;
        gActivePreRenderRunFgEpoch = schedFgEpoch;
        os_unfair_lock_unlock(&gLiveStateLock);

        uint64_t storedBefore = atomic_load(&gStatPreRenderStored);
        AMEditorPerfTraceEvent(@"pre.start",
                               [NSString stringWithFormat:@"targets=%lu startF=%lld th=%ld ready=%lld",
                                (unsigned long)targets.length, (long long)curFrame, (long)thermalAtStart,
                                (long long)ready]);

        dispatch_async(gPreRenderQueue, ^{
            @autoreleasepool {
                NSUInteger doneCount = 0;
                NSString *stopReason = @"completed";
                for (int64_t f = (int64_t)targets.location; f < endFrame; f++) @autoreleasepool {
                    if (!atomic_load(&gAppInForeground)) { stopReason = @"bg"; break; }
                    if (atomic_load(&gAppForegroundEpoch) != schedFgEpoch) { stopReason = @"fg_epoch"; break; }
                    if (atomic_load(&gPreRenderCancelTokenFast) != token) { stopReason = @"cancel"; break; }
                    if (atomic_load(&gCacheGenerationFast) != gen) { stopReason = @"gen"; break; }
                    if (!atomic_load(&gEditorActive)) { stopReason = @"inactive"; break; }
                    if (atomic_load(&gInteracting)) { stopReason = @"inter"; break; }
                    if (atomic_load(&gUserWantsPlayingFast)) { stopReason = @"play"; break; }
                    if (atomic_load(&gEditingParameter)) { stopReason = @"edit"; break; }
                    if (atomic_load(&gExportActive)) { stopReason = @"export"; break; }
                    if (atomic_load(&gDiskRestoreInFlight)) {
                        atomic_store(&gPreRenderDeferredForDiskRestore, true);
                        stopReason = @"disk_restore";
                        break;
                    }
                    if (atomic_load(&gActiveLiveRenders) > 0) { stopReason = @"live"; break; }
                    NSProcessInfoThermalState loopThermal = AMEditorPerfCurrentThermalState();
                    uint64_t loopMemCeil = (loopThermal >= NSProcessInfoThermalStateCritical)
                        ? (kAMPreRenderMemCeil - 80ULL * 1024ULL * 1024ULL) : kAMPreRenderMemCeil;
                    if (AMEditorPerfMemoryFootprintBytes() > loopMemCeil) {
                        stopReason = @"mem";
                        break;
                    }
                    if (loopThermal >= NSProcessInfoThermalStateCritical && doneCount >= 45) {
                        stopReason = @"thermal";
                        break;
                    }
                    if (atomic_load(&gPreRenderCapacityToken) == token) { stopReason = @"capacity"; break; }
                    if (AMEditorPerfHasExactHighQualityFrame(sessionID, f)) continue;
                    // Backpressure belongs on the idle queue, never on the player.
                    // Do not queue more full-size readbacks than the encoder can drain.
                    for (int i = 0; atomic_load(&gPendingEncodes) >= 2 && i < 32; i++) {
                        if (atomic_load(&gPreRenderCancelTokenFast) != token ||
                            atomic_load(&gUserWantsPlayingFast)) break;
                        usleep(1000);
                    }
                    if (atomic_load(&gPreRenderCancelTokenFast) != token ||
                        atomic_load(&gUserWantsPlayingFast)) { stopReason = @"cancel"; break; }
                    if (atomic_load(&gPendingEncodes) >= 2) { stopReason = @"live"; break; }
                    uint64_t loopBudget = AMEditorPerfCurrentCacheBudgetBytes();
                    uint64_t preStopCap = (loopBudget * 88ULL) / 100ULL;
                    uint64_t forwardWindowBytes = 0;
                    os_unfair_lock_lock(&gCacheLock);
                    if (gProjectSessionID == sessionID && gCacheGenerationLocked == gen) {
                        for (int64_t idx = curFrame; idx < f; idx++) {
                            AMCachedPreviewFrame *cf = gFrameCache[@(idx)];
                            if (AMEditorPerfNativeFrameLocked(cf)) forwardWindowBytes += cf.payload.length;
                        }
                    }
                    os_unfair_lock_unlock(&gCacheLock);
                    if (forwardWindowBytes >= preStopCap) {
                        stopReason = @"budget";
                        break;
                    }
                    if (AMEditorPerfHasExactHighQualityFrame(sessionID, f)) continue;

                    CMTime reqTime = (CMTIME_IS_NUMERIC(fd) && fd.value > 0 && fd.timescale > 0 &&
                                      fabs((double)fd.timescale / fd.value - fps) < 0.0001 && f <= INT32_MAX)
                        ? CMTimeMultiply(fd, (int32_t)f) : CMTimeMakeWithSeconds((double)f / fps, 60000);
                    NSError *err = nil;
                    CGImageRef img = NULL;
                    @try {
                        atomic_store(&gPreRenderFrameInFlight, true);
                        img = [generator copyCGImageAtTime:reqTime actualTime:NULL error:&err];
                    } @catch (__unused NSException *ex) {
                        img = NULL;
                    } @finally {
                        atomic_store(&gPreRenderFrameInFlight, false);
                    }
                    if (img) {
                        CGImageRelease(img);
                        atomic_fetch_add(&gStatPreRendered, 1);
                        doneCount++;
                    }
                    if (atomic_load(&gPreRenderCancelTokenFast) != token) {
                        stopReason = @"post_cancel";
                        break;
                    }
                    if (!atomic_load(&gAppInForeground)) {
                        stopReason = @"post_bg";
                        break;
                    }

                    NSProcessInfoThermalState thermal = AMEditorPerfCurrentThermalState();
                    useconds_t paceUS = (thermal >= NSProcessInfoThermalStateCritical) ? 45000 :
                                        (thermal >= NSProcessInfoThermalStateSerious) ? 12000 :
                                        (thermal >= NSProcessInfoThermalStateFair) ? 3000 : 800;
                    usleep(paceUS);
                }

                // Let the tail blit and its asynchronous encode settle on idle only.
                // An interaction cancels this wait without holding a lock or the player.
                for (int i = 0; i < 45 && atomic_load(&gPendingEncodes) > 0; i++) {
                    if (atomic_load(&gPreRenderCancelTokenFast) != token ||
                        atomic_load(&gUserWantsPlayingFast) || atomic_load(&gInteracting) ||
                        !atomic_load(&gAppInForeground)) break;
                    usleep(1000);
                }
                BOOL shouldRescheduleAfterLiveYield = NO;
                os_unfair_lock_lock(&gLiveStateLock);
                if (gActivePreRenderGen == generator) {
                    gActivePreRenderGen = nil;
                    gPreRenderVideoComp = nil;
                    gActivePreRenderRunToken = 0;
                }
                if ([stopReason isEqualToString:@"live"] &&
                    doneCount < targets.length &&
                    gPreRenderLiveYieldRetryCount < kAMPreRenderMaxWaitRetries &&
                    gActiveProjectSessionID == sessionID &&
                    gLiveBoundSessionID == sessionID &&
                    !gUserWantsPlaying &&
                    !gBgPauseCandidateActive &&
                    !gBgRebuildAwaitingSeek &&
                    atomic_load(&gPreRenderCancelTokenFast) == token &&
                    atomic_load(&gCacheGenerationFast) == gen &&
                    atomic_load(&gAppInForeground) &&
                    atomic_load(&gAppForegroundEpoch) == schedFgEpoch &&
                    atomic_load(&gEditorActive) &&
                    !atomic_load(&gExportActive) &&
                    !atomic_load(&gInteracting) &&
                    !atomic_load(&gEditingParameter)) {
                    gPreRenderLiveYieldRetryCount++;
                    shouldRescheduleAfterLiveYield = YES;
                }
                os_unfair_lock_unlock(&gLiveStateLock);
                uint64_t storedDelta = atomic_load(&gStatPreRenderStored) - storedBefore;
                int64_t kept = AMEditorPerfContiguousNativeCount(sessionID, curFrame, endFrame - curFrame);
                AMEditorPerfTraceEvent(@"pre.done",
                                       [NSString stringWithFormat:@"done=%lu stored=%llu why=%@ startF=%lld ready=%lld pending=%d",
                                        (unsigned long)doneCount, (unsigned long long)storedDelta, stopReason,
                                        (long long)curFrame, (long long)kept, (int)atomic_load(&gPendingEncodes)]);
                if (shouldRescheduleAfterLiveYield) {
                    AMEditorPerfSchedulePreRenderAfterIdleInternal(0.45, YES);
                } else if ([stopReason isEqualToString:@"disk_restore"] &&
                           !atomic_load(&gDiskRestoreInFlight) &&
                           atomic_exchange(&gPreRenderDeferredForDiskRestore, false) &&
                           atomic_load(&gAppInForeground) &&
                           atomic_load(&gEditorActive) &&
                           !atomic_load(&gExportActive) &&
                           !atomic_load(&gUserWantsPlayingFast)) {
                    AMEditorPerfSchedulePreRenderAfterIdle(0.45);
                }
                AMEditorPerfMaybeReportTelemetry();
            }
        });
    });
}

// MARK: - 轻量异步真机性能与播放器状态遥测（零主线程阻塞，256KB 轮转）

static void AMEditorPerfTraceEvent(NSString *eventName, NSString * _Nullable extraDetail) {
    if (!gTraceQueue || !gTraceLogPath.length) return;

    os_unfair_lock_lock(&gCacheLock);
    uint64_t bytes = gCacheBytesUsed;
    NSUInteger cachedCount = gFrameCache.count;
    double dur = gCachedDurationSec;
    os_unfair_lock_unlock(&gCacheLock);

    os_unfair_lock_lock(&gLiveStateLock);
    AVPlayer *player = gLivePlayer;
    AVPlayerItem *item = gLivePlayerItem;
    int32_t liveInFlight = gLiveRendersInFlightLocked;
    int32_t origInFlight = gInFlightOrigInstrRenders;
    BOOL hasPendingScrub = (gPendingScrubRequest != nil);
    BOOL preActive = (gActivePreRenderGen != nil);
    BOOL wantsPlay = gUserWantsPlaying;
    float factor = gActiveScaledFactor;
    double recentAvgMS = AMEditorPerfRecentRenderAverageMSLocked();
    os_unfair_lock_unlock(&gLiveStateLock);

    float rate = player ? player.rate : -1.0f;
    long tcs = -1;
    NSString *waitReason = @"-";
    double curSec = gLastKnownPlayheadSec;
    if (player) {
        CMTime ct = player.currentTime;
        double s = CMTimeGetSeconds(ct);
        if (isfinite(s) && s >= 0.0) curSec = s;
        if ([player respondsToSelector:@selector(timeControlStatus)]) {
            tcs = (long)((NSInteger (*)(id, SEL))objc_msgSend)(player, @selector(timeControlStatus));
        }
        if ([player respondsToSelector:@selector(reasonForWaitingToPlay)]) {
            NSString *wr = ((id (*)(id, SEL))objc_msgSend)(player, @selector(reasonForWaitingToPlay));
            if ([wr isKindOfClass:NSString.class] && wr.length) {
                waitReason = [wr stringByReplacingOccurrencesOfString:@"AVPlayerWaiting" withString:@""];
            }
        }
    }
    long itemStatus = -1;
    NSString *itemErrStr = @"-";
    if (item) {
        if ([item respondsToSelector:@selector(status)]) {
            itemStatus = (long)((NSInteger (*)(id, SEL))objc_msgSend)(item, @selector(status));
        }
        if ([item respondsToSelector:@selector(error)]) {
            NSError *ie = ((id (*)(id, SEL))objc_msgSend)(item, @selector(error));
            if ([ie isKindOfClass:NSError.class]) {
                itemErrStr = [NSString stringWithFormat:@"%@:%ld", ie.domain ?: @"?", (long)ie.code];
            }
        }
    }

    uint64_t mCnt = atomic_load(&gStatMetalRenderCount);
    double avgRenderMS = mCnt ? ((double)atomic_load(&gStatMetalRenderTotalUS) / (double)mCnt / 1000.0) : 0.0;
    double memMB = (double)AMEditorPerfMemoryFootprintBytes() / (1024.0 * 1024.0);
    long thermal = (long)NSProcessInfo.processInfo.thermalState;
    double wall = CFAbsoluteTimeGetCurrent();

    NSString *line = [NSString stringWithFormat:
        @"%.3f ev=%@ rate=%.2f tcs=%ld wait=%@ ist=%ld ierr=%@ cur=%.2f/%.2f "
        @"inF=%d/%d pScrub=%d pre=%d inter=%d wantP=%d sc=%.2f "
        @"hit=%llu miss=%llu preC=%llu preOK=%llu preRej=%llu cxl=%llu errRec=%llu stlRec=%llu bgRec=%llu pCopy=%llu mSync=%llu/%llu "
        @"r=%.1fms rec=%.1fms f=%lu cMB=%.1f mem=%.1fMB th=%ld playHit=%llu playMiss=%llu preHit=%llu restoredHit=%llu sizeReject=%llu skipCopy=%llu directDecode=%llu %@\n",
        wall, eventName ?: @"?", rate, tcs, waitReason, itemStatus, itemErrStr, curSec, dur,
        liveInFlight, origInFlight, hasPendingScrub ? 1 : 0, preActive ? 1 : 0,
        atomic_load(&gInteracting) ? 1 : 0, wantsPlay ? 1 : 0, factor,
        (unsigned long long)atomic_load(&gStatCacheHits),
        (unsigned long long)atomic_load(&gStatCacheMisses),
        (unsigned long long)atomic_load(&gStatPreRendered),
        (unsigned long long)atomic_load(&gStatPreRenderStored),
        (unsigned long long)atomic_load(&gStatPreRenderRejected),
        (unsigned long long)atomic_load(&gStatCancelledScrub),
        (unsigned long long)atomic_load(&gStatErrorRecovered),
        (unsigned long long)atomic_load(&gStatStallRecovered),
        (unsigned long long)atomic_load(&gStatBgRebuildResumed),
        (unsigned long long)atomic_load(&gStatPoolFastCopy),
        (unsigned long long)atomic_load(&gStatMetalSyncBlits),
        (unsigned long long)atomic_load(&gStatMetalSyncDrops),
        avgRenderMS, recentAvgMS, (unsigned long)cachedCount,
        (double)bytes / (1024.0 * 1024.0), memMB, thermal,
        (unsigned long long)atomic_load(&gPlayHits), (unsigned long long)atomic_load(&gPlayMisses),
        (unsigned long long)atomic_load(&gPlayPreHits), (unsigned long long)atomic_load(&gPlayRestoredHits),
        (unsigned long long)atomic_load(&gRejectedFrameSizes), (unsigned long long)atomic_load(&gPlaybackReadbackSkips),
        (unsigned long long)atomic_load(&gDirectDecodes),
        extraDetail ?: @""];

    NSString *path = gTraceLogPath;
    dispatch_async(gTraceQueue, ^{
        @autoreleasepool {
            NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
            if (!data.length) return;
            NSFileManager *fm = NSFileManager.defaultManager;
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
            unsigned long long fileSize = [attrs fileSize];
            if (fileSize > 256ULL * 1024ULL) {
                NSData *existing = [NSData dataWithContentsOfFile:path];
                if (existing.length > 96 * 1024) {
                    NSData *tail = [existing subdataWithRange:NSMakeRange(existing.length - 96 * 1024, 96 * 1024)];
                    NSMutableData *trimmed = [NSMutableData dataWithData:tail];
                    [trimmed appendData:data];
                    [trimmed writeToFile:path atomically:YES];
                    return;
                }
            }
            if (![fm fileExistsAtPath:path]) {
                [data writeToFile:path atomically:YES];
            } else {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (fh) {
                    @try {
                        [fh seekToEndOfFile];
                        [fh writeData:data];
                    } @catch (__unused NSException *ex) {
                    } @finally {
                        [fh closeFile];
                    }
                }
            }
        }
    });
}

// MARK: - 诊断统计上报

static void AMEditorPerfMaybeReportTelemetry(void) {
    CFTimeInterval now = CACurrentMediaTime();
    BOOL shouldTracePeriodic = NO;
    os_unfair_lock_lock(&gLiveStateLock);
    if (now - gLastTracePeriodicAt >= 1.5) {
        gLastTracePeriodicAt = now;
        shouldTracePeriodic = YES;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    if (shouldTracePeriodic) {
        AMEditorPerfTraceEvent(@"periodic", nil);
    }
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
    if (now - gLastPerfLogAt < 2.5) return;
    gLastPerfLogAt = now;
    os_unfair_lock_lock(&gCacheLock);
    uint64_t bytes = gCacheBytesUsed;
    NSUInteger cachedCount = gFrameCache.count;
    os_unfair_lock_unlock(&gCacheLock);
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL hasPlayer = (gLivePlayer != nil);
    BOOL hasItem = (gLivePlayerItem != nil);
    BOOL hasComp = (gOrigVideoComp != nil);
    float factor = gActiveScaledFactor;
    os_unfair_lock_unlock(&gLiveStateLock);
    uint64_t mCnt = atomic_load(&gStatMetalRenderCount);
    double avgRenderMS = mCnt ? ((double)atomic_load(&gStatMetalRenderTotalUS) / (double)mCnt / 1000.0) : 0.0;
    NSString *detail = [NSString stringWithFormat:
        @"b=%d%d%d sm=%d sc=%.2f hit=%llu miss=%llu pre=%llu preOK=%llu cxl=%llu drf=%llu errRec=%llu bgRec=%llu inv=%llu f=%lu mb=%.1f r=%.1fms",
        hasPlayer, hasItem, hasComp, gDetectedScaleMode, factor,
        (unsigned long long)atomic_load(&gStatCacheHits),
        (unsigned long long)atomic_load(&gStatCacheMisses),
        (unsigned long long)atomic_load(&gStatPreRendered),
        (unsigned long long)atomic_load(&gStatPreRenderStored),
        (unsigned long long)atomic_load(&gStatCancelledScrub),
        (unsigned long long)atomic_load(&gStatDraftApplied),
        (unsigned long long)atomic_load(&gStatErrorRecovered),
        (unsigned long long)atomic_load(&gStatBgRebuildResumed),
        (unsigned long long)atomic_load(&gStatInvalidatedFrames),
        (unsigned long)cachedCount,
        (double)bytes / (1024.0 * 1024.0),
        avgRenderMS];
    dispatch_async(dispatch_get_main_queue(), ^{
        AMProjBetaDiagnosticsNote(@"editor.perf", detail);
    });
#endif
}

// MARK: - 触摸信号接入（精准区分查看/拖动与真实参数编辑，零误伤缓存）

void AMEditorPerformanceNotifyTouchActive(BOOL active, NSString * _Nullable viewClassName) {
    if (!atomic_load(&gEditorActive)) return;
    if (active) {
        AMEditorPerfCancelPreRender();
        gLastInteractionAt = CACurrentMediaTime();
        NSString *vc = viewClassName ?: @"";
        BOOL isTimeline = [vc containsString:@"Timeline"];
        BOOL isSlider = [vc containsString:@"Slider"];
        if (isTimeline || isSlider || atomic_load(&gEditingParameter)) {
            os_unfair_lock_lock(&gLiveStateLock);
            AMEditorPerfCancelPendingBgRebuildResumeLocked();
            os_unfair_lock_unlock(&gLiveStateLock);
            atomic_store(&gInteracting, true);
            AMEditorPerfPrepareFullResolutionScrub();
            if (isSlider && atomic_load(&gEditingParameter)) {
                AMEditorPerfInvalidateAfterParameterEdit();
            }
        }
    } else {
        if (atomic_load(&gInteracting)) {
            AMEditorPerfScheduleDraftRestore();
        } else {
            AMEditorPerfSchedulePreRenderAfterIdle(0.35);
        }
    }
}

// MARK: - 视图层级发现（严格按目标工程会话绑定 Player / TimelineView / TimeScaleView）

static void AMEditorPerfDiscoverViewsInHierarchy(UIView *view, NSUInteger depth, uint64_t sessionID) {
    if (!view || depth > 14 || sessionID == 0) return;
    NSString *clsName = NSStringFromClass(view.class) ?: @"";
    if ([clsName containsString:@"ProjectPreviewView"]) {
        AVPlayer *foundPlayer = nil;
        if ([view respondsToSelector:@selector(playerLayer)]) {
            id layer = ((id (*)(id, SEL))objc_msgSend)(view, @selector(playerLayer));
            if ([layer isKindOfClass:AVPlayerLayer.class]) {
                foundPlayer = ((AVPlayerLayer *)layer).player;
            }
        }
        if (!foundPlayer && [view.layer isKindOfClass:AVPlayerLayer.class]) {
            foundPlayer = ((AVPlayerLayer *)view.layer).player;
        }
        if (!foundPlayer) {
            for (CALayer *sub in view.layer.sublayers) {
                if ([sub isKindOfClass:AVPlayerLayer.class] && ((AVPlayerLayer *)sub).player) {
                    foundPlayer = ((AVPlayerLayer *)sub).player;
                    break;
                }
            }
        }
        if (foundPlayer) {
            AMEditorPerfBindLiveItemForSession(foundPlayer, foundPlayer.currentItem, sessionID);
        }
    } else if ([clsName containsString:@"TimelineView"] &&
               [view isKindOfClass:UICollectionView.class]) {
        os_unfair_lock_lock(&gLiveStateLock);
        if (gActiveProjectSessionID == sessionID) {
            gActiveTimelineView = (UICollectionView *)view;
        }
        os_unfair_lock_unlock(&gLiveStateLock);
    } else if ([clsName containsString:@"TimeScaleView"]) {
        view.layer.drawsAsynchronously = YES;
        os_unfair_lock_lock(&gLiveStateLock);
        if (gActiveProjectSessionID == sessionID) {
            gActiveTimeScaleView = view;
        }
        os_unfair_lock_unlock(&gLiveStateLock);
    }
    for (UIView *sub in view.subviews) {
        AMEditorPerfDiscoverViewsInHierarchy(sub, depth + 1, sessionID);
    }
}

// MARK: - [GEMINI-AUDIT-05 / 01] 页面生命周期安全 Hook（严格校验目标子类实例 + 跨工程彻底解绑隔离 + 权威 XML 身份捕获）

static BOOL hooked_NSFileManager_fileExistsAtPath(id self, SEL _cmd, NSString *path) {
    AMEditorPerfMaybeRecordProjectXMLPathDuringLoad(path);
    return orig_NSFileManager_fileExistsAtPath ? orig_NSFileManager_fileExistsAtPath(self, _cmd, path) : NO;
}

static BOOL hooked_NSFileManager_fileExistsAtPathIsDir(id self, SEL _cmd, NSString *path, BOOL *isDirectory) {
    AMEditorPerfMaybeRecordProjectXMLPathDuringLoad(path);
    return orig_NSFileManager_fileExistsAtPathIsDir ? orig_NSFileManager_fileExistsAtPathIsDir(self, _cmd, path, isDirectory) : NO;
}

static void hooked_ProjectEditVC_viewDidLoad(id self, SEL _cmd) {
    if (gClsProjectEditVC && ![self isKindOfClass:gClsProjectEditVC]) {
        if (orig_ProjectEditVC_viewDidLoad) orig_ProjectEditVC_viewDidLoad(self, _cmd);
        return;
    }
    NSMutableOrderedSet<NSString *> *captured = [NSMutableOrderedSet orderedSet];
    void *prevSlot = tCapturedProjectXMLPathsPtr;
    tCapturedProjectXMLPathsPtr = (__bridge void *)captured;
    @try {
        if (orig_ProjectEditVC_viewDidLoad) orig_ProjectEditVC_viewDidLoad(self, _cmd);
    } @finally {
        tCapturedProjectXMLPathsPtr = prevSlot;
    }
    if (captured.count == 1) {
        objc_setAssociatedObject(self, kAMProjectAuthoritativeXMLPathKey, captured.firstObject, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(self, kAMProjectAuthXMLShortDurKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (captured.count > 1) {
        // 严格唯一性：若意外捕获多个 XML 路径绝不猜测，保持 nil 走 fail-closed
        objc_setAssociatedObject(self, kAMProjectAuthoritativeXMLPathKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(self, kAMProjectAuthXMLShortDurKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void hooked_ProjectEditVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gClsProjectEditVC && ![self isKindOfClass:gClsProjectEditVC]) {
        if (orig_ProjectEditVC_viewWillAppear) orig_ProjectEditVC_viewWillAppear(self, _cmd, animated);
        return;
    }
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isNewProjectVC = (gActiveProjectEditVC != self);
    uint64_t expectedSessionID = gActiveProjectSessionID;
    os_unfair_lock_unlock(&gLiveStateLock);

    if (isNewProjectVC) {
        // 先冲刷旧工程单槽、延迟加载队列、取消旧预渲染并在安全条件下恢复旧指令倍率，随后彻底解绑旧工程全部资源！
        AMEditorPerfFlushDeferredDurationLoads(@"project_switch");
        AMEditorPerfFlushPendingScrub();
        AMEditorPerfCancelPreRender();
        AMEditorPerfRequestRestoreFullResolution(NO);

        os_unfair_lock_lock(&gCacheLock);
        expectedSessionID = ++gProjectSessionID;
        atomic_store(&gProjectSessionIDFast, expectedSessionID);
        uint64_t ng = ++gCacheGenerationLocked;
        uint64_t nt = ++gPreRenderCancelTokenLocked;
        atomic_store(&gCacheGenerationFast, ng);
        atomic_store(&gPreRenderCancelTokenFast, nt);
        gCachedDurationSec = 0.0;
        gCachedRenderSize = CGSizeZero;
        atomic_store(&gLastKnownPlayheadSec, 0.0);
        gActiveProjectFingerprint = nil;
        gActiveProjectXMLName = nil;
        gActiveProjectXMLPath = nil;
        gActiveProjectBaselineXMLHash = nil;
        gActiveProjectCloudDigest = nil;
        gActiveProjectRendererDigest = nil;
        gActiveProjectDepDigest = nil;
        gActiveProjectXMLDepsDigest = nil;
        gActiveProjectDepPaths = nil;
        gActiveProjectAVTrackPaths = nil;
        gActiveProjectEffectCount = 0;
        gSessionBaseGeneration = ng;
        gSessionEditedSinceBaseline = NO;
        gSessionSnapshotRestored = NO;
        gSessionFingerprintResolveScheduled = NO;
        gSessionFingerprintAttemptSeq++;
        gSessionFingerprintRetryCount = 0;
        gLastFingerprintFailAt = 0.0;
        gSessionCurrentItemIsPlaceholder = NO;
        gSessionHasHydratedRealItem = NO;
        gSessionPlaceholderDur = 0.0;
        gSessionPlaceholderSize = CGSizeZero;
        gSessionCacheBarAttachLogged = NO;
        gSessionCacheBarMissLogged = NO;
        atomic_store(&gSessionCacheBarDrawLogged, false);
        atomic_store(&gSessionCacheBarDrawLogCount, 0);
        atomic_store(&gSessionCacheBarLastLoggedTotal, -1);
        atomic_store(&gSessionCacheBarReached15Logged, false);
        atomic_store(&gPreRenderDeferredForDiskRestore, false);
        atomic_store(&gPreRenderDiskRestoreWaitLogged, false);
        [gFrameCache removeAllObjects];
        gCacheBytesUsed = 0;
        os_unfair_lock_unlock(&gCacheLock);
        atomic_store(&gStatCacheBarLastCount, 0);

        objc_setAssociatedObject(self, kAMObjectOwnerSessionAssocKey, @(expectedSessionID), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        os_unfair_lock_lock(&gLiveStateLock);
        gActiveProjectEditVC = (UIViewController *)self;
        gActiveProjectSessionID = expectedSessionID;
        gLiveBoundSessionID = 0;
        gLastExplicitEditAt = 0;
        gLastFullExplicitEditAt = 0;
        gLastScopedExplicitEditAt = 0;
        gLastScopedEditStartSec = 0.0;
        gLastScopedEditEndSec = 0.0;
        gPreviewGestureActiveEdit = NO;
        gLivePlayer = nil;
        gLivePlayerItem = nil;
        gOrigVideoComp = nil;
        gOrigInstruction = nil;
        gDraftVideoComp = nil;
        gPreRenderVideoComp = nil;
        gActiveTimelineView = nil;
        gActiveTimeScaleView = nil;
        gDraftModeActive = NO;
        gActiveScaledFactor = 1.0f;
        gPendingEnterDraft = NO;
        gPendingTargetScale = 0.0f;
        gPendingTargetForPlayback = NO;
        gPendingRestoreFull = NO;
        gPendingRefreshOnRestore = NO;
        gUserWantsPlaying = NO;
        gLastLivePlayRate = 0.0f;
        atomic_store(&gUserWantsPlayingFast, false);
        atomic_store(&gConsecutivePreviewFrameErrors, 0);
        atomic_store(&gStatMetalRenderCount, 0);
        atomic_store(&gStatMetalRenderTotalUS, 0);
        gRecentRenderRingCount = 0;
        gRecentRenderRingIdx = 0;
        gConsecutiveAutoResumes = 0;
        gLastStallPlayheadSec = -1.0;
        AMEditorPerfCancelPendingBgRebuildResumeLocked();
        gConsecutiveBgRebuildResumes = 0;
        gLastBgRebuildPlayheadSec = -1.0;
        gBgRebuildWindowAnchorSec = -1.0;
        gLastReplaceItemAt = 0;
        AMEditorPerfClearWaitingPreRenderLocked();
        gPreRenderLiveYieldRetryCount = 0;
        ++gPreRenderScheduleSeq;
        ++gDraftRestoreSeq;
        os_unfair_lock_unlock(&gLiveStateLock);
        AMEditorPerfClearMetalReadbackPool();
        AMEditorPerfReloadFrameAuditConfig();
        AMEditorPerfTraceEvent(@"project.enter", [NSString stringWithFormat:@"sid=%llu", (unsigned long long)expectedSessionID]);
    }

    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);

    if (orig_ProjectEditVC_viewWillAppear) orig_ProjectEditVC_viewWillAppear(self, _cmd, animated);

    UIViewController *curVC = (UIViewController *)self;
    if (curVC.viewIfLoaded && expectedSessionID != 0) {
        AMEditorPerfDiscoverViewsInHierarchy(curVC.viewIfLoaded, 0, expectedSessionID);
    }

    __weak UIViewController *weakVC = curVC;
    for (NSNumber *delay in @[@0.04, @0.35, @1.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *vc = weakVC;
            if (!vc || !atomic_load(&gEditorActive)) return;
            os_unfair_lock_lock(&gLiveStateLock);
            BOOL sameActiveOwner = (vc == gActiveProjectEditVC &&
                                    gActiveProjectSessionID == expectedSessionID &&
                                    expectedSessionID != 0);
            BOOL needDiscover = sameActiveOwner &&
                                (gLivePlayer == nil || gOrigVideoComp == nil ||
                                 gActiveTimelineView == nil || gActiveTimeScaleView == nil);
            os_unfair_lock_unlock(&gLiveStateLock);
            if (needDiscover && vc.viewIfLoaded) {
                AMEditorPerfDiscoverViewsInHierarchy(vc.viewIfLoaded, 0, expectedSessionID);
            }
        });
    }
    AMEditorPerfSchedulePreRenderAfterIdle(0.35);
}

static void hooked_ProjectEditVC_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_ProjectEditVC_viewDidDisappear) orig_ProjectEditVC_viewDidDisappear(self, _cmd, animated);
    if (gClsProjectEditVC && ![self isKindOfClass:gClsProjectEditVC]) {
        return;
    }
    UIViewController *vc = (UIViewController *)self;
    // 仅当真正离开编辑器（pop 出栈或被 dismiss，而非上方临时弹出子菜单/导出页）时才清空编辑器会话与缓存！
    BOOL trulyLeaving = (vc.navigationController == nil) || vc.isMovingFromParentViewController || vc.isBeingDismissed;
    if (!trulyLeaving) {
        return;
    }

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isSame = (gActiveProjectEditVC == self);
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!isSame) {
        return;
    }

    AMEditorPerfFlushDeferredDurationLoads(@"project_leave");
    AMEditorPerfFlushPendingScrub();
    AMEditorPerfCancelPreRender();
    AMEditorPerfRequestRestoreFullResolution(NO);
    // 离开工程前先对未编辑的已预渲染帧执行安全停靠与异步落盘（仅强指纹唯一命中时才归档）
    AMEditorPerfArchiveCacheSnapshotIfSafe(NO);

    os_unfair_lock_lock(&gLiveStateLock);
    if (gActiveProjectEditVC == self) {
        gActiveProjectEditVC = nil;
        gActiveProjectSessionID = 0;
        gLiveBoundSessionID = 0;
        gLastExplicitEditAt = 0;
        gLastFullExplicitEditAt = 0;
        gLastScopedExplicitEditAt = 0;
        gLastScopedEditStartSec = 0.0;
        gLastScopedEditEndSec = 0.0;
        gPreviewGestureActiveEdit = NO;
        gLivePlayer = nil;
        gLivePlayerItem = nil;
        gOrigVideoComp = nil;
        gOrigInstruction = nil;
        gDraftVideoComp = nil;
        gPreRenderVideoComp = nil;
        gActiveTimelineView = nil;
        gActiveTimeScaleView = nil;
        gUserWantsPlaying = NO;
        gLastLivePlayRate = 0.0f;
        atomic_store(&gUserWantsPlayingFast, false);
        atomic_store(&gConsecutivePreviewFrameErrors, 0);
        atomic_store(&gStatMetalRenderCount, 0);
        atomic_store(&gStatMetalRenderTotalUS, 0);
        gRecentRenderRingCount = 0;
        gRecentRenderRingIdx = 0;
        gPendingTargetScale = 0.0f;
        gPendingTargetForPlayback = NO;
        gConsecutiveAutoResumes = 0;
        gLastStallPlayheadSec = -1.0;
        AMEditorPerfCancelPendingBgRebuildResumeLocked();
        gConsecutiveBgRebuildResumes = 0;
        gLastBgRebuildPlayheadSec = -1.0;
        gBgRebuildWindowAnchorSec = -1.0;
        gLastReplaceItemAt = 0;
        AMEditorPerfClearWaitingPreRenderLocked();
        ++gPreRenderScheduleSeq;
        ++gDraftRestoreSeq;
    } else {
        isSame = NO;
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (isSame) {
        AMEditorPerfTraceEvent(@"project.leave", nil);
        atomic_store(&gEditorActive, false);
        atomic_store(&gInteracting, false);
        atomic_store(&gTimelineFastScrolling, false);
        atomic_store(&gEditingParameter, false);
        os_unfair_lock_lock(&gCacheLock);
        gActiveProjectFingerprint = nil;
        gActiveProjectXMLName = nil;
        gActiveProjectXMLPath = nil;
        gActiveProjectBaselineXMLHash = nil;
        gActiveProjectCloudDigest = nil;
        gActiveProjectRendererDigest = nil;
        gActiveProjectDepDigest = nil;
        gActiveProjectXMLDepsDigest = nil;
        gActiveProjectDepPaths = nil;
        gActiveProjectAVTrackPaths = nil;
        gActiveProjectEffectCount = 0;
        gSessionEditedSinceBaseline = NO;
        gSessionSnapshotRestored = NO;
        gSessionFingerprintResolveScheduled = NO;
        gSessionFingerprintAttemptSeq++;
        gSessionFingerprintRetryCount = 0;
        gLastFingerprintFailAt = 0.0;
        gSessionCurrentItemIsPlaceholder = NO;
        gSessionHasHydratedRealItem = NO;
        gSessionPlaceholderDur = 0.0;
        gSessionPlaceholderSize = CGSizeZero;
        gSessionCacheBarAttachLogged = NO;
        gSessionCacheBarMissLogged = NO;
        atomic_store(&gSessionCacheBarDrawLogged, false);
        atomic_store(&gSessionCacheBarDrawLogCount, 0);
        atomic_store(&gSessionCacheBarLastLoggedTotal, -1);
        atomic_store(&gSessionCacheBarReached15Logged, false);
        atomic_store(&gPreRenderDeferredForDiskRestore, false);
        atomic_store(&gPreRenderDiskRestoreWaitLogged, false);
        os_unfair_lock_unlock(&gCacheLock);
        AMEditorPerfClearCache(YES);
        AMEditorPerfFreeScratchBuffers();
        AMEditorPerfClearMetalReadbackPool();
    }
}

static void hooked_EditingPanelVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gClsEditingPanelVC && ![self isKindOfClass:gClsEditingPanelVC]) {
        if (orig_EditingPanelVC_viewWillAppear) orig_EditingPanelVC_viewWillAppear(self, _cmd, animated);
        return;
    }
    atomic_store(&gEditingParameter, true);
    AMEditorPerfCancelPreRender();
    if (orig_EditingPanelVC_viewWillAppear) orig_EditingPanelVC_viewWillAppear(self, _cmd, animated);
}

static void hooked_EditingPanelVC_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_EditingPanelVC_viewDidDisappear) orig_EditingPanelVC_viewDidDisappear(self, _cmd, animated);
    if (gClsEditingPanelVC && ![self isKindOfClass:gClsEditingPanelVC]) {
        return;
    }
    atomic_store(&gEditingParameter, false);
    AMEditorPerfScheduleDraftRestore();
}

static void hooked_ShareVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gClsShareVC && ![self isKindOfClass:gClsShareVC]) {
        if (orig_ShareVC_viewWillAppear) orig_ShareVC_viewWillAppear(self, _cmd, animated);
        return;
    }
    atomic_store(&gExportActive, true);
    os_unfair_lock_lock(&gLiveStateLock);
    AMEditorPerfCancelPendingBgRebuildResumeLocked();
    AMEditorPerfClearWaitingPreRenderLocked();
    ++gPreRenderScheduleSeq;
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfFlushDeferredDurationLoads(@"share_export");
    AMEditorPerfFlushPendingScrub();
    AMEditorPerfCancelPreRender();
    AMEditorPerfRequestRestoreFullResolution(NO);
    if (orig_ShareVC_viewWillAppear) orig_ShareVC_viewWillAppear(self, _cmd, animated);
}

static void hooked_ShareVC_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_ShareVC_viewDidDisappear) orig_ShareVC_viewDidDisappear(self, _cmd, animated);
    if (gClsShareVC && ![self isKindOfClass:gClsShareVC]) {
        return;
    }
    atomic_store(&gExportActive, false);
    if (atomic_load(&gEditorActive) && atomic_load(&gAppInForeground)) {
        AMEditorPerfSchedulePreRenderAfterIdle(0.5);
    }
}

// MARK: - [GEMINI-AUDIT-01] 严格按工程会话所有权绑定播放器与合成器（拒绝旧工程/外部播放器抢绑或重标）

static void AMEditorPerfBindLiveItemForSession(AVPlayer * _Nullable player, AVPlayerItem * _Nullable item, uint64_t sessionID) {
    if (sessionID == 0 || !atomic_load(&gEditorActive)) return;

    os_unfair_lock_lock(&gLiveStateLock);
    if (gActiveProjectSessionID != sessionID) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }
    if (player && !AMEditorPerfClaimOwnerSession(player, sessionID)) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }
    if (item && !AMEditorPerfClaimOwnerSession(item, sessionID)) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }

    BOOL isInternal = gInternalCompSwap;
    AVVideoComposition *vc = item ? item.videoComposition : nil;
    if (vc && !isInternal && !(vc.renderScale < 0.99f && gDraftVideoComp == vc)) {
        if (!AMEditorPerfClaimOwnerSession(vc, sessionID)) {
            os_unfair_lock_unlock(&gLiveStateLock);
            return;
        }
        for (id ins in vc.instructions) {
            if (!AMEditorPerfClaimOwnerSession(ins, sessionID)) {
                os_unfair_lock_unlock(&gLiveStateLock);
                return;
            }
        }
    }

    BOOL sessionJustBound = (gLiveBoundSessionID != sessionID);
    BOOL playerChanged = (player != nil && gLivePlayer != player);
    BOOL itemChanged = (gLivePlayerItem != item);
    BOOL sameAlreadyBound = (!sessionJustBound && !playerChanged && !itemChanged &&
                             vc != nil && gOrigVideoComp == vc &&
                             gOrigInstruction == vc.instructions.firstObject &&
                             !gDraftModeActive && !gPendingRestoreFull &&
                             ((CACurrentMediaTime() - gLastExplicitEditAt) >= 0.75));
    if (sameAlreadyBound && !isInternal) {
        UIViewController *sameVCForFP = gActiveProjectEditVC;
        os_unfair_lock_unlock(&gLiveStateLock);
        // [P2-3] 若先前因依赖暂未就绪导致 FP fail-closed 并复位了 scheduled 标志，
        // 再次绑定同一 item/comp 时在有界重试上限内允许重新解析 FP！
        BOOL needRetryFP = NO;
        uint64_t retryBaseGen = 0;
        uint64_t retryAttemptSeq = 0;
        double retryFPS = 30.0;
        double retryDur = 0.0;
        CGSize retryRsz = CGSizeZero;
        os_unfair_lock_lock(&gCacheLock);
        if (gProjectSessionID == sessionID &&
            !gSessionCurrentItemIsPlaceholder &&
            gCachedDurationSec > 0.1 &&
            gCachedRenderSize.width > 1.0 && gCachedRenderSize.height > 1.0 &&
            gActiveProjectFingerprint == nil &&
            !gSessionFingerprintResolveScheduled &&
            !gSessionEditedSinceBaseline &&
            gSessionFingerprintRetryCount < kAMMaxFingerprintAttemptsPerSession &&
            ((CACurrentMediaTime() - gLastFingerprintFailAt) >= 0.15)) {
            gSessionFingerprintResolveScheduled = YES;
            gSessionFingerprintRetryCount++;
            retryAttemptSeq = ++gSessionFingerprintAttemptSeq;
            retryBaseGen = gCacheGenerationLocked;
            retryFPS = gCachedFPS;
            retryDur = gCachedDurationSec;
            retryRsz = gCachedRenderSize;
            needRetryFP = YES;
        }
        os_unfair_lock_unlock(&gCacheLock);
        if (needRetryFP && atomic_load(&gEditorActive) && !atomic_load(&gExportActive) && atomic_load(&gAppInForeground)) {
            AMEditorPerfScheduleProjectFingerprintAndRestore(
                item, vc, sameVCForFP, sessionID, retryBaseGen, retryAttemptSeq,
                atomic_load(&gAppForegroundEpoch), retryFPS, retryDur, retryRsz);
        } else if (needRetryFP) {
            os_unfair_lock_lock(&gCacheLock);
            if (gProjectSessionID == sessionID && gSessionFingerprintAttemptSeq == retryAttemptSeq && gActiveProjectFingerprint == nil) {
                gSessionFingerprintResolveScheduled = NO;
            }
            os_unfair_lock_unlock(&gCacheLock);
        }
        return;
    }

    gLiveBoundSessionID = sessionID;
    if (player) gLivePlayer = player;
    if (!item) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }
    gLivePlayerItem = item;
    @try {
        // 保持 0.8s 适度前瞻缓冲，避免 2.0s 过度预囤耗尽 AVVideoCompositionRenderContext 的 CVPixelBufferPool。
        if (item.preferredForwardBufferDuration <= 0.0 || item.preferredForwardBufferDuration > 1.0) {
            item.preferredForwardBufferDuration = 0.8;
        }
    } @catch (__unused NSException *ex) {
    }
    if (vc && !isInternal) {
        if (vc.renderScale < 0.99f && gDraftVideoComp == vc) {
            os_unfair_lock_unlock(&gLiveStateLock);
            return;
        }
        id firstInstr = vc.instructions.firstObject;
        BOOL compSwitched = NO;
        if (vc.renderScale >= 0.99f || gOrigVideoComp == nil) {
            compSwitched = (gOrigVideoComp != nil && gOrigVideoComp != vc);
            BOOL wasDraftOrPendingRestore = gDraftModeActive || gPendingRestoreFull;
            BOOL hasReusedScaledInstr = NO;
            if (wasDraftOrPendingRestore) {
                for (id ins in vc.instructions) {
                    if (objc_getAssociatedObject(ins, kAMInstrBaseScaleAssocKey) != nil) {
                        hasReusedScaledInstr = YES;
                        break;
                    }
                }
            }
            gOrigVideoComp = vc;
            gOrigInstruction = firstInstr;
            gDraftVideoComp = nil;
            gPendingEnterDraft = NO;
            gPendingTargetScale = 0.0f;
            gPendingTargetForPlayback = NO;
            // 关键修复：新 item / 新 comp 绑定时同步清空旧的暂停恢复刷新挂起标记，
            // 绝不允许旧的 gPendingRefreshOnRestore 在 replaceCurrentItem 临时归零瞬间发出 seekToTime:0.00 覆盖播放头！
            gPendingRefreshOnRestore = NO;
            if (hasReusedScaledInstr) {
                if (gInFlightOrigInstrRenders == 0) {
                    // v18: 原生 setVideoComposition 复用先前已被降清过的共享指令实例时，在零在途同锁内成对恢复 renderScale/reverseScale 至 1.0f！
                    AMEditorPerfApplyFactorToInstructionsWhileHoldingLiveLock(vc.instructions, 1.0f);
                    gDraftModeActive = NO;
                    gActiveScaledFactor = 1.0f;
                    gPendingRestoreFull = NO;
                    ++gScaleEpoch;
                } else {
                    // 严守零在途栅栏：仍有旧帧在途时保留 gDraftModeActive/gPendingRestoreFull，待在途归零瞬间原子写回 1.0f！
                    gDraftModeActive = YES;
                    gPendingRestoreFull = YES;
                    ++gScaleEpoch;
                }
            } else {
                gDraftModeActive = NO;
                gActiveScaledFactor = 1.0f;
                gPendingRestoreFull = NO;
            }
        }
        BOOL suppressIdlePreRender = gUserWantsPlaying || gBgPauseCandidateActive || gBgRebuildAwaitingSeek;
        UIViewController *activeVCForFP = gActiveProjectEditVC;

        CMTime fd = vc.frameDuration;
        double fps = (CMTIME_IS_VALID(fd) && fd.value > 0 && fd.timescale > 0)
            ? ((double)fd.timescale / (double)fd.value) : 30.0;
        if (!isfinite(fps) || fps < 10.0 || fps > 120.0) fps = 30.0;
        double dur = CMTimeGetSeconds(item.duration);
        if (!isfinite(dur) || dur <= 0.05) dur = CMTimeGetSeconds(item.asset.duration);
        if (!isfinite(dur) || dur <= 0.05) dur = 0.0;
        CGSize rsz = vc.renderSize;
        os_unfair_lock_unlock(&gLiveStateLock);

        if (compSwitched || sessionJustBound) {
            AMEditorPerfFlushPendingScrub();
        }
        if (firstInstr && vc.renderScale >= 0.99f) {
            AMEditorPerfPrewarmInstructionBases(vc);
        }

        BOOL hasRealMedia = AMEditorPerfAssetHasRealMediaSegments(item.asset);
        BOOL authShortRealProject = (!hasRealMedia && dur > 0.0 && dur <= kAMStartupPlaceholderMaxDur)
            ? AMEditorPerfAuthoritativeXMLMatchesShortDuration(activeVCForFP, dur)
            : NO;
        os_unfair_lock_lock(&gCacheLock);
        if (gProjectSessionID != sessionID) {
            os_unfair_lock_unlock(&gCacheLock);
            return;
        }
        CFTimeInterval bindNow = CACurrentMediaTime();
        BOOL recentFullExplicitEdit = (bindNow - gLastFullExplicitEditAt) < 0.75;
        BOOL recentScopedExplicitEdit = !recentFullExplicitEdit && ((bindNow - gLastScopedExplicitEditAt) < 0.75);
        BOOL recentExplicitEdit = recentFullExplicitEdit || recentScopedExplicitEdit;
        double scopedStartSec = gLastScopedEditStartSec;
        double scopedEndSec = gLastScopedEditEndSec;
        // [P2-2 / v19 真机修复] Build 865 启动 0.17s 空占位项带有 blankVideoTrack/silenceTrack 空轨（tracks.count > 0 但无真实媒体源），
        // 且首 150ms AutoLayout 期间视口会从 1440x1440 微调为 1440x1377（dAR≈4.6%）。
        // 改按「无真实媒体段 + 非权威短工程 XML + <=0.25s」精确识别启动占位项，既彻底避免误判占位为真实工程锁死 FP，
        // 又严格保证 0.30s/带真实媒体/权威短工程 XML 离开占位态后立刻清空占位帧且完整保留后续编辑检测！
        BOOL matchesPlaceholderShape = (dur > 0.0 && dur <= kAMStartupPlaceholderMaxDur && !hasRealMedia && !authShortRealProject);
        BOOL isPlaceholderItem = NO;
        if (!gSessionHasHydratedRealItem && matchesPlaceholderShape) {
            if (sessionJustBound || !gSessionCurrentItemIsPlaceholder) {
                isPlaceholderItem = YES;
            } else {
                BOOL sameDur = (gSessionPlaceholderDur > 0.0 && fabs(dur - gSessionPlaceholderDur) <= 0.03);
                BOOL sameAspect = (gSessionPlaceholderSize.width > 1 && gSessionPlaceholderSize.height > 1 &&
                                   rsz.width > 1 && rsz.height > 1 &&
                                   fabs((gSessionPlaceholderSize.width / gSessionPlaceholderSize.height) - (rsz.width / rsz.height)) <= 0.10);
                isPlaceholderItem = (sameDur && sameAspect);
            }
        }
        BOOL leavingPlaceholder = (gSessionCurrentItemIsPlaceholder && !isPlaceholderItem);
        BOOL initialPlaceholderHydration = (leavingPlaceholder &&
                                            gActiveProjectFingerprint == nil &&
                                            !gSessionEditedSinceBaseline &&
                                            !recentExplicitEdit);
        BOOL aspectChanged = NO;
        if (!leavingPlaceholder &&
            !isPlaceholderItem &&
            gSessionHasHydratedRealItem &&
            gCachedRenderSize.width > 1 && gCachedRenderSize.height > 1 &&
            rsz.width > 1 && rsz.height > 1) {
            double oldAspect = gCachedRenderSize.width / gCachedRenderSize.height;
            double newAspect = rsz.width / rsz.height;
            aspectChanged = (fabs(oldAspect - newAspect) > 0.05);
        }
        BOOL durChanged = (!leavingPlaceholder &&
                           !isPlaceholderItem &&
                           gSessionHasHydratedRealItem &&
                           gCachedDurationSec > 0.05 &&
                           dur > 0.05 &&
                           fabs(gCachedDurationSec - dur) > 0.35);
        gCachedFPS = fps;
        if (dur > 0.05) gCachedDurationSec = dur;
        if (rsz.width > 1 && rsz.height > 1) gCachedRenderSize = rsz;
        if (isPlaceholderItem) {
            gSessionCurrentItemIsPlaceholder = YES;
            if (gSessionPlaceholderDur <= 0.0 && dur > 0.0) gSessionPlaceholderDur = dur;
            if (gSessionPlaceholderSize.width <= 1 && rsz.width > 1 && rsz.height > 1) gSessionPlaceholderSize = rsz;
        } else if (dur > 0.05) {
            gSessionCurrentItemIsPlaceholder = NO;
            gSessionHasHydratedRealItem = YES;
        }
        if (recentExplicitEdit || aspectChanged || durChanged) {
            gSessionEditedSinceBaseline = YES;
        }
        BOOL shouldFullClear = (sessionJustBound || leavingPlaceholder || aspectChanged || durChanged || recentFullExplicitEdit);
        BOOL shouldScopedClear = (!shouldFullClear && recentScopedExplicitEdit);
        BOOL shouldClear = (shouldFullClear || shouldScopedClear);
        uint64_t clearedCount = 0;
        if (shouldFullClear) {
            uint64_t ng = ++gCacheGenerationLocked;
            uint64_t nt = ++gPreRenderCancelTokenLocked;
            atomic_store(&gCacheGenerationFast, ng);
            atomic_store(&gPreRenderCancelTokenFast, nt);
            if ((sessionJustBound || initialPlaceholderHydration) && !recentExplicitEdit && !aspectChanged && !durChanged) {
                gSessionBaseGeneration = ng;
            }
            clearedCount = gFrameCache.count;
            [gFrameCache removeAllObjects];
            gCacheBytesUsed = 0;
        } else if (shouldScopedClear) {
            // v19: 局部图层编辑后原生重建触发 item.set_comp 时，仅失效受影响的选中图层区间，绝不连带清空其余几百帧未受影响缓存！
            uint64_t ng = ++gCacheGenerationLocked;
            uint64_t nt = ++gPreRenderCancelTokenLocked;
            atomic_store(&gCacheGenerationFast, ng);
            atomic_store(&gPreRenderCancelTokenFast, nt);
            double useFps = (gCachedFPS > 1.0) ? gCachedFPS : 30.0;
            int64_t f0 = (int64_t)floor(MAX(0.0, scopedStartSec) * useFps) - 1;
            int64_t f1 = (int64_t)ceil(MAX(scopedStartSec, scopedEndSec) * useFps) + 1;
            NSMutableArray<NSNumber *> *toRemove = [NSMutableArray array];
            for (NSNumber *key in gFrameCache) {
                int64_t idx = key.longLongValue;
                if (idx >= f0 && idx <= f1) {
                    [toRemove addObject:key];
                } else {
                    AMCachedPreviewFrame *kept = gFrameCache[key];
                    if (kept) kept.generation = ng;
                }
            }
            for (NSNumber *key in toRemove) {
                AMCachedPreviewFrame *ev = gFrameCache[key];
                uint64_t sz = (uint64_t)ev.payload.length;
                gCacheBytesUsed = (gCacheBytesUsed > sz) ? (gCacheBytesUsed - sz) : 0;
                [gFrameCache removeObjectForKey:key];
            }
            clearedCount = (uint64_t)toRemove.count;
        }
        BOOL needFingerprintResolve = (!isPlaceholderItem &&
                                       dur > 0.1 &&
                                       rsz.width > 1.0 && rsz.height > 1.0 &&
                                       gActiveProjectFingerprint == nil &&
                                       !gSessionFingerprintResolveScheduled &&
                                       !gSessionEditedSinceBaseline &&
                                       gSessionFingerprintRetryCount < kAMMaxFingerprintAttemptsPerSession);
        uint64_t attemptSeqForFP = 0;
        if (needFingerprintResolve) {
            gSessionFingerprintResolveScheduled = YES;
            gSessionFingerprintRetryCount++;
            attemptSeqForFP = ++gSessionFingerprintAttemptSeq;
        }
        uint64_t baseGenForFP = gCacheGenerationLocked;
        os_unfair_lock_unlock(&gCacheLock);

        if (clearedCount > 0 || shouldClear) {
            AMEditorPerfFlushPendingScrub();
            if (clearedCount > 0) {
                atomic_fetch_add(&gStatInvalidatedFrames, clearedCount);
            }
            atomic_store(&gStatCacheBarLastCount, 0);
            AMEditorPerfUpdateCacheBarOnMain();
        }
        if (needFingerprintResolve && atomic_load(&gEditorActive) && !atomic_load(&gExportActive) && atomic_load(&gAppInForeground)) {
            AMEditorPerfScheduleProjectFingerprintAndRestore(
                item, vc, activeVCForFP, sessionID, baseGenForFP, attemptSeqForFP,
                atomic_load(&gAppForegroundEpoch), fps, dur, rsz);
        } else if (needFingerprintResolve) {
            os_unfair_lock_lock(&gCacheLock);
            if (gProjectSessionID == sessionID && gSessionFingerprintAttemptSeq == attemptSeqForFP && gActiveProjectFingerprint == nil) {
                gSessionFingerprintResolveScheduled = NO;
            }
            os_unfair_lock_unlock(&gCacheLock);
        }
        if (atomic_load(&gEditorActive) && !atomic_load(&gExportActive) && atomic_load(&gAppInForeground) &&
            !suppressIdlePreRender) {
            AMEditorPerfSchedulePreRenderAfterIdle(0.20);
        }
        return;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
}

static void hooked_AVPlayerLayer_setPlayer(id self, SEL _cmd, AVPlayer *player) {
    if (orig_AVPlayerLayer_setPlayer) orig_AVPlayerLayer_setPlayer(self, _cmd, player);
    if (!player || ![self isKindOfClass:CALayer.class]) return;
    uint64_t verifiedSessionID = 0;
    // 严格要求 AVPlayerLayer 位于当前活跃 ProjectEditVC.viewIfLoaded 子树内，杜绝旧工程或外部图层抢绑！
    if (AMEditorPerfLayerBelongsToActiveEditor((CALayer *)self, &verifiedSessionID) && verifiedSessionID != 0) {
        AMEditorPerfBindLiveItemForSession(player, player.currentItem, verifiedSessionID);
    }
}

static void AMEditorPerfExecuteBgRebuildResumeOnMain(AVPlayer * _Nullable player,
                                                     AVPlayerItem * _Nullable targetItem,
                                                     uint64_t expectedSeq,
                                                     uint64_t expectedSid,
                                                     uint64_t expectedFgEpoch,
                                                     float resumeRate,
                                                     double savedSec,
                                                     BOOL seekFinished,
                                                     BOOL fromFallback) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfExecuteBgRebuildResumeOnMain(
                player, targetItem, expectedSeq, expectedSid, expectedFgEpoch,
                resumeRate, savedSec, seekFinished, fromFallback);
        });
        return;
    }
    if (!player || !targetItem) return;
    if (!atomic_load(&gAppInForeground) ||
        atomic_load(&gAppForegroundEpoch) != expectedFgEpoch ||
        !atomic_load(&gEditorActive) ||
        atomic_load(&gExportActive) ||
        atomic_load(&gInteracting) ||
        atomic_load(&gEditingParameter) ||
        AMEditorPerfHasActiveUserGesture()) {
        return;
    }

    double curNow = CMTimeGetSeconds(player.currentTime);
    BOOL timeValid = isfinite(curNow) && curNow >= 0.0;
    BOOL timeNearTarget = timeValid &&
                          ((savedSec <= 0.10) ? (curNow <= 0.45) : (fabs(curNow - savedSec) <= 0.35));
    long itemStatusNow = 1;
    if ([targetItem respondsToSelector:@selector(status)]) {
        itemStatusNow = (long)((NSInteger (*)(id, SEL))objc_msgSend)(targetItem, @selector(status));
    }
    BOOL itemNotReadyTempZero = (!fromFallback &&
                                 seekFinished &&
                                 !timeNearTarget &&
                                 savedSec > 0.25 &&
                                 (!timeValid || curNow <= 0.05) &&
                                 itemStatusNow == 0);
    // 严格区分重建 seek 成功、被取消/失败（seekFinished==NO）与 220ms fallback：
    // 绝不将 seekFinished==NO 当作成功直接续播；若失败或位置偏离目标（含停在非零旧位置），
    // 仅允许同一重建链路下最多 1 次有界精确重定位，并在 completion==YES 且时间验证通过后才续播！
    BOOL needBoundedRetrySeek = (!fromFallback && !seekFinished) || !timeNearTarget;

    BOOL shouldResumeNow = NO;
    BOOL shouldWaitItemReady = NO;
    BOOL shouldIssueRetrySeek = NO;
    BOOL shouldAbort = NO;
    uint64_t retrySeq = 0;

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL stillValid = (expectedSeq == gBgRebuildResumeSeq) &&
                      (gActiveProjectSessionID == expectedSid) &&
                      (gLiveBoundSessionID == expectedSid) &&
                      (player == gLivePlayer) &&
                      (targetItem == gLivePlayerItem) &&
                      (player.currentItem == targetItem) &&
                      gUserWantsPlaying &&
                      (!fromFallback || !gBgRebuildSeekIntercepted);
    if (stillValid) {
        if (player.rate >= 0.01f) {
            // 已经处于播放态：干净消费令牌，无需重复触发
            AMEditorPerfCancelPendingBgRebuildResumeLocked();
        } else if (itemNotReadyTempZero && gBgRebuildStatusWaitCount < 3) {
            // v16: 新 AVPlayerItem 尚处于 status=Unknown(0) 临时读回 0.00，先有界等待就绪再核验，避免误发 288ms retry seek！
            gBgRebuildStatusWaitCount++;
            shouldWaitItemReady = YES;
        } else if (needBoundedRetrySeek) {
            if (gBgRebuildSeekRetryCount < 1 && isfinite(savedSec) && savedSec >= 0.0) {
                gBgRebuildSeekRetryCount++;
                gBgRebuildStatusWaitCount = 0;
                gBgRebuildAwaitingSeek = NO;
                gBgRebuildSeekIntercepted = YES;
                gBgRebuildTargetItem = targetItem;
                gBgRebuildTargetSec = savedSec;
                retrySeq = ++gBgRebuildResumeSeq;
                shouldIssueRetrySeek = YES;
            } else {
                // 有界重定位已耗尽仍失败或时间仍错位：彻底中止并撤回自动续播意图，绝不错位开播！
                AMEditorPerfCancelPendingBgRebuildResumeLocked();
                gUserWantsPlaying = NO;
                gLastLivePlayRate = 0.0f;
                atomic_store(&gUserWantsPlayingFast, false);
                shouldAbort = YES;
            }
        } else {
            gBgRebuildAwaitingSeek = NO;
            gBgRebuildTargetItem = nil;
            gBgRebuildSeekRetryCount = 0;
            gBgRebuildStatusWaitCount = 0;
            ++gBgRebuildResumeSeq;
            gInternalAutoResuming = YES;
            shouldResumeNow = YES;
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (!stillValid) return;

    if (shouldWaitItemReady) {
        __weak AVPlayer *weakPlayer = player;
        __weak AVPlayerItem *weakItem = targetItem;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            AMEditorPerfExecuteBgRebuildResumeOnMain(
                weakPlayer, weakItem, expectedSeq, expectedSid, expectedFgEpoch,
                resumeRate, savedSec, YES, NO);
        });
        return;
    }

    if (shouldAbort) {
        AMEditorPerfTraceEvent(@"comp.bg_seek_abort",
                               [NSString stringWithFormat:@"saved=%.2f cur=%.2f fin=%d fb=%d",
                                savedSec, timeValid ? curNow : -1.0, seekFinished ? 1 : 0, fromFallback ? 1 : 0]);
        return;
    }

    if (shouldIssueRetrySeek) {
        AMEditorPerfTraceEvent(@"comp.bg_seek_retry",
                               [NSString stringWithFormat:@"saved=%.2f cur=%.2f fin=%d fb=%d",
                                savedSec, timeValid ? curNow : -1.0, seekFinished ? 1 : 0, fromFallback ? 1 : 0]);
        CMTime restoreT = CMTimeMakeWithSeconds(savedSec, 600);
        __weak AVPlayer *weakPlayer = player;
        __weak AVPlayerItem *weakItem = targetItem;
        void (^retryCompletion)(BOOL) = ^(BOOL retryFinished) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                AMEditorPerfExecuteBgRebuildResumeOnMain(
                    weakPlayer, weakItem, retrySeq, expectedSid, expectedFgEpoch,
                    resumeRate, savedSec, retryFinished, NO);
            });
        };
        os_unfair_lock_lock(&gLiveStateLock);
        gBgRebuildInternalSeeking = YES;
        os_unfair_lock_unlock(&gLiveStateLock);
        if (orig_AVPlayer_seekTolComp) {
            orig_AVPlayer_seekTolComp(player,
                                      @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                                      restoreT, kCMTimeZero, kCMTimeZero, retryCompletion);
        } else if (orig_AVPlayer_seekComp) {
            orig_AVPlayer_seekComp(player, @selector(seekToTime:completionHandler:), restoreT, retryCompletion);
        } else {
            [player seekToTime:restoreT
               toleranceBefore:kCMTimeZero
                toleranceAfter:kCMTimeZero
             completionHandler:retryCompletion];
        }
        os_unfair_lock_lock(&gLiveStateLock);
        gBgRebuildInternalSeeking = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }

    if (shouldResumeNow) {
        if (player.rate < 0.01f) {
            float targetRate = (isfinite(resumeRate) && resumeRate > 0.1f && resumeRate <= 4.0f) ? resumeRate : 1.0f;
            atomic_fetch_add(&gStatBgRebuildResumed, 1);
            [player setRate:targetRate];
            AMEditorPerfTraceEvent(@"comp.bg_resumed",
                                   [NSString stringWithFormat:@"saved=%.2f cur=%.2f fin=%d fb=%d rate=%.2f",
                                    savedSec, timeValid ? curNow : -1.0, seekFinished ? 1 : 0, fromFallback ? 1 : 0, targetRate]);
        }
        os_unfair_lock_lock(&gLiveStateLock);
        gInternalAutoResuming = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
}

static void hooked_AVPlayer_replaceItem(id self, SEL _cmd, AVPlayerItem *item) {
    AVPlayer *player = (AVPlayer *)self;
    AVPlayerItem *oldItem = player.currentItem;
    double curBefore = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(curBefore)) curBefore = -1.0;

    if (orig_AVPlayer_replaceItem) orig_AVPlayer_replaceItem(self, _cmd, item);
    if (!item) return;

    double curAfter = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(curAfter)) curAfter = -1.0;

    CFTimeInterval now = CACurrentMediaTime();
    uint64_t fgEpoch = atomic_load(&gAppForegroundEpoch);
    BOOL isMain = NSThread.isMainThread;
    BOOL matchedBgRebuild = NO;
    uint64_t resumeSeq = 0;
    uint64_t resumeSid = 0;
    float resumeRate = 1.0f;
    double savedSec = 0.0;
    int attemptNum = 0;

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isLive = (gLivePlayer != nil &&
                   gLivePlayer == self &&
                   gLiveBoundSessionID != 0 &&
                   gLiveBoundSessionID == gActiveProjectSessionID &&
                   AMEditorPerfGetOwnerSession(self) == gActiveProjectSessionID);
    uint64_t sid = isLive ? gLiveBoundSessionID : 0;
    if (isLive) {
        gLastReplaceItemAt = now;
        // 精确匹配 SceneComp.updateComp 后台串行队列（!isMain）发出的同线程 pause -> replaceCurrentItem 序列！
        // 若未匹配（或非同线程、超时、用户已暂停/拖动/切后台/达有界上限），绝不触发续播。
        BOOL candValid = !isMain &&
                         gBgPauseCandidateActive &&
                         pthread_equal(pthread_self(), gBgPauseThread) &&
                         (now - gBgPauseAt <= 0.25) &&
                         (gBgPauseSessionID == sid) &&
                         (gBgPauseFgEpoch == fgEpoch) &&
                         atomic_load(&gAppInForeground) &&
                         atomic_load(&gEditorActive) &&
                         !atomic_load(&gExportActive) &&
                         !atomic_load(&gInteracting) &&
                         !atomic_load(&gEditingParameter);
        double candSec = gBgPausePlayheadSec;
        float candRate = gBgPauseOrigRate;
        gBgPauseCandidateActive = NO;

        if (candValid) {
            if (gConsecutiveBgRebuildResumes == 0 || gBgRebuildWindowAnchorSec < 0.0) {
                gBgRebuildWindowAnchorSec = candSec;
            } else if ((candSec - gBgRebuildWindowAnchorSec) >= 1.0) {
                gConsecutiveBgRebuildResumes = 0;
                gBgRebuildWindowAnchorSec = candSec;
            }
            if (gConsecutiveBgRebuildResumes < 6) {
                matchedBgRebuild = YES;
                resumeSeq = ++gBgRebuildResumeSeq;
                gBgRebuildAwaitingSeek = YES;
                gBgRebuildSeekIntercepted = NO;
                gBgRebuildSeekRetryCount = 0;
                gBgRebuildTargetItem = item;
                gBgRebuildTargetSec = candSec;
                gBgRebuildResumeRate = (candRate > 0.1f && candRate <= 4.0f) ? candRate : 1.0f;
                gBgRebuildSessionID = sid;
                gBgRebuildFgEpoch = fgEpoch;
                gBgRebuildOriginThread = pthread_self();
                gBgRebuildHasOriginThread = YES;
                gBgRebuildMatchedAt = now;
                gLastBgRebuildPlayheadSec = candSec;
                gConsecutiveBgRebuildResumes++;
                attemptNum = gConsecutiveBgRebuildResumes;
                gUserWantsPlaying = YES;
                atomic_store(&gUserWantsPlayingFast, true);
                AMEditorPerfClearWaitingPreRenderLocked();
                ++gPreRenderScheduleSeq;
                resumeSid = sid;
                resumeRate = gBgRebuildResumeRate;
                savedSec = candSec;
            }
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (isLive && sid != 0) {
        AMEditorPerfBindLiveItemForSession((AVPlayer *)self, item, sid);
        AMEditorPerfTraceEvent(@"item.replace",
                               [NSString stringWithFormat:@"main=%d bgMatch=%d saved=%.2f pre=%.2f post=%.2f same=%d att=%d",
                                isMain ? 1 : 0, matchedBgRebuild ? 1 : 0, savedSec, curBefore, curAfter,
                                (oldItem == item) ? 1 : 0, attemptNum]);
        if (matchedBgRebuild) {
            __weak AVPlayer *weakPlayer = (AVPlayer *)self;
            __weak AVPlayerItem *weakItem = item;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 220 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                AMEditorPerfExecuteBgRebuildResumeOnMain(
                    weakPlayer, weakItem, resumeSeq, resumeSid, fgEpoch, resumeRate, savedSec, NO, YES);
            });
        }
    }
}

// MARK: - [GEMINI-AUDIT-06] 严格受控的缓冲枯竭续播（绝不撤销外部暂停，按真实播放时间前进判定健康恢复）

static void AMEditorPerfAttemptAutoResumeOnStall(AVPlayer *player, AVPlayerItem *item) {
    if (!player || !item) return;
    if (!atomic_load(&gAppInForeground) || !atomic_load(&gEditorActive) ||
        atomic_load(&gExportActive) || atomic_load(&gInteracting)) {
        return;
    }

    os_unfair_lock_lock(&gCacheLock);
    double dur = gCachedDurationSec;
    os_unfair_lock_unlock(&gCacheLock);
    double cur = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(cur) || (dur > 0.2 && cur >= dur - 0.18)) {
        os_unfair_lock_lock(&gLiveStateLock);
        gUserWantsPlaying = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    os_unfair_lock_lock(&gLiveStateLock);
    // 仅当 currentTime 相对上次卡顿点真实向前推进了至少 1.0 秒（确认已脱离卡顿区恢复健康播放），才清零重试次数！
    // 若在原地反复卡顿（无进展，哪怕距最初播放已超过数秒），绝不清零，第 4 次 stall 严格停止自动续播！
    if (gUserWantsPlaying && gLastStallPlayheadSec >= 0.0 && (cur - gLastStallPlayheadSec) >= 1.0) {
        gConsecutiveAutoResumes = 0;
    }
    BOOL eligible = (player == gLivePlayer) &&
                    (item == gLivePlayerItem) &&
                    gUserWantsPlaying &&
                    (now - gLastAutoResumeAt >= 0.30) &&
                    (gConsecutiveAutoResumes < 3);
    if (eligible) {
        gLastAutoResumeAt = now;
        gConsecutiveAutoResumes++;
        gLastStallPlayheadSec = cur;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!eligible) {
        AMEditorPerfTraceEvent(@"stall.ignored",
                               [NSString stringWithFormat:@"resumes=%d cur=%.2f", gConsecutiveAutoResumes, cur]);
        return;
    }
    AMEditorPerfTraceEvent(@"stall.resume_sched",
                           [NSString stringWithFormat:@"attempt=%d cur=%.2f", gConsecutiveAutoResumes, cur]);

    uint64_t fgEpoch = atomic_load(&gAppForegroundEpoch);
    __weak AVPlayer *weakPlayer = player;
    __weak AVPlayerItem *weakItem = item;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        AVPlayer *p = weakPlayer;
        AVPlayerItem *it = weakItem;
        if (!p || !it) return;
        if (!atomic_load(&gAppInForeground) ||
            atomic_load(&gAppForegroundEpoch) != fgEpoch ||
            !atomic_load(&gEditorActive) ||
            atomic_load(&gExportActive) ||
            atomic_load(&gInteracting)) {
            return;
        }
        os_unfair_lock_lock(&gLiveStateLock);
        BOOL stillValid = (p == gLivePlayer) && (it == gLivePlayerItem) &&
                          (p.currentItem == it) && gUserWantsPlaying;
        if (stillValid) {
            gInternalAutoResuming = YES;
        }
        os_unfair_lock_unlock(&gLiveStateLock);
        if (!stillValid) return;

        if (p.rate < 0.01f) {
            atomic_fetch_add(&gStatStallRecovered, 1);
            [p play];
            AMEditorPerfTraceEvent(@"stall.resumed", nil);
        }
        os_unfair_lock_lock(&gLiveStateLock);
        gInternalAutoResuming = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
    });
}

static void hooked_AVPlayer_setRate(id self, SEL _cmd, float rate) {
    BOOL wasDraftAtPause = NO;
    BOOL isMain = NSThread.isMainThread;
    BOOL isBgPauseCandidate = NO;
    float prevRate = [(AVPlayer *)self rate];
    double curSecBefore = CMTimeGetSeconds([(AVPlayer *)self currentTime]);
    if (!isfinite(curSecBefore) || curSecBefore < 0.0) curSecBefore = gLastKnownPlayheadSec;

    os_unfair_lock_lock(&gCacheLock);
    double cachedDur = gCachedDurationSec;
    double cachedFPS = (gCachedFPS > 1.0) ? gCachedFPS : 30.0;
    uint64_t cachedSid = gProjectSessionID;
    NSUInteger cachedEffectCount = gActiveProjectEffectCount;
    os_unfair_lock_unlock(&gCacheLock);

    double startFwdHitRatio = 0.0;
    int64_t readyFrames = 0;
    if (rate > 0.01f && cachedSid != 0) {
        int64_t startCurFrame = llround(MAX(0.0, curSecBefore) * cachedFPS);
        startFwdHitRatio = AMEditorPerfForwardCacheHitRatio(cachedSid, startCurFrame, AMEditorPerfPlayWindowFrames(cachedFPS));
        readyFrames = AMEditorPerfContiguousNativeCount(cachedSid, startCurFrame, 360);
    }

    CFTimeInterval now = CACurrentMediaTime();
    uint64_t fgEpoch = atomic_load(&gAppForegroundEpoch);

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isLive = (gLivePlayer == self);
    BOOL isInternalResume = gInternalAutoResuming;
    if (isLive) {
        if (rate > 0.01f) {
            gUserWantsPlaying = YES;
            gLastLivePlayRate = rate;
            atomic_store(&gUserWantsPlayingFast, true);
            atomic_store(&gConsecutivePreviewFrameErrors, 0);
            AMEditorPerfClearWaitingPreRenderLocked();
            ++gPreRenderScheduleSeq;
            if (!isInternalResume) {
                // 仅在真实用户主动点播放时重置连续续播计数与上次卡顿/重建锚点
                gConsecutiveAutoResumes = 0;
                gLastStallPlayheadSec = -1.0;
                gConsecutiveBgRebuildResumes = 0;
                gLastBgRebuildPlayheadSec = -1.0;
                gBgRebuildWindowAnchorSec = -1.0;
                AMEditorPerfCancelPendingBgRebuildResumeLocked();
            }
        } else {
            // [GEMINI-AUDIT-06] 尊重所有真实用户/外设/切后台/片尾暂停！
            // 仅当调用来自非主线程（SceneComp.updateComp 后台串行队列）且此时正处于无触控播放中且远离片尾时，
            // 记录极短命候选指纹等待同线程紧接的 replaceCurrentItemWithPlayerItem:；若无紧接换项则绝不续播！
            BOOL wasActivelyPlaying = gUserWantsPlaying &&
                (prevRate > 0.01f || gLastLivePlayRate > 0.01f || gBgRebuildTargetItem != nil);
            float carryRate = (prevRate > 0.01f) ? prevRate :
                ((gLastLivePlayRate > 0.01f) ? gLastLivePlayRate :
                 ((gBgRebuildResumeRate > 0.1f) ? gBgRebuildResumeRate : 1.0f));
            BOOL awayFromEnd = !(cachedDur > 0.25 && curSecBefore >= cachedDur - 0.25);
            if (!isMain &&
                wasActivelyPlaying &&
                awayFromEnd &&
                atomic_load(&gAppInForeground) &&
                atomic_load(&gEditorActive) &&
                !atomic_load(&gExportActive) &&
                !atomic_load(&gInteracting) &&
                !atomic_load(&gEditingParameter) &&
                (now - gLastExplicitEditAt >= 0.30) &&
                gLiveBoundSessionID != 0 &&
                gLiveBoundSessionID == gActiveProjectSessionID) {
                isBgPauseCandidate = YES;
                gBgPauseCandidateActive = YES;
                gBgPauseThread = pthread_self();
                gBgPauseAt = now;
                gBgPausePlayheadSec = curSecBefore;
                gBgPauseOrigRate = carryRate;
                gBgPauseSessionID = gLiveBoundSessionID;
                gBgPauseFgEpoch = fgEpoch;
            } else {
                AMEditorPerfCancelPendingBgRebuildResumeLocked();
                gConsecutiveBgRebuildResumes = 0;
                gLastBgRebuildPlayheadSec = -1.0;
                gBgRebuildWindowAnchorSec = -1.0;
            }
            gUserWantsPlaying = NO;
            gLastLivePlayRate = 0.0f;
            atomic_store(&gUserWantsPlayingFast, false);
            gConsecutiveAutoResumes = 0;
            gLastStallPlayheadSec = -1.0;
            wasDraftAtPause = gDraftModeActive;
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (isLive && rate > 0.01f) {
        AMEditorPerfCancelPreRender();
        // [GEMINI-AUDIT-08] 拖动结束后立刻开播时，只要真实手势已结束，立即清零交互标记并释放滞留单槽！
        if (!AMEditorPerfHasActiveUserGesture()) {
            os_unfair_lock_lock(&gLiveStateLock);
            ++gDraftRestoreSeq;
            os_unfair_lock_unlock(&gLiveStateLock);
            atomic_store(&gInteracting, false);
            atomic_store(&gTimelineFastScrolling, false);
            AMEditorPerfDrainPendingScrubIfIdle();
        }
        AMEditorPerfRequestRestoreFullResolution(NO);
        AMEditorPerfTraceEvent(@"play.start",
                               [NSString stringWithFormat:@"rate=%.2f internal=%d adapt=%.2f fwd=%.2f fx=%lu ready=%lld",
                                rate, isInternalResume ? 1 : 0, 1.0,
                                startFwdHitRatio, (unsigned long)cachedEffectCount, (long long)readyFrames]);
    }

    if (orig_AVPlayer_setRate) orig_AVPlayer_setRate(self, _cmd, rate);

    if (isLive && rate <= 0.01f && atomic_load(&gEditorActive) && atomic_load(&gAppInForeground)) {
        CMTime t = [(AVPlayer *)self currentTime];
        double sec = CMTimeGetSeconds(t);
        if (isfinite(sec) && sec >= 0) gLastKnownPlayheadSec = sec;
        if (isBgPauseCandidate) {
            // 后台候选暂停极可能微秒后即跟随 SceneComp.updateComp 的 replaceCurrentItemWithPlayerItem:：
            // 延后 80ms 复核，仅当未发生换项续播时才恢复原画与空闲预渲染，彻底杜绝抢发 seekToTime:0.00！
            __weak AVPlayer *weakP = (AVPlayer *)self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                AVPlayer *p = weakP;
                if (!p || !atomic_load(&gEditorActive) || !atomic_load(&gAppInForeground)) return;
                os_unfair_lock_lock(&gLiveStateLock);
                gBgPauseCandidateActive = NO;
                BOOL stillPausedWithoutRebuild = (p == gLivePlayer) && !gUserWantsPlaying && !gBgRebuildAwaitingSeek;
                BOOL needRestore = stillPausedWithoutRebuild && gDraftModeActive && !atomic_load(&gInteracting);
                os_unfair_lock_unlock(&gLiveStateLock);
                if (needRestore && p.rate < 0.01f) {
                    AMEditorPerfRequestRestoreFullResolution(YES);
                }
                if (stillPausedWithoutRebuild && p.rate < 0.01f) {
                    AMEditorPerfFlushDeferredDurationLoads(@"bg_pause_settled");
                    AMEditorPerfSchedulePreRenderAfterIdle(0.22);
                }
            });
        } else {
            // 主线程/常规暂停：先有序归还播放期延迟的本地资产 duration 回调，再按需恢复原画与空闲预渲染！
            AMEditorPerfFlushDeferredDurationLoads(@"pause");
            if (wasDraftAtPause && !atomic_load(&gInteracting)) {
                AMEditorPerfRequestRestoreFullResolution(YES);
            }
            AMEditorPerfSchedulePreRenderAfterIdle(0.22);
        }
        AMEditorPerfTraceEvent(@"play.pause",
                               [NSString stringWithFormat:@"wasDraft=%d main=%d bgCand=%d pr=%.2f",
                                wasDraftAtPause ? 1 : 0, isMain ? 1 : 0, isBgPauseCandidate ? 1 : 0, prevRate]);
    }
}

// MARK: - 丝滑时间线 Scrubbing（cancelPendingSeeks 取消积压 GOP 解码 + 动态容差）

static BOOL AMEditorPerfPrepareScrubSeek(AVPlayer *player, CMTime time, CMTime *tolOut) {
    if (!atomic_load(&gInteracting) || !atomic_load(&gEditorActive) || player.rate >= 0.01f) {
        return NO;
    }
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isLive = (gLivePlayer == player);
    AVPlayerItem *item = gLivePlayerItem;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!isLive) return NO;

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    double fps = (gCachedFPS > 1.0) ? gCachedFPS : 30.0;
    os_unfair_lock_unlock(&gCacheLock);

    double sec = CMTimeGetSeconds(time);
    int64_t fIdx = (isfinite(sec) && sec >= 0.0) ? llround(sec * fps) : -1;
    BOOL cached = (fIdx >= 0) && (AMEditorPerfLookupFrame(sid, fIdx, atomic_load(&gTimelineFastScrolling) ? 3 : 0) != nil);

    CFTimeInterval now = CACurrentMediaTime();
    if (item && (now - gLastScrubSeekAt) >= 0.010) {
        gLastScrubSeekAt = now;
        // 取消 AVPlayerItem 内部尚未完成的过时 GOP 解码请求，确保最新手指位置优先响应！
        [item cancelPendingSeeks];
        atomic_fetch_add(&gStatCancelledScrub, 1);
    }
    if (tolOut) {
        *tolOut = cached ? kCMTimeZero : CMTimeMake(1, 24);
    }
    return YES;
}

static void (^ _Nullable AMEditorPerfWrapSeekCompletionIfBgRebuild(AVPlayer *player,
                                                                   CMTime time,
                                                                   void (^ _Nullable completionHandler)(BOOL)))(BOOL) {
    // Build 865 SceneComp.updateComp (0x21cdd4) 首次重建定位严格来源门禁：
    // 1) 仅由 seekToTime:completionHandler:（api=sc）发起，且必带非空 completionHandler (0x21eca4)；
    // 2) 必须在与 pause -> replaceCurrentItem 同一条后台串行线程 (!isMainThread) 紧随触发（<= 0.15s）；
    // 3) 目标时间有效、贴近换项前播放头（<= 0.50s）且拒绝把远离起点的外部 seek(0) 误认领为重建定位；
    // 4) 会话、前台纪元、目标 item、非交互/非导出状态完全匹配。
    // 任何不满足门禁的外部带回调 seek 一律返回 nil，立即交由 AMEditorPerfOnExternalSeekObserved 作废旧恢复！
    if (!player || !completionHandler || NSThread.isMainThread) return nil;
    double seekTargetSec = CMTimeGetSeconds(time);
    if (!isfinite(seekTargetSec) || seekTargetSec < 0.0) return nil;

    CFTimeInterval now = CACurrentMediaTime();
    uint64_t curFgEpoch = atomic_load(&gAppForegroundEpoch);
    BOOL shouldWrap = NO;
    uint64_t resumeSeq = 0;
    uint64_t resumeSid = 0;
    uint64_t resumeFgEpoch = 0;
    float resumeRate = 1.0f;
    double savedSec = 0.0;
    AVPlayerItem *targetItem = nil;

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL nearSavedTarget = (fabs(seekTargetSec - gBgRebuildTargetSec) <= 0.50) &&
                           !(seekTargetSec < 0.05 && gBgRebuildTargetSec > 0.15);
    if (gLivePlayer == player &&
        gBgRebuildAwaitingSeek &&
        gBgRebuildHasOriginThread &&
        pthread_equal(pthread_self(), gBgRebuildOriginThread) &&
        (now - gBgRebuildMatchedAt >= 0.0) &&
        (now - gBgRebuildMatchedAt <= 0.15) &&
        gBgRebuildTargetItem != nil &&
        gBgRebuildTargetItem == gLivePlayerItem &&
        player.currentItem == gBgRebuildTargetItem &&
        gBgRebuildSessionID != 0 &&
        gBgRebuildSessionID == gActiveProjectSessionID &&
        gBgRebuildSessionID == gLiveBoundSessionID &&
        gBgRebuildFgEpoch == curFgEpoch &&
        atomic_load(&gAppInForeground) &&
        atomic_load(&gEditorActive) &&
        !atomic_load(&gExportActive) &&
        !atomic_load(&gInteracting) &&
        !atomic_load(&gEditingParameter) &&
        nearSavedTarget) {
        shouldWrap = YES;
        gBgRebuildAwaitingSeek = NO;
        gBgRebuildSeekIntercepted = YES;
        gBgRebuildTargetSec = seekTargetSec;
        resumeSeq = gBgRebuildResumeSeq;
        resumeSid = gBgRebuildSessionID;
        resumeFgEpoch = gBgRebuildFgEpoch;
        resumeRate = gBgRebuildResumeRate;
        savedSec = seekTargetSec;
        targetItem = gBgRebuildTargetItem;
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (!shouldWrap) return nil;

    __weak AVPlayer *weakPlayer = player;
    __weak AVPlayerItem *weakItem = targetItem;
    void (^origHandler)(BOOL) = [completionHandler copy];
    return ^(BOOL finished) {
        BOOL enteredOrigCompGuard = NO;
        if (origHandler) {
            os_unfair_lock_lock(&gLiveStateLock);
            if (gBgRebuildResumeSeq == resumeSeq &&
                gBgRebuildTargetItem != nil &&
                gBgRebuildTargetItem == weakItem &&
                gLivePlayer == weakPlayer) {
                gBgRebuildInOrigCompletion = YES;
                gBgRebuildOrigCompletionThread = pthread_self();
                enteredOrigCompGuard = YES;
            }
            os_unfair_lock_unlock(&gLiveStateLock);
            @try {
                origHandler(finished);
            } @finally {
                if (enteredOrigCompGuard) {
                    os_unfair_lock_lock(&gLiveStateLock);
                    if (gBgRebuildInOrigCompletion && pthread_equal(pthread_self(), gBgRebuildOrigCompletionThread)) {
                        gBgRebuildInOrigCompletion = NO;
                    }
                    os_unfair_lock_unlock(&gLiveStateLock);
                }
            }
        }
        double effectiveSavedSec = savedSec;
        BOOL stillAlive = NO;
        os_unfair_lock_lock(&gLiveStateLock);
        if (gBgRebuildResumeSeq == resumeSeq &&
            gBgRebuildTargetItem != nil &&
            gBgRebuildTargetItem == weakItem) {
            stillAlive = YES;
            if (isfinite(gBgRebuildTargetSec) && gBgRebuildTargetSec >= 0.0) {
                effectiveSavedSec = gBgRebuildTargetSec;
            }
        }
        os_unfair_lock_unlock(&gLiveStateLock);
        double curAtCb = weakPlayer ? CMTimeGetSeconds(weakPlayer.currentTime) : -1.0;
        if (!isfinite(curAtCb)) curAtCb = -1.0;
        AMEditorPerfTraceEvent(@"comp.bg_seek_cb",
                               [NSString stringWithFormat:@"fin=%d cur=%.2f saved=%.2f alive=%d main=%d",
                                finished ? 1 : 0, curAtCb, effectiveSavedSec,
                                stillAlive ? 1 : 0, NSThread.isMainThread ? 1 : 0]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            AMEditorPerfExecuteBgRebuildResumeOnMain(
                weakPlayer, weakItem, resumeSeq, resumeSid, resumeFgEpoch,
                resumeRate, effectiveSavedSec, finished, NO);
        });
    };
}

static void AMEditorPerfTraceLiveSeek(AVPlayer *player, NSString *apiTag, CMTime time, BOOL bgWrapped, BOOL bgSnap) {
    if (!player || !atomic_load(&gEditorActive)) return;
    double targetSec = CMTimeGetSeconds(time);
    if (!isfinite(targetSec)) targetSec = -1.0;
    BOOL interacting = atomic_load(&gInteracting);
    CFTimeInterval now = CACurrentMediaTime();

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isLive = (gLivePlayer == player);
    BOOL shouldLog = NO;
    if (isLive) {
        // 非拖动时全量记录每一次 seek（含 seek(0) 现场取证）；高速拖动时仅记录 seek(0) 或每 0.25s 采样一次避免刷爆日志
        if (!interacting || targetSec < 0.05 || (now - gLastSeekTraceAt >= 0.25)) {
            gLastSeekTraceAt = now;
            shouldLog = YES;
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!shouldLog) return;

    double curBefore = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(curBefore)) curBefore = -1.0;
    AMEditorPerfTraceEvent(@"player.seek",
                           [NSString stringWithFormat:@"api=%@ to=%.2f pre=%.2f main=%d bgW=%d%@",
                            apiTag ?: @"?", targetSec, curBefore, NSThread.isMainThread ? 1 : 0,
                            bgWrapped ? 1 : 0, bgSnap ? @" snap=1" : @""]);
}

static BOOL AMEditorPerfOnExternalSeekObserved(AVPlayer *player, CMTime time) {
    if (!player) return NO;
    double targetSec = CMTimeGetSeconds(time);
    BOOL snappedByOrigCompletion = NO;
    os_unfair_lock_lock(&gLiveStateLock);
    if (gLivePlayer == player && !gBgRebuildInternalSeeking &&
        (gBgRebuildAwaitingSeek || gBgRebuildTargetItem != nil)) {
        BOOL isOrigCompFrameSnap = gBgRebuildInOrigCompletion &&
                                   pthread_equal(pthread_self(), gBgRebuildOrigCompletionThread) &&
                                   !gBgRebuildAwaitingSeek &&
                                   gBgRebuildTargetItem != nil &&
                                   isfinite(targetSec) && targetSec >= 0.0 &&
                                   fabs(targetSec - gBgRebuildTargetSec) <= 0.50;
        if (isOrigCompFrameSnap) {
            // 原生 SceneComp seek completion (0x21eca4 -> 0x213160) 内部同线程帧对齐 seek（如 3.89 -> 3.87）：
            // 更新精确对齐目标时间并保留续播令牌，绝不误判为外部抢占！
            gBgRebuildTargetSec = targetSec;
            snappedByOrigCompletion = YES;
        } else {
            // 外部发起新的 seek 抢占（含并发跨线程 seek 或跨区间跳变 > 0.50s）：
            // 立即作废正在等待或重定位中的后台重建续播令牌，尊重最新定位意图！
            AMEditorPerfCancelPendingBgRebuildResumeLocked();
            if (player.rate < 0.01f) {
                gUserWantsPlaying = NO;
                gLastLivePlayRate = 0.0f;
                atomic_store(&gUserWantsPlayingFast, false);
            }
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    return snappedByOrigCompletion;
}

static void hooked_AVPlayer_seek(id self, SEL _cmd, CMTime time) {
    BOOL bgSnap = AMEditorPerfOnExternalSeekObserved((AVPlayer *)self, time);
    AMEditorPerfTraceLiveSeek((AVPlayer *)self, @"s0", time, NO, bgSnap);
    if (orig_AVPlayer_seek) {
        orig_AVPlayer_seek(self, _cmd, time);
    }
}

static void hooked_AVPlayer_seekComp(id self, SEL _cmd, CMTime time, void (^completionHandler)(BOOL)) {
    void (^wrapped)(BOOL) = AMEditorPerfWrapSeekCompletionIfBgRebuild((AVPlayer *)self, time, completionHandler);
    BOOL bgSnap = NO;
    if (!wrapped) {
        bgSnap = AMEditorPerfOnExternalSeekObserved((AVPlayer *)self, time);
    }
    AMEditorPerfTraceLiveSeek((AVPlayer *)self, @"sc", time, wrapped != nil, bgSnap);
    if (orig_AVPlayer_seekComp) {
        orig_AVPlayer_seekComp(self, _cmd, time, wrapped ?: completionHandler);
    }
}

static void hooked_AVPlayer_seekTol(id self, SEL _cmd, CMTime time, CMTime tolBefore, CMTime tolAfter) {
    AVPlayer *player = (AVPlayer *)self;
    BOOL bgSnap = AMEditorPerfOnExternalSeekObserved(player, time);
    AMEditorPerfTraceLiveSeek(player, @"st", time, NO, bgSnap);
    if (CMTIME_COMPARE_INLINE(tolBefore, ==, kCMTimeZero) &&
        CMTIME_COMPARE_INLINE(tolAfter, ==, kCMTimeZero)) {
        CMTime scrubTol = kCMTimeZero;
        if (AMEditorPerfPrepareScrubSeek(player, time, &scrubTol)) {
            if (orig_AVPlayer_seekTol) orig_AVPlayer_seekTol(self, _cmd, time, scrubTol, scrubTol);
            return;
        }
    }
    if (orig_AVPlayer_seekTol) orig_AVPlayer_seekTol(self, _cmd, time, tolBefore, tolAfter);
}

static void hooked_AVPlayer_seekTolComp(id self, SEL _cmd, CMTime time, CMTime tolBefore, CMTime tolAfter,
                                        void (^completionHandler)(BOOL)) {
    AVPlayer *player = (AVPlayer *)self;
    // Build 865 SceneComp.updateComp 从不通过 seekToTime:toleranceBefore:toleranceAfter:completionHandler: 发起首次重建 seek；
    // 该 API 直接走外部定位/同回调帧对齐校验，杜绝外部带容差回调 seek 抢占认领 gBgRebuildAwaitingSeek！
    BOOL bgSnap = AMEditorPerfOnExternalSeekObserved(player, time);
    AMEditorPerfTraceLiveSeek(player, @"stc", time, NO, bgSnap);
    if (!bgSnap &&
        CMTIME_COMPARE_INLINE(tolBefore, ==, kCMTimeZero) &&
        CMTIME_COMPARE_INLINE(tolAfter, ==, kCMTimeZero)) {
        CMTime scrubTol = kCMTimeZero;
        if (AMEditorPerfPrepareScrubSeek(player, time, &scrubTol)) {
            if (orig_AVPlayer_seekTolComp) {
                orig_AVPlayer_seekTolComp(self, _cmd, time, scrubTol, scrubTol, completionHandler);
            }
            return;
        }
    }
    if (orig_AVPlayer_seekTolComp) {
        orig_AVPlayer_seekTolComp(self, _cmd, time, tolBefore, tolAfter, completionHandler);
    }
}

static void hooked_AVPlayerItem_setVideoComp(id self, SEL _cmd, AVVideoComposition *comp) {
    if (orig_AVPlayerItem_setVideoComp) orig_AVPlayerItem_setVideoComp(self, _cmd, comp);
    if (!comp) return;
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isInternal = gInternalCompSwap;
    BOOL isLive = (!isInternal &&
                   gLiveBoundSessionID != 0 &&
                   gLiveBoundSessionID == gActiveProjectSessionID &&
                   (gLivePlayerItem == self || (gLivePlayer && gLivePlayer.currentItem == self)) &&
                   AMEditorPerfGetOwnerSession(self) == gActiveProjectSessionID);
    AVPlayer *player = gLivePlayer;
    uint64_t sid = isLive ? gLiveBoundSessionID : 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (isLive && sid != 0) {
        AMEditorPerfBindLiveItemForSession(player, (AVPlayerItem *)self, sid);
        AMEditorPerfTraceEvent(@"item.set_comp",
                               [NSString stringWithFormat:@"main=%d rs=%.2f",
                                NSThread.isMainThread ? 1 : 0, comp.renderScale]);
    }
}

// MARK: - v16 根治播放/拖动期 VideoManager 本地 file:// duration 触发的无意义 SceneComp 整项重建

static void AMEditorPerfFlushDeferredDurationLoads(NSString *reason) {
    NSArray<AMDeferredDurationLoad *> *toRun = nil;
    os_unfair_lock_lock(&gLiveStateLock);
    if (gDeferredDurationLoads.count > 0) {
        toRun = [gDeferredDurationLoads copy];
        [gDeferredDurationLoads removeAllObjects];
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!toRun.count) return;

    AMEditorPerfTraceEvent(@"vm.flush_duration",
                           [NSString stringWithFormat:@"cnt=%lu reason=%@",
                            (unsigned long)toRun.count, reason ?: @"?"]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        for (AMDeferredDurationLoad *item in toRun) {
            if (item.handler) {
                @try {
                    item.handler();
                } @catch (__unused NSException *ex) {
                }
            }
        }
    });
}

static void hooked_AVURLAsset_loadValuesAsync(id self,
                                              SEL _cmd,
                                              NSArray<NSString *> *keys,
                                              void (^completionHandler)(void)) {
    if (!orig_AVURLAsset_loadValuesAsync) return;
    if (!completionHandler ||
        !atomic_load(&gEditorActive) ||
        atomic_load(&gExportActive) ||
        !atomic_load(&gAppInForeground)) {
        orig_AVURLAsset_loadValuesAsync(self, _cmd, keys, completionHandler);
        return;
    }

    // 精准匹配 Build 865 VideoManager (0x4494b0)：仅针对本地 file:// AVURLAsset 的单键 @[@"duration"] 异步查询！
    // 绝不拦截 PHAsset / 网络流 / 多键 / tracks / readable / 导出器或非播放非拖动期的正常加载。
    BOOL isSingleDurationKey = ([keys isKindOfClass:NSArray.class] &&
                                keys.count == 1 &&
                                [keys.firstObject isKindOfClass:NSString.class] &&
                                [keys.firstObject isEqualToString:@"duration"]);
    NSURL *assetURL = nil;
    if (isSingleDurationKey && [self isKindOfClass:AVURLAsset.class] && [self respondsToSelector:@selector(URL)]) {
        id u = ((id (*)(id, SEL))objc_msgSend)(self, @selector(URL));
        if ([u isKindOfClass:NSURL.class]) assetURL = (NSURL *)u;
    }
    if (!isSingleDurationKey || !assetURL || !assetURL.isFileURL) {
        orig_AVURLAsset_loadValuesAsync(self, _cmd, keys, completionHandler);
        return;
    }

    uint64_t capturedSid = 0;
    BOOL shouldWrap = NO;
    os_unfair_lock_lock(&gLiveStateLock);
    if (gLiveBoundSessionID != 0 &&
        gLiveBoundSessionID == gActiveProjectSessionID &&
        (gUserWantsPlaying || (gLivePlayer && gLivePlayer.rate >= 0.01f) || atomic_load(&gInteracting))) {
        capturedSid = gLiveBoundSessionID;
        shouldWrap = YES;
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (!shouldWrap) {
        orig_AVURLAsset_loadValuesAsync(self, _cmd, keys, completionHandler);
        return;
    }

    NSString *fname = assetURL.lastPathComponent ?: @"?";
    void (^copiedHandler)(void) = [completionHandler copy];
    void (^wrapped)(void) = ^{
        BOOL deferNow = NO;
        NSUInteger qCount = 0;
        AMDeferredDurationLoad *evicted = nil;

        os_unfair_lock_lock(&gLiveStateLock);
        BOOL stillPlayingOrScrubbing = atomic_load(&gEditorActive) &&
                                       !atomic_load(&gExportActive) &&
                                       atomic_load(&gAppInForeground) &&
                                       (gLiveBoundSessionID != 0) &&
                                       (gLiveBoundSessionID == gActiveProjectSessionID) &&
                                       (gLiveBoundSessionID == capturedSid) &&
                                       (gUserWantsPlaying || (gLivePlayer && gLivePlayer.rate >= 0.01f) || atomic_load(&gInteracting));
        if (stillPlayingOrScrubbing) {
            if (!gDeferredDurationLoads) {
                gDeferredDurationLoads = [NSMutableArray arrayWithCapacity:16];
            }
            if (gDeferredDurationLoads.count >= kAMMaxDeferredDurationLoads) {
                evicted = gDeferredDurationLoads.firstObject;
                [gDeferredDurationLoads removeObjectAtIndex:0];
            }
            AMDeferredDurationLoad *entry = [AMDeferredDurationLoad new];
            entry.handler = copiedHandler;
            entry.sessionID = capturedSid;
            entry.filename = fname;
            [gDeferredDurationLoads addObject:entry];
            qCount = gDeferredDurationLoads.count;
            deferNow = YES;
        }
        os_unfair_lock_unlock(&gLiveStateLock);

        if (evicted && evicted.handler) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), evicted.handler);
        }
        if (deferNow) {
            atomic_fetch_add(&gStatDeferredDurationLoads, 1);
            AMEditorPerfTraceEvent(@"vm.defer_duration",
                                   [NSString stringWithFormat:@"file=%@ q=%lu",
                                    fname, (unsigned long)qCount]);
            return;
        }
        if (copiedHandler) {
            copiedHandler();
        }
    };

    orig_AVURLAsset_loadValuesAsync(self, _cmd, keys, wrapped);
}

// MARK: - TimelineView 拖动 & TimeScaleView 异步光栅化节流 & 缩略图预取节流

static void AMEditorPerfHandleTimelineScrollMotion(UIScrollView *scrollView, CGFloat newX) {
    if (!AMEditorPerfLayerBelongsToActiveEditor(scrollView.layer, NULL)) {
        os_unfair_lock_lock(&gLiveStateLock);
        BOOL matchesBound = (gActiveTimelineView != nil && gActiveTimelineView == scrollView);
        os_unfair_lock_unlock(&gLiveStateLock);
        if (!matchesBound) return;
    } else if ([scrollView isKindOfClass:UICollectionView.class]) {
        os_unfair_lock_lock(&gLiveStateLock);
        gActiveTimelineView = (UICollectionView *)scrollView;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = now - gLastScrollAt;
    CGFloat speed = (dt > 0.001 && dt < 0.25) ? fabs(newX - gLastScrollOffsetX) / (CGFloat)dt : 0.0;
    gLastScrollAt = now;
    gLastScrollOffsetX = newX;

    if (scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating) {
        AMEditorPerfCancelPreRender();
        os_unfair_lock_lock(&gLiveStateLock);
        AMEditorPerfCancelPendingBgRebuildResumeLocked();
        os_unfair_lock_unlock(&gLiveStateLock);
        gLastInteractionAt = now;
        atomic_store(&gInteracting, true);
        atomic_store(&gTimelineFastScrolling, (speed > 200.0));
        if (scrollView.isDragging || scrollView.isTracking) {
            AMEditorPerfPrepareFullResolutionScrub();
        }
        AMEditorPerfScheduleDraftRestore();
    }
}

static void hooked_Timeline_setContentOffset(id self, SEL _cmd, CGPoint contentOffset) {
    if (orig_Timeline_setContentOffset) orig_Timeline_setContentOffset(self, _cmd, contentOffset);
    if (gClsTimelineView && ![self isKindOfClass:gClsTimelineView]) return;
    if ([self isKindOfClass:UIScrollView.class]) {
        AMEditorPerfHandleTimelineScrollMotion((UIScrollView *)self, contentOffset.x);
    }
}

static void hooked_Timeline_scrollDidScroll(id self, SEL _cmd, UIScrollView *scrollView) {
    if (!gClsTimelineView || [self isKindOfClass:gClsTimelineView]) {
        AMEditorPerfHandleTimelineScrollMotion(scrollView, scrollView.contentOffset.x);
    }
    if (orig_Timeline_scrollDidScroll) orig_Timeline_scrollDidScroll(self, _cmd, scrollView);
}

static void hooked_Timeline_scrollDidEndDrag(id self, SEL _cmd, UIScrollView *scrollView, BOOL decelerate) {
    if (orig_Timeline_scrollDidEndDrag) orig_Timeline_scrollDidEndDrag(self, _cmd, scrollView, decelerate);
    if (gClsTimelineView && ![self isKindOfClass:gClsTimelineView]) return;
    if (!decelerate) {
        atomic_store(&gTimelineFastScrolling, false);
        AMEditorPerfScheduleDraftRestore();
    }
}

static void hooked_Timeline_didSelect(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *indexPath) {
    if (!gClsTimelineView || [self isKindOfClass:gClsTimelineView]) {
        AMEditorPerfCancelPreRender();
        if ([self isKindOfClass:UICollectionView.class]) {
            os_unfair_lock_lock(&gLiveStateLock);
            gActiveTimelineView = (UICollectionView *)self;
            os_unfair_lock_unlock(&gLiveStateLock);
        }
    }
    if (orig_Timeline_didSelect) orig_Timeline_didSelect(self, _cmd, cv, indexPath);
}

static void hooked_LayerThumb_prefetch(id self, SEL _cmd, UICollectionView *cv, NSArray<NSIndexPath *> *indexPaths) {
    // 快拖与连续播放期间均暂缓时间线图层缩略图预取，避免大工程 300+ 图层解码抢占 CPU 与内存。
    if ((!gClsLayerThumbnailView || [self isKindOfClass:gClsLayerThumbnailView]) &&
        (atomic_load(&gTimelineFastScrolling) || atomic_load(&gUserWantsPlayingFast))) {
        return;
    }
    if (orig_LayerThumb_prefetch) orig_LayerThumb_prefetch(self, _cmd, cv, indexPaths);
}

// TimeScaleView：开启 CALayer Metal 异步绘制 + 高速滚动 30Hz 节流，消除 50%~70% 主线程 CoreGraphics CPU 占用！
static id hooked_TimeScale_initFrame(id self, SEL _cmd, CGRect frame) {
    id obj = orig_TimeScale_initFrame ? orig_TimeScale_initFrame(self, _cmd, frame) : self;
    if (obj && [obj isKindOfClass:UIView.class]) {
        ((UIView *)obj).layer.drawsAsynchronously = YES;
        os_unfair_lock_lock(&gLiveStateLock);
        gActiveTimeScaleView = (UIView *)obj;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
    return obj;
}

static id hooked_TimeScale_initCoder(id self, SEL _cmd, NSCoder *coder) {
    id obj = orig_TimeScale_initCoder ? orig_TimeScale_initCoder(self, _cmd, coder) : self;
    if (obj && [obj isKindOfClass:UIView.class]) {
        ((UIView *)obj).layer.drawsAsynchronously = YES;
        os_unfair_lock_lock(&gLiveStateLock);
        gActiveTimeScaleView = (UIView *)obj;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
    return obj;
}

static void hooked_TimeScale_setNeedsDisplay(id self, SEL _cmd) {
    if (gClsTimeScaleView && [self isKindOfClass:gClsTimeScaleView]) {
        UIView *v = (UIView *)self;
        if (!v.layer.drawsAsynchronously) {
            v.layer.drawsAsynchronously = YES;
        }
        CFTimeInterval now = CACurrentMediaTime();
        BOOL playing = atomic_load(&gUserWantsPlayingFast);
        BOOL fastScroll = atomic_load(&gTimelineFastScrolling);
        double minInterval = playing ? 0.066 : (fastScroll ? 0.040 : 0.0);
        if (minInterval > 0.0 && (now - gLastTimeScaleRedrawAt) < minInterval) {
            os_unfair_lock_lock(&gLiveStateLock);
            gActiveTimeScaleView = v;
            gTimeScaleRedrawPending = YES;
            os_unfair_lock_unlock(&gLiveStateLock);
            return;
        }
        gLastTimeScaleRedrawAt = now;
    }
    if (orig_TimeScale_setNeedsDisplay) orig_TimeScale_setNeedsDisplay(self, _cmd);
}

// ProjectPreviewView：仅在真实拖拽移动（>2.5pt）或变换手势 Changed 时失效受影响区间，单击选层绝不误清缓存！
static void hooked_PreviewView_touchesBegan(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    if (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]) {
        AMEditorPerfCancelPreRender();
        gLastInteractionAt = CACurrentMediaTime();
        UITouch *t = touches.anyObject;
        gPreviewTouchStartPt = t ? [t locationInView:(UIView *)self] : CGPointZero;
        gPreviewTouchMovedInvalidateSent = NO;
    }
    if (orig_PreviewView_touchesBegan) orig_PreviewView_touchesBegan(self, _cmd, touches, event);
}

static BOOL AMEditorPerfPreviewViewIsActivelyEditing(id _Nullable previewView) {
    if (!previewView) return NO;
    Class cls = object_getClass(previewView);
    static Class sResolvedPreviewCls = Nil;
    if (!gPreviewIvarOffsetsResolved || sResolvedPreviewCls != cls) {
        gPreviewTouchModeOffset = -1;
        gPreviewUndoBatchOffset = -1;
        for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
            if (gPreviewTouchModeOffset < 0) {
                Ivar tm = class_getInstanceVariable(c, "touchMode");
                if (tm) gPreviewTouchModeOffset = ivar_getOffset(tm);
            }
            if (gPreviewUndoBatchOffset < 0) {
                Ivar ub = class_getInstanceVariable(c, "undoBatch");
                if (ub) gPreviewUndoBatchOffset = ivar_getOffset(ub);
            }
        }
        sResolvedPreviewCls = cls;
        gPreviewIvarOffsetsResolved = YES;
    }
    if (gPreviewTouchModeOffset > 0) {
        uint8_t touchMode = *(const uint8_t *)((const uint8_t *)(__bridge const void *)previewView + gPreviewTouchModeOffset);
        BOOL hasUndoBatch = NO;
        if (gPreviewUndoBatchOffset > 0) {
            void *ubPtr = *(void * const *)((const uint8_t *)(__bridge const void *)previewView + gPreviewUndoBatchOffset);
            hasUndoBatch = (ubPtr != NULL);
        }
        // Build 865 TouchMode: 0=none（纯预览视口缩放/平移/空触控），1..11=真实图层/锚点/手柄/手绘编辑
        return (touchMode != 0) || hasUndoBatch || atomic_load(&gEditingParameter);
    }
    return atomic_load(&gEditingParameter) || AMEditorPerfSelectedLayerTimeRange(NULL, NULL);
}

static void hooked_PreviewView_touchesMoved(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    if (orig_PreviewView_touchesMoved) orig_PreviewView_touchesMoved(self, _cmd, touches, event);
    if (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]) {
        UITouch *t = touches.anyObject;
        if (t && [self isKindOfClass:UIView.class]) {
            CGPoint cur = [t locationInView:(UIView *)self];
            CGFloat dx = cur.x - gPreviewTouchStartPt.x;
            CGFloat dy = cur.y - gPreviewTouchStartPt.y;
            if ((dx * dx + dy * dy) > 6.25) {
                gLastInteractionAt = CACurrentMediaTime();
                atomic_store(&gInteracting, true);
                AMEditorPerfPrepareFullResolutionScrub();
                // v19: 仅当预览画布确实处于图层/锚点/手绘编辑态（touchMode != 0 / undoBatch != nil / gEditingParameter）才触发失效，
                // 杜绝普通浏览视口或轻触画布把已缓存的几百帧瞬间清零！
                if (!gPreviewTouchMovedInvalidateSent && AMEditorPerfPreviewViewIsActivelyEditing(self)) {
                    gPreviewTouchMovedInvalidateSent = YES;
                    AMEditorPerfInvalidateAfterParameterEdit();
                }
            }
        }
    }
}

static void hooked_PreviewView_touchesEnded(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    if (orig_PreviewView_touchesEnded) orig_PreviewView_touchesEnded(self, _cmd, touches, event);
    if (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]) {
        if (gPreviewTouchMovedInvalidateSent) {
            gPreviewTouchMovedInvalidateSent = NO;
            AMEditorPerfInvalidateAfterParameterEdit();
        }
        AMEditorPerformanceNotifyTouchActive(NO, @"ProjectPreviewView");
    }
}

static void hooked_PreviewView_touchesCancelled(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    if (orig_PreviewView_touchesCancelled) orig_PreviewView_touchesCancelled(self, _cmd, touches, event);
    if (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]) {
        gPreviewTouchMovedInvalidateSent = NO;
        AMEditorPerformanceNotifyTouchActive(NO, @"ProjectPreviewView");
    }
}

static void AMEditorPerfHandleCanvasTransformGestureAfterOrig(id previewView, UIGestureRecognizer *gr, BOOL preOrigEditing) {
    if (!gr || !atomic_load(&gEditorActive)) return;
    UIGestureRecognizerState st = gr.state;
    if (st == UIGestureRecognizerStateBegan || st == UIGestureRecognizerStateChanged) {
        gLastInteractionAt = CACurrentMediaTime();
        atomic_store(&gInteracting, true);
        AMEditorPerfPrepareFullResolutionScrub();
        if (AMEditorPerfPreviewViewIsActivelyEditing(previewView) || preOrigEditing) {
            gPreviewGestureActiveEdit = YES;
            AMEditorPerfInvalidateAfterParameterEdit();
        }
    } else if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateCancelled) {
        BOOL wasEditing = gPreviewGestureActiveEdit || preOrigEditing || AMEditorPerfPreviewViewIsActivelyEditing(previewView);
        gPreviewGestureActiveEdit = NO;
        if (wasEditing) {
            AMEditorPerfInvalidateAfterParameterEdit();
        }
        AMEditorPerfScheduleDraftRestore();
    }
}

static void hooked_PreviewView_onPan(id self, SEL _cmd, UIPanGestureRecognizer *gr) {
    BOOL isTarget = (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]);
    BOOL preEdit = isTarget ? AMEditorPerfPreviewViewIsActivelyEditing(self) : NO;
    if (orig_PreviewView_onPan) orig_PreviewView_onPan(self, _cmd, gr);
    if (isTarget) {
        AMEditorPerfHandleCanvasTransformGestureAfterOrig(self, gr, preEdit);
    }
}

static void hooked_PreviewView_onPinch(id self, SEL _cmd, UIPinchGestureRecognizer *gr) {
    BOOL isTarget = (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]);
    BOOL preEdit = isTarget ? AMEditorPerfPreviewViewIsActivelyEditing(self) : NO;
    if (orig_PreviewView_onPinch) orig_PreviewView_onPinch(self, _cmd, gr);
    if (isTarget) {
        AMEditorPerfHandleCanvasTransformGestureAfterOrig(self, gr, preEdit);
    }
}

static void hooked_PreviewView_onRotate(id self, SEL _cmd, UIRotationGestureRecognizer *gr) {
    BOOL isTarget = (!gClsProjectPreviewView || [self isKindOfClass:gClsProjectPreviewView]);
    BOOL preEdit = isTarget ? AMEditorPerfPreviewViewIsActivelyEditing(self) : NO;
    if (orig_PreviewView_onRotate) orig_PreviewView_onRotate(self, _cmd, gr);
    if (isTarget) {
        AMEditorPerfHandleCanvasTransformGestureAfterOrig(self, gr, preEdit);
    }
}

static BOOL hooked_UISlider_beginTrack(id self, SEL _cmd, UITouch *touch, UIEvent *event) {
    BOOL result = orig_UISlider_beginTrack ? orig_UISlider_beginTrack(self, _cmd, touch, event) : YES;
    if (result && atomic_load(&gEditorActive)) {
        // 区分时间线缩放滑块（zoomLevelSlider 不修改画面内容）与参数编辑滑块
        BOOL isZoom = NO;
        if ([self isKindOfClass:UIView.class]) {
            UIResponder *r = ((UIView *)self).nextResponder;
            for (int i = 0; r && i < 6; i++, r = r.nextResponder) {
                NSString *rn = NSStringFromClass(r.class) ?: @"";
                if ([rn containsString:@"TimelineViewController"]) {
                    isZoom = YES;
                    break;
                }
            }
        }
        if (!isZoom) {
            AMEditorPerformanceNotifyTouchActive(YES, @"UISlider");
        } else {
            AMEditorPerfCancelPreRender();
        }
    }
    return result;
}

static void hooked_UISlider_endTrack(id self, SEL _cmd, UITouch *touch, UIEvent *event) {
    if (orig_UISlider_endTrack) orig_UISlider_endTrack(self, _cmd, touch, event);
    if (atomic_load(&gEditorActive)) {
        if (atomic_load(&gEditingParameter)) {
            AMEditorPerfInvalidateAfterParameterEdit();
        }
        AMEditorPerformanceNotifyTouchActive(NO, @"UISlider");
    }
}

static void hooked_UISlider_cancelTrack(id self, SEL _cmd, UIEvent *event) {
    if (orig_UISlider_cancelTrack) orig_UISlider_cancelTrack(self, _cmd, event);
    if (atomic_load(&gEditorActive)) {
        AMEditorPerformanceNotifyTouchActive(NO, @"UISlider");
    }
}

static void hooked_UIControl_sendAction(id self, SEL _cmd, SEL action, id target, UIEvent *event) {
    if (atomic_load(&gEditorActive) && action) {
        NSString *selName = NSStringFromSelector(action) ?: @"";
        NSString *lower = selName.lowercaseString;
        // 精确白名单识别真实内容编辑按钮，杜绝点击播放/暂停/导航按钮误清几百帧缓存！
        BOOL isExplicitContentEdit =
            [lower containsString:@"undo"] ||
            [lower containsString:@"redo"] ||
            [lower containsString:@"delete"] ||
            [lower containsString:@"remove"] ||
            [lower containsString:@"trash"] ||
            [lower containsString:@"duplicate"] ||
            [lower containsString:@"paste"] ||
            [lower containsString:@"cut"] ||
            [lower containsString:@"split"] ||
            [lower containsString:@"trim"] ||
            [lower containsString:@"visibility"] ||
            [lower containsString:@"ontapleft"] ||
            [lower containsString:@"ontapright"] ||
            [lower containsString:@"flip"] ||
            [lower containsString:@"group"] ||
            [lower containsString:@"mask"];
        if (isExplicitContentEdit) {
            AMEditorPerfInvalidateFullAfterStructuralEdit();
        } else if (atomic_load(&gEditingParameter) && target) {
            NSString *targetCls = NSStringFromClass([target class]) ?: @"";
            if ([targetCls containsString:@"EditingPanel"] || [targetCls containsString:@"Effect"] ||
                [targetCls containsString:@"Color"] || [targetCls containsString:@"Property"]) {
                AMEditorPerfInvalidateAfterParameterEdit();
            }
        }
    }
    if (orig_UIControl_sendAction) orig_UIControl_sendAction(self, _cmd, action, target, event);
}

// MARK: - 核心合成器拦截：缓存命中 + 单槽过时拖动帧取消 + 严格在途计数与同锁入库

static void AMEditorPerfFlushPendingScrub(void) {
    AVAsynchronousVideoCompositionRequest *pending = nil;
    os_unfair_lock_lock(&gLiveStateLock);
    pending = gPendingScrubRequest;
    gPendingScrubRequest = nil;
    gPendingScrubCompositor = nil;
    gPendingScrubSel = NULL;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (pending) {
        if (orig_AVRequest_finishCancel) {
            orig_AVRequest_finishCancel(pending, @selector(finishCancelledRequest));
        } else {
            [pending finishCancelledRequest];
        }
    }
}

static void AMEditorPerfDispatchRequestToNative(id compositor, SEL sel,
                                                AVAsynchronousVideoCompositionRequest *request,
                                                AMRequestIngressTicket *ingress,
                                                int64_t frameIndex,
                                                BOOL isDraftReq,
                                                BOOL isPreRenderReq,
                                                BOOL tracksOrigInstr) {
    // 允许行为测试在获取 gLiveStateLock 前强制交错门闩关闭或最后一帧完成事件，验证 [GEMINI-AUDIT-07] 零挂死！
    if (gAuditBeforeDispatchLockHook) {
        gAuditBeforeDispatchLockHook();
    }

    // 预分配请求标签（锁内零堆分配，且沿用首次接收时固定的不可升级出生票据 ingress 与当前生产合成器专属 Metal 队列）
    id<MTLCommandQueue> compMetalQueue = nil;
    id<MTLDevice> compMetalDevice = nil;
    int compMetalMode = 0;
    AMEditorPerfProbeCompositorMetalQueueResolved(compositor, &compMetalQueue, &compMetalDevice, &compMetalMode);

    AMPreviewRequestTag *tag = [[AMPreviewRequestTag alloc] init];
    tag.sessionID = ingress.sessionID;
    tag.frameIndex = frameIndex;
    tag.generation = ingress.generation;
    tag.preRenderToken = ingress.preRenderToken;
    tag.foregroundEpoch = ingress.foregroundEpoch;
    tag.startedAt = CACurrentMediaTime();
    tag.isDraft = isDraftReq;
    tag.isPreRender = isPreRenderReq;
    tag.tracksOrigInstr = tracksOrigInstr;
    tag.metalQueue = compMetalQueue;
    tag.metalDevice = compMetalDevice;
    tag.metalMode = compMetalMode;

    // [GEMINI-AUDIT-02 / 07] 准入判断、单槽入队与在途登记全部置于同一个 gLiveStateLock 原子临界区：
    // 消除先锁外读快照再二次加锁入槽导致的失去唤醒空档，同时保证与倍率切换门闩严格互斥！
    AVAsynchronousVideoCompositionRequest *superseded = nil;
    BOOL cancelSelf = NO;
    BOOL parked = NO;

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL sessionOwned = (gLiveBoundSessionID != 0 &&
                         gLiveBoundSessionID == ingress.sessionID &&
                         gActiveProjectSessionID == ingress.sessionID);
    if (!sessionOwned) {
        cancelSelf = YES;
    } else {
        BOOL holdForBarrier = tracksOrigInstr && gScaleTransitionBarrierActive;
        BOOL holdForDrain = tracksOrigInstr && (gPendingEnterDraft || gPendingRestoreFull) && (gInFlightOrigInstrRenders > 0);
        BOOL holdForScrub = !isPreRenderReq && atomic_load(&gInteracting) && (gLiveRendersInFlightLocked > 0);
        if (holdForBarrier || holdForDrain || holdForScrub) {
            if (isPreRenderReq) {
                cancelSelf = YES;
            } else {
                superseded = gPendingScrubRequest;
                gPendingScrubRequest = request;
                gPendingScrubCompositor = compositor;
                gPendingScrubSel = sel;
                parked = YES;
            }
        } else {
            // 直接准入原生渲染：若单槽内仍残留更早排队的旧请求，立即取代取消，保证帧时间严格单调递增！
            if (!isPreRenderReq && gPendingScrubRequest && gPendingScrubRequest != request) {
                superseded = gPendingScrubRequest;
                gPendingScrubRequest = nil;
                gPendingScrubCompositor = nil;
                gPendingScrubSel = NULL;
            }
            if (tracksOrigInstr) {
                gInFlightOrigInstrRenders++;
            }
            if (!isPreRenderReq) {
                gLiveRendersInFlightLocked++;
                atomic_store(&gActiveLiveRenders, gLiveRendersInFlightLocked);
            }
            tag.scaleEpoch = gScaleEpoch;
        }
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    if (cancelSelf) {
        atomic_fetch_add(&gStatCancelledScrub, 1);
        if (orig_AVRequest_finishCancel) {
            orig_AVRequest_finishCancel(request, @selector(finishCancelledRequest));
        } else {
            [request finishCancelledRequest];
        }
        AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(@"dispatch_cancel_self");
        return;
    }
    if (superseded && superseded != request) {
        atomic_fetch_add(&gStatCancelledScrub, 1);
        if (orig_AVRequest_finishCancel) {
            orig_AVRequest_finishCancel(superseded, @selector(finishCancelledRequest));
        } else {
            [superseded finishCancelledRequest];
        }
    }
    if (parked) {
        return;
    }

    objc_setAssociatedObject(request, kAMRequestTagAssocKey, tag, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!isPreRenderReq) {
        atomic_fetch_add(&gStatCacheMisses, 1);
        if (atomic_load(&gUserWantsPlayingFast) && !atomic_load(&gInteracting)) {
            atomic_fetch_add(&gPlayMisses, 1);
        }
    }

    orig_AMCompositor_startRequest(compositor, sel, request);
}

static void hooked_AMCompositor_startRequest(id self, SEL _cmd,
                                             AVAsynchronousVideoCompositionRequest *request) {
    if (!request || !orig_AMCompositor_startRequest) {
        if (orig_AMCompositor_startRequest) orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }
    if (gClsAMCompositor && ![self isKindOfClass:gClsAMCompositor]) {
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    AMRequestIngressTicket *existingIngress = objc_getAssociatedObject(request, kAMRequestIngressTicketKey);

    // 4 层严格隔离：导出 / 非编辑器 / 后台 / 非预览模式 100% 原生透传（但已排队的旧预览单槽重放直接取消，绝不在后台提交 GPU！）
    if (!atomic_load(&gEditorActive) || atomic_load(&gExportActive) || !atomic_load(&gAppInForeground)) {
        if (existingIngress) {
            atomic_fetch_add(&gStatCancelledScrub, 1);
            if (orig_AVRequest_finishCancel) {
                orig_AVRequest_finishCancel(request, @selector(finishCancelledRequest));
            } else {
                [request finishCancelledRequest];
            }
            return;
        }
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    AVVideoCompositionRenderContext *rc = request.renderContext;
    AVVideoComposition *reqComp = rc.videoComposition;
    id instr = request.videoCompositionInstruction;
    if (!AMEditorPerfInstructionIsPreviewMode(instr)) {
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    // v18: 动态探测并绑定 AMCompositorMetal 唯一 MTLCommandQueue，保证 GPU 完成同步回读与 fail-closed 保护
    AMEditorPerfProbeCompositorMetalQueue(self);

    os_unfair_lock_lock(&gLiveStateLock);
    uint64_t activeSid = gActiveProjectSessionID;
    uint64_t boundSid = gLiveBoundSessionID;
    UIViewController *activeVC = gActiveProjectEditVC;
    AVPlayerItem *liveItem = gLivePlayerItem;
    AVVideoComposition *origComp = gOrigVideoComp;
    id origInstr = gOrigInstruction;
    AVVideoComposition *draftComp = gDraftVideoComp;
    AVVideoComposition *preComp = gPreRenderVideoComp;
    BOOL draftActive = gDraftModeActive;
    uint64_t activePreTok = gActivePreRenderRunToken;
    uint64_t activePreGen = gActivePreRenderRunGen;
    uint64_t activePreFg = gActivePreRenderRunFgEpoch;
    os_unfair_lock_unlock(&gLiveStateLock);

    // [GEMINI-AUDIT-01] 严禁无归属盲绑！仅当 liveItem 已由当前工程视图树确认归属（boundSid == activeSid），
    // 且 liveItem.videoComposition 确实指向 reqComp 时，才补全 origComp 绑定；否则仅异步触发当前 VC 的层级发现。
    if (origComp == nil && !rc.highQualityRendering && reqComp && AMEditorPerfIsFullScale(reqComp.renderScale)) {
        if (boundSid != 0 && boundSid == activeSid && liveItem != nil && liveItem.videoComposition == reqComp) {
            os_unfair_lock_lock(&gLiveStateLock);
            if (gOrigVideoComp == nil && gLiveBoundSessionID == activeSid && gLivePlayerItem == liveItem &&
                AMEditorPerfClaimOwnerSession(reqComp, activeSid) &&
                AMEditorPerfClaimOwnerSession(instr, activeSid)) {
                gOrigVideoComp = reqComp;
                gOrigInstruction = instr;
                origComp = reqComp;
                origInstr = instr;
            }
            os_unfair_lock_unlock(&gLiveStateLock);
            if (origComp == reqComp) {
                AMEditorPerfPrewarmInstructionBases(reqComp);
                CMTime afd = reqComp.frameDuration;
                double afps = (CMTIME_IS_VALID(afd) && afd.value > 0 && afd.timescale > 0)
                    ? ((double)afd.timescale / (double)afd.value) : 30.0;
                if (!isfinite(afps) || afps < 10.0 || afps > 120.0) afps = 30.0;
                os_unfair_lock_lock(&gCacheLock);
                if (gProjectSessionID == activeSid) {
                    gCachedFPS = afps;
                    if (reqComp.renderSize.width > 1 && reqComp.renderSize.height > 1) {
                        gCachedRenderSize = reqComp.renderSize;
                    }
                }
                os_unfair_lock_unlock(&gCacheLock);
            }
        } else if (boundSid == 0 && activeVC != nil && activeSid != 0) {
            __weak UIViewController *weakActiveVC = activeVC;
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController *vc = weakActiveVC;
                if (!vc || !atomic_load(&gEditorActive)) return;
                os_unfair_lock_lock(&gLiveStateLock);
                BOOL ok = (vc == gActiveProjectEditVC && gActiveProjectSessionID == activeSid && gLiveBoundSessionID == 0);
                os_unfair_lock_unlock(&gLiveStateLock);
                if (ok && vc.viewIfLoaded) {
                    AMEditorPerfDiscoverViewsInHierarchy(vc.viewIfLoaded, 0, activeSid);
                }
            });
        }
    }

    os_unfair_lock_lock(&gCacheLock);
    uint64_t curSessionID = gProjectSessionID;
    uint64_t curGen = gCacheGenerationLocked;
    uint64_t curTok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t curFg = atomic_load(&gAppForegroundEpoch);

    // 严格核验：1) 当前工程已完成合法绑定且会话一致；2) 请求携带的 composition 与 instruction 均已登记归属当前会话！
    BOOL sessionReady = (curSessionID != 0 && curSessionID == activeSid && curSessionID == boundSid);
    BOOL sameInstr = (origInstr != nil && instr == origInstr);
    BOOL preCompMatches = (preComp != nil && reqComp == preComp);
    BOOL preInFlightMatches = atomic_load(&gPreRenderFrameInFlight) &&
                              (preComp != nil) &&
                              sameInstr &&
                              rc.highQualityRendering &&
                              !atomic_load(&gExportActive) &&
                              !atomic_load(&gUserWantsPlayingFast);
    BOOL isPreRenderReq = sessionReady && (preCompMatches || preInFlightMatches);
    if (!isPreRenderReq && rc.highQualityRendering) {
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    BOOL matchesCurrentOrig = sessionReady && (origComp != nil) && (reqComp == origComp || sameInstr);
    // 恢复后仍可能收到旧上下文提交的请求，须独立核验每次请求的实际倍率。
    BOOL scaledRequest = !AMEditorPerfIsFullScale(rc.renderScale) ||
                         (reqComp && !AMEditorPerfIsFullScale(reqComp.renderScale));
    BOOL isDraftReq = sessionReady && ((draftComp != nil && reqComp == draftComp) ||
                      ((matchesCurrentOrig || isPreRenderReq) && scaledRequest));
    BOOL isLiveOrigReq = !isPreRenderReq && !isDraftReq && !rc.highQualityRendering && matchesCurrentOrig;

    BOOL instrOwnedByCurrent = (instr != nil) && (AMEditorPerfGetOwnerSession(instr) == curSessionID);
    // AVAssetImageGenerator / AVPlayerItem 对 videoComposition 属性执行 @property (copy) 时可能生成新副本：
    // 仅当该副本尚未归属任何会话（existing == 0）且其核心指令 instr 已确认归属当前会话时，才安全登记到当前会话，
    // 绝不从其他旧工程会话抢绑！
    if (reqComp != nil && instrOwnedByCurrent && (isPreRenderReq || (draftActive && isDraftReq)) &&
        AMEditorPerfGetOwnerSession(reqComp) == 0) {
        AMEditorPerfClaimOwnerSession(reqComp, curSessionID);
    }
    BOOL compOwnedByCurrent = (reqComp != nil) ? (AMEditorPerfGetOwnerSession(reqComp) == curSessionID) : isPreRenderReq;

    if ((!isPreRenderReq && !isDraftReq && !isLiveOrigReq) || !compOwnedByCurrent || !instrOwnedByCurrent) {
        if (isPreRenderReq) {
            atomic_fetch_add(&gStatPreRenderRejected, 1);
        }
        if (existingIngress) {
            atomic_fetch_add(&gStatCancelledScrub, 1);
            if (orig_AVRequest_finishCancel) {
                orig_AVRequest_finishCancel(request, @selector(finishCancelledRequest));
            } else {
                [request finishCancelledRequest];
            }
            AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(@"replay_cancel_owner");
            return;
        }
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    // 首次接收时绑定不可升级出生票据；若为排队重放请求则强制沿用首次票据，绝不升级 generation！
    AMRequestIngressTicket *ingress = existingIngress;
    if (!ingress) {
        ingress = [[AMRequestIngressTicket alloc] init];
        ingress.sessionID = curSessionID;
        ingress.generation = isPreRenderReq ? (activePreGen ?: curGen) : curGen;
        ingress.preRenderToken = isPreRenderReq ? (activePreTok ?: curTok) : curTok;
        ingress.foregroundEpoch = isPreRenderReq ? (activePreFg ?: curFg) : curFg;
        ingress.isPreRender = isPreRenderReq;
        objc_setAssociatedObject(request, kAMRequestIngressTicketKey, ingress, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        // 若排队期间发生了编辑失效、切工程或前后台切换，旧排队拖动请求直接取消丢弃，不渲染旧快照！
        if (ingress.sessionID != curSessionID ||
            ingress.generation != curGen ||
            ingress.foregroundEpoch != curFg) {
            atomic_fetch_add(&gStatCancelledScrub, 1);
            if (orig_AVRequest_finishCancel) {
                orig_AVRequest_finishCancel(request, @selector(finishCancelledRequest));
            } else {
                [request finishCancelledRequest];
            }
            AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(@"replay_cancel_stale");
            return;
        }
    }

    CMTime fd = (origComp ?: reqComp).frameDuration;
    double fps = (CMTIME_IS_VALID(fd) && fd.value > 0 && fd.timescale > 0)
        ? ((double)fd.timescale / (double)fd.value) : 30.0;
    if (!isfinite(fps) || fps < 10.0 || fps > 120.0) fps = 30.0;
    double sec = CMTimeGetSeconds(request.compositionTime);
    int64_t frameIndex = (isfinite(sec) && sec >= 0.0) ? llround(sec * fps) : -1;
    if (frameIndex < 0) {
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    if (!isPreRenderReq) {
        gLastKnownPlayheadSec = sec;
    }

    // 只有快速拖动可复用相邻原画帧。播放、参数编辑和定格都要求精确帧。
    BOOL bypassOnce = (isLiveOrigReq && atomic_exchange(&gBypassCacheForNextRefresh, false));
    BOOL bypassAuditCache = atomic_load(&gFrameAuditEnabled) && atomic_load(&gFrameAuditBypassCache);
    BOOL isPlaceholder = AMEditorPerfIsStartupPlaceholderSession();
    BOOL allowCacheHit = !isPreRenderReq && !isDraftReq && !bypassOnce && !bypassAuditCache && !isPlaceholder &&
                         (ingress.sessionID == curSessionID) && (ingress.generation == curGen);
    if (allowCacheHit) {
        BOOL allowNearby = atomic_load(&gInteracting) && !atomic_load(&gUserWantsPlayingFast) &&
                           atomic_load(&gTimelineFastScrolling) && !atomic_load(&gEditingParameter);
        int64_t fuzzy = allowNearby ? 3 : 0;
        AMCachedPreviewFrame *cached = AMEditorPerfLookupFrameFiltered(curSessionID, frameIndex, fuzzy, NO);
        if (cached) {
            CVPixelBufferRef outBuf = [rc newPixelBuffer];
            if (outBuf) {
                if (AMEditorPerfDecodeFrameIntoPixelBuffer(cached, outBuf) &&
                    cached.generation == ingress.generation &&
                    atomic_load(&gCacheGenerationFast) == ingress.generation &&
                    atomic_load(&gProjectSessionIDFast) == curSessionID &&
                    !cached.isDraftQuality &&
                    (cached.frameIndex == frameIndex ||
                     (atomic_load(&gInteracting) && !atomic_load(&gUserWantsPlayingFast) &&
                      atomic_load(&gTimelineFastScrolling) && !atomic_load(&gEditingParameter)))) {
                    if (atomic_load(&gUserWantsPlayingFast) && !atomic_load(&gInteracting)) {
                        atomic_fetch_add(&gPlayHits, 1);
                        if (cached.fromPreRender) atomic_fetch_add(&gPlayPreHits, 1);
                        if (cached.fromRestoredSnapshot) atomic_fetch_add(&gPlayRestoredHits, 1);
                    }
                    atomic_fetch_add(&gStatCacheHits, 1);
                    atomic_store(&gConsecutivePreviewFrameErrors, 0);
                    if (orig_AVRequest_finishFrame) {
                        orig_AVRequest_finishFrame(request, @selector(finishWithComposedVideoFrame:), outBuf);
                    } else {
                        [request finishWithComposedVideoFrame:outBuf];
                    }
                    CVPixelBufferRelease(outBuf);
                    AMEditorPerfMaybeWakeWaitingPreRenderIfIdle(existingIngress ? @"replay_cache_hit" : @"cache_hit");
                    AMEditorPerfMaybeReportTelemetry();
                    return;
                }
                CVPixelBufferRelease(outBuf);
            }
        }
    }

    // 2) [GEMINI-AUDIT-07] 统一交由 AMEditorPerfDispatchRequestToNative 在同一个 gLiveStateLock 临界区内完成排队或准入！
    BOOL tracksOrig = sameInstr || matchesCurrentOrig;
    AMEditorPerfDispatchRequestToNative(
        self, _cmd, request, ingress, frameIndex, isDraftReq, isPreRenderReq, tracksOrig);
}

static void AMEditorPerfCleanupRequest(AVAsynchronousVideoCompositionRequest *request,
                                       CVPixelBufferRef _Nullable finishedFrame) {
    AMPreviewRequestTag *tag = objc_getAssociatedObject(request, kAMRequestTagAssocKey);
    if (!tag) return;
    objc_setAssociatedObject(request, kAMRequestTagAssocKey, nil, OBJC_ASSOCIATION_ASSIGN);

    float renderCostMS = 0.0f;
    BOOL recordedLiveCost = NO;
    if (!tag.isPreRender) {
        if (finishedFrame) {
            atomic_store(&gConsecutivePreviewFrameErrors, 0);
        }
        if (finishedFrame && tag.startedAt > 0) {
            double dtMS = (CACurrentMediaTime() - tag.startedAt) * 1000.0;
            if (dtMS >= 0.0 && dtMS < 10000.0) {
                renderCostMS = (float)dtMS;
                recordedLiveCost = YES;
                atomic_fetch_add(&gStatMetalRenderCount, 1);
                atomic_fetch_add(&gStatMetalRenderTotalUS, (uint64_t)(dtMS * 1000.0));
            }
        }
    } else if (finishedFrame && tag.startedAt > 0) {
        double dtMS = (CACurrentMediaTime() - tag.startedAt) * 1000.0;
        if (dtMS >= 0.0 && dtMS < 10000.0) renderCostMS = (float)dtMS;
    }

    // [GEMINI-AUDIT-07] 在同一个 gLiveStateLock 临界区内原子递减在途计数并唤醒单槽排队请求，杜绝失去唤醒！
    AVAsynchronousVideoCompositionRequest *nextReq = nil;
    id nextComp = nil;
    SEL nextSel = NULL;
    BOOL needFenceTransition = NO;
    BOOL scaleEpochUnchanged = NO;
    BOOL scaleMatchesForStore = NO;

    os_unfair_lock_lock(&gLiveStateLock);
    if (!tag.isPreRender) {
        gLiveRendersInFlightLocked--;
        if (gLiveRendersInFlightLocked < 0) gLiveRendersInFlightLocked = 0;
        atomic_store(&gActiveLiveRenders, gLiveRendersInFlightLocked);
        if (recordedLiveCost) {
            gRecentRenderRingMS[gRecentRenderRingIdx] = (double)renderCostMS;
            gRecentRenderRingIdx = (gRecentRenderRingIdx + 1) % 6;
            if (gRecentRenderRingCount < 6) gRecentRenderRingCount++;
        }
    }
    if (tag.tracksOrigInstr) {
        gInFlightOrigInstrRenders--;
        if (gInFlightOrigInstrRenders < 0) gInFlightOrigInstrRenders = 0;
    }
    scaleEpochUnchanged = (tag.scaleEpoch == gScaleEpoch) && !gDraftModeActive;
    // A dragging request finishing after play must not publish its scaled pixels.
    scaleMatchesForStore = scaleEpochUnchanged && !tag.isDraft;
    if (gInFlightOrigInstrRenders == 0 && !gScaleTransitionBarrierActive && (gPendingEnterDraft || gPendingRestoreFull)) {
        needFenceTransition = YES;
    }
    if (!needFenceTransition && !gScaleTransitionBarrierActive && gLiveRendersInFlightLocked == 0 && gPendingScrubRequest) {
        nextReq = gPendingScrubRequest;
        nextComp = gPendingScrubCompositor;
        nextSel = gPendingScrubSel;
        gPendingScrubRequest = nil;
        gPendingScrubCompositor = nil;
        gPendingScrubSel = NULL;
    }
    AMPreRenderWakeTicket preWake = {NO, 0, 0, 0};
    if (!needFenceTransition && !nextReq && gLiveRendersInFlightLocked == 0 && gInFlightOrigInstrRenders == 0) {
        preWake = AMEditorPerfConsumeWaitingPreRenderWakeLocked(atomic_load(&gAppForegroundEpoch));
    }
    os_unfair_lock_unlock(&gLiveStateLock);

    // 在途未跨越倍率纪元且携带有效生成票据时，使用生产该帧合成器的专属 Metal 队列执行零 Pool 滞留同步快拷异步入库
    if (finishedFrame && scaleMatchesForStore &&
        tag.sessionID == atomic_load(&gProjectSessionIDFast) &&
        tag.generation == atomic_load(&gCacheGenerationFast) &&
        (!tag.isPreRender || tag.preRenderToken == atomic_load(&gPreRenderCancelTokenFast)) &&
        tag.foregroundEpoch == atomic_load(&gAppForegroundEpoch) &&
        atomic_load(&gAppInForeground) &&
        atomic_load(&gEditorActive) && !atomic_load(&gExportActive)) {
        AMEditorPerfEncodeAndStorePixelBufferForCompositor(
            finishedFrame,
            tag.sessionID,
            tag.frameIndex,
            tag.generation,
            tag.preRenderToken,
            tag.foregroundEpoch,
            tag.isPreRender,
            renderCostMS,
            tag.isDraft,
            YES,
            tag.metalQueue,
            tag.metalDevice,
            tag.metalMode);
    }

    if (needFenceTransition) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfProcessPendingScaleTransitionsOnMain();
            // 栅栏切换完成后，如仍有排队的最新拖动请求则在同锁检查下继续派发
            AVAsynchronousVideoCompositionRequest *queuedReq = nil;
            id queuedComp = nil;
            SEL queuedSel = NULL;
            os_unfair_lock_lock(&gLiveStateLock);
            if (!gScaleTransitionBarrierActive && gLiveRendersInFlightLocked == 0 && gPendingScrubRequest) {
                queuedReq = gPendingScrubRequest;
                queuedComp = gPendingScrubCompositor;
                queuedSel = gPendingScrubSel;
                gPendingScrubRequest = nil;
                gPendingScrubCompositor = nil;
                gPendingScrubSel = NULL;
            }
            os_unfair_lock_unlock(&gLiveStateLock);
            if (queuedReq && queuedComp && queuedSel) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                    hooked_AMCompositor_startRequest(queuedComp, queuedSel, queuedReq);
                });
            }
        });
    } else if (nextReq && nextComp && nextSel) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            hooked_AMCompositor_startRequest(nextComp, nextSel, nextReq);
        });
    } else if (preWake.shouldWake) {
        AMEditorPerfDispatchPreRenderWakeTicket(preWake, 0.05, @"cleanup");
    }

    AMEditorPerfMaybeReportTelemetry();
}

static void hooked_AVRequest_finishFrame(id self, SEL _cmd, CVPixelBufferRef pixelBuffer) {
    AMEditorPerfCleanupRequest((AVAsynchronousVideoCompositionRequest *)self, pixelBuffer);
    if (orig_AVRequest_finishFrame) orig_AVRequest_finishFrame(self, _cmd, pixelBuffer);
}

static void hooked_AVRequest_finishCancel(id self, SEL _cmd) {
    AMEditorPerfCleanupRequest((AVAsynchronousVideoCompositionRequest *)self, NULL);
    if (orig_AVRequest_finishCancel) orig_AVRequest_finishCancel(self, _cmd);
}

// 仅对 Build 865 二进制已证实的瞬时 GPU/缓冲池资源压力错误放行有界恢复：
// - AlightMotion.AMCompositorError (0x2c2321c / 0x2cda2f4):
//   0=noPixelBuffer, 3=noOutputTex, 5=noCommandBuffer, 6=noBlitEncoder 为明确瞬时资源错误；
//   8=renderFail 由 [renderContext newPixelBuffer]==NULL (0x1f464c) 与效果渲染异常 (0x1f4d3c) 共用，
//   仅在当场探测 [rc newPixelBuffer]==NULL 证实确实发生缓冲池枯竭时才视为瞬时错误；
//   1=noTrackPixelBuffer, 2=noTrackId, 4=noInputTex, 7=badInstructionType 及其他所有 domain 一律原样透传。
static BOOL AMEditorPerfIsRecoverableTransientError(NSError * _Nullable error, BOOL *requiresPoolProbeOut) {
    if (requiresPoolProbeOut) *requiresPoolProbeOut = NO;
    if (!error) return NO;
    NSString *dom = error.domain;
    if (![dom isKindOfClass:NSString.class] || ![dom isEqualToString:@"AlightMotion.AMCompositorError"]) {
        return NO;
    }
    NSInteger code = error.code;
    if (code == 0 || code == 3 || code == 5 || code == 6) {
        return YES;
    }
    if (code == 8) {
        if (requiresPoolProbeOut) *requiresPoolProbeOut = YES;
        return YES;
    }
    return NO;
}

static void hooked_AVRequest_finishError(id self, SEL _cmd, NSError *error) {
    AVAsynchronousVideoCompositionRequest *req = (AVAsynchronousVideoCompositionRequest *)self;
    AMPreviewRequestTag *tag = objc_getAssociatedObject(req, kAMRequestTagAssocKey);
    AVVideoCompositionRenderContext *rc = req.renderContext;
    id instr = req.videoCompositionInstruction;

    AMEditorPerfCleanupRequest(req, NULL);

    os_unfair_lock_lock(&gLiveStateLock);
    BOOL wantsPlaying = gUserWantsPlaying;
    uint64_t activeSid = gActiveProjectSessionID;
    uint64_t boundSid = gLiveBoundSessionID;
    os_unfair_lock_unlock(&gLiveStateLock);

    os_unfair_lock_lock(&gCacheLock);
    uint64_t curSid = gProjectSessionID;
    uint64_t curGen = gCacheGenerationLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t curFg = atomic_load(&gAppForegroundEpoch);

    // 严格预览隔离 + 必须处于真实播放意图（暂停/拖动帧一律保留原生报错）+ 必须匹配当前活跃会话与缓存代次！
    BOOL isLivePreview = (tag != nil) &&
                         !tag.isPreRender &&
                         atomic_load(&gEditorActive) &&
                         !atomic_load(&gExportActive) &&
                         atomic_load(&gAppInForeground) &&
                         (rc != nil) &&
                         !rc.highQualityRendering &&
                         AMEditorPerfInstructionIsPreviewMode(instr);
    BOOL matchesCurrentSession = isLivePreview &&
                                 (curSid != 0) &&
                                 (curSid == activeSid) &&
                                 (curSid == boundSid) &&
                                 (tag.sessionID == curSid) &&
                                 (tag.generation == curGen) &&
                                 (tag.foregroundEpoch == curFg);
    BOOL activePlaybackIntent = wantsPlaying && !atomic_load(&gInteracting);

    BOOL requiresPoolProbe = NO;
    BOOL transientWhitelisted = matchesCurrentSession &&
                                activePlaybackIntent &&
                                AMEditorPerfIsRecoverableTransientError(error, &requiresPoolProbe);

    if (transientWhitelisted && requiresPoolProbe) {
        // 对 AMCompositorError:8 (renderFail) 当场探测缓冲池是否确实枯竭：
        // 若 [rc newPixelBuffer] 成功分配，说明池健康、错误来自真实素材/效果失败，立即释放并原样透传原生报错！
        CVPixelBufferRef poolProbe = [rc newPixelBuffer];
        if (poolProbe != NULL) {
            CVPixelBufferRelease(poolProbe);
            transientWhitelisted = NO;
        }
    }

    if (isLivePreview) {
        int32_t consec = transientWhitelisted
            ? (atomic_fetch_add(&gConsecutivePreviewFrameErrors, 1) + 1)
            : 0;
        AMEditorPerfTraceEvent(@"render.error",
                               [NSString stringWithFormat:@"dom=%@ code=%ld f=%lld play=%d rec=%d consec=%d",
                                error.domain ?: @"?", (long)error.code,
                                (long long)tag.frameIndex,
                                activePlaybackIntent ? 1 : 0,
                                transientWhitelisted ? 1 : 0,
                                consec]);
        if (transientWhitelisted && consec < 3) {
            // 仅对当前会话/代次播放期已证实的瞬时资源错误做有界（最多连续 2 帧）恢复，第 3 帧起原样透传。
            atomic_fetch_add(&gStatErrorRecovered, 1);
            if (!requiresPoolProbe && error.code != 0) {
                AMCachedPreviewFrame *fallback = AMEditorPerfLookupFrameFiltered(tag.sessionID, tag.frameIndex, 0, NO);
                if (fallback && fallback.generation == curGen && atomic_load(&gCacheGenerationFast) == curGen) {
                    CVPixelBufferRef outBuf = [rc newPixelBuffer];
                    if (outBuf) {
                        BOOL decoded = AMEditorPerfDecodeFrameIntoPixelBuffer(fallback, outBuf);
                        if (decoded && tag.sessionID == atomic_load(&gProjectSessionIDFast) &&
                            curGen == atomic_load(&gCacheGenerationFast) &&
                            tag.foregroundEpoch == atomic_load(&gAppForegroundEpoch) &&
                            atomic_load(&gAppInForeground) && atomic_load(&gEditorActive) &&
                            !atomic_load(&gExportActive)) {
                            if (orig_AVRequest_finishFrame) {
                                orig_AVRequest_finishFrame(self, @selector(finishWithComposedVideoFrame:), outBuf);
                            } else {
                                [req finishWithComposedVideoFrame:outBuf];
                            }
                            CVPixelBufferRelease(outBuf);
                            return;
                        }
                        CVPixelBufferRelease(outBuf);
                    }
                }
            }
            if (orig_AVRequest_finishCancel) {
                orig_AVRequest_finishCancel(self, @selector(finishCancelledRequest));
            } else {
                [req finishCancelledRequest];
            }
            return;
        }
    }

    if (orig_AVRequest_finishError) orig_AVRequest_finishError(self, _cmd, error);
}

// MARK: - [GEMINI-AUDIT-04] 前后台生命周期处理

static void AMEditorPerfHandleDidEnterBackground(void) {
    AMEditorPerfTraceEvent(@"app.bg", nil);
    atomic_store(&gAppInForeground, false);
    atomic_fetch_add(&gAppForegroundEpoch, 1);

    os_unfair_lock_lock(&gLiveStateLock);
    gUserWantsPlaying = NO;
    gLastLivePlayRate = 0.0f;
    atomic_store(&gUserWantsPlayingFast, false);
    atomic_store(&gConsecutivePreviewFrameErrors, 0);
    gConsecutiveAutoResumes = 0;
    gLastStallPlayheadSec = -1.0;
    gInternalAutoResuming = NO;
    AMEditorPerfCancelPendingBgRebuildResumeLocked();
    gConsecutiveBgRebuildResumes = 0;
    gLastBgRebuildPlayheadSec = -1.0;
    gBgRebuildWindowAnchorSec = -1.0;
    AMEditorPerfClearWaitingPreRenderLocked();
    ++gPreRenderScheduleSeq;
    ++gDraftRestoreSeq;
    gPendingEnterDraft = NO;
    gPendingTargetScale = 0.0f;
    gPendingTargetForPlayback = NO;
    os_unfair_lock_unlock(&gLiveStateLock);

    AMEditorPerfFlushDeferredDurationLoads(@"background");
    AMEditorPerfFlushPendingScrub();
    AMEditorPerfCancelPreRender();
    AMEditorPerfRequestRestoreFullResolution(NO);
    // 退后台前先将未编辑的强指纹预渲染帧异步落盘，同时清零 RAM 停靠快照防 Jetsam！
    AMEditorPerfArchiveCacheSnapshotIfSafe(YES);
    // 传 YES 推进 gCacheGeneration 与 gPreRenderCancelToken，彻底阻断已在 gEncodeQueue 排队的旧帧回填！
    AMEditorPerfClearCache(YES);
    AMEditorPerfFreeScratchBuffers();
    AMEditorPerfClearMetalReadbackPool();
    [NSURLCache.sharedURLCache removeAllCachedResponses];
}

static void AMEditorPerfHandleDidBecomeActive(void) {
    atomic_store(&gAppInForeground, true);
    if (atomic_load(&gEditorActive) && !atomic_load(&gExportActive)) {
        // v17: 若退后台前已将当前未编辑工程的预渲染帧落盘且回到前台时缓存为空，复核全部输出依赖后从磁盘秒恢复！
        NSString *fp = nil;
        NSString *xmlPath = nil;
        NSString *baselineHash = nil;
        NSString *baselineCloud = nil;
        NSString *baselineRenderer = nil;
        NSString *baselineDep = nil;
        NSString *baselineXMLDeps = nil;
        NSArray<NSString *> *depPaths = nil;
        NSDictionary<NSString *, NSString *> *avTrackPaths = nil;
        uint64_t sid = 0;
        uint64_t curGen = 0;
        double fps = 30.0;
        double dur = 0.0;
        os_unfair_lock_lock(&gCacheLock);
        if (!gSessionEditedSinceBaseline &&
            gFrameCache.count == 0 &&
            gActiveProjectFingerprint.length == 64 &&
            gActiveProjectXMLPath.length > 0 &&
            gActiveProjectBaselineXMLHash.length == 64 &&
            gActiveProjectCloudDigest.length == 64 &&
            gActiveProjectRendererDigest.length == 64 &&
            gActiveProjectDepDigest.length == 64 &&
            gActiveProjectXMLDepsDigest.length == 64) {
            fp = gActiveProjectFingerprint;
            xmlPath = gActiveProjectXMLPath;
            baselineHash = gActiveProjectBaselineXMLHash;
            baselineCloud = gActiveProjectCloudDigest;
            baselineRenderer = gActiveProjectRendererDigest;
            baselineDep = gActiveProjectDepDigest;
            baselineXMLDeps = gActiveProjectXMLDepsDigest;
            depPaths = gActiveProjectDepPaths ?: @[];
            avTrackPaths = gActiveProjectAVTrackPaths ?: @{};
            sid = gProjectSessionID;
            curGen = gCacheGenerationLocked;
            fps = gCachedFPS;
            dur = gCachedDurationSec;
        }
        os_unfair_lock_unlock(&gCacheLock);

        if (fp.length == 64 && gDiskCacheQueue) {
            AMEditorPerfBeginDiskRestoreInFlight();
            dispatch_async(gDiskCacheQueue, ^{
                @try {
                    if (sid != atomic_load(&gProjectSessionIDFast) || !atomic_load(&gEditorActive) ||
                        atomic_load(&gExportActive) || !atomic_load(&gAppInForeground)) {
                        return;
                    }
                    if (!AMEditorPerfVerifyBaselineDependenciesStillMatch(
                            xmlPath, baselineHash, baselineCloud, baselineRenderer,
                            depPaths, baselineDep, baselineXMLDeps, avTrackPaths)) {
                        return;
                    }
                    AMParkedFrameSnapshot *diskSnap = AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp);
                    if (!diskSnap) return;
                    NSUInteger restored = 0;
                    os_unfair_lock_lock(&gCacheLock);
                    restored = AMEditorPerfApplyRestoredSnapshotLocked(diskSnap, sid, curGen, fps, dur);
                    os_unfair_lock_unlock(&gCacheLock);
                    if (restored > 0) {
                        atomic_fetch_add(&gStatRestoredFrames, (uint64_t)restored);
                        atomic_fetch_add(&gStatCacheMutationSeq, 1);
                        AMEditorPerfUpdateCacheBarOnMain();
                        AMEditorPerfTraceEvent(@"cache.restore",
                                               [NSString stringWithFormat:@"src=fg_disk f=%lu fp=%@",
                                                (unsigned long)restored, [fp substringToIndex:12]]);
                    }
                } @finally {
                    AMEditorPerfEndDiskRestoreInFlight(YES);
                }
            });
        } else {
            AMEditorPerfSchedulePreRenderAfterIdle(0.45);
        }
    }
}

static void AMEditorPerfHandleMemoryWarning(void) {
    atomic_store(&gCachePressureUntil, CACurrentMediaTime() + 3.0);
    // v17: 活跃播放期收到内存告警绝不冲刷 vm.defer_duration（避免触发额外整项重建与 50MB+ 峰值抖动），
    // 仅在非播放态冲刷；缓存裁剪、预渲染取消、停靠快照释放照常生效。
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL playingNow = gUserWantsPlaying || (gLivePlayer && gLivePlayer.rate >= 0.01f);
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!playingNow) {
        AMEditorPerfFlushDeferredDurationLoads(@"mem_warn");
    }
    AMEditorPerfCancelPreRender();
    AMEditorPerfFreeScratchBuffers();
    AMEditorPerfClearMetalReadbackPool();
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    AMEditorPerfTraceEvent(@"memory.warning",
                           [NSString stringWithFormat:@"play=%d", playingNow ? 1 : 0]);
    if (AMEditorPerfMemoryFootprintBytes() > 780ULL * 1024ULL * 1024ULL) {
        AMEditorPerfClearCache(YES);
    } else {
        os_unfair_lock_lock(&gCacheLock);
        uint64_t before = gFrameCache.count;
        AMEditorPerfEvictLockedToBudget(kAMCacheMaxBytesMemWarn);
        uint64_t after = gFrameCache.count;
        os_unfair_lock_unlock(&gCacheLock);
        if (before > after) {
            atomic_fetch_add(&gStatInvalidatedFrames, before - after);
            atomic_fetch_add(&gStatCacheMutationSeq, 1);
            AMEditorPerfUpdateCacheBarOnMain();
        }
    }
}

// MARK: - [GEMINI-AUDIT-05] 安全子类 Hook 工具（绝不污染继承基类）

static void AMEditorPerfSafeHook(Class cls, SEL sel, IMP replacement, IMP *origOut) {
    if (!cls || !sel || !replacement) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    const char *types = method_getTypeEncoding(m);
    if (!types) return;

    Class superCls = class_getSuperclass(cls);
    IMP superIMP = superCls ? class_getMethodImplementation(superCls, sel) : NULL;
    // 若 cls 自身尚未定义 sel（继承自父类，如 UIViewController），class_addMethod 仅在 cls 本类注入 override，
    // 基类与其他兄弟子类的方法表纹丝不动！
    if (class_addMethod(cls, sel, replacement, types)) {
        if (origOut) *origOut = superIMP;
    } else {
        IMP prev = class_replaceMethod(cls, sel, replacement, types);
        if (origOut && prev && prev != replacement) {
            *origOut = prev;
        }
    }
}

static Class AMEditorPerfClass(NSString *swiftName, const char *mangledName) {
    Class cls = NSClassFromString(swiftName);
    if (!cls && mangledName) cls = objc_getClass(mangledName);
    return cls;
}

// MARK: - 安装入口

void AMEditorPerformanceInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!AMEditorPerfRuntimeIsBuild865()) return;

        gFrameCache = [NSMutableDictionary dictionaryWithCapacity:256];
        gDeferredDurationLoads = [NSMutableArray arrayWithCapacity:16];
        gMetalReadbackPool = [NSMutableArray arrayWithCapacity:2];
        dispatch_queue_attr_t encAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gEncodeQueue = dispatch_queue_create("cn.meowcr.am.editor.cache_encode", encAttr);
        dispatch_queue_attr_t preAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gPreRenderQueue = dispatch_queue_create("cn.meowcr.am.editor.prerender", preAttr);
        dispatch_queue_attr_t trAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
        gTraceQueue = dispatch_queue_create("cn.meowcr.am.editor.perf_trace", trAttr);
        dispatch_queue_attr_t diskAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gDiskCacheQueue = dispatch_queue_create("cn.meowcr.am.editor.disk_cache", diskAttr);
        NSString *cachesDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        if (cachesDir.length) {
            gTraceLogPath = [cachesDir stringByAppendingPathComponent:@"AMProjExport.perftrace.log"];
            gFrameAuditConfigPath = [cachesDir stringByAppendingPathComponent:@"AMProjExport.frameaudit"];
            gFrameAuditOutDir = [cachesDir stringByAppendingPathComponent:@"AMFrameAudit"];
        }

        // 1. 编辑器与子面板生命周期（全部通过 AMEditorPerfSafeHook 注入子类自身，零基类污染）
        gClsProjectEditVC = AMEditorPerfClass(@"AlightMotion.ProjectEditVC", "_TtC12AlightMotion13ProjectEditVC");
        AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidLoad),
                             (IMP)hooked_ProjectEditVC_viewDidLoad, (IMP *)&orig_ProjectEditVC_viewDidLoad);
        AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                             (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
        AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                             (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
        AMEditorPerfSafeHook(NSFileManager.class, @selector(fileExistsAtPath:),
                             (IMP)hooked_NSFileManager_fileExistsAtPath, (IMP *)&orig_NSFileManager_fileExistsAtPath);
        AMEditorPerfSafeHook(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:),
                             (IMP)hooked_NSFileManager_fileExistsAtPathIsDir, (IMP *)&orig_NSFileManager_fileExistsAtPathIsDir);

        gClsEditingPanelVC = AMEditorPerfClass(@"AlightMotion.EditingPanelVC", "_TtC12AlightMotion14EditingPanelVC");
        AMEditorPerfSafeHook(gClsEditingPanelVC, @selector(viewWillAppear:),
                             (IMP)hooked_EditingPanelVC_viewWillAppear, (IMP *)&orig_EditingPanelVC_viewWillAppear);
        AMEditorPerfSafeHook(gClsEditingPanelVC, @selector(viewDidDisappear:),
                             (IMP)hooked_EditingPanelVC_viewDidDisappear, (IMP *)&orig_EditingPanelVC_viewDidDisappear);

        gClsShareVC = AMEditorPerfClass(@"AlightMotion.ShareVC", "_TtC12AlightMotion7ShareVC");
        AMEditorPerfSafeHook(gClsShareVC, @selector(viewWillAppear:),
                             (IMP)hooked_ShareVC_viewWillAppear, (IMP *)&orig_ShareVC_viewWillAppear);
        AMEditorPerfSafeHook(gClsShareVC, @selector(viewDidDisappear:),
                             (IMP)hooked_ShareVC_viewDidDisappear, (IMP *)&orig_ShareVC_viewDidDisappear);

        // 2. 播放器与视频合成绑定
        AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                             (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
        AMEditorPerfSafeHook(AVPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                             (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
        AMEditorPerfSafeHook(AVPlayer.class, @selector(setRate:),
                             (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
        AMEditorPerfSafeHook(AVPlayer.class, @selector(seekToTime:),
                             (IMP)hooked_AVPlayer_seek, (IMP *)&orig_AVPlayer_seek);
        AMEditorPerfSafeHook(AVPlayer.class, @selector(seekToTime:completionHandler:),
                             (IMP)hooked_AVPlayer_seekComp, (IMP *)&orig_AVPlayer_seekComp);
        AMEditorPerfSafeHook(AVPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                             (IMP)hooked_AVPlayer_seekTol, (IMP *)&orig_AVPlayer_seekTol);
        AMEditorPerfSafeHook(AVPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                             (IMP)hooked_AVPlayer_seekTolComp, (IMP *)&orig_AVPlayer_seekTolComp);
        AMEditorPerfSafeHook(AVPlayerItem.class, @selector(setVideoComposition:),
                             (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);
        AMEditorPerfSafeHook(AVURLAsset.class, @selector(loadValuesAsynchronouslyForKeys:completionHandler:),
                             (IMP)hooked_AVURLAsset_loadValuesAsync, (IMP *)&orig_AVURLAsset_loadValuesAsync);

        // 3. 合成器请求与帧完成拦截
        gClsAMCompositor = AMEditorPerfClass(@"AlightMotion.AMCompositor", "_TtC12AlightMotion12AMCompositor");
        AMEditorPerfSafeHook(gClsAMCompositor, @selector(startVideoCompositionRequest:),
                             (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);
        AMEditorPerfSafeHook(AVAsynchronousVideoCompositionRequest.class, @selector(finishWithComposedVideoFrame:),
                             (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);
        AMEditorPerfSafeHook(AVAsynchronousVideoCompositionRequest.class, @selector(finishCancelledRequest),
                             (IMP)hooked_AVRequest_finishCancel, (IMP *)&orig_AVRequest_finishCancel);
        AMEditorPerfSafeHook(AVAsynchronousVideoCompositionRequest.class, @selector(finishWithError:),
                             (IMP)hooked_AVRequest_finishError, (IMP *)&orig_AVRequest_finishError);

        // 4. 时间线拖动、TimeScaleView 异步绘制与缩略图预取节流
        gClsTimelineView = AMEditorPerfClass(@"AlightMotion.TimelineView", "_TtC12AlightMotion12TimelineView");
        AMEditorPerfSafeHook(gClsTimelineView, @selector(setContentOffset:),
                             (IMP)hooked_Timeline_setContentOffset, (IMP *)&orig_Timeline_setContentOffset);
        AMEditorPerfSafeHook(gClsTimelineView, @selector(scrollViewDidScroll:),
                             (IMP)hooked_Timeline_scrollDidScroll, (IMP *)&orig_Timeline_scrollDidScroll);
        AMEditorPerfSafeHook(gClsTimelineView, @selector(scrollViewDidEndDragging:willDecelerate:),
                             (IMP)hooked_Timeline_scrollDidEndDrag, (IMP *)&orig_Timeline_scrollDidEndDrag);
        AMEditorPerfSafeHook(gClsTimelineView, @selector(collectionView:didSelectItemAtIndexPath:),
                             (IMP)hooked_Timeline_didSelect, (IMP *)&orig_Timeline_didSelect);

        gClsLayerThumbnailView = AMEditorPerfClass(@"AlightMotion.LayerThumbnailView", "_TtC12AlightMotion18LayerThumbnailView");
        AMEditorPerfSafeHook(gClsLayerThumbnailView, @selector(collectionView:prefetchItemsAtIndexPaths:),
                             (IMP)hooked_LayerThumb_prefetch, (IMP *)&orig_LayerThumb_prefetch);

        gClsTimeScaleView = AMEditorPerfClass(@"AlightMotion.TimeScaleView", "_TtC12AlightMotion13TimeScaleView");
        AMEditorPerfSafeHook(gClsTimeScaleView, @selector(initWithFrame:),
                             (IMP)hooked_TimeScale_initFrame, (IMP *)&orig_TimeScale_initFrame);
        AMEditorPerfSafeHook(gClsTimeScaleView, @selector(initWithCoder:),
                             (IMP)hooked_TimeScale_initCoder, (IMP *)&orig_TimeScale_initCoder);
        AMEditorPerfSafeHook(gClsTimeScaleView, @selector(setNeedsDisplay),
                             (IMP)hooked_TimeScale_setNeedsDisplay, (IMP *)&orig_TimeScale_setNeedsDisplay);

        gClsProjectPreviewView = AMEditorPerfClass(@"AlightMotion.ProjectPreviewView", "_TtC12AlightMotion18ProjectPreviewView");
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesBegan:withEvent:),
                             (IMP)hooked_PreviewView_touchesBegan, (IMP *)&orig_PreviewView_touchesBegan);
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesMoved:withEvent:),
                             (IMP)hooked_PreviewView_touchesMoved, (IMP *)&orig_PreviewView_touchesMoved);
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesEnded:withEvent:),
                             (IMP)hooked_PreviewView_touchesEnded, (IMP *)&orig_PreviewView_touchesEnded);
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesCancelled:withEvent:),
                             (IMP)hooked_PreviewView_touchesCancelled, (IMP *)&orig_PreviewView_touchesCancelled);
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(onPanGesture:),
                             (IMP)hooked_PreviewView_onPan, (IMP *)&orig_PreviewView_onPan);
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(onPinchGesture:),
                             (IMP)hooked_PreviewView_onPinch, (IMP *)&orig_PreviewView_onPinch);
        AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(onRotateGesture:),
                             (IMP)hooked_PreviewView_onRotate, (IMP *)&orig_PreviewView_onRotate);

        AMEditorPerfSafeHook(UISlider.class, @selector(beginTrackingWithTouch:withEvent:),
                             (IMP)hooked_UISlider_beginTrack, (IMP *)&orig_UISlider_beginTrack);
        AMEditorPerfSafeHook(UISlider.class, @selector(endTrackingWithTouch:withEvent:),
                             (IMP)hooked_UISlider_endTrack, (IMP *)&orig_UISlider_endTrack);
        AMEditorPerfSafeHook(UISlider.class, @selector(cancelTrackingWithEvent:),
                             (IMP)hooked_UISlider_cancelTrack, (IMP *)&orig_UISlider_cancelTrack);
        AMEditorPerfSafeHook(UIControl.class, @selector(sendAction:to:forEvent:),
                             (IMP)hooked_UIControl_sendAction, (IMP *)&orig_UIControl_sendAction);

        // 5. 通知监听：缓冲枯竭续播、内存告警分层减压、前后台切换状态演进
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:AVPlayerItemPlaybackStalledNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            os_unfair_lock_lock(&gLiveStateLock);
            AVPlayerItem *item = gLivePlayerItem;
            AVPlayer *player = gLivePlayer;
            os_unfair_lock_unlock(&gLiveStateLock);
            if (item && note.object == item && player) {
                AMEditorPerfAttemptAutoResumeOnStall(player, item);
            }
        }];
        [nc addObserverForName:@"AVPlayerItemFailedToPlayToEndTimeNotification"
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            NSError *err = note.userInfo[@"AVPlayerItemFailedToPlayToEndTimeErrorKey"];
            AMEditorPerfTraceEvent(@"item.failed_to_end",
                                   [NSString stringWithFormat:@"dom=%@ code=%ld",
                                    err.domain ?: @"?", (long)err.code]);
            os_unfair_lock_lock(&gLiveStateLock);
            AVPlayerItem *item = gLivePlayerItem;
            AVPlayer *player = gLivePlayer;
            os_unfair_lock_unlock(&gLiveStateLock);
            if (item && note.object == item && player) {
                AMEditorPerfAttemptAutoResumeOnStall(player, item);
            }
        }];
        [nc addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            os_unfair_lock_lock(&gLiveStateLock);
            BOOL match = (gLivePlayerItem && note.object == gLivePlayerItem);
            if (match) {
                gUserWantsPlaying = NO;
                atomic_store(&gUserWantsPlayingFast, false);
                gConsecutiveAutoResumes = 0;
                AMEditorPerfCancelPendingBgRebuildResumeLocked();
                gConsecutiveBgRebuildResumes = 0;
                gLastBgRebuildPlayheadSec = -1.0;
                gBgRebuildWindowAnchorSec = -1.0;
            }
            os_unfair_lock_unlock(&gLiveStateLock);
            if (match) {
                AMEditorPerfFlushDeferredDurationLoads(@"play_to_end");
                AMEditorPerfTraceEvent(@"item.did_play_to_end", nil);
            }
        }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            AMEditorPerfHandleMemoryWarning();
        }];
        [nc addObserverForName:@"AMCloudPluginsActiveStateDidChangeNotification"
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            AMEditorPerfOnCloudPluginsStateChanged();
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            AMEditorPerfHandleDidEnterBackground();
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            AMEditorPerfHandleDidBecomeActive();
        }];

        NSLog(@"[AMProjExport] AMEditorPerformance v22 installed (Build 865)");
    });
}
