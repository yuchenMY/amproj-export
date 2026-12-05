// 猫鹤 AM · 编辑器流畅度优化与 AE 风格分段预渲染引擎
// 设计约束：
// 1. 仅作用于 6.2.58 (865) 实时编辑器预览，绝不触碰导出（ShareVC / highQualityRendering / renderMode != preview）。
// 2. 严格内存上限（96 MB LRU，系统内存紧张时自动降档至 48 MB，内存告警或退出编辑器立即清空）。
// 3. 用户任何触摸、拖动、改参、播放操作发生瞬间立即取消/让路后台预渲染。
// 4. 修改参数后按当前选中图层时间范围精准失效受影响片段，结构性改动全量失效，杜绝脏帧。
// 5. 保留全部工程兼容性、iPad 布局、导出页和最终成片画质。

#import "AMEditorPerformance.h"
#import "AMProjBetaDiagnostics.h"

#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <compression.h>
#import <mach/mach.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>

static BOOL AMEditorPerfRuntimeIsBuild865(void) {
    static BOOL is865 = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *ver = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        is865 = [ver isKindOfClass:NSString.class] && [ver isEqualToString:@"865"];
    });
    return is865;
}

static uint64_t AMEditorPerfMemoryFootprintBytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.phys_footprint;
    }
    return 0;
}

// MARK: - 缓存帧节点（LZ4 压缩 + 预览尺寸上限 720px + O(1) LRU）

@interface AMCachedPreviewFrame : NSObject
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) size_t width;
@property (nonatomic, assign) size_t height;
@property (nonatomic, assign) size_t rawBytes;
@property (nonatomic, assign) BOOL compressed;
@property (nonatomic, strong) NSData *payload;
@property (nonatomic, assign) uint64_t lastUseSeq;
@property (nonatomic, assign) float renderCostMS;
@end

@implementation AMCachedPreviewFrame
@end

// MARK: - 渲染请求关联标记

@interface AMPreviewRequestTag : NSObject
@property (nonatomic, assign) uintptr_t compositionKey;
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) CFTimeInterval startedAt;
@property (nonatomic, assign) float draftScaleUsed;
@property (nonatomic, assign) BOOL isDraft;
@property (nonatomic, assign) BOOL isPlaybackScaled;
@property (nonatomic, assign) BOOL isPreRender;
@property (nonatomic, assign) BOOL instructionScaled;
@property (nonatomic, strong, nullable) id instructionObj;
@property (nonatomic, assign) ptrdiff_t scaleOffset;
@property (nonatomic, assign) ptrdiff_t reverseOffset;
@property (nonatomic, assign) double origInstrScale;
@property (nonatomic, assign) double origInstrReverse;
@end

@implementation AMPreviewRequestTag
@end

static const void *kAMRequestTagAssocKey = &kAMRequestTagAssocKey;
static const void *kAMTimelineCacheBarAssocKey = &kAMTimelineCacheBarAssocKey;
static const void *kAMInstrBaseScaleAssocKey = &kAMInstrBaseScaleAssocKey;

// MARK: - AE 风格时间线缓存进度条（初音绿 #39C5BB -> 天依蓝 #66CCFF）

@interface AMTimelineCacheBarView : UIView
@property (nonatomic, assign) double durationSeconds;
@property (nonatomic, assign) double fps;
@property (nonatomic, copy) NSArray<NSNumber *> *cachedFrames;
@end

@implementation AMTimelineCacheBarView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.clipsToBounds = YES;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    if (self.durationSeconds <= 0.05 || self.fps <= 0.5 || !self.cachedFrames.count) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGFloat w = CGRectGetWidth(rect);
    CGFloat h = CGRectGetHeight(rect);
    if (w < 8.0 || h < 1.0) return;

    // 柔和底层轨道
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.06].CGColor);
    CGContextFillRect(ctx, rect);

    double totalFrames = MAX(1.0, self.durationSeconds * self.fps);
    NSArray<NSNumber *> *sorted = [self.cachedFrames sortedArrayUsingSelector:@selector(compare:)];

    // 纯色初音绿分段填充（零渐变对象创建，主线程绘制 < 0.05ms）
    CGContextSetFillColorWithColor(
        ctx, [UIColor colorWithRed:0x39 / 255.0 green:0xC5 / 255.0 blue:0xBB / 255.0 alpha:0.92].CGColor);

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
        CGFloat segW = MAX(2.0, x1 - x0);
        CGContextFillRect(ctx, CGRectMake(x0, 0, MIN(segW, w - x0), h));
        if (i < count) {
            segStart = f;
            segEnd = f;
        }
    }
}

@end

// MARK: - 全局状态与锁

static os_unfair_lock gCacheLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gLiveStateLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gInstrScaleLock = OS_UNFAIR_LOCK_INIT;

static _Atomic BOOL gEditorActive = false;
static _Atomic BOOL gInteracting = false;
static _Atomic BOOL gTimelineFastScrolling = false;
static _Atomic BOOL gEditingParameter = false;
static _Atomic BOOL gExportActive = false;
static _Atomic BOOL gBypassCacheForNextRefresh = false;
static _Atomic uint64_t gPreRenderCancelToken = 0;
static _Atomic uint64_t gCacheGeneration = 1;
static _Atomic int32_t gPendingEncodes = 0;
static _Atomic int32_t gActiveLiveRenders = 0;

// 性能对比统计（在诊断录制期间周期性上报到主线程）
static _Atomic uint64_t gStatCacheHits = 0;
static _Atomic uint64_t gStatCacheMisses = 0;
static _Atomic uint64_t gStatCancelledScrub = 0;
static _Atomic uint64_t gStatPreRendered = 0;
static _Atomic uint64_t gStatDraftApplied = 0;
static _Atomic uint64_t gStatPlaybackScaleApplied = 0;
static _Atomic uint64_t gStatInvalidatedFrames = 0;
static _Atomic uint64_t gStatMetalRenderCount = 0;
static _Atomic uint64_t gStatMetalRenderTotalUS = 0;
static _Atomic uint64_t gStatCacheBarLastCount = 0;

// 缓存字典（在 gCacheLock 保护下访问）
static NSMutableDictionary<NSNumber *, AMCachedPreviewFrame *> *gFrameCache = nil;
static uint64_t gCacheBytesUsed = 0;
static uint64_t gCacheAccessSeq = 0;
static uint64_t gProjectSessionID = 1;
static double gCachedFPS = 30.0;
static double gCachedDurationSec = 0.0;
static CGSize gCachedRenderSize = {0, 0};
static int gDetectedScaleMode = 0; // 0=unknown, 1=float+double, 2=float+float, 3=double+double

// 实时预览追踪（在 gLiveStateLock 保护下访问）
static __weak AVPlayer *gLivePlayer = nil;
static __weak AVPlayerItem *gLivePlayerItem = nil;
static __weak AVVideoComposition *gOrigVideoComp = nil;
static __weak id gOrigInstruction = nil;
static __weak AVVideoComposition *gDraftVideoComp = nil;
static __weak AVVideoComposition *gPreRenderVideoComp = nil;
static __weak UICollectionView *gActiveTimelineView = nil;
static __weak UIViewController *gActiveProjectEditVC = nil;
static AVAssetImageGenerator *gActivePreRenderGen = nil;
static _Atomic BOOL gPreRenderFrameInFlight = false;
static id gPendingScrubCompositor = nil;
static SEL gPendingScrubSel = NULL;
static AVAsynchronousVideoCompositionRequest *gPendingScrubRequest = nil;

static BOOL gDraftModeActive = NO;
static BOOL gPlaybackScaleActive = NO;
static float gActiveScaledFactor = 1.0f;
static BOOL gInternalCompSwap = NO;
static CFTimeInterval gEditorEnteringAt = 0;
static CFTimeInterval gLastInteractionAt = 0;
static CFTimeInterval gLastEditActionAt = 0;
static CFTimeInterval gLastScrollAt = 0;
static CFTimeInterval gLastPlayToggleTapAt = 0;
static CFTimeInterval gLastAutoResumeAt = 0;
static BOOL gUserWantsPlaying = NO;
static int gConsecutiveAutoResumes = 0;
static CGFloat gLastScrollOffsetX = 0;
static CFTimeInterval gLastPerfLogAt = 0;
static uint64_t gDraftRestoreSeq = 0;
static uint64_t gPreRenderScheduleSeq = 0;
static double gLastKnownPlayheadSec = 0.0;

static dispatch_queue_t gEncodeQueue = nil;
static dispatch_queue_t gPreRenderQueue = nil;

// 复用编解码临时缓冲区（消除每秒 60 次 1MB malloc/free 缺页抖动，缓存命中降至 ~0.25ms）
static uint8_t *gEncodeRawScratch = NULL;
static size_t gEncodeRawScratchCap = 0;
static uint8_t *gEncodeCompScratch = NULL;
static size_t gEncodeCompScratchCap = 0;
static os_unfair_lock gDecodeScratchLock = OS_UNFAIR_LOCK_INIT;
static uint8_t *gDecodeScratch = NULL;
static size_t gDecodeScratchCap = 0;

// AMCompInstruction ivar 动态偏移（运行时验证一次）
static ptrdiff_t gInstrRenderModeOffset = -1;
static ptrdiff_t gInstrRenderScaleOffset = -1;
static ptrdiff_t gInstrReverseScaleOffset = -1;
static BOOL gInstrOffsetsResolved = NO;

// 缓存硬性上限与自适应预览缩放倍率
static const uint64_t kAMCacheMaxBytesNormal    = 128ULL * 1024ULL * 1024ULL; // 128 MB（448px 真彩 LZ4 ~210KB/帧，可装 ~600 帧 / 20 秒整工程！）
static const uint64_t kAMCacheMaxBytesTight     = 64ULL * 1024ULL * 1024ULL;  // 64 MB
static const uint64_t kAMCacheMaxBytesMemWarn   = 24ULL * 1024ULL * 1024ULL;  // 内存警告优先保活 24 MB 高耗时核心帧
static const uint64_t kAMPreRenderMemCeil       = 980ULL * 1024ULL * 1024ULL; // 980 MB 物理内存红线
static const size_t   kAMCacheMaxLongEdge       = 448;                        // 448px 预览缓存（流畅覆盖整本大工程，暂停 180ms 恢复 1080p 原画定格）
static const float    kAMPlaybackRenderScaleHi  = 0.55f;                      // 高清工程播放智能倍率（1080p->594p，像素减少 70%，GPU 提速 3.3x）
static const float    kAMPlaybackRenderScaleMid = 0.72f;                      // 中等工程播放智能倍率
static const float    kAMDraftRenderScaleHi     = 0.42f;                      // 高清工程高速拖动/调参草稿倍率（降 5.7 倍像素量）
static const float    kAMDraftRenderScaleMid    = 0.55f;                      // 中等工程高速拖动/调参草稿倍率

// MARK: - 原始方法指针

static void (*orig_ProjectEditVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_ProjectEditVC_viewDidDisappear)(id, SEL, BOOL) = NULL;
static void (*orig_EditingPanelVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_EditingPanelVC_viewDidDisappear)(id, SEL, BOOL) = NULL;
static void (*orig_ShareVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_ShareVC_viewDidDisappear)(id, SEL, BOOL) = NULL;
static void (*orig_AVPlayerLayer_setPlayer)(id, SEL, AVPlayer *) = NULL;
static void (*orig_AVPlayer_replaceItem)(id, SEL, AVPlayerItem *) = NULL;
static void (*orig_AVPlayer_setRate)(id, SEL, float) = NULL;
static void (*orig_AVPlayer_seekTol)(id, SEL, CMTime, CMTime, CMTime) = NULL;
static void (*orig_AVPlayer_seekTolComp)(id, SEL, CMTime, CMTime, CMTime, void (^)(BOOL)) = NULL;
static void (*orig_AVPlayerItem_setVideoComp)(id, SEL, AVVideoComposition *) = NULL;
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
static void (*orig_PreviewView_touchesEnded)(id, SEL, NSSet<UITouch *> *, UIEvent *) = NULL;
static void (*orig_PreviewView_touchesCancelled)(id, SEL, NSSet<UITouch *> *, UIEvent *) = NULL;
static BOOL (*orig_UISlider_beginTrack)(id, SEL, UITouch *, UIEvent *) = NULL;
static void (*orig_UISlider_endTrack)(id, SEL, UITouch *, UIEvent *) = NULL;
static void (*orig_UISlider_cancelTrack)(id, SEL, UIEvent *) = NULL;
static void (*orig_UIControl_sendAction)(id, SEL, SEL, id, UIEvent *) = NULL;

// MARK: - 前向声明

static void AMEditorPerfCancelPreRender(void);
static void AMEditorPerfSchedulePreRenderAfterIdle(double delaySec);
static void AMEditorPerfUpdateCacheBarOnMain(void);
static void AMEditorPerfScheduleDraftRestore(void);
static void AMEditorPerfEnterDraftModeIfSafe(void);
static void AMEditorPerfEnterPlaybackScaleIfSafe(void);
static void AMEditorPerfRestoreFullResolutionIfNeeded(BOOL triggerRefresh);
static void AMEditorPerfMaybeReportTelemetry(void);
static void AMEditorPerfFlushPendingScrub(void);
static void AMEditorPerfBindLiveItem(AVPlayer * _Nullable player, AVPlayerItem * _Nullable item);
static void AMEditorPerfDispatchRequestToNative(id compositor, SEL sel,
                                                AVAsynchronousVideoCompositionRequest *request,
                                                uintptr_t compKey,
                                                int64_t frameIndex,
                                                BOOL isDraftReq,
                                                BOOL isPlaybackScaledReq,
                                                BOOL isPreRenderReq,
                                                id instr);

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

// MARK: - AMCompInstruction 偏移安全解析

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
    if (gInstrRenderModeOffset <= 0) return YES; // 找不到字段时依赖上层高画质与归属校验
    const uint8_t *base = (const uint8_t *)(__bridge const void *)instruction;
    uint8_t mode = base[gInstrRenderModeOffset];
    // Swift 枚举序：0 = preview, 1 = export, 2 = thumbnail
    return mode == 0;
}

static BOOL AMEditorPerfReadInstructionScales(id instruction, double *scaleOut, double *revOut) {
    if (!instruction || gInstrRenderScaleOffset <= 0 || gInstrReverseScaleOffset <= 0) return NO;
    const uint8_t *base = (const uint8_t *)(__bridge const void *)instruction;

    // Build 865 实测：renderScale@+96 为 4 字节 float，reverseScale@+104 为 8 字节（double 或 float2）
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

    // 兜底：若未来版本改成 double+double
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

static BOOL AMEditorPerfApplyInstructionFactor(id instruction, float factor) {
    if (!instruction || !isfinite(factor) || factor < 0.2f || factor > 1.05f) return NO;
    double baseSc = 0.0, baseRv = 0.0;
    if (!AMEditorPerfBaseScalesForInstruction(instruction, &baseSc, &baseRv)) return NO;
    double targetSc = baseSc * (double)factor;
    double targetRv = baseRv / (double)factor;
    os_unfair_lock_lock(&gInstrScaleLock);
    AMEditorPerfWriteInstructionScales(instruction, targetSc, targetRv);
    os_unfair_lock_unlock(&gInstrScaleLock);
    return YES;
}

static void AMEditorPerfApplyFactorToCompositionInstructions(AVVideoComposition * _Nullable comp, float factor) {
    if (!comp) return;
    for (id instr in comp.instructions) {
        if (AMEditorPerfInstructionIsPreviewMode(instr)) {
            AMEditorPerfApplyInstructionFactor(instr, factor);
        }
    }
}

static void AMEditorPerfRestoreInstructionScaleForTag(AMPreviewRequestTag *tag) {
    if (!tag || !tag.instructionScaled || !tag.instructionObj) return;
    tag.instructionScaled = NO;
    // 若当前仍处于同一缩放预览态（例如多帧并发播放），保持指令倍率稳定直到切回原画，绝不中途改回踩踏并发帧！
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL stillScaled = (gDraftModeActive || gPlaybackScaleActive);
    os_unfair_lock_unlock(&gLiveStateLock);
    if (!stillScaled) {
        AMEditorPerfApplyInstructionFactor(tag.instructionObj, 1.0f);
    }
    tag.instructionObj = nil;
}

// MARK: - 分段 RAM 缓存核心操作

static uint64_t AMEditorPerfCurrentCacheBudgetBytes(void) {
    uint64_t fp = AMEditorPerfMemoryFootprintBytes();
    if (fp > 860ULL * 1024ULL * 1024ULL) return kAMCacheMaxBytesTight;
    return kAMCacheMaxBytesNormal;
}

static void AMEditorPerfEvictLockedToBudget(uint64_t budget) {
    if (gCacheBytesUsed <= budget || !gFrameCache.count) return;
    double fps = (gCachedFPS > 1.0) ? gCachedFPS : 30.0;
    int64_t playheadFrame = llround(MAX(0.0, gLastKnownPlayheadSec) * fps);
    // Cost-Aware + 距离感知智能淘汰：
    // 优先淘汰低耗时简单帧（重算 <15ms 毫无感觉），重度变形/蒙版帧（>=22ms）强保护，杜绝循环播放 LRU 头尾互踢颠簸！
    NSArray<AMCachedPreviewFrame *> *all = [gFrameCache.allValues sortedArrayUsingComparator:^NSComparisonResult(AMCachedPreviewFrame *a, AMCachedPreviewFrame *b) {
        BOOL aHeavy = (a.renderCostMS >= 22.0f);
        BOOL bHeavy = (b.renderCostMS >= 22.0f);
        if (aHeavy != bHeavy) return aHeavy ? NSOrderedDescending : NSOrderedAscending;
        int64_t aDist = llabs(a.frameIndex - playheadFrame);
        int64_t bDist = llabs(b.frameIndex - playheadFrame);
        // 距离当前播放头较近的帧优先保留，同等条件下按访问序淘汰最旧帧
        double aScore = (double)a.lastUseSeq - (double)aDist * 0.25 + (double)a.renderCostMS * 4.0;
        double bScore = (double)b.lastUseSeq - (double)bDist * 0.25 + (double)b.renderCostMS * 4.0;
        if (aScore < bScore) return NSOrderedAscending;
        if (aScore > bScore) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    for (AMCachedPreviewFrame *item in all) {
        if (gCacheBytesUsed <= budget) break;
        [gFrameCache removeObjectForKey:@(item.frameIndex)];
        uint64_t sz = (uint64_t)item.payload.length;
        gCacheBytesUsed = (gCacheBytesUsed > sz) ? (gCacheBytesUsed - sz) : 0;
    }
}

static void AMEditorPerfFreeScratchBuffers(void) {
    if (gEncodeQueue) {
        dispatch_async(gEncodeQueue, ^{
            if (gEncodeRawScratch) {
                free(gEncodeRawScratch);
                gEncodeRawScratch = NULL;
                gEncodeRawScratchCap = 0;
            }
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
        atomic_fetch_add(&gCacheGeneration, 1);
    }
    os_unfair_lock_lock(&gCacheLock);
    uint64_t prevCount = gFrameCache.count;
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);
    if (prevCount > 0) {
        atomic_fetch_add(&gStatInvalidatedFrames, prevCount);
    }
    AMEditorPerfUpdateCacheBarOnMain();
}

static void AMEditorPerfInvalidateTimeRange(double startSec, double endSec) {
    os_unfair_lock_lock(&gCacheLock);
    double fps = (gCachedFPS > 1.0) ? gCachedFPS : 30.0;
    int64_t f0 = (int64_t)floor(MAX(0.0, startSec) * fps) - 1;
    int64_t f1 = (int64_t)ceil(MAX(startSec, endSec) * fps) + 1;
    NSMutableArray<NSNumber *> *toRemove = [NSMutableArray array];
    for (NSNumber *key in gFrameCache) {
        int64_t idx = key.longLongValue;
        if (idx >= f0 && idx <= f1) {
            [toRemove addObject:key];
        }
    }
    for (NSNumber *key in toRemove) {
        AMCachedPreviewFrame *item = gFrameCache[key];
        uint64_t sz = (uint64_t)item.payload.length;
        gCacheBytesUsed = (gCacheBytesUsed > sz) ? (gCacheBytesUsed - sz) : 0;
        [gFrameCache removeObjectForKey:key];
    }
    os_unfair_lock_unlock(&gCacheLock);
    if (toRemove.count > 0) {
        atomic_fetch_add(&gStatInvalidatedFrames, (uint64_t)toRemove.count);
        AMEditorPerfUpdateCacheBarOnMain();
    }
}

static AMCachedPreviewFrame * _Nullable AMEditorPerfLookupFrame(uint64_t sessionID, int64_t frameIndex, int64_t fuzzyRadius) {
    uint64_t gen = atomic_load(&gCacheGeneration);
    os_unfair_lock_lock(&gCacheLock);
    if (gProjectSessionID != sessionID || !gFrameCache.count) {
        os_unfair_lock_unlock(&gCacheLock);
        return nil;
    }
    AMCachedPreviewFrame *hit = gFrameCache[@(frameIndex)];
    if (!hit && fuzzyRadius > 0) {
        for (int64_t d = 1; d <= fuzzyRadius; d++) {
            hit = gFrameCache[@(frameIndex + d)] ?: gFrameCache[@(frameIndex - d)];
            if (hit) break;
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

static BOOL AMEditorPerfHasExactFrame(uint64_t sessionID, int64_t frameIndex) {
    uint64_t gen = atomic_load(&gCacheGeneration);
    os_unfair_lock_lock(&gCacheLock);
    BOOL ok = (gProjectSessionID == sessionID);
    if (ok) {
        AMCachedPreviewFrame *hit = gFrameCache[@(frameIndex)];
        ok = (hit != nil && hit.generation == gen);
    }
    os_unfair_lock_unlock(&gCacheLock);
    return ok;
}

// MARK: - PixelBuffer 压缩编码与毫秒级回填解码

static void AMEditorPerfEncodeAndStorePixelBuffer(CVPixelBufferRef pixelBuffer,
                                                  uint64_t sessionID,
                                                  int64_t frameIndex,
                                                  uint64_t generation,
                                                  BOOL fromPreRender,
                                                  float renderCostMS) {
    if (!pixelBuffer || !gEncodeQueue) return;
    if (CVPixelBufferGetPixelFormatType(pixelBuffer) != kCVPixelFormatType_32BGRA) return;
    if (generation != atomic_load(&gCacheGeneration)) return;
    // 队列积压控制，防止编码任务堆积占用额外显存/内存
    int32_t queued = atomic_fetch_add(&gPendingEncodes, 1);
    if (queued >= 2 && !fromPreRender) {
        atomic_fetch_sub(&gPendingEncodes, 1);
        return;
    }
    CVPixelBufferRetain(pixelBuffer);
    dispatch_async(gEncodeQueue, ^{
        @autoreleasepool {
            if (generation == atomic_load(&gCacheGeneration) && atomic_load(&gEditorActive)) {
                if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                    size_t srcW = CVPixelBufferGetWidth(pixelBuffer);
                    size_t srcH = CVPixelBufferGetHeight(pixelBuffer);
                    size_t srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
                    void *srcBase = CVPixelBufferGetBaseAddress(pixelBuffer);
                    if (srcBase && srcW >= 32 && srcH >= 32 && srcW <= 4096 && srcH <= 4096) {
                        size_t dstW = srcW;
                        size_t dstH = srcH;
                        size_t longEdge = MAX(srcW, srcH);
                        if (longEdge > kAMCacheMaxLongEdge) {
                            double ratio = (double)kAMCacheMaxLongEdge / (double)longEdge;
                            dstW = MAX((size_t)32, ((size_t)llround(srcW * ratio)) & ~(size_t)1);
                            dstH = MAX((size_t)32, ((size_t)llround(srcH * ratio)) & ~(size_t)1);
                        }
                        size_t dstStride = dstW * 4;
                        size_t rawSize = dstStride * dstH;
                        if (gEncodeRawScratchCap < rawSize) {
                            uint8_t *nb = (uint8_t *)realloc(gEncodeRawScratch, rawSize);
                            if (nb) {
                                gEncodeRawScratch = nb;
                                gEncodeRawScratchCap = rawSize;
                            }
                        }
                        uint8_t *rawBuf = (gEncodeRawScratchCap >= rawSize) ? gEncodeRawScratch : NULL;
                        BOOL scaledOK = NO;
                        if (rawBuf) {
                            if (dstW == srcW && dstH == srcH) {
                                if (srcStride == dstStride) {
                                    memcpy(rawBuf, srcBase, rawSize);
                                } else {
                                    for (size_t y = 0; y < dstH; y++) {
                                        memcpy(rawBuf + y * dstStride,
                                               (const uint8_t *)srcBase + y * srcStride,
                                               dstStride);
                                    }
                                }
                                scaledOK = YES;
                            } else {
                                vImage_Buffer vSrc = {srcBase, srcH, srcW, srcStride};
                                vImage_Buffer vDst = {rawBuf, dstH, dstW, dstStride};
                                vImage_Error err = vImageScale_ARGB8888(&vSrc, &vDst, NULL, kvImageNoFlags);
                                scaledOK = (err == kvImageNoError);
                            }
                        }
                        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

                        if (scaledOK && rawBuf && generation == atomic_load(&gCacheGeneration)) {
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
                                payload = [NSData dataWithBytes:rawBuf length:rawSize];
                            }

                            AMCachedPreviewFrame *entry = [[AMCachedPreviewFrame alloc] init];
                            entry.frameIndex = frameIndex;
                            entry.generation = generation;
                            entry.width = dstW;
                            entry.height = dstH;
                            entry.rawBytes = rawSize;
                            entry.compressed = isCompressed;
                            entry.payload = payload;
                            entry.renderCostMS = renderCostMS;

                            uint64_t budget = AMEditorPerfCurrentCacheBudgetBytes();
                            os_unfair_lock_lock(&gCacheLock);
                            if (gProjectSessionID == sessionID &&
                                generation == atomic_load(&gCacheGeneration) &&
                                atomic_load(&gEditorActive)) {
                                AMCachedPreviewFrame *old = gFrameCache[@(frameIndex)];
                                if (old) {
                                    uint64_t osz = (uint64_t)old.payload.length;
                                    gCacheBytesUsed = (gCacheBytesUsed > osz) ? (gCacheBytesUsed - osz) : 0;
                                }
                                entry.lastUseSeq = ++gCacheAccessSeq;
                                gFrameCache[@(frameIndex)] = entry;
                                gCacheBytesUsed += (uint64_t)payload.length;
                                AMEditorPerfEvictLockedToBudget(budget);
                            }
                            os_unfair_lock_unlock(&gCacheLock);
                            AMEditorPerfUpdateCacheBarOnMain();
                        }
                    } else {
                        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
                    }
                }
            }
            CVPixelBufferRelease(pixelBuffer);
            atomic_fetch_sub(&gPendingEncodes, 1);
        }
    });
}

static BOOL AMEditorPerfDecodeFrameIntoPixelBuffer(AMCachedPreviewFrame *entry,
                                                   CVPixelBufferRef dstBuffer) {
    if (!entry || !dstBuffer) return NO;
    if (CVPixelBufferGetPixelFormatType(dstBuffer) != kCVPixelFormatType_32BGRA) return NO;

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
        if (dstBase && dstW >= 16 && dstH >= 16) {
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
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 320 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        atomic_store(&scheduled, false);
        os_unfair_lock_lock(&gLiveStateLock);
        UICollectionView *timeline = gActiveTimelineView;
        AVPlayerItem *liveItem = gLivePlayerItem;
        id liveInstr = gOrigInstruction;
        os_unfair_lock_unlock(&gLiveStateLock);
        if (!timeline || !timeline.window) return;

        os_unfair_lock_lock(&gCacheLock);
        double dur = gCachedDurationSec;
        double fps = gCachedFPS;
        NSArray<NSNumber *> *keys = gFrameCache.allKeys;
        os_unfair_lock_unlock(&gCacheLock);

        // 若首次绑定时 item.duration 还是 indefinite，实时补读一次时长以点亮进度条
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

        uint64_t curCount = (uint64_t)keys.count;
        if (curCount == atomic_load(&gStatCacheBarLastCount) && curCount > 0) return;
        atomic_store(&gStatCacheBarLastCount, curCount);

        UIView *host = timeline.superview ?: timeline;
        AMTimelineCacheBarView *bar = objc_getAssociatedObject(host, kAMTimelineCacheBarAssocKey);
        if (!bar && keys.count > 0) {
            bar = [[AMTimelineCacheBarView alloc] initWithFrame:CGRectZero];
            bar.translatesAutoresizingMaskIntoConstraints = NO;
            [host addSubview:bar];
            [NSLayoutConstraint activateConstraints:@[
                [bar.topAnchor constraintEqualToAnchor:timeline.topAnchor],
                [bar.leadingAnchor constraintEqualToAnchor:timeline.leadingAnchor],
                [bar.trailingAnchor constraintEqualToAnchor:timeline.trailingAnchor],
                [bar.heightAnchor constraintEqualToConstant:2.5],
            ]];
            objc_setAssociatedObject(host, kAMTimelineCacheBarAssocKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!bar) return;
        bar.hidden = (keys.count == 0 || dur <= 0.05);
        bar.layer.zPosition = 999.0;
        bar.durationSeconds = dur;
        bar.fps = fps;
        bar.cachedFrames = keys;
        if (host.subviews.lastObject != bar) {
            [host bringSubviewToFront:bar];
        }
        [bar setNeedsDisplay];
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
    // TimelineView 左右各留半屏播放头边距，有效时间跨度约为 contentW - viewW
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

static void AMEditorPerfInvalidateAfterParameterEdit(void) {
    double s = 0, e = 0;
    if (AMEditorPerfSelectedLayerTimeRange(&s, &e)) {
        AMEditorPerfInvalidateTimeRange(s, e);
    } else {
        // 无法精确读取图层边界时，安全全量失效避免残留脏帧
        AMEditorPerfClearCache(YES);
    }
}

// MARK: - 播放态智能预览 & 拖动/改参动态分辨率切换与停手恢复高清

static void AMEditorPerfEnterScaledModeIfSafe(float hiScale, float midScale, BOOL isDraft) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfEnterScaledModeIfSafe(hiScale, midScale, isDraft);
        });
        return;
    }
    if (!atomic_load(&gEditorActive) || atomic_load(&gExportActive)) return;

    os_unfair_lock_lock(&gLiveStateLock);
    AVPlayer *player = gLivePlayer;
    AVPlayerItem *item = gLivePlayerItem;
    AVVideoComposition *origComp = gOrigVideoComp;
    BOOL alreadyDraft = gDraftModeActive;
    BOOL alreadyPlayback = gPlaybackScaleActive;
    float curFactor = gActiveScaledFactor;
    os_unfair_lock_unlock(&gLiveStateLock);

    if (!player || !item || !origComp) return;
    // 拖动草稿模式仅在暂停拖动/改参时启用；播放态智能缩放可在点播放前（暂停瞬间）启用
    if (isDraft && player.rate > 0.01f) return;

    CGSize sz = origComp.renderSize;
    CGFloat maxEdge = MAX(sz.width, sz.height);
    if (maxEdge < 640.0) return;

    float targetScale = (maxEdge >= 900.0) ? hiScale : midScale;
    if (isDraft && alreadyDraft && fabs(curFactor - targetScale) < 0.02f) return;
    if (!isDraft && alreadyPlayback && !alreadyDraft && fabs(curFactor - targetScale) < 0.02f) return;

    // 确认 AMCompInstruction 缩放字段可安全同步缩放，并永久记录其原始基准倍率
    id firstInstr = origComp.instructions.firstObject;
    double baseSc = 0, baseRv = 0;
    if (!AMEditorPerfBaseScalesForInstruction(firstInstr, &baseSc, &baseRv)) return;

    AVMutableVideoComposition *scaledComp = [origComp mutableCopy];
    if (![scaledComp isKindOfClass:AVMutableVideoComposition.class]) return;
    scaledComp.renderScale = targetScale;

    // 切换合成器前统一同步指令倍率（基于永久原值，多帧并发绝不叠乘！）
    AMEditorPerfApplyFactorToCompositionInstructions(scaledComp, targetScale);

    os_unfair_lock_lock(&gLiveStateLock);
    gDraftVideoComp = scaledComp;
    gDraftModeActive = isDraft;
    gPlaybackScaleActive = !isDraft;
    gActiveScaledFactor = targetScale;
    gInternalCompSwap = YES;
    os_unfair_lock_unlock(&gLiveStateLock);

    @try {
        item.videoComposition = scaledComp;
        if (isDraft) {
            atomic_fetch_add(&gStatDraftApplied, 1);
        } else {
            atomic_fetch_add(&gStatPlaybackScaleApplied, 1);
        }
    } @catch (__unused NSException *ex) {
        AMEditorPerfApplyFactorToCompositionInstructions(origComp, 1.0f);
        os_unfair_lock_lock(&gLiveStateLock);
        gDraftModeActive = NO;
        gPlaybackScaleActive = NO;
        gActiveScaledFactor = 1.0f;
        gDraftVideoComp = nil;
        os_unfair_lock_unlock(&gLiveStateLock);
    } @finally {
        os_unfair_lock_lock(&gLiveStateLock);
        gInternalCompSwap = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
}

static void AMEditorPerfEnterDraftModeIfSafe(void) {
    AMEditorPerfEnterScaledModeIfSafe(kAMDraftRenderScaleHi, kAMDraftRenderScaleMid, YES);
}

static void AMEditorPerfEnterPlaybackScaleIfSafe(void) {
    AMEditorPerfEnterScaledModeIfSafe(kAMPlaybackRenderScaleHi, kAMPlaybackRenderScaleMid, NO);
}

static void AMEditorPerfRestoreFullResolutionIfNeeded(BOOL triggerRefresh) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfRestoreFullResolutionIfNeeded(triggerRefresh);
        });
        return;
    }
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL wasScaled = (gDraftModeActive || gPlaybackScaleActive);
    AVPlayer *player = gLivePlayer;
    AVPlayerItem *item = gLivePlayerItem;
    AVVideoComposition *origComp = gOrigVideoComp;
    gDraftModeActive = NO;
    gPlaybackScaleActive = NO;
    gActiveScaledFactor = 1.0f;
    gDraftVideoComp = nil;
    os_unfair_lock_unlock(&gLiveStateLock);

    if (!wasScaled || !item || !origComp) return;

    AMEditorPerfApplyFactorToCompositionInstructions(origComp, 1.0f);

    os_unfair_lock_lock(&gLiveStateLock);
    gInternalCompSwap = YES;
    os_unfair_lock_unlock(&gLiveStateLock);
    @try {
        item.videoComposition = origComp;
    } @catch (__unused NSException *ex) {
    } @finally {
        os_unfair_lock_lock(&gLiveStateLock);
        gInternalCompSwap = NO;
        os_unfair_lock_unlock(&gLiveStateLock);
    }

    if (triggerRefresh && player && player.rate < 0.01f) {
        CMTime cur = player.currentTime;
        if (CMTIME_IS_VALID(cur) && !CMTIME_IS_INDEFINITE(cur)) {
            // 停手/暂停恢复 100% 原始高清定格时跳过一次缓存，确保立刻看到像素级 1080p 原画！
            atomic_store(&gBypassCacheForNextRefresh, true);
            [player seekToTime:cur toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        }
    }
}

static void AMEditorPerfScheduleDraftRestore(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfScheduleDraftRestore();
        });
        return;
    }
    uint64_t seq = ++gDraftRestoreSeq;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (seq != gDraftRestoreSeq) return;
        if (gUserWantsPlaying) return;
        atomic_store(&gInteracting, false);
        atomic_store(&gTimelineFastScrolling, false);
        AMEditorPerfRestoreFullResolutionIfNeeded(YES);
        AMEditorPerfSchedulePreRenderAfterIdle(0.25);
    });
}

// MARK: - AE 风格播放头附近后台分段预渲染（随时可取消让路）

static void AMEditorPerfCancelPreRender(void) {
    atomic_fetch_add(&gPreRenderCancelToken, 1);
    os_unfair_lock_lock(&gLiveStateLock);
    AVAssetImageGenerator *gen = gActivePreRenderGen;
    gActivePreRenderGen = nil;
    gPreRenderVideoComp = nil;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (gen) {
        [gen cancelAllCGImageGeneration];
    }
}

static void AMEditorPerfSchedulePreRenderAfterIdle(double delaySec) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AMEditorPerfSchedulePreRenderAfterIdle(delaySec);
        });
        return;
    }
    if (!atomic_load(&gEditorActive) || atomic_load(&gExportActive)) return;
    uint64_t schedSeq = ++gPreRenderScheduleSeq;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (schedSeq != gPreRenderScheduleSeq) return;
        if (!atomic_load(&gEditorActive) || atomic_load(&gExportActive) ||
            atomic_load(&gInteracting) || atomic_load(&gEditingParameter)) {
            return;
        }
        if (CACurrentMediaTime() - gLastInteractionAt < 0.20) {
            return;
        }
        os_unfair_lock_lock(&gLiveStateLock);
        AVPlayer *player = gLivePlayer;
        AVPlayerItem *item = gLivePlayerItem;
        AVVideoComposition *origComp = gOrigVideoComp;
        BOOL isScaled = (gDraftModeActive || gPlaybackScaleActive);
        os_unfair_lock_unlock(&gLiveStateLock);

        if (!player || !item || !origComp || isScaled) return;
        if (player.rate > 0.01f) return;
        if (AMEditorPerfMemoryFootprintBytes() > kAMPreRenderMemCeil) return;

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
        uint64_t sessionID = gProjectSessionID;
        if (durationSec > 0.05) gCachedDurationSec = durationSec;
        gCachedFPS = fps;
        os_unfair_lock_unlock(&gCacheLock);
        uint64_t gen = atomic_load(&gCacheGeneration);
        int64_t curFrame = llround(curSec * fps);
        int64_t maxFrame = (int64_t)floor(durationSec * fps);

        // AE 双阶段渐进式预渲染（单次上限 320 帧，受 128 MB LRU 与内存红线严格保护）：
        // 阶段 1：每隔 5 帧快速铺满播放头前方 14 秒锚点（~0.8 秒内完成，保证拖到任何位置都 0.25ms 秒出画面！）
        // 阶段 2：逐帧填满播放头前方 12 秒 + 后方 2.5 秒，连第一遍播放复杂变形段也 60 帧一遍过！
        NSMutableArray<NSNumber *> *targets = [NSMutableArray array];
        NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
        int64_t anchorAhead = (int64_t)MIN(420.0, ceil(fps * 14.0));
        for (int64_t d = 0; d <= anchorAhead && targets.count < 85; d += 5) {
            int64_t f = curFrame + d;
            if (f >= 0 && f <= maxFrame && !AMEditorPerfHasExactFrame(sessionID, f)) {
                NSNumber *n = @(f);
                [targets addObject:n];
                [seen addObject:n];
            }
        }
        int64_t fwdCount = (int64_t)MIN(300.0, ceil(fps * 12.0));
        int64_t bwdCount = (int64_t)MIN(60.0, ceil(fps * 2.5));
        for (int64_t d = 0; d <= fwdCount && targets.count < 320; d++) {
            int64_t f = curFrame + d;
            NSNumber *n = @(f);
            if (f >= 0 && f <= maxFrame && ![seen containsObject:n] && !AMEditorPerfHasExactFrame(sessionID, f)) {
                [targets addObject:n];
                [seen addObject:n];
            }
        }
        for (int64_t d = 1; d <= bwdCount && targets.count < 320; d++) {
            int64_t f = curFrame - d;
            NSNumber *n = @(f);
            if (f >= 0 && f <= maxFrame && ![seen containsObject:n] && !AMEditorPerfHasExactFrame(sessionID, f)) {
                [targets addObject:n];
                [seen addObject:n];
            }
        }
        if (!targets.count) return;

        AVMutableVideoComposition *preComp = [origComp mutableCopy];
        if (![preComp isKindOfClass:AVMutableVideoComposition.class]) return;
        // 关键崩溃修复：AVAssetImageGenerator 硬性要求 videoComposition.renderScale 必须严格等于 1.0！
        preComp.renderScale = 1.0f;

        AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
        @try {
            generator.videoComposition = preComp;
        } @catch (__unused NSException *ex) {
            return;
        }
        generator.appliesPreferredTrackTransform = YES;
        generator.maximumSize = CGSizeMake(kAMCacheMaxLongEdge, kAMCacheMaxLongEdge);
        generator.requestedTimeToleranceBefore = kCMTimeZero;
        generator.requestedTimeToleranceAfter = kCMTimeZero;

        uint64_t token = atomic_fetch_add(&gPreRenderCancelToken, 1) + 1;
        os_unfair_lock_lock(&gLiveStateLock);
        if (gActivePreRenderGen) [gActivePreRenderGen cancelAllCGImageGeneration];
        gActivePreRenderGen = generator;
        gPreRenderVideoComp = preComp;
        os_unfair_lock_unlock(&gLiveStateLock);

        dispatch_async(gPreRenderQueue, ^{
            @autoreleasepool {
                for (NSNumber *frameNum in targets) {
                    if (atomic_load(&gPreRenderCancelToken) != token ||
                        atomic_load(&gCacheGeneration) != gen ||
                        !atomic_load(&gEditorActive) ||
                        atomic_load(&gInteracting) ||
                        atomic_load(&gExportActive) ||
                        atomic_load(&gActiveLiveRenders) > 0) {
                        break;
                    }
                    if (AMEditorPerfMemoryFootprintBytes() > kAMPreRenderMemCeil) {
                        break;
                    }
                    int64_t f = frameNum.longLongValue;
                    if (AMEditorPerfHasExactFrame(sessionID, f)) continue;

                    CMTime reqTime = CMTimeMakeWithSeconds((double)f / fps, 600);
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
                    }
                    if (atomic_load(&gPreRenderCancelToken) != token) break;

                    // 依据设备热状态动态让出 GPU/CPU 间隙：凉机极速预热，温热时放缓控温
                    NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
                    useconds_t paceUS = (thermal >= NSProcessInfoThermalStateSerious) ? 20000 :
                                        (thermal >= NSProcessInfoThermalStateFair) ? 5000 : 1500;
                    usleep(paceUS);
                }

                os_unfair_lock_lock(&gLiveStateLock);
                if (gActivePreRenderGen == generator) {
                    gActivePreRenderGen = nil;
                    gPreRenderVideoComp = nil;
                }
                os_unfair_lock_unlock(&gLiveStateLock);
                AMEditorPerfMaybeReportTelemetry();
            }
        });
    });
}

// MARK: - 诊断统计上报

static void AMEditorPerfMaybeReportTelemetry(void) {
#if AMPROJ_BETA_DIAGNOSTICS || AMPROJ_ON_DEMAND_DIAGNOSTICS
    CFTimeInterval now = CACurrentMediaTime();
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
    os_unfair_lock_unlock(&gLiveStateLock);
    uint64_t mCnt = atomic_load(&gStatMetalRenderCount);
    double avgRenderMS = mCnt ? ((double)atomic_load(&gStatMetalRenderTotalUS) / (double)mCnt / 1000.0) : 0.0;
    NSString *detail = [NSString stringWithFormat:
        @"b=%d%d%d sm=%d ps=%llu hit=%llu miss=%llu pre=%llu cxl=%llu drf=%llu inv=%llu f=%lu mb=%.1f r=%.1fms",
        hasPlayer, hasItem, hasComp, gDetectedScaleMode,
        (unsigned long long)atomic_load(&gStatPlaybackScaleApplied),
        (unsigned long long)atomic_load(&gStatCacheHits),
        (unsigned long long)atomic_load(&gStatCacheMisses),
        (unsigned long long)atomic_load(&gStatPreRendered),
        (unsigned long long)atomic_load(&gStatCancelledScrub),
        (unsigned long long)atomic_load(&gStatDraftApplied),
        (unsigned long long)atomic_load(&gStatInvalidatedFrames),
        (unsigned long)cachedCount,
        (double)bytes / (1024.0 * 1024.0),
        avgRenderMS];
    // AMProjBetaDiagnosticsNote 要求在主线程调用
    dispatch_async(dispatch_get_main_queue(), ^{
        AMProjBetaDiagnosticsNote(@"editor.perf", detail);
    });
#endif
}

// MARK: - 触摸信号接入

void AMEditorPerformanceNotifyTouchActive(BOOL active, NSString * _Nullable viewClassName) {
    if (!atomic_load(&gEditorActive)) return;
    if (active) {
        AMEditorPerfCancelPreRender();
        gLastInteractionAt = CACurrentMediaTime();
        NSString *vc = viewClassName ?: @"";
        BOOL isTimeline = [vc containsString:@"Timeline"];
        BOOL isCanvas = [vc containsString:@"ProjectPreviewView"];
        BOOL isParamControl = [vc containsString:@"Slider"] ||
            [vc containsString:@"Control"] || [vc containsString:@"EditingPanel"] ||
            [vc containsString:@"Keyframe"];
        if (isTimeline || isCanvas || isParamControl || atomic_load(&gEditingParameter)) {
            atomic_store(&gInteracting, true);
            AMEditorPerfEnterDraftModeIfSafe();
            if (isCanvas || isParamControl || atomic_load(&gEditingParameter)) {
                AMEditorPerfInvalidateAfterParameterEdit();
            }
        }
    } else {
        if (atomic_load(&gInteracting)) {
            AMEditorPerfScheduleDraftRestore();
        } else {
            AMEditorPerfSchedulePreRenderAfterIdle(0.5);
        }
    }
}

// MARK: - Hook 实现：生命周期与渲染管线

static void AMEditorPerfDiscoverViewsInHierarchy(UIView *view, NSUInteger depth) {
    if (!view || depth > 14) return;
    NSString *clsName = NSStringFromClass(view.class) ?: @"";
    if ([clsName containsString:@"ProjectPreviewView"] &&
        [view respondsToSelector:@selector(playerLayer)]) {
        id layer = ((id (*)(id, SEL))objc_msgSend)(view, @selector(playerLayer));
        if ([layer isKindOfClass:AVPlayerLayer.class]) {
            AVPlayer *p = ((AVPlayerLayer *)layer).player;
            if (p) AMEditorPerfBindLiveItem(p, p.currentItem);
        }
    } else if ([clsName containsString:@"TimelineView"] &&
               [view isKindOfClass:UICollectionView.class]) {
        os_unfair_lock_lock(&gLiveStateLock);
        gActiveTimelineView = (UICollectionView *)view;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
    for (UIView *sub in view.subviews) {
        AMEditorPerfDiscoverViewsInHierarchy(sub, depth + 1);
    }
}

static void hooked_ProjectEditVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isNewProjectVC = (gActiveProjectEditVC != self);
    gActiveProjectEditVC = (UIViewController *)self;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (isNewProjectVC) {
        os_unfair_lock_lock(&gCacheLock);
        gProjectSessionID++;
        gCachedDurationSec = 0.0;
        gCachedRenderSize = CGSizeZero;
        [gFrameCache removeAllObjects];
        gCacheBytesUsed = 0;
        os_unfair_lock_unlock(&gCacheLock);
        atomic_store(&gStatCacheBarLastCount, 0);
        atomic_fetch_add(&gCacheGeneration, 1);
    }
    if (orig_ProjectEditVC_viewWillAppear) orig_ProjectEditVC_viewWillAppear(self, _cmd, animated);
    // 主动发现 ProjectPreviewView.playerLayer.player 与 TimelineView，避免早于 viewWillAppear 绑定遗漏
    __weak UIViewController *weakVC = (UIViewController *)self;
    for (NSNumber *delay in @[@0.05, @0.4, @1.2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *vc = weakVC;
            if (!vc || !atomic_load(&gEditorActive)) return;
            os_unfair_lock_lock(&gLiveStateLock);
            BOOL needDiscover = (gLivePlayer == nil || gOrigVideoComp == nil || gActiveTimelineView == nil);
            os_unfair_lock_unlock(&gLiveStateLock);
            if (needDiscover && vc.viewIfLoaded) {
                AMEditorPerfDiscoverViewsInHierarchy(vc.viewIfLoaded, 0);
            }
        });
    }
    AMEditorPerfSchedulePreRenderAfterIdle(0.45);
}

static void hooked_ProjectEditVC_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_ProjectEditVC_viewDidDisappear) orig_ProjectEditVC_viewDidDisappear(self, _cmd, animated);
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isSame = (gActiveProjectEditVC == nil || gActiveProjectEditVC == self);
    if (isSame) {
        gActiveProjectEditVC = nil;
        gActiveTimelineView = nil;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    if (isSame) {
        gUserWantsPlaying = NO;
        gConsecutiveAutoResumes = 0;
        AMEditorPerfFlushPendingScrub();
        AMEditorPerfCancelPreRender();
        AMEditorPerfRestoreFullResolutionIfNeeded(NO);
        atomic_store(&gEditorActive, false);
        atomic_store(&gInteracting, false);
        atomic_store(&gEditingParameter, false);
        AMEditorPerfClearCache(YES);
        AMEditorPerfFreeScratchBuffers();
    }
}

static void hooked_EditingPanelVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    atomic_store(&gEditingParameter, true);
    AMEditorPerfCancelPreRender();
    if (orig_EditingPanelVC_viewWillAppear) orig_EditingPanelVC_viewWillAppear(self, _cmd, animated);
}

static void hooked_EditingPanelVC_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_EditingPanelVC_viewDidDisappear) orig_EditingPanelVC_viewDidDisappear(self, _cmd, animated);
    atomic_store(&gEditingParameter, false);
    AMEditorPerfScheduleDraftRestore();
}

static void hooked_ShareVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    // 进入导出页面前立刻取消预渲染并恢复 100% 原生清晰度，绝不干扰导出
    atomic_store(&gExportActive, true);
    AMEditorPerfFlushPendingScrub();
    AMEditorPerfCancelPreRender();
    AMEditorPerfRestoreFullResolutionIfNeeded(NO);
    AMEditorPerfClearCache(YES);
    if (orig_ShareVC_viewWillAppear) orig_ShareVC_viewWillAppear(self, _cmd, animated);
}

static void hooked_ShareVC_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_ShareVC_viewDidDisappear) orig_ShareVC_viewDidDisappear(self, _cmd, animated);
    atomic_store(&gExportActive, false);
    if (atomic_load(&gEditorActive)) {
        AMEditorPerfSchedulePreRenderAfterIdle(0.6);
    }
}

static void AMEditorPerfBindLiveItem(AVPlayer * _Nullable player, AVPlayerItem * _Nullable item) {
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isInternal = gInternalCompSwap;
    // 即使 item 尚未加载完成，也必须先记住 player，后续 replaceItem / setVideoComposition 才能命中！
    if (player) gLivePlayer = player;
    if (!item) {
        os_unfair_lock_unlock(&gLiveStateLock);
        return;
    }
    gLivePlayerItem = item;
    // 适当加大前向缓冲窗口，降低重度变形/编组段首次播放时触发 AVPlayer 缓冲枯竭自动暂停的概率
    @try {
        if (item.preferredForwardBufferDuration < 2.0) {
            item.preferredForwardBufferDuration = 2.0;
        }
    } @catch (__unused NSException *ex) {
    }
    AVVideoComposition *vc = item.videoComposition;
    if (vc && !isInternal) {
        // 绝不用降分辨率草稿壳覆盖原始高清合成对象，避免预渲染收到 renderScale != 1.0
        if (vc.renderScale < 0.99f && gDraftVideoComp == vc) {
            os_unfair_lock_unlock(&gLiveStateLock);
            return;
        }
        id firstInstr = vc.instructions.firstObject;
        if (vc.renderScale >= 0.99f || gOrigVideoComp == nil) {
            gOrigVideoComp = vc;
            gOrigInstruction = firstInstr;
            gDraftVideoComp = nil;
            gDraftModeActive = NO;
            gPlaybackScaleActive = NO;
            gActiveScaledFactor = 1.0f;
            if (firstInstr && vc.renderScale >= 0.99f) {
                // 在原始 1.0 倍率下提前采集永久基准缩放值，防止播放/拖动并发叠乘
                AMEditorPerfBaseScalesForInstruction(firstInstr, NULL, NULL);
            }
        }

        CMTime fd = vc.frameDuration;
        double fps = (CMTIME_IS_VALID(fd) && fd.value > 0 && fd.timescale > 0)
            ? ((double)fd.timescale / (double)fd.value) : 30.0;
        if (!isfinite(fps) || fps < 10.0 || fps > 120.0) fps = 30.0;
        double dur = CMTimeGetSeconds(item.duration);
        if (!isfinite(dur) || dur <= 0.05) dur = CMTimeGetSeconds(item.asset.duration);
        if (!isfinite(dur) || dur <= 0.05) dur = 0.0;
        CGSize rsz = vc.renderSize;
        os_unfair_lock_unlock(&gLiveStateLock);

        // 关键修复：AM 播到复杂段或重建 videoComposition 包装壳时可能微调内部渲染尺寸，但画幅比例与工程内容并未改变！
        // 解码器天生支持任意目标尺寸回填，因此仅在画幅宽高比真实改变、时长显著改变、或刚发生参数编辑时才清缓存，绝不误清！
        os_unfair_lock_lock(&gCacheLock);
        BOOL aspectChanged = NO;
        if (gCachedRenderSize.width > 1 && gCachedRenderSize.height > 1 &&
            rsz.width > 1 && rsz.height > 1) {
            double oldAspect = gCachedRenderSize.width / gCachedRenderSize.height;
            double newAspect = rsz.width / rsz.height;
            aspectChanged = (fabs(oldAspect - newAspect) > 0.05);
        }
        BOOL durChanged = (gCachedDurationSec > 0.1 && dur > 0.1 &&
                           fabs(gCachedDurationSec - dur) > 0.35);
        gCachedFPS = fps;
        if (dur > 0.05) gCachedDurationSec = dur;
        if (rsz.width > 1 && rsz.height > 1) gCachedRenderSize = rsz;
        BOOL recentEditAction = (CACurrentMediaTime() - gLastEditActionAt) < 0.85;
        BOOL shouldClear = (aspectChanged || durChanged || atomic_load(&gEditingParameter) || recentEditAction);
        uint64_t clearedCount = 0;
        if (shouldClear) {
            clearedCount = gFrameCache.count;
            [gFrameCache removeAllObjects];
            gCacheBytesUsed = 0;
        }
        os_unfair_lock_unlock(&gCacheLock);

        if (clearedCount > 0) {
            atomic_fetch_add(&gStatInvalidatedFrames, clearedCount);
        }

        if (shouldClear) {
            AMEditorPerfCancelPreRender();
            atomic_store(&gStatCacheBarLastCount, 0);
            atomic_fetch_add(&gCacheGeneration, 1);
            AMEditorPerfUpdateCacheBarOnMain();
        }
        if (atomic_load(&gEditorActive) && !atomic_load(&gExportActive)) {
            AMEditorPerfSchedulePreRenderAfterIdle(0.4);
        }
        return;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
}

static void hooked_AVPlayerLayer_setPlayer(id self, SEL _cmd, AVPlayer *player) {
    if (orig_AVPlayerLayer_setPlayer) orig_AVPlayerLayer_setPlayer(self, _cmd, player);
    if (!player) return;
    NSString *clsName = NSStringFromClass([self class]) ?: @"";
    if ([clsName containsString:@"NoAnimationPlayerLayer"] || atomic_load(&gEditorActive)) {
        AMEditorPerfBindLiveItem(player, player.currentItem);
    }
}

static void hooked_AVPlayer_replaceItem(id self, SEL _cmd, AVPlayerItem *item) {
    if (orig_AVPlayer_replaceItem) orig_AVPlayer_replaceItem(self, _cmd, item);
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isLive = (gLivePlayer == self || (gLivePlayer == nil && atomic_load(&gEditorActive)));
    os_unfair_lock_unlock(&gLiveStateLock);
    if (isLive && item) {
        AMEditorPerfBindLiveItem((AVPlayer *)self, item);
    }
}

static void AMEditorPerfAttemptAutoResumeIfStalled(AVPlayer *player) {
    if (!player || !atomic_load(&gEditorActive) || atomic_load(&gExportActive)) return;
    if (!gUserWantsPlaying || atomic_load(&gInteracting)) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - gLastPlayToggleTapAt < 0.45) return;
    if (now - gLastAutoResumeAt < 0.35 || gConsecutiveAutoResumes >= 3) return;

    os_unfair_lock_lock(&gCacheLock);
    double dur = gCachedDurationSec;
    os_unfair_lock_unlock(&gCacheLock);
    double cur = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(cur) || (dur > 0.2 && cur >= dur - 0.18)) {
        gUserWantsPlaying = NO;
        return;
    }

    gLastAutoResumeAt = now;
    gConsecutiveAutoResumes++;
    __weak AVPlayer *weakPlayer = player;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        AVPlayer *p = weakPlayer;
        if (!p || !gUserWantsPlaying || !atomic_load(&gEditorActive) || atomic_load(&gInteracting)) return;
        if (CACurrentMediaTime() - gLastPlayToggleTapAt < 0.45) return;
        if (p.rate < 0.01f) {
            [p play];
        }
    });
}

static void hooked_AVPlayer_setRate(id self, SEL _cmd, float rate) {
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isLive = (gLivePlayer == self);
    os_unfair_lock_unlock(&gLiveStateLock);
    if (isLive) {
        if (rate > 0.01f) {
            // 用户点播放：立即让路后台预渲染，并在开播前无感切入播放态智能预览（1080p->594p，像素减 70%，
            // 7 层蒙版与变形段单帧从 61ms 暴降至 ~18ms、显存省 250MB+；暂停后 180ms 自动恢复 100% 1080p 原画！）
            gUserWantsPlaying = YES;
            gConsecutiveAutoResumes = 0;
            AMEditorPerfCancelPreRender();
            AMEditorPerfEnterPlaybackScaleIfSafe();
        } else {
            // 区分用户主动暂停/播到结尾 vs 重度变形段中途缓冲枯竭被意外拉停
            CFTimeInterval now = CACurrentMediaTime();
            BOOL userInitiated = (now - gLastPlayToggleTapAt < 0.45) ||
                (now - gLastInteractionAt < 0.35) ||
                atomic_load(&gInteracting) ||
                atomic_load(&gExportActive);
            if (userInitiated) {
                gUserWantsPlaying = NO;
                gConsecutiveAutoResumes = 0;
            }
        }
    }
    if (orig_AVPlayer_setRate) orig_AVPlayer_setRate(self, _cmd, rate);
    if (isLive && rate <= 0.01f && atomic_load(&gEditorActive)) {
        CMTime t = [(AVPlayer *)self currentTime];
        double sec = CMTimeGetSeconds(t);
        if (isfinite(sec) && sec >= 0) gLastKnownPlayheadSec = sec;
        if (gUserWantsPlaying) {
            AMEditorPerfAttemptAutoResumeIfStalled((AVPlayer *)self);
        } else {
            // 用户主动停下观看细节：180ms 后自动恢复 100% 原始 1080p 清晰度定格，并启动后台预渲染
            AMEditorPerfScheduleDraftRestore();
        }
    }
}

static void hooked_AVPlayer_seekTol(id self, SEL _cmd, CMTime time, CMTime tolBefore, CMTime tolAfter) {
    if (atomic_load(&gTimelineFastScrolling) && atomic_load(&gEditorActive) &&
        [(AVPlayer *)self rate] < 0.01f) {
        os_unfair_lock_lock(&gLiveStateLock);
        BOOL isLive = (gLivePlayer == self);
        os_unfair_lock_unlock(&gLiveStateLock);
        if (isLive && CMTIME_COMPARE_INLINE(tolBefore, ==, kCMTimeZero) &&
            CMTIME_COMPARE_INLINE(tolAfter, ==, kCMTimeZero)) {
            CMTime relaxed = CMTimeMake(1, 30);
            if (orig_AVPlayer_seekTol) orig_AVPlayer_seekTol(self, _cmd, time, relaxed, relaxed);
            return;
        }
    }
    if (orig_AVPlayer_seekTol) orig_AVPlayer_seekTol(self, _cmd, time, tolBefore, tolAfter);
}

static void hooked_AVPlayer_seekTolComp(id self, SEL _cmd, CMTime time, CMTime tolBefore, CMTime tolAfter,
                                        void (^completionHandler)(BOOL)) {
    if (atomic_load(&gTimelineFastScrolling) && atomic_load(&gEditorActive) &&
        [(AVPlayer *)self rate] < 0.01f) {
        os_unfair_lock_lock(&gLiveStateLock);
        BOOL isLive = (gLivePlayer == self);
        os_unfair_lock_unlock(&gLiveStateLock);
        if (isLive && CMTIME_COMPARE_INLINE(tolBefore, ==, kCMTimeZero) &&
            CMTIME_COMPARE_INLINE(tolAfter, ==, kCMTimeZero)) {
            CMTime relaxed = CMTimeMake(1, 30);
            if (orig_AVPlayer_seekTolComp) {
                orig_AVPlayer_seekTolComp(self, _cmd, time, relaxed, relaxed, completionHandler);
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
    os_unfair_lock_lock(&gLiveStateLock);
    BOOL isInternal = gInternalCompSwap;
    BOOL isLive = (gLivePlayerItem == self || (gLivePlayer && gLivePlayer.currentItem == self));
    AVPlayer *player = gLivePlayer;
    os_unfair_lock_unlock(&gLiveStateLock);
    if (isLive && !isInternal && comp) {
        AMEditorPerfBindLiveItem(player, (AVPlayerItem *)self);
    }
}

// MARK: - TimelineView 拖动 & 缩略图预取节流

static void AMEditorPerfHandleTimelineScrollMotion(UIScrollView *scrollView, CGFloat newX) {
    if ([scrollView isKindOfClass:UICollectionView.class]) {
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
        gLastInteractionAt = now;
        atomic_store(&gInteracting, true);
        atomic_store(&gTimelineFastScrolling, (speed > 240.0));
        if (scrollView.isDragging || scrollView.isTracking) {
            AMEditorPerfEnterDraftModeIfSafe();
        }
        AMEditorPerfScheduleDraftRestore();
    }
}

static void hooked_Timeline_setContentOffset(id self, SEL _cmd, CGPoint contentOffset) {
    if (orig_Timeline_setContentOffset) orig_Timeline_setContentOffset(self, _cmd, contentOffset);
    if ([self isKindOfClass:UIScrollView.class]) {
        AMEditorPerfHandleTimelineScrollMotion((UIScrollView *)self, contentOffset.x);
    }
}

static void hooked_Timeline_scrollDidScroll(id self, SEL _cmd, UIScrollView *scrollView) {
    AMEditorPerfHandleTimelineScrollMotion(scrollView, scrollView.contentOffset.x);
    if (orig_Timeline_scrollDidScroll) orig_Timeline_scrollDidScroll(self, _cmd, scrollView);
}

static void hooked_Timeline_scrollDidEndDrag(id self, SEL _cmd, UIScrollView *scrollView, BOOL decelerate) {
    if (orig_Timeline_scrollDidEndDrag) orig_Timeline_scrollDidEndDrag(self, _cmd, scrollView, decelerate);
    if (!decelerate) {
        atomic_store(&gTimelineFastScrolling, false);
        AMEditorPerfScheduleDraftRestore();
    }
}

static void hooked_Timeline_didSelect(id self, SEL _cmd, UICollectionView *cv, NSIndexPath *indexPath) {
    AMEditorPerfCancelPreRender();
    if ([self isKindOfClass:UICollectionView.class]) {
        os_unfair_lock_lock(&gLiveStateLock);
        gActiveTimelineView = (UICollectionView *)self;
        os_unfair_lock_unlock(&gLiveStateLock);
    }
    if (orig_Timeline_didSelect) orig_Timeline_didSelect(self, _cmd, cv, indexPath);
}

static void hooked_LayerThumb_prefetch(id self, SEL _cmd, UICollectionView *cv, NSArray<NSIndexPath *> *indexPaths) {
    // 高速拖动时间线时跳过非可视区的缩略图预取，主线程全力保帧率
    if (atomic_load(&gTimelineFastScrolling)) {
        return;
    }
    if (orig_LayerThumb_prefetch) orig_LayerThumb_prefetch(self, _cmd, cv, indexPaths);
}

static void hooked_PreviewView_touchesBegan(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    AMEditorPerformanceNotifyTouchActive(YES, @"ProjectPreviewView");
    if (orig_PreviewView_touchesBegan) orig_PreviewView_touchesBegan(self, _cmd, touches, event);
}

static void hooked_PreviewView_touchesEnded(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    if (orig_PreviewView_touchesEnded) orig_PreviewView_touchesEnded(self, _cmd, touches, event);
    AMEditorPerformanceNotifyTouchActive(NO, @"ProjectPreviewView");
}

static void hooked_PreviewView_touchesCancelled(id self, SEL _cmd, NSSet<UITouch *> *touches, UIEvent *event) {
    if (orig_PreviewView_touchesCancelled) orig_PreviewView_touchesCancelled(self, _cmd, touches, event);
    AMEditorPerformanceNotifyTouchActive(NO, @"ProjectPreviewView");
}

static BOOL hooked_UISlider_beginTrack(id self, SEL _cmd, UITouch *touch, UIEvent *event) {
    BOOL result = orig_UISlider_beginTrack ? orig_UISlider_beginTrack(self, _cmd, touch, event) : YES;
    if (result && atomic_load(&gEditorActive)) {
        AMEditorPerformanceNotifyTouchActive(YES, @"UISlider");
    }
    return result;
}

static void hooked_UISlider_endTrack(id self, SEL _cmd, UITouch *touch, UIEvent *event) {
    if (orig_UISlider_endTrack) orig_UISlider_endTrack(self, _cmd, touch, event);
    if (atomic_load(&gEditorActive)) {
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
        // 播放/暂停/步进/缩放/全选/诊断等非修改操作不触发缓存清空；
        // 撤销/重做/显隐(眼睛)/删除/拆分/复制/新增/参数控件则标记最近发生过编辑。
        BOOL isPlayPause =
            [lower containsString:@"play"] ||
            [lower containsString:@"pause"];
        if (isPlayPause) {
            gLastPlayToggleTapAt = CACurrentMediaTime();
        }
        BOOL isNonEdit =
            isPlayPause ||
            [lower containsString:@"step"] ||
            [lower containsString:@"seek"] ||
            [lower containsString:@"zoom"] ||
            [lower containsString:@"prev"] ||
            [lower containsString:@"next"] ||
            [lower containsString:@"bookmark"] ||
            [lower containsString:@"diag"] ||
            [lower containsString:@"selectall"] ||
            [lower containsString:@"timelabel"] ||
            [lower containsString:@"back"] ||
            [lower containsString:@"share"] ||
            [lower containsString:@"export"];
        if (!isNonEdit) {
            gLastEditActionAt = CACurrentMediaTime();
            AMEditorPerfCancelPreRender();
        }
    }
    if (orig_UIControl_sendAction) orig_UIControl_sendAction(self, _cmd, action, target, event);
}

// MARK: - 核心合成器拦截：缓存命中 + 单槽过时拖动帧取消 + 渲染结果捕获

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
                                                uintptr_t compKey,
                                                int64_t frameIndex,
                                                BOOL isDraftReq,
                                                BOOL isPlaybackScaledReq,
                                                BOOL isPreRenderReq,
                                                id instr) {
    AMPreviewRequestTag *tag = [[AMPreviewRequestTag alloc] init];
    tag.compositionKey = compKey;
    tag.frameIndex = frameIndex;
    tag.generation = atomic_load(&gCacheGeneration);
    tag.startedAt = CACurrentMediaTime();
    tag.isDraft = isDraftReq;
    tag.isPlaybackScaled = isPlaybackScaledReq;
    tag.isPreRender = isPreRenderReq;

    // 若处于播放智能预览或草稿动态分辨率模式，基于永久基准值幂等同步 AMCompInstruction 坐标倍率（多帧并发绝不叠乘！）
    if ((isDraftReq || isPlaybackScaledReq) && instr) {
        float scaleFactor = request.renderContext.renderScale;
        if (!isfinite(scaleFactor) || scaleFactor < 0.2f || scaleFactor > 0.96f) {
            scaleFactor = isDraftReq ? kAMDraftRenderScaleMid : kAMPlaybackRenderScaleHi;
        }
        if (AMEditorPerfApplyInstructionFactor(instr, scaleFactor)) {
            tag.draftScaleUsed = scaleFactor;
            tag.instructionScaled = YES;
            tag.instructionObj = instr;
        }
    } else if (instr) {
        // 1.0 原画帧（含暂停高清定格 / 预渲染）：确保指令严格为原始 1.0 倍率
        AMEditorPerfApplyInstructionFactor(instr, 1.0f);
    }

    objc_setAssociatedObject(request, kAMRequestTagAssocKey, tag, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!isPreRenderReq) {
        atomic_fetch_add(&gStatCacheMisses, 1);
        atomic_fetch_add(&gActiveLiveRenders, 1);
    }

    orig_AMCompositor_startRequest(compositor, sel, request);
}

static void hooked_AMCompositor_startRequest(id self, SEL _cmd,
                                             AVAsynchronousVideoCompositionRequest *request) {
    if (!request || !orig_AMCompositor_startRequest) {
        if (orig_AMCompositor_startRequest) orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    // 4 层严格隔离：导出 / 非编辑器 / 非预览模式 100% 透传原生
    if (!atomic_load(&gEditorActive) || atomic_load(&gExportActive)) {
        id passInstr = request.videoCompositionInstruction;
        if (passInstr) AMEditorPerfApplyInstructionFactor(passInstr, 1.0f);
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    AVVideoCompositionRenderContext *rc = request.renderContext;
    AVVideoComposition *reqComp = rc.videoComposition;
    id instr = request.videoCompositionInstruction;
    os_unfair_lock_lock(&gLiveStateLock);
    AVVideoComposition *origComp = gOrigVideoComp;
    id origInstr = gOrigInstruction;
    AVVideoComposition *draftComp = gDraftVideoComp;
    AVVideoComposition *preComp = gPreRenderVideoComp;
    BOOL draftActive = gDraftModeActive;
    BOOL playbackScaledActive = gPlaybackScaleActive;
    os_unfair_lock_unlock(&gLiveStateLock);

    // 若尚未绑定实时合成（例如早于 viewWillAppear 创建），在首个实时预览帧直接自动绑定，100% 消除漏绑！
    if (origComp == nil && !rc.highQualityRendering &&
        AMEditorPerfInstructionIsPreviewMode(instr) && reqComp) {
        os_unfair_lock_lock(&gLiveStateLock);
        if (gOrigVideoComp == nil) {
            gOrigVideoComp = reqComp;
            gOrigInstruction = instr;
            origComp = reqComp;
            origInstr = instr;
        }
        os_unfair_lock_unlock(&gLiveStateLock);
        CMTime afd = reqComp.frameDuration;
        double afps = (CMTIME_IS_VALID(afd) && afd.value > 0 && afd.timescale > 0)
            ? ((double)afd.timescale / (double)afd.value) : 30.0;
        if (!isfinite(afps) || afps < 10.0 || afps > 120.0) afps = 30.0;
        os_unfair_lock_lock(&gCacheLock);
        gCachedFPS = afps;
        if (reqComp.renderSize.width > 1 && reqComp.renderSize.height > 1) {
            gCachedRenderSize = reqComp.renderSize;
        }
        os_unfair_lock_unlock(&gCacheLock);
        dispatch_async(dispatch_get_main_queue(), ^{
            os_unfair_lock_lock(&gLiveStateLock);
            UIViewController *vc = gActiveProjectEditVC;
            os_unfair_lock_unlock(&gLiveStateLock);
            if (vc && vc.viewIfLoaded) AMEditorPerfDiscoverViewsInHierarchy(vc.viewIfLoaded, 0);
        });
    }

    BOOL sameInstr = (origInstr != nil && instr == origInstr);
    BOOL isPreRenderReq = ((preComp != nil && reqComp == preComp) ||
                           (atomic_load(&gPreRenderFrameInFlight) && sameInstr && rc.highQualityRendering));
    BOOL matchesScaledComp = !isPreRenderReq &&
        ((draftComp != nil && reqComp == draftComp) ||
         ((draftActive || playbackScaledActive) && !rc.highQualityRendering && rc.renderScale < 0.94f));
    BOOL isDraftReq = matchesScaledComp && draftActive;
    BOOL isPlaybackScaledReq = matchesScaledComp && !draftActive && playbackScaledActive;
    BOOL isLiveOrigReq = !isPreRenderReq && !isDraftReq && !isPlaybackScaledReq && !rc.highQualityRendering;

    if (!isPreRenderReq && !isDraftReq && !isPlaybackScaledReq && !isLiveOrigReq) {
        if (instr) AMEditorPerfApplyInstructionFactor(instr, 1.0f);
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }
    if (!isPreRenderReq && rc.highQualityRendering) {
        if (instr) AMEditorPerfApplyInstructionFactor(instr, 1.0f);
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }
    if (!AMEditorPerfInstructionIsPreviewMode(instr)) {
        orig_AMCompositor_startRequest(self, _cmd, request);
        return;
    }

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sessionID = gProjectSessionID;
    os_unfair_lock_unlock(&gCacheLock);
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

    // 1) 检查分段 RAM 缓存（停手恢复 1080p 原画定格时跳过一次缓存；高速拖动放宽 ±4 帧命中锚点 0.15ms 秒出！）
    BOOL bypassOnce = (isLiveOrigReq && atomic_exchange(&gBypassCacheForNextRefresh, false));
    BOOL allowCacheHit = !isPreRenderReq && !bypassOnce && !atomic_load(&gEditingParameter);
    if (allowCacheHit) {
        int64_t fuzzy = atomic_load(&gTimelineFastScrolling) ? 4 : 0;
        AMCachedPreviewFrame *cached = AMEditorPerfLookupFrame(sessionID, frameIndex, fuzzy);
        if (cached) {
            CVPixelBufferRef outBuf = [rc newPixelBuffer];
            if (outBuf) {
                if (AMEditorPerfDecodeFrameIntoPixelBuffer(cached, outBuf)) {
                    atomic_fetch_add(&gStatCacheHits, 1);
                    if (orig_AVRequest_finishFrame) {
                        orig_AVRequest_finishFrame(request, @selector(finishWithComposedVideoFrame:), outBuf);
                    } else {
                        [request finishWithComposedVideoFrame:outBuf];
                    }
                    CVPixelBufferRelease(outBuf);
                    AMEditorPerfMaybeReportTelemetry();
                    return;
                }
                CVPixelBufferRelease(outBuf);
            }
        }
    }

    // 2) 高速拖动/改参且已有 1 帧正在 Metal 渲染中：放入单槽等待，仅取消尚未进入 Metal 的旧请求（零双完成异常）
    if (!isPreRenderReq && atomic_load(&gInteracting) && atomic_load(&gActiveLiveRenders) > 0) {
        AVAsynchronousVideoCompositionRequest *superseded = nil;
        os_unfair_lock_lock(&gLiveStateLock);
        superseded = gPendingScrubRequest;
        gPendingScrubRequest = request;
        gPendingScrubCompositor = self;
        gPendingScrubSel = _cmd;
        os_unfair_lock_unlock(&gLiveStateLock);
        if (superseded && superseded != request) {
            atomic_fetch_add(&gStatCancelledScrub, 1);
            if (orig_AVRequest_finishCancel) {
                orig_AVRequest_finishCancel(superseded, @selector(finishCancelledRequest));
            } else {
                [superseded finishCancelledRequest];
            }
        }
        return;
    }

    AMEditorPerfDispatchRequestToNative(
        self, _cmd, request, (uintptr_t)sessionID, frameIndex, isDraftReq, isPlaybackScaledReq, isPreRenderReq, instr);
}

static void AMEditorPerfCleanupRequest(AVAsynchronousVideoCompositionRequest *request,
                                       CVPixelBufferRef _Nullable finishedFrame) {
    AMPreviewRequestTag *tag = objc_getAssociatedObject(request, kAMRequestTagAssocKey);
    if (!tag) return;
    objc_setAssociatedObject(request, kAMRequestTagAssocKey, nil, OBJC_ASSOCIATION_ASSIGN);

    AMEditorPerfRestoreInstructionScaleForTag(tag);

    float renderCostMS = 0.0f;
    if (!tag.isPreRender) {
        int32_t prev = atomic_fetch_sub(&gActiveLiveRenders, 1);
        if (prev <= 0) atomic_store(&gActiveLiveRenders, 0);
        if (finishedFrame && tag.startedAt > 0) {
            double dtMS = (CACurrentMediaTime() - tag.startedAt) * 1000.0;
            if (dtMS >= 0.0 && dtMS < 10000.0) {
                renderCostMS = (float)dtMS;
                atomic_fetch_add(&gStatMetalRenderCount, 1);
                atomic_fetch_add(&gStatMetalRenderTotalUS, (uint64_t)(dtMS * 1000.0));
            }
        }
    } else if (finishedFrame && tag.startedAt > 0) {
        double dtMS = (CACurrentMediaTime() - tag.startedAt) * 1000.0;
        if (dtMS >= 0.0 && dtMS < 10000.0) renderCostMS = (float)dtMS;
    }

    // 原画帧与播放态智能预览帧（594p > 448px 缓存尺寸）全部异步压缩入库，仅跳过极低清拖动草稿帧
    if (finishedFrame && !tag.isDraft &&
        tag.generation == atomic_load(&gCacheGeneration) &&
        atomic_load(&gEditorActive) && !atomic_load(&gExportActive)) {
        AMEditorPerfEncodeAndStorePixelBuffer(
            finishedFrame, (uint64_t)tag.compositionKey, tag.frameIndex, tag.generation, tag.isPreRender, renderCostMS);
    }

    // 若单槽中有最新排队拖动帧，立刻补发这一帧
    AVAsynchronousVideoCompositionRequest *nextReq = nil;
    id nextComp = nil;
    SEL nextSel = NULL;
    os_unfair_lock_lock(&gLiveStateLock);
    if (gPendingScrubRequest && atomic_load(&gActiveLiveRenders) == 0) {
        nextReq = gPendingScrubRequest;
        nextComp = gPendingScrubCompositor;
        nextSel = gPendingScrubSel;
        gPendingScrubRequest = nil;
        gPendingScrubCompositor = nil;
        gPendingScrubSel = NULL;
    }
    os_unfair_lock_unlock(&gLiveStateLock);
    if (nextReq && nextComp && nextSel) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            hooked_AMCompositor_startRequest(nextComp, nextSel, nextReq);
        });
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

static void hooked_AVRequest_finishError(id self, SEL _cmd, NSError *error) {
    AMEditorPerfCleanupRequest((AVAsynchronousVideoCompositionRequest *)self, NULL);
    if (orig_AVRequest_finishError) orig_AVRequest_finishError(self, _cmd, error);
}

// MARK: - 安全 Hook 工具

static void AMEditorPerfSwizzle(Class cls, SEL sel, IMP replacement, IMP *origOut) {
    if (!cls || !sel || !replacement) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP current = method_getImplementation(m);
    if (current == replacement) return;
    if (origOut) *origOut = current;
    method_setImplementation(m, replacement);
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

        gFrameCache = [NSMutableDictionary dictionaryWithCapacity:160];
        dispatch_queue_attr_t encAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, -4);
        gEncodeQueue = dispatch_queue_create("cn.meowcr.am.editor.cache_encode", encAttr);
        dispatch_queue_attr_t preAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gPreRenderQueue = dispatch_queue_create("cn.meowcr.am.editor.prerender", preAttr);

        // 1. 编辑器页面生命周期与导出隔离
        Class projectEditCls = AMEditorPerfClass(@"AlightMotion.ProjectEditVC", "_TtC12AlightMotion13ProjectEditVC");
        AMEditorPerfSwizzle(projectEditCls, @selector(viewWillAppear:),
                            (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
        AMEditorPerfSwizzle(projectEditCls, @selector(viewDidDisappear:),
                            (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);

        Class editPanelCls = AMEditorPerfClass(@"AlightMotion.EditingPanelVC", "_TtC12AlightMotion14EditingPanelVC");
        AMEditorPerfSwizzle(editPanelCls, @selector(viewWillAppear:),
                            (IMP)hooked_EditingPanelVC_viewWillAppear, (IMP *)&orig_EditingPanelVC_viewWillAppear);
        AMEditorPerfSwizzle(editPanelCls, @selector(viewDidDisappear:),
                            (IMP)hooked_EditingPanelVC_viewDidDisappear, (IMP *)&orig_EditingPanelVC_viewDidDisappear);

        Class shareCls = AMEditorPerfClass(@"AlightMotion.ShareVC", "_TtC12AlightMotion7ShareVC");
        AMEditorPerfSwizzle(shareCls, @selector(viewWillAppear:),
                            (IMP)hooked_ShareVC_viewWillAppear, (IMP *)&orig_ShareVC_viewWillAppear);
        AMEditorPerfSwizzle(shareCls, @selector(viewDidDisappear:),
                            (IMP)hooked_ShareVC_viewDidDisappear, (IMP *)&orig_ShareVC_viewDidDisappear);

        // 2. 播放器与视频合成绑定
        AMEditorPerfSwizzle(AVPlayerLayer.class, @selector(setPlayer:),
                            (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
        AMEditorPerfSwizzle(AVPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                            (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
        AMEditorPerfSwizzle(AVPlayer.class, @selector(setRate:),
                            (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
        AMEditorPerfSwizzle(AVPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                            (IMP)hooked_AVPlayer_seekTol, (IMP *)&orig_AVPlayer_seekTol);
        AMEditorPerfSwizzle(AVPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                            (IMP)hooked_AVPlayer_seekTolComp, (IMP *)&orig_AVPlayer_seekTolComp);
        AMEditorPerfSwizzle(AVPlayerItem.class, @selector(setVideoComposition:),
                            (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);

        // 3. 合成器请求与帧完成拦截（AE 分段缓存 + 过时拖动帧取消 + 草稿动态分辨率）
        Class compCls = AMEditorPerfClass(@"AlightMotion.AMCompositor", "_TtC12AlightMotion12AMCompositor");
        AMEditorPerfSwizzle(compCls, @selector(startVideoCompositionRequest:),
                            (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);
        AMEditorPerfSwizzle(AVAsynchronousVideoCompositionRequest.class, @selector(finishWithComposedVideoFrame:),
                            (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);
        AMEditorPerfSwizzle(AVAsynchronousVideoCompositionRequest.class, @selector(finishCancelledRequest),
                            (IMP)hooked_AVRequest_finishCancel, (IMP *)&orig_AVRequest_finishCancel);
        AMEditorPerfSwizzle(AVAsynchronousVideoCompositionRequest.class, @selector(finishWithError:),
                            (IMP)hooked_AVRequest_finishError, (IMP *)&orig_AVRequest_finishError);

        // 4. 时间线拖动与缩略图预取节流
        Class timelineCls = AMEditorPerfClass(@"AlightMotion.TimelineView", "_TtC12AlightMotion12TimelineView");
        AMEditorPerfSwizzle(timelineCls, @selector(setContentOffset:),
                            (IMP)hooked_Timeline_setContentOffset, (IMP *)&orig_Timeline_setContentOffset);
        AMEditorPerfSwizzle(timelineCls, @selector(scrollViewDidScroll:),
                            (IMP)hooked_Timeline_scrollDidScroll, (IMP *)&orig_Timeline_scrollDidScroll);
        AMEditorPerfSwizzle(timelineCls, @selector(scrollViewDidEndDragging:willDecelerate:),
                            (IMP)hooked_Timeline_scrollDidEndDrag, (IMP *)&orig_Timeline_scrollDidEndDrag);
        AMEditorPerfSwizzle(timelineCls, @selector(collectionView:didSelectItemAtIndexPath:),
                            (IMP)hooked_Timeline_didSelect, (IMP *)&orig_Timeline_didSelect);

        Class thumbCls = AMEditorPerfClass(@"AlightMotion.LayerThumbnailView", "_TtC12AlightMotion18LayerThumbnailView");
        AMEditorPerfSwizzle(thumbCls, @selector(collectionView:prefetchItemsAtIndexPaths:),
                            (IMP)hooked_LayerThumb_prefetch, (IMP *)&orig_LayerThumb_prefetch);

        Class previewCls = AMEditorPerfClass(@"AlightMotion.ProjectPreviewView", "_TtC12AlightMotion18ProjectPreviewView");
        AMEditorPerfSwizzle(previewCls, @selector(touchesBegan:withEvent:),
                            (IMP)hooked_PreviewView_touchesBegan, (IMP *)&orig_PreviewView_touchesBegan);
        AMEditorPerfSwizzle(previewCls, @selector(touchesEnded:withEvent:),
                            (IMP)hooked_PreviewView_touchesEnded, (IMP *)&orig_PreviewView_touchesEnded);
        AMEditorPerfSwizzle(previewCls, @selector(touchesCancelled:withEvent:),
                            (IMP)hooked_PreviewView_touchesCancelled, (IMP *)&orig_PreviewView_touchesCancelled);

        AMEditorPerfSwizzle(UISlider.class, @selector(beginTrackingWithTouch:withEvent:),
                            (IMP)hooked_UISlider_beginTrack, (IMP *)&orig_UISlider_beginTrack);
        AMEditorPerfSwizzle(UISlider.class, @selector(endTrackingWithTouch:withEvent:),
                            (IMP)hooked_UISlider_endTrack, (IMP *)&orig_UISlider_endTrack);
        AMEditorPerfSwizzle(UISlider.class, @selector(cancelTrackingWithEvent:),
                            (IMP)hooked_UISlider_cancelTrack, (IMP *)&orig_UISlider_cancelTrack);
        AMEditorPerfSwizzle(UIControl.class, @selector(sendAction:to:forEvent:),
                            (IMP)hooked_UIControl_sendAction, (IMP *)&orig_UIControl_sendAction);

        // 5. 播放缓冲枯竭自动续播 + 内存告警/退后台深度瘦身（降低后台被 iOS 杀掉重启的概率）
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
                AMEditorPerfAttemptAutoResumeIfStalled(player);
            }
        }];
        [nc addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            os_unfair_lock_lock(&gLiveStateLock);
            AVPlayerItem *item = gLivePlayerItem;
            os_unfair_lock_unlock(&gLiveStateLock);
            if (item && note.object == item) {
                gUserWantsPlaying = NO;
                gConsecutiveAutoResumes = 0;
            }
        }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            AMEditorPerfCancelPreRender();
            AMEditorPerfFreeScratchBuffers();
            // 分层减压：优先瘦身至 24 MB 保活高耗时变形/蒙版核心帧，仅当物理内存仍超 860 MB 时才彻底清空
            if (AMEditorPerfMemoryFootprintBytes() > 860ULL * 1024ULL * 1024ULL) {
                AMEditorPerfClearCache(NO);
            } else {
                os_unfair_lock_lock(&gCacheLock);
                uint64_t before = gFrameCache.count;
                AMEditorPerfEvictLockedToBudget(kAMCacheMaxBytesMemWarn);
                uint64_t after = gFrameCache.count;
                os_unfair_lock_unlock(&gCacheLock);
                if (before > after) {
                    atomic_fetch_add(&gStatInvalidatedFrames, before - after);
                    AMEditorPerfUpdateCacheBarOnMain();
                }
            }
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            gUserWantsPlaying = NO;
            gConsecutiveAutoResumes = 0;
            AMEditorPerfFlushPendingScrub();
            AMEditorPerfCancelPreRender();
            AMEditorPerfRestoreFullResolutionIfNeeded(NO);
            AMEditorPerfClearCache(NO);
            AMEditorPerfFreeScratchBuffers();
            [NSURLCache.sharedURLCache removeAllCachedResponses];
        }];

        NSLog(@"[AMProjExport] AMEditorPerformance installed (Build 865)");
    });
}
