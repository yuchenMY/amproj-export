"""Compile and run real Objective-C runtime & concurrency behavior tests on macOS
directly against AMProjExport/AMEditorPerformance.m and AMProjExport/AMProjCrashReporter.m.

Covers all 6 independent audit items:
- GEMINI-AUDIT-01: Partial invalidation advances generation under gCacheLock, relabels kept
                   frames, and rejects late stale render/encode/prerender commits.
- GEMINI-AUDIT-02: In-flight zero fence (gInFlightOrigInstrRenders == 0) prevents mutating
                   shared AMCompInstruction while native async renders are in flight.
- GEMINI-AUDIT-03: Legacy kind=unclean_exit reports on disk are migrated/deleted while
                   kind=signal and kind=exception reports are 100% preserved.
- GEMINI-AUDIT-04: Entering background advances foreground epoch, schedule seq, and cache
                   generation so queued dispatch_after blocks and late encodes cannot run/commit.
- GEMINI-AUDIT-05: AMEditorPerfSafeHook uses class_addMethod + class_replaceMethod so hooking
                   inherited UIViewController methods never pollutes the base class or siblings.
- GEMINI-AUDIT-06: External pause (setRate:0 without touch) is respected without auto-resume
                   bounce, and PlaybackStalled auto-resume strictly enforces the 3-retry cap.
"""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
EXPORT_DIR = ROOT / "AMProjExport"

UIKIT_SHIM = r'''
#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

typedef CGFloat UIFontWeight;
static const UIFontWeight UIFontWeightRegular = 0.0;
static const UIFontWeight UIFontWeightSemibold = 0.3;
static const UIFontWeight UIFontWeightBold = 0.4;

typedef NS_ENUM(NSInteger, UIApplicationState) {
    UIApplicationStateActive = 0,
    UIApplicationStateInactive = 1,
    UIApplicationStateBackground = 2,
};

typedef NS_ENUM(NSInteger, UISceneActivationState) {
    UISceneActivationStateUnattached = -1,
    UISceneActivationStateForegroundActive = 0,
    UISceneActivationStateForegroundInactive = 1,
};

typedef NS_ENUM(NSInteger, UIModalPresentationStyle) {
    UIModalPresentationFullScreen = 0,
    UIModalPresentationOverFullScreen = 5,
};

typedef NS_ENUM(NSInteger, UIModalTransitionStyle) {
    UIModalTransitionStyleCoverVertical = 0,
    UIModalTransitionStyleCrossDissolve = 2,
};

typedef NS_OPTIONS(NSUInteger, UIViewAutoresizing) {
    UIViewAutoresizingNone = 0,
    UIViewAutoresizingFlexibleWidth = 1 << 1,
    UIViewAutoresizingFlexibleHeight = 1 << 4,
};

typedef NS_OPTIONS(NSUInteger, UIViewAnimationOptions) {
    UIViewAnimationOptionCurveEaseOut = 2 << 16,
};

typedef NS_OPTIONS(NSUInteger, UIControlEvents) {
    UIControlEventTouchUpInside = 1 << 6,
};

typedef NS_OPTIONS(NSUInteger, UIControlState) {
    UIControlStateNormal = 0,
};

typedef NS_ENUM(NSInteger, UIButtonType) {
    UIButtonTypeCustom = 0,
};

typedef NS_ENUM(NSInteger, NSTextAlignment) {
    NSTextAlignmentLeft = 0,
    NSTextAlignmentCenter = 1,
    NSTextAlignmentRight = 2,
};

typedef NS_ENUM(NSInteger, UIGestureRecognizerState) {
    UIGestureRecognizerStatePossible = 0,
    UIGestureRecognizerStateBegan = 1,
    UIGestureRecognizerStateChanged = 2,
    UIGestureRecognizerStateEnded = 3,
    UIGestureRecognizerStateCancelled = 4,
};

typedef struct UIEdgeInsets {
    CGFloat top, left, bottom, right;
} UIEdgeInsets;

extern NSNotificationName const UIApplicationWillResignActiveNotification;
extern NSNotificationName const UIApplicationDidEnterBackgroundNotification;
extern NSNotificationName const UIApplicationWillTerminateNotification;
extern NSNotificationName const UIApplicationDidBecomeActiveNotification;
extern NSNotificationName const UIApplicationDidReceiveMemoryWarningNotification;

extern NSAttributedStringKey const NSFontAttributeName;
extern NSAttributedStringKey const NSForegroundColorAttributeName;
extern NSAttributedStringKey const NSParagraphStyleAttributeName;

@interface NSMutableParagraphStyle : NSObject
@property (nonatomic, assign) CGFloat lineSpacing;
@end

@interface UIColor : NSObject
@property (nonatomic, readonly) CGColorRef CGColor;
+ (UIColor *)clearColor;
+ (UIColor *)whiteColor;
+ (UIColor *)blackColor;
+ (UIColor *)colorWithWhite:(CGFloat)white alpha:(CGFloat)alpha;
+ (UIColor *)colorWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a;
@end

@interface UIFont : NSObject
+ (UIFont *)systemFontOfSize:(CGFloat)size weight:(UIFontWeight)weight;
@end

@interface UIScreen : NSObject
@property (nonatomic, assign) CGFloat scale;
+ (UIScreen *)mainScreen;
@end

@interface UIPasteboard : NSObject
@property (nonatomic, copy, nullable) NSString *string;
+ (UIPasteboard *)generalPasteboard;
@end

@interface UIDevice : NSObject
@property (nonatomic, copy) NSString *model;
@property (nonatomic, copy) NSString *systemName;
@property (nonatomic, copy) NSString *systemVersion;
+ (UIDevice *)currentDevice;
@end

@interface NSLayoutAnchor : NSObject
- (id)constraintEqualToAnchor:(NSLayoutAnchor *)anchor;
@end

@interface NSLayoutDimension : NSLayoutAnchor
- (id)constraintEqualToConstant:(CGFloat)c;
@end

@interface NSLayoutConstraint : NSObject
+ (void)activateConstraints:(NSArray *)constraints;
+ (void)deactivateConstraints:(NSArray *)constraints;
@end

@class UIView, UIWindow, UIEvent;

@interface UITouch : NSObject
@property (nonatomic, assign) CGPoint mockPoint;
- (CGPoint)locationInView:(nullable UIView *)view;
@end

@interface UIEvent : NSObject
@end

@interface UIGestureRecognizer : NSObject
@property (nonatomic, assign) UIGestureRecognizerState state;
@property (nonatomic, assign) BOOL cancelsTouchesInView;
- (instancetype)initWithTarget:(nullable id)target action:(nullable SEL)action;
@end

@interface UITapGestureRecognizer : UIGestureRecognizer
@property (nonatomic, assign) NSUInteger numberOfTapsRequired;
@property (nonatomic, assign) NSUInteger numberOfTouchesRequired;
@end

@interface UIPanGestureRecognizer : UIGestureRecognizer
@end
@interface UIPinchGestureRecognizer : UIGestureRecognizer
@end
@interface UIRotationGestureRecognizer : UIGestureRecognizer
@end

@interface UIResponder : NSObject
@property (nonatomic, weak, nullable) UIResponder *nextResponder;
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event;
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event;
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event;
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(nullable UIEvent *)event;
@end

@interface UIView : UIResponder
@property (nonatomic, assign) CGRect frame;
@property (nonatomic, assign) CGRect bounds;
@property (nonatomic, assign) CGFloat alpha;
@property (nonatomic, assign) CGAffineTransform transform;
@property (nonatomic, assign) BOOL hidden;
@property (nonatomic, assign) BOOL opaque;
@property (nonatomic, assign) BOOL clipsToBounds;
@property (nonatomic, assign) BOOL userInteractionEnabled;
@property (nonatomic, assign) BOOL translatesAutoresizingMaskIntoConstraints;
@property (nonatomic, assign) UIViewAutoresizing autoresizingMask;
@property (nonatomic, assign) NSInteger tag;
@property (nonatomic, assign) UIEdgeInsets safeAreaInsets;
@property (nonatomic, strong, nullable) UIColor *backgroundColor;
@property (nonatomic, strong, readonly) CALayer *layer;
@property (nonatomic, weak, nullable) UIView *superview;
@property (nonatomic, strong) NSMutableArray<UIView *> *subviews;
@property (nonatomic, weak, nullable) UIWindow *window;
@property (nonatomic, strong, readonly) NSLayoutAnchor *topAnchor;
@property (nonatomic, strong, readonly) NSLayoutAnchor *leadingAnchor;
@property (nonatomic, strong, readonly) NSLayoutAnchor *trailingAnchor;
@property (nonatomic, strong, readonly) NSLayoutAnchor *bottomAnchor;
@property (nonatomic, strong, readonly) NSLayoutDimension *heightAnchor;
- (instancetype)initWithFrame:(CGRect)frame;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (void)addSubview:(UIView *)view;
- (void)removeFromSuperview;
- (void)bringSubviewToFront:(UIView *)view;
- (nullable UIView *)viewWithTag:(NSInteger)tag;
- (void)addGestureRecognizer:(UIGestureRecognizer *)gestureRecognizer;
- (void)setNeedsDisplay;
- (void)setNeedsLayout;
- (void)layoutIfNeeded;
- (void)layoutSubviews;
- (void)drawRect:(CGRect)rect;
- (CGSize)sizeThatFits:(CGSize)size;
+ (void)animateWithDuration:(NSTimeInterval)duration animations:(void (^)(void))animations;
+ (void)animateWithDuration:(NSTimeInterval)duration animations:(void (^)(void))animations completion:(void (^ __nullable)(BOOL finished))completion;
+ (void)animateWithDuration:(NSTimeInterval)duration delay:(NSTimeInterval)delay options:(UIViewAnimationOptions)options animations:(void (^)(void))animations completion:(void (^ __nullable)(BOOL finished))completion;
@end

@interface UILabel : UIView
@property (nonatomic, copy, nullable) NSString *text;
@property (nonatomic, copy, nullable) NSAttributedString *attributedText;
@property (nonatomic, strong, nullable) UIColor *textColor;
@property (nonatomic, strong, nullable) UIFont *font;
@property (nonatomic, assign) NSInteger numberOfLines;
@property (nonatomic, assign) NSTextAlignment textAlignment;
@end

@interface UIControl : UIView
- (void)addTarget:(nullable id)target action:(SEL)action forControlEvents:(UIControlEvents)controlEvents;
- (void)sendAction:(SEL)action to:(nullable id)target forEvent:(nullable UIEvent *)event;
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(nullable UIEvent *)event;
- (void)endTrackingWithTouch:(nullable UITouch *)touch withEvent:(nullable UIEvent *)event;
- (void)cancelTrackingWithEvent:(nullable UIEvent *)event;
@end

@interface UIButton : UIControl
@property (nonatomic, strong, readonly) UILabel *titleLabel;
+ (instancetype)buttonWithType:(UIButtonType)buttonType;
- (void)setTitle:(nullable NSString *)title forState:(UIControlState)state;
- (void)setTitleColor:(nullable UIColor *)color forState:(UIControlState)state;
@end

@interface UISlider : UIControl
@end

@interface UIScrollView : UIView
@property (nonatomic, assign) CGPoint contentOffset;
@property (nonatomic, assign) CGSize contentSize;
@property (nonatomic, assign, getter=isTracking) BOOL tracking;
@property (nonatomic, assign, getter=isDragging) BOOL dragging;
@property (nonatomic, assign, getter=isDecelerating) BOOL decelerating;
- (void)scrollViewDidScroll:(UIScrollView *)scrollView;
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate;
@end

@interface UICollectionViewLayoutAttributes : NSObject
@property (nonatomic, assign) CGRect frame;
@end

@interface UICollectionView : UIScrollView
@property (nonatomic, copy, nullable) NSArray<NSIndexPath *> *indexPathsForSelectedItems;
- (nullable UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)indexPath;
- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath;
@end

@class UINavigationController;

@interface UIViewController : UIResponder
@property (nonatomic, strong, null_resettable) UIView *view;
@property (nonatomic, strong, nullable) UIView *viewIfLoaded;
@property (nonatomic, weak, nullable) UIViewController *parentViewController;
@property (nonatomic, strong, nullable) UIViewController *presentedViewController;
@property (nonatomic, weak, nullable) UIViewController *presentingViewController;
@property (nonatomic, weak, nullable) UINavigationController *navigationController;
@property (nonatomic, assign) BOOL isBeingDismissed;
@property (nonatomic, assign) BOOL isMovingFromParentViewController;
@property (nonatomic, assign) UIModalPresentationStyle modalPresentationStyle;
@property (nonatomic, assign) UIModalTransitionStyle modalTransitionStyle;
- (void)viewDidLoad;
- (void)viewWillAppear:(BOOL)animated;
- (void)viewDidAppear:(BOOL)animated;
- (void)viewDidDisappear:(BOOL)animated;
- (void)viewDidLayoutSubviews;
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)flag completion:(void (^ __nullable)(void))completion;
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(void (^ __nullable)(void))completion;
@end

@interface UINavigationController : UIViewController
@property (nonatomic, copy) NSArray<UIViewController *> *viewControllers;
@property (nonatomic, readonly, nullable) UIViewController *topViewController;
@property (nonatomic, readonly, nullable) UIViewController *visibleViewController;
@end

@interface UITabBarController : UIViewController
@property (nonatomic, strong, nullable) UIViewController *selectedViewController;
@end

@interface UIWindow : UIView
@property (nonatomic, strong, nullable) UIViewController *rootViewController;
@property (nonatomic, assign, getter=isKeyWindow) BOOL keyWindow;
@end

@interface UIScene : NSObject
@property (nonatomic, assign) UISceneActivationState activationState;
@end

@interface UIWindowScene : UIScene
@property (nonatomic, copy) NSArray<UIWindow *> *windows;
@end

@interface UIApplication : NSObject
@property (nonatomic, assign) UIApplicationState applicationState;
@property (nonatomic, strong, nullable) UIWindow *keyWindow;
@property (nonatomic, copy) NSSet<UIScene *> *connectedScenes;
+ (UIApplication *)sharedApplication;
@end

static inline CGContextRef _Nullable UIGraphicsGetCurrentContext(void) { return NULL; }
'''

UIKIT_IMPL = r'''
#import <UIKit/UIKit.h>

NSNotificationName const UIApplicationWillResignActiveNotification = @"UIApplicationWillResignActiveNotification";
NSNotificationName const UIApplicationDidEnterBackgroundNotification = @"UIApplicationDidEnterBackgroundNotification";
NSNotificationName const UIApplicationWillTerminateNotification = @"UIApplicationWillTerminateNotification";
NSNotificationName const UIApplicationDidBecomeActiveNotification = @"UIApplicationDidBecomeActiveNotification";
NSNotificationName const UIApplicationDidReceiveMemoryWarningNotification = @"UIApplicationDidReceiveMemoryWarningNotification";

NSAttributedStringKey const NSFontAttributeName = @"NSFont";
NSAttributedStringKey const NSForegroundColorAttributeName = @"NSColor";
NSAttributedStringKey const NSParagraphStyleAttributeName = @"NSParagraphStyle";

@implementation NSMutableParagraphStyle @end

@implementation UIColor { CGColorRef _cg; }
- (instancetype)init {
    if ((self = [super init])) {
        CGFloat comps[4] = {1, 1, 1, 1};
        CGColorSpaceRef sp = CGColorSpaceCreateDeviceRGB();
        _cg = CGColorCreate(sp, comps);
        CGColorSpaceRelease(sp);
    }
    return self;
}
- (void)dealloc { if (_cg) CGColorRelease(_cg); }
- (CGColorRef)CGColor { return _cg; }
+ (UIColor *)clearColor { return [[self alloc] init]; }
+ (UIColor *)whiteColor { return [[self alloc] init]; }
+ (UIColor *)blackColor { return [[self alloc] init]; }
+ (UIColor *)colorWithWhite:(CGFloat)w alpha:(CGFloat)a { (void)w; (void)a; return [[self alloc] init]; }
+ (UIColor *)colorWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a { (void)r;(void)g;(void)b;(void)a; return [[self alloc] init]; }
@end

@implementation UIFont
+ (UIFont *)systemFontOfSize:(CGFloat)s weight:(UIFontWeight)w { (void)s;(void)w; return [[self alloc] init]; }
@end

@implementation UIScreen
+ (UIScreen *)mainScreen { static UIScreen *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [UIScreen new]; s.scale = 3.0; }); return s; }
@end

@implementation UIPasteboard
+ (UIPasteboard *)generalPasteboard { static UIPasteboard *p; static dispatch_once_t o; dispatch_once(&o, ^{ p = [UIPasteboard new]; }); return p; }
@end

@implementation UIDevice
+ (UIDevice *)currentDevice {
    static UIDevice *d; static dispatch_once_t o;
    dispatch_once(&o, ^{ d = [UIDevice new]; d.model = @"iPhone"; d.systemName = @"iOS"; d.systemVersion = @"26.1"; });
    return d;
}
@end

@implementation NSLayoutAnchor
- (id)constraintEqualToAnchor:(NSLayoutAnchor *)a { (void)a; return [NSLayoutConstraint new]; }
@end
@implementation NSLayoutDimension
- (id)constraintEqualToConstant:(CGFloat)c { (void)c; return [NSLayoutConstraint new]; }
@end
@implementation NSLayoutConstraint
+ (void)activateConstraints:(NSArray *)c { (void)c; }
+ (void)deactivateConstraints:(NSArray *)c { (void)c; }
@end

@implementation UITouch
- (CGPoint)locationInView:(UIView *)v { (void)v; return self.mockPoint; }
@end
@implementation UIEvent @end

@implementation UIGestureRecognizer
- (instancetype)initWithTarget:(id)t action:(SEL)a { (void)t;(void)a; return [super init]; }
@end
@implementation UITapGestureRecognizer @end
@implementation UIPanGestureRecognizer @end
@implementation UIPinchGestureRecognizer @end
@implementation UIRotationGestureRecognizer @end

@implementation UIResponder
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t;(void)e; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t;(void)e; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t;(void)e; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t;(void)e; }
@end

@implementation UIView
- (instancetype)init { return [self initWithFrame:CGRectZero]; }
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super init])) {
        _frame = f; _bounds = CGRectMake(0, 0, f.size.width, f.size.height);
        _layer = [CALayer layer]; _subviews = [NSMutableArray array];
        _topAnchor = [NSLayoutAnchor new]; _leadingAnchor = [NSLayoutAnchor new];
        _trailingAnchor = [NSLayoutAnchor new]; _bottomAnchor = [NSLayoutAnchor new];
        _heightAnchor = [NSLayoutDimension new];
    }
    return self;
}
- (instancetype)initWithCoder:(NSCoder *)c { (void)c; return [self initWithFrame:CGRectZero]; }
- (void)addSubview:(UIView *)v { if (!v) return; v.superview = self; [_subviews addObject:v]; }
- (void)removeFromSuperview { [_superview.subviews removeObject:self]; _superview = nil; }
- (void)bringSubviewToFront:(UIView *)v { if (v && [_subviews containsObject:v]) { [_subviews removeObject:v]; [_subviews addObject:v]; } }
- (UIView *)viewWithTag:(NSInteger)tag { for (UIView *s in _subviews) if (s.tag == tag) return s; return nil; }
- (void)addGestureRecognizer:(UIGestureRecognizer *)g { (void)g; }
- (void)setNeedsDisplay {}
- (void)setNeedsLayout {}
- (void)layoutIfNeeded {}
- (void)layoutSubviews {}
- (void)drawRect:(CGRect)r { (void)r; }
- (CGSize)sizeThatFits:(CGSize)s { return s; }
+ (void)animateWithDuration:(NSTimeInterval)d animations:(void (^)(void))a { (void)d; if (a) a(); }
+ (void)animateWithDuration:(NSTimeInterval)d animations:(void (^)(void))a completion:(void (^)(BOOL))c { (void)d; if (a) a(); if (c) c(YES); }
+ (void)animateWithDuration:(NSTimeInterval)d delay:(NSTimeInterval)dl options:(UIViewAnimationOptions)o animations:(void (^)(void))a completion:(void (^)(BOOL))c { (void)d;(void)dl;(void)o; if (a) a(); if (c) c(YES); }
@end

@implementation UILabel @end

@implementation UIControl
- (void)addTarget:(id)t action:(SEL)a forControlEvents:(UIControlEvents)e { (void)t;(void)a;(void)e; }
- (void)sendAction:(SEL)a to:(id)t forEvent:(UIEvent *)e { (void)a;(void)t;(void)e; }
- (BOOL)beginTrackingWithTouch:(UITouch *)t withEvent:(UIEvent *)e { (void)t;(void)e; return YES; }
- (void)endTrackingWithTouch:(UITouch *)t withEvent:(UIEvent *)e { (void)t;(void)e; }
- (void)cancelTrackingWithEvent:(UIEvent *)e { (void)e; }
@end

@implementation UIButton
- (instancetype)initWithFrame:(CGRect)f { if ((self = [super initWithFrame:f])) { _titleLabel = [UILabel new]; } return self; }
+ (instancetype)buttonWithType:(UIButtonType)t { (void)t; return [[self alloc] initWithFrame:CGRectZero]; }
- (void)setTitle:(NSString *)t forState:(UIControlState)s { (void)s; _titleLabel.text = t; }
- (void)setTitleColor:(UIColor *)c forState:(UIControlState)s { (void)c;(void)s; }
@end

@implementation UISlider @end

@implementation UIScrollView
- (void)scrollViewDidScroll:(UIScrollView *)s { (void)s; }
- (void)scrollViewDidEndDragging:(UIScrollView *)s willDecelerate:(BOOL)d { (void)s;(void)d; }
@end

@implementation UICollectionViewLayoutAttributes @end
@implementation UICollectionView
- (UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)ip { (void)ip; return nil; }
- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip { (void)cv;(void)ip; }
@end

@implementation UIViewController
- (UIView *)view { if (!_view) { _view = [UIView new]; _viewIfLoaded = _view; } return _view; }
- (void)viewDidLoad {}
- (void)viewWillAppear:(BOOL)a { (void)a; }
- (void)viewDidAppear:(BOOL)a { (void)a; }
- (void)viewDidDisappear:(BOOL)a { (void)a; }
- (void)viewDidLayoutSubviews {}
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)f completion:(void (^)(void))c {
    (void)f; self.presentedViewController = vc; vc.presentingViewController = self; if (c) c();
}
- (void)dismissViewControllerAnimated:(BOOL)f completion:(void (^)(void))c {
    (void)f; self.presentingViewController.presentedViewController = nil; if (c) c();
}
@end

@implementation UINavigationController
- (UIViewController *)topViewController { return self.viewControllers.lastObject; }
- (UIViewController *)visibleViewController { return self.presentedViewController ?: self.topViewController; }
@end

@implementation UITabBarController @end
@implementation UIWindow @end
@implementation UIScene @end
@implementation UIWindowScene @end

@implementation UIApplication
+ (UIApplication *)sharedApplication {
    static UIApplication *app; static dispatch_once_t o;
    dispatch_once(&o, ^{ app = [UIApplication new]; app.applicationState = UIApplicationStateActive; app.connectedScenes = [NSSet set]; });
    return app;
}
@end
'''

AVF_SHIM = r'''
#pragma once
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>

extern NSNotificationName const AVPlayerItemPlaybackStalledNotification;
extern NSNotificationName const AVPlayerItemDidPlayToEndTimeNotification;

@protocol AVVideoCompositionInstruction <NSObject>
@property (nonatomic, readonly) CMTimeRange timeRange;
@property (nonatomic, readonly) BOOL enablePostProcessing;
@property (nonatomic, readonly) BOOL containsTweening;
@property (nonatomic, readonly, nullable) NSArray<NSValue *> *requiredSourceTrackIDs;
@property (nonatomic, readonly) CMPersistentTrackID passthroughTrackID;
@end

@interface AVAsset : NSObject
@property (nonatomic, readonly) CMTime duration;
@end

@interface AVURLAsset : AVAsset
+ (instancetype)URLAssetWithURL:(NSURL *)URL options:(nullable NSDictionary *)options;
@end

@interface AVVideoComposition : NSObject <NSMutableCopying>
@property (nonatomic, assign) CMTime frameDuration;
@property (nonatomic, assign) CGSize renderSize;
@property (nonatomic, assign) float renderScale;
@property (nonatomic, copy) NSArray<id<AVVideoCompositionInstruction>> *instructions;
@end

@interface AVMutableVideoComposition : AVVideoComposition
+ (instancetype)videoComposition;
@end

@interface AVPlayerItem : NSObject
@property (nonatomic, strong, readonly) AVAsset *asset;
@property (nonatomic, readonly) CMTime duration;
@property (nonatomic, copy, nullable) AVVideoComposition *videoComposition;
@property (nonatomic, assign) NSTimeInterval preferredForwardBufferDuration;
- (instancetype)initWithAsset:(AVAsset *)asset;
- (void)cancelPendingSeeks;
@end

@interface AVPlayer : NSObject
@property (nonatomic, assign) float rate;
@property (nonatomic, strong, nullable) AVPlayerItem *currentItem;
- (void)play;
- (void)pause;
- (CMTime)currentTime;
- (void)replaceCurrentItemWithPlayerItem:(nullable AVPlayerItem *)item;
- (void)seekToTime:(CMTime)time toleranceBefore:(CMTime)toleranceBefore toleranceAfter:(CMTime)toleranceAfter;
- (void)seekToTime:(CMTime)time toleranceBefore:(CMTime)toleranceBefore toleranceAfter:(CMTime)toleranceAfter completionHandler:(void (^ _Nullable)(BOOL finished))completionHandler;
@end

@interface AVPlayerLayer : CALayer
@property (nonatomic, strong, nullable) AVPlayer *player;
@end

@interface AVVideoCompositionRenderContext : NSObject
@property (nonatomic, readonly) CGSize size;
@property (nonatomic, assign) float renderScale;
@property (nonatomic, assign) BOOL highQualityRendering;
@property (nonatomic, strong) AVVideoComposition *videoComposition;
- (nullable CVPixelBufferRef)newPixelBuffer CF_RETURNS_RETAINED;
@end

@interface AVAsynchronousVideoCompositionRequest : NSObject
@property (nonatomic, strong) AVVideoCompositionRenderContext *renderContext;
@property (nonatomic, assign) CMTime compositionTime;
@property (nonatomic, strong) id<AVVideoCompositionInstruction> videoCompositionInstruction;
- (void)finishWithComposedVideoFrame:(CVPixelBufferRef)composedVideoFrame;
- (void)finishCancelledRequest;
- (void)finishWithError:(NSError *)error;
@end

@interface AVAssetImageGenerator : NSObject
@property (nonatomic, copy, nullable) AVVideoComposition *videoComposition;
@property (nonatomic, assign) BOOL appliesPreferredTrackTransform;
@property (nonatomic, assign) CGSize maximumSize;
@property (nonatomic, assign) CMTime requestedTimeToleranceBefore;
@property (nonatomic, assign) CMTime requestedTimeToleranceAfter;
- (instancetype)initWithAsset:(AVAsset *)asset;
- (nullable CGImageRef)copyCGImageAtTime:(CMTime)requestedTime actualTime:(nullable CMTime *)actualTime error:(NSError * _Nullable * _Nullable)outError CF_RETURNS_RETAINED;
- (void)cancelAllCGImageGeneration;
@end
'''

AVF_IMPL = r'''
#import <AVFoundation/AVFoundation.h>

NSNotificationName const AVPlayerItemPlaybackStalledNotification = @"AVPlayerItemPlaybackStalledNotification";
NSNotificationName const AVPlayerItemDidPlayToEndTimeNotification = @"AVPlayerItemDidPlayToEndTimeNotification";

@implementation AVAsset
- (CMTime)duration { return CMTimeMake(600, 30); }
@end

@implementation AVURLAsset
+ (instancetype)URLAssetWithURL:(NSURL *)u options:(NSDictionary *)o { (void)u;(void)o; return [[self alloc] init]; }
@end

@implementation AVVideoComposition
- (instancetype)init {
    if ((self = [super init])) {
        _renderScale = 1.0f;
        _frameDuration = CMTimeMake(1, 30);
        _renderSize = CGSizeMake(1920, 1080);
        _instructions = @[];
    }
    return self;
}
- (id)mutableCopyWithZone:(NSZone *)zone {
    (void)zone;
    AVMutableVideoComposition *c = [[AVMutableVideoComposition alloc] init];
    c.frameDuration = self.frameDuration;
    c.renderSize = self.renderSize;
    c.renderScale = self.renderScale;
    c.instructions = self.instructions;
    return c;
}
@end

@implementation AVMutableVideoComposition
+ (instancetype)videoComposition { return [[self alloc] init]; }
@end

@implementation AVPlayerItem
- (instancetype)initWithAsset:(AVAsset *)a { if ((self = [super init])) { _asset = a; _videoComposition = nil; } return self; }
- (CMTime)duration { return _asset ? _asset.duration : CMTimeMake(600, 30); }
- (void)cancelPendingSeeks {}
@end

@implementation AVPlayer
- (void)play { self.rate = 1.0f; }
- (void)pause { self.rate = 0.0f; }
- (CMTime)currentTime { return CMTimeMake(90, 30); }
- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item { self.currentItem = item; }
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta { (void)t;(void)tb;(void)ta; }
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta completionHandler:(void (^)(BOOL))ch { (void)t;(void)tb;(void)ta; if (ch) ch(YES); }
@end

@implementation AVPlayerLayer @end

@implementation AVVideoCompositionRenderContext
- (CVPixelBufferRef)newPixelBuffer {
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, NULL, &pb);
    return pb;
}
@end

@implementation AVAsynchronousVideoCompositionRequest
- (void)finishWithComposedVideoFrame:(CVPixelBufferRef)f { (void)f; }
- (void)finishCancelledRequest {}
- (void)finishWithError:(NSError *)e { (void)e; }
@end

@implementation AVAssetImageGenerator
- (instancetype)initWithAsset:(AVAsset *)a { (void)a; return [super init]; }
- (CGImageRef)copyCGImageAtTime:(CMTime)t actualTime:(CMTime *)at error:(NSError **)e { (void)t;(void)at;(void)e; return NULL; }
- (void)cancelAllCGImageGeneration {}
@end
'''

EDITOR_PERF_TEST_M = r'''
#import <assert.h>
#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "UIKitShimImpl.inc"
#import "AVFShimImpl.inc"

void AMProjBetaDiagnosticsNote(NSString *event, NSString *detail) { (void)event; (void)detail; }

#include "AMEditorPerformance.m"

// --- Mock classes matching Build 865 inheritance layout ---
// Base class implements viewWillAppear: / viewDidDisappear:, subclasses do NOT override them!
static int gBaseWillAppearCalls = 0;
static int gBaseDidDisappearCalls = 0;

@interface AuditSharedBaseVC : UIViewController
@end
@implementation AuditSharedBaseVC
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; gBaseWillAppearCalls++; }
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; gBaseDidDisappearCalls++; }
@end

@interface _TtC12AlightMotion13ProjectEditVC : AuditSharedBaseVC @end
@implementation _TtC12AlightMotion13ProjectEditVC @end

@interface _TtC12AlightMotion14EditingPanelVC : AuditSharedBaseVC @end
@implementation _TtC12AlightMotion14EditingPanelVC @end

@interface _TtC12AlightMotion7ShareVC : AuditSharedBaseVC @end
@implementation _TtC12AlightMotion7ShareVC @end

@interface AuditUnrelatedSiblingVC : AuditSharedBaseVC @end
@implementation AuditUnrelatedSiblingVC @end

// Mock AMCompInstruction with real ivar layout: renderMode(uint8), renderScale(float), reverseScale(double)
@interface _TtC12AlightMotion17AMCompInstruction : NSObject <AVVideoCompositionInstruction> {
@public
    uint8_t renderMode;
    float renderScale;
    double reverseScale;
}
@property (nonatomic, assign) CMTimeRange timeRange;
@property (nonatomic, assign) BOOL enablePostProcessing;
@property (nonatomic, assign) BOOL containsTweening;
@property (nonatomic, readonly, nullable) NSArray<NSValue *> *requiredSourceTrackIDs;
@property (nonatomic, readonly) CMPersistentTrackID passthroughTrackID;
@end
@implementation _TtC12AlightMotion17AMCompInstruction
- (instancetype)init {
    if ((self = [super init])) {
        renderMode = 0;
        renderScale = 1.0f;
        reverseScale = 1.0;
        _timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(600, 30));
        _passthroughTrackID = kCMPersistentTrackID_Invalid;
    }
    return self;
}
@end

@interface AuditMockPlayer : AVPlayer
@property (nonatomic, assign) int playCalls;
@property (nonatomic, assign) float mockRate;
@property (nonatomic, assign) double mockCurrentSec;
@property (nonatomic, strong, nullable) AVPlayerItem *mockItem;
@end
@implementation AuditMockPlayer
- (instancetype)init {
    if ((self = [super init])) { _mockCurrentSec = 3.0; }
    return self;
}
- (float)rate { return _mockRate; }
- (void)setRate:(float)rate { _mockRate = rate; }
- (void)play { _playCalls++; [self setRate:1.0f]; }
- (CMTime)currentTime { return CMTimeMakeWithSeconds(_mockCurrentSec, 600); }
- (AVPlayerItem *)currentItem { return _mockItem; }
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta { (void)t;(void)tb;(void)ta; }
@end

@interface AuditTrackableRequest : AVAsynchronousVideoCompositionRequest
@property (nonatomic, assign) int cancelCalls;
@property (nonatomic, assign) int finishFrameCalls;
@end
@implementation AuditTrackableRequest
- (void)finishCancelledRequest { _cancelCalls++; [super finishCancelledRequest]; }
- (void)finishWithComposedVideoFrame:(CVPixelBufferRef)f { _finishFrameCalls++; [super finishWithComposedVideoFrame:f]; }
@end

@interface _TtC12AlightMotion12AMCompositor : NSObject
@property (nonatomic, assign) int nativeStartCalls;
@property (nonatomic, assign) float observedInstrScaleAtNativeStart;
- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)request;
@end
@implementation _TtC12AlightMotion12AMCompositor
- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)request {
    _nativeStartCalls++;
    id instr = request.videoCompositionInstruction;
    if (instr && gInstrRenderScaleOffset > 0) {
        float sc = 0.0f;
        memcpy(&sc, ((const uint8_t *)(__bridge const void *)instr) + gInstrRenderScaleOffset, sizeof(float));
        _observedInstrScaleAtNativeStart = sc;
    }
}
@end

@interface AuditMockPlayerItem : AVPlayerItem
@property (nonatomic, strong, nullable) AVVideoComposition *mockComp;
@end
@implementation AuditMockPlayerItem
- (AVVideoComposition *)videoComposition { return _mockComp; }
- (void)setVideoComposition:(AVVideoComposition *)vc { _mockComp = vc; }
- (CMTime)duration { return CMTimeMake(600, 30); }
@end

static void drainMainRunLoop(NSTimeInterval seconds) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static AMCachedPreviewFrame *makeDummyFrame(int64_t idx, uint64_t gen) {
    AMCachedPreviewFrame *f = [[AMCachedPreviewFrame alloc] init];
    f.frameIndex = idx;
    f.generation = gen;
    f.width = 64;
    f.height = 64;
    f.rawBytes = 64 * 64 * 4;
    f.compressed = NO;
    f.payload = [NSMutableData dataWithLength:f.rawBytes];
    f.renderCostMS = 30.0f;
    return f;
}

// [GEMINI-AUDIT-05]
static void test_audit_05_safe_hook_no_base_pollution(void) {
    gFrameCache = [NSMutableDictionary dictionary];
    gClsProjectEditVC = [_TtC12AlightMotion13ProjectEditVC class];
    gClsEditingPanelVC = [_TtC12AlightMotion14EditingPanelVC class];
    gClsShareVC = [_TtC12AlightMotion7ShareVC class];

    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(gClsEditingPanelVC, @selector(viewWillAppear:),
                         (IMP)hooked_EditingPanelVC_viewWillAppear, (IMP *)&orig_EditingPanelVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsEditingPanelVC, @selector(viewDidDisappear:),
                         (IMP)hooked_EditingPanelVC_viewDidDisappear, (IMP *)&orig_EditingPanelVC_viewDidDisappear);
    AMEditorPerfSafeHook(gClsShareVC, @selector(viewWillAppear:),
                         (IMP)hooked_ShareVC_viewWillAppear, (IMP *)&orig_ShareVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsShareVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ShareVC_viewDidDisappear, (IMP *)&orig_ShareVC_viewDidDisappear);

    // 1. Sibling VC that inherits from AuditSharedBaseVC MUST NOT toggle editor/editing/export flags!
    AuditUnrelatedSiblingVC *sibling = [[AuditUnrelatedSiblingVC alloc] init];
    [sibling viewWillAppear:NO];
    assert(!atomic_load(&gEditorActive));
    assert(!atomic_load(&gEditingParameter));
    assert(!atomic_load(&gExportActive));
    assert(gBaseWillAppearCalls == 1);

    // 2. Enter ProjectEditVC -> gEditorActive becomes true, populate cache
    _TtC12AlightMotion13ProjectEditVC *editor = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[editor];
    editor.navigationController = nav;
    [editor viewWillAppear:NO];
    assert(atomic_load(&gEditorActive) == true);
    assert(atomic_load(&gEditingParameter) == false);

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t gen = gCacheGenerationLocked;
    uint64_t tok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(10, gen), sid, gen, tok, atomic_load(&gAppForegroundEpoch), NO, kAMCacheMaxBytesNormal));
    assert(AMEditorPerfLookupFrame(sid, 10, 0) != nil);

    // 3. Unrelated sibling appearing/disappearing while inside editor MUST NOT set gEditingParameter or clear cache!
    [sibling viewWillAppear:NO];
    assert(atomic_load(&gEditingParameter) == false);
    [sibling viewDidDisappear:NO];
    assert(atomic_load(&gEditorActive) == true);
    assert(AMEditorPerfLookupFrame(sid, 10, 0) != nil);

    // 4. EditingPanelVC toggles ONLY gEditingParameter
    _TtC12AlightMotion14EditingPanelVC *panel = [[_TtC12AlightMotion14EditingPanelVC alloc] init];
    [panel viewWillAppear:NO];
    assert(atomic_load(&gEditingParameter) == true);
    [sibling viewDidDisappear:NO];
    assert(atomic_load(&gEditingParameter) == true); // sibling did not reset it!
    [panel viewDidDisappear:NO];
    assert(atomic_load(&gEditingParameter) == false);

    // 5. ProjectEditVC covered by modal (still in nav stack, not moving from parent) -> does NOT clear cache!
    [editor viewDidDisappear:NO];
    assert(atomic_load(&gEditorActive) == true);
    assert(AMEditorPerfLookupFrame(sid, 10, 0) != nil);

    // 6. ProjectEditVC popped -> deactivates and clears cache
    editor.isMovingFromParentViewController = YES;
    [editor viewDidDisappear:NO];
    assert(atomic_load(&gEditorActive) == false);
    assert(AMEditorPerfLookupFrame(sid, 10, 0) == nil);
    printf("PASS [GEMINI-AUDIT-05]: Safe subclass hook isolates UIViewController base & siblings\n");
}

// [GEMINI-AUDIT-01]
static void test_audit_01_partial_invalidation_rejects_late_stale_commit(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);

    os_unfair_lock_lock(&gCacheLock);
    gCachedFPS = 30.0;
    gCachedDurationSec = 10.0;
    uint64_t sid = ++gProjectSessionID;
    uint64_t oldGen = ++gCacheGenerationLocked;
    uint64_t oldTok = ++gPreRenderCancelTokenLocked;
    atomic_store(&gCacheGenerationFast, oldGen);
    atomic_store(&gPreRenderCancelTokenFast, oldTok);
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);

    uint64_t fg = atomic_load(&gAppForegroundEpoch);
    // Commit frame 1 (0.033s, outside dirty range) and frame 6 (0.20s, inside dirty range)
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(1, oldGen), sid, oldGen, oldTok, fg, NO, kAMCacheMaxBytesNormal));
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(6, oldGen), sid, oldGen, oldTok, fg, NO, kAMCacheMaxBytesNormal));

    // Simulate in-flight stale live render for frame 6 and stale prerender for frame 15 captured BEFORE edit
    AMCachedPreviewFrame *lateStaleLive6 = makeDummyFrame(6, oldGen);
    AMCachedPreviewFrame *lateStalePre15 = makeDummyFrame(15, oldGen);

    // User edits layer covering [0.15s, 0.30s] -> invalidates frames [3..10]
    AMEditorPerfInvalidateTimeRange(0.15, 0.30);

    // Kept frame 1 (outside dirty range) MUST still hit under the new generation!
    assert(AMEditorPerfLookupFrame(sid, 1, 0) != nil);
    // Dirty frame 6 MUST be evicted!
    assert(AMEditorPerfLookupFrame(sid, 6, 0) == nil);

    // Release delayed stale callbacks carrying oldGen / oldTok -> MUST BE REJECTED!
    BOOL staleLiveCommitted = AMEditorPerfTryCommitFrameEntry(lateStaleLive6, sid, oldGen, oldTok, fg, NO, kAMCacheMaxBytesNormal);
    BOOL stalePreCommitted = AMEditorPerfTryCommitFrameEntry(lateStalePre15, sid, oldGen, oldTok, fg, YES, kAMCacheMaxBytesNormal);
    assert(!staleLiveCommitted);
    assert(!stalePreCommitted);
    assert(AMEditorPerfLookupFrame(sid, 6, 0) == nil);
    assert(AMEditorPerfLookupFrame(sid, 15, 0) == nil);

    // Fresh render after edit carrying newGen succeeds
    os_unfair_lock_lock(&gCacheLock);
    uint64_t newGen = gCacheGenerationLocked;
    uint64_t newTok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    assert(newGen > oldGen);
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(6, newGen), sid, newGen, newTok, fg, NO, kAMCacheMaxBytesNormal));
    assert(AMEditorPerfLookupFrame(sid, 6, 0) != nil);

    // [AUDIT-01 Round 2]: Queued scrub request MUST lock immutable ingress ticket on first arrival,
    // get cancelled immediately on edit/composition switch, NEVER upgrade to newGen, and stray compositions NEVER enter cache!
    gClsAMCompositor = [_TtC12AlightMotion12AMCompositor class];
    AMEditorPerfSafeHook(gClsAMCompositor, @selector(startVideoCompositionRequest:),
                         (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithComposedVideoFrame:),
                         (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishCancelledRequest),
                         (IMP)hooked_AVRequest_finishCancel, (IMP *)&orig_AVRequest_finishCancel);

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    _TtC12AlightMotion17AMCompInstruction *liveInstr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *liveComp = [AVMutableVideoComposition videoComposition];
    liveComp.instructions = @[liveInstr];

    os_unfair_lock_lock(&gLiveStateLock);
    gOrigVideoComp = liveComp;
    gOrigInstruction = liveInstr;
    gDraftModeActive = NO;
    gScaleTransitionBarrierActive = NO;
    gInFlightOrigInstrRenders = 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    atomic_store(&gActiveLiveRenders, 0);
    atomic_store(&gInteracting, true);

    // Dispatch active request #1 -> enters native render (gActiveLiveRenders == 1)
    AVVideoCompositionRenderContext *rcLive = [[AVVideoCompositionRenderContext alloc] init];
    rcLive.videoComposition = liveComp;
    rcLive.renderScale = 1.0f;
    AuditTrackableRequest *activeReq = [[AuditTrackableRequest alloc] init];
    activeReq.renderContext = rcLive;
    activeReq.videoCompositionInstruction = liveInstr;
    activeReq.compositionTime = CMTimeMake(7, 30);
    [compObj startVideoCompositionRequest:activeReq];
    assert(compObj.nativeStartCalls == 1);
    assert(atomic_load(&gActiveLiveRenders) == 1);

    // Send scrub request #2 while #1 is active -> parked in gPendingScrubRequest with immutable ingress ticket (newGen)
    AuditTrackableRequest *queuedReq = [[AuditTrackableRequest alloc] init];
    queuedReq.renderContext = rcLive;
    queuedReq.videoCompositionInstruction = liveInstr;
    queuedReq.compositionTime = CMTimeMake(8, 30);
    [compObj startVideoCompositionRequest:queuedReq];
    assert(compObj.nativeStartCalls == 1); // parked, not yet in native
    assert(gPendingScrubRequest == queuedReq);

    // Also prepare an already-ticketed request carrying current generation BEFORE edit
    AuditTrackableRequest *replayStaleReq = [[AuditTrackableRequest alloc] init];
    replayStaleReq.renderContext = rcLive;
    replayStaleReq.videoCompositionInstruction = liveInstr;
    replayStaleReq.compositionTime = CMTimeMake(9, 30);
    AMRequestIngressTicket *staleIngress = [[AMRequestIngressTicket alloc] init];
    staleIngress.sessionID = sid;
    staleIngress.generation = newGen;
    staleIngress.preRenderToken = newTok;
    staleIngress.foregroundEpoch = fg;
    objc_setAssociatedObject(replayStaleReq, kAMRequestIngressTicketKey, staleIngress, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // User edits range [0.1s, 0.5s] -> queuedReq MUST be flushed & cancelled immediately!
    AMEditorPerfInvalidateTimeRange(0.10, 0.50);
    assert(gPendingScrubRequest == nil);
    assert(queuedReq.cancelCalls == 1);

    // Finish old activeReq -> must NOT commit stale frame 7 under post-edit generation!
    CVPixelBufferRef pb = [rcLive newPixelBuffer];
    [activeReq finishWithComposedVideoFrame:pb];
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrame(sid, 7, 0) == nil);

    // Replay stale-ticketed request -> MUST be cancelled on re-entry without upgrading generation or calling native!
    int beforeNative = compObj.nativeStartCalls;
    [compObj startVideoCompositionRequest:replayStaleReq];
    assert(replayStaleReq.cancelCalls == 1);
    assert(compObj.nativeStartCalls == beforeNative);
    assert(AMEditorPerfLookupFrame(sid, 9, 0) == nil);

    // Stray request from foreign/old composition -> passes through to native but MUST NOT attach tag or enter cache!
    _TtC12AlightMotion17AMCompInstruction *strayInstr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *strayComp = [AVMutableVideoComposition videoComposition];
    strayComp.instructions = @[strayInstr];
    AVVideoCompositionRenderContext *rcStray = [[AVVideoCompositionRenderContext alloc] init];
    rcStray.videoComposition = strayComp;
    rcStray.renderScale = 1.0f;
    AuditTrackableRequest *strayReq = [[AuditTrackableRequest alloc] init];
    strayReq.renderContext = rcStray;
    strayReq.videoCompositionInstruction = strayInstr;
    strayReq.compositionTime = CMTimeMake(11, 30);
    [compObj startVideoCompositionRequest:strayReq];
    assert(objc_getAssociatedObject(strayReq, kAMRequestTagAssocKey) == nil);
    [strayReq finishWithComposedVideoFrame:pb];
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrame(sid, 11, 0) == nil);
    CVPixelBufferRelease(pb);
    atomic_store(&gInteracting, false);

    printf("PASS [GEMINI-AUDIT-01]: Partial invalidation + immutable ingress ticket + composition identity verified\n");
}

// [GEMINI-AUDIT-02] Static C injection helpers for TOCTOU & barrier concurrency verification
static _TtC12AlightMotion12AMCompositor *gAuditTestComp = nil;
static AuditTrackableRequest *gAuditTestInjectedReq = nil;
static AuditTrackableRequest *gAuditTestBarrierReq = nil;
static int gAuditBeforeHookArmed = 0;
static int gAuditBarrierHookArmed = 0;
static int gAuditObservedNativeDuringBarrier = -1;

static void auditInjectBeforeFenceLock(void) {
    if (gAuditBeforeHookArmed) {
        gAuditBeforeHookArmed = 0;
        [gAuditTestComp startVideoCompositionRequest:gAuditTestInjectedReq];
    }
}

static void auditInjectDuringBarrier(void) {
    if (gAuditBarrierHookArmed) {
        gAuditBarrierHookArmed = 0;
        int before = gAuditTestComp.nativeStartCalls;
        [gAuditTestComp startVideoCompositionRequest:gAuditTestBarrierReq];
        gAuditObservedNativeDuringBarrier = (gAuditTestComp.nativeStartCalls - before);
    }
}

static void test_audit_02_in_flight_fence_protects_shared_instruction(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gStatMetalRenderCount, 10);
    atomic_store(&gStatMetalRenderTotalUS, 450000); // 45ms avg -> qualifies for draft when scrubbing

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    gInstrOffsetsResolved = NO;
    AMEditorPerfResolveInstructionOffsets(instr);
    assert(gInstrRenderScaleOffset > 0 && gInstrReverseScaleOffset > 0);

    AVMutableVideoComposition *origComp = [AVMutableVideoComposition videoComposition];
    origComp.renderSize = CGSizeMake(1920, 1080);
    origComp.frameDuration = CMTimeMake(1, 30);
    origComp.instructions = @[instr];
    origComp.renderScale = 1.0f;

    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:[AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/nonexistent.mp4"] options:nil]];
    item.mockComp = origComp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    player.mockRate = 0.0f;

    os_unfair_lock_lock(&gLiveStateLock);
    gLivePlayer = player;
    gLivePlayerItem = item;
    gOrigVideoComp = origComp;
    gOrigInstruction = instr;
    gDraftModeActive = NO;
    gInFlightOrigInstrRenders = 1; // 1 native render currently reading instr!
    os_unfair_lock_unlock(&gLiveStateLock);

    atomic_store(&gInteracting, true);
    AMEditorPerfRequestEnterDraftMode();

    // While gInFlightOrigInstrRenders == 1, instr->renderScale MUST remain untouched (1.0f)!
    assert(fabsf(instr->renderScale - 1.0f) < 0.0001f);
    assert(fabs(instr->reverseScale - 1.0) < 0.0001);
    assert(!gDraftModeActive);
    assert(gPendingEnterDraft);

    // Simulate in-flight render finishing -> fence hits 0 -> draft scale applied cleanly!
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfProcessPendingScaleTransitionsOnMain();

    assert(gDraftModeActive);
    assert(fabsf(instr->renderScale - kAMDraftRenderScaleHi) < 0.001f);
    assert(fabs(instr->reverseScale - (1.0 / kAMDraftRenderScaleHi)) < 0.01);

    // Now simulate 1 draft render in flight when user hits Play / Export (requests restore to 1.0)
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 1;
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfRequestRestoreFullResolution(NO);

    // Must NOT mutate instr mid-flight while draft render is still reading it!
    assert(fabsf(instr->renderScale - kAMDraftRenderScaleHi) < 0.001f);
    assert(gPendingRestoreFull);

    // Draft render finishes -> fence hits 0 -> restored to exact 1.0f!
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfProcessPendingScaleTransitionsOnMain();

    assert(!gDraftModeActive);
    assert(fabsf(instr->renderScale - 1.0f) < 0.0001f);
    assert(fabs(instr->reverseScale - 1.0) < 0.0001);
    assert(item.mockComp == origComp);

    // [AUDIT-02 Round 2 TOCTOU & Barrier Injection]:
    // 1) Force a new request to arrive right in the window AFTER Phase-1 zero-check and BEFORE Phase-2 lock acquisition!
    gAuditTestComp = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = origComp;
    rc.renderScale = 1.0f;
    gAuditTestInjectedReq = [[AuditTrackableRequest alloc] init];
    gAuditTestInjectedReq.renderContext = rc;
    gAuditTestInjectedReq.videoCompositionInstruction = instr;
    gAuditTestInjectedReq.compositionTime = CMTimeMake(20, 30);

    atomic_store(&gActiveLiveRenders, 0);
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 0;
    gScaleTransitionBarrierActive = NO;
    os_unfair_lock_unlock(&gLiveStateLock);

    gAuditBeforeFenceLockHook = auditInjectBeforeFenceLock;
    gAuditBeforeHookArmed = 1;
    AMEditorPerfRequestEnterDraftMode();
    gAuditBeforeFenceLockHook = NULL;

    // Because auditInjectBeforeFenceLock admitted gAuditTestInjectedReq (inFlight == 1),
    // Phase-2 under the SAME gLiveStateLock MUST block scale mutation!
    assert(gAuditTestComp.nativeStartCalls == 1);
    assert(gInFlightOrigInstrRenders == 1);
    assert(!gDraftModeActive);
    assert(fabsf(instr->renderScale - 1.0f) < 0.0001f);

    // 2) Now arm gAuditDuringBarrierHook: when gAuditTestInjectedReq finishes (inFlight -> 0),
    // Phase-2 writes 0.50f & raises gScaleTransitionBarrierActive under the SAME lock, then our hook
    // injects gAuditTestBarrierReq BEFORE item.videoComposition swap completes -> MUST be held at barrier!
    gAuditTestBarrierReq = [[AuditTrackableRequest alloc] init];
    gAuditTestBarrierReq.renderContext = rc;
    gAuditTestBarrierReq.videoCompositionInstruction = instr;
    gAuditTestBarrierReq.compositionTime = CMTimeMake(21, 30);
    gAuditDuringBarrierHook = auditInjectDuringBarrier;
    gAuditBarrierHookArmed = 1;
    gAuditObservedNativeDuringBarrier = -1;

    CVPixelBufferRef pb2 = [rc newPixelBuffer];
    [gAuditTestInjectedReq finishWithComposedVideoFrame:pb2];
    CVPixelBufferRelease(pb2);
    drainMainRunLoop(0.08);
    gAuditDuringBarrierHook = NULL;

    assert(gDraftModeActive);
    assert(fabsf(instr->renderScale - kAMDraftRenderScaleHi) < 0.001f);
    assert(gAuditObservedNativeDuringBarrier == 0); // Blocked from entering native during barrier!

    // Clean up any replayed request after barrier release
    drainMainRunLoop(0.05);
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 0;
    gPendingScrubRequest = nil;
    os_unfair_lock_unlock(&gLiveStateLock);
    atomic_store(&gActiveLiveRenders, 0);
    AMEditorPerfRequestRestoreFullResolution(NO);
    assert(!gDraftModeActive);
    assert(fabsf(instr->renderScale - 1.0f) < 0.0001f);
    atomic_store(&gInteracting, false);
    printf("PASS [GEMINI-AUDIT-02]: Same-lock admission + TOCTOU injection + barrier hold verified\n");
}

// [GEMINI-AUDIT-04]
static void test_audit_04_background_blocks_delayed_prerender_and_stale_encode(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t preBgGen = gCacheGenerationLocked;
    uint64_t preBgTok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t preBgFgEpoch = atomic_load(&gAppForegroundEpoch);

    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(3, preBgGen), sid, preBgGen, preBgTok, preBgFgEpoch, NO, kAMCacheMaxBytesNormal));
    assert(AMEditorPerfLookupFrame(sid, 3, 0) != nil);

    // Schedule delayed prerender (50ms), then immediately enter background before it fires
    gLastInteractionAt = 0;
    AMEditorPerfSchedulePreRenderAfterIdle(0.05);
    AMEditorPerfHandleDidEnterBackground();

    // Let the 50ms dispatch_after block fire while backgrounded
    drainMainRunLoop(0.12);

    os_unfair_lock_lock(&gLiveStateLock);
    AVAssetImageGenerator *genAfterBg = gActivePreRenderGen;
    os_unfair_lock_unlock(&gLiveStateLock);
    assert(genAfterBg == nil);

    // Late encode carrying pre-background ticket MUST be rejected and cache stays empty!
    BOOL lateCommitted = AMEditorPerfTryCommitFrameEntry(
        makeDummyFrame(4, preBgGen), sid, preBgGen, preBgTok, preBgFgEpoch, NO, kAMCacheMaxBytesNormal);
    assert(!lateCommitted);
    os_unfair_lock_lock(&gCacheLock);
    NSUInteger countInBg = gFrameCache.count;
    os_unfair_lock_unlock(&gCacheLock);
    assert(countInBg == 0);

    // Return to foreground
    AMEditorPerfHandleDidBecomeActive();
    assert(atomic_load(&gAppInForeground) == true);
    printf("PASS [GEMINI-AUDIT-04]: Backgrounding invalidates pending prerender schedules and blocks late encodes\n");
}

// [GEMINI-AUDIT-06]
static void test_audit_06_external_pause_and_bounded_stall_retries(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);

    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gInteracting, false);

    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:[AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/nonexistent.mp4"] options:nil]];
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;

    os_unfair_lock_lock(&gLiveStateLock);
    gLivePlayer = player;
    gLivePlayerItem = item;
    gUserWantsPlaying = NO;
    gConsecutiveAutoResumes = 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    os_unfair_lock_lock(&gCacheLock);
    gCachedDurationSec = 20.0;
    os_unfair_lock_unlock(&gCacheLock);

    // 1. User starts playback
    [player setRate:1.0f];
    assert(gUserWantsPlaying == YES);

    // 2. External pause (e.g. AirPods / Control Center / keyboard) with NO recent touch!
    [player setRate:0.0f];
    assert(gUserWantsPlaying == NO);
    drainMainRunLoop(0.16); // > 80ms
    assert(player.playCalls == 0);
    assert(player.rate == 0.0f);

    // 3. [AUDIT-06 Round 2]: Playback started long ago (>10s wall-clock), but currentTime is STUCK at 9.15s (no progress)!
    // Even after 5 stalls spaced seconds apart, 4th and 5th MUST NOT auto-resume!
    player.mockCurrentSec = 9.15;
    [player setRate:1.0f];
    player.playCalls = 0;
    for (int i = 0; i < 5; i++) {
        player.mockRate = 0.0f; // stalled dropped rate without explicit setRate:0
        gLastAutoResumeAt = CACurrentMediaTime() - 5.0; // >5s wall-clock elapsed, NO artificial timestamp masking!
        AMEditorPerfAttemptAutoResumeOnStall(player, item);
        drainMainRunLoop(0.12);
    }
    assert(player.playCalls == 3);
    assert(gConsecutiveAutoResumes == 3);

    // 3b. Once currentTime genuinely advances >= 1.0s (9.15s -> 10.60s), healthy progress resets retry budget!
    player.mockCurrentSec = 10.60;
    player.mockRate = 0.0f;
    gLastAutoResumeAt = CACurrentMediaTime() - 5.0;
    AMEditorPerfAttemptAutoResumeOnStall(player, item);
    drainMainRunLoop(0.12);
    assert(player.playCalls == 4);
    assert(gConsecutiveAutoResumes == 1);

    // 4. Stall queued, then user exits editor before 80ms callback -> MUST NOT call play!
    [player setRate:1.0f];
    player.playCalls = 0;
    player.mockRate = 0.0f;
    gLastAutoResumeAt = CACurrentMediaTime() - 1.0;
    AMEditorPerfAttemptAutoResumeOnStall(player, item);
    atomic_store(&gEditorActive, false);
    drainMainRunLoop(0.12);
    assert(player.playCalls == 0);
    printf("PASS [GEMINI-AUDIT-06]: External pause respected (0 bounce) & stall auto-resume strictly capped at 3\n");
}

int main(void) {
    @autoreleasepool {
        test_audit_05_safe_hook_no_base_pollution();
        test_audit_01_partial_invalidation_rejects_late_stale_commit();
        test_audit_02_in_flight_fence_protects_shared_instruction();
        test_audit_04_background_blocks_delayed_prerender_and_stale_encode();
        test_audit_06_external_pause_and_bounded_stall_retries();
        printf("ALL 5 EDITOR PERFORMANCE AUDIT BEHAVIOR TESTS PASSED!\n");
    }
    return 0;
}
'''

CRASH_REPORTER_TEST_M = r'''
#import <assert.h>
#import <UIKit/UIKit.h>
#import "UIKitShimImpl.inc"

static NSString *gTestCachesDir = nil;

#undef AMProjCrashReporterInstall
#define NSSearchPathForDirectoriesInDomains AuditMockSearchPaths
static inline NSArray<NSString *> *AuditMockSearchPaths(NSSearchPathDirectory d, NSSearchPathDomainMask m, BOOL e) {
    (void)d; (void)m; (void)e;
    return @[gTestCachesDir];
}

#include "AMProjCrashReporter.m"

int main(void) {
    @autoreleasepool {
        gTestCachesDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"amproj_crash_audit_%d", getpid()]];
        [[NSFileManager defaultManager] createDirectoryAtPath:gTestCachesDir
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *reportPath = [gTestCachesDir stringByAppendingPathComponent:@"AMProjExport.crashreport"];

        // Case 1: Legacy unclean_exit report on disk (exact format found on user's iPhone 13 Pro)
        NSString *legacyUnclean =
            @"猫鹤AM 崩溃报告\n"
             "kind=unclean_exit\n"
             "time=1796384298\n"
             "app=6.2.58 (865) · r185 · stable · 792b37e3b85f\n"
             "note=上一轮进程没有正常结束\n"
             "\n--- trail ---\n"
             "1796384298 session: 上一轮异常结束\n";
        [legacyUnclean writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        assert([[NSFileManager defaultManager] fileExistsAtPath:reportPath]);
        assert(AMProjCrashReporterPendingReportPath() == nil);
        assert(!AMProjCrashReporterHasPendingReport());
        assert(![[NSFileManager defaultManager] fileExistsAtPath:reportPath]);

        // Case 2: Real signal crash report MUST be preserved!
        NSString *realSignal =
            @"猫鹤AM 崩溃报告\n"
             "kind=signal\n"
             "signal=11\n"
             "pid=1234\n"
             "time=1796440000\n"
             "\n--- backtrace ---\n"
             "0 AMProjExport.dylib 0x1000\n";
        [realSignal writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        assert(AMProjCrashReporterHasPendingReport());
        assert([AMProjCrashReporterPendingReportText() containsString:@"kind=signal"]);

        // Case 3: Real uncaught exception report MUST be preserved!
        NSString *realException =
            @"猫鹤AM 崩溃报告\n"
             "kind=exception\n"
             "time=1796440100\n"
             "exception=NSInvalidArgumentException\n"
             "reason=test\n"
             "\n--- call stack ---\n"
             "0 CoreFoundation 0x2000\n";
        [realException writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        AMProjCrashReportMigrateLegacyUncleanExitIfNeeded(reportPath);
        assert(AMProjCrashReporterHasPendingReport());
        assert([AMProjCrashReporterPendingReportText() containsString:@"NSInvalidArgumentException"]);

        // Case 4: Clean discard & normal background/swipe-away produces NO report
        AMProjCrashReporterDiscardPending();
        assert(!AMProjCrashReporterHasPendingReport());
        AMProjCrashWriteSession(@"inactive");
        AMProjCrashWriteSession(@"background");
        AMProjCrashWriteSession(@"terminated");
        assert(!AMProjCrashReporterHasPendingReport());

        [[NSFileManager defaultManager] removeItemAtPath:gTestCachesDir error:nil];
        printf("PASS [GEMINI-AUDIT-03]: Legacy unclean_exit migrated & deleted; signal/exception preserved; swipe-away silent\n");
    }
    return 0;
}
'''


def run_macos_objc_behavior_suite() -> None:
    if sys.platform != "darwin":
        print("SKIP native clang ObjC execution on non-macOS host")
        return

    clang = subprocess.check_output(["xcrun", "--sdk", "macosx", "-f", "clang"], text=True).strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()

    with tempfile.TemporaryDirectory(prefix="am_audit_objc_") as tmp:
        tmp_path = Path(tmp)
        (tmp_path / "UIKit").mkdir()
        (tmp_path / "AVFoundation").mkdir()
        (tmp_path / "UIKit" / "UIKit.h").write_text(UIKIT_SHIM, encoding="utf-8")
        (tmp_path / "AVFoundation" / "AVFoundation.h").write_text(AVF_SHIM, encoding="utf-8")
        (tmp_path / "UIKitShimImpl.inc").write_text(UIKIT_IMPL, encoding="utf-8")
        (tmp_path / "AVFShimImpl.inc").write_text(AVF_IMPL, encoding="utf-8")

        perf_test_src = tmp_path / "audit_editor_perf_test.m"
        perf_test_exe = tmp_path / "audit_editor_perf_test.exe"
        perf_test_src.write_text(EDITOR_PERF_TEST_M, encoding="utf-8")

        subprocess.run(
            [
                clang,
                "-isysroot", sdk,
                "-O1",
                "-fobjc-arc",
                "-fblocks",
                "-I", str(tmp_path),
                "-I", str(EXPORT_DIR),
                str(perf_test_src),
                "-framework", "Foundation",
                "-framework", "CoreGraphics",
                "-framework", "QuartzCore",
                "-framework", "CoreMedia",
                "-framework", "CoreVideo",
                "-framework", "Accelerate",
                "-lcompression",
                "-o", str(perf_test_exe),
            ],
            check=True,
        )
        res1 = subprocess.run([str(perf_test_exe)], check=True, text=True, capture_output=True, timeout=30)
        print(res1.stdout.strip())

        crash_test_src = tmp_path / "audit_crash_reporter_test.m"
        crash_test_exe = tmp_path / "audit_crash_reporter_test.exe"
        crash_test_src.write_text(CRASH_REPORTER_TEST_M, encoding="utf-8")

        subprocess.run(
            [
                clang,
                "-isysroot", sdk,
                "-O1",
                "-fobjc-arc",
                "-fblocks",
                "-I", str(tmp_path),
                "-I", str(EXPORT_DIR),
                str(crash_test_src),
                "-framework", "Foundation",
                "-framework", "CoreGraphics",
                "-framework", "QuartzCore",
                "-o", str(crash_test_exe),
            ],
            check=True,
        )
        res2 = subprocess.run([str(crash_test_exe)], check=True, text=True, capture_output=True, timeout=30)
        print(res2.stdout.strip())


if __name__ == "__main__":
    run_macos_objc_behavior_suite()
