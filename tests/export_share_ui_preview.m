#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <math.h>
#import "../AMProjExport/AMProjExportSource.h"

static void amproj_logCriticalEvent(NSString *name, NSDictionary *fields) { (void)name; (void)fields; }
static NSString *amproj_currentProjectTitle(UIViewController *page) { (void)page; return @"本次导出"; }
extern void *AMProjMakeExportSourceFixture(const void *url);
// AMPROJ_PRODUCTION_SHARE_UI

static NSURL *makeVideo(void) {
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"current.mp4"]];
    [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:nil];
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{AVVideoCodecKey:AVVideoCodecTypeH264, AVVideoWidthKey:@480, AVVideoHeightKey:@270}];
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32ARGB),(id)kCVPixelBufferWidthKey:@480,(id)kCVPixelBufferHeightKey:@270,(id)kCVPixelBufferCGImageCompatibilityKey:@YES,(id)kCVPixelBufferCGBitmapContextCompatibilityKey:@YES}];
    [writer addInput:input]; [writer startWriting]; [writer startSessionAtSourceTime:kCMTimeZero];
    for(int i=0;i<30;i++) {
        while(!input.readyForMoreMediaData) [NSThread sleepForTimeInterval:0.01];
        CVPixelBufferRef buffer = NULL;
        CVPixelBufferPoolCreatePixelBuffer(NULL,adaptor.pixelBufferPool,&buffer);
        CVPixelBufferLockBaseAddress(buffer,0);
        CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer),480,270,8,CVPixelBufferGetBytesPerRow(buffer),color,kCGImageAlphaNoneSkipFirst);
        CGContextSetRGBFillColor(context,0.12,0.15,0.25,1); CGContextFillRect(context,CGRectMake(0,0,480,270));
        CGContextSetRGBFillColor(context,0.20,0.85,0.72,1); CGContextFillRect(context,CGRectMake(35+i*3,45,200,170));
        CGContextSetRGBFillColor(context,0.92,0.45,0.59,1); CGContextFillEllipseInRect(context,CGRectMake(270,70,120,120));
        CGContextRelease(context); CGColorSpaceRelease(color);
        CVPixelBufferUnlockBaseAddress(buffer,0);
        NSCAssert([adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(i,30)],@"video fixture write");
        CVPixelBufferRelease(buffer);
    }
    [input markAsFinished];
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{dispatch_semaphore_signal(done);}];
    NSCAssert(dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC))==0,@"video fixture timed out");
    NSCAssert(writer.status==AVAssetWriterStatusCompleted,@"video fixture failed");
    return url;
}

@interface SharePreviewDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic) UIWindow *window;
@end
@implementation SharePreviewDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window=[[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController=[UIViewController new]; [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURL *url=makeVideo();
        UIViewController *source=CFBridgingRelease(AMProjMakeExportSourceFixture((__bridge const void *)url));
        NSURL *oldURL=[url.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"previous.mp4"];
        [NSFileManager.defaultManager removeItemAtURL:oldURL error:nil];
        NSCAssert([NSFileManager.defaultManager copyItemAtURL:url toURL:oldURL error:nil],@"old output fixture");
        [source setValue:oldURL forKey:@"videoURL"];
        NSCAssert(AMProjReplicaShareVideo(source)==nil,@"conflicting old KVC output must not be played");
        [source setValue:nil forKey:@"videoURL"];
        AMProjShareVideoReplicaVC *page=(id)AMProjReplicaShareVideo(source);
        NSCAssert([page isKindOfClass:AMProjShareVideoReplicaVC.class],@"Swift source must open dark completion, not native fallback");
        NSCAssert([page.videoURL isEqual:url],@"preview must use this completion's output");
        self.window.rootViewController=page;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(), ^{
            [page.player pause];
            NSURL *documents=[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
            NSMutableDictionary *reports=[NSMutableDictionary dictionary];
            for(NSDictionary *scenario in @[
                @{ @"name":@"iphone", @"width":@390, @"height":@844 },
                @{ @"name":@"ipad-portrait", @"width":@1024, @"height":@1366 },
                @{ @"name":@"ipad-landscape", @"width":@1366, @"height":@1024 }
            ]) {
                BOOL tablet=[NSProcessInfo.processInfo.arguments containsObject:@"--ipad"];
                if([scenario[@"name"] hasPrefix:@"ipad"] != tablet) continue;
                CGSize size=CGSizeMake([scenario[@"width"] doubleValue],[scenario[@"height"] doubleValue]);
                page.view.frame=(CGRect){CGPointZero,size};
                for(int pass=0;pass<3;pass++){[page.view setNeedsLayout];[page.view layoutIfNeeded];}
                UIView *preview=[page.view viewWithTag:9001];
                NSMutableArray *buttons=[NSMutableArray array], *queue=[NSMutableArray arrayWithObject:page.view];
                BOOL controlsVisible=YES;
                while(queue.count){UIView *view=queue.firstObject;[queue removeObjectAtIndex:0];[queue addObjectsFromArray:view.subviews];
                    if([view isKindOfClass:UIButton.class]){UIButton *button=(id)view;NSString *title=button.currentTitle;
                        if([@[@"节省",@"分享",@"关闭"] containsObject:title]){[buttons addObject:title];CGRect rect=[view convertRect:view.bounds toView:page.view];controlsVisible &= CGRectContainsRect(page.view.bounds,rect) && rect.size.height>1;}}}
                CGRect playerRect=page.playerLayer.frame;
                BOOL playerFits=CGRectContainsRect(CGRectInset(preview.bounds,-1,-1),playerRect);
                NSDictionary *report=@{@"darkPage":@([page isKindOfClass:AMProjShareVideoReplicaVC.class]),@"currentOutput":@([page.videoURL isEqual:url]),@"conflictingOutputRejected":@YES,@"tabletTraits":@(page.traitCollection.userInterfaceIdiom==UIUserInterfaceIdiomPad),@"buttons":buttons,@"controlsVisible":@(controlsVisible),@"previewWidth":@(preview.bounds.size.width),@"playerFits":@(playerFits),@"filmstripFrames":@(page.filmstripStack.arrangedSubviews.count),@"fullScreen":@(page.modalPresentationStyle==UIModalPresentationFullScreen),@"width":@(size.width),@"height":@(size.height)};
                reports[scenario[@"name"]]=report;
                UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithSize:size];
                UIImage *image=[renderer imageWithActions:^(UIGraphicsImageRendererContext *context){(void)context;[page.view drawViewHierarchyInRect:page.view.bounds afterScreenUpdates:YES];}];
                [UIImagePNGRepresentation(image) writeToURL:[documents URLByAppendingPathComponent:[scenario[@"name"] stringByAppendingString:@".png"]] atomically:YES];
            }
            [[NSJSONSerialization dataWithJSONObject:reports options:NSJSONWritingPrettyPrinted error:nil] writeToURL:[documents URLByAppendingPathComponent:@"share-ui-report.json"] atomically:YES];
        });
    });
    return YES;
}
@end
int main(int argc,char **argv){@autoreleasepool{return UIApplicationMain(argc,argv,nil,NSStringFromClass(SharePreviewDelegate.class));}}
