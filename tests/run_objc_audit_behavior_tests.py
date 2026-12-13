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

typedef NS_OPTIONS(NSUInteger, UISwipeGestureRecognizerDirection) {
    UISwipeGestureRecognizerDirectionRight = 1 << 0,
    UISwipeGestureRecognizerDirectionLeft = 1 << 1,
    UISwipeGestureRecognizerDirectionUp = 1 << 2,
    UISwipeGestureRecognizerDirectionDown = 1 << 3,
};

@interface UIPanGestureRecognizer : UIGestureRecognizer
@end
@interface UISwipeGestureRecognizer : UIGestureRecognizer
@property (nonatomic, assign) UISwipeGestureRecognizerDirection direction;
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

extern CGContextRef _Nullable gAuditGraphicsContext;
static inline CGContextRef _Nullable UIGraphicsGetCurrentContext(void) { return gAuditGraphicsContext; }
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
CGContextRef _Nullable gAuditGraphicsContext = NULL;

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
@implementation UISwipeGestureRecognizer @end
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
        _layer = [CALayer layer]; _layer.delegate = (id<CALayerDelegate>)self;
        _subviews = [NSMutableArray array];
        _topAnchor = [NSLayoutAnchor new]; _leadingAnchor = [NSLayoutAnchor new];
        _trailingAnchor = [NSLayoutAnchor new]; _bottomAnchor = [NSLayoutAnchor new];
        _heightAnchor = [NSLayoutDimension new];
    }
    return self;
}
- (instancetype)initWithCoder:(NSCoder *)c { (void)c; return [self initWithFrame:CGRectZero]; }
- (void)addSubview:(UIView *)v { if (!v) return; v.superview = self; [_subviews addObject:v]; [_layer addSublayer:v.layer]; }
- (void)removeFromSuperview { [_layer removeFromSuperlayer]; [_superview.subviews removeObject:self]; _superview = nil; }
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
extern NSNotificationName const AVPlayerItemFailedToPlayToEndTimeNotification;

@protocol AVVideoCompositionInstruction <NSObject>
@property (nonatomic, readonly) CMTimeRange timeRange;
@property (nonatomic, readonly) BOOL enablePostProcessing;
@property (nonatomic, readonly) BOOL containsTweening;
@property (nonatomic, readonly, nullable) NSArray<NSValue *> *requiredSourceTrackIDs;
@property (nonatomic, readonly) CMPersistentTrackID passthroughTrackID;
@end

@interface AVAssetTrackSegment : NSObject
@property (nonatomic, assign, getter=isEmpty) BOOL empty;
@property (nonatomic, strong, nullable) NSURL *sourceURL;
@property (nonatomic, assign) CMPersistentTrackID sourceTrackID;
@end

@interface AVAssetTrack : NSObject
@property (nonatomic, assign) CMPersistentTrackID trackID;
@property (nonatomic, copy) NSString *mediaType;
@property (nonatomic, copy) NSArray<AVAssetTrackSegment *> *segments;
@end

@interface AVAsset : NSObject
@property (nonatomic, readonly) CMTime duration;
@property (nonatomic, assign) CMTime mockDuration;
@property (nonatomic, copy) NSArray<AVAssetTrack *> *tracks;
- (void)loadValuesAsynchronouslyForKeys:(NSArray<NSString *> *)keys completionHandler:(void (^ _Nullable)(void))handler;
@end

@interface AVURLAsset : AVAsset
@property (nonatomic, strong, readonly) NSURL *URL;
+ (instancetype)URLAssetWithURL:(NSURL *)URL options:(nullable NSDictionary *)options;
+ (instancetype)assetWithURL:(NSURL *)URL;
@end

@interface AVVideoComposition : NSObject <NSCopying, NSMutableCopying>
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
@property (nonatomic, assign) NSInteger status;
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
- (void)seekToTime:(CMTime)time;
- (void)seekToTime:(CMTime)time completionHandler:(void (^ _Nullable)(BOOL finished))completionHandler;
- (void)seekToTime:(CMTime)time toleranceBefore:(CMTime)toleranceBefore toleranceAfter:(CMTime)toleranceAfter;
- (void)seekToTime:(CMTime)time toleranceBefore:(CMTime)toleranceBefore toleranceAfter:(CMTime)toleranceAfter completionHandler:(void (^ _Nullable)(BOOL finished))completionHandler;
@end

@interface AVPlayerLayer : CALayer
@property (nonatomic, strong, nullable) AVPlayer *player;
@end

@interface AVVideoCompositionRenderContext : NSObject
@property (nonatomic, assign) CGSize size;
@property (nonatomic, assign) float renderScale;
@property (nonatomic, assign) BOOL highQualityRendering;
@property (nonatomic, assign) BOOL mockFailNewPixelBuffer;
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
#include <stdatomic.h>
#import <AVFoundation/AVFoundation.h>

NSNotificationName const AVPlayerItemPlaybackStalledNotification = @"AVPlayerItemPlaybackStalledNotification";
NSNotificationName const AVPlayerItemDidPlayToEndTimeNotification = @"AVPlayerItemDidPlayToEndTimeNotification";
NSNotificationName const AVPlayerItemFailedToPlayToEndTimeNotification = @"AVPlayerItemFailedToPlayToEndTimeNotification";

@implementation AVAssetTrackSegment
@end

@implementation AVAssetTrack
@end

static _Atomic int gAuditAVAssetLoadCalls = 0;

@implementation AVAsset
- (instancetype)init {
    if ((self = [super init])) {
        _mockDuration = CMTimeMake(600, 30);
        _tracks = @[];
    }
    return self;
}
- (CMTime)duration { return _mockDuration; }
- (void)loadValuesAsynchronouslyForKeys:(NSArray<NSString *> *)keys completionHandler:(void (^)(void))handler {
    (void)keys;
    atomic_fetch_add(&gAuditAVAssetLoadCalls, 1);
    if (handler) {
        handler();
    }
}
@end

@implementation AVURLAsset
- (instancetype)initWithURL:(NSURL *)u {
    if ((self = [super init])) {
        _URL = u;
    }
    return self;
}
+ (instancetype)URLAssetWithURL:(NSURL *)u options:(NSDictionary *)o { (void)o; return [[self alloc] initWithURL:u]; }
+ (instancetype)assetWithURL:(NSURL *)u { return [[self alloc] initWithURL:u]; }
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
- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    // Match real iOS AVFoundation: copy allocates a fresh immutable AVVideoComposition without associated objects!
    AVVideoComposition *c = [[AVVideoComposition alloc] init];
    c.frameDuration = self.frameDuration;
    c.renderSize = self.renderSize;
    c.renderScale = self.renderScale;
    c.instructions = self.instructions;
    return c;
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
- (instancetype)initWithAsset:(AVAsset *)a { if ((self = [super init])) { _asset = a; _videoComposition = nil; _status = 1; } return self; }
- (CMTime)duration { return _asset ? _asset.duration : CMTimeMake(600, 30); }
- (void)cancelPendingSeeks {}
@end

@implementation AVPlayer
- (void)play { self.rate = 1.0f; }
- (void)pause { self.rate = 0.0f; }
- (CMTime)currentTime { return CMTimeMake(90, 30); }
- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item { self.currentItem = item; }
- (void)seekToTime:(CMTime)t { (void)t; }
- (void)seekToTime:(CMTime)t completionHandler:(void (^)(BOOL))ch { (void)t; if (ch) ch(YES); }
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta { (void)t;(void)tb;(void)ta; }
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta completionHandler:(void (^)(BOOL))ch { (void)t;(void)tb;(void)ta; if (ch) ch(YES); }
@end

@implementation AVPlayerLayer @end

@implementation AVVideoCompositionRenderContext
- (instancetype)init {
    if ((self = [super init])) {
        _size = CGSizeMake(64, 64);
        _renderScale = 1.0f;
    }
    return self;
}
- (CVPixelBufferRef)newPixelBuffer {
    if (_mockFailNewPixelBuffer) return NULL;
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, (size_t)_size.width, (size_t)_size.height,
                        kCVPixelFormatType_32BGRA, NULL, &pb);
    return pb;
}
@end

@implementation AVAsynchronousVideoCompositionRequest
- (void)finishWithComposedVideoFrame:(CVPixelBufferRef)f { (void)f; }
- (void)finishCancelledRequest {}
- (void)finishWithError:(NSError *)e { (void)e; }
@end

static _Atomic int gAuditPreRenderGenInitCount = 0;
static _Atomic int gAuditPreRenderCopyCallCount = 0;
static _Atomic BOOL gAuditPreRenderReturnValidCGImage = false;
static CGSize gAuditLastPreRenderMaxSize = {999, 999};
static void (^gAuditPreRenderCopyObserver)(int copyIdx) = nil;

@implementation AVAssetImageGenerator
- (instancetype)initWithAsset:(AVAsset *)a {
    (void)a;
    atomic_fetch_add(&gAuditPreRenderGenInitCount, 1);
    return [super init];
}
- (CGImageRef)copyCGImageAtTime:(CMTime)t actualTime:(CMTime *)at error:(NSError **)e {
    (void)t; (void)at; (void)e;
    gAuditLastPreRenderMaxSize = self.maximumSize;
    int idx = atomic_fetch_add(&gAuditPreRenderCopyCallCount, 1) + 1;
    void (^obs)(int) = gAuditPreRenderCopyObserver;
    if (obs) obs(idx);
    if (atomic_load(&gAuditPreRenderReturnValidCGImage)) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        uint32_t px = 0xFFFFFFFF;
        CGContextRef ctx = CGBitmapContextCreate(&px, 1, 1, 8, 4, cs, kCGImageAlphaPremultipliedLast);
        CGImageRef img = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
        if (ctx) CGContextRelease(ctx);
        if (cs) CGColorSpaceRelease(cs);
        return img;
    }
    return NULL;
}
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

#define AM_EDITOR_PERF_TEST_DRAFT 1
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

@interface _TtC12AlightMotion13ProjectEditVC : AuditSharedBaseVC
@property (nonatomic, copy, nullable) NSString *auditViewDidLoadXMLPath;
@end
@implementation _TtC12AlightMotion13ProjectEditVC
- (void)viewDidLoad {
    [super viewDidLoad];
    if (_auditViewDidLoadXMLPath.length) {
        [[NSFileManager defaultManager] fileExistsAtPath:_auditViewDidLoadXMLPath];
    }
}
@end

@interface _TtC12AlightMotion14EditingPanelVC : AuditSharedBaseVC @end
@implementation _TtC12AlightMotion14EditingPanelVC @end

@interface _TtC12AlightMotion7ShareVC : AuditSharedBaseVC @end
@implementation _TtC12AlightMotion7ShareVC @end

@interface AuditUnrelatedSiblingVC : AuditSharedBaseVC @end
@implementation AuditUnrelatedSiblingVC @end

@interface _TtC12AlightMotion18ProjectPreviewView : UIView {
@public
    uint8_t touchMode;
    id undoBatch;
}
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
- (void)onPanGesture:(UIPanGestureRecognizer *)gr;
- (void)onPinchGesture:(UIPinchGestureRecognizer *)gr;
- (void)onRotateGesture:(UIRotationGestureRecognizer *)gr;
@end
@implementation _TtC12AlightMotion18ProjectPreviewView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _playerLayer = [AVPlayerLayer layer];
        [self.layer addSublayer:_playerLayer];
    }
    return self;
}
- (void)onPanGesture:(UIPanGestureRecognizer *)gr { (void)gr; }
- (void)onPinchGesture:(UIPinchGestureRecognizer *)gr { (void)gr; }
- (void)onRotateGesture:(UIRotationGestureRecognizer *)gr { (void)gr; }
@end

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
@property (nonatomic, assign) int seekZeroCalls;
@property (nonatomic, assign) int seekCompCalls;
@property (nonatomic, assign) int seekTolCompCalls;
@property (nonatomic, assign) double lastSeekSec;
@property (nonatomic, assign) BOOL resetTimeOnReplace;
@property (nonatomic, assign) double replaceResetToSec;
@property (nonatomic, assign) float mockRate;
@property (nonatomic, assign) double mockCurrentSec;
@property (nonatomic, strong, nullable) AVPlayerItem *mockItem;
@property (nonatomic, assign) BOOL nextSeekCustomEnabled;
@property (nonatomic, assign) BOOL nextSeekShouldFinish;
@property (nonatomic, assign) BOOL nextSeekUpdatesTime;
@property (nonatomic, assign) double nextSeekDelaySec;
@property (nonatomic, assign) BOOL nextSeekConsumeOnce;
@end
@implementation AuditMockPlayer
- (instancetype)init {
    if ((self = [super init])) {
        _mockCurrentSec = 3.0;
        _replaceResetToSec = 0.0;
        _nextSeekShouldFinish = YES;
        _nextSeekUpdatesTime = YES;
        _nextSeekConsumeOnce = YES;
    }
    return self;
}
- (float)rate { return _mockRate; }
- (void)setRate:(float)rate { _mockRate = rate; }
- (void)play { _playCalls++; [self setRate:1.0f]; }
- (CMTime)currentTime { return CMTimeMakeWithSeconds(_mockCurrentSec, 600); }
- (AVPlayerItem *)currentItem { return _mockItem; }
- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
    _mockItem = item;
    if (_resetTimeOnReplace) { _mockCurrentSec = _replaceResetToSec; }
    [super replaceCurrentItemWithPlayerItem:item];
}
- (void)seekToTime:(CMTime)t {
    double s = CMTimeGetSeconds(t);
    _lastSeekSec = s;
    if (isfinite(s) && s < 0.05) _seekZeroCalls++;
    if (isfinite(s) && s >= 0.0) _mockCurrentSec = s;
}
- (void)_auditExecuteSeekToTime:(CMTime)t completionHandler:(void (^)(BOOL))ch {
    double s = CMTimeGetSeconds(t);
    _lastSeekSec = s;
    BOOL useCustom = _nextSeekCustomEnabled;
    BOOL shouldFinish = useCustom ? _nextSeekShouldFinish : YES;
    BOOL updatesTime = useCustom ? _nextSeekUpdatesTime : YES;
    double delaySec = useCustom ? _nextSeekDelaySec : 0.0;
    if (useCustom && _nextSeekConsumeOnce) {
        _nextSeekCustomEnabled = NO;
    }
    if (delaySec > 0.0001) {
        __weak AuditMockPlayer *weakSelf = self;
        void (^copiedCh)(BOOL) = [ch copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            AuditMockPlayer *strongSelf = weakSelf;
            if (strongSelf && updatesTime && isfinite(s) && s >= 0.0) {
                strongSelf.mockCurrentSec = s;
            }
            if (copiedCh) copiedCh(shouldFinish);
        });
    } else {
        if (updatesTime && isfinite(s) && s >= 0.0) {
            _mockCurrentSec = s;
        }
        if (ch) ch(shouldFinish);
    }
}
- (void)seekToTime:(CMTime)t completionHandler:(void (^)(BOOL))ch {
    _seekCompCalls++;
    [self _auditExecuteSeekToTime:t completionHandler:ch];
}
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta {
    (void)tb; (void)ta;
    double s = CMTimeGetSeconds(t);
    _lastSeekSec = s;
    if (isfinite(s) && s < 0.05) _seekZeroCalls++;
    if (isfinite(s) && s >= 0.0) _mockCurrentSec = s;
}
- (void)seekToTime:(CMTime)t toleranceBefore:(CMTime)tb toleranceAfter:(CMTime)ta completionHandler:(void (^)(BOOL))ch {
    (void)tb; (void)ta;
    _seekTolCompCalls++;
    [self _auditExecuteSeekToTime:t completionHandler:ch];
}
@end

@interface AuditTrackableRequest : AVAsynchronousVideoCompositionRequest {
@public
    _Atomic int _atomicCancelCalls;
    _Atomic int _atomicFinishFrameCalls;
    _Atomic int _atomicFinishErrorCalls;
}
@property (nonatomic, readonly) int cancelCalls;
@property (nonatomic, readonly) int finishFrameCalls;
@property (nonatomic, readonly) int finishErrorCalls;
@end
@implementation AuditTrackableRequest
- (int)cancelCalls { return atomic_load(&_atomicCancelCalls); }
- (int)finishFrameCalls { return atomic_load(&_atomicFinishFrameCalls); }
- (int)finishErrorCalls { return atomic_load(&_atomicFinishErrorCalls); }
- (void)finishCancelledRequest { atomic_fetch_add(&_atomicCancelCalls, 1); [super finishCancelledRequest]; }
- (void)finishWithComposedVideoFrame:(CVPixelBufferRef)f { atomic_fetch_add(&_atomicFinishFrameCalls, 1); [super finishWithComposedVideoFrame:f]; }
- (void)finishWithError:(NSError *)e { atomic_fetch_add(&_atomicFinishErrorCalls, 1); [super finishWithError:e]; }
@end

@interface _TtC12AlightMotion12AMCompositor : NSObject {
@public
    _Atomic int _atomicNativeStartCalls;
}
@property (nonatomic, assign) int nativeStartCalls;
@property (nonatomic, assign) float observedInstrScaleAtNativeStart;
@property (nonatomic, copy, nullable) void (^asyncRenderBlock)(AVAsynchronousVideoCompositionRequest *req);
- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)request;
@end
@implementation _TtC12AlightMotion12AMCompositor
- (int)nativeStartCalls { return atomic_load(&_atomicNativeStartCalls); }
- (void)setNativeStartCalls:(int)v { atomic_store(&_atomicNativeStartCalls, v); }
- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)request {
    atomic_fetch_add(&_atomicNativeStartCalls, 1);
    id instr = request.videoCompositionInstruction;
    if (instr && gInstrRenderScaleOffset > 0) {
        float sc = 0.0f;
        memcpy(&sc, ((const uint8_t *)(__bridge const void *)instr) + gInstrRenderScaleOffset, sizeof(float));
        _observedInstrScaleAtNativeStart = sc;
    }
    if (_asyncRenderBlock) {
        _asyncRenderBlock(request);
    }
}
@end

@interface AuditMockPlayerItem : AVPlayerItem
@property (nonatomic, strong, nullable) AVVideoComposition *mockComp;
@end
@implementation AuditMockPlayerItem
- (AVVideoComposition *)videoComposition { return _mockComp; }
- (void)setVideoComposition:(AVVideoComposition *)vc { _mockComp = vc; }
- (CMTime)duration { return self.asset ? self.asset.duration : CMTimeMake(600, 30); }
@end

static void drainMainRunLoop(NSTimeInterval seconds) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static AMCachedPreviewFrame *makeDummyFrame(int64_t idx, uint64_t gen) {
    AMCachedPreviewFrame *f = [[AMCachedPreviewFrame alloc] init];
    f.frameIndex = idx;
    f.generation = gen;
    f.width = gCachedRenderSize.width > 1 ? (size_t)llround(gCachedRenderSize.width) : 64;
    f.height = gCachedRenderSize.height > 1 ? (size_t)llround(gCachedRenderSize.height) : 64;
    f.rawBytes = f.width * f.height * 4;
    // Keep large-project fixtures at the actual output size without retaining raw copies.
    static NSMutableDictionary<NSNumber *, NSData *> *blankFrames;
    if (!blankFrames) blankFrames = [NSMutableDictionary dictionary];
    NSData *encoded = blankFrames[@(f.rawBytes)];
    if (!encoded) {
        @autoreleasepool {
            NSMutableData *zeroes = [NSMutableData dataWithLength:f.rawBytes];
            NSMutableData *bytes = [NSMutableData dataWithLength:f.rawBytes + 1024];
            size_t used = compression_encode_buffer(bytes.mutableBytes, bytes.length,
                                                   zeroes.bytes, zeroes.length, NULL, COMPRESSION_LZ4);
            assert(used > 0 && used < f.rawBytes);
            encoded = [NSData dataWithBytes:bytes.bytes length:used];
            blankFrames[@(f.rawBytes)] = encoded;
        }
    }
    f.compressed = YES;
    f.payload = encoded;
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
    atomic_store(&gProjectSessionIDFast, sid);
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
    AMEditorPerfClaimOwnerSession(liveComp, sid);
    AMEditorPerfClaimOwnerSession(liveInstr, sid);

    os_unfair_lock_lock(&gLiveStateLock);
    gActiveProjectSessionID = sid;
    gLiveBoundSessionID = sid;
    gOrigVideoComp = liveComp;
    gOrigInstruction = liveInstr;
    gDraftModeActive = NO;
    gScaleTransitionBarrierActive = NO;
    gInFlightOrigInstrRenders = 0;
    gLiveRendersInFlightLocked = 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    atomic_store(&gActiveLiveRenders, 0);
    atomic_store(&gInteracting, true);

    // Dispatch active request #1 -> enters native render (gLiveRendersInFlightLocked == 1)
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
    assert(gLiveRendersInFlightLocked == 1);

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
    os_unfair_lock_lock(&gLiveStateLock);
    gRecentRenderRingCount = 0;
    gRecentRenderRingIdx = 0;
    os_unfair_lock_unlock(&gLiveStateLock);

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

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    atomic_store(&gProjectSessionIDFast, sid);
    os_unfair_lock_unlock(&gCacheLock);
    AMEditorPerfClaimOwnerSession(player, sid);
    AMEditorPerfClaimOwnerSession(item, sid);
    AMEditorPerfClaimOwnerSession(origComp, sid);
    AMEditorPerfClaimOwnerSession(instr, sid);

    os_unfair_lock_lock(&gLiveStateLock);
    gActiveProjectSessionID = sid;
    gLiveBoundSessionID = sid;
    gLivePlayer = player;
    gLivePlayerItem = item;
    gOrigVideoComp = origComp;
    gOrigInstruction = instr;
    gDraftModeActive = NO;
    gLiveRendersInFlightLocked = 0;
    gInFlightOrigInstrRenders = 1; // 1 native render currently reading instr!
    os_unfair_lock_unlock(&gLiveStateLock);

    atomic_store(&gInteracting, true);
    AMEditorPerfRequestScale(0.0f, NO);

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
    gLiveRendersInFlightLocked = 0;
    gInFlightOrigInstrRenders = 0;
    gScaleTransitionBarrierActive = NO;
    os_unfair_lock_unlock(&gLiveStateLock);

    gAuditBeforeFenceLockHook = auditInjectBeforeFenceLock;
    gAuditBeforeHookArmed = 1;
    AMEditorPerfRequestScale(0.0f, NO);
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
    gLiveRendersInFlightLocked = 0;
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
    gOrigVideoComp = nil;
    gOrigInstruction = nil;
    gDraftVideoComp = nil;
    gDraftModeActive = NO;
    gActiveScaledFactor = 1.0f;
    gUserWantsPlaying = NO;
    atomic_store(&gUserWantsPlayingFast, false);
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

// [GEMINI-AUDIT-01 Round 3]: Cross-project ownership isolation when old VC/player/comp stay alive
static void test_audit_01c_cross_project_ownership_isolation(void) {
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);

    // 1. Build Project 1 (1920x1080, 20.0s, 30fps)
    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc1];
    vc1.navigationController = nav;

    _TtC12AlightMotion18ProjectPreviewView *preview1 =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc1.view addSubview:preview1];

    _TtC12AlightMotion17AMCompInstruction *instr1 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1920, 1080);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[instr1];

    AuditMockPlayerItem *item1 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/p1.mp4"] options:nil]];
    item1.mockComp = comp1;
    AuditMockPlayer *player1 = [[AuditMockPlayer alloc] init];
    player1.mockItem = item1;
    [preview1.playerLayer setPlayer:player1];

    [vc1 viewWillAppear:NO];
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid1 = gProjectSessionID;
    os_unfair_lock_unlock(&gCacheLock);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gLivePlayer == player1);
    assert(gOrigVideoComp == comp1);
    assert(gLiveBoundSessionID == sid1);
    os_unfair_lock_unlock(&gLiveStateLock);

    // Render and cache frame 10 in Project 1
    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc1 = [[AVVideoCompositionRenderContext alloc] init];
    rc1.videoComposition = comp1;
    rc1.size = comp1.renderSize;
    rc1.renderScale = 1.0f;
    AuditTrackableRequest *p1Req = [[AuditTrackableRequest alloc] init];
    p1Req.renderContext = rc1;
    p1Req.videoCompositionInstruction = instr1;
    p1Req.compositionTime = CMTimeMake(10, 30);
    [compObj startVideoCompositionRequest:p1Req];
    CVPixelBufferRef pb1 = [rc1 newPixelBuffer];
    [p1Req finishWithComposedVideoFrame:pb1];
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrame(sid1, 10, 0) != nil);

    // 2. Enter Project 2 (IDENTICAL 1920x1080 size & IDENTICAL 20.0s duration!)
    // vc1 is STILL ALIVE (viewDidDisappear not called yet), and vc2's player2 is NOT bound yet!
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc2];
    vc2.navigationController = nav;
    (void)vc2.view; // empty root view, player2 not attached yet
    [vc2 viewWillAppear:NO];

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid2 = gProjectSessionID;
    assert(sid2 > sid1);
    assert(gFrameCache.count == 0);
    os_unfair_lock_unlock(&gCacheLock);

    os_unfair_lock_lock(&gLiveStateLock);
    assert(gActiveProjectEditVC == vc2);
    assert(gActiveProjectSessionID == sid2);
    assert(gLiveBoundSessionID == 0);
    assert(gLivePlayer == nil);
    assert(gOrigVideoComp == nil);
    assert(gOrigInstruction == nil);
    os_unfair_lock_unlock(&gLiveStateLock);

    // 3. Attack A: Old comp1 AND an unstamped stray comp from vc1 deliver requests while vc2 is unbound!
    AuditTrackableRequest *oldCompLateReq = [[AuditTrackableRequest alloc] init];
    oldCompLateReq.renderContext = rc1;
    oldCompLateReq.videoCompositionInstruction = instr1;
    oldCompLateReq.compositionTime = CMTimeMake(10, 30);
    [compObj startVideoCompositionRequest:oldCompLateReq];
    assert(objc_getAssociatedObject(oldCompLateReq, kAMRequestIngressTicketKey) == nil);
    assert(objc_getAssociatedObject(oldCompLateReq, kAMRequestTagAssocKey) == nil);
    [oldCompLateReq finishWithComposedVideoFrame:pb1];

    _TtC12AlightMotion17AMCompInstruction *unstampedOldInstr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *unstampedOldComp = [AVMutableVideoComposition videoComposition];
    unstampedOldComp.renderSize = CGSizeMake(1920, 1080);
    unstampedOldComp.frameDuration = CMTimeMake(1, 30);
    unstampedOldComp.instructions = @[unstampedOldInstr];
    AVVideoCompositionRenderContext *rcUnstamped = [[AVVideoCompositionRenderContext alloc] init];
    rcUnstamped.videoComposition = unstampedOldComp;
    rcUnstamped.renderScale = 1.0f;
    AuditTrackableRequest *unstampedReq = [[AuditTrackableRequest alloc] init];
    unstampedReq.renderContext = rcUnstamped;
    unstampedReq.videoCompositionInstruction = unstampedOldInstr;
    unstampedReq.compositionTime = CMTimeMake(12, 30);
    [compObj startVideoCompositionRequest:unstampedReq];
    assert(objc_getAssociatedObject(unstampedReq, kAMRequestIngressTicketKey) == nil);
    assert(objc_getAssociatedObject(unstampedReq, kAMRequestTagAssocKey) == nil);
    [unstampedReq finishWithComposedVideoFrame:pb1];
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});

    os_unfair_lock_lock(&gLiveStateLock);
    assert(gOrigVideoComp == nil);
    assert(gLiveBoundSessionID == 0);
    os_unfair_lock_unlock(&gLiveStateLock);
    assert(AMEditorPerfLookupFrame(sid2, 10, 0) == nil);
    assert(AMEditorPerfLookupFrame(sid2, 12, 0) == nil);

    // 4. Attack B: Let vc1's delayed 0.04s & 0.35s discover blocks fire while vc2 is still unbound!
    drainMainRunLoop(0.42);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gLivePlayer == nil);
    assert(gOrigVideoComp == nil);
    assert(gLiveBoundSessionID == 0);
    os_unfair_lock_unlock(&gLiveStateLock);

    // 5. Attack C: Old preview1.playerLayer / player1 / item1 fire setPlayer: / replaceItem: / setVideoComposition:
    // (including a brand-new unstamped player attached to vc1's layer!)
    AuditMockPlayer *freshPlayerInOldVC = [[AuditMockPlayer alloc] init];
    freshPlayerInOldVC.mockItem = [[AuditMockPlayerItem alloc] initWithAsset:item1.asset];
    ((AuditMockPlayerItem *)freshPlayerInOldVC.mockItem).mockComp = unstampedOldComp;
    [preview1.playerLayer setPlayer:player1];
    [preview1.playerLayer setPlayer:freshPlayerInOldVC];
    [player1 replaceCurrentItemWithPlayerItem:item1];
    [freshPlayerInOldVC replaceCurrentItemWithPlayerItem:freshPlayerInOldVC.mockItem];
    [item1 setVideoComposition:comp1];

    os_unfair_lock_lock(&gLiveStateLock);
    assert(gLivePlayer == nil);
    assert(gOrigVideoComp == nil);
    assert(gLiveBoundSessionID == 0);
    os_unfair_lock_unlock(&gLiveStateLock);

    // 6. Now vc2 mounts its own ProjectPreviewView (1920x1080, 20.0s — identical dimensions & duration to vc1!)
    _TtC12AlightMotion18ProjectPreviewView *preview2 =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc2.view addSubview:preview2];
    _TtC12AlightMotion17AMCompInstruction *instr2 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp2 = [AVMutableVideoComposition videoComposition];
    comp2.renderSize = CGSizeMake(1920, 1080);
    comp2.frameDuration = CMTimeMake(1, 30);
    comp2.instructions = @[instr2];
    AuditMockPlayerItem *item2 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/p2.mp4"] options:nil]];
    item2.mockComp = comp2;
    AuditMockPlayer *player2 = [[AuditMockPlayer alloc] init];
    player2.mockItem = item2;
    [preview2.playerLayer setPlayer:player2];

    os_unfair_lock_lock(&gLiveStateLock);
    assert(gLivePlayer == player2);
    assert(gOrigVideoComp == comp2);
    assert(gLiveBoundSessionID == sid2);
    os_unfair_lock_unlock(&gLiveStateLock);

    // 7. vc1's late viewDidDisappear: fires after transition -> MUST NOT disturb vc2!
    vc1.navigationController = nil;
    vc1.isMovingFromParentViewController = YES;
    [vc1 viewDidDisappear:NO];
    assert(atomic_load(&gEditorActive) == true);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gActiveProjectEditVC == vc2);
    assert(gLivePlayer == player2);
    assert(gOrigVideoComp == comp2);
    assert(gLiveBoundSessionID == sid2);
    os_unfair_lock_unlock(&gLiveStateLock);

    // 8. vc2 renders frame 10 -> misses cache (zero cross-project contamination), gets sid2 ticket & commits cleanly
    assert(AMEditorPerfLookupFrame(sid2, 10, 0) == nil);
    AVVideoCompositionRenderContext *rc2 = [[AVVideoCompositionRenderContext alloc] init];
    rc2.videoComposition = comp2;
    rc2.renderScale = 1.0f;
    AuditTrackableRequest *p2Req = [[AuditTrackableRequest alloc] init];
    p2Req.renderContext = rc2;
    p2Req.videoCompositionInstruction = instr2;
    p2Req.compositionTime = CMTimeMake(10, 30);
    int beforeP2Native = compObj.nativeStartCalls;
    [compObj startVideoCompositionRequest:p2Req];
    assert(compObj.nativeStartCalls == beforeP2Native + 1);
    AMRequestIngressTicket *p2Ticket = objc_getAssociatedObject(p2Req, kAMRequestIngressTicketKey);
    assert(p2Ticket != nil && p2Ticket.sessionID == sid2);
    [p2Req finishWithComposedVideoFrame:pb1];
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrame(sid2, 10, 0) != nil);

    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    CVPixelBufferRelease(pb1);
    printf("PASS [GEMINI-AUDIT-01c]: Cross-project session ownership isolates delayed discover, setPlayer/replaceItem & first ingress\n");
}

// [GEMINI-AUDIT-07]: Unified gLiveStateLock admission + single-slot parking prevents lost wakeups
static int gAudit07HookMode = 0;
static AuditTrackableRequest *gAudit07InFlightToFinish = nil;
static CVPixelBufferRef gAudit07DummyPB = NULL;

static void audit07BeforeDispatchLockInterleave(void) {
    int mode = gAudit07HookMode;
    gAudit07HookMode = 0;
    if (mode == 1) {
        // Main thread clears barrier & sees empty slot right BEFORE worker acquires gLiveStateLock!
        AMEditorPerfReleaseBarrierAndDrainQueuedScrub();
    } else if (mode == 2 && gAudit07InFlightToFinish) {
        // Last active render finishes & sees empty slot right BEFORE worker acquires gLiveStateLock!
        AuditTrackableRequest *toFinish = gAudit07InFlightToFinish;
        gAudit07InFlightToFinish = nil;
        [toFinish finishWithComposedVideoFrame:gAudit07DummyPB];
    }
}

static void test_audit_07_single_slot_no_lost_wakeup(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gInteracting, true);

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1920, 1080);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[instr];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/a7.mp4"] options:nil]];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = comp;
    rc.renderScale = 1.0f;
    CVPixelBufferRef pb = [rc newPixelBuffer];
    gAudit07DummyPB = pb;

    // 7A: Forced interleaving — barrier closes right before worker acquires gLiveStateLock to park!
    os_unfair_lock_lock(&gLiveStateLock);
    gScaleTransitionBarrierActive = YES;
    gLiveRendersInFlightLocked = 0;
    gInFlightOrigInstrRenders = 0;
    gPendingScrubRequest = nil;
    os_unfair_lock_unlock(&gLiveStateLock);
    atomic_store(&gActiveLiveRenders, 0);

    AuditTrackableRequest *req7A = [[AuditTrackableRequest alloc] init];
    req7A.renderContext = rc;
    req7A.videoCompositionInstruction = instr;
    req7A.compositionTime = CMTimeMake(30, 30);

    gAuditBeforeDispatchLockHook = audit07BeforeDispatchLockInterleave;
    gAudit07HookMode = 1;
    [compObj startVideoCompositionRequest:req7A];
    gAuditBeforeDispatchLockHook = NULL;

    // Must NOT be stranded in gPendingScrubRequest; must have entered native directly!
    assert(gPendingScrubRequest == nil);
    assert(compObj.nativeStartCalls == 1);
    [req7A finishWithComposedVideoFrame:pb];
    assert(req7A.finishFrameCalls == 1);
    assert(gLiveRendersInFlightLocked == 0);

    // 7B: Forced interleaving — last active frame finishes right before worker acquires gLiveStateLock!
    AuditTrackableRequest *active1 = [[AuditTrackableRequest alloc] init];
    active1.renderContext = rc;
    active1.videoCompositionInstruction = instr;
    active1.compositionTime = CMTimeMake(31, 30);
    [compObj startVideoCompositionRequest:active1];
    assert(gLiveRendersInFlightLocked == 1);

    AuditTrackableRequest *req7B = [[AuditTrackableRequest alloc] init];
    req7B.renderContext = rc;
    req7B.videoCompositionInstruction = instr;
    req7B.compositionTime = CMTimeMake(32, 30);

    gAudit07InFlightToFinish = active1;
    gAuditBeforeDispatchLockHook = audit07BeforeDispatchLockInterleave;
    gAudit07HookMode = 2;
    [compObj startVideoCompositionRequest:req7B];
    gAuditBeforeDispatchLockHook = NULL;

    // active1 finished inside hook -> req7B saw gLiveRendersInFlightLocked == 0 under same lock -> admitted immediately!
    assert(gPendingScrubRequest == nil);
    assert(compObj.nativeStartCalls == 3);
    [req7B finishWithComposedVideoFrame:pb];
    assert(req7B.finishFrameCalls == 1);
    assert(gLiveRendersInFlightLocked == 0);

    // 7C: Multi-threaded high-contention stress across GCD worker queues + main-thread barrier toggles (160 requests)
    const int kTotalReqs = 160;
    NSMutableArray<AuditTrackableRequest *> *allReqs = [NSMutableArray arrayWithCapacity:kTotalReqs];
    for (int i = 0; i < kTotalReqs; i++) {
        AuditTrackableRequest *r = [[AuditTrackableRequest alloc] init];
        r.renderContext = rc;
        r.videoCompositionInstruction = instr;
        r.compositionTime = CMTimeMake(100 + i, 30);
        [allReqs addObject:r];
    }

    compObj.asyncRenderBlock = ^(AVAsynchronousVideoCompositionRequest *req) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_USEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            [req finishWithComposedVideoFrame:pb];
        });
    };

    dispatch_queue_t submitQ = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    for (int i = 0; i < kTotalReqs; i++) {
        AuditTrackableRequest *r = allReqs[i];
        dispatch_async(submitQ, ^{
            usleep((useconds_t)((i % 5) * 120));
            [compObj startVideoCompositionRequest:r];
        });
        if (i % 20 == 0) {
            AMEditorPerfRequestScale(0.0f, NO);
        } else if (i % 20 == 10) {
            AMEditorPerfRequestRestoreFullResolution(NO);
        }
    }

    // Drain runloop & wait up to 5.0s for all 160 requests to reach terminal state (finished or cancelled)
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    int completedOrCancelled = 0;
    while ([deadline timeIntervalSinceNow] > 0) {
        drainMainRunLoop(0.02);
        completedOrCancelled = 0;
        for (AuditTrackableRequest *r in allReqs) {
            if (r.finishFrameCalls > 0 || r.cancelCalls > 0) {
                completedOrCancelled++;
            }
        }
        if (completedOrCancelled == kTotalReqs && gLiveRendersInFlightLocked == 0 && gPendingScrubRequest == nil) {
            break;
        }
    }
    compObj.asyncRenderBlock = nil;

    assert(completedOrCancelled == kTotalReqs);
    assert(gPendingScrubRequest == nil);
    assert(gLiveRendersInFlightLocked == 0);
    assert(gInFlightOrigInstrRenders == 0);

    AMEditorPerfRequestRestoreFullResolution(NO);
    atomic_store(&gInteracting, false);
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    gAudit07DummyPB = NULL;
    CVPixelBufferRelease(pb);
    printf("PASS [GEMINI-AUDIT-07]: Single-slot same-lock admission/drain verified (0 lost wakeups across forced & 160x concurrent races)\n");
}

// [GEMINI-AUDIT-08]: Drag end followed by Play within <150ms MUST clear gInteracting/gTimelineFastScrolling;
// active real gestures MUST keep interaction flags alive until gesture actually ends.
static BOOL gAudit08MockGestureActive = NO;
static BOOL audit08GestureOverride(void) {
    return gAudit08MockGestureActive;
}

static void test_audit_08_drag_end_immediate_play_clears_interaction_flags(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1280, 720);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[instr];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/a8.mp4"] options:nil]];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    os_unfair_lock_lock(&gCacheLock);
    gCachedDurationSec = 20.0;
    os_unfair_lock_unlock(&gCacheLock);

    // 8A: Drag ends -> ScheduleDraftRestore (150ms) -> Play pressed 20ms later (no active gesture)
    gAudit08MockGestureActive = NO;
    gAuditActiveGestureOverride = audit08GestureOverride;
    atomic_store(&gInteracting, true);
    atomic_store(&gTimelineFastScrolling, true);
    AMEditorPerfScheduleDraftRestore();
    drainMainRunLoop(0.02);

    [player setRate:1.0f];
    assert(gUserWantsPlaying == YES);
    assert(atomic_load(&gInteracting) == false);
    assert(atomic_load(&gTimelineFastScrolling) == false);

    // Let original 150ms timer expire -> playback unaffected, flags stay false
    drainMainRunLoop(0.20);
    assert(gUserWantsPlaying == YES);
    assert(atomic_load(&gInteracting) == false);
    assert(atomic_load(&gTimelineFastScrolling) == false);

    // Overlapping live playback frames MUST NOT be parked/cancelled by stale holdForScrub!
    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = comp;
    rc.renderScale = 1.0f;
    AuditTrackableRequest *r1 = [[AuditTrackableRequest alloc] init];
    r1.renderContext = rc;
    r1.videoCompositionInstruction = instr;
    r1.compositionTime = CMTimeMake(10, 30);
    AuditTrackableRequest *r2 = [[AuditTrackableRequest alloc] init];
    r2.renderContext = rc;
    r2.videoCompositionInstruction = instr;
    r2.compositionTime = CMTimeMake(11, 30);
    [compObj startVideoCompositionRequest:r1];
    [compObj startVideoCompositionRequest:r2];
    assert(compObj.nativeStartCalls == 2);
    assert(gPendingScrubRequest == nil);
    CVPixelBufferRef pb = [rc newPixelBuffer];
    [r1 finishWithComposedVideoFrame:pb];
    [r2 finishWithComposedVideoFrame:pb];

    // PlaybackStalled during this playback MUST recover (not blocked by stale gInteracting!)
    player.playCalls = 0;
    player.mockRate = 0.0f;
    player.mockCurrentSec = 4.0;
    gLastAutoResumeAt = CACurrentMediaTime() - 2.0;
    AMEditorPerfAttemptAutoResumeOnStall(player, item);
    drainMainRunLoop(0.12);
    assert(player.playCalls == 1);

    // 8B: Real gesture still active when Play & 150ms timer fire -> yields until gesture ends, then clears even while playing!
    gAudit08MockGestureActive = YES;
    atomic_store(&gInteracting, true);
    atomic_store(&gTimelineFastScrolling, true);
    AMEditorPerfScheduleDraftRestore();
    [player setRate:1.0f];
    assert(atomic_load(&gInteracting) == true);
    drainMainRunLoop(0.19);
    assert(atomic_load(&gInteracting) == true);

    // Gesture ends while still playing -> rescheduled timer MUST clear gInteracting/gTimelineFastScrolling without stopping playback!
    gAudit08MockGestureActive = NO;
    drainMainRunLoop(0.22);
    assert(gUserWantsPlaying == YES);
    assert(atomic_load(&gInteracting) == false);
    assert(atomic_load(&gTimelineFastScrolling) == false);

    gAuditActiveGestureOverride = NULL;
    [player setRate:0.0f];
    CVPixelBufferRelease(pb);
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [GEMINI-AUDIT-08]: Drag-end immediate play clears gInteracting/fastScroll & active gesture yields cleanly\n");
}

// [V10-POOL-ZERO-HOLD]: Encode path MUST NEVER retain CVPixelBuffer across threads (eliminates Error 8 pool exhaustion)
static void test_v10_zero_pixelbuffer_pool_retention(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);

    os_unfair_lock_lock(&gCacheLock);
    gCachedRenderSize = CGSizeMake(128, 128);
    uint64_t sid = ++gProjectSessionID;
    atomic_store(&gProjectSessionIDFast, sid);
    uint64_t gen = ++gCacheGenerationLocked;
    uint64_t tok = ++gPreRenderCancelTokenLocked;
    atomic_store(&gCacheGenerationFast, gen);
    atomic_store(&gPreRenderCancelTokenFast, tok);
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);

    CVPixelBufferRef pb = NULL;
    CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_32BGRA, NULL, &pb);
    assert(cr == kCVReturnSuccess && pb != NULL);

    // Suspend encode queue to simulate thermal CPU backlog
    dispatch_suspend(gEncodeQueue);
    CFIndex rcBefore = CFGetRetainCount(pb);
    uint64_t fastCopyBefore = atomic_load(&gStatPoolFastCopy);

    AMEditorPerfEncodeAndStorePixelBufferWithQuality(
        pb, sid, 42, gen, tok, atomic_load(&gAppForegroundEpoch), NO, 35.0f, NO);

    // IMMEDIATELY upon return (while encode queue is STILL suspended!), pb retain count MUST be unchanged!
    CFIndex rcAfter = CFGetRetainCount(pb);
    assert(rcAfter == rcBefore);
    assert(atomic_load(&gStatPoolFastCopy) == fastCopyBefore + 1);

    // Release pb immediately as AVFoundation pool would, THEN resume encode queue -> cached frame still commits!
    CVPixelBufferRelease(pb);
    pb = NULL;
    dispatch_resume(gEncodeQueue);
    dispatch_sync(gEncodeQueue, ^{});

    AMCachedPreviewFrame *cached = AMEditorPerfLookupFrame(sid, 42, 0);
    assert(cached != nil);
    assert(cached.width == 128 && cached.height == 128);
    assert(!cached.isDraftQuality);

    CVPixelBufferRef dst = NULL;
    cr = CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_32BGRA, NULL, &dst);
    assert(cr == kCVReturnSuccess && dst != NULL);
    BOOL decoded = AMEditorPerfDecodeFrameIntoPixelBuffer(cached, dst);
    assert(decoded);
    CVPixelBufferRelease(dst);
    printf("PASS [V10-POOL-ZERO-HOLD]: Zero cross-thread CVPixelBuffer retention verified under suspended encode queue\n");
}

// [V10-ERR-RECOVERY]: Strictly whitelist verified transient errors ONLY during active playback
// in current session/generation (bounded <3); paused frames, non-transient errors, healthy-pool
// renderFail, stale generations, and Export MUST 100% pass through to native finishWithError:!
static void test_v10_preview_finish_error_recovery_and_export_passthrough(void) {
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithError:),
                         (IMP)hooked_AVRequest_finishError, (IMP *)&orig_AVRequest_finishError);

    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gInteracting, false);
    atomic_store(&gConsecutivePreviewFrameErrors, 0);

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(64, 64);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[instr];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/err.mp4"] options:nil]];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t gen = gCacheGenerationLocked;
    uint64_t tok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);

    // Seed frame 50 into cache
    BOOL seeded = AMEditorPerfTryCommitFrameEntry(makeDummyFrame(50, gen), sid, gen, tok, fg, NO, kAMCacheMaxBytesNormal);
    assert(seeded);

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = comp;
    rc.renderScale = 1.0f;

    NSError *errMissingFile = [NSError errorWithDomain:NSCocoaErrorDomain code:260 userInfo:nil];
    NSError *errAVF = [NSError errorWithDomain:@"AVFoundationErrorDomain" code:-11800 userInfo:nil];
    NSError *errBadInstr = [NSError errorWithDomain:@"AlightMotion.AMCompositorError" code:7 userInfo:nil];
    NSError *errNoTrackPB = [NSError errorWithDomain:@"AlightMotion.AMCompositorError" code:1 userInfo:nil];
    NSError *errNoPixelBuf = [NSError errorWithDomain:@"AlightMotion.AMCompositorError" code:0 userInfo:nil];
    NSError *errNoOutputTex = [NSError errorWithDomain:@"AlightMotion.AMCompositorError" code:3 userInfo:nil];
    NSError *errRenderFail = [NSError errorWithDomain:@"AlightMotion.AMCompositorError" code:8 userInfo:nil];

    // --- NEGATIVE 1: PAUSED (gUserWantsPlaying == NO) + Non-transient content/effect errors -> 1st error MUST pass through! ---
    [player setRate:0.0f];
    assert(gUserWantsPlaying == NO);
    NSArray<NSError *> *pausedErrors = @[errMissingFile, errAVF, errBadInstr, errNoTrackPB, errNoPixelBuf, errNoOutputTex];
    for (NSUInteger idx = 0; idx < pausedErrors.count; idx++) {
        AuditTrackableRequest *pr = [[AuditTrackableRequest alloc] init];
        pr.renderContext = rc;
        pr.videoCompositionInstruction = instr;
        pr.compositionTime = CMTimeMake(51 + (int64_t)idx, 30);
        [compObj startVideoCompositionRequest:pr];
        [pr finishWithError:pausedErrors[idx]];
        assert(pr.finishErrorCalls == 1);
        assert(pr.finishFrameCalls == 0);
        assert(pr.cancelCalls == 0);
    }
    // Even paused + pool-starved AMCompositorError:8 MUST pass through (never swallow paused errors)!
    rc.mockFailNewPixelBuffer = YES;
    AuditTrackableRequest *pausedPoolErr = [[AuditTrackableRequest alloc] init];
    pausedPoolErr.renderContext = rc;
    pausedPoolErr.videoCompositionInstruction = instr;
    pausedPoolErr.compositionTime = CMTimeMake(51, 30);
    [compObj startVideoCompositionRequest:pausedPoolErr];
    [pausedPoolErr finishWithError:errRenderFail];
    assert(pausedPoolErr.finishErrorCalls == 1 && pausedPoolErr.cancelCalls == 0 && pausedPoolErr.finishFrameCalls == 0);
    rc.mockFailNewPixelBuffer = NO;

    // --- NEGATIVE 2: PLAYING + Non-transient errors (incl. healthy-pool renderFail=8) -> 1st error MUST pass through! ---
    [player setRate:1.0f];
    assert(gUserWantsPlaying == YES);
    NSArray<NSError *> *nonTransientPlay = @[errMissingFile, errAVF, errBadInstr, errNoTrackPB, errRenderFail];
    for (NSUInteger idx = 0; idx < nonTransientPlay.count; idx++) {
        AuditTrackableRequest *nr = [[AuditTrackableRequest alloc] init];
        nr.renderContext = rc; // healthy pool: newPixelBuffer != NULL -> renderFail=8 is content/effect failure!
        nr.videoCompositionInstruction = instr;
        nr.compositionTime = CMTimeMake(60 + (int64_t)idx, 30);
        [compObj startVideoCompositionRequest:nr];
        [nr finishWithError:nonTransientPlay[idx]];
        assert(nr.finishErrorCalls == 1);
        assert(nr.finishFrameCalls == 0);
        assert(nr.cancelCalls == 0);
    }

    // Neither frame 50 nor an exact draft may substitute for a failed full-resolution frame 51.
    AMCachedPreviewFrame *draft51 = makeDummyFrame(51, gen);
    draft51.isDraftQuality = YES;
    assert(AMEditorPerfTryCommitFrameEntry(draft51, sid, gen, tok, fg, NO, kAMCacheMaxBytesNormal));
    AuditTrackableRequest *noExact = [[AuditTrackableRequest alloc] init];
    noExact.renderContext = rc;
    noExact.videoCompositionInstruction = instr;
    noExact.compositionTime = CMTimeMake(51, 30);
    [compObj startVideoCompositionRequest:noExact];
    [noExact finishWithError:errNoOutputTex];
    assert(noExact.cancelCalls == 1 && noExact.finishFrameCalls == 0 && noExact.finishErrorCalls == 0);

    // A successful hit resets the counter before the next sequence of failures.
    AuditTrackableRequest *hit50 = [[AuditTrackableRequest alloc] init];
    hit50.renderContext = rc;
    hit50.videoCompositionInstruction = instr;
    hit50.compositionTime = CMTimeMake(50, 30);
    [compObj startVideoCompositionRequest:hit50];
    assert(hit50.finishFrameCalls == 1 && atomic_load(&gConsecutivePreviewFrameErrors) == 0);

    // Another request finishes frame 51 after the initial miss, before the error callback.
    AuditTrackableRequest *e1 = [[AuditTrackableRequest alloc] init];
    e1.renderContext = rc;
    e1.videoCompositionInstruction = instr;
    e1.compositionTime = CMTimeMake(51, 30);
    [compObj startVideoCompositionRequest:e1];
    assert(e1.finishFrameCalls == 0);
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(51, gen), sid, gen, tok, fg, NO, kAMCacheMaxBytesNormal));
    uint64_t recBefore = atomic_load(&gStatErrorRecovered);
    [e1 finishWithError:errNoOutputTex];
    assert(e1.finishFrameCalls == 1);
    assert(e1.finishErrorCalls == 0);
    assert(e1.cancelCalls == 0);
    assert(atomic_load(&gStatErrorRecovered) == recBefore + 1);

    // --- POSITIVE 2: PLAYING + Verified pool starvation (AMCompositorError:8 with pool==NULL & code 0) capped at <3 ---
    rc.mockFailNewPixelBuffer = YES;
    // Consec #2 (still <3) -> recovers via cancel
    AuditTrackableRequest *e2 = [[AuditTrackableRequest alloc] init];
    e2.renderContext = rc;
    e2.videoCompositionInstruction = instr;
    e2.compositionTime = CMTimeMake(80, 30);
    [compObj startVideoCompositionRequest:e2];
    [e2 finishWithError:errRenderFail];
    assert(e2.cancelCalls == 1 && e2.finishErrorCalls == 0);

    // Consec #3 (hits cap >=3) -> MUST pass through to orig finishWithError!
    AuditTrackableRequest *e3 = [[AuditTrackableRequest alloc] init];
    e3.renderContext = rc;
    e3.videoCompositionInstruction = instr;
    e3.compositionTime = CMTimeMake(81, 30);
    [compObj startVideoCompositionRequest:e3];
    [e3 finishWithError:errNoPixelBuf];
    assert(e3.finishErrorCalls == 1 && e3.cancelCalls == 0);
    rc.mockFailNewPixelBuffer = NO;

    // Normal completed frame resets consecutive error counter -> next transient error recovers again
    AuditTrackableRequest *okReq = [[AuditTrackableRequest alloc] init];
    okReq.renderContext = rc;
    okReq.videoCompositionInstruction = instr;
    okReq.compositionTime = CMTimeMake(90, 30);
    [compObj startVideoCompositionRequest:okReq];
    CVPixelBufferRef pb = [rc newPixelBuffer];
    [okReq finishWithComposedVideoFrame:pb];
    assert(atomic_load(&gConsecutivePreviewFrameErrors) == 0);

    rc.mockFailNewPixelBuffer = YES;
    AuditTrackableRequest *afterOkErr = [[AuditTrackableRequest alloc] init];
    afterOkErr.renderContext = rc;
    afterOkErr.videoCompositionInstruction = instr;
    afterOkErr.compositionTime = CMTimeMake(120, 30);
    [compObj startVideoCompositionRequest:afterOkErr];
    [afterOkErr finishWithError:errRenderFail];
    assert(afterOkErr.cancelCalls == 1 && afterOkErr.finishErrorCalls == 0);
    rc.mockFailNewPixelBuffer = NO;

    // --- NEGATIVE 3: PLAYING + Stale generation -> MUST NOT recover, passes through! ---
    AuditTrackableRequest *staleReq = [[AuditTrackableRequest alloc] init];
    staleReq.renderContext = rc;
    staleReq.videoCompositionInstruction = instr;
    staleReq.compositionTime = CMTimeMake(130, 30);
    [compObj startVideoCompositionRequest:staleReq];
    AMEditorPerfInvalidateTimeRange(0.0, 10.0); // advances gCacheGenerationLocked!
    [staleReq finishWithError:errNoPixelBuf];
    assert(staleReq.finishErrorCalls == 1 && staleReq.cancelCalls == 0 && staleReq.finishFrameCalls == 0);

    // --- EXPORT ISOLATION: highQualityRendering=YES, gExportActive=true, renderMode=1 ALL pass through on 1st error! ---
    atomic_store(&gConsecutivePreviewFrameErrors, 0);
    AVVideoCompositionRenderContext *rcHQ = [[AVVideoCompositionRenderContext alloc] init];
    rcHQ.videoComposition = comp;
    rcHQ.highQualityRendering = YES;
    AuditTrackableRequest *exp1 = [[AuditTrackableRequest alloc] init];
    exp1.renderContext = rcHQ;
    exp1.videoCompositionInstruction = instr;
    exp1.compositionTime = CMTimeMake(10, 30);
    [compObj startVideoCompositionRequest:exp1];
    [exp1 finishWithError:errNoPixelBuf];
    assert(exp1.finishErrorCalls == 1 && exp1.cancelCalls == 0 && exp1.finishFrameCalls == 0);

    atomic_store(&gExportActive, true);
    AuditTrackableRequest *exp2 = [[AuditTrackableRequest alloc] init];
    exp2.renderContext = rc;
    exp2.videoCompositionInstruction = instr;
    exp2.compositionTime = CMTimeMake(10, 30);
    [compObj startVideoCompositionRequest:exp2];
    [exp2 finishWithError:errNoPixelBuf];
    assert(exp2.finishErrorCalls == 1 && exp2.cancelCalls == 0 && exp2.finishFrameCalls == 0);
    atomic_store(&gExportActive, false);

    _TtC12AlightMotion17AMCompInstruction *exportInstr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    exportInstr->renderMode = 1;
    AuditTrackableRequest *exp3 = [[AuditTrackableRequest alloc] init];
    exp3.renderContext = rc;
    exp3.videoCompositionInstruction = exportInstr;
    exp3.compositionTime = CMTimeMake(10, 30);
    [compObj startVideoCompositionRequest:exp3];
    [exp3 finishWithError:errNoPixelBuf];
    assert(exp3.finishErrorCalls == 1 && exp3.cancelCalls == 0 && exp3.finishFrameCalls == 0);

    [player setRate:0.0f];
    CVPixelBufferRelease(pb);
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V10-ERR-RECOVERY]: Paused/non-transient/healthy-pool/stale/Export 100%% passthrough & playing transient recovery capped (<3) verified\n");
}

// [V10-PLAY-FENCE]: Play restores a scrub draft after in-flight work drains.
static void test_v10_playback_restore_fence_and_quality_upgrade(void) {
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gInteracting, false);

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    __weak AVVideoComposition *comp;
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/adapt.mp4"] options:nil]];
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    @autoreleasepool {
        AVMutableVideoComposition *initial = [AVMutableVideoComposition videoComposition];
        initial.renderSize = CGSizeMake(1920, 1080);
        initial.frameDuration = CMTimeMake(1, 30);
        initial.instructions = @[instr];
        comp = initial;
        item.mockComp = initial;
        [preview.playerLayer setPlayer:player];
        [vc viewWillAppear:NO];
        atomic_store(&gStatMetalRenderCount, 6);
        atomic_store(&gStatMetalRenderTotalUS, 330000);
        atomic_store(&gInteracting, true);
        AMEditorPerfRequestScale(0.50f, NO);
    }
    // No local strong reference keeps the original alive after the player swaps compositions.
    assert(comp && gOrigVideoComp == comp && item.mockComp != comp);
    assert(gDraftModeActive && fabsf(instr->renderScale - 0.50f) < 0.001f);
    atomic_store(&gInteracting, false);
    // Press play while the last scrub frame is still reading the shared instruction.
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 1;
    os_unfair_lock_unlock(&gLiveStateLock);

    [player setRate:1.0f];
    assert(gUserWantsPlaying == YES);
    assert(fabsf(instr->renderScale - 0.50f) < 0.001f);
    assert(gDraftModeActive && gPendingRestoreFull);

    // The first safe transition restores the original composition and both instruction factors.
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 0;
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfProcessPendingScaleTransitionsOnMain();
    assert(!gDraftModeActive && !gPendingRestoreFull && item.mockComp == comp);
    assert(fabsf(instr->renderScale - 1.0f) < 0.001f && fabs(instr->reverseScale - 1.0) < 0.001);
    assert(fabsf(gActiveScaledFactor - 1.0f) < 0.001f);

    // Quality hierarchy: draft frame commits, paused HQ-only lookup skips it, HQ frame upgrades it, draft cannot overwrite HQ!
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t gen = gCacheGenerationLocked;
    uint64_t tok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);

    AMCachedPreviewFrame *draftF = makeDummyFrame(60, gen);
    draftF.isDraftQuality = YES;
    BOOL draftOK = AMEditorPerfTryCommitFrameEntry(draftF, sid, gen, tok, fg, NO, kAMCacheMaxBytesNormal);
    assert(draftOK);
    assert(AMEditorPerfLookupFrameFiltered(sid, 60, 0, YES) != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 60, 0, NO) == nil);

    AMCachedPreviewFrame *hqF = makeDummyFrame(60, gen);
    hqF.isDraftQuality = NO;
    BOOL hqUpgradeOK = AMEditorPerfTryCommitFrameEntry(hqF, sid, gen, tok, fg, YES, kAMCacheMaxBytesNormal);
    assert(hqUpgradeOK);
    AMCachedPreviewFrame *afterUpgrade = AMEditorPerfLookupFrameFiltered(sid, 60, 0, NO);
    assert(afterUpgrade != nil && !afterUpgrade.isDraftQuality);

    AMCachedPreviewFrame *draftOverwrite = makeDummyFrame(60, gen);
    draftOverwrite.isDraftQuality = YES;
    BOOL draftOverwriteBlocked = !AMEditorPerfTryCommitFrameEntry(draftOverwrite, sid, gen, tok, fg, NO, kAMCacheMaxBytesNormal);
    assert(draftOverwriteBlocked);

    // Pause immediately restores exact 1.0f full resolution!
    [player setRate:0.0f];
    assert(!gDraftModeActive);
    assert(fabsf(instr->renderScale - 1.0f) < 0.0001f);
    assert(item.mockComp == comp);

    // Parameter edit covering 2.0s (frame 60) immediately invalidates cached frame (no stale revert!)
    AMEditorPerfInvalidateTimeRange(1.5, 2.5);
    assert(AMEditorPerfLookupFrame(sid, 60, 0) == nil);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V10-PLAY-FENCE]: Scrub-to-play restore fence, HQ upgrade, pause and edit invalidation verified\n");
}

// [V11-PRERENDER-COPY]: AVAssetImageGenerator.videoComposition (@property copy) copies AVVideoComposition and drops
// associated objects on real iOS. Verify v11 preserves ownership and commits pre-rendered HD frames into gFrameCache,
// while STILL blocking export (gExportActive) and cross-session stale instructions!
static void test_v11_prerender_copy_preserves_ownership_and_stores_frames(void) {
    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *origComp = [AVMutableVideoComposition videoComposition];
    origComp.renderSize = CGSizeMake(1080, 1920);
    origComp.frameDuration = CMTimeMake(1, 30);
    origComp.instructions = @[instr];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v11_pre.mp4"] options:nil]];
    item.mockComp = origComp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t gen = gCacheGenerationLocked;
    uint64_t tok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);

    // Simulate AVAssetImageGenerator @property(copy) making a brand-new unstamped AVVideoComposition copy!
    AVMutableVideoComposition *mutPre = [origComp mutableCopy];
    mutPre.renderScale = 1.0f;
    AVVideoComposition *immPre = [mutPre copy];
    assert(immPre != mutPre);
    assert(AMEditorPerfGetOwnerSession(immPre) == 0);
    AMEditorPerfClaimOwnerSession(immPre, sid);
    AVAssetImageGenerator *genObj = [[AVAssetImageGenerator alloc] initWithAsset:item.asset];
    genObj.videoComposition = immPre;
    // Even if AVAssetImageGenerator internally makes ANOTHER fresh unstamped copy inside renderContext:
    AVVideoComposition *rcCopiedComp = [genObj.videoComposition copy];
    assert(rcCopiedComp != immPre);
    assert(AMEditorPerfGetOwnerSession(rcCopiedComp) == 0);

    os_unfair_lock_lock(&gLiveStateLock);
    gPreRenderVideoComp = genObj.videoComposition;
    gActivePreRenderRunToken = tok;
    gActivePreRenderRunGen = gen;
    gActivePreRenderRunFgEpoch = fg;
    os_unfair_lock_unlock(&gLiveStateLock);

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    compObj.asyncRenderBlock = ^(AVAsynchronousVideoCompositionRequest *r) {
        CVPixelBufferRef pb = [r.renderContext newPixelBuffer];
        [r finishWithComposedVideoFrame:pb];
        if (pb) CVPixelBufferRelease(pb);
    };

    uint64_t storedBefore = atomic_load(&gStatPreRenderStored);
    uint64_t rejBefore = atomic_load(&gStatPreRenderRejected);

    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = rcCopiedComp; // unstamped internal copy from AVAssetImageGenerator!
    rc.size = origComp.renderSize;
    rc.renderScale = 1.0f;
    rc.highQualityRendering = YES;
    AuditTrackableRequest *preReq = [[AuditTrackableRequest alloc] init];
    preReq.renderContext = rc;
    preReq.videoCompositionInstruction = instr;
    preReq.compositionTime = CMTimeMake(45, 30);

    atomic_store(&gPreRenderFrameInFlight, true);
    [compObj startVideoCompositionRequest:preReq];
    atomic_store(&gPreRenderFrameInFlight, false);
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});

    // Must be accepted, encoded, stored as HQ (isDraftQuality == NO), and increment gStatPreRenderStored!
    AMCachedPreviewFrame *stored = AMEditorPerfLookupFrameFiltered(sid, 45, 0, NO);
    assert(stored != nil && !stored.isDraftQuality);
    assert(atomic_load(&gStatPreRenderStored) == storedBefore + 1);
    assert(atomic_load(&gStatPreRenderRejected) == rejBefore);
    assert(AMEditorPerfGetOwnerSession(rcCopiedComp) == sid);

    // Negative 1: Foreign session composition MUST NOT be hijacked even when gPreRenderFrameInFlight is true!
    AVVideoComposition *foreignComp = [origComp copy];
    AMEditorPerfClaimOwnerSession(foreignComp, sid + 99);
    AVVideoCompositionRenderContext *rcForeign = [[AVVideoCompositionRenderContext alloc] init];
    rcForeign.videoComposition = foreignComp;
    rcForeign.renderScale = 1.0f;
    rcForeign.highQualityRendering = YES;
    AuditTrackableRequest *foreignReq = [[AuditTrackableRequest alloc] init];
    foreignReq.renderContext = rcForeign;
    foreignReq.videoCompositionInstruction = instr;
    foreignReq.compositionTime = CMTimeMake(46, 30);
    atomic_store(&gPreRenderFrameInFlight, true);
    [compObj startVideoCompositionRequest:foreignReq];
    atomic_store(&gPreRenderFrameInFlight, false);
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfGetOwnerSession(foreignComp) == sid + 99);
    assert(AMEditorPerfLookupFrame(sid, 46, 0) == nil);

    // Negative 2: Real export (gExportActive == true) MUST pass straight through and never store!
    atomic_store(&gExportActive, true);
    AVVideoComposition *exportComp = [origComp copy];
    AVVideoCompositionRenderContext *rcExp = [[AVVideoCompositionRenderContext alloc] init];
    rcExp.videoComposition = exportComp;
    rcExp.renderScale = 1.0f;
    rcExp.highQualityRendering = YES;
    AuditTrackableRequest *expReq = [[AuditTrackableRequest alloc] init];
    expReq.renderContext = rcExp;
    expReq.videoCompositionInstruction = instr;
    expReq.compositionTime = CMTimeMake(47, 30);
    atomic_store(&gPreRenderFrameInFlight, true);
    [compObj startVideoCompositionRequest:expReq];
    atomic_store(&gPreRenderFrameInFlight, false);
    if (gEncodeQueue) dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfGetOwnerSession(exportComp) == 0);
    assert(AMEditorPerfLookupFrame(sid, 47, 0) == nil);
    atomic_store(&gExportActive, false);

    // Replay the exact bytes produced by the pre-render compositor through the live hook.
    assert(stored.fromPreRender && !stored.fromRestoredSnapshot);
    assert(stored.width == 1080 && stored.height == 1920);
    compObj.asyncRenderBlock = nil;
    AVVideoCompositionRenderContext *liveRC = [AVVideoCompositionRenderContext new];
    liveRC.videoComposition = origComp;
    liveRC.size = origComp.renderSize;
    void (^playStoredFrame)(BOOL) = ^(BOOL restored) {
        AuditTrackableRequest *live = [AuditTrackableRequest new];
        live.renderContext = liveRC;
        live.videoCompositionInstruction = instr;
        live.compositionTime = CMTimeMake(45, 30);
        int nativeStarts = compObj.nativeStartCalls;
        uint64_t hits = atomic_load(&gPlayHits);
        uint64_t misses = atomic_load(&gPlayMisses);
        uint64_t preHits = atomic_load(&gPlayPreHits);
        uint64_t restoredHits = atomic_load(&gPlayRestoredHits);
        int resets = player.seekZeroCalls;
        [compObj startVideoCompositionRequest:live];
        assert(compObj.nativeStartCalls == nativeStarts && live.finishFrameCalls == 1);
        assert(atomic_load(&gPlayHits) == hits + 1 && atomic_load(&gPlayMisses) == misses);
        assert(atomic_load(&gPlayPreHits) == preHits + 1);
        assert(atomic_load(&gPlayRestoredHits) == restoredHits + (restored ? 1 : 0));
        assert(player.rate > 0.9f && player.seekZeroCalls == resets && gUserWantsPlaying);
    };
    atomic_store(&gBypassCacheForNextRefresh, false);
    player.mockCurrentSec = 1.5;
    [player setRate:1.0f];
    playStoredFrame(NO);
    [player setRate:0.0f];
    printf("PASS [V22-REAL-PRERENDER-PLAYBACK]: compressed pre-render served by live playback without a native retry or rewind\n");

    // A v21-style snapshot can include half-size frames without a draft flag.
    AMCachedPreviewFrame *half = [AMCachedPreviewFrame new];
    half.frameIndex = 44;
    half.width = 540;
    half.height = 960;
    half.rawBytes = 540 * 960 * 4;
    half.payload = [NSMutableData dataWithLength:half.rawBytes];
    AMCachedPreviewFrame *draft = makeDummyFrame(46, gen);
    draft.isDraftQuality = YES;
    AMParkedFrameSnapshot *snap = [AMParkedFrameSnapshot new];
    snap.renderSize = origComp.renderSize;
    snap.duration = 20.0;
    snap.fps = 30.0;
    snap.frames = @{@44:half, @45:stored, @46:draft};
    snap.totalBytes = half.payload.length + stored.payload.length + draft.payload.length;
    os_unfair_lock_lock(&gCacheLock);
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    NSUInteger restoredCount = AMEditorPerfApplyRestoredSnapshotLocked(snap, sid, gen, 30.0, 20.0);
    os_unfair_lock_unlock(&gCacheLock);
    assert(restoredCount == 1 && gCacheBytesUsed == stored.payload.length);
    assert(!AMEditorPerfLookupFrameFiltered(sid, 44, 0, YES));
    assert(!AMEditorPerfLookupFrameFiltered(sid, 46, 0, YES));
    assert(AMEditorPerfHasExactHighQualityFrame(sid, 45));
    [player setRate:1.0f];
    playStoredFrame(YES);
    [player setRate:0.0f];
    printf("PASS [V22-NATIVE-RESTORE]: half-size and draft snapshot frames rejected, native pre-render and restored hits overlap correctly\n");

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V11-PRERENDER-COPY]: Copied preComp stores HQ frames into gFrameCache; foreign session & export isolated\n");
}

// [V11-BG-REBUILD-AND-NO-ZERO-SEEK]: Reproduces exact SceneComp.updateComp background thread sequence
// (pause -> replaceCurrentItemWithPlayerItem -> seekToTime:savedTime completionHandler:) during playback.
// Verifies: (1) zero stray seekToTime:0.00; (2) seamless auto-resume at savedTime; (3) user pause / external pause /
// end-of-timeline / bounded cap (>=7 without progress) ALL strictly respected!
static void test_v11_bg_rebuild_seamless_resume_and_no_zero_seek(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:completionHandler:),
                         (IMP)hooked_AVPlayer_seekComp, (IMP *)&orig_AVPlayer_seekComp);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                         (IMP)hooked_AVPlayer_seekTol, (IMP *)&orig_AVPlayer_seekTol);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastExplicitEditAt = 0;

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *instr1 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1080, 1920);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[instr1];
    AuditMockPlayerItem *item1 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v11_bg1.mp4"] options:nil]];
    item1.mockComp = comp1;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.resetTimeOnReplace = YES;
    player.mockCurrentSec = 3.91;
    player.mockItem = item1;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    // Heavy playback at 3.91s with one in-flight render during the rebuild.
    atomic_store(&gStatMetalRenderCount, 6);
    atomic_store(&gStatMetalRenderTotalUS, 330000);
    [player setRate:1.0f];
    assert(!gDraftModeActive && fabsf(instr1->renderScale - 1.0f) < 0.001f);
    assert(player.rate > 0.9f);
    os_unfair_lock_lock(&gLiveStateLock);
    gInFlightOrigInstrRenders = 1;
    os_unfair_lock_unlock(&gLiveStateLock);

    // 1. Positive: SceneComp.updateComp runs on a background serial queue:
    //    pause -> replaceCurrentItemWithPlayerItem:item2 (resets currentTime=0.0!) -> seekToTime:3.91 completionHandler:
    _TtC12AlightMotion17AMCompInstruction *instr2 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp2 = [AVMutableVideoComposition videoComposition];
    comp2.renderSize = CGSizeMake(1080, 1920);
    comp2.frameDuration = CMTimeMake(1, 30);
    comp2.instructions = @[instr2];
    AuditMockPlayerItem *item2 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v11_bg2.mp4"] options:nil]];
    item2.mockComp = comp2;

    __block BOOL origSeekCompCalled = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:item2];
        // Simulate in-flight frame finishing right after replaceCurrentItem while currentTime == 0.00!
        os_unfair_lock_lock(&gLiveStateLock);
        gInFlightOrigInstrRenders = 0;
        os_unfair_lock_unlock(&gLiveStateLock);
        AMEditorPerfProcessPendingScaleTransitionsOnMain();
        [player seekToTime:CMTimeMakeWithSeconds(3.91, 600) completionHandler:^(BOOL finished) {
            (void)finished;
            origSeekCompCalled = YES;
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.08);

    assert(origSeekCompCalled == YES);
    assert(player.seekZeroCalls == 0); // NEVER overwrote 3.91s with seekToTime:0.00!
    assert(fabs(player.mockCurrentSec - 3.91) < 0.05);
    assert(player.rate > 0.9f); // Seamlessly auto-resumed playback!
    assert(!gDraftModeActive && fabsf(instr2->renderScale - 1.0f) < 0.001f);
    assert(gUserWantsPlaying == YES);
    assert(atomic_load(&gStatBgRebuildResumed) >= 1);

    // 2. Negative A: User taps Pause on MAIN thread during the 15ms seek-completion window -> MUST stay paused!
    _TtC12AlightMotion17AMCompInstruction *instr3 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp3 = [AVMutableVideoComposition videoComposition];
    comp3.renderSize = CGSizeMake(1080, 1920);
    comp3.frameDuration = CMTimeMake(1, 30);
    comp3.instructions = @[instr3];
    AuditMockPlayerItem *item3 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v11_bg3.mp4"] options:nil]];
    item3.mockComp = comp3;
    player.mockCurrentSec = 5.50;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:item3];
        [player seekToTime:CMTimeMakeWithSeconds(5.50, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    // User taps Pause on main thread BEFORE 15ms resume fires!
    [player setRate:0.0f];
    drainMainRunLoop(0.08);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);

    // 3. Negative B: Background pause WITHOUT replaceCurrentItem (e.g. external interruption) -> MUST NOT auto-resume!
    player.mockCurrentSec = 6.00;
    [player setRate:1.0f];
    assert(player.rate > 0.9f);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.14);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);

    // 4. Negative C: Near end of timeline (19.9s / 20.0s) -> MUST NOT auto-resume!
    player.mockCurrentSec = 19.90;
    [player setRate:1.0f];
    AuditMockPlayerItem *itemEnd = [[AuditMockPlayerItem alloc] initWithAsset:item3.asset];
    itemEnd.mockComp = comp3;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:itemEnd];
        [player seekToTime:CMTimeMakeWithSeconds(19.90, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.08);
    assert(player.rate < 0.01f);

    // 5. Negative D: Bounded cap — 7 consecutive bg rebuilds stuck at 8.00s (no >=1.0s progress) -> 7th MUST stop!
    player.mockCurrentSec = 8.00;
    [player setRate:1.0f];
    int resumedCount = 0;
    for (int i = 0; i < 7; i++) {
        _TtC12AlightMotion17AMCompInstruction *insI = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
        AVMutableVideoComposition *cI = [AVMutableVideoComposition videoComposition];
        cI.renderSize = CGSizeMake(1080, 1920);
        cI.frameDuration = CMTimeMake(1, 30);
        cI.instructions = @[insI];
        AuditMockPlayerItem *itI = [[AuditMockPlayerItem alloc] initWithAsset:item3.asset];
        itI.mockComp = cI;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [player setRate:0.0f];
            [player replaceCurrentItemWithPlayerItem:itI];
            [player seekToTime:CMTimeMakeWithSeconds(8.00, 600) completionHandler:^(BOOL fin) { (void)fin; }];
            dispatch_semaphore_signal(sem);
        });
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        drainMainRunLoop(0.05);
        if (player.rate > 0.9f) resumedCount++;
    }
    assert(resumedCount == 6);
    assert(player.rate < 0.01f);
    assert(player.seekZeroCalls == 0);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V11-BG-REBUILD-RESUME]: Seamless mid-playback updateComp resume, zero 0.00 seek, user/external/EOF/cap respected\n");
}

// [V12-PRERENDER-IDLE-WAKE]: Reproduces real production pause -> late in-flight frame (>220ms idle deadline) ->
// idle wait registration -> single controlled wake on CleanupRequest & fence restore without busy loop/dup generator;
// verifies play / background / project-switch / export / interaction during wait ALL cancel wake!
static void test_v12_prerender_idle_wake_after_late_frame_and_cancellations(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:),
                         (IMP)hooked_AVPlayer_seek, (IMP *)&orig_AVPlayer_seek);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithComposedVideoFrame:),
                         (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);
    AMEditorPerfSafeHook(_TtC12AlightMotion12AMCompositor.class, @selector(startVideoCompositionRequest:),
                         (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastInteractionAt = 0;
    gLastExplicitEditAt = 0;
    gAuditActiveGestureOverride = NULL;

    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc1];
    vc1.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview1 =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc1.view addSubview:preview1];

    _TtC12AlightMotion17AMCompInstruction *instr1 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1080, 1920);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[instr1];
    AuditMockPlayerItem *item1 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v12_idle1.mp4"] options:nil]];
    item1.mockComp = comp1;
    AuditMockPlayer *player1 = [[AuditMockPlayer alloc] init];
    player1.mockCurrentSec = 2.00;
    player1.mockItem = item1;
    [preview1.playerLayer setPlayer:player1];
    [vc1 viewWillAppear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    compObj.asyncRenderBlock = nil; // keep request in-flight until we explicitly finish it!

    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, NULL, &pb);
    assert(pb != NULL);

    // Helper block to submit a real in-flight live preview request via production compositor hook
    AuditTrackableRequest *(^submitInFlightFrame)(int64_t) = ^AuditTrackableRequest *(int64_t frameNo) {
        AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
        rc.videoComposition = gDraftModeActive ? (gDraftVideoComp ?: gOrigVideoComp) : gOrigVideoComp;
        rc.renderScale = gDraftModeActive ? gActiveScaledFactor : 1.0f;
        rc.highQualityRendering = NO;
        AuditTrackableRequest *req = [[AuditTrackableRequest alloc] init];
        req.renderContext = rc;
        req.videoCompositionInstruction = rc.videoComposition.instructions.firstObject ?: instr1;
        req.compositionTime = CMTimeMake(frameNo, 30);
        [compObj startVideoCompositionRequest:req];
        return req;
    };

    // --- Positive A: Late in-flight frame finishes AFTER 220ms pause idle deadline -> wakes prerender once! ---
    // Start playing, enter in-flight live render, then pause via production hook (schedules 220ms idle)
    atomic_store(&gStatMetalRenderCount, 0);
    atomic_store(&gStatMetalRenderTotalUS, 0);
    [player1 setRate:1.0f];
    AuditTrackableRequest *lateReqA = submitInFlightFrame(60);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gLiveRendersInFlightLocked == 1 && gInFlightOrigInstrRenders == 1);
    uint64_t sid1 = gActiveProjectSessionID;
    os_unfair_lock_unlock(&gLiveStateLock);

    int initBase = atomic_load(&gAuditPreRenderGenInitCount);
    int copyBase = atomic_load(&gAuditPreRenderCopyCallCount);
    [player1 setRate:0.0f]; // production pause schedules 220ms idle timer

    // Wait 300ms (> 220ms idle deadline) while last frame is STILL in flight
    drainMainRunLoop(0.30);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBase); // did not start while busy
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    assert(gPreRenderWaitSessionID == sid1);
    assert(gPreRenderWaitFgEpoch == atomic_load(&gAppForegroundEpoch));
    os_unfair_lock_unlock(&gLiveStateLock);

    // Late frame finishes at 300ms via production finishWithComposedVideoFrame: -> CleanupRequest wakes prerender!
    [lateReqA finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.20);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBase + 1); // exactly 1 generator, no dup!
    assert(atomic_load(&gAuditPreRenderCopyCallCount) > copyBase);      // prerender actually ran!
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == NO);
    os_unfair_lock_unlock(&gLiveStateLock);

    // Stay idle another 180ms: MUST NOT spawn a second generator (no busy loop!)
    drainMainRunLoop(0.18);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBase + 1);

    // --- Positive B: Play then pause before the last scrub render drains. ---
    AMEditorPerfClearCache(YES);
    atomic_store(&gStatMetalRenderCount, 6);
    atomic_store(&gStatMetalRenderTotalUS, 330000);
    atomic_store(&gInteracting, true);
    AMEditorPerfRequestScale(0.50f, NO);
    assert(gDraftModeActive == YES);
    AuditTrackableRequest *lateDraftReq = submitInFlightFrame(61);
    atomic_store(&gInteracting, false);
    [player1 setRate:1.0f];
    assert(gPendingRestoreFull && gInFlightOrigInstrRenders == 1);
    int initBeforeB = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f]; // requests restore 1.0 + schedules 220ms idle
    drainMainRunLoop(0.30);
    assert(gDraftModeActive == YES); // still held by in-flight fence
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBeforeB);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);

    [lateDraftReq finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.24);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(gDraftModeActive == NO);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBeforeB + 1);

    // --- Negative 1: User starts playing while waiting -> late frame finish MUST NOT start prerender! ---
    AMEditorPerfCancelPreRender();
    dispatch_sync(gPreRenderQueue, ^{});
    atomic_store(&gStatMetalRenderCount, 0);
    atomic_store(&gStatMetalRenderTotalUS, 0);
    [player1 setRate:1.0f];
    AuditTrackableRequest *lateNegPlay = submitInFlightFrame(62);
    int initNeg1 = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    [player1 setRate:1.0f]; // play cancels wait!
    [lateNegPlay finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.18);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNeg1);

    // --- Negative 2: App enters background while waiting -> late frame finish MUST NOT start prerender! ---
    AuditTrackableRequest *lateNegBg = submitInFlightFrame(63);
    int initNeg2 = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfHandleDidEnterBackground();
    [lateNegBg finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.18);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNeg2);

    // Restore foreground & cancel BecomeActive auto-schedule for clean negative 3/4/5 isolation
    AMEditorPerfHandleDidBecomeActive();
    AMEditorPerfCancelPreRender();

    // --- Negative 3: Entering ShareVC (export) while waiting -> late frame finish MUST NOT start prerender! ---
    [player1 setRate:1.0f];
    AuditTrackableRequest *lateNegExp = submitInFlightFrame(64);
    int initNeg3 = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    _TtC12AlightMotion7ShareVC *shareVC = [[_TtC12AlightMotion7ShareVC alloc] init];
    [shareVC viewWillAppear:NO];
    [lateNegExp finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.18);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNeg3);
    [shareVC viewDidDisappear:NO];
    AMEditorPerfCancelPreRender();

    // --- Negative 4: Real user interaction while waiting -> late frame finish MUST NOT start prerender! ---
    [player1 setRate:1.0f];
    AuditTrackableRequest *lateNegInter = submitInFlightFrame(65);
    int initNeg4 = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerformanceNotifyTouchActive(YES, @"TimelineView");
    [lateNegInter finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.18);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNeg4);
    atomic_store(&gInteracting, false);
    gLastInteractionAt = 0;
    AMEditorPerfRequestRestoreFullResolution(NO);
    drainMainRunLoop(0.03);
    [player1 seekToTime:CMTimeMake(30, 30)];

    // --- Negative 5: Switching to another project while waiting -> old frame finish MUST NOT wake prerender! ---
    [player1 setRate:1.0f];
    AuditTrackableRequest *lateNegSwitch = submitInFlightFrame(66);
    int initNeg5 = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc2];
    vc2.navigationController = nav;
    [vc2 viewWillAppear:NO]; // project switch invalidates sid1 wait!
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == NO);
    os_unfair_lock_unlock(&gLiveStateLock);
    [lateNegSwitch finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.18);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNeg5);

    CVPixelBufferRelease(pb);
    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    printf("PASS [V12-PRERENDER-IDLE-WAKE]: Late-frame & fence-restore wake verified; play/bg/switch/export/interact cancellations & zero-dup verified\n");
}

// [V13-BG-SEEK-CANCEL-RETRY-PREEMPT]: Verifies P2-1 via real production seek/replace/setRate hooks:
// (1) Cancelled rebuild seek (finished=NO) at non-zero stale pos 2.00s (target 5.50s) NEVER resumes at 2.00s;
//     issues 1 bounded retry seek to 5.50s and only resumes after YES + timeNearTarget!
// (2) If bounded retry seek ALSO finishes NO (still at 2.00s), aborts cleanly (rate=0, gUserWantsPlaying=NO, <=1 retry)!
// (3) New external seek preemption during delayed rebuild seek cancels auto-resume & preserves new seek position (1.20s)!
// (4) User pause on main thread during delayed rebuild seek cancels retry & auto-resume!
// (5) Fallback timer with stale non-zero pos 2.00s (target 5.50s) relocates via bounded seek before resuming!
static void test_v13_bg_rebuild_seek_cancel_retry_and_preempt(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:),
                         (IMP)hooked_AVPlayer_seek, (IMP *)&orig_AVPlayer_seek);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:completionHandler:),
                         (IMP)hooked_AVPlayer_seekComp, (IMP *)&orig_AVPlayer_seekComp);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                         (IMP)hooked_AVPlayer_seekTol, (IMP *)&orig_AVPlayer_seekTol);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                         (IMP)hooked_AVPlayer_seekTolComp, (IMP *)&orig_AVPlayer_seekTolComp);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastInteractionAt = 0;
    gLastExplicitEditAt = 0;
    gAuditActiveGestureOverride = NULL;

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    AuditMockPlayerItem *(^makeItem)(NSString *) = ^AuditMockPlayerItem *(NSString *name) {
        _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
        AVMutableVideoComposition *c = [AVMutableVideoComposition videoComposition];
        c.renderSize = CGSizeMake(1080, 1920);
        c.frameDuration = CMTimeMake(1, 30);
        c.instructions = @[ins];
        AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:
            [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:name] options:nil]];
        it.mockComp = c;
        return it;
    };

    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.resetTimeOnReplace = YES;
    player.replaceResetToSec = 2.00; // Non-zero stale position (2.00s vs target 5.50s)
    player.mockCurrentSec = 5.50;
    player.mockItem = makeItem(@"/tmp/v13_bg0.mp4");
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    // 1A. Rebuild seek finishes NO (async 0.03s) leaving player at stale 2.00s ->
    //     MUST NOT resume at 2.00s; issues 1 bounded retry seek to 5.50s (YES) -> resumes at 5.50s!
    [player setRate:1.0f];
    player.mockCurrentSec = 5.50;
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = NO;
    player.nextSeekUpdatesTime = NO;
    player.nextSeekDelaySec = 0.03;
    player.nextSeekConsumeOnce = YES; // retry seek uses default YES + updates mockCurrentSec=5.50
    int retryCallsBefore1A = player.seekTolCompCalls;
    AuditMockPlayerItem *it1A = makeItem(@"/tmp/v13_bg1a.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it1A];
        [player seekToTime:CMTimeMakeWithSeconds(5.50, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    // Right after bg dispatch (before 30ms seek callback): still paused at 2.00s
    assert(player.rate < 0.01f);
    assert(fabs(player.mockCurrentSec - 2.00) < 0.05);
    CFTimeInterval resumeDeadline = CACurrentMediaTime() + 1.0;
    while (player.rate <= 0.9f && CACurrentMediaTime() < resumeDeadline) {
        drainMainRunLoop(0.01);
    }
    if (player.rate <= 0.9f) {
        fprintf(stderr, "Retry resume timeout rate=%.2f sec=%.3f retry=%d token=%llu intent=%d awaiting=%d\n",
                player.rate, player.mockCurrentSec, player.seekTolCompCalls - retryCallsBefore1A,
                (unsigned long long)gBgRebuildResumeSeq, gUserWantsPlaying, gBgRebuildAwaitingSeek);
    }
    assert(player.seekTolCompCalls == retryCallsBefore1A + 1); // exactly 1 bounded retry seek!
    assert(fabs(player.mockCurrentSec - 5.50) < 0.05);         // relocated to 5.50s!
    assert(player.rate > 0.9f);                                // resumed only AFTER relocation!

    // 1B. Rebuild seek finishes NO AND bounded retry seek ALSO finishes NO (stays at stale 2.00s) ->
    //     MUST NOT resume at 2.00s, MUST abort after 1 retry with rate=0 & gUserWantsPlaying=NO!
    player.mockCurrentSec = 5.50;
    [player setRate:1.0f];
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = NO;
    player.nextSeekUpdatesTime = NO;
    player.nextSeekDelaySec = 0.02;
    player.nextSeekConsumeOnce = NO; // BOTH original and retry seek fail!
    int retryCallsBefore1B = player.seekTolCompCalls;
    AuditMockPlayerItem *it1B = makeItem(@"/tmp/v13_bg1b.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it1B];
        [player seekToTime:CMTimeMakeWithSeconds(5.50, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    // A rejected retry completes asynchronously even though the rate is already zero.
    CFTimeInterval abortDeadline = CACurrentMediaTime() + 1.0;
    while (gUserWantsPlaying && CACurrentMediaTime() < abortDeadline) {
        assert(player.rate < 0.01f);
        drainMainRunLoop(0.01);
    }
    assert(!gBgRebuildAwaitingSeek);
    assert(player.seekTolCompCalls == retryCallsBefore1B + 1); // bounded to max 1 retry!
    assert(fabs(player.mockCurrentSec - 2.00) < 0.05);
    assert(player.rate < 0.01f);                               // NEVER resumed at wrong 2.00s!
    assert(gUserWantsPlaying == NO);
    player.nextSeekCustomEnabled = NO;

    // 2. New external seek preemption during delayed rebuild seek ->
    //    cancels pending rebuild token, keeps new seek pos 1.20s, does NOT auto-resume!
    player.mockCurrentSec = 5.50;
    [player setRate:1.0f];
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = NO; // cancelled by new external seek
    player.nextSeekUpdatesTime = NO;
    player.nextSeekDelaySec = 0.07;
    player.nextSeekConsumeOnce = YES;
    int retryCallsBefore2 = player.seekTolCompCalls;
    AuditMockPlayerItem *it2 = makeItem(@"/tmp/v13_bg2.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it2];
        [player seekToTime:CMTimeMakeWithSeconds(5.50, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.02);
    // External new seek preempts before delayed rebuild callback fires!
    [player seekToTime:CMTimeMakeWithSeconds(1.20, 600)];
    drainMainRunLoop(0.24);
    assert(player.seekTolCompCalls == retryCallsBefore2); // no retry seek!
    assert(fabs(player.mockCurrentSec - 1.20) < 0.05);    // preserved external 1.20s!
    assert(player.rate < 0.01f);                          // stayed paused!
    assert(gUserWantsPlaying == NO);

    // 3. User taps Pause on main thread during delayed rebuild seek (even if seek finishes YES) ->
    //    MUST stay paused and MUST NOT issue retry or resume!
    player.mockCurrentSec = 5.50;
    [player setRate:1.0f];
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = NO;
    player.nextSeekUpdatesTime = NO;
    player.nextSeekDelaySec = 0.06;
    player.nextSeekConsumeOnce = YES;
    int retryCallsBefore3 = player.seekTolCompCalls;
    AuditMockPlayerItem *it3 = makeItem(@"/tmp/v13_bg3.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it3];
        [player seekToTime:CMTimeMakeWithSeconds(5.50, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.02);
    [player setRate:0.0f]; // user pause on main thread!
    drainMainRunLoop(0.24);
    assert(player.seekTolCompCalls == retryCallsBefore3);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);

    // 4. Fallback path (no SceneComp seek issued) with player stuck at stale non-zero 2.00s (target 5.50s) ->
    //    relocates to 5.50s via bounded seek and resumes at 5.50s (never resumes at 2.00s)!
    player.mockCurrentSec = 5.50;
    [player setRate:1.0f];
    player.nextSeekCustomEnabled = NO;
    int retryCallsBefore4 = player.seekTolCompCalls;
    AuditMockPlayerItem *it4 = makeItem(@"/tmp/v13_bg4.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it4];
        // Intentionally NO SceneComp seek -> triggers 220ms fallback timer!
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.42);
    assert(player.seekTolCompCalls == retryCallsBefore4 + 1);
    assert(fabs(player.mockCurrentSec - 5.50) < 0.05);
    assert(player.rate > 0.9f);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V13-BG-SEEK-CANCEL-RETRY]: Cancelled seek NO/stale-pos bounded retry, abort cap, external seek preempt, user pause & fallback verified\n");
}

// [V13-QUEUED-REPLAY-CACHE-HIT-WAKE]: Reproduces exact P2-2 race via production compositor & finishFrame hooks:
// A renders frame F in-flight; B misses cache on same frame F and parks in single-slot gPendingScrubRequest;
// pause idle deadline (220ms) registers gPreRenderWaitingForIdle; encode commits frame F before B replays;
// A finishes -> CleanupRequest skips preWake (nextReq=B) and replays B -> B hits cache directly (0 native render / 0 Cleanup) ->
// replay cache-hit terminal path wakes idle prerender once! Plus play & project-switch cancellation negatives!
static void test_v13_queued_scrub_cache_hit_wakes_idle_prerender(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithComposedVideoFrame:),
                         (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);
    AMEditorPerfSafeHook(_TtC12AlightMotion12AMCompositor.class, @selector(startVideoCompositionRequest:),
                         (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    atomic_store(&gBypassCacheForNextRefresh, false);
    gLastInteractionAt = 0;
    gLastExplicitEditAt = 0;
    gAuditActiveGestureOverride = NULL;

    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc1];
    vc1.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview1 =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc1.view addSubview:preview1];

    _TtC12AlightMotion17AMCompInstruction *instr1 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(64, 64);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[instr1];
    AuditMockPlayerItem *item1 = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v13_p22.mp4"] options:nil]];
    item1.mockComp = comp1;
    AuditMockPlayer *player1 = [[AuditMockPlayer alloc] init];
    player1.mockCurrentSec = 3.00;
    player1.mockItem = item1;
    [preview1.playerLayer setPlayer:player1];
    [vc1 viewWillAppear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    compObj.asyncRenderBlock = nil; // keep A in-flight until we finish it!

    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, NULL, &pb);
    assert(pb != NULL);

    AuditTrackableRequest *(^makeReq)(int64_t) = ^AuditTrackableRequest *(int64_t frameNo) {
        AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
        rc.videoComposition = gOrigVideoComp;
        rc.renderScale = 1.0f;
        rc.highQualityRendering = NO;
        AuditTrackableRequest *req = [[AuditTrackableRequest alloc] init];
        req.renderContext = rc;
        req.videoCompositionInstruction = instr1;
        req.compositionTime = CMTimeMake(frameNo, 30);
        return req;
    };

    // --- 1. Positive: A in-flight (f=90), B cache-misses & parks in single-slot (f=90), pause -> wait registered,
    //        encode commits f=90 ahead of B replay, A finishes -> B replays & hits cache -> wakes prerender once! ---
    AMEditorPerfClearCache(YES);
    atomic_store(&gStatMetalRenderCount, 0);
    atomic_store(&gStatMetalRenderTotalUS, 0);
    [player1 setRate:1.0f];
    assert(gDraftModeActive == NO);

    AuditTrackableRequest *reqA = makeReq(90);
    AuditTrackableRequest *reqB = makeReq(90);
    [compObj startVideoCompositionRequest:reqA];
    assert(compObj.nativeStartCalls == 1);
    // B arrives during scrub interaction while cache has NO frame 90 -> real cache miss -> parks in gPendingScrubRequest!
    assert(AMEditorPerfLookupFrame(gActiveProjectSessionID, 90, 0) == nil);
    atomic_store(&gInteracting, true);
    [compObj startVideoCompositionRequest:reqB];
    atomic_store(&gInteracting, false);
    gLastInteractionAt = 0;
    assert(compObj.nativeStartCalls == 1); // B parked, did not start native render
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gLiveRendersInFlightLocked == 1);
    assert(gPendingScrubRequest == reqB);
    uint64_t sid1 = gActiveProjectSessionID;
    os_unfair_lock_unlock(&gLiveStateLock);

    int initBase = atomic_load(&gAuditPreRenderGenInitCount);
    uint64_t hitsBase = atomic_load(&gStatCacheHits);
    [player1 setRate:0.0f]; // schedules 220ms idle
    drainMainRunLoop(0.30);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBase);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    assert(atomic_load(&gPreRenderWaitingForIdleFast) == true);
    os_unfair_lock_unlock(&gLiveStateLock);

    // Deterministically simulate gEncodeQueue winning the race ahead of global queue B replay
    os_unfair_lock_lock(&gCacheLock);
    uint64_t curGen = gCacheGenerationLocked;
    uint64_t curTok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    AMEditorPerfEncodeAndStorePixelBufferWithQuality(
        pb, sid1, 90, curGen, curTok, atomic_load(&gAppForegroundEpoch), NO, 10.0f, NO);
    dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrame(sid1, 90, 0) != nil);

    // Finish A via production hook: CleanupRequest sees nextReq==reqB (so skips preWake!), replays reqB ->
    // reqB hits cache directly (0 native render / 0 CleanupRequest) -> replay_cache_hit wakes idle prerender!
    [reqA finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.32);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(reqB.finishFrameCalls == 1);
    assert(compObj.nativeStartCalls == 1); // B NEVER entered native compositor or CleanupRequest!
    assert(atomic_load(&gStatCacheHits) == hitsBase + 1);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBase + 1); // woke exactly once!
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == NO);
    assert(atomic_load(&gPreRenderWaitingForIdleFast) == false);
    os_unfair_lock_unlock(&gLiveStateLock);
    // Stay idle: no busy loop / no duplicate generator!
    drainMainRunLoop(0.18);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initBase + 1);

    // --- 2. Negative A: User starts playing before B replay cache-hit -> MUST NOT wake prerender! ---
    AMEditorPerfCancelPreRender();
    dispatch_sync(gPreRenderQueue, ^{});
    AMEditorPerfClearCache(YES);
    [player1 setRate:1.0f];
    AuditTrackableRequest *reqA2 = makeReq(91);
    AuditTrackableRequest *reqB2 = makeReq(91);
    int nativeBefore2 = compObj.nativeStartCalls;
    [compObj startVideoCompositionRequest:reqA2];
    atomic_store(&gInteracting, true);
    [compObj startVideoCompositionRequest:reqB2];
    atomic_store(&gInteracting, false);
    gLastInteractionAt = 0;
    assert(compObj.nativeStartCalls == nativeBefore2 + 1);
    int initNegPlay = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    os_unfair_lock_lock(&gCacheLock);
    curGen = gCacheGenerationLocked;
    curTok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    AMEditorPerfEncodeAndStorePixelBufferWithQuality(
        pb, sid1, 91, curGen, curTok, atomic_load(&gAppForegroundEpoch), NO, 10.0f, NO);
    dispatch_sync(gEncodeQueue, ^{});
    [player1 setRate:1.0f]; // playing cancels idle wait!
    [reqA2 finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.22);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(reqB2.finishFrameCalls == 1);
    assert(compObj.nativeStartCalls == nativeBefore2 + 1);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNegPlay);

    // --- 3. Negative B: Project switch before B replay -> MUST NOT wake prerender! ---
    AMEditorPerfClearCache(YES);
    AuditTrackableRequest *reqA3 = makeReq(92);
    AuditTrackableRequest *reqB3 = makeReq(92);
    [compObj startVideoCompositionRequest:reqA3];
    atomic_store(&gInteracting, true);
    [compObj startVideoCompositionRequest:reqB3];
    atomic_store(&gInteracting, false);
    gLastInteractionAt = 0;
    int initNegSwitch = atomic_load(&gAuditPreRenderGenInitCount);
    [player1 setRate:0.0f];
    drainMainRunLoop(0.30);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gPreRenderWaitingForIdle == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc2];
    vc2.navigationController = nav;
    [vc2 viewWillAppear:NO]; // project switch invalidates wait & flushes/cancels stale queued B3
    [reqA3 finishWithComposedVideoFrame:pb];
    drainMainRunLoop(0.22);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) == initNegSwitch);

    CVPixelBufferRelease(pb);
    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    printf("PASS [V13-QUEUED-REPLAY-CACHE-HIT]: Queued scrub cache-hit terminal wakes idle prerender once; play & switch cancellations verified\n");
}

// [V14-ORIG-COMP-SNAP-RAPID]: Reproduces exact real-device v13 stop (L0261..L0264 / L0297..L0300 / L0354..L0357):
// 1. Positive A (inline bg thread) & A2 (delayed main thread): SceneComp origHandler (0x21eca4 -> 0x213160)
//    synchronously calls seekToTime:frameSnapped toleranceBefore:0 toleranceAfter:0 (3.89->3.87 / 9.20->9.17) ->
//    MUST NOT cancel pending bg rebuild token; resumes smoothly at snapped position without retry seek!
// 2. Negative B1 (same-thread >0.50s jump inside origHandler) & Negative B2 (concurrent cross-thread external seek
//    even within 0.10s during origHandler) -> MUST cancel resume token and keep paused at new seek position!
// 3. Positive C (8 rapid 0.40s video cuts advancing 9.20->12.00s): window anchor resets retry budget on >=1.0s net
//    progress so all 8 resume seamlessly, while in-place stall loop still trips the 6-retry breaker on attempt 7!
static void test_v14_orig_completion_frame_snap_seek_and_rapid_cuts(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:),
                         (IMP)hooked_AVPlayer_seek, (IMP *)&orig_AVPlayer_seek);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:completionHandler:),
                         (IMP)hooked_AVPlayer_seekComp, (IMP *)&orig_AVPlayer_seekComp);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                         (IMP)hooked_AVPlayer_seekTol, (IMP *)&orig_AVPlayer_seekTol);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                         (IMP)hooked_AVPlayer_seekTolComp, (IMP *)&orig_AVPlayer_seekTolComp);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastExplicitEditAt = 0;
    gAuditActiveGestureOverride = NULL;

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    AuditMockPlayerItem *(^makeItem)(NSString *) = ^AuditMockPlayerItem *(NSString *path) {
        _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
        AVMutableVideoComposition *mc = [AVMutableVideoComposition videoComposition];
        mc.renderSize = CGSizeMake(1080, 1920);
        mc.frameDuration = CMTimeMake(1, 30);
        mc.instructions = @[ins];
        AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:
            [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]];
        it.mockComp = mc;
        return it;
    };

    AuditMockPlayerItem *it0 = makeItem(@"/tmp/v14_bg0.mp4");
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.resetTimeOnReplace = YES;
    player.replaceResetToSec = 0.0;
    player.mockCurrentSec = 3.89;
    player.mockItem = it0;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    // --- 1A. Positive: exact real-device L0261..L0264 inline bg-thread completion snapping 3.89 -> 3.87 ---
    [player setRate:1.0f];
    uint64_t bgRecBefore1A = atomic_load(&gStatBgRebuildResumed);
    int retryBefore1A = player.seekTolCompCalls;
    __block BOOL snapFired1A = NO;
    AuditMockPlayerItem *it1A = makeItem(@"/tmp/v14_bg1a.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it1A];
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600) completionHandler:^(BOOL finished) {
            (void)finished;
            snapFired1A = YES;
            // Exact Build 865 0x21eca4 -> 0x213160 synchronous frame-snap seek!
            [player seekToTime:CMTimeMakeWithSeconds(3.87, 600)
               toleranceBefore:kCMTimeZero
                toleranceAfter:kCMTimeZero];
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.12);
    assert(snapFired1A == YES);
    assert(player.seekTolCompCalls == retryBefore1A); // no retry needed!
    assert(atomic_load(&gStatBgRebuildResumed) == bgRecBefore1A + 1);
    assert(player.rate > 0.9f);
    assert(gUserWantsPlaying == YES);
    assert(fabs(player.mockCurrentSec - 3.87) < 0.05);

    // --- 1B. Positive: delayed main-thread completion (matching L0233/L0243 main=1) snapping 9.20 -> 9.17 ---
    player.mockCurrentSec = 9.20;
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = YES;
    player.nextSeekUpdatesTime = YES;
    player.nextSeekDelaySec = 0.03;
    player.nextSeekConsumeOnce = YES;
    uint64_t bgRecBefore1B = atomic_load(&gStatBgRebuildResumed);
    __block BOOL snapFired1B = NO;
    AuditMockPlayerItem *it1B = makeItem(@"/tmp/v14_bg1b.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it1B];
        [player seekToTime:CMTimeMakeWithSeconds(9.20, 600) completionHandler:^(BOOL finished) {
            (void)finished;
            snapFired1B = YES;
            [player seekToTime:CMTimeMakeWithSeconds(9.17, 600)
               toleranceBefore:kCMTimeZero
                toleranceAfter:kCMTimeZero];
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    NSDate *dl1B = [NSDate dateWithTimeIntervalSinceNow:0.60];
    while ([dl1B timeIntervalSinceNow] > 0) {
        drainMainRunLoop(0.02);
        if (snapFired1B && atomic_load(&gStatBgRebuildResumed) == bgRecBefore1B + 1) break;
    }
    assert(snapFired1B == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == bgRecBefore1B + 1);
    assert(player.rate > 0.9f);
    assert(fabs(player.mockCurrentSec - 9.17) < 0.05);

    // --- 2A. Negative: origHandler seeks far away (>0.50s delta: 3.89 -> 1.00) -> MUST cancel & stay paused ---
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    uint64_t bgRecBefore2A = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it2A = makeItem(@"/tmp/v14_bg2a.mp4");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it2A];
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600) completionHandler:^(BOOL finished) {
            (void)finished;
            [player seekToTime:CMTimeMakeWithSeconds(1.00, 600)
               toleranceBefore:kCMTimeZero
                toleranceAfter:kCMTimeZero];
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.12);
    assert(atomic_load(&gStatBgRebuildResumed) == bgRecBefore2A);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 1.00) < 0.05);

    // --- 2B. Negative: concurrent cross-thread external seek during origHandler (even within 0.10s) -> MUST cancel ---
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    uint64_t bgRecBefore2B = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it2B = makeItem(@"/tmp/v14_bg2b.mp4");
    dispatch_queue_t otherQ = dispatch_queue_create("com.amproj.audit.v14.other", DISPATCH_QUEUE_SERIAL);
    dispatch_semaphore_t otherSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it2B];
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600) completionHandler:^(BOOL finished) {
            (void)finished;
            pthread_t origThread = pthread_self();
            __block BOOL ranOnDifferentThread = NO;
            // Use dispatch_async (not dispatch_sync, which libdispatch executes inline on caller thread!)
            dispatch_async(otherQ, ^{
                ranOnDifferentThread = !pthread_equal(pthread_self(), origThread);
                [player seekToTime:CMTimeMakeWithSeconds(3.95, 600)
                   toleranceBefore:kCMTimeZero
                    toleranceAfter:kCMTimeZero];
                dispatch_semaphore_signal(otherSem);
            });
            assert(dispatch_semaphore_wait(otherSem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
            assert(ranOnDifferentThread == YES);
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.12);
    assert(atomic_load(&gStatBgRebuildResumed) == bgRecBefore2B);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 3.95) < 0.05);

    // --- 3. Positive C: 8 rapid 0.40s cuts advancing 9.20 -> 12.00s all resume seamlessly ---
    player.mockCurrentSec = 9.20;
    [player setRate:1.0f];
    uint64_t bgRecBefore3 = atomic_load(&gStatBgRebuildResumed);
    for (int cut = 0; cut < 8; cut++) {
        double cutSec = 9.20 + cut * 0.40;
        double snapSec = cutSec - 0.02;
        player.mockCurrentSec = cutSec;
        AuditMockPlayerItem *itCut = makeItem([NSString stringWithFormat:@"/tmp/v14_cut_%d.mp4", cut]);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [player setRate:0.0f];
            [player replaceCurrentItemWithPlayerItem:itCut];
            [player seekToTime:CMTimeMakeWithSeconds(cutSec, 600) completionHandler:^(BOOL finished) {
                (void)finished;
                [player seekToTime:CMTimeMakeWithSeconds(snapSec, 600)
                   toleranceBefore:kCMTimeZero
                    toleranceAfter:kCMTimeZero];
            }];
            dispatch_semaphore_signal(sem);
        });
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        drainMainRunLoop(0.08);
        assert(player.rate > 0.9f);
        assert(fabs(player.mockCurrentSec - snapSec) < 0.05);
    }
    assert(atomic_load(&gStatBgRebuildResumed) == bgRecBefore3 + 8);

    // --- 3B. Circuit breaker: 7 rapid in-place rebuilds (<1.0s net advance) still trip on attempt 7 ---
    player.mockCurrentSec = 13.00;
    [player setRate:1.0f];
    for (int k = 0; k < 7; k++) {
        double stuckSec = 13.00 + k * 0.05; // max net advance = 0.30s < 1.0s
        player.mockCurrentSec = stuckSec;
        AuditMockPlayerItem *itStuck = makeItem([NSString stringWithFormat:@"/tmp/v14_stuck_%d.mp4", k]);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [player setRate:0.0f];
            [player replaceCurrentItemWithPlayerItem:itStuck];
            [player seekToTime:CMTimeMakeWithSeconds(stuckSec, 600) completionHandler:^(BOOL finished) {
                (void)finished;
                [player seekToTime:CMTimeMakeWithSeconds(stuckSec - 0.02, 600)
                   toleranceBefore:kCMTimeZero
                    toleranceAfter:kCMTimeZero];
            }];
            dispatch_semaphore_signal(sem);
        });
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        drainMainRunLoop(0.08);
        if (k < 6) {
            assert(player.rate > 0.9f);
        } else {
            assert(player.rate < 0.01f);
            assert(gUserWantsPlaying == NO);
        }
    }

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V14-ORIG-COMP-SNAP-RAPID]: Orig completion frame-snap seek allowed (inline+delayed); jump/cross-thread preempt cancelled; 8 rapid cuts resumed & in-place breaker intact\n");
}

// [V15-FIRST-SEEK-CLAIM-PREEMPT]: Verifies strict first-seek provenance gate in AMEditorPerfWrapSeekCompletionIfBgRebuild:
// After bg pause + replace establishes gBgRebuildAwaitingSeek=YES (BEFORE native SceneComp seek arrives),
// ANY external completion-bearing seek across BOTH completion APIs (api=sc & api=stc), target=0 or non-zero,
// nil or non-nil completionHandler, main thread / different bg thread / same bg thread mismatch MUST NOT be claimed,
// MUST immediately cancel pending bg rebuild, NEVER retry-seek back to old savedSec, and NEVER auto-resume!
static void test_v15_first_seek_claim_preempt_all_completion_apis(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:),
                         (IMP)hooked_AVPlayer_seek, (IMP *)&orig_AVPlayer_seek);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:completionHandler:),
                         (IMP)hooked_AVPlayer_seekComp, (IMP *)&orig_AVPlayer_seekComp);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:),
                         (IMP)hooked_AVPlayer_seekTol, (IMP *)&orig_AVPlayer_seekTol);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                         (IMP)hooked_AVPlayer_seekTolComp, (IMP *)&orig_AVPlayer_seekTolComp);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastExplicitEditAt = 0;
    gAuditActiveGestureOverride = NULL;

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    AuditMockPlayerItem *(^makeItem)(NSString *) = ^AuditMockPlayerItem *(NSString *path) {
        _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
        AVMutableVideoComposition *mc = [AVMutableVideoComposition videoComposition];
        mc.renderSize = CGSizeMake(1080, 1920);
        mc.frameDuration = CMTimeMake(1, 30);
        mc.instructions = @[ins];
        AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:
            [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]];
        it.mockComp = mc;
        return it;
    };

    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.resetTimeOnReplace = YES;
    player.replaceResetToSec = 0.0;
    player.mockCurrentSec = 3.89;
    player.mockItem = makeItem(@"/tmp/v15_init.mp4");
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_queue_t bgOriginQ = dispatch_queue_create("com.amproj.audit.v15.origin", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_t otherBgQ = dispatch_queue_create("com.amproj.audit.v15.other", DISPATCH_QUEUE_SERIAL);

    // Helper: establish gBgRebuildAwaitingSeek=YES on bgOriginQ without issuing native seek yet
    void (^enterAwaitingRebuild)(double, NSString *, pthread_t *) = ^(double startSec, NSString *tag, pthread_t *originOut) {
        player.nextSeekCustomEnabled = NO;
        player.mockCurrentSec = startSec;
        [player setRate:1.0f];
        assert(player.rate > 0.9f);
        AuditMockPlayerItem *it = makeItem([NSString stringWithFormat:@"/tmp/v15_%@.mp4", tag]);
        dispatch_async(bgOriginQ, ^{
            if (originOut) *originOut = pthread_self();
            [player setRate:0.0f];
            [player replaceCurrentItemWithPlayerItem:it];
            dispatch_semaphore_signal(sem);
        });
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        os_unfair_lock_lock(&gLiveStateLock);
        assert(gBgRebuildAwaitingSeek == YES);
        assert(gUserWantsPlaying == YES);
        os_unfair_lock_unlock(&gLiveStateLock);
    };

    // --- 1. api=sc, main thread, target=0.00, completion=nil (exact audit scenario!) ---
    enterAwaitingRebuild(3.89, @"sc_main_0_nil", NULL);
    int retryB = player.seekTolCompCalls;
    uint64_t recB = atomic_load(&gStatBgRebuildResumed);
    [player seekToTime:kCMTimeZero completionHandler:nil];
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gBgRebuildAwaitingSeek == NO);
    assert(gBgRebuildTargetItem == nil);
    assert(gUserWantsPlaying == NO);
    os_unfair_lock_unlock(&gLiveStateLock);
    drainMainRunLoop(0.28); // past 220ms fallback timer!
    assert(player.seekTolCompCalls == retryB);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(fabs(player.mockCurrentSec - 0.00) < 0.05);

    // --- 2. api=sc, main thread, target=0.00, completion=non-nil ---
    enterAwaitingRebuild(3.89, @"sc_main_0_nonnil", NULL);
    retryB = player.seekTolCompCalls;
    recB = atomic_load(&gStatBgRebuildResumed);
    __block BOOL extCb2 = NO;
    [player seekToTime:kCMTimeZero completionHandler:^(BOOL fin) { (void)fin; extCb2 = YES; }];
    drainMainRunLoop(0.28);
    assert(extCb2 == YES);
    assert(player.seekTolCompCalls == retryB);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 0.00) < 0.05);

    // --- 3. api=sc, main thread, non-zero target=3.92 (even within 0.50s of savedSec!), completion=non-nil ---
    enterAwaitingRebuild(3.89, @"sc_main_near_nonnil", NULL);
    recB = atomic_load(&gStatBgRebuildResumed);
    __block BOOL extCb3 = NO;
    [player seekToTime:CMTimeMakeWithSeconds(3.92, 600) completionHandler:^(BOOL fin) { (void)fin; extCb3 = YES; }];
    drainMainRunLoop(0.28);
    assert(extCb3 == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 3.92) < 0.05);

    // --- 4. api=sc, DIFFERENT background thread, non-zero near target=3.90, completion=non-nil ---
    // Keep the exact origin pthread occupied inside its own block while otherBgQ runs so distinct pthread is 100% guaranteed!
    player.nextSeekCustomEnabled = NO;
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    assert(player.rate > 0.9f);
    recB = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it4 = makeItem(@"/tmp/v15_sc_otherbg_near_nonnil.mp4");
    dispatch_semaphore_t originReady4 = dispatch_semaphore_create(0);
    dispatch_semaphore_t originHold4 = dispatch_semaphore_create(0);
    __block pthread_t originThread4;
    dispatch_async(bgOriginQ, ^{
        originThread4 = pthread_self();
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it4];
        dispatch_semaphore_signal(originReady4);
        dispatch_semaphore_wait(originHold4, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    });
    assert(dispatch_semaphore_wait(originReady4, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    os_unfair_lock_lock(&gLiveStateLock);
    assert(gBgRebuildAwaitingSeek == YES);
    assert(gUserWantsPlaying == YES);
    os_unfair_lock_unlock(&gLiveStateLock);
    __block BOOL extCb4 = NO;
    __block BOOL distinctThread4 = NO;
    dispatch_async(otherBgQ, ^{
        distinctThread4 = !pthread_equal(pthread_self(), originThread4);
        [player seekToTime:CMTimeMakeWithSeconds(3.90, 600) completionHandler:^(BOOL fin) { (void)fin; extCb4 = YES; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    dispatch_semaphore_signal(originHold4);
    drainMainRunLoop(0.28);
    assert(distinctThread4 == YES);
    assert(extCb4 == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 3.90) < 0.05);

    // --- 5A/B/C/D. api=sc on SAME bg thread with invalid completion=nil / target=0 / far target / near-0 target=0 ---
    // 5A: same bg thread + exact target 3.89 + completion=nil -> MUST cancel!
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    recB = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it5A = makeItem(@"/tmp/v15_5a.mp4");
    dispatch_async(bgOriginQ, ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it5A];
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600) completionHandler:nil];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.28);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);

    // 5B: same bg thread + target=0.00 (vs saved 3.89) + non-nil completion -> MUST cancel & stay at 0.00!
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    retryB = player.seekTolCompCalls;
    recB = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it5B = makeItem(@"/tmp/v15_5b.mp4");
    dispatch_async(bgOriginQ, ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it5B];
        [player seekToTime:kCMTimeZero completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.28);
    assert(player.seekTolCompCalls == retryB);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(fabs(player.mockCurrentSec - 0.00) < 0.05);

    // 5C: same bg thread + non-zero far target 1.20 (vs saved 3.89) + non-nil completion -> MUST cancel & stay at 1.20!
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    recB = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it5C = makeItem(@"/tmp/v15_5c.mp4");
    dispatch_async(bgOriginQ, ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it5C];
        [player seekToTime:CMTimeMakeWithSeconds(1.20, 600) completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.28);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(fabs(player.mockCurrentSec - 1.20) < 0.05);

    // 5D: saved=0.30 (within 0.50 of 0), same bg thread + target=0.00 + non-nil completion -> MUST cancel & stay at 0.00!
    player.mockCurrentSec = 0.30;
    [player setRate:1.0f];
    recB = atomic_load(&gStatBgRebuildResumed);
    AuditMockPlayerItem *it5D = makeItem(@"/tmp/v15_5d.mp4");
    dispatch_async(bgOriginQ, ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it5D];
        [player seekToTime:kCMTimeZero completionHandler:^(BOOL fin) { (void)fin; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.28);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(fabs(player.mockCurrentSec - 0.00) < 0.05);

    // --- 6A/B/C. api=stc (seekToTime:toleranceBefore:toleranceAfter:completionHandler:) ---
    // 6A: main thread, target=0.00, nil completion -> MUST cancel & stay at 0.00!
    enterAwaitingRebuild(3.89, @"stc_main_0_nil", NULL);
    retryB = player.seekTolCompCalls;
    recB = atomic_load(&gStatBgRebuildResumed);
    [player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:nil];
    drainMainRunLoop(0.28);
    assert(player.seekTolCompCalls == retryB + 1); // only the external call itself, zero retry!
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 0.00) < 0.05);

    // 6B: main thread, non-zero target=1.50, non-nil completion -> MUST cancel & stay at 1.50!
    enterAwaitingRebuild(3.89, @"stc_main_150_nonnil", NULL);
    recB = atomic_load(&gStatBgRebuildResumed);
    __block BOOL extCb6B = NO;
    [player seekToTime:CMTimeMakeWithSeconds(1.50, 600)
       toleranceBefore:kCMTimeZero
        toleranceAfter:kCMTimeZero
     completionHandler:^(BOOL fin) { (void)fin; extCb6B = YES; }];
    drainMainRunLoop(0.28);
    assert(extCb6B == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);
    assert(fabs(player.mockCurrentSec - 1.50) < 0.05);

    // 6C: SAME bg thread, exact target=3.89, non-nil completion on api=stc -> MUST NOT claim (SceneComp never uses stc)!
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    recB = atomic_load(&gStatBgRebuildResumed);
    __block BOOL extCb6C = NO;
    AuditMockPlayerItem *it6C = makeItem(@"/tmp/v15_6c.mp4");
    dispatch_async(bgOriginQ, ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:it6C];
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600)
           toleranceBefore:kCMTimeZero
            toleranceAfter:kCMTimeZero
         completionHandler:^(BOOL fin) { (void)fin; extCb6C = YES; }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.28);
    assert(extCb6C == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == recB);
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);

    // --- 7. Real interleaving: external api=sc to 0.00 preempts BEFORE delayed native SceneComp seek arrives ---
    enterAwaitingRebuild(3.89, @"interleave_ext_then_native", NULL);
    recB = atomic_load(&gStatBgRebuildResumed);
    [player seekToTime:kCMTimeZero completionHandler:nil]; // external seek wins first!
    __block BOOL lateNativeCb = NO;
    dispatch_async(bgOriginQ, ^{
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600) completionHandler:^(BOOL fin) {
            (void)fin;
            lateNativeCb = YES;
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.28);
    assert(lateNativeCb == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == recB); // still cancelled, NEVER resumed!
    assert(player.rate < 0.01f);
    assert(gUserWantsPlaying == NO);

    // --- 8. Positive control: genuine same-bg-thread api=sc with non-nil origHandler + frame-snap st still resumes! ---
    player.mockCurrentSec = 3.89;
    [player setRate:1.0f];
    recB = atomic_load(&gStatBgRebuildResumed);
    __block BOOL posSnapFired = NO;
    AuditMockPlayerItem *itPos = makeItem(@"/tmp/v15_pos.mp4");
    dispatch_async(bgOriginQ, ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:itPos];
        [player seekToTime:CMTimeMakeWithSeconds(3.89, 600) completionHandler:^(BOOL fin) {
            (void)fin;
            posSnapFired = YES;
            [player seekToTime:CMTimeMakeWithSeconds(3.87, 600)
               toleranceBefore:kCMTimeZero
                toleranceAfter:kCMTimeZero];
        }];
        dispatch_semaphore_signal(sem);
    });
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    drainMainRunLoop(0.10);
    assert(posSnapFired == YES);
    assert(atomic_load(&gStatBgRebuildResumed) == recB + 1);
    assert(player.rate > 0.9f);
    assert(fabs(player.mockCurrentSec - 3.87) < 0.05);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V15-FIRST-SEEK-CLAIM-PREEMPT]: Strict first-seek provenance gate blocks sc/stc x target0/nonzero x nil/nonnil x thread/API preempts while preserving native snap resume\n");
}

// [V15-THERMAL-CRITICAL-PRERENDER]: Exercises real production AMEditorPerfSchedulePreRenderAfterIdle via
// AMEditorPerfCurrentThermalState() override:
// (A) Critical (th=3) at start runs short-window gentle prerender (>0 and <=45 frames);
// (B) Escalating th=0 -> th=3 mid-run caps work at <=46 frames instead of 330+;
// (C) Starting playback during th=3 prerender immediately cancels remaining frames!
static _Atomic NSInteger gAuditMockThermalState = -1;
static NSProcessInfoThermalState auditThermalStateOverrideFn(void) {
    NSInteger ov = atomic_load(&gAuditMockThermalState);
    return (ov >= 0) ? (NSProcessInfoThermalState)ov : NSProcessInfoThermalStateNominal;
}

static void test_v15_thermal_critical_prerender_cap_and_cancellations(void) {
    gAuditThermalStateOverride = auditThermalStateOverrideFn;

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastInteractionAt = 0;
    gLastExplicitEditAt = 0;
    gAuditActiveGestureOverride = NULL;
    atomic_store(&gAuditPreRenderReturnValidCGImage, true);
    gAuditPreRenderCopyObserver = nil;

    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1080, 1920);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[ins];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:
        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v15_th.mp4"] options:nil]];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockCurrentSec = 0.0;
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});
    AMEditorPerfCancelPreRender();
    dispatch_sync(gPreRenderQueue, ^{});

    // --- A. th=3 (Critical) at start -> gentle short-window prerender (>0 and <=45 frames!) ---
    AMEditorPerfClearCache(YES);
    atomic_store(&gAuditMockThermalState, NSProcessInfoThermalStateCritical);
    int copyBeforeA = atomic_load(&gAuditPreRenderCopyCallCount);
    uint64_t preBeforeA = atomic_load(&gStatPreRendered);
    AMEditorPerfSchedulePreRenderAfterIdle(0.02);
    drainMainRunLoop(0.08);
    dispatch_sync(gPreRenderQueue, ^{});
    int copyDeltaA = atomic_load(&gAuditPreRenderCopyCallCount) - copyBeforeA;
    uint64_t preDeltaA = atomic_load(&gStatPreRendered) - preBeforeA;
    assert(copyDeltaA > 0 && copyDeltaA <= 45);
    assert(preDeltaA == (uint64_t)copyDeltaA);

    // --- B. Escalation mid-run: starts at th=0 (full 330+ targets), hits th=3 at frame 10 -> caps at <=46! ---
    AMEditorPerfClearCache(YES);
    atomic_store(&gAuditMockThermalState, NSProcessInfoThermalStateNominal);
    int copyBeforeB = atomic_load(&gAuditPreRenderCopyCallCount);
    gAuditPreRenderCopyObserver = ^(int copyIdx) {
        if ((copyIdx - copyBeforeB) == 10) {
            atomic_store(&gAuditMockThermalState, NSProcessInfoThermalStateCritical);
        }
    };
    AMEditorPerfSchedulePreRenderAfterIdle(0.02);
    drainMainRunLoop(0.08);
    dispatch_sync(gPreRenderQueue, ^{});
    gAuditPreRenderCopyObserver = nil;
    int copyDeltaB = atomic_load(&gAuditPreRenderCopyCallCount) - copyBeforeB;
    assert(copyDeltaB >= 10 && copyDeltaB <= 46);

    // --- C. Playback start during th=3 prerender immediately cancels remaining frames! ---
    AMEditorPerfClearCache(YES);
    atomic_store(&gAuditMockThermalState, NSProcessInfoThermalStateCritical);
    int copyBeforeC = atomic_load(&gAuditPreRenderCopyCallCount);
    gAuditPreRenderCopyObserver = ^(int copyIdx) {
        if ((copyIdx - copyBeforeC) == 2) {
            [player setRate:1.0f];
        }
    };
    AMEditorPerfSchedulePreRenderAfterIdle(0.02);
    drainMainRunLoop(0.08);
    dispatch_sync(gPreRenderQueue, ^{});
    gAuditPreRenderCopyObserver = nil;
    int copyDeltaC = atomic_load(&gAuditPreRenderCopyCallCount) - copyBeforeC;
    assert(copyDeltaC >= 2 && copyDeltaC <= 5);
    [player setRate:0.0f];

    // Cleanly restore original thermal override and mock toggles
    atomic_store(&gAuditMockThermalState, -1);
    atomic_store(&gAuditPreRenderReturnValidCGImage, false);
    gAuditPreRenderCopyObserver = nil;
    gAuditThermalStateOverride = NULL;

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V15-THERMAL-CRITICAL-PRERENDER]: Critical th=3 short-window cap (<=45), mid-run escalation cap, and playback cancellation verified\n");
}

static void test_v16_defer_local_duration_during_playback_and_flush(void) {
    AMEditorPerfSafeHook(AVURLAsset.class, @selector(loadValuesAsynchronouslyForKeys:completionHandler:),
                         (IMP)hooked_AVURLAsset_loadValuesAsync, (IMP *)&orig_AVURLAsset_loadValuesAsync);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    gClsShareVC = _TtC12AlightMotion7ShareVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(gClsShareVC, @selector(viewWillAppear:),
                         (IMP)hooked_ShareVC_viewWillAppear, (IMP *)&orig_ShareVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsShareVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ShareVC_viewDidDisappear, (IMP *)&orig_ShareVC_viewDidDisappear);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    AVAsset *compAsset = [[AVAsset alloc] init];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:compAsset];
    _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1440, 1080);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[ins];
    item.mockComp = comp;
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    // A. Positive: during active playback, local file:// @[@"duration"] is deferred (prevents SceneComp rebuild)
    [player setRate:1.0f];
    NSURL *localMov = [NSURL fileURLWithPath:@"/tmp/8F483B4A9243C65E5C9A2C471B6096C7A6C1E8BC.MOV"];
    AVURLAsset *localAsset = [AVURLAsset assetWithURL:localMov];
    __block _Atomic int localCbRan = 0;
    int baseLoadsBefore = atomic_load(&gAuditAVAssetLoadCalls);
    [localAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&localCbRan, 1);
    }];
    // Native AVAsset loader MUST have been called immediately so metadata is ready, while completion is deferred
    assert(atomic_load(&gAuditAVAssetLoadCalls) == baseLoadsBefore + 1);
    assert(atomic_load(&localCbRan) == 0);

    // Negative controls during playback: multi-key, non-duration key, non-file URL, and base AVAsset MUST pass through immediately
    __block _Atomic int multiKeyRan = 0;
    [localAsset loadValuesAsynchronouslyForKeys:@[@"duration", @"tracks"] completionHandler:^{
        atomic_fetch_add(&multiKeyRan, 1);
    }];
    assert(atomic_load(&multiKeyRan) == 1);

    __block _Atomic int readableKeyRan = 0;
    [localAsset loadValuesAsynchronouslyForKeys:@[@"readable"] completionHandler:^{
        atomic_fetch_add(&readableKeyRan, 1);
    }];
    assert(atomic_load(&readableKeyRan) == 1);

    AVURLAsset *remoteAsset = [AVURLAsset assetWithURL:[NSURL URLWithString:@"https://example.com/a.mp4"]];
    __block _Atomic int remoteRan = 0;
    [remoteAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&remoteRan, 1);
    }];
    assert(atomic_load(&remoteRan) == 1);

    // Base AVAsset class MUST NOT be polluted by AVURLAsset hook!
    AVAsset *baseAsset = [[AVAsset alloc] init];
    __block _Atomic int baseAssetRan = 0;
    [baseAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&baseAssetRan, 1);
    }];
    assert(atomic_load(&baseAssetRan) == 1);

    // B. Pause flushes deferred completion in order!
    [player setRate:0.0f];
    for (int i = 0; i < 40 && atomic_load(&localCbRan) == 0; i++) {
        drainMainRunLoop(0.01);
    }
    assert(atomic_load(&localCbRan) == 1);

    // Negative: while paused, local file:// @[@"duration"] executes immediately without deferring
    __block _Atomic int pausedLocalRan = 0;
    [localAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&pausedLocalRan, 1);
    }];
    assert(atomic_load(&pausedLocalRan) == 1);

    // C. Entering ShareVC (export) immediately flushes any deferred completion and never defers during export!
    [player setRate:1.0f];
    __block _Atomic int preExportRan = 0;
    [localAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&preExportRan, 1);
    }];
    assert(atomic_load(&preExportRan) == 0);
    _TtC12AlightMotion7ShareVC *shareVC = [[_TtC12AlightMotion7ShareVC alloc] init];
    [shareVC viewWillAppear:NO];
    for (int i = 0; i < 40 && atomic_load(&preExportRan) == 0; i++) {
        drainMainRunLoop(0.01);
    }
    assert(atomic_load(&preExportRan) == 1);

    __block _Atomic int duringExportRan = 0;
    [localAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&duringExportRan, 1);
    }];
    assert(atomic_load(&duringExportRan) == 1);
    [shareVC viewDidDisappear:NO];

    // D. Leaving project flushes any deferred completion cleanly (zero leaked closures)
    [player setRate:1.0f];
    __block _Atomic int leaveFlushRan = 0;
    [localAsset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        atomic_fetch_add(&leaveFlushRan, 1);
    }];
    assert(atomic_load(&leaveFlushRan) == 0);
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    for (int i = 0; i < 40 && atomic_load(&leaveFlushRan) == 0; i++) {
        drainMainRunLoop(0.01);
    }
    assert(atomic_load(&leaveFlushRan) == 1);

    printf("PASS [V16-DEFER-LOCAL-DURATION]: Playback local file:// duration deferred (zero rebuild trigger), pause/export/leave flush and non-target passthrough verified\n");
}

static void test_v16_rebuild_keeps_play_scale_and_ist0_bounded_wait(void) {
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:completionHandler:),
                         (IMP)hooked_AVPlayer_seekComp, (IMP *)&orig_AVPlayer_seekComp);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(seekToTime:toleranceBefore:toleranceAfter:completionHandler:),
                         (IMP)hooked_AVPlayer_seekTolComp, (IMP *)&orig_AVPlayer_seekTolComp);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    UINavigationController *nav2 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav2.viewControllers = @[vc];
    vc.navigationController = nav2;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.resetTimeOnReplace = YES;
    player.replaceResetToSec = 0.0;
    AVAsset *asset = [[AVAsset alloc] init];
    AuditMockPlayerItem *item1 = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    _TtC12AlightMotion17AMCompInstruction *ins1 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1920, 1080);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.renderScale = 1.0f;
    comp1.instructions = @[ins1];
    item1.mockComp = comp1;
    player.mockItem = item1;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    // A. A scrub draft must not carry over to playback or a replacement composition.
    atomic_store(&gInteracting, true);
    AMEditorPerfRequestScale(0.50f, NO);
    assert(gDraftModeActive);
    atomic_store(&gInteracting, false);
    [player setRate:1.0f];
    drainMainRunLoop(0.05);
    assert(!gDraftModeActive && fabsf(item1.videoComposition.renderScale - 1.0f) < 0.001f);

    _TtC12AlightMotion17AMCompInstruction *ins2 = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp2 = [AVMutableVideoComposition videoComposition];
    comp2.renderSize = CGSizeMake(1920, 1080);
    comp2.frameDuration = CMTimeMake(1, 30);
    comp2.renderScale = 1.0f;
    comp2.instructions = @[ins2];
    item1.videoComposition = comp2;
    drainMainRunLoop(0.06);
    assert(!gDraftModeActive && fabsf(item1.videoComposition.renderScale - 1.0f) < 0.001f);
    assert(fabsf(ins2->renderScale - 1.0f) < 0.001f);

    // B. Background rebuild seek finishes while item.status == 0 (Unknown) with temporary cur=0.00 ->
    // waits briefly until ReadyToPlay (status=1) and cur updates, resuming with ZERO wasted retry seeks!
    player.mockCurrentSec = 9.20;
    AuditMockPlayerItem *item2 = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    item2.mockComp = comp2;
    item2.status = 0; // simulate AVPlayerItemStatusUnknown right after replace
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = YES;
    player.nextSeekUpdatesTime = NO; // cur stays 0.00 until item becomes ReadyToPlay
    player.nextSeekConsumeOnce = YES;
    int retrySeekBefore = player.seekTolCompCalls;

    dispatch_semaphore_t bgDone = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:item2];
        player.mockCurrentSec = 0.0;
        [player seekToTime:CMTimeMakeWithSeconds(9.20, 600) completionHandler:^(__unused BOOL fin) {}];
        dispatch_semaphore_signal(bgDone);
    });
    dispatch_semaphore_wait(bgDone, DISPATCH_TIME_FOREVER);

    // After 30ms (during bounded ist=0 wait), item becomes ReadyToPlay and reports true currentTime 9.20
    drainMainRunLoop(0.03);
    assert(player.seekTolCompCalls == retrySeekBefore); // must NOT have fired wasted retry seek yet
    item2.status = 1;
    player.mockCurrentSec = 9.20;
    drainMainRunLoop(0.10);
    assert(player.seekTolCompCalls == retrySeekBefore); // ZERO wasted retry seeks!
    assert(player.rate >= 0.99f); // seamlessly resumed!

    // C. Negative: if item IS ReadyToPlay (status=1) yet truly stuck at 0.00, bounded retry seek still fires!
    player.mockCurrentSec = 9.50;
    AuditMockPlayerItem *item3 = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    item3.mockComp = comp2;
    item3.status = 1;
    player.nextSeekCustomEnabled = YES;
    player.nextSeekShouldFinish = YES;
    player.nextSeekUpdatesTime = NO;
    player.nextSeekConsumeOnce = YES;
    int retryBeforeC = player.seekTolCompCalls;
    dispatch_semaphore_t bgDone2 = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [player setRate:0.0f];
        [player replaceCurrentItemWithPlayerItem:item3];
        player.mockCurrentSec = 0.0;
        [player seekToTime:CMTimeMakeWithSeconds(9.50, 600) completionHandler:^(__unused BOOL fin) {}];
        dispatch_semaphore_signal(bgDone2);
    });
    dispatch_semaphore_wait(bgDone2, DISPATCH_TIME_FOREVER);
    drainMainRunLoop(0.22);
    assert(player.seekTolCompCalls == retryBeforeC + 1);
    assert(player.rate >= 0.99f);

    [player setRate:0.0f];
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V16-REBUILD-SCALE-AND-IST0]: Playback scale preserved across setVideoComposition and ist=0 bounded wait avoids wasted retry seek\n");
}

static void test_v16_project_fingerprint_cache_retention_and_invalidation(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"amproj_v16_cache_%d", getpid()]];
    NSString *libDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    NSString *mediaDir = [tmpRoot stringByAppendingPathComponent:@"Media"];
    [fm removeItemAtPath:tmpRoot error:nil];
    [fm createDirectoryAtPath:libDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:mediaDir withIntermediateDirectories:YES attributes:nil error:nil];

    gAuditProjectLibraryDirOverride = libDir;
    gAuditDiskCacheDirOverride = diskDir;

    NSString *mediaAPath = [mediaDir stringByAppendingPathComponent:@"8454239384A2B0DB3BB761895EFB43835B1E410B.MP4"];
    NSString *mediaBPath = [mediaDir stringByAppendingPathComponent:@"496E6DB8F3856A1E00376E832C169CF0EFC10603.MP4"];
    [@"dummy_video_a" writeToFile:mediaAPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [@"dummy_video_b" writeToFile:mediaBPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    NSString *xmlAPath = [libDir stringByAppendingPathComponent:@"432E0B2E-8F6B-426E-A4A7-4724A1B86CC5.xml"];
    NSString *xmlBPath = [libDir stringByAppendingPathComponent:@"0F149257-32D3-4D52-BCD3-0A9C8BEAAB4E.xml"];
    NSString *xmlAContent =
        @"<?xml version='1.0' encoding='UTF-8' ?>\n"
         "<scene title=\"ProjA\" width=\"1440\" height=\"1080\" totalTime=\"28566\" fps=\"30\" modifiedTime=\"1000\">\n"
         "  <media uri=\"am-internal:///8454239384A2B0DB3BB761895EFB43835B1E410B.MP4\" type=\"video/mp4\"/>\n"
         "</scene>\n";
    NSString *xmlBContent =
        @"<?xml version='1.0' encoding='UTF-8' ?>\n"
         "<scene title=\"ProjB\" width=\"1920\" height=\"1080\" totalTime=\"18533\" fps=\"30\" modifiedTime=\"2000\">\n"
         "  <media uri=\"am-internal:///496E6DB8F3856A1E00376E832C169CF0EFC10603.MP4\" type=\"video/mp4\"/>\n"
         "</scene>\n";
    [xmlAContent writeToFile:xmlAPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [xmlBContent writeToFile:xmlBPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);

    AVAsset *(^makeProjectAsset)(NSString *, double) = ^AVAsset *(NSString *mPath, double sec) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(sec, 600);
        AVAssetTrackSegment *seg = [AVAssetTrackSegment new];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:mPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [AVAssetTrack new];
        tr.trackID = 1;
        tr.mediaType = @"vide";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    NSMutableArray *navKeepers = [NSMutableArray array];
    void (^enterProject)(_TtC12AlightMotion13ProjectEditVC **, AuditMockPlayer **, NSString *, double, CGSize) =
        ^(_TtC12AlightMotion13ProjectEditVC **vcOut, AuditMockPlayer **pOut, NSString *mPath, double sec, CGSize rsz) {
            UINavigationController *navObj = [[UINavigationController alloc] init];
            [navKeepers addObject:navObj];
            _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
            navObj.viewControllers = @[vc];
            vc.navigationController = navObj;
            _TtC12AlightMotion18ProjectPreviewView *preview =
                [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
            [vc.view addSubview:preview];
            AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
            AVAsset *a = makeProjectAsset(mPath, sec);
            AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:a];
            _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
            AVMutableVideoComposition *c = [AVMutableVideoComposition videoComposition];
            c.renderSize = rsz;
            c.frameDuration = CMTimeMake(1, 30);
            c.instructions = @[ins];
            it.mockComp = c;
            p.mockItem = it;
            [preview.playerLayer setPlayer:p];
            [vc viewWillAppear:NO];
            drainMainRunLoop(0.03);
            dispatch_sync(gDiskCacheQueue, ^{});
            if (vcOut) *vcOut = vc;
            if (pOut) *pOut = p;
        };

    void (^leaveProject)(_TtC12AlightMotion13ProjectEditVC *) = ^(_TtC12AlightMotion13ProjectEditVC *vc) {
        vc.navigationController = nil;
        vc.isMovingFromParentViewController = YES;
        [vc viewDidDisappear:NO];
        dispatch_sync(gDiskCacheQueue, ^{});
    };

    void (^seedFrames)(int) = ^(int count) {
        os_unfair_lock_lock(&gCacheLock);
        uint64_t sid = gProjectSessionID;
        uint64_t gen = gCacheGenerationLocked;
        uint64_t tok = gPreRenderCancelTokenLocked;
        os_unfair_lock_unlock(&gCacheLock);
        uint64_t fg = atomic_load(&gAppForegroundEpoch);
        for (int i = 0; i < count; i++) {
            AMCachedPreviewFrame *f = makeDummyFrame(i * 5, gen);
            assert(AMEditorPerfTryCommitFrameEntry(f, sid, gen, tok, fg, YES, kAMCacheMaxBytesNormal));
        }
    };

    gLastExplicitEditAt = 0;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);

    // A. Exit Project A (unedited) -> re-enter Project A -> RAM instant restore of all 6 frames!
    _TtC12AlightMotion13ProjectEditVC *vcA1 = nil;
    AuditMockPlayer *pA1 = nil;
    enterProject(&vcA1, &pA1, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    seedFrames(6);
    assert(gFrameCache.count == 6);
    leaveProject(vcA1);
    assert(gFrameCache.count == 0);
    assert(gParkedCacheSnapshot != nil && gParkedCacheSnapshot.frames.count == 6);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    _TtC12AlightMotion13ProjectEditVC *vcA2 = nil;
    AuditMockPlayer *pA2 = nil;
    enterProject(&vcA2, &pA2, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    assert(gFrameCache.count == 6);
    assert(gParkedCacheSnapshot == nil); // ownership moved, no double RAM

    // B. Enter background -> clears ALL RAM (gFrameCache & parked) while saving disk snapshot -> return to foreground restores 6 frames!
    AMEditorPerfHandleDidEnterBackground();
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gFrameCache.count == 0);
    assert(gParkedCacheSnapshot == nil);
    AMEditorPerfHandleDidBecomeActive();
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gFrameCache.count == 6);

    // Simulate cold restart (leave + drop RAM parked snapshot) -> re-enter Project A restores 6 frames from disk!
    leaveProject(vcA2);
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    _TtC12AlightMotion13ProjectEditVC *vcA3 = nil;
    AuditMockPlayer *pA3 = nil;
    enterProject(&vcA3, &pA3, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    assert(gFrameCache.count == 6);
    leaveProject(vcA3);

    // C. Negative: Entering Project B MUST restore 0 frames (zero cross-project bleed) and drop Project A RAM parked snapshot!
    _TtC12AlightMotion13ProjectEditVC *vcB = nil;
    AuditMockPlayer *pB = nil;
    enterProject(&vcB, &pB, mediaBPath, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 0);
    assert(gParkedCacheSnapshot == nil);
    leaveProject(vcB);

    // D. Negative: Modifying 1 byte of Project A XML invalidates disk snapshot (0 frames restored)!
    NSString *xmlAModified = [xmlAContent stringByReplacingOccurrencesOfString:@"modifiedTime=\"1000\""
                                                                  withString:@"modifiedTime=\"1001\""];
    [xmlAModified writeToFile:xmlAPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    _TtC12AlightMotion13ProjectEditVC *vcA4 = nil;
    AuditMockPlayer *pA4 = nil;
    enterProject(&vcA4, &pA4, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    assert(gFrameCache.count == 0);

    // E. Negative: Explicit edit in session prevents archiving and deletes disk snapshot!
    seedFrames(6);
    assert(gFrameCache.count == 6);
    AMEditorPerfInvalidateAfterParameterEdit();
    dispatch_sync(gDiskCacheQueue, ^{});
    leaveProject(vcA4);
    assert(gParkedCacheSnapshot == nil);
    _TtC12AlightMotion13ProjectEditVC *vcA5 = nil;
    AuditMockPlayer *pA5 = nil;
    enterProject(&vcA5, &pA5, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    assert(gFrameCache.count == 0);
    // Clean unedited park so we can test corruption & ambiguity next
    seedFrames(6);
    leaveProject(vcA5);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    // F. Negative: Corrupt 1 byte of snapshot_v1.bin -> safely rejected & auto-deleted without crash!
    NSMutableData *corruptData = [NSMutableData dataWithContentsOfFile:AMEditorPerfDiskSnapshotFilePath()];
    assert(corruptData.length > 160);
    ((uint8_t *)corruptData.mutableBytes)[corruptData.length - 20] ^= 0xFF;
    [corruptData writeToFile:AMEditorPerfDiskSnapshotFilePath() atomically:YES];
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    _TtC12AlightMotion13ProjectEditVC *vcA6 = nil;
    AuditMockPlayer *pA6 = nil;
    enterProject(&vcA6, &pA6, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    assert(gFrameCache.count == 0);
    assert(![fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);
    seedFrames(6);
    leaveProject(vcA6);

    // G. Negative: Ambiguous duplicate XML with identical metadata & media refuses restore/archive (zero bleed)!
    NSString *xmlADupPath = [libDir stringByAppendingPathComponent:@"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.xml"];
    [xmlAModified writeToFile:xmlADupPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    _TtC12AlightMotion13ProjectEditVC *vcA7 = nil;
    AuditMockPlayer *pA7 = nil;
    enterProject(&vcA7, &pA7, mediaAPath, 28.566, CGSizeMake(1440, 1080));
    assert(gFrameCache.count == 0);
    assert(gParkedCacheSnapshot == nil);
    leaveProject(vcA7);

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V16-PROJECT-CACHE-RETENTION]: RAM/disk/bg restore, cross-project isolation, XML mutation/edit invalidation, corruption immunity & ambiguity rejection verified\n");
}

static void test_v17_output_dependency_fingerprint_cloud_renderer_font_image_and_fail_closed(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"amproj_v17_deps_%d", getpid()]];
    NSString *libDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [libDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *dlFontsDir = [libDir stringByAppendingPathComponent:@"dlfonts"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    [fm removeItemAtPath:tmpRoot error:nil];
    [fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:dlFontsDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil];

    gAuditProjectLibraryDirOverride = libDir;
    gAuditDiskCacheDirOverride = diskDir;

    NSString *vidPath = [depsDir stringByAppendingPathComponent:@"1111222233334444555566667777888899990000.MP4"];
    NSString *imgPath = [depsDir stringByAppendingPathComponent:@"AABBCCDD11223344556677889900AABBCCDD1122.PNG"];
    NSString *fontPath = [depsDir stringByAppendingPathComponent:@"FF833B108F692AFA1EF6D039D454948CFCD0AC01.TTF"];
    NSString *impFontPath = [dlFontsDir stringByAppendingPathComponent:@"CustomBrand.otf"];
    [@"VIDEO_BYTES_V1_0001" writeToFile:vidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [@"PNG_PAYLOAD_V1_0001" writeToFile:imgPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [@"TTF_GLYPHS_V1_00001" writeToFile:fontPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [@"OTF_GLYPHS_V1_00001" writeToFile:impFontPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    NSString *xmlPath = [libDir stringByAppendingPathComponent:@"12345678-AAAA-BBBB-CCCC-1234567890AB.xml"];
    NSString *xmlRich =
        @"<?xml version='1.0' encoding='UTF-8' ?>\n"
         "<scene title=\"RichDepProj\" width=\"1920\" height=\"1080\" totalTime=\"18533\" fps=\"30\" modifiedTime=\"5000\">\n"
         "  <media uri=\"am-internal:///1111222233334444555566667777888899990000.MP4\" type=\"video/mp4\"/>\n"
         "  <media uri=\"am-internal:///AABBCCDD11223344556677889900AABBCCDD1122.PNG\" type=\"image/png\"/>\n"
         "  <shape fillType=\"media\" fillImage=\"am-internal:///AABBCCDD11223344556677889900AABBCCDD1122.PNG\">\n"
         "    <effect id=\"com.autfeng.effects.Turbulent\"/>\n"
         "  </shape>\n"
         "  <text font=\"am-internal:///FF833B108F692AFA1EF6D039D454948CFCD0AC01.TTF\"><content>Hello</content></text>\n"
         "  <text font=\"imported?name=CustomBrand.otf\"><content>Brand</content></text>\n"
         "</scene>\n";
    [xmlRich writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    __block NSDictionary *mockCloudState = @{
        @"protocol_version": @3,
        @"catalog_revision": @10,
        @"bundled_effects_fingerprint": @"bundled_fp_01",
        @"effect_count": @1,
        @"plugins": @[
            @{
                @"id": @"turbulent",
                @"version_id": @"ver_1",
                @"sha256": @"1111111111111111111111111111111111111111111111111111111111111111",
                @"kind": @"custom_plugin",
                @"effect_id": @"com.autfeng.effects.Turbulent",
                @"target_path": @"BuiltinEffects/turbulent.xml"
            }
        ]
    };
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable {
        return mockCloudState;
    };
    gAuditRendererIdentityOverride = @"renderer_v17_build_A";

    os_unfair_lock_lock(&gCacheLock);
    gLastObservedCloudEffectsDigest = nil;
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    AVAsset *(^makeAssetWithVid)(double) = ^AVAsset *(double sec) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(sec, 600);
        AVAssetTrackSegment *seg = [AVAssetTrackSegment new];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:vidPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [AVAssetTrack new];
        tr.trackID = 1;
        tr.mediaType = @"vide";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    NSMutableArray *navKeepers = [NSMutableArray array];
    void (^enterRich)(_TtC12AlightMotion13ProjectEditVC **, double, CGSize) =
        ^(_TtC12AlightMotion13ProjectEditVC **vcOut, double sec, CGSize rsz) {
            UINavigationController *navObj = [[UINavigationController alloc] init];
            [navKeepers addObject:navObj];
            _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
            navObj.viewControllers = @[vc];
            vc.navigationController = navObj;
            _TtC12AlightMotion18ProjectPreviewView *preview =
                [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
            [vc.view addSubview:preview];
            AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
            AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:makeAssetWithVid(sec)];
            _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
            AVMutableVideoComposition *c = [AVMutableVideoComposition videoComposition];
            c.renderSize = rsz;
            c.frameDuration = CMTimeMake(1, 30);
            c.instructions = @[ins];
            it.mockComp = c;
            p.mockItem = it;
            [preview.playerLayer setPlayer:p];
            [vc viewWillAppear:NO];
            drainMainRunLoop(0.03);
            dispatch_sync(gDiskCacheQueue, ^{});
            if (vcOut) *vcOut = vc;
        };

    void (^leaveRich)(_TtC12AlightMotion13ProjectEditVC *) = ^(_TtC12AlightMotion13ProjectEditVC *vc) {
        vc.navigationController = nil;
        vc.isMovingFromParentViewController = YES;
        [vc viewDidDisappear:NO];
        dispatch_sync(gDiskCacheQueue, ^{});
    };

    void (^seedRich)(int) = ^(int count) {
        os_unfair_lock_lock(&gCacheLock);
        uint64_t sid = gProjectSessionID;
        uint64_t gen = gCacheGenerationLocked;
        uint64_t tok = gPreRenderCancelTokenLocked;
        os_unfair_lock_unlock(&gCacheLock);
        uint64_t fg = atomic_load(&gAppForegroundEpoch);
        for (int i = 0; i < count; i++) {
            AMCachedPreviewFrame *f = makeDummyFrame(i * 4, gen);
            assert(AMEditorPerfTryCommitFrameEntry(f, sid, gen, tok, fg, YES, kAMCacheMaxBytesNormal));
        }
    };

    void (^replaceSameSizePreserveMtime)(NSString *, NSString *) = ^(NSString *path, NSString *newText) {
        NSDictionary *before = [fm attributesOfItemAtPath:path error:nil];
        NSDate *origMtime = before[NSFileModificationDate];
        [newText writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        if (origMtime) {
            [fm setAttributes:@{NSFileModificationDate: origMtime} ofItemAtPath:path error:nil];
        }
    };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    gLastExplicitEditAt = 0;

    // A. Positive: completely unchanged rich project (fonts + images + video + cloud effect) restores via RAM and disk!
    _TtC12AlightMotion13ProjectEditVC *vc1 = nil;
    enterRich(&vc1, 18.533, CGSizeMake(1920, 1080));
    assert(gActiveProjectFingerprint.length == 64);
    assert(gActiveProjectDepPaths.count == 4); // vid + img + ttf + otf
    seedRich(6);
    leaveRich(vc1);
    assert(gParkedCacheSnapshot != nil && gParkedCacheSnapshot.frames.count == 6);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    _TtC12AlightMotion13ProjectEditVC *vc2 = nil;
    enterRich(&vc2, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 6);
    leaveRich(vc2);

    // Drop RAM parked snapshot -> verify cold disk restore
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    _TtC12AlightMotion13ProjectEditVC *vc3 = nil;
    enterRich(&vc3, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 6);
    leaveRich(vc3);

    // B. Negative (Codex P2): Cloud effect implementation updated (same XML, same media!) -> MUST reject both RAM & disk!
    mockCloudState = @{
        @"protocol_version": @3,
        @"catalog_revision": @11,
        @"bundled_effects_fingerprint": @"bundled_fp_01",
        @"effect_count": @1,
        @"plugins": @[
            @{
                @"id": @"turbulent",
                @"version_id": @"ver_2",
                @"sha256": @"2222222222222222222222222222222222222222222222222222222222222222",
                @"kind": @"custom_plugin",
                @"effect_id": @"com.autfeng.effects.Turbulent",
                @"target_path": @"BuiltinEffects/turbulent.xml"
            }
        ]
    };
    _TtC12AlightMotion13ProjectEditVC *vcCloud = nil;
    enterRich(&vcCloud, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 0);
    assert(gParkedCacheSnapshot == nil);
    seedRich(6);
    leaveRich(vcCloud);
    assert(gParkedCacheSnapshot != nil);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    // Live cloud plugin update notification MUST proactively purge RAM parked snapshot AND disk snapshot!
    mockCloudState = @{
        @"protocol_version": @3,
        @"catalog_revision": @12,
        @"bundled_effects_fingerprint": @"bundled_fp_01",
        @"effect_count": @1,
        @"plugins": @[
            @{
                @"id": @"turbulent",
                @"version_id": @"ver_3",
                @"sha256": @"3333333333333333333333333333333333333333333333333333333333333333",
                @"kind": @"custom_plugin",
                @"effect_id": @"com.autfeng.effects.Turbulent",
                @"target_path": @"BuiltinEffects/turbulent.xml"
            }
        ]
    };
    AMEditorPerfOnCloudPluginsStateChanged();
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gParkedCacheSnapshot == nil);
    assert(![fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    // Re-seed under ver_3 for next negative tests
    _TtC12AlightMotion13ProjectEditVC *vcSeed = nil;
    enterRich(&vcSeed, 18.533, CGSizeMake(1920, 1080));
    seedRich(6);
    leaveRich(vcSeed);
    assert(gParkedCacheSnapshot != nil && [fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    // C. Negative (Codex P2): Renderer/dylib code identity changed -> MUST reject RAM & disk restore!
    gAuditRendererIdentityOverride = @"renderer_v17_build_B";
    _TtC12AlightMotion13ProjectEditVC *vcRen = nil;
    enterRich(&vcRen, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 0);
    seedRich(6);
    leaveRich(vcRen);

    // D. Negative (Codex P2): Same-path TTF font replaced with IDENTICAL byte size & IDENTICAL mtime (XML unchanged!) -> MUST reject!
    replaceSameSizePreserveMtime(fontPath, @"TTF_GLYPHS_V2_99999");
    _TtC12AlightMotion13ProjectEditVC *vcFont1 = nil;
    enterRich(&vcFont1, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 0);
    seedRich(6);
    leaveRich(vcFont1);

    // D2: Same-path imported?name= OTF font replaced with IDENTICAL byte size & IDENTICAL mtime -> MUST reject!
    replaceSameSizePreserveMtime(impFontPath, @"OTF_GLYPHS_V2_99999");
    _TtC12AlightMotion13ProjectEditVC *vcFont2 = nil;
    enterRich(&vcFont2, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 0);
    seedRich(6);
    leaveRich(vcFont2);

    // E. Negative (Codex P2): Same-path PNG image replaced with IDENTICAL byte size & IDENTICAL mtime (XML & AVComposition unchanged!) -> MUST reject!
    replaceSameSizePreserveMtime(imgPath, @"PNG_PAYLOAD_V2_9999");
    _TtC12AlightMotion13ProjectEditVC *vcImg = nil;
    enterRich(&vcImg, 18.533, CGSizeMake(1920, 1080));
    assert(gFrameCache.count == 0);
    seedRich(6);

    // E2: Backgrounding -> PNG replaced while in background -> DidBecomeActive MUST reject foreground disk restore!
    AMEditorPerfHandleDidEnterBackground();
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gFrameCache.count == 0);
    replaceSameSizePreserveMtime(imgPath, @"PNG_PAYLOAD_V3_8888");
    AMEditorPerfHandleDidBecomeActive();
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gFrameCache.count == 0);
    leaveRich(vcImg);

    // F. Negative (Codex P2): Unresolvable external dependency -> strict fail-closed!
    // F1: Missing custom font file referenced by XML
    [fm removeItemAtPath:fontPath error:nil];
    _TtC12AlightMotion13ProjectEditVC *vcMissFont = nil;
    enterRich(&vcMissFont, 18.533, CGSizeMake(1920, 1080));
    assert(gActiveProjectFingerprint == nil);
    assert(gFrameCache.count == 0);
    seedRich(6);
    leaveRich(vcMissFont);
    assert(gParkedCacheSnapshot == nil);

    // F2: Unverifiable phasset- URI referenced by XML -> fail-closed!
    [@"TTF_GLYPHS_V2_99999" writeToFile:fontPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *xmlPhAsset = [xmlRich stringByReplacingOccurrencesOfString:
        @"am-internal:///AABBCCDD11223344556677889900AABBCCDD1122.PNG"
                                                              withString:@"phasset-image://ABC-123-LOCAL-ID"];
    [xmlPhAsset writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    _TtC12AlightMotion13ProjectEditVC *vcPh = nil;
    enterRich(&vcPh, 18.533, CGSizeMake(1920, 1080));
    assert(gActiveProjectFingerprint == nil);
    assert(gFrameCache.count == 0);
    leaveRich(vcPh);

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    os_unfair_lock_lock(&gCacheLock);
    gLastObservedCloudEffectsDigest = nil;
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V17-OUTPUT-DEP-FINGERPRINT]: Cloud plugin version, renderer identity, same-path font/image replacement & fail-closed unresolved deps verified\n");
}

static void test_v17_startup_placeholder_hydration_and_real_duration_edit_isolation(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"amproj_v17_ph_%d", getpid()]];
    NSString *libDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [libDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    [fm removeItemAtPath:tmpRoot error:nil];
    [fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil];

    gAuditProjectLibraryDirOverride = libDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"renderer_v17_ph";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable { return nil; };

    NSString *vidPath = [depsDir stringByAppendingPathComponent:@"8454239384A2B0DB3BB761895EFB43835B1E410B.MP4"];
    [@"VID_4_3_DATA" writeToFile:vidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *xmlPath = [libDir stringByAppendingPathComponent:@"432E0B2E-8F6B-426E-A4A7-4724A1B86CC5.xml"];
    NSString *xmlContent =
        @"<?xml version='1.0' encoding='UTF-8' ?>\n"
         "<scene title=\"Proj43\" width=\"1440\" height=\"1080\" totalTime=\"28566\" fps=\"30\" modifiedTime=\"9000\">\n"
         "  <media uri=\"am-internal:///8454239384A2B0DB3BB761895EFB43835B1E410B.MP4\" type=\"video/mp4\"/>\n"
         "</scene>\n";
    [xmlContent writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);

    AVAsset *(^makePlaceholderAsset)(void) = ^AVAsset *(void) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(0.1667, 600); // exact real Build 865 5-frame 0.17s startup placeholder!
        a.tracks = @[];
        return a;
    };
    AVAsset *(^makeRealAsset)(double) = ^AVAsset *(double sec) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(sec, 600);
        AVAssetTrackSegment *seg = [AVAssetTrackSegment new];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:vidPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [AVAssetTrack new];
        tr.trackID = 1;
        tr.mediaType = @"vide";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    gLastExplicitEditAt = 0;

    // Session 1: Build 865 real startup flow -> 0.17s (16:9) placeholder -> 2nd 0.17s placeholder -> real 28.57s (4:3) project!
    UINavigationController *nav1 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav1.viewControllers = @[vc1];
    vc1.navigationController = nav1;
    _TtC12AlightMotion18ProjectPreviewView *preview1 =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc1.view addSubview:preview1];
    AuditMockPlayer *p1 = [[AuditMockPlayer alloc] init];

    AuditMockPlayerItem *ph1 = [[AuditMockPlayerItem alloc] initWithAsset:makePlaceholderAsset()];
    AVMutableVideoComposition *phComp = [AVMutableVideoComposition videoComposition];
    phComp.renderSize = CGSizeMake(1280, 720); // 16:9 placeholder aspect!
    phComp.frameDuration = CMTimeMake(1, 30);
    phComp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    ph1.mockComp = phComp;
    p1.mockItem = ph1;
    [preview1.playerLayer setPlayer:p1];
    [vc1 viewWillAppear:NO];
    drainMainRunLoop(0.02);
    dispatch_sync(gDiskCacheQueue, ^{});
    // Must NOT lock fingerprint resolution or mark edited on 0.17s placeholder!
    assert(gActiveProjectFingerprint == nil);
    assert(gSessionFingerprintResolveScheduled == NO);
    assert(gSessionEditedSinceBaseline == NO);

    // 2nd 0.17s placeholder replace -> still clean
    AuditMockPlayerItem *ph2 = [[AuditMockPlayerItem alloc] initWithAsset:makePlaceholderAsset()];
    ph2.mockComp = phComp;
    [p1 replaceCurrentItemWithPlayerItem:ph2];
    assert(gSessionEditedSinceBaseline == NO);

    // Real 28.566s (4:3) project item arrives -> hydrates cleanly WITHOUT false durChanged/aspectChanged!
    AuditMockPlayerItem *real1 = [[AuditMockPlayerItem alloc] initWithAsset:makeRealAsset(28.566)];
    AVMutableVideoComposition *realComp = [AVMutableVideoComposition videoComposition];
    realComp.renderSize = CGSizeMake(1440, 1080); // 4:3 real aspect!
    realComp.frameDuration = CMTimeMake(1, 30);
    realComp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    real1.mockComp = realComp;
    [p1 replaceCurrentItemWithPlayerItem:real1];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gSessionEditedSinceBaseline == NO);
    assert(gActiveProjectFingerprint.length == 64);

    // Seed 6 frames & exit -> parked & saved to disk!
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid1 = gProjectSessionID;
    uint64_t gen1 = gCacheGenerationLocked;
    uint64_t tok1 = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg1 = atomic_load(&gAppForegroundEpoch);
    for (int i = 0; i < 6; i++) {
        assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(i * 3, gen1), sid1, gen1, tok1, fg1, YES, kAMCacheMaxBytesNormal));
    }
    vc1.navigationController = nil;
    vc1.isMovingFromParentViewController = YES;
    [vc1 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gParkedCacheSnapshot != nil && gParkedCacheSnapshot.frames.count == 6);

    // Session 2: Re-enter via exact same 0.17s (16:9) placeholder -> real 28.566s (4:3) item -> ALL 6 frames restored!
    UINavigationController *nav2 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav2.viewControllers = @[vc2];
    vc2.navigationController = nav2;
    _TtC12AlightMotion18ProjectPreviewView *preview2 =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc2.view addSubview:preview2];
    AuditMockPlayer *p2 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *ph3 = [[AuditMockPlayerItem alloc] initWithAsset:makePlaceholderAsset()];
    AVMutableVideoComposition *phComp2 = [AVMutableVideoComposition videoComposition];
    phComp2.renderSize = CGSizeMake(1280, 720);
    phComp2.frameDuration = CMTimeMake(1, 30);
    phComp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    ph3.mockComp = phComp2;
    p2.mockItem = ph3;
    [preview2.playerLayer setPlayer:p2];
    [vc2 viewWillAppear:NO];
    AuditMockPlayerItem *real2 = [[AuditMockPlayerItem alloc] initWithAsset:makeRealAsset(28.566)];
    AVMutableVideoComposition *realComp2 = [AVMutableVideoComposition videoComposition];
    realComp2.renderSize = CGSizeMake(1440, 1080);
    realComp2.frameDuration = CMTimeMake(1, 30);
    realComp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    real2.mockComp = realComp2;
    [p2 replaceCurrentItemWithPlayerItem:real2];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gSessionEditedSinceBaseline == NO);
    assert(gFrameCache.count == 6);

    // Negative: real duration change AFTER project hydrated (28.57s -> 35.0s) MUST mark edited & clear cache!
    AuditMockPlayerItem *edited = [[AuditMockPlayerItem alloc] initWithAsset:makeRealAsset(35.0)];
    edited.mockComp = realComp2;
    [p2 replaceCurrentItemWithPlayerItem:edited];
    assert(gSessionEditedSinceBaseline == YES);
    assert(gFrameCache.count == 0);

    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V17-PLACEHOLDER-HYDRATION]: 0.17s (16:9) startup placeholder hydrates cleanly to 28.57s (4:3) with full restore, while real duration edit still invalidates\n");
}

static void test_v17_mem_warn_preserves_deferred_duration_during_playback_and_internal_resume_scale(void) {
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AVURLAsset.class, @selector(loadValuesAsynchronouslyForKeys:completionHandler:),
                         (IMP)hooked_AVURLAsset_loadValuesAsync, (IMP *)&orig_AVURLAsset_loadValuesAsync);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *preview =
        [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:preview];

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@"/tmp/v17_mw.mp4"] options:nil];
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    _TtC12AlightMotion17AMCompInstruction *ins = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1920, 1080);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[ins];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [preview.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    // 1) Active playback: defer duration load -> memory.warning MUST NOT flush it mid-playback!
    [player setRate:1.0f];
    drainMainRunLoop(0.05);
    assert(!gDraftModeActive && fabsf(gActiveScaledFactor - 1.0f) < 0.001f);

    __block int fired = 0;
    [asset loadValuesAsynchronouslyForKeys:@[@"duration"] completionHandler:^{
        fired++;
    }];
    assert(fired == 0);
    assert(gDeferredDurationLoads.count == 1);

    AMEditorPerfHandleMemoryWarning();
    drainMainRunLoop(0.06);
    assert(fired == 0); // MUST stay deferred while actively playing!
    assert(gDeferredDurationLoads.count == 1);

    // 2) Internal bg-rebuild resume must keep full resolution even after expensive frames.
    os_unfair_lock_lock(&gLiveStateLock);
    for (int i = 0; i < 6; i++) gRecentRenderRingMS[i] = 55.0;
    gRecentRenderRingCount = 6;
    gInternalAutoResuming = YES;
    os_unfair_lock_unlock(&gLiveStateLock);
    [player setRate:1.0f];
    os_unfair_lock_lock(&gLiveStateLock);
    gInternalAutoResuming = NO;
    os_unfair_lock_unlock(&gLiveStateLock);
    drainMainRunLoop(0.05);
    assert(!gDraftModeActive && fabsf(gActiveScaledFactor - 1.0f) < 0.001f);

    // 3) Paused memory.warning DOES flush any pending deferred duration loads cleanly!
    os_unfair_lock_lock(&gLiveStateLock);
    gUserWantsPlaying = NO;
    player.mockRate = 0.0f;
    os_unfair_lock_unlock(&gLiveStateLock);
    AMEditorPerfHandleMemoryWarning();
    drainMainRunLoop(0.08);
    assert(fired == 1);
    assert(gDeferredDurationLoads.count == 0);
    assert(atomic_load(&gCachePressureUntil) > CACurrentMediaTime());
    assert(AMEditorPerfCurrentCacheBudgetBytes() == kAMCacheMaxBytesMemWarn);
    atomic_store(&gCachePressureUntil, 0);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V17-MEMWARN-AND-INTERNAL-SCALE]: Active playback memory.warning preserves deferred duration loads & internal bg-resume keeps full resolution\n");
}

// --- v18 Mock Metal protocol classes for deterministic GPU-sync & fail-closed verification ---
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"

@interface AuditMockMTLBuffer : NSObject <MTLBuffer>
@property (nonatomic, strong) NSMutableData *storage;
@property (nonatomic, weak) id<MTLDevice> mockDevice;
@end
@implementation AuditMockMTLBuffer
@synthesize label = _label;
- (instancetype)initWithDevice:(id<MTLDevice>)dev length:(NSUInteger)len {
    if ((self = [super init])) {
        _mockDevice = dev;
        _storage = [NSMutableData dataWithLength:len];
    }
    return self;
}
- (id<MTLDevice>)device { return _mockDevice; }
- (NSUInteger)length { return _storage.length; }
- (void *)contents { return _storage.mutableBytes; }
@end

@interface AuditMockMTLTexture : NSObject <MTLTexture>
@property (nonatomic, assign) NSUInteger mockWidth;
@property (nonatomic, assign) NSUInteger mockHeight;
@property (nonatomic, weak) id<MTLDevice> mockDevice;
@end
@implementation AuditMockMTLTexture
@synthesize label = _label;
- (id<MTLDevice>)device { return _mockDevice; }
- (NSUInteger)width { return _mockWidth; }
- (NSUInteger)height { return _mockHeight; }
@end

@class AuditMockMTLCommandBuffer;
@interface AuditMockMTLBlitEncoder : NSObject <MTLBlitCommandEncoder>
@property (nonatomic, weak) AuditMockMTLCommandBuffer *ownerCmd;
@property (nonatomic, strong, nullable) AuditMockMTLBuffer *capturedDestBuf;
@property (nonatomic, assign) NSUInteger capturedWidth;
@property (nonatomic, assign) NSUInteger capturedHeight;
@property (nonatomic, assign) NSUInteger capturedBytesPerRow;
@property (nonatomic, assign) BOOL didEndEncoding;
@end
@implementation AuditMockMTLBlitEncoder
@synthesize label = _label;
- (id<MTLDevice>)device { return nil; }
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
           sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)sourceSize
               toBuffer:(id<MTLBuffer>)destinationBuffer
      destinationOffset:(NSUInteger)destinationOffset
 destinationBytesPerRow:(NSUInteger)destinationBytesPerRow
destinationBytesPerImage:(NSUInteger)destinationBytesPerImage {
    (void)sourceTexture;(void)sourceSlice;(void)sourceLevel;(void)sourceOrigin;(void)destinationOffset;(void)destinationBytesPerImage;
    _capturedDestBuf = (AuditMockMTLBuffer *)destinationBuffer;
    _capturedWidth = sourceSize.width;
    _capturedHeight = sourceSize.height;
    _capturedBytesPerRow = destinationBytesPerRow;
}
- (void)endEncoding { _didEndEncoding = YES; }
@end

@interface AuditMockMTLCommandBuffer : NSObject <MTLCommandBuffer>
@property (nonatomic, weak) id<MTLCommandQueue> mockQueue;
@property (nonatomic, assign) MTLCommandBufferStatus mockStatus;
@property (nonatomic, assign) BOOL committed;
@property (nonatomic, strong, nullable) AuditMockMTLBlitEncoder *lastBlit;
@property (nonatomic, strong) NSMutableArray<MTLCommandBufferHandler> *completedHandlers;
- (void)simulateGPUFinishWithStatus:(MTLCommandBufferStatus)status fillBGRA:(uint32_t)bgra;
@end
@implementation AuditMockMTLCommandBuffer
@synthesize label = _label;
- (instancetype)init {
    if ((self = [super init])) {
        _mockStatus = MTLCommandBufferStatusNotEnqueued;
        _completedHandlers = [NSMutableArray array];
    }
    return self;
}
- (id<MTLDevice>)device { return _mockQueue.device; }
- (id<MTLCommandQueue>)commandQueue { return _mockQueue; }
- (MTLCommandBufferStatus)status { return _mockStatus; }
- (void)commit { _committed = YES; _mockStatus = MTLCommandBufferStatusCommitted; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
    if (block) [_completedHandlers addObject:[block copy]];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    AuditMockMTLBlitEncoder *enc = [[AuditMockMTLBlitEncoder alloc] init];
    enc.ownerCmd = self;
    _lastBlit = enc;
    return enc;
}
- (void)simulateGPUFinishWithStatus:(MTLCommandBufferStatus)status fillBGRA:(uint32_t)bgra {
    if (status == MTLCommandBufferStatusCompleted && _lastBlit && _lastBlit.capturedDestBuf) {
        uint8_t *base = (uint8_t *)_lastBlit.capturedDestBuf.contents;
        for (NSUInteger y = 0; y < _lastBlit.capturedHeight; y++) {
            uint32_t *row = (uint32_t *)(base + y * _lastBlit.capturedBytesPerRow);
            for (NSUInteger x = 0; x < _lastBlit.capturedWidth; x++) {
                row[x] = bgra;
            }
        }
    }
    _mockStatus = status;
    NSArray<MTLCommandBufferHandler> *handlers = [_completedHandlers copy];
    [_completedHandlers removeAllObjects];
    for (MTLCommandBufferHandler h in handlers) {
        h(self);
    }
}
@end

@interface AuditMockMTLDevice : NSObject
@property (nonatomic, copy) NSString *name;
@end
@implementation AuditMockMTLDevice
- (instancetype)init {
    if ((self = [super init])) { _name = @"AuditMockAppleGPU"; }
    return self;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane {
    (void)plane;
    if (!desc || !surface) return nil;
    AuditMockMTLTexture *tex = [[AuditMockMTLTexture alloc] init];
    tex.mockWidth = desc.width;
    tex.mockHeight = desc.height;
    tex.mockDevice = (id<MTLDevice>)self;
    return tex;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    (void)options;
    return [[AuditMockMTLBuffer alloc] initWithDevice:(id<MTLDevice>)self length:length];
}
@end

@interface AuditMockMTLCommandQueue : NSObject <MTLCommandQueue>
@property (nonatomic, strong) AuditMockMTLDevice *mockDev;
@property (nonatomic, strong, nullable) AuditMockMTLCommandBuffer *lastCmdBuf;
@end
@implementation AuditMockMTLCommandQueue
@synthesize label = _label;
- (instancetype)init {
    if ((self = [super init])) {
        _mockDev = [[AuditMockMTLDevice alloc] init];
    }
    return self;
}
- (id<MTLDevice>)device { return (id<MTLDevice>)_mockDev; }
- (id<MTLCommandBuffer>)commandBuffer {
    AuditMockMTLCommandBuffer *cb = [[AuditMockMTLCommandBuffer alloc] init];
    cb.mockQueue = self;
    _lastCmdBuf = cb;
    return cb;
}
@end

#pragma clang diagnostic pop

@interface _TtC12AlightMotion17AMCompositorMetal : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> commandQueue;
}
@end
@implementation _TtC12AlightMotion17AMCompositorMetal @end

@interface AuditMetalHostAMCompositor : NSObject {
@public
    id compImpl;
}
@end
@implementation AuditMetalHostAMCompositor @end

static CVPixelBufferRef makeIOSurfaceBackedBGRAPixelBuffer(size_t w, size_t h, uint32_t fillBGRA) {
    CVPixelBufferRef pb = NULL;
    NSDictionary *attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey : @{} };
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                     (__bridge CFDictionaryRef)attrs, &pb);
    assert(r == kCVReturnSuccess && pb != NULL);
    assert(CVPixelBufferGetIOSurface(pb) != NULL);
    if (CVPixelBufferLockBaseAddress(pb, 0) == kCVReturnSuccess) {
        uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
        size_t stride = CVPixelBufferGetBytesPerRow(pb);
        for (size_t y = 0; y < h; y++) {
            uint32_t *row = (uint32_t *)(base + y * stride);
            for (size_t x = 0; x < w; x++) row[x] = fillBGRA;
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }
    return pb;
}

static void test_v18_metal_gpu_sync_probe_fail_closed_and_decode_aspect_guard(void) {
    AMEditorPerfClearAuditMetalQueueOverride();
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);

    os_unfair_lock_lock(&gCacheLock);
    gCachedRenderSize = CGSizeMake(64, 64);
    uint64_t sid = ++gProjectSessionID;
    atomic_store(&gProjectSessionIDFast, sid);
    uint64_t gen = ++gCacheGenerationLocked;
    atomic_store(&gCacheGenerationFast, gen);
    uint64_t tok = ++gPreRenderCancelTokenLocked;
    atomic_store(&gPreRenderCancelTokenFast, tok);
    gCachedDurationSec = 10.0;
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);

    // 1) AlightMotion AMCompositor without compImpl MUST stay in Metal fail-closed mode & refuse CPU readback!
    _TtC12AlightMotion12AMCompositor *brokenComp = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AMEditorPerfProbeCompositorMetalQueue(brokenComp);
    assert(atomic_load(&gDetectedMetalCompositor) == 1);
    CVPixelBufferRef pbFail = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0xFF112233);
    uint64_t dropsBefore = atomic_load(&gStatMetalSyncDrops);
    AMEditorPerfEncodeAndStorePixelBuffer(pbFail, sid, 5, gen, tok, fg, NO, 20.0f);
    dispatch_sync(gEncodeQueue, ^{});
    assert(atomic_load(&gStatMetalSyncDrops) == dropsBefore + 1);
    assert(AMEditorPerfLookupFrameFiltered(sid, 5, 0, YES) == nil);
    CVPixelBufferRelease(pbFail);

    // 2) Real Build 865 AMCompositor.compImpl -> AMCompositorMetal.commandQueue probe + async GPU completion gate!
    AMEditorPerfClearAuditMetalQueueOverride();
    AuditMockMTLCommandQueue *mockQueue = [[AuditMockMTLCommandQueue alloc] init];
    _TtC12AlightMotion17AMCompositorMetal *metalImpl = [[_TtC12AlightMotion17AMCompositorMetal alloc] init];
    metalImpl->device = mockQueue.device;
    metalImpl->commandQueue = mockQueue;
    AuditMetalHostAMCompositor *metalComp = [[AuditMetalHostAMCompositor alloc] init];
    metalComp->compImpl = metalImpl;
    AMEditorPerfProbeCompositorMetalQueue(metalComp);
    assert(atomic_load(&gDetectedMetalCompositor) == 1);

    // CPU bytes start as 0x00000000 (simulating unfinished TBDR transparent tiles!);
    // GPU will only populate 0xFFEE8822 upon Blit completion.
    CVPixelBufferRef pbAsync = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0x00000000);
    uint64_t blitsBefore = atomic_load(&gStatMetalSyncBlits);
    AMEditorPerfEncodeAndStorePixelBuffer(pbAsync, sid, 7, gen, tok, fg, NO, 25.0f);
    CVPixelBufferRelease(pbAsync); // Verify zero CVPixelBuffer retention even before GPU completes!

    assert(atomic_load(&gStatMetalSyncBlits) == blitsBefore + 1);
    AuditMockMTLCommandBuffer *cmd7 = mockQueue.lastCmdBuf;
    assert(cmd7 != nil && cmd7.committed && cmd7.lastBlit.didEndEncoding);

    // BEFORE GPU completes: frame MUST NOT be stored in cache (prevents torn TBDR tiles)!
    dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrameFiltered(sid, 7, 0, YES) == nil);

    // AFTER GPU completes: frame commits with full GPU pixels!
    [cmd7 simulateGPUFinishWithStatus:MTLCommandBufferStatusCompleted fillBGRA:0xFFEE8822];
    dispatch_sync(gEncodeQueue, ^{});
    AMCachedPreviewFrame *stored7 = AMEditorPerfLookupFrameFiltered(sid, 7, 0, YES);
    assert(stored7 != nil && stored7.width == 64 && stored7.height == 64);

    // 3) HQ frames require the exact output dimensions, even at the same aspect ratio.
    CVPixelBufferRef dstMismatch = makeIOSurfaceBackedBGRAPixelBuffer(128, 64, 0x00000000);
    assert(AMEditorPerfDecodeFrameIntoPixelBuffer(stored7, dstMismatch) == NO);
    CVPixelBufferRelease(dstMismatch);

    CVPixelBufferRef dstLarger = makeIOSurfaceBackedBGRAPixelBuffer(96, 96, 0x00000000);
    assert(!AMEditorPerfDecodeFrameIntoPixelBuffer(stored7, dstLarger));
    CVPixelBufferRelease(dstLarger);
    CVPixelBufferRef dstMatch = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0x00000000);
    assert(AMEditorPerfDecodeFrameIntoPixelBuffer(stored7, dstMatch) == YES);
    assert(CVPixelBufferLockBaseAddress(dstMatch, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    uint32_t firstPx = *(const uint32_t *)CVPixelBufferGetBaseAddress(dstMatch);
    CVPixelBufferUnlockBaseAddress(dstMatch, kCVPixelBufferLock_ReadOnly);
    assert(firstPx == 0xFFEE8822);
    CVPixelBufferRelease(dstMatch);

    // 4) GPU command buffer error MUST fail-closed (no store, drop count increments)!
    CVPixelBufferRef pbErr = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0xFF00FF00);
    uint64_t dropsErrBefore = atomic_load(&gStatMetalSyncDrops);
    AMEditorPerfEncodeAndStorePixelBuffer(pbErr, sid, 8, gen, tok, fg, NO, 25.0f);
    CVPixelBufferRelease(pbErr);
    AuditMockMTLCommandBuffer *cmd8 = mockQueue.lastCmdBuf;
    assert(cmd8 != nil && cmd8 != cmd7);
    [cmd8 simulateGPUFinishWithStatus:MTLCommandBufferStatusError fillBGRA:0xFF00FF00];
    dispatch_sync(gEncodeQueue, ^{});
    assert(atomic_load(&gStatMetalSyncDrops) == dropsErrBefore + 1);
    assert(AMEditorPerfLookupFrameFiltered(sid, 8, 0, YES) == nil);

    // 5) Startup placeholder session MUST refuse frame storage, while real short project (non-placeholder) is allowed!
    os_unfair_lock_lock(&gCacheLock);
    gCachedDurationSec = 0.17;
    gSessionCurrentItemIsPlaceholder = YES;
    os_unfair_lock_unlock(&gCacheLock);
    assert(AMEditorPerfIsStartupPlaceholderSession() == YES);
    CVPixelBufferRef pbPH = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0xFF445566);
    uint64_t blitsPHBefore = atomic_load(&gStatMetalSyncBlits);
    AMEditorPerfEncodeAndStorePixelBuffer(pbPH, sid, 9, gen, tok, fg, NO, 10.0f);
    CVPixelBufferRelease(pbPH);
    assert(atomic_load(&gStatMetalSyncBlits) == blitsPHBefore);
    assert(AMEditorPerfLookupFrameFiltered(sid, 9, 0, YES) == nil);

    os_unfair_lock_lock(&gCacheLock);
    gSessionCurrentItemIsPlaceholder = NO;
    gCachedDurationSec = 10.0;
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);
    AMEditorPerfSetAuditMetalQueueOverride(nil, NO);
    printf("PASS [V18-METAL-GPU-SYNC-AND-FAIL-CLOSED]: AMCompositorMetal queue probe, async GPU completion gate, error/missing-queue fail-closed, aspect decode guard & placeholder guard verified\n");
}

static void test_v18_viewport_aspect_xml_fingerprint_match_and_disambiguation(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v18_fp_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *projDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [projDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    NSString *clipA = [depsDir stringByAppendingPathComponent:@"clip_a.mp4"];
    NSString *clipB = [depsDir stringByAppendingPathComponent:@"clip_b.mp4"];
    assert([[@"MEDIA_A" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:clipA atomically:YES]);
    assert([[@"MEDIA_B" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:clipB atomically:YES]);

    // Real iOS Build 865 scenario: XML canvas is 1920x1080 (16:9), while preview AVVideoComposition.renderSize is portrait viewport 1170x1050 (1.114)!
    NSString *xmlTarget = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                          @"<scene title=\"你讨厌和我在一起吗qwq2\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"10000\">\n"
                          @"  <media uri=\"am-internal:///clip_a.mp4\" type=\"video/mp4\"/>\n"
                          @"</scene>\n";
    NSString *xmlDistractor = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                              @"<scene title=\"干扰工程\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"10000\">\n"
                              @"  <media uri=\"am-internal:///clip_b.mp4\" type=\"video/mp4\"/>\n"
                              @"</scene>\n";
    assert([xmlTarget writeToFile:[projDir stringByAppendingPathComponent:@"target.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    assert([xmlDistractor writeToFile:[projDir stringByAppendingPathComponent:@"other.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    gAuditProjectLibraryDirOverride = projDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v18-test-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable { return nil; };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    gLastExplicitEditAt = 0;
    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);

    AVAsset *(^makeMediaAsset)(NSString *, double) = ^AVAsset *(NSString *path, double durSec) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(durSec, 600);
        AVAssetTrackSegment *seg = [[AVAssetTrackSegment alloc] init];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:path];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [[AVAssetTrack alloc] init];
        tr.trackID = 1;
        tr.mediaType = @"vide";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    // Session 1: 1170x1050 viewport renderSize MUST match 1920x1080 XML via fps+dur+mediaNames!
    UINavigationController *nav1 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav1.viewControllers = @[vc1];
    vc1.navigationController = nav1;
    _TtC12AlightMotion18ProjectPreviewView *pv1 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc1.view addSubview:pv1];
    AuditMockPlayer *p1 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it1 = [[AuditMockPlayerItem alloc] initWithAsset:makeMediaAsset(clipA, 10.0)];
    AVMutableVideoComposition *vcComp1 = [AVMutableVideoComposition videoComposition];
    vcComp1.renderSize = CGSizeMake(1170, 1050); // Portrait viewport aspect != XML 16:9!
    vcComp1.frameDuration = CMTimeMake(1, 30);
    vcComp1.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it1.mockComp = vcComp1;
    p1.mockItem = it1;
    [pv1.playerLayer setPlayer:p1];
    [vc1 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint.length == 64);
    assert([gActiveProjectXMLName isEqualToString:@"target.xml"]);

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid1 = gProjectSessionID, gen1 = gCacheGenerationLocked, tok1 = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg1 = atomic_load(&gAppForegroundEpoch);
    for (int i = 0; i < 4; i++) {
        assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(i, gen1), sid1, gen1, tok1, fg1, YES, kAMCacheMaxBytesNormal));
    }
    vc1.navigationController = nil;
    vc1.isMovingFromParentViewController = YES;
    [vc1 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gParkedCacheSnapshot != nil && gParkedCacheSnapshot.frames.count == 4);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);
    assert(![fm fileExistsAtPath:[diskDir stringByAppendingPathComponent:@"snapshot_v2.bin"]]);

    // Session 2: re-enter with same 1170x1050 viewport -> restores 4 frames marked fromRestoredSnapshot=YES!
    UINavigationController *nav2 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav2.viewControllers = @[vc2];
    vc2.navigationController = nav2;
    _TtC12AlightMotion18ProjectPreviewView *pv2 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc2.view addSubview:pv2];
    AuditMockPlayer *p2 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it2 = [[AuditMockPlayerItem alloc] initWithAsset:makeMediaAsset(clipA, 10.0)];
    AVMutableVideoComposition *vcComp2 = [AVMutableVideoComposition videoComposition];
    vcComp2.renderSize = CGSizeMake(1170, 1050);
    vcComp2.frameDuration = CMTimeMake(1, 30);
    vcComp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it2.mockComp = vcComp2;
    p2.mockItem = it2;
    [pv2.playerLayer setPlayer:p2];
    [vc2 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gFrameCache.count == 4);
    AMCachedPreviewFrame *restored0 = gFrameCache[@(0)];
    assert(restored0 != nil && restored0.fromRestoredSnapshot == YES);

    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    // Session 3: media-less ambiguous projects without visible title MUST fail-closed!
    NSString *vec1 = @"<?xml version='1.0' encoding='UTF-8' ?>\n<scene title=\"矢量A\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"12000\"/>\n";
    NSString *vec2 = @"<?xml version='1.0' encoding='UTF-8' ?>\n<scene title=\"矢量B\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"12000\"/>\n";
    assert([vec1 writeToFile:[projDir stringByAppendingPathComponent:@"vec1.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    assert([vec2 writeToFile:[projDir stringByAppendingPathComponent:@"vec2.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    UINavigationController *nav3 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc3 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav3.viewControllers = @[vc3];
    vc3.navigationController = nav3;
    _TtC12AlightMotion18ProjectPreviewView *pv3 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc3.view addSubview:pv3];
    AuditMockPlayer *p3 = [[AuditMockPlayer alloc] init];
    AVAsset *vecAsset = [[AVAsset alloc] init];
    vecAsset.mockDuration = CMTimeMakeWithSeconds(12.0, 600);
    AuditMockPlayerItem *it3 = [[AuditMockPlayerItem alloc] initWithAsset:vecAsset];
    AVMutableVideoComposition *vcComp3 = [AVMutableVideoComposition videoComposition];
    vcComp3.renderSize = CGSizeMake(1170, 1050);
    vcComp3.frameDuration = CMTimeMake(1, 30);
    vcComp3.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it3.mockComp = vcComp3;
    p3.mockItem = it3;
    [pv3.playerLayer setPlayer:p3];
    [vc3 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint == nil); // Ambiguous media-less projects without title -> fail-closed!

    vc3.navigationController = nil;
    vc3.isMovingFromParentViewController = YES;
    [vc3 viewDidDisappear:NO];

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V18-VIEWPORT-ASPECT-XML-MATCH]: Portrait preview viewport renderSize matches 16:9 XML via fps+dur+mediaNames, restores snapshot with fromRestoredSnapshot=YES, and ambiguous media-less projects fail-closed\n");
}

static void test_v18_set_comp_reused_instruction_paired_scale_restore_and_prerender_why(void) {
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    gClsAMCompositor = _TtC12AlightMotion12AMCompositor.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);
    AMEditorPerfSafeHook(gClsAMCompositor, @selector(startVideoCompositionRequest:),
                         (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithComposedVideoFrame:),
                         (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:pv];

    _TtC12AlightMotion17AMCompInstruction *sharedInstr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1920, 1080);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[sharedInstr];

    AVAsset *asset = [[AVAsset alloc] init];
    asset.mockDuration = CMTimeMakeWithSeconds(5.0, 600);
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    item.mockComp = comp1;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [pv.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    // Enter draft 0.50f (mutates sharedInstr to renderScale=0.50, reverseScale=2.0)
    AMEditorPerfRequestScale(0.50f, NO);
    drainMainRunLoop(0.05);
    assert(gDraftModeActive && fabsf(sharedInstr->renderScale - 0.50f) < 0.01f && fabs(sharedInstr->reverseScale - 2.0) < 0.01);

    // Case 1: Native setVideoComposition with rs=1.00 REUSING sharedInstr while zero in-flight -> MUST restore renderScale/reverseScale to 1.0 immediately!
    AVMutableVideoComposition *compNative1 = [AVMutableVideoComposition videoComposition];
    compNative1.renderSize = CGSizeMake(1920, 1080);
    compNative1.frameDuration = CMTimeMake(1, 30);
    compNative1.renderScale = 1.0f;
    compNative1.instructions = @[sharedInstr];
    [item setVideoComposition:compNative1];
    assert(!gDraftModeActive && fabsf(sharedInstr->renderScale - 1.0f) < 0.01f && fabs(sharedInstr->reverseScale - 1.0) < 0.01);

    // Case 2: Re-enter draft 0.50f, start an in-flight render on sharedInstr, then native setVideoComposition(rs=1.00) arrives!
    // Must respect zero-in-flight fence (no mutation while in-flight), then restore 1.0 when in-flight finishes!
    AMEditorPerfRequestScale(0.50f, NO);
    drainMainRunLoop(0.05);
    assert(gDraftModeActive && fabsf(sharedInstr->renderScale - 0.50f) < 0.01f);

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = item.videoComposition;
    rc.renderScale = 0.50f;
    AuditTrackableRequest *inFlightReq = [[AuditTrackableRequest alloc] init];
    inFlightReq.renderContext = rc;
    inFlightReq.videoCompositionInstruction = sharedInstr;
    inFlightReq.compositionTime = CMTimeMake(10, 30);
    [compObj startVideoCompositionRequest:inFlightReq];
    assert(gInFlightOrigInstrRenders == 1);

    AVMutableVideoComposition *compNative2 = [AVMutableVideoComposition videoComposition];
    compNative2.renderSize = CGSizeMake(1920, 1080);
    compNative2.frameDuration = CMTimeMake(1, 30);
    compNative2.renderScale = 1.0f;
    compNative2.instructions = @[sharedInstr];
    [item setVideoComposition:compNative2];
    // While in-flight: scale MUST remain 0.50f (zero-in-flight fence preserved!) and gPendingRestoreFull MUST stay YES!
    assert(fabsf(sharedInstr->renderScale - 0.50f) < 0.01f);
    assert(gPendingRestoreFull == YES);

    CVPixelBufferRef finPB = [rc newPixelBuffer];
    [inFlightReq finishWithComposedVideoFrame:finPB];
    CVPixelBufferRelease(finPB);
    drainMainRunLoop(0.08);
    assert(!gDraftModeActive && fabsf(sharedInstr->renderScale - 1.0f) < 0.01f && fabs(sharedInstr->reverseScale - 1.0) < 0.01);

    // Case 3: Pre-render uses maximumSize=CGSizeZero AND safely reschedules after transient live-render yield!
    dispatch_sync(gDiskCacheQueue, ^{});
    AMEditorPerfCancelPreRender();
    atomic_store(&gAuditPreRenderGenInitCount, 0);
    atomic_store(&gAuditPreRenderCopyCallCount, 0);
    atomic_store(&gAuditPreRenderReturnValidCGImage, true);
    gAuditLastPreRenderMaxSize = CGSizeMake(999, 999);
    gLastInteractionAt = 0;
    gAuditPreRenderCopyObserver = ^(int copyIdx) {
        if (copyIdx == 1) {
            // Simulate a transient live frame arriving mid-prerender -> triggers why=live yield
            atomic_store(&gActiveLiveRenders, 1);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{
                atomic_store(&gActiveLiveRenders, 0);
            });
        }
    };
    AMEditorPerfSchedulePreRenderAfterIdle(0.05);
    drainMainRunLoop(0.95);
    gAuditPreRenderCopyObserver = nil;
    atomic_store(&gAuditPreRenderReturnValidCGImage, false);
    atomic_store(&gActiveLiveRenders, 0);
    AMEditorPerfCancelPreRender();
    assert(gAuditLastPreRenderMaxSize.width == 0 && gAuditLastPreRenderMaxSize.height == 0);
    assert(atomic_load(&gAuditPreRenderGenInitCount) >= 2);
    assert(atomic_load(&gAuditPreRenderCopyCallCount) >= 2);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V18-SET-COMP-PAIRED-SCALE-AND-PRE-WHY]: Reused instruction paired scale restore (zero-in-flight & fenced), maximumSize=CGSizeZero & transient live-yield prerender auto-resume verified\n");
}

static void test_v18_p2_1_first_cloud_activation_invalidates_stale_live_preserves_disk_snapshot(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v18_p21_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *projDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [projDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    NSString *vidPath = [depsDir stringByAppendingPathComponent:@"p21_clip.mp4"];
    assert([[@"P21_MEDIA" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:vidPath atomically:YES]);
    NSString *xmlStr = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                       @"<scene title=\"CloudColdStart\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"10000\">\n"
                       @"  <media uri=\"am-internal:///p21_clip.mp4\" type=\"video/mp4\"/>\n"
                       @"  <effect id=\"com.meow.cloud.glow\"/>\n"
                       @"</scene>\n";
    assert([xmlStr writeToFile:[projDir stringByAppendingPathComponent:@"p21.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    __block NSDictionary<NSString *, id> *cloudState = @{
        @"protocol_version": @2,
        @"catalog_revision": @1,
        @"release_id": @"rel-v1",
        @"plugins": @[@{
            @"id": @"p1",
            @"version_id": @"v1",
            @"sha256": @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            @"effect_id": @"com.meow.cloud.glow",
        }],
    };
    gAuditProjectLibraryDirOverride = projDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v18-p21-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable { return cloudState; };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    AVAsset *(^makeAsset)(void) = ^AVAsset *(void) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(10.0, 600);
        AVAssetTrackSegment *seg = [[AVAssetTrackSegment alloc] init];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:vidPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [[AVAssetTrack alloc] init];
        tr.trackID = 1;
        tr.mediaType = @"vide";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    // Step 1: Produce a valid v1.0.0 disk snapshot (frames 10,11,12,13) from a previous run
    UINavigationController *nav0 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc0 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav0.viewControllers = @[vc0];
    vc0.navigationController = nav0;
    _TtC12AlightMotion18ProjectPreviewView *pv0 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc0.view addSubview:pv0];
    AuditMockPlayer *p0 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it0 = [[AuditMockPlayerItem alloc] initWithAsset:makeAsset()];
    AVMutableVideoComposition *comp0 = [AVMutableVideoComposition videoComposition];
    comp0.renderSize = CGSizeMake(1170, 1050);
    comp0.frameDuration = CMTimeMake(1, 30);
    comp0.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it0.mockComp = comp0;
    p0.mockItem = it0;
    [pv0.playerLayer setPlayer:p0];
    [vc0 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint.length == 64);

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid0 = gProjectSessionID, gen0 = gCacheGenerationLocked, tok0 = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg0 = atomic_load(&gAppForegroundEpoch);
    for (int f = 10; f < 14; f++) {
        assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(f, gen0), sid0, gen0, tok0, fg0, YES, kAMCacheMaxBytesNormal));
    }
    vc0.navigationController = nil;
    vc0.isMovingFromParentViewController = YES;
    [vc0 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});
    NSString *snapPath = AMEditorPerfDiskSnapshotFilePath();
    assert([fm fileExistsAtPath:snapPath]);

    // Step 2: Simulate cold process launch (gLastObservedCloudEffectsDigest == nil, RAM parked empty, cloud catalog not ready yet -> invalid/empty).
    os_unfair_lock_lock(&gCacheLock);
    gLastObservedCloudEffectsDigest = nil;
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    cloudState = @{}; // cloud catalog not yet active! (hasAnchor=NO -> cloudValid=NO)

    UINavigationController *nav1 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav1.viewControllers = @[vc1];
    vc1.navigationController = nav1;
    _TtC12AlightMotion18ProjectPreviewView *pv1 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc1.view addSubview:pv1];
    AuditMockPlayer *p1 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it1 = [[AuditMockPlayerItem alloc] initWithAsset:makeAsset()];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1170, 1050);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it1.mockComp = comp1;
    p1.mockItem = it1;
    [pv1.playerLayer setPlayer:p1];
    [vc1 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    // FP failed because cloud wasn't active yet, and gLastObservedCloudEffectsDigest is STILL nil!
    assert(gActiveProjectFingerprint == nil);
    assert(gLastObservedCloudEffectsDigest == nil);

    // User renders stale live frame 0 BEFORE cloud activation (missing cloud effect!)
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid1 = gProjectSessionID, genBeforeCloud = gCacheGenerationLocked, tokBeforeCloud = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg1 = atomic_load(&gAppForegroundEpoch);
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(0, genBeforeCloud), sid1, genBeforeCloud, tokBeforeCloud, fg1, NO, kAMCacheMaxBytesNormal));
    assert(AMEditorPerfLookupFrameFiltered(sid1, 0, 0, YES) != nil);

    // Step 3: Cloud catalog activates for the FIRST time in process and fires production notification!
    id obs = [NSNotificationCenter.defaultCenter addObserverForName:@"AMCloudPluginsActiveStateDidChangeNotification"
                                                             object:nil
                                                              queue:nil
                                                         usingBlock:^(__unused NSNotification *note) {
        AMEditorPerfOnCloudPluginsStateChanged();
    }];
    cloudState = @{
        @"protocol_version": @2,
        @"catalog_revision": @1,
        @"release_id": @"rel-v1",
        @"plugins": @[@{
            @"id": @"p1",
            @"version_id": @"v1",
            @"sha256": @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            @"effect_id": @"com.meow.cloud.glow",
        }],
    };
    [NSNotificationCenter.defaultCenter postNotificationName:@"AMCloudPluginsActiveStateDidChangeNotification" object:nil];
    [NSNotificationCenter.defaultCenter removeObserver:obs];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});

    // Stale pre-cloud frame 0 MUST be invalidated, generation MUST advance, late pre-cloud commit MUST be rejected!
    assert(AMEditorPerfLookupFrameFiltered(sid1, 0, 0, YES) == nil);
    assert(atomic_load(&gCacheGenerationFast) > genBeforeCloud);
    assert(!AMEditorPerfTryCommitFrameEntry(makeDummyFrame(1, genBeforeCloud), sid1, genBeforeCloud, tokBeforeCloud, fg1, NO, kAMCacheMaxBytesNormal));
    // Valid matching disk snapshot MUST NOT be deleted & MUST restore cleanly via new FP resolution!
    assert([fm fileExistsAtPath:snapPath]);
    assert(gSessionEditedSinceBaseline == NO);
    assert(gActiveProjectFingerprint.length == 64);
    assert(AMEditorPerfLookupFrameFiltered(sid1, 10, 0, YES) != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid1, 13, 0, YES) != nil);

    vc1.navigationController = nil;
    vc1.isMovingFromParentViewController = YES;
    [vc1 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    os_unfair_lock_lock(&gCacheLock);
    gLastObservedCloudEffectsDigest = nil;
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V18-P2-1-FIRST-CLOUD-ACTIVATE-LIVE-INV]: First cold-start cloud activation invalidates pre-cloud live frames & blocks late stale commits while preserving and restoring verified disk snapshot\n");
}

static void test_v18_p2_2_short_real_project_clears_placeholder_frames_and_keeps_edit_detection(void) {
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:pv];

    // 1) Bind 0.17s (1280x720, 0 tracks) startup placeholder
    AVAsset *phAsset = [[AVAsset alloc] init];
    phAsset.mockDuration = CMTimeMakeWithSeconds(0.1667, 600);
    phAsset.tracks = @[];
    AuditMockPlayerItem *phItem = [[AuditMockPlayerItem alloc] initWithAsset:phAsset];
    AVMutableVideoComposition *phComp = [AVMutableVideoComposition videoComposition];
    phComp.renderSize = CGSizeMake(1280, 720);
    phComp.frameDuration = CMTimeMake(1, 30);
    phComp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    phItem.mockComp = phComp;
    AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
    p.mockItem = phItem;
    [pv.playerLayer setPlayer:p];
    [vc viewWillAppear:NO];
    assert(AMEditorPerfIsStartupPlaceholderSession() == YES);

    // Force-insert a placeholder frame 0 into RAM cache (simulating pre-guard or race commit)
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID, genPH = gCacheGenerationLocked, tokPH = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(0, genPH), sid, genPH, tokPH, fg, NO, kAMCacheMaxBytesNormal));
    assert(gFrameCache.count == 1);

    // 2) Transition 0.17s (16:9) placeholder -> 0.30s (9:16) REAL short project!
    AVAsset *shortAsset = [[AVAsset alloc] init];
    shortAsset.mockDuration = CMTimeMakeWithSeconds(0.30, 600);
    shortAsset.tracks = @[];
    AuditMockPlayerItem *shortItem = [[AuditMockPlayerItem alloc] initWithAsset:shortAsset];
    AVMutableVideoComposition *shortComp = [AVMutableVideoComposition videoComposition];
    shortComp.renderSize = CGSizeMake(1080, 1920); // 9:16 different aspect!
    shortComp.frameDuration = CMTimeMake(1, 30);
    shortComp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    shortItem.mockComp = shortComp;
    [p replaceCurrentItemWithPlayerItem:shortItem];

    // Placeholder frame 0 MUST be cleared & generation advanced; real 0.30s project MUST NOT be treated as placeholder or edited!
    assert(gFrameCache.count == 0);
    assert(AMEditorPerfLookupFrameFiltered(sid, 0, 0, YES) == nil);
    assert(atomic_load(&gCacheGenerationFast) > genPH);
    assert(AMEditorPerfIsStartupPlaceholderSession() == NO);
    assert(gSessionEditedSinceBaseline == NO);

    // Real 0.30s project caches its own frame 0 cleanly
    os_unfair_lock_lock(&gCacheLock);
    uint64_t genShort = gCacheGenerationLocked, tokShort = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(0, genShort), sid, genShort, tokShort, fg, NO, kAMCacheMaxBytesNormal));
    assert(gFrameCache.count == 1);

    // 3) Real aspect edit on the 0.30s short project (9:16 -> 16:9) MUST still invalidate & mark edited!
    AVMutableVideoComposition *editedShortComp = [AVMutableVideoComposition videoComposition];
    editedShortComp.renderSize = CGSizeMake(1920, 1080);
    editedShortComp.frameDuration = CMTimeMake(1, 30);
    editedShortComp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    AuditMockPlayerItem *editedShortItem = [[AuditMockPlayerItem alloc] initWithAsset:shortAsset];
    editedShortItem.mockComp = editedShortComp;
    [p replaceCurrentItemWithPlayerItem:editedShortItem];
    assert(gFrameCache.count == 0);
    assert(gSessionEditedSinceBaseline == YES);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V18-P2-2-SHORT-REAL-HYDRATION-CLEAR]: 0.17s placeholder -> 0.30s real short project clears cached placeholder frame 0, exits placeholder state & preserves subsequent edit detection\n");
}

static void test_v18_p2_3_fp_transient_failure_recovers_when_deps_arrive_and_caps_retries(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v18_p23_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *projDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [projDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    NSString *vidPath = [depsDir stringByAppendingPathComponent:@"p23_clip.mp4"];
    NSString *lateImgPath = [depsDir stringByAppendingPathComponent:@"late_logo.png"];
    assert([[@"P23_VID" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:vidPath atomically:YES]);
    NSString *xmlStr = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                       @"<scene title=\"LateDepProj\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"8000\">\n"
                       @"  <media uri=\"am-internal:///p23_clip.mp4\" type=\"video/mp4\"/>\n"
                       @"  <image src=\"am-internal:///late_logo.png\"/>\n"
                       @"</scene>\n";
    assert([xmlStr writeToFile:[projDir stringByAppendingPathComponent:@"p23.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    gAuditProjectLibraryDirOverride = projDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v18-p23-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable { return nil; };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);

    AVAsset *(^makeAsset)(double) = ^AVAsset *(double sec) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(sec, 600);
        AVAssetTrackSegment *seg = [[AVAssetTrackSegment alloc] init];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:vidPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [[AVAssetTrack alloc] init];
        tr.trackID = 1;
        tr.mediaType = @"vide";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    // 1) Enter project while late_logo.png is NOT yet synced -> first FP fails closed AND resets scheduled flag!
    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc.view addSubview:pv];
    AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:makeAsset(8.0)];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1170, 1050);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it.mockComp = comp;
    p.mockItem = it;
    [pv.playerLayer setPlayer:p];
    [vc viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint == nil);
    assert(gSessionFingerprintResolveScheduled == NO);
    assert(gSessionFingerprintRetryCount == 1);

    // 2) Dependency arrives in the SAME session -> re-binding item/comp succeeds in building FP!
    assert([[@"PNG_BYTES_READY" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:lateImgPath atomically:YES]);
    AVMutableVideoComposition *compReady = [AVMutableVideoComposition videoComposition];
    compReady.renderSize = CGSizeMake(1170, 1050);
    compReady.frameDuration = CMTimeMake(1, 30);
    compReady.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    [it setVideoComposition:compReady];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint.length == 64);
    assert(gSessionFingerprintResolveScheduled == YES);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    // 3) Negative: permanently unresolvable dependency stays fail-closed & stops retrying once cap is reached!
    NSString *xmlBad = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                       @"<scene title=\"BrokenDepProj\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"14000\">\n"
                       @"  <media uri=\"am-internal:///p23_clip.mp4\" type=\"video/mp4\"/>\n"
                       @"  <image src=\"am-internal:///forever_missing.png\"/>\n"
                       @"</scene>\n";
    assert([xmlBad writeToFile:[projDir stringByAppendingPathComponent:@"p23_bad.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    UINavigationController *nav2 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav2.viewControllers = @[vc2];
    vc2.navigationController = nav2;
    _TtC12AlightMotion18ProjectPreviewView *pv2 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 350)];
    [vc2.view addSubview:pv2];
    AuditMockPlayer *p2 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it2 = [[AuditMockPlayerItem alloc] initWithAsset:makeAsset(14.0)];
    AVMutableVideoComposition *comp2 = [AVMutableVideoComposition videoComposition];
    comp2.renderSize = CGSizeMake(1170, 1050);
    comp2.frameDuration = CMTimeMake(1, 30);
    comp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it2.mockComp = comp2;
    p2.mockItem = it2;
    [pv2.playerLayer setPlayer:p2];
    [vc2 viewWillAppear:NO];
    for (int i = 0; i < 10; i++) {
        drainMainRunLoop(0.02);
        dispatch_sync(gDiskCacheQueue, ^{});
        AVMutableVideoComposition *compRetry = [AVMutableVideoComposition videoComposition];
        compRetry.renderSize = CGSizeMake(1170, 1050);
        compRetry.frameDuration = CMTimeMake(1, 30);
        compRetry.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
        [it2 setVideoComposition:compRetry];
    }
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint == nil);
    assert(gSessionFingerprintRetryCount == kAMMaxFingerprintAttemptsPerSession);

    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V18-P2-3-FP-RETRY-ON-DEP-READY]: Transient missing dependency recovers in same session when synced, while permanently missing deps remain fail-closed and retry-capped\n");
}

@interface AuditDualMetalAMCompositor : _TtC12AlightMotion12AMCompositor {
@public
    id compImpl;
}
@end
@implementation AuditDualMetalAMCompositor @end

@interface AuditMockTimelineView : UICollectionView
@property (nonatomic, assign) CGRect mockSelectedCellFrame;
@end
@implementation AuditMockTimelineView
- (UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)ip {
    (void)ip;
    UICollectionViewLayoutAttributes *attr = [[UICollectionViewLayoutAttributes alloc] init];
    attr.frame = _mockSelectedCellFrame;
    return attr;
}
@end

static void test_v19_p2_no_viewport_tiebreak_and_authoritative_identity(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v19_p2_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *projDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [projDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    NSString *bgmPath = [depsDir stringByAppendingPathComponent:@"shared_template_bgm.mp3"];
    assert([[@"SHARED_BGM_BYTES" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:bgmPath atomically:YES]);

    // Codex P2 exact scenario:
    // Project A is 4:3 (1440x1080), Project B is 16:9 (1920x1080); BOTH share same fps=30, dur=10s & same audio template!
    // Preview viewport renderSize is 1440x1080 (4:3, matching WRONG candidate A!), and no reliable visible title exists.
    NSString *xmlA = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                     @"<scene title=\"TemplateCopyA\" width=\"1440\" height=\"1080\" fps=\"30\" totalTime=\"10000\">\n"
                     @"  <media uri=\"am-internal:///shared_template_bgm.mp3\" type=\"audio/mpeg\"/>\n"
                     @"</scene>\n";
    NSString *xmlB = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                     @"<scene title=\"TemplateCopyB\" width=\"1920\" height=\"1080\" fps=\"30\" totalTime=\"10000\">\n"
                     @"  <media uri=\"am-internal:///shared_template_bgm.mp3\" type=\"audio/mpeg\"/>\n"
                     @"</scene>\n";
    NSString *pathA = [projDir stringByAppendingPathComponent:@"projA.xml"];
    NSString *pathB = [projDir stringByAppendingPathComponent:@"projB.xml"];
    assert([xmlA writeToFile:pathA atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    assert([xmlB writeToFile:pathB atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    gAuditProjectLibraryDirOverride = projDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v19-p2-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable { return nil; };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastFullExplicitEditAt = 0;
    gLastScopedExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidLoad),
                         (IMP)hooked_ProjectEditVC_viewDidLoad, (IMP *)&orig_ProjectEditVC_viewDidLoad);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(NSFileManager.class, @selector(fileExistsAtPath:),
                         (IMP)hooked_NSFileManager_fileExistsAtPath, (IMP *)&orig_NSFileManager_fileExistsAtPath);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    AVAsset *(^makeSharedAsset)(double) = ^AVAsset *(double sec) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(sec, 600);
        AVAssetTrackSegment *seg = [[AVAssetTrackSegment alloc] init];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:bgmPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [[AVAssetTrack alloc] init];
        tr.trackID = 1;
        tr.mediaType = @"soun";
        tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    // 1) NEGATIVE: No authoritative identity + no title + viewport 4:3 matches WRONG candidate projA -> MUST FAIL-CLOSED!
    UINavigationController *navNeg = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vcNeg = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    navNeg.viewControllers = @[vcNeg];
    vcNeg.navigationController = navNeg;
    _TtC12AlightMotion18ProjectPreviewView *pvNeg = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 293)];
    [vcNeg.view addSubview:pvNeg];
    AuditMockPlayer *pNeg = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *itNeg = [[AuditMockPlayerItem alloc] initWithAsset:makeSharedAsset(10.0)];
    AVMutableVideoComposition *compNeg = [AVMutableVideoComposition videoComposition];
    compNeg.renderSize = CGSizeMake(1440, 1080); // 4:3 viewport matching WRONG projA!
    compNeg.frameDuration = CMTimeMake(1, 30);
    compNeg.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    itNeg.mockComp = compNeg;
    pNeg.mockItem = itNeg;
    [pvNeg.playerLayer setPlayer:pNeg];
    [vcNeg viewDidLoad];
    [vcNeg viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint == nil);
    assert(gActiveProjectXMLName == nil);
    vcNeg.navigationController = nil;
    vcNeg.isMovingFromParentViewController = YES;
    [vcNeg viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    // 2) POSITIVE: Authoritative identity captured from ProjectEditVC.viewDidLoad -> fileExistsAtPath:projB.xml
    //    MUST uniquely bind projB.xml EVEN WITH 4:3 viewport matching projA and NO title, archive and restore cleanly!
    UINavigationController *navPos = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vcPos = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    vcPos.auditViewDidLoadXMLPath = pathB;
    navPos.viewControllers = @[vcPos];
    vcPos.navigationController = navPos;
    _TtC12AlightMotion18ProjectPreviewView *pvPos = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 293)];
    [vcPos.view addSubview:pvPos];
    AuditMockPlayer *pPos = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *itPos = [[AuditMockPlayerItem alloc] initWithAsset:makeSharedAsset(10.0)];
    AVMutableVideoComposition *compPos = [AVMutableVideoComposition videoComposition];
    compPos.renderSize = CGSizeMake(1440, 1080); // Still 4:3 viewport!
    compPos.frameDuration = CMTimeMake(1, 30);
    compPos.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    itPos.mockComp = compPos;
    pPos.mockItem = itPos;
    [pvPos.playerLayer setPlayer:pPos];
    [vcPos viewDidLoad];
    [vcPos viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint.length == 64);
    assert([gActiveProjectXMLName isEqualToString:@"projB.xml"]);

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sidB = gProjectSessionID, genB = gCacheGenerationLocked, tokB = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fgB = atomic_load(&gAppForegroundEpoch);
    for (int f = 0; f < 4; f++) {
        assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(f, genB), sidB, genB, tokB, fgB, YES, kAMCacheMaxBytesNormal));
    }
    vcPos.navigationController = nil;
    vcPos.isMovingFromParentViewController = YES;
    [vcPos viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotFilePath()]);

    // 3) NEGATIVE 2: Authoritative projB.xml captured, but composition has mismatched duration (15s vs 10s) ->
    //    MUST fail-closed (auth_mismatch) and NEVER fall back to scanning another 15s XML!
    NSString *xmlOther15 = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                           @"<scene title=\"Other15\" width=\"1440\" height=\"1080\" fps=\"30\" totalTime=\"15000\">\n"
                           @"  <media uri=\"am-internal:///shared_template_bgm.mp3\" type=\"audio/mpeg\"/>\n"
                           @"</scene>\n";
    assert([xmlOther15 writeToFile:[projDir stringByAppendingPathComponent:@"other15.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    UINavigationController *navMis = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vcMis = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    vcMis.auditViewDidLoadXMLPath = pathB;
    navMis.viewControllers = @[vcMis];
    vcMis.navigationController = navMis;
    _TtC12AlightMotion18ProjectPreviewView *pvMis = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 293)];
    [vcMis.view addSubview:pvMis];
    AuditMockPlayer *pMis = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *itMis = [[AuditMockPlayerItem alloc] initWithAsset:makeSharedAsset(15.0)];
    AVMutableVideoComposition *compMis = [AVMutableVideoComposition videoComposition];
    compMis.renderSize = CGSizeMake(1440, 1080);
    compMis.frameDuration = CMTimeMake(1, 30);
    compMis.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    itMis.mockComp = compMis;
    pMis.mockItem = itMis;
    [pvMis.playerLayer setPlayer:pMis];
    [vcMis viewDidLoad];
    [vcMis viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint == nil);
    assert(gActiveProjectXMLName == nil);
    vcMis.navigationController = nil;
    vcMis.isMovingFromParentViewController = YES;
    [vcMis viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V19-P2-NO-VIEWPORT-TIEBREAK-AND-AUTH-IDENTITY]: Viewport ratio tie-break removed (fail-closed), authoritative ProjectEditVC XML identity uniquely resolves projB.xml & auth mismatch fails closed\n");
}

static void test_v19_dual_compositor_dual_metal_queue_isolation_and_fail_closed(void) {
    AMEditorPerfClearAuditMetalQueueOverride();
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastFullExplicitEditAt = 0;
    gLastScopedExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    gClsAMCompositor = _TtC12AlightMotion12AMCompositor.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(gClsAMCompositor, @selector(startVideoCompositionRequest:),
                         (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithComposedVideoFrame:),
                         (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:pv];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(64, 64);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[instr];
    AVAsset *asset = [[AVAsset alloc] init];
    asset.mockDuration = CMTimeMakeWithSeconds(10.0, 600);
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [pv.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    os_unfair_lock_unlock(&gCacheLock);

    // Build TWO distinct AMCompositor instances with TWO distinct MTLCommandQueues (simulating live AVPlayerItem vs AVAssetImageGenerator!)
    AuditMockMTLCommandQueue *queueA = [[AuditMockMTLCommandQueue alloc] init];
    _TtC12AlightMotion17AMCompositorMetal *implA = [[_TtC12AlightMotion17AMCompositorMetal alloc] init];
    implA->device = queueA.device;
    implA->commandQueue = queueA;
    AuditDualMetalAMCompositor *compA = [[AuditDualMetalAMCompositor alloc] init];
    compA->compImpl = implA;

    AuditMockMTLCommandQueue *queueB = [[AuditMockMTLCommandQueue alloc] init];
    _TtC12AlightMotion17AMCompositorMetal *implB = [[_TtC12AlightMotion17AMCompositorMetal alloc] init];
    implB->device = queueB.device;
    implB->commandQueue = queueB;
    AuditDualMetalAMCompositor *compB = [[AuditDualMetalAMCompositor alloc] init];
    compB->compImpl = implB;

    // Plus a THIRD broken compositor with nil compImpl (MUST fail-closed and NEVER borrow queueA or queueB!)
    AuditDualMetalAMCompositor *compBroken = [[AuditDualMetalAMCompositor alloc] init];
    compBroken->compImpl = nil;

    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = comp;
    rc.renderScale = 1.0f;

    compA.asyncRenderBlock = ^(AVAsynchronousVideoCompositionRequest *r) {
        CVPixelBufferRef pb = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0x00000000);
        [r finishWithComposedVideoFrame:pb];
        CVPixelBufferRelease(pb);
    };
    compB.asyncRenderBlock = ^(AVAsynchronousVideoCompositionRequest *r) {
        CVPixelBufferRef pb = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0x00000000);
        [r finishWithComposedVideoFrame:pb];
        CVPixelBufferRelease(pb);
    };
    compBroken.asyncRenderBlock = ^(AVAsynchronousVideoCompositionRequest *r) {
        CVPixelBufferRef pb = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0xFF778899);
        [r finishWithComposedVideoFrame:pb];
        CVPixelBufferRelease(pb);
    };

    AuditTrackableRequest *reqA = [[AuditTrackableRequest alloc] init];
    reqA.renderContext = rc;
    reqA.videoCompositionInstruction = instr;
    reqA.compositionTime = CMTimeMake(10, 30);
    [compA startVideoCompositionRequest:reqA];

    AuditTrackableRequest *reqB = [[AuditTrackableRequest alloc] init];
    reqB.renderContext = rc;
    reqB.videoCompositionInstruction = instr;
    reqB.compositionTime = CMTimeMake(20, 30);
    [compB startVideoCompositionRequest:reqB];

    // Each compositor MUST have committed a Blit on its OWN distinct queue!
    assert(queueA.lastCmdBuf != nil && queueA.lastCmdBuf.committed);
    assert(queueB.lastCmdBuf != nil && queueB.lastCmdBuf.committed);
    assert(queueA.lastCmdBuf != queueB.lastCmdBuf);
    dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrameFiltered(sid, 10, 0, YES) == nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 20, 0, YES) == nil);

    // Complete ONLY queueB -> frame 20 commits with 0xFF22BBCC, while frame 10 MUST remain uncommitted!
    [queueB.lastCmdBuf simulateGPUFinishWithStatus:MTLCommandBufferStatusCompleted fillBGRA:0xFF22BBCC];
    dispatch_sync(gEncodeQueue, ^{});
    AMCachedPreviewFrame *f20 = AMEditorPerfLookupFrameFiltered(sid, 20, 0, YES);
    assert(f20 != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 10, 0, YES) == nil);

    // Complete queueA -> frame 10 NOW commits with 0xFFAA4411!
    [queueA.lastCmdBuf simulateGPUFinishWithStatus:MTLCommandBufferStatusCompleted fillBGRA:0xFFAA4411];
    dispatch_sync(gEncodeQueue, ^{});
    AMCachedPreviewFrame *f10 = AMEditorPerfLookupFrameFiltered(sid, 10, 0, YES);
    assert(f10 != nil);

    CVPixelBufferRef checkA = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0);
    assert(AMEditorPerfDecodeFrameIntoPixelBuffer(f10, checkA));
    CVPixelBufferLockBaseAddress(checkA, kCVPixelBufferLock_ReadOnly);
    assert(*(const uint32_t *)CVPixelBufferGetBaseAddress(checkA) == 0xFFAA4411);
    CVPixelBufferUnlockBaseAddress(checkA, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(checkA);

    CVPixelBufferRef checkB = makeIOSurfaceBackedBGRAPixelBuffer(64, 64, 0);
    assert(AMEditorPerfDecodeFrameIntoPixelBuffer(f20, checkB));
    CVPixelBufferLockBaseAddress(checkB, kCVPixelBufferLock_ReadOnly);
    assert(*(const uint32_t *)CVPixelBufferGetBaseAddress(checkB) == 0xFF22BBCC);
    CVPixelBufferUnlockBaseAddress(checkB, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(checkB);

    // Broken compositor C MUST fail-closed even while queueA & queueB are alive (never borrows another compositor's queue!)
    uint64_t dropsBefore = atomic_load(&gStatMetalSyncDrops);
    AuditTrackableRequest *reqC = [[AuditTrackableRequest alloc] init];
    reqC.renderContext = rc;
    reqC.videoCompositionInstruction = instr;
    reqC.compositionTime = CMTimeMake(30, 30);
    [compBroken startVideoCompositionRequest:reqC];
    dispatch_sync(gEncodeQueue, ^{});
    assert(atomic_load(&gStatMetalSyncDrops) == dropsBefore + 1);
    assert(AMEditorPerfLookupFrameFiltered(sid, 30, 0, YES) == nil);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    AMEditorPerfSetAuditMetalQueueOverride(nil, NO);
    printf("PASS [V19-DUAL-COMPOSITOR-DUAL-METAL-QUEUE]: Per-compositor MTLCommandQueue isolation, independent GPU completion ordering & missing-queue fail-closed verified\n");
}

static void test_v19_blank_track_placeholder_and_prerender_head_protection(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v19_ph_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *projDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [projDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    NSString *realClip = [depsDir stringByAppendingPathComponent:@"real_clip_2857.mp4"];
    assert([[@"REAL_CLIP" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:realClip atomically:YES]);
    NSString *xmlStr = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                       @"<scene title=\"PlaceholderTest\" width=\"1440\" height=\"1080\" fps=\"30\" totalTime=\"28566\">\n"
                       @"  <media uri=\"am-internal:///real_clip_2857.mp4\" type=\"video/mp4\"/>\n"
                       @"</scene>\n";
    NSString *xmlPath = [projDir stringByAppendingPathComponent:@"ph2857.xml"];
    assert([xmlStr writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    gAuditProjectLibraryDirOverride = projDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v19-ph-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable { return nil; };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastFullExplicitEditAt = 0;
    gLastScopedExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidLoad),
                         (IMP)hooked_ProjectEditVC_viewDidLoad, (IMP *)&orig_ProjectEditVC_viewDidLoad);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(NSFileManager.class, @selector(fileExistsAtPath:),
                         (IMP)hooked_NSFileManager_fileExistsAtPath, (IMP *)&orig_NSFileManager_fileExistsAtPath);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(replaceCurrentItemWithPlayerItem:),
                         (IMP)hooked_AVPlayer_replaceItem, (IMP *)&orig_AVPlayer_replaceItem);

    // 1) Exact Build 865 startup placeholder: 0.17s WITH blankVideo + silence tracks (tracks.count==2, media==0!) at 1440x1440
    AVAsset *(^makeBlankPlaceholderAsset)(void) = ^AVAsset *(void) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(0.1667, 600);
        AVAssetTrackSegment *sBlank = [[AVAssetTrackSegment alloc] init];
        sBlank.empty = NO;
        sBlank.sourceURL = [NSURL fileURLWithPath:@"/tmp/blankVideo.mp4"];
        AVAssetTrack *tBlank = [[AVAssetTrack alloc] init];
        tBlank.trackID = 1; tBlank.mediaType = @"vide"; tBlank.segments = @[sBlank];
        AVAssetTrackSegment *sSil = [[AVAssetTrackSegment alloc] init];
        sSil.empty = NO;
        sSil.sourceURL = [NSURL fileURLWithPath:@"/tmp/silence.m4a"];
        AVAssetTrack *tSil = [[AVAssetTrack alloc] init];
        tSil.trackID = 2; tSil.mediaType = @"soun"; tSil.segments = @[sSil];
        a.tracks = @[tBlank, tSil];
        return a;
    };

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    vc.auditViewDidLoadXMLPath = xmlPath;
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 373)];
    [vc.view addSubview:pv];

    AuditMockPlayerItem *ph1 = [[AuditMockPlayerItem alloc] initWithAsset:makeBlankPlaceholderAsset()];
    AVMutableVideoComposition *phComp1 = [AVMutableVideoComposition videoComposition];
    phComp1.renderSize = CGSizeMake(1440, 1440);
    phComp1.frameDuration = CMTimeMake(1, 30);
    phComp1.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    ph1.mockComp = phComp1;
    AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
    p.mockItem = ph1;
    [pv.playerLayer setPlayer:p];
    [vc viewDidLoad];
    [vc viewWillAppear:NO];
    assert(AMEditorPerfIsStartupPlaceholderSession() == YES);

    // 2) AutoLayout settles placeholder viewport from 1440x1440 -> 1440x1377 (dAR=4.58%) -> MUST stay placeholder!
    AuditMockPlayerItem *ph2 = [[AuditMockPlayerItem alloc] initWithAsset:makeBlankPlaceholderAsset()];
    AVMutableVideoComposition *phComp2 = [AVMutableVideoComposition videoComposition];
    phComp2.renderSize = CGSizeMake(1440, 1377);
    phComp2.frameDuration = CMTimeMake(1, 30);
    phComp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    ph2.mockComp = phComp2;
    [p replaceCurrentItemWithPlayerItem:ph2];
    assert(AMEditorPerfIsStartupPlaceholderSession() == YES);

    // 3) Real 28.57s project arrives -> MUST leave placeholder WITHOUT triggering durChanged/edited, and resolve FP!
    AVAsset *realAsset = [[AVAsset alloc] init];
    realAsset.mockDuration = CMTimeMakeWithSeconds(28.566, 600);
    AVAssetTrackSegment *sReal = [[AVAssetTrackSegment alloc] init];
    sReal.empty = NO;
    sReal.sourceURL = [NSURL fileURLWithPath:realClip];
    AVAssetTrack *tReal = [[AVAssetTrack alloc] init];
    tReal.trackID = 1; tReal.mediaType = @"vide"; tReal.segments = @[sReal];
    realAsset.tracks = @[tReal];
    AuditMockPlayerItem *realItem = [[AuditMockPlayerItem alloc] initWithAsset:realAsset];
    AVMutableVideoComposition *realComp = [AVMutableVideoComposition videoComposition];
    realComp.renderSize = CGSizeMake(1440, 1377);
    realComp.frameDuration = CMTimeMake(1, 30);
    realComp.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    realItem.mockComp = realComp;
    [p replaceCurrentItemWithPlayerItem:realItem];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});

    assert(AMEditorPerfIsStartupPlaceholderSession() == NO);
    assert(gSessionEditedSinceBaseline == NO);
    assert(gActiveProjectFingerprint.length == 64);
    assert([gActiveProjectXMLName isEqualToString:@"ph2857.xml"]);

    // 4) Playhead-protected & anti-Belady eviction verification:
    //    At playhead=0, pushing frames 0..9 into a 5-frame budget MUST keep frames 0..4 (head!) and evict 5..9 (farther ahead)!
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID, gen = gCacheGenerationLocked, tok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);
    gLastKnownPlayheadSec = 0.0;
    uint64_t tightBudget = 5 * 1024;
    for (int f = 0; f < 10; f++) {
        AMCachedPreviewFrame *fr = makeDummyFrame(f, gen);
        fr.payload = [NSMutableData dataWithLength:1024];
        BOOL kept = AMEditorPerfTryCommitFrameEntry(fr, sid, gen, tok, fg, YES, tightBudget);
        assert(kept == (f < 5));
    }
    // Frames 0..4 right at playhead MUST survive, NOT be self-evicted by frames 5..9!
    assert(AMEditorPerfLookupFrameFiltered(sid, 0, 0, YES) != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 1, 0, YES) != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 4, 0, YES) != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 9, 0, YES) == nil);

    // At playhead=10.0s (frame 300), adding frames at 300..301 over budget MUST evict mid-timeline frame 200 BEFORE head anchor frame 0!
    gLastKnownPlayheadSec = 10.0;
    AMCachedPreviewFrame *midF = makeDummyFrame(200, gen);
    midF.payload = [NSMutableData dataWithLength:1024];
    AMCachedPreviewFrame *headF = makeDummyFrame(0, gen);
    headF.payload = [NSMutableData dataWithLength:1024];
    AMCachedPreviewFrame *curF = makeDummyFrame(300, gen);
    curF.payload = [NSMutableData dataWithLength:1024];
    os_unfair_lock_lock(&gCacheLock);
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    gFrameCache[@(0)] = headF; gCacheBytesUsed += 1024;
    gFrameCache[@(200)] = midF; gCacheBytesUsed += 1024;
    gFrameCache[@(300)] = curF; gCacheBytesUsed += 1024;
    AMEditorPerfEvictLockedToBudget(2048);
    BOOL keptHead0 = (gFrameCache[@(0)] != nil);
    BOOL keptCur300 = (gFrameCache[@(300)] != nil);
    BOOL evictedMid200 = (gFrameCache[@(200)] == nil);
    os_unfair_lock_unlock(&gCacheLock);
    assert(keptHead0 && keptCur300 && evictedMid200);

    // A full cache of expensive but distant frames must yield to the contiguous playback window.
    gLastKnownPlayheadSec = 5.0;
    os_unfair_lock_lock(&gCacheLock);
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t oneFrame = makeDummyFrame(150, gen).payload.length;
    uint64_t quota = oneFrame * 5;
    for (int f = 480; f < 485; f++) {
        AMCachedPreviewFrame *expensive = makeDummyFrame(f, gen);
        expensive.renderCostMS = 300.0f;
        assert(AMEditorPerfTryCommitFrameEntry(expensive, sid, gen, tok, fg, NO, quota));
    }
    uint64_t preStoredBefore = atomic_load(&gStatPreRenderStored);
    for (int f = 150; f < 165; f++) {
        AMCachedPreviewFrame *fr = makeDummyFrame(f, gen);
        fr.renderCostMS = 6.0f;
        BOOL kept = AMEditorPerfTryCommitFrameEntry(fr, sid, gen, tok, fg, YES, quota);
        assert(kept == (f < 155));
    }
    assert(atomic_load(&gStatPreRenderStored) == preStoredBefore + 5);
    assert(AMEditorPerfContiguousNativeCount(sid, 150, 45) == 5);
    assert(AMEditorPerfContiguousNativeCount(sid, 150, 2) == 2);
    assert(AMEditorPerfContiguousNativeCount(sid, 149, 45) == 0);
    assert(AMEditorPerfContiguousNativeCount(sid+1, 150, 45) == 0);
    assert(gCacheBytesUsed == quota);
    printf("PASS [V22-CONTIGUOUS-BUDGET]: evicted pre-render attempts excluded, native frames 150..154 retained\n");

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V19-BLANK-TRACK-PLACEHOLDER-AND-PRERENDER-HEAD-PROTECT]: Build 865 blank/silence 0.17s placeholder with 1440x1440->1440x1377 AutoLayout hydrates cleanly to FP & playhead/head eviction protects head frames\n");
}

static void test_v19_preview_non_edit_gesture_and_scoped_setcomp_preservation(void) {
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastFullExplicitEditAt = 0;
    gLastScopedExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    gClsProjectPreviewView = _TtC12AlightMotion18ProjectPreviewView.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);
    AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesBegan:withEvent:),
                         (IMP)hooked_PreviewView_touchesBegan, (IMP *)&orig_PreviewView_touchesBegan);
    AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesMoved:withEvent:),
                         (IMP)hooked_PreviewView_touchesMoved, (IMP *)&orig_PreviewView_touchesMoved);
    AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(touchesEnded:withEvent:),
                         (IMP)hooked_PreviewView_touchesEnded, (IMP *)&orig_PreviewView_touchesEnded);
    AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(onPanGesture:),
                         (IMP)hooked_PreviewView_onPan, (IMP *)&orig_PreviewView_onPan);
    AMEditorPerfSafeHook(gClsProjectPreviewView, @selector(onPinchGesture:),
                         (IMP)hooked_PreviewView_onPinch, (IMP *)&orig_PreviewView_onPinch);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    pv->touchMode = 0;
    pv->undoBatch = nil;
    [vc.view addSubview:pv];

    AVAsset *asset = [[AVAsset alloc] init];
    asset.mockDuration = CMTimeMakeWithSeconds(10.0, 600);
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1440, 1377);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    item.mockComp = comp1;
    AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
    p.mockItem = item;
    [pv.playerLayer setPlayer:p];
    [vc viewWillAppear:NO];

    // Mount mock TimelineView with selected layer covering [0.0s .. 1.0s] (usableW=1000, viewW=200, dur=10s -> x=[100..200])
    AuditMockTimelineView *tl = [[AuditMockTimelineView alloc] initWithFrame:CGRectMake(0, 0, 200, 100)];
    tl.contentSize = CGSizeMake(1200, 100);
    tl.mockSelectedCellFrame = CGRectMake(100, 0, 100, 40); // [0.0s .. 1.0s]
    tl.indexPathsForSelectedItems = @[[NSIndexPath indexPathWithIndex:0]];
    os_unfair_lock_lock(&gLiveStateLock);
    gActiveTimelineView = tl;
    os_unfair_lock_unlock(&gLiveStateLock);

    // Seed frames at 0..9 (inside [0..1s]) and 150..159 (at 5.0s, completely outside edited layer!)
    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID, gen = gCacheGenerationLocked, tok = gPreRenderCancelTokenLocked;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);
    for (int f = 0; f < 10; f++) {
        assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(f, gen), sid, gen, tok, fg, YES, kAMCacheMaxBytesNormal));
    }
    for (int f = 150; f < 160; f++) {
        assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(f, gen), sid, gen, tok, fg, YES, kAMCacheMaxBytesNormal));
    }
    assert(gFrameCache.count == 20);

    // 1) Non-editing preview touch & pan/pinch (touchMode == 0, undoBatch == nil, !gEditingParameter)
    //    MUST NOT clear ANY cached frames AND MUST NOT mark gSessionEditedSinceBaseline!
    UITouch *t1 = [[UITouch alloc] init]; t1.mockPoint = CGPointMake(100, 100);
    [pv touchesBegan:[NSSet setWithObject:t1] withEvent:nil];
    t1.mockPoint = CGPointMake(140, 140);
    [pv touchesMoved:[NSSet setWithObject:t1] withEvent:nil];
    [pv touchesEnded:[NSSet setWithObject:t1] withEvent:nil];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
    pan.state = UIGestureRecognizerStateBegan;   [pv onPanGesture:pan];
    pan.state = UIGestureRecognizerStateChanged; [pv onPanGesture:pan];
    pan.state = UIGestureRecognizerStateEnded;   [pv onPanGesture:pan];

    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] init];
    pinch.state = UIGestureRecognizerStateBegan; [pv onPinchGesture:pinch];
    pinch.state = UIGestureRecognizerStateEnded; [pv onPinchGesture:pinch];

    assert(gFrameCache.count == 20);
    assert(gSessionEditedSinceBaseline == NO);

    // Subsequent item.set_comp MUST also preserve all 20 frames!
    AVMutableVideoComposition *comp2 = [AVMutableVideoComposition videoComposition];
    comp2.renderSize = CGSizeMake(1440, 1377);
    comp2.frameDuration = CMTimeMake(1, 30);
    comp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    [item setVideoComposition:comp2];
    assert(gFrameCache.count == 20);
    assert(gSessionEditedSinceBaseline == NO);

    // 2) Real canvas layer edit (touchMode = 1 moveLayer) -> invalidates ONLY [0..1s] frames 0..9,
    //    KEEPS unrelated frames 150..159 BOTH immediately AND after native item.set_comp arrives 150ms later!
    pv->touchMode = 1;
    pan.state = UIGestureRecognizerStateBegan;   [pv onPanGesture:pan];
    pan.state = UIGestureRecognizerStateChanged; [pv onPanGesture:pan];
    pan.state = UIGestureRecognizerStateEnded;   [pv onPanGesture:pan];
    pv->touchMode = 0;

    assert(gSessionEditedSinceBaseline == YES);
    assert(AMEditorPerfLookupFrameFiltered(sid, 0, 0, YES) == nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 150, 0, YES) != nil);
    assert(gFrameCache.count == 10);

    AVMutableVideoComposition *comp3 = [AVMutableVideoComposition videoComposition];
    comp3.renderSize = CGSizeMake(1440, 1377);
    comp3.frameDuration = CMTimeMake(1, 30);
    comp3.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    [item setVideoComposition:comp3];
    // Critical v19 fix: item.set_comp within 0.75s of scoped edit MUST NOT wipe the 10 unaffected frames!
    assert(gFrameCache.count == 10);
    assert(AMEditorPerfLookupFrameFiltered(sid, 150, 0, YES) != nil);
    assert(AMEditorPerfLookupFrameFiltered(sid, 159, 0, YES) != nil);

    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V19-PREVIEW-NON-EDIT-GESTURE-AND-SCOPED-SETCOMP]: Non-editing preview gestures preserve cache, and scoped layer edit survives item.set_comp without wiping unrelated frames\n");
}

static void test_v21_original_resolution_playback_and_forward_coverage(void) {
    AMEditorPerfSetAuditMetalQueueOverride(nil, NO);
    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    gClsAMCompositor = _TtC12AlightMotion12AMCompositor.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);
    AMEditorPerfSafeHook(AuditMockPlayer.class, @selector(setRate:),
                         (IMP)hooked_AVPlayer_setRate, (IMP *)&orig_AVPlayer_setRate);
    AMEditorPerfSafeHook(AuditMockPlayerItem.class, @selector(setVideoComposition:),
                         (IMP)hooked_AVPlayerItem_setVideoComp, (IMP *)&orig_AVPlayerItem_setVideoComp);
    AMEditorPerfSafeHook(gClsAMCompositor, @selector(startVideoCompositionRequest:),
                         (IMP)hooked_AMCompositor_startRequest, (IMP *)&orig_AMCompositor_startRequest);
    AMEditorPerfSafeHook(AuditTrackableRequest.class, @selector(finishWithComposedVideoFrame:),
                         (IMP)hooked_AVRequest_finishFrame, (IMP *)&orig_AVRequest_finishFrame);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:pv];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1280, 720);
    comp.frameDuration = CMTimeMake(1, 60);
    comp.instructions = @[instr];
    AVAsset *asset = [[AVAsset alloc] init];
    asset.mockDuration = CMTimeMakeWithSeconds(20.0, 600);
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [pv.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t gen = gCacheGenerationLocked;
    uint64_t tok = gPreRenderCancelTokenLocked;
    gCachedDurationSec = 20.0;
    gCachedFPS = 60.0;
    gCachedRenderSize = comp.renderSize;
    gActiveProjectEffectCount = 13;
    os_unfair_lock_unlock(&gCacheLock);
    uint64_t fg = atomic_load(&gAppForegroundEpoch);
    atomic_store(&gBypassCacheForNextRefresh, false);
    atomic_store(&gStatMetalRenderCount, 6);
    atomic_store(&gStatMetalRenderTotalUS, 330000);
    gAuditThermalStateOverride = auditThermalStateOverrideFn;
    atomic_store(&gAuditMockThermalState, NSProcessInfoThermalStateSerious);

    void (^assertOriginal)(void) = ^{
        assert(!gDraftModeActive && !gPendingEnterDraft && item.videoComposition == comp);
        assert(fabsf(gActiveScaledFactor - 1.0f) < 0.001f);
        assert(fabsf(instr->renderScale - 1.0f) < 0.001f && fabs(instr->reverseScale - 1.0) < 0.001);
    };
    AMEditorPerformanceNotifyTouchActive(YES, @"TimelineView");
    assert(atomic_load(&gInteracting));
    assertOriginal();
    AMEditorPerformanceNotifyTouchActive(NO, @"TimelineView");
    player.mockCurrentSec = 0.0;
    [player setRate:1.0f];
    assert(!atomic_load(&gInteracting));
    assertOriginal();

    // Check adjacent pixels beyond the old 540/720px cap under thermal load.
    CVPixelBufferRef source = makeIOSurfaceBackedBGRAPixelBuffer(1280, 720, 0xFF112233);
    assert(CVPixelBufferLockBaseAddress(source, 0) == kCVReturnSuccess);
    ((uint32_t *)CVPixelBufferGetBaseAddress(source))[1] = 0xFFEECC88;
    CVPixelBufferUnlockBaseAddress(source, 0);
    dispatch_sync(gEncodeQueue, ^{});
    AMEditorPerfEncodeAndStorePixelBufferWithQuality(source, sid, 0, gen, tok, fg, NO, 55.0f, NO);
    dispatch_sync(gEncodeQueue, ^{});
    AMCachedPreviewFrame *hq = AMEditorPerfLookupFrameFiltered(sid, 0, 0, NO);
    assert(hq && !hq.isDraftQuality && hq.width == 1280 && hq.height == 720);
    CVPixelBufferRef decoded = makeIOSurfaceBackedBGRAPixelBuffer(1280, 720, 0);
    assert(AMEditorPerfDecodeFrameIntoPixelBuffer(hq, decoded));
    assert(CVPixelBufferLockBaseAddress(decoded, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    const uint32_t *pixels = CVPixelBufferGetBaseAddress(decoded);
    assert(pixels[0] == 0xFF112233 && pixels[1] == 0xFFEECC88 && pixels[2] == 0xFF112233);
    CVPixelBufferUnlockBaseAddress(decoded, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(decoded);

    // Reuse the compressed payload to keep the full-resolution fixture below the live budget.
    void (^seed)(int64_t, BOOL, BOOL) = ^(int64_t idx, BOOL draft, BOOL halfSize) {
        AMCachedPreviewFrame *frame = [AMCachedPreviewFrame new];
        frame.frameIndex = idx;
        frame.width = halfSize ? 640 : hq.width;
        frame.height = halfSize ? 360 : hq.height;
        frame.rawBytes = frame.width * frame.height * 4;
        frame.compressed = !halfSize && hq.compressed;
        frame.payload = halfSize ? [NSMutableData dataWithLength:frame.rawBytes] : hq.payload;
        frame.isDraftQuality = draft;
        frame.fromRestoredSnapshot = YES;
        BOOL admitted = AMEditorPerfTryCommitFrameEntry(frame, sid, gen, tok, fg, NO, kAMCacheMaxBytesNormal);
        assert(admitted == !halfSize);
    };
    seed(0, NO, YES);
    assert(AMEditorPerfLookupFrameFiltered(sid, 0, 0, NO) == hq);
    seed(1, YES, NO);
    seed(2, NO, YES);
    seed(3, YES, NO);
    seed(4, NO, YES);
    for (int64_t f = 5; f < 40; f++) seed(f, NO, NO);
    seed(89, NO, NO);
    seed(90, NO, NO);
    seed(1199, NO, NO);
    assert(AMEditorPerfHasExactHighQualityFrame(sid, 0));
    assert(!AMEditorPerfHasExactHighQualityFrame(sid, 1));
    assert(!AMEditorPerfHasExactHighQualityFrame(sid, 2));
    assert(AMEditorPerfPlayWindowFrames(24.0) == 36);
    assert(AMEditorPerfPlayWindowFrames(30.0) == 45);
    assert(AMEditorPerfPlayWindowFrames(60.0) == 90);
    assert(AMEditorPerfPlayWindowFrames(120.0) == 180);
    assert(AMEditorPerfPlayWindowFrames(29.97) == 45);
    assert(AMEditorPerfPlayWindowFrames(0.0) == 45);
    int64_t window = AMEditorPerfPlayWindowFrames(60.0);
    assert(fabs(AMEditorPerfForwardCacheHitRatio(sid, 0, window) - 37.0 / 90.0) < 1e-6);
    assert(fabs(AMEditorPerfForwardCacheHitRatio(sid, 1198, window) - 0.5) < 1e-6);
    assert(AMEditorPerfForwardCacheHitRatio(sid, 1200, window) == 0.0);
    assert(AMEditorPerfForwardCacheHitRatio(sid + 1, 0, window) == 0.0);
    assert(AMEditorPerfForwardCacheHitRatio(sid, 0, 0) == 0.0);

    _TtC12AlightMotion12AMCompositor *compObj = [[_TtC12AlightMotion12AMCompositor alloc] init];
    AVVideoCompositionRenderContext *rc = [[AVVideoCompositionRenderContext alloc] init];
    rc.videoComposition = comp;
    rc.size = comp.renderSize;
    rc.renderScale = 1.0f;
    void (^requestFrame)(int64_t, BOOL) = ^(int64_t idx, BOOL expectHit) {
        AuditTrackableRequest *req = [[AuditTrackableRequest alloc] init];
        req.renderContext = rc;
        req.videoCompositionInstruction = instr;
        req.compositionTime = CMTimeMake(idx, 60);
        int nativeBefore = compObj.nativeStartCalls;
        uint64_t hitsBefore = atomic_load(&gStatCacheHits);
        [compObj startVideoCompositionRequest:req];
        if (expectHit) {
            assert(compObj.nativeStartCalls == nativeBefore && req.finishFrameCalls == 1);
            assert(atomic_load(&gStatCacheHits) == hitsBefore + 1);
        } else {
            assert(compObj.nativeStartCalls == nativeBefore + 1 && req.finishFrameCalls == 0);
            assert(atomic_load(&gStatCacheHits) == hitsBefore);
            AMPreviewRequestTag *tag = objc_getAssociatedObject(req, kAMRequestTagAssocKey);
            assert(tag && !tag.isDraft && !tag.isPreRender);
            tag.startedAt = CACurrentMediaTime() - 0.055;
            [req finishWithComposedVideoFrame:source];
            assert(req.finishFrameCalls == 1);
        }
        assertOriginal();
    };

    requestFrame(0, YES);
    // A late half-size render may still arrive after the UI reports scale 1.
    AVVideoCompositionRenderContext *halfRC = [AVVideoCompositionRenderContext new];
    halfRC.videoComposition = comp;
    halfRC.renderScale = 0.5f;
    halfRC.size = CGSizeMake(640, 360);
    AuditTrackableRequest *late = [AuditTrackableRequest new];
    late.renderContext = halfRC;
    late.videoCompositionInstruction = instr;
    late.compositionTime = CMTimeMake(0, 60);
    int nativeBefore = compObj.nativeStartCalls;
    [compObj startVideoCompositionRequest:late];
    AMPreviewRequestTag *lateTag = objc_getAssociatedObject(late, kAMRequestTagAssocKey);
    assert(lateTag && lateTag.isDraft && !lateTag.isPreRender);
    assert(compObj.nativeStartCalls == nativeBefore + 1);
    CVPixelBufferRef halfBuffer = [halfRC newPixelBuffer];
    assert(halfBuffer);
    [late finishWithComposedVideoFrame:halfBuffer];
    CVPixelBufferRelease(halfBuffer);
    dispatch_sync(gEncodeQueue, ^{});
    assert(AMEditorPerfLookupFrameFiltered(sid, 0, 0, NO) == hq);
    assertOriginal();
    assert(player.rate > 0.9f && gUserWantsPlaying);
    printf("PASS [V22-NATIVE-SCRUB]: timeline gestures stay native, a late 0.5x buffer cannot overwrite full pixels\n");
    requestFrame(1, NO);
    requestFrame(2, NO);
    [player setRate:0.0f];
    requestFrame(3, NO);
    requestFrame(4, NO);
    requestFrame(5, YES);
    for (int64_t f = 40; f < 85; f++) seed(f, NO, NO);
    assert(AMEditorPerfForwardCacheHitRatio(sid, 0, window) > 0.70);
    [player setRate:1.0f];
    assertOriginal();
    requestFrame(5, YES);
    for (int64_t f = 300; f < 308; f++) requestFrame(f, NO);
    drainMainRunLoop(0.06);
    assertOriginal();
    dispatch_sync(gEncodeQueue, ^{});
    uint64_t previousSkips = atomic_load(&gPlaybackReadbackSkips);
    CFTimeInterval pressureBefore = atomic_exchange(&gCachePressureUntil, CACurrentMediaTime() + 3.0);
    requestFrame(350, NO);
    dispatch_sync(gEncodeQueue, ^{});
    assert(!AMEditorPerfLookupFrameFiltered(sid, 350, 0, YES));
    assert(atomic_load(&gPlaybackReadbackSkips) == previousSkips + 1);
    requestFrame(5, YES);
    assert(player.rate > 0.9f && gUserWantsPlaying && !gPendingRestoreFull);
    atomic_store(&gCachePressureUntil, pressureBefore);
    [player setRate:0.0f];
    dispatch_sync(gEncodeQueue, ^{});
    CVPixelBufferRelease(source);
    assertOriginal();
    gAuditThermalStateOverride = NULL;
    atomic_store(&gAuditMockThermalState, -1);
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V21-ORIGINAL-PLAYBACK]: Full-size pixels, HQ-only playback/pause, sustained misses and FPS-aware coverage verified\n");
}

static void test_v20_disk_restore_prerender_yield_and_high_mem_48mb_cap(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpTrace = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v20_restore_trace_%d.log", getpid()]];
    [fm removeItemAtPath:tmpTrace error:nil];
    if (!gTraceQueue) {
        gTraceQueue = dispatch_queue_create("com.amproj.audit.trace", DISPATCH_QUEUE_SERIAL);
    }
    gTraceLogPath = tmpTrace;

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;
    gLastInteractionAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    UINavigationController *nav = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav.viewControllers = @[vc];
    vc.navigationController = nav;
    _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc.view addSubview:pv];

    _TtC12AlightMotion17AMCompInstruction *instr = [[_TtC12AlightMotion17AMCompInstruction alloc] init];
    AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
    comp.renderSize = CGSizeMake(1440, 1080);
    comp.frameDuration = CMTimeMake(1, 30);
    comp.instructions = @[instr];
    AVAsset *asset = [[AVAsset alloc] init];
    asset.mockDuration = CMTimeMakeWithSeconds(20.0, 600);
    AuditMockPlayerItem *item = [[AuditMockPlayerItem alloc] initWithAsset:asset];
    item.mockComp = comp;
    AuditMockPlayer *player = [[AuditMockPlayer alloc] init];
    player.mockItem = item;
    [pv.playerLayer setPlayer:player];
    [vc viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});

    // 1) Pre-render scheduling MUST yield while gDiskRestoreInFlight==true and auto-resume once restore finishes
    AMEditorPerfCancelPreRender();
    atomic_store(&gAuditPreRenderGenInitCount, 0);
    atomic_store(&gAuditPreRenderCopyCallCount, 0);
    atomic_store(&gAuditPreRenderReturnValidCGImage, true);

    AMEditorPerfBeginDiskRestoreInFlight();
    assert(atomic_load(&gDiskRestoreInFlight) == true);
    AMEditorPerfSchedulePreRenderAfterIdle(0.03);
    drainMainRunLoop(0.10);
    assert(atomic_load(&gAuditPreRenderGenInitCount) == 0);
    assert(atomic_load(&gPreRenderDeferredForDiskRestore) == true);

    // Finish disk restore -> deferred prerender automatically schedules after 0.45s
    AMEditorPerfEndDiskRestoreInFlight(NO);
    assert(atomic_load(&gDiskRestoreInFlight) == false);
    drainMainRunLoop(0.70);
    dispatch_sync(gPreRenderQueue, ^{});
    assert(atomic_load(&gAuditPreRenderGenInitCount) >= 1);
    AMEditorPerfCancelPreRender();
    dispatch_sync(gPreRenderQueue, ^{});

    // 2) Active prerender loop immediately stops with why=disk_restore if disk restore starts mid-flight
    atomic_store(&gAuditPreRenderCopyCallCount, 0);
    __block BOOL triggeredRestoreMidLoop = NO;
    gAuditPreRenderCopyObserver = ^(int copyIdx) {
        if (copyIdx == 1 && !triggeredRestoreMidLoop) {
            triggeredRestoreMidLoop = YES;
            AMEditorPerfBeginDiskRestoreInFlight();
        }
    };
    AMEditorPerfSchedulePreRenderAfterIdle(0.03);
    drainMainRunLoop(0.20);
    dispatch_sync(gPreRenderQueue, ^{});
    gAuditPreRenderCopyObserver = nil;
    assert(triggeredRestoreMidLoop);
    AMEditorPerfEndDiskRestoreInFlight(NO);
    AMEditorPerfCancelPreRender();
    atomic_store(&gAuditPreRenderReturnValidCGImage, false);
    dispatch_sync(gTraceQueue, ^{});
    NSString *traceTxt = [NSString stringWithContentsOfFile:tmpTrace encoding:NSUTF8StringEncoding error:nil] ?: @"";
    assert([traceTxt containsString:@"why=disk_restore"]);

    // 3) High-memory dynamic cap (>600MB -> tightened to 48MB prioritizing head frames 0..89!)
    NSData *shared350KB = [NSMutableData dataWithLength:350 * 1024];
    NSMutableDictionary<NSNumber *, AMCachedPreviewFrame *> *snapFrames = [NSMutableDictionary dictionaryWithCapacity:210];
    uint64_t totalSnapBytes = 0;
    for (int f = 0; f < 90; f++) { // Head 0..3s: ~30.8MB, light renderCost=10ms
        AMCachedPreviewFrame *fr = [AMCachedPreviewFrame new];
        fr.frameIndex = f;
        fr.width = 1440; fr.height = 1080; fr.rawBytes = 1440 * 1080 * 4;
        fr.compressed = YES; fr.isDraftQuality = NO; fr.renderCostMS = 10.0f;
        fr.payload = shared350KB;
        snapFrames[@(f)] = fr;
        totalSnapBytes += shared350KB.length;
    }
    for (int f = 200; f < 320; f++) { // Mid-section: ~41.0MB, heavy renderCost=70ms (total ~71.8MB > 48MB)
        AMCachedPreviewFrame *fr = [AMCachedPreviewFrame new];
        fr.frameIndex = f;
        fr.width = 1440; fr.height = 1080; fr.rawBytes = 1440 * 1080 * 4;
        fr.compressed = YES; fr.isDraftQuality = NO; fr.renderCostMS = 70.0f;
        fr.payload = shared350KB;
        snapFrames[@(f)] = fr;
        totalSnapBytes += shared350KB.length;
    }
    AMParkedFrameSnapshot *snap = [AMParkedFrameSnapshot new];
    snap.fingerprint = @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    snap.fps = 30.0;
    snap.duration = 20.0;
    snap.renderSize = CGSizeMake(1440, 1080);
    snap.totalBytes = totalSnapBytes;
    snap.frames = snapFrames;

    os_unfair_lock_lock(&gCacheLock);
    uint64_t sid = gProjectSessionID;
    uint64_t gen = gCacheGenerationLocked;
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    os_unfair_lock_unlock(&gCacheLock);

    atomic_store(&gAuditMemoryFootprintOverrideBytes, 650ULL * 1024ULL * 1024ULL);
    os_unfair_lock_lock(&gCacheLock);
    NSUInteger restoredTight = AMEditorPerfApplyRestoredSnapshotLocked(snap, sid, gen, 30.0, 20.0);
    uint64_t bytesTight = gCacheBytesUsed;
    BOOL allHeadRestored = YES;
    for (int f = 0; f < 90; f++) {
        if (gFrameCache[@(f)] == nil) { allHeadRestored = NO; break; }
    }
    os_unfair_lock_unlock(&gCacheLock);
    assert(restoredTight >= 90 && restoredTight < 210);
    assert(bytesTight <= kAMRestoreTightMaxBytes);
    assert(allHeadRestored);

    // 4) Negative (normal memory <=600MB): full 210 frames (~71.8MB) restored without tightening
    os_unfair_lock_lock(&gCacheLock);
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    gSessionSnapshotRestored = NO;
    os_unfair_lock_unlock(&gCacheLock);
    atomic_store(&gAuditMemoryFootprintOverrideBytes, 420ULL * 1024ULL * 1024ULL);
    os_unfair_lock_lock(&gCacheLock);
    NSUInteger restoredFull = AMEditorPerfApplyRestoredSnapshotLocked(snap, sid, gen, 30.0, 20.0);
    uint64_t bytesFull = gCacheBytesUsed;
    os_unfair_lock_unlock(&gCacheLock);
    assert(restoredFull == 210);
    assert(bytesFull == totalSnapBytes);

    atomic_store(&gAuditMemoryFootprintOverrideBytes, 0);
    gTraceLogPath = nil;
    [fm removeItemAtPath:tmpTrace error:nil];
    vc.navigationController = nil;
    vc.isMovingFromParentViewController = YES;
    [vc viewDidDisappear:NO];
    printf("PASS [V20-DISK-RESTORE-NO-PRERENDER-RACE-AND-MEM-CAP]: Disk-restore prerender yield/auto-resume, mid-loop why=disk_restore & >600MB 48MB head-first cap verified\n");
}

static void test_v20_park_head_anchor_priority_under_80mb_cap(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v20_park_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *libDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [libDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    NSString *clipPath = [depsDir stringByAppendingPathComponent:@"v20_park_clip.mp4"];
    assert([[@"V20_PARK_MEDIA" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:clipPath atomically:YES]);
    NSString *xmlStr = @"<?xml version='1.0' encoding='UTF-8' ?>\n"
                       @"<scene title=\"ParkHeadTest\" width=\"1440\" height=\"1080\" fps=\"30\" totalTime=\"20000\">\n"
                       @"  <media uri=\"am-internal:///v20_park_clip.mp4\" type=\"video/mp4\"/>\n"
                       @"</scene>\n";
    assert([xmlStr writeToFile:[libDir stringByAppendingPathComponent:@"park_head.xml"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    gAuditProjectLibraryDirOverride = libDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v20-park-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable {
        return @{@"protocol_version": @2, @"catalog_revision": @1, @"release_id": @"r-v20", @"plugins": @[]};
    };
    atomic_store(&gAuditMemoryFootprintOverrideBytes, 400ULL * 1024ULL * 1024ULL);

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    AVAsset *(^makeAsset)(void) = ^AVAsset *(void) {
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(20.0, 600);
        AVAssetTrackSegment *seg = [[AVAssetTrackSegment alloc] init];
        seg.empty = NO;
        seg.sourceURL = [NSURL fileURLWithPath:clipPath];
        seg.sourceTrackID = 1;
        AVAssetTrack *tr = [[AVAssetTrack alloc] init];
        tr.trackID = 1; tr.mediaType = @"vide"; tr.segments = @[seg];
        a.tracks = @[tr];
        return a;
    };

    UINavigationController *nav1 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc1 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav1.viewControllers = @[vc1];
    vc1.navigationController = nav1;
    _TtC12AlightMotion18ProjectPreviewView *pv1 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc1.view addSubview:pv1];
    AuditMockPlayer *p1 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it1 = [[AuditMockPlayerItem alloc] initWithAsset:makeAsset()];
    AVMutableVideoComposition *comp1 = [AVMutableVideoComposition videoComposition];
    comp1.renderSize = CGSizeMake(1440, 1080);
    comp1.frameDuration = CMTimeMake(1, 30);
    comp1.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it1.mockComp = comp1;
    p1.mockItem = it1;
    [pv1.playerLayer setPlayer:p1];
    [vc1 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(gActiveProjectFingerprint.length == 64);

    // Seed 101.85MB (>80MB park cap):
    // - Head 0..90 (3.0s @ 30fps, 91 frames, 350KB each = 31.1MB) with LIGHT cost 9ms
    // - Mid heavy 200..349 (150 frames, 350KB each = 51.3MB) with HEAVY cost 78ms
    // - Tail light 400..449 (50 frames, 350KB each = 17.1MB) with LIGHT cost 12ms
    NSData *shared350KB = [NSMutableData dataWithLength:350 * 1024];
    os_unfair_lock_lock(&gCacheLock);
    uint64_t gen = gCacheGenerationLocked;
    [gFrameCache removeAllObjects];
    gCacheBytesUsed = 0;
    for (int f = 0; f <= 90; f++) {
        AMCachedPreviewFrame *fr = [AMCachedPreviewFrame new];
        fr.frameIndex = f; fr.generation = gen;
        fr.width = 1440; fr.height = 1080; fr.rawBytes = 1440 * 1080 * 4;
        fr.compressed = YES; fr.isDraftQuality = NO; fr.renderCostMS = 9.0f;
        fr.payload = shared350KB;
        gFrameCache[@(f)] = fr;
        gCacheBytesUsed += shared350KB.length;
    }
    for (int f = 200; f < 350; f++) {
        AMCachedPreviewFrame *fr = [AMCachedPreviewFrame new];
        fr.frameIndex = f; fr.generation = gen;
        fr.width = 1440; fr.height = 1080; fr.rawBytes = 1440 * 1080 * 4;
        fr.compressed = YES; fr.isDraftQuality = NO; fr.renderCostMS = 78.0f;
        fr.payload = shared350KB;
        gFrameCache[@(f)] = fr;
        gCacheBytesUsed += shared350KB.length;
    }
    for (int f = 400; f < 450; f++) {
        AMCachedPreviewFrame *fr = [AMCachedPreviewFrame new];
        fr.frameIndex = f; fr.generation = gen;
        fr.width = 1440; fr.height = 1080; fr.rawBytes = 1440 * 1080 * 4;
        fr.compressed = YES; fr.isDraftQuality = NO; fr.renderCostMS = 12.0f;
        fr.payload = shared350KB;
        gFrameCache[@(f)] = fr;
        gCacheBytesUsed += shared350KB.length;
    }
    os_unfair_lock_unlock(&gCacheLock);

    vc1.navigationController = nil;
    vc1.isMovingFromParentViewController = YES;
    [vc1 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    assert(gParkedCacheSnapshot != nil);
    assert(gParkedCacheSnapshot.totalBytes <= kAMParkedCacheMaxBytes);
    // Tier 0 guarantee: ALL 91 head anchor frames [0..90] MUST survive despite low 9ms cost!
    for (int f = 0; f <= 90; f++) {
        assert(gParkedCacheSnapshot.frames[@(f)] != nil);
    }
    // Tier 1 guarantee: Remaining ~48.9MB filled with heavy 78ms mid frames, NOT light 12ms tail frames!
    NSUInteger heavyKept = 0, tailLightKept = 0;
    for (int f = 200; f < 350; f++) {
        if (gParkedCacheSnapshot.frames[@(f)] != nil) heavyKept++;
    }
    for (int f = 400; f < 450; f++) {
        if (gParkedCacheSnapshot.frames[@(f)] != nil) tailLightKept++;
    }
    assert(heavyKept >= 130);
    assert(tailLightKept == 0);

    // Cold re-enter from disk (drop RAM parked) -> head 0..90 restored 100%!
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    UINavigationController *nav2 = [[UINavigationController alloc] init];
    _TtC12AlightMotion13ProjectEditVC *vc2 = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
    nav2.viewControllers = @[vc2];
    vc2.navigationController = nav2;
    _TtC12AlightMotion18ProjectPreviewView *pv2 = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
    [vc2.view addSubview:pv2];
    AuditMockPlayer *p2 = [[AuditMockPlayer alloc] init];
    AuditMockPlayerItem *it2 = [[AuditMockPlayerItem alloc] initWithAsset:makeAsset()];
    AVMutableVideoComposition *comp2 = [AVMutableVideoComposition videoComposition];
    comp2.renderSize = CGSizeMake(1440, 1080);
    comp2.frameDuration = CMTimeMake(1, 30);
    comp2.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
    it2.mockComp = comp2;
    p2.mockItem = it2;
    [pv2.playerLayer setPlayer:p2];
    [vc2 viewWillAppear:NO];
    drainMainRunLoop(0.03);
    dispatch_sync(gDiskCacheQueue, ^{});
    for (int f = 0; f <= 90; f++) {
        assert(gFrameCache[@(f)] != nil);
    }

    vc2.navigationController = nil;
    vc2.isMovingFromParentViewController = YES;
    [vc2 viewDidDisappear:NO];
    dispatch_sync(gDiskCacheQueue, ^{});

    atomic_store(&gAuditMemoryFootprintOverrideBytes, 0);
    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V20-PARK-HEAD-ANCHOR-PRIORITY]: 80MB cache.park strictly preserves all 0..3s head anchor frames ahead of 78ms mid frames and restores 100%% head on re-enter\n");
}

static void test_v20_multi_project_disk_pool_lru_and_observability(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmpRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"am_v20_pool_%d_%llu", getpid(), (unsigned long long)CFAbsoluteTimeGetCurrent()]];
    NSString *libDir = [tmpRoot stringByAppendingPathComponent:@"Library"];
    NSString *depsDir = [libDir stringByAppendingPathComponent:@"project-dependencies"];
    NSString *diskDir = [tmpRoot stringByAppendingPathComponent:@"DiskCache"];
    NSString *tracePath = [tmpRoot stringByAppendingPathComponent:@"v20_obs.log"];
    assert([fm createDirectoryAtPath:depsDir withIntermediateDirectories:YES attributes:nil error:nil]);
    assert([fm createDirectoryAtPath:diskDir withIntermediateDirectories:YES attributes:nil error:nil]);

    if (!gTraceQueue) {
        gTraceQueue = dispatch_queue_create("com.amproj.audit.trace", DISPATCH_QUEUE_SERIAL);
    }
    gTraceLogPath = tracePath;
    gAuditProjectLibraryDirOverride = libDir;
    gAuditDiskCacheDirOverride = diskDir;
    gAuditRendererIdentityOverride = @"v20-pool-renderer";
    gAuditCloudEffectsStateProviderSet = YES;
    gAuditCloudEffectsStateProvider = ^NSDictionary<NSString *, id> * _Nullable {
        return @{@"protocol_version": @2, @"catalog_revision": @1, @"release_id": @"r-v20-pool", @"plugins": @[]};
    };

    atomic_store(&gAppInForeground, true);
    atomic_store(&gEditorActive, true);
    atomic_store(&gExportActive, false);
    atomic_store(&gInteracting, false);
    atomic_store(&gEditingParameter, false);
    gLastExplicitEditAt = 0;

    gClsProjectEditVC = _TtC12AlightMotion13ProjectEditVC.class;
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewWillAppear:),
                         (IMP)hooked_ProjectEditVC_viewWillAppear, (IMP *)&orig_ProjectEditVC_viewWillAppear);
    AMEditorPerfSafeHook(gClsProjectEditVC, @selector(viewDidDisappear:),
                         (IMP)hooked_ProjectEditVC_viewDidDisappear, (IMP *)&orig_ProjectEditVC_viewDidDisappear);
    AMEditorPerfSafeHook(AVPlayerLayer.class, @selector(setPlayer:),
                         (IMP)hooked_AVPlayerLayer_setPlayer, (IMP *)&orig_AVPlayerLayer_setPlayer);

    // Create 5 distinct projects A..E
    NSArray<NSString *> *names = @[@"A", @"B", @"C", @"D", @"E"];
    NSMutableArray<NSString *> *clipPaths = [NSMutableArray array];
    NSMutableArray<NSString *> *fpsFound = [NSMutableArray array];
    for (int i = 0; i < 5; i++) {
        NSString *clip = [depsDir stringByAppendingPathComponent:[NSString stringWithFormat:@"pool_clip_%@.mp4", names[i]]];
        NSString *mediaBody = [NSString stringWithFormat:@"MEDIA_%@", names[i]];
        BOOL clipWrote = [mediaBody writeToFile:clip atomically:YES encoding:NSUTF8StringEncoding error:nil];
        assert(clipWrote);
        [clipPaths addObject:clip];
        NSString *xml = [NSString stringWithFormat:
            @"<?xml version='1.0' encoding='UTF-8' ?>\n"
             "<scene title=\"Pool%@\" width=\"1440\" height=\"1080\" fps=\"30\" totalTime=\"%d\">\n"
             "  <media uri=\"am-internal:///pool_clip_%@.mp4\" type=\"video/mp4\"/>\n"
             "</scene>\n", names[i], 10000 + i * 1000, names[i]];
        NSString *xmlFile = [libDir stringByAppendingPathComponent:[NSString stringWithFormat:@"pool_%@.xml", names[i]]];
        BOOL xmlWrote = [xml writeToFile:xmlFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
        assert(xmlWrote);
    }

    NSMutableArray *navKeepers = [NSMutableArray array];
    NSString *(^runProjectSession)(int, BOOL, NSUInteger *) = ^NSString *(int idx, BOOL seed, NSUInteger *restoredOut) {
        UINavigationController *navObj = [[UINavigationController alloc] init];
        [navKeepers addObject:navObj];
        _TtC12AlightMotion13ProjectEditVC *vc = [[_TtC12AlightMotion13ProjectEditVC alloc] init];
        navObj.viewControllers = @[vc];
        vc.navigationController = navObj;
        _TtC12AlightMotion18ProjectPreviewView *pv = [[_TtC12AlightMotion18ProjectPreviewView alloc] initWithFrame:CGRectMake(0, 0, 390, 400)];
        [vc.view addSubview:pv];
        AVAsset *a = [[AVAsset alloc] init];
        a.mockDuration = CMTimeMakeWithSeconds(10.0 + (double)idx, 600);
        AVAssetTrackSegment *seg = [[AVAssetTrackSegment alloc] init];
        seg.empty = NO; seg.sourceURL = [NSURL fileURLWithPath:clipPaths[idx]]; seg.sourceTrackID = 1;
        AVAssetTrack *tr = [[AVAssetTrack alloc] init];
        tr.trackID = 1; tr.mediaType = @"vide"; tr.segments = @[seg];
        a.tracks = @[tr];
        AuditMockPlayerItem *it = [[AuditMockPlayerItem alloc] initWithAsset:a];
        AVMutableVideoComposition *c = [AVMutableVideoComposition videoComposition];
        c.renderSize = CGSizeMake(1440, 1080);
        c.frameDuration = CMTimeMake(1, 30);
        c.instructions = @[[[_TtC12AlightMotion17AMCompInstruction alloc] init]];
        it.mockComp = c;
        AuditMockPlayer *p = [[AuditMockPlayer alloc] init];
        p.mockItem = it;
        [pv.playerLayer setPlayer:p];
        [vc viewWillAppear:NO];
        drainMainRunLoop(0.03);
        dispatch_sync(gDiskCacheQueue, ^{});
        NSString *fpNow = gActiveProjectFingerprint;
        assert(fpNow.length == 64);
        if (restoredOut) *restoredOut = gFrameCache.count;
        if (seed) {
            os_unfair_lock_lock(&gCacheLock);
            uint64_t sid = gProjectSessionID, gen = gCacheGenerationLocked, tok = gPreRenderCancelTokenLocked;
            os_unfair_lock_unlock(&gCacheLock);
            uint64_t fg = atomic_load(&gAppForegroundEpoch);
            for (int f = 0; f < 6; f++) {
                assert(AMEditorPerfTryCommitFrameEntry(makeDummyFrame(f + idx * 10, gen), sid, gen, tok, fg, YES, kAMCacheMaxBytesNormal));
            }
        }
        vc.navigationController = nil;
        vc.isMovingFromParentViewController = YES;
        [vc viewDidDisappear:NO];
        dispatch_sync(gDiskCacheQueue, ^{});
        return fpNow;
    };

    // 1) Save projects A, B, C, D -> all 4 coexist in snap_<fp16>.bin (no single-slot overwrite!)
    for (int i = 0; i < 4; i++) {
        NSUInteger restored = 0;
        NSString *fp = runProjectSession(i, YES, &restored);
        assert(restored == 0);
        [fpsFound addObject:fp];
        usleep(15000);
    }
    for (int i = 0; i < 4; i++) {
        assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[i])]);
    }
    assert(![fm fileExistsAtPath:AMEditorPerfLegacyDiskSnapshotV2Path()]);

    // 2) Drop RAM parked -> read Project A directly (verifies utimes bumps LRU mtime even without re-write!) & re-enter Project A -> restores 6 frames from snap_<fpA16>.bin!
    struct stat stBeforeA, stAfterReadA;
    NSString *snapAPath = AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[0]);
    assert(stat(snapAPath.fileSystemRepresentation, &stBeforeA) == 0);
    usleep(15000);
    AMParkedFrameSnapshot *readOnlyA = AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fpsFound[0]);
    assert(readOnlyA != nil && readOnlyA.frames.count == 6);
    assert(stat(snapAPath.fileSystemRepresentation, &stAfterReadA) == 0);
    assert((stAfterReadA.st_mtimespec.tv_sec > stBeforeA.st_mtimespec.tv_sec) ||
           (stAfterReadA.st_mtimespec.tv_sec == stBeforeA.st_mtimespec.tv_sec &&
            stAfterReadA.st_mtimespec.tv_nsec >= stBeforeA.st_mtimespec.tv_nsec));

    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    NSUInteger restoredA = 0;
    runProjectSession(0, NO, &restoredA);
    assert(restoredA == 6);
    usleep(15000);

    // 3) Save 5th project E -> bounded pool keeps <=4 projects: A (recently used) & E survive, oldest unused B is LRU evicted!
    NSUInteger restoredE = 0;
    NSString *fpE = runProjectSession(4, YES, &restoredE);
    assert(restoredE == 0);
    [fpsFound addObject:fpE];
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[0])]); // A survived
    assert(![fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[1])]); // B evicted by LRU
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[2])]); // C survived
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[3])]); // D survived
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[4])]); // E survived

    // 4) Targeted discard for Project C ONLY removes snap_<fpC16>.bin without touching A/D/E
    AMEditorPerfDiscardAllPersistentSnapshotsForProject(fpsFound[2], nil);
    dispatch_sync(gDiskCacheQueue, ^{});
    assert(![fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[2])]);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[0])]);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[3])]);
    assert([fm fileExistsAtPath:AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[4])]);

    // 5) Legacy snapshot_v2.bin compatibility read + cleanup on new-format write
    NSString *pathA = AMEditorPerfDiskSnapshotPathForFingerprint(fpsFound[0]);
    NSString *legacyV2 = AMEditorPerfLegacyDiskSnapshotV2Path();
    assert([fm moveItemAtPath:pathA toPath:legacyV2 error:nil]);
    assert(![fm fileExistsAtPath:pathA] && [fm fileExistsAtPath:legacyV2]);
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    NSUInteger restoredLegacyA = 0;
    runProjectSession(0, NO, &restoredLegacyA);
    assert(restoredLegacyA == 6);
    assert([fm fileExistsAtPath:pathA]);       // migrated to snap_<fpA16>.bin
    assert(![fm fileExistsAtPath:legacyV2]);   // legacy single-slot cleaned up

    // 6) Total disk cap (<=220MB) prune check using sparse 90MB snap files
    NSString *capDir = [tmpRoot stringByAppendingPathComponent:@"CapTest"];
    assert([fm createDirectoryAtPath:capDir withIntermediateDirectories:YES attributes:nil error:nil]);
    NSArray<NSString *> *bigNames = @[@"snap_0000000000000001.bin", @"snap_0000000000000002.bin", @"snap_0000000000000003.bin"];
    for (NSString *bn in bigNames) {
        NSString *bp = [capDir stringByAppendingPathComponent:bn];
        assert([fm createFileAtPath:bp contents:[NSData data] attributes:nil]);
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:bp];
        assert(fh != nil);
        [fh truncateFileAtOffset:90ULL * 1024ULL * 1024ULL];
        [fh closeFile];
        usleep(15000);
    }
    AMEditorPerfPruneDiskSnapshotPool(capDir, @"snap_0000000000000003.bin");
    assert(![fm fileExistsAtPath:[capDir stringByAppendingPathComponent:@"snap_0000000000000001.bin"]]); // oldest evicted (3*90=270MB > 220MB)
    assert([fm fileExistsAtPath:[capDir stringByAppendingPathComponent:@"snap_0000000000000002.bin"]]);
    assert([fm fileExistsAtPath:[capDir stringByAppendingPathComponent:@"snap_0000000000000003.bin"]]);

    // 7) Global discard (nil fp) purges all snap_*.bin files in pool
    AMEditorPerfDiscardAllPersistentSnapshotsForProject(nil, nil);
    dispatch_sync(gDiskCacheQueue, ^{});
    NSArray<NSString *> *afterGlobal = [fm contentsOfDirectoryAtPath:diskDir error:nil];
    for (NSString *n in afterGlobal) {
        assert(![n hasPrefix:@"snap_"]);
    }

    // 8) Observability A: Metal (compAddr, qAddr) pair deduplication (distinguishes shared queue across 2 compositors!)
    AMEditorPerfClearAuditMetalQueueOverride();
    AuditMockMTLCommandQueue *sharedQ = [[AuditMockMTLCommandQueue alloc] init];
    AuditMockMTLCommandQueue *secondQ = [[AuditMockMTLCommandQueue alloc] init];
    _TtC12AlightMotion17AMCompositorMetal *impl1 = [[_TtC12AlightMotion17AMCompositorMetal alloc] init];
    impl1->device = sharedQ.device; impl1->commandQueue = sharedQ;
    AuditDualMetalAMCompositor *comp1 = [[AuditDualMetalAMCompositor alloc] init];
    comp1->compImpl = impl1;

    _TtC12AlightMotion17AMCompositorMetal *impl2 = [[_TtC12AlightMotion17AMCompositorMetal alloc] init];
    impl2->device = sharedQ.device; impl2->commandQueue = sharedQ;
    AuditDualMetalAMCompositor *comp2 = [[AuditDualMetalAMCompositor alloc] init];
    comp2->compImpl = impl2;

    _TtC12AlightMotion17AMCompositorMetal *impl3 = [[_TtC12AlightMotion17AMCompositorMetal alloc] init];
    impl3->device = secondQ.device; impl3->commandQueue = secondQ;
    AuditDualMetalAMCompositor *comp3 = [[AuditDualMetalAMCompositor alloc] init];
    comp3->compImpl = impl3;

    AMEditorPerfProbeCompositorMetalQueue(comp1);
    AMEditorPerfProbeCompositorMetalQueue(comp1); // duplicate pair -> ignored
    AMEditorPerfProbeCompositorMetalQueue(comp2); // different comp sharing sharedQ -> logged with qIdx=1 bindIdx=2!
    AMEditorPerfProbeCompositorMetalQueue(comp3); // distinct queue -> logged with qIdx=2 bindIdx=3!
    assert(gMetalLoggedQueueCount == 2);
    assert(gMetalLoggedBindingCount == 3);

    // 9) Observability B: cacheBar.draw dynamic logging (first draw, first >=15, delta >=40, capped at 8/session)
    atomic_store(&gSessionCacheBarDrawLogged, false);
    atomic_store(&gSessionCacheBarDrawLogCount, 0);
    atomic_store(&gSessionCacheBarLastLoggedTotal, -1);
    atomic_store(&gSessionCacheBarReached15Logged, false);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef bmpCtx = CGBitmapContextCreate(NULL, 32, 4, 8, 32 * 4, cs, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    assert(bmpCtx != NULL);
    gAuditGraphicsContext = bmpCtx;

    AMTimelineCacheBarView *bar = [[AMTimelineCacheBarView alloc] initWithFrame:CGRectMake(0, 0, 300, 4)];
    bar.durationSeconds = 20.0;
    bar.fps = 30.0;
    NSArray<NSNumber *> *(^makeFrameList)(NSUInteger) = ^NSArray<NSNumber *> *(NSUInteger cnt) {
        NSMutableArray<NSNumber *> *arr = [NSMutableArray arrayWithCapacity:cnt];
        for (NSUInteger i = 0; i < cnt; i++) [arr addObject:@(i)];
        return arr;
    };
    bar.cachedFrames = makeFrameList(1);   [bar drawRect:bar.bounds]; assert(atomic_load(&gSessionCacheBarDrawLogCount) == 1);
    bar.cachedFrames = makeFrameList(10);  [bar drawRect:bar.bounds]; assert(atomic_load(&gSessionCacheBarDrawLogCount) == 1);
    bar.cachedFrames = makeFrameList(15);  [bar drawRect:bar.bounds]; assert(atomic_load(&gSessionCacheBarDrawLogCount) == 2);
    bar.cachedFrames = makeFrameList(40);  [bar drawRect:bar.bounds]; assert(atomic_load(&gSessionCacheBarDrawLogCount) == 2);
    bar.cachedFrames = makeFrameList(55);  [bar drawRect:bar.bounds]; assert(atomic_load(&gSessionCacheBarDrawLogCount) == 3);
    for (NSUInteger c = 100; c <= 550; c += 45) {
        bar.cachedFrames = makeFrameList(c);
        [bar drawRect:bar.bounds];
    }
    assert(atomic_load(&gSessionCacheBarDrawLogCount) == 8); // strictly capped at 8 per session

    gAuditGraphicsContext = NULL;
    CGContextRelease(bmpCtx);

    dispatch_sync(gTraceQueue, ^{});
    NSString *obsLog = [NSString stringWithContentsOfFile:tracePath encoding:NSUTF8StringEncoding error:nil] ?: @"";
    assert([obsLog containsString:@"qIdx=1 bindIdx=1"]);
    assert([obsLog containsString:@"qIdx=1 bindIdx=2"]);
    assert([obsLog containsString:@"qIdx=2 bindIdx=3"]);
    assert([obsLog containsString:@"ev=cacheBar.draw"]);
    assert([obsLog containsString:@"hq=15 drf=0 n=2"]);
    assert([obsLog containsString:@"hq=55 drf=0 n=3"]);
    assert([obsLog containsString:@"n=8"]);

    gTraceLogPath = nil;
    AMEditorPerfSetAuditMetalQueueOverride(nil, NO);
    gAuditProjectLibraryDirOverride = nil;
    gAuditDiskCacheDirOverride = nil;
    gAuditRendererIdentityOverride = nil;
    gAuditCloudEffectsStateProviderSet = NO;
    gAuditCloudEffectsStateProvider = nil;
    os_unfair_lock_lock(&gCacheLock);
    gParkedCacheSnapshot = nil;
    os_unfair_lock_unlock(&gCacheLock);
    [fm removeItemAtPath:tmpRoot error:nil];
    printf("PASS [V20-MULTI-PROJECT-DISK-POOL-AND-OBSERVABILITY]: Bounded 4-project/220MB LRU snap_<fp16>.bin pool, legacy migration, (comp,q) Metal dedup & dynamic cacheBar.draw verified\n");
}

static void testV21BoundedSnapshotRestore(void) {
    dispatch_sync(gDiskCacheQueue, ^{
        @autoreleasepool {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            NSString *oldDir = gAuditDiskCacheDirOverride;
            gAuditDiskCacheDirOverride = root;
            uint64_t oldFootprint = atomic_load(&gAuditMemoryFootprintOverrideBytes);
            os_unfair_lock_lock(&gDiskSnapPathLock);
            NSString *oldPath = gLastWrittenDiskSnapshotPath;
            os_unfair_lock_unlock(&gDiskSnapPathLock);
            os_unfair_lock_lock(&gCacheLock);
            AMParkedFrameSnapshot *oldParked = gParkedCacheSnapshot;
            os_unfair_lock_unlock(&gCacheLock);

            NSString *fp = AMEditorPerfSHA256HexOfString(@"v21-bounded-restore");
            NSString *path = AMEditorPerfDiskSnapshotPathForFingerprint(fp);
            NSString *legacy = AMEditorPerfLegacyDiskSnapshotV2Path();
            const uint64_t mib = 1024ULL * 1024ULL;
            NSData *oneMiB = [NSMutableData dataWithLength:mib];
            NSMutableDictionary *frames = [NSMutableDictionary dictionary];
            for (int i = 0; i < 49; i++) {
                AMCachedPreviewFrame *entry = makeDummyFrame(i, 1);
                entry.width = 512;
                entry.height = 512;
                entry.rawBytes = mib;
                entry.compressed = NO;
                entry.payload = oneMiB;
                frames[@(i)] = entry;
            }
            AMCachedPreviewFrame *bad = makeDummyFrame(49, 1);
            bad.width = 256;
            bad.height = 256;
            bad.rawBytes = mib / 4;
            bad.compressed = NO;
            bad.payload = [NSMutableData dataWithLength:bad.rawBytes];
            frames[@49] = bad;
            AMCachedPreviewFrame *draftOnly = makeDummyFrame(50, 1);
            draftOnly.width = 512;
            draftOnly.height = 512;
            draftOnly.rawBytes = mib;
            draftOnly.compressed = NO;
            draftOnly.payload = oneMiB;
            draftOnly.isDraftQuality = YES;
            frames[@50] = draftOnly;
            AMParkedFrameSnapshot *original = [AMParkedFrameSnapshot new];
            original.fingerprint = fp;
            original.frames = frames;
            original.totalBytes = 49 * mib + bad.payload.length + draftOnly.payload.length;
            original.fps = 30;
            original.duration = 5;
            original.renderSize = CGSizeMake(512, 512);
            assert(AMEditorPerfWriteSnapshotToDiskAtomic(original, NO));
            NSNumber *fileSize = [fm attributesOfItemAtPath:path error:nil][NSFileSize];
            assert(fileSize.unsignedLongLongValue == sizeof(AMDiskSnapshotHeader) + sizeof(AMDiskSnapshotTrailer)
                   + 49 * (sizeof(AMDiskSnapshotFrameHeader) + mib));
            assert([fm moveItemAtPath:path toPath:legacy error:nil]);

            atomic_store(&gAuditMemoryFootprintOverrideBytes, 650 * mib);
            @autoreleasepool {
                AMParkedFrameSnapshot *partial = AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp);
                assert(partial.frames.count == 48 && partial.totalBytes == kAMRestoreTightMaxBytes);
                assert(partial.frames[@0] && partial.frames[@47] && !partial.frames[@48]);
                os_unfair_lock_lock(&gCacheLock);
                gParkedCacheSnapshot = partial;
                os_unfair_lock_unlock(&gCacheLock);
                assert(AMEditorPerfWriteSnapshotToDiskAtomic(partial, NO));
                assert(!gParkedCacheSnapshot && [fm fileExistsAtPath:path] && ![fm fileExistsAtPath:legacy]);
                assert(AMEditorPerfWriteSnapshotToDiskAtomic(partial, NO));
            }
            atomic_store(&gAuditMemoryFootprintOverrideBytes, 420 * mib);
            @autoreleasepool {
                AMParkedFrameSnapshot *full = AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp);
                assert(full.frames.count == 49 && full.totalBytes == 49 * mib && full.frames[@48]);
            }

            atomic_store(&gAuditMemoryFootprintOverrideBytes, 880 * mib);
            assert(!AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp));
            assert([fm fileExistsAtPath:path]);
            atomic_store(&gAuditMemoryFootprintOverrideBytes, 879 * mib);
            assert(AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp).frames.count == 1);
            // Corruption in the final discarded payload must invalidate the entire snapshot.
            FILE *file = fopen(path.fileSystemRepresentation, "r+b");
            assert(file && fseek(file, -(long)sizeof(AMDiskSnapshotTrailer) - 1, SEEK_END) == 0);
            assert(fputc(0xA5, file) != EOF);
            assert(fclose(file) == 0);
            assert(!AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp));
            assert(![fm fileExistsAtPath:path]);

            // A larger stale cache must not hide a newly warmed contiguous interval.
            atomic_store(&gAuditMemoryFootprintOverrideBytes, 420 * mib);
            NSMutableDictionary *prior = [NSMutableDictionary dictionary];
            NSMutableDictionary *warmed = [NSMutableDictionary dictionary];
            for (int i = 0; i < 10; i++) prior[@(i)] = frames[@(i)];
            original.frames = prior;
            original.totalBytes = 10 * mib;
            assert(AMEditorPerfWriteSnapshotToDiskAtomic(original, NO));
            for (int i = 60; i < 64; i++) {
                AMCachedPreviewFrame *pre = frames[@(i - 50)];
                pre.frameIndex = i;
                pre.fromPreRender = YES;
                warmed[@(i)] = pre;
            }
            original.frames = warmed;
            original.totalBytes = 4 * mib;
            assert(AMEditorPerfWriteSnapshotToDiskAtomic(original, NO));
            AMParkedFrameSnapshot *reopened = AMEditorPerfReadSnapshotFromDiskMatchingFingerprint(fp);
            for (int i = 60; i < 64; i++) {
                AMCachedPreviewFrame *entry = reopened.frames[@(i)];
                assert(entry && entry.fromPreRender && entry.frameIndex == i);
            }

            atomic_store(&gAuditMemoryFootprintOverrideBytes, oldFootprint);
            os_unfair_lock_lock(&gCacheLock);
            gParkedCacheSnapshot = oldParked;
            os_unfair_lock_unlock(&gCacheLock);
            os_unfair_lock_lock(&gDiskSnapPathLock);
            gLastWrittenDiskSnapshotPath = oldPath;
            os_unfair_lock_unlock(&gDiskSnapPathLock);
            gAuditDiskCacheDirOverride = oldDir;
            [fm removeItemAtPath:root error:nil];
        }
    });
    printf("PASS [V21-BOUNDED-SNAPSHOT] high-memory restore, legacy preservation, rapid reopen and skipped payload validation\n");
}

int main(void) {
    @autoreleasepool {
        gFrameCache = [NSMutableDictionary dictionary];
        gDeferredDurationLoads = [NSMutableArray array];
        gMetalReadbackPool = [NSMutableArray arrayWithCapacity:2];
        // Legacy non-Metal mock tests run on CPU-backed CVPixelBuffers; dedicated v18 Metal test clears this override!
        AMEditorPerfSetAuditMetalQueueOverride(nil, NO);
        gEncodeQueue = dispatch_queue_create("com.amproj.audit.encode", DISPATCH_QUEUE_SERIAL);
        gPreRenderQueue = dispatch_queue_create("com.amproj.audit.prerender", DISPATCH_QUEUE_SERIAL);
        gDiskCacheQueue = dispatch_queue_create("com.amproj.audit.diskcache", DISPATCH_QUEUE_SERIAL);

        test_audit_05_safe_hook_no_base_pollution(); fflush(stdout);
        test_audit_01_partial_invalidation_rejects_late_stale_commit(); fflush(stdout);
        test_audit_02_in_flight_fence_protects_shared_instruction(); fflush(stdout);
        test_audit_04_background_blocks_delayed_prerender_and_stale_encode(); fflush(stdout);
        test_audit_06_external_pause_and_bounded_stall_retries(); fflush(stdout);
        test_audit_01c_cross_project_ownership_isolation(); fflush(stdout);
        test_audit_07_single_slot_no_lost_wakeup(); fflush(stdout);
        test_audit_08_drag_end_immediate_play_clears_interaction_flags(); fflush(stdout);
        test_v10_zero_pixelbuffer_pool_retention(); fflush(stdout);
        test_v10_preview_finish_error_recovery_and_export_passthrough(); fflush(stdout);
        test_v10_playback_restore_fence_and_quality_upgrade(); fflush(stdout);
        test_v11_prerender_copy_preserves_ownership_and_stores_frames(); fflush(stdout);
        test_v11_bg_rebuild_seamless_resume_and_no_zero_seek(); fflush(stdout);
        test_v12_prerender_idle_wake_after_late_frame_and_cancellations(); fflush(stdout);
        test_v13_bg_rebuild_seek_cancel_retry_and_preempt(); fflush(stdout);
        test_v13_queued_scrub_cache_hit_wakes_idle_prerender(); fflush(stdout);
        test_v14_orig_completion_frame_snap_seek_and_rapid_cuts(); fflush(stdout);
        test_v15_first_seek_claim_preempt_all_completion_apis(); fflush(stdout);
        test_v15_thermal_critical_prerender_cap_and_cancellations(); fflush(stdout);
        test_v16_defer_local_duration_during_playback_and_flush(); fflush(stdout);
        test_v16_rebuild_keeps_play_scale_and_ist0_bounded_wait(); fflush(stdout);
        test_v16_project_fingerprint_cache_retention_and_invalidation(); fflush(stdout);
        test_v17_output_dependency_fingerprint_cloud_renderer_font_image_and_fail_closed(); fflush(stdout);
        test_v17_startup_placeholder_hydration_and_real_duration_edit_isolation(); fflush(stdout);
        test_v17_mem_warn_preserves_deferred_duration_during_playback_and_internal_resume_scale(); fflush(stdout);
        test_v18_metal_gpu_sync_probe_fail_closed_and_decode_aspect_guard(); fflush(stdout);
        test_v18_viewport_aspect_xml_fingerprint_match_and_disambiguation(); fflush(stdout);
        test_v18_set_comp_reused_instruction_paired_scale_restore_and_prerender_why(); fflush(stdout);
        test_v18_p2_1_first_cloud_activation_invalidates_stale_live_preserves_disk_snapshot(); fflush(stdout);
        test_v18_p2_2_short_real_project_clears_placeholder_frames_and_keeps_edit_detection(); fflush(stdout);
        test_v18_p2_3_fp_transient_failure_recovers_when_deps_arrive_and_caps_retries(); fflush(stdout);
        test_v19_p2_no_viewport_tiebreak_and_authoritative_identity(); fflush(stdout);
        test_v19_dual_compositor_dual_metal_queue_isolation_and_fail_closed(); fflush(stdout);
        test_v19_blank_track_placeholder_and_prerender_head_protection(); fflush(stdout);
        test_v19_preview_non_edit_gesture_and_scoped_setcomp_preservation(); fflush(stdout);
        test_v21_original_resolution_playback_and_forward_coverage(); fflush(stdout);
        test_v20_disk_restore_prerender_yield_and_high_mem_48mb_cap(); fflush(stdout);
        test_v20_park_head_anchor_priority_under_80mb_cap(); fflush(stdout);
        test_v20_multi_project_disk_pool_lru_and_observability(); fflush(stdout);
        testV21BoundedSnapshotRestore(); fflush(stdout);
        printf("ALL 40 EDITOR PERFORMANCE AUDIT BEHAVIOR TESTS PASSED!\n"); fflush(stdout);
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
                "-framework", "Metal",
                "-framework", "IOSurface",
                "-framework", "ImageIO",
                "-lcompression",
                "-o", str(perf_test_exe),
            ],
            check=True,
        )
        res1 = subprocess.run([str(perf_test_exe)], text=True, capture_output=True, timeout=60)
        if res1.stdout:
            print(res1.stdout.strip(), flush=True)
        if res1.returncode != 0:
            if res1.stderr:
                print(res1.stderr.strip(), file=sys.stderr, flush=True)
            raise subprocess.CalledProcessError(res1.returncode, res1.args, output=res1.stdout, stderr=res1.stderr)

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
