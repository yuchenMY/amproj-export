// 猫鹤 AM · 设备防复制授权管理器（老用户静默迁移 + 24 小时离线验签 + 新设备/换证书居中确认弹窗）。
#import "AMDeviceAuthorization.h"
#import "AMDeviceAuthorizationKey.h"
#import "AMDeviceLeaseVerifier.h"
#import "AMProjZIPWriter.h"
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <Security/Security.h>

static NSString *const AMDeviceAuthOrigin = @"https://am.ayakameow.cn";
static NSTimeInterval const AMDeviceAuthRenewThreshold = 12 * 3600.0;

static BOOL AMAuthTrustedURL(NSURL *url, NSString *pathPrefix) {
    return [url.scheme.lowercaseString isEqual:@"https"] &&
           [url.host.lowercaseString isEqual:@"am.ayakameow.cn"] &&
           !url.user.length && !url.password.length &&
           (!url.port || url.port.integerValue == 443) &&
           [url.path hasPrefix:pathPrefix];
}

static UIColor *AMAuthInk(void) { return [UIColor colorWithRed:0.141 green:0.149 blue:0.216 alpha:1]; }
static UIColor *AMAuthAccent(void) { return [UIColor colorWithRed:0.043 green:0.486 blue:0.451 alpha:1]; }
static UIColor *AMAuthAccentSoft(void) { return [UIColor colorWithRed:0.929 green:0.969 blue:0.953 alpha:1]; }
static UIColor *AMAuthMuted(void) { return [UIColor colorWithRed:0.455 green:0.482 blue:0.471 alpha:1]; }

static NSString *AMAuthBase64URL(NSData *bytes) {
    NSString *encoded = [bytes base64EncodedStringWithOptions:0];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [encoded stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSData *AMAuthChallengeBytes(NSDictionary *challenge) {
    NSString *purpose = [challenge[@"purpose"] isKindOfClass:NSString.class] ? challenge[@"purpose"] : @"";
    NSString *nonce = [challenge[@"nonce"] isKindOfClass:NSString.class] ? challenge[@"nonce"] : @"";
    NSString *deviceId = [challenge[@"deviceId"] isKindOfClass:NSString.class] ? challenge[@"deviceId"] : @"";
    NSString *teamId = [challenge[@"teamId"] isKindOfClass:NSString.class] ? challenge[@"teamId"] : @"";
    NSString *bundleId = [challenge[@"bundleId"] isKindOfClass:NSString.class] ? challenge[@"bundleId"] : @"";
    NSString *channel = [challenge[@"channel"] isKindOfClass:NSString.class] ? challenge[@"channel"] : @"";
    NSNumber *expiresAt = [challenge[@"expiresAt"] isKindOfClass:NSNumber.class] ? challenge[@"expiresAt"] : @0;
    if (!purpose.length || !nonce.length || !deviceId.length || !teamId.length || !bundleId.length || !channel.length) return nil;
    NSString *keyId = [challenge[@"keyId"] isKindOfClass:NSString.class] ? challenge[@"keyId"] : @"";
    if (!keyId.length) return nil;
    NSString *joined = [@[
        @"meow-device-proof-v1", purpose, nonce, deviceId, teamId, bundleId, channel, keyId,
        [NSString stringWithFormat:@"%lld", expiresAt.longLongValue]
    ] componentsJoinedByString:@"\n"];
    return [joined dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *AMAuthDefaultChannel(void) {
    NSString *raw = NSBundle.mainBundle.infoDictionary[@"AMProjReleaseChannel"];
    if ([raw isKindOfClass:NSString.class] && [raw isEqualToString:@"beta"]) return @"beta";
    return @"production";
}

static NSMutableDictionary *AMAuthLeaseKeychainQuery(void) {
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: am_dlv_keychainService(),
        (__bridge id)kSecAttrAccount: @"lease",
    } mutableCopy];
}

static void AMAuthSaveLeaseRecord(NSString *lease, NSString *deviceId, NSString *channel) {
    if (!lease.length || !deviceId.length || !channel.length) return;
    NSData *payload = [NSJSONSerialization dataWithJSONObject:@{
        @"lease": lease,
        @"deviceId": deviceId,
        @"channel": channel,
    } options:0 error:nil];
    if (!payload.length) return;
    NSMutableDictionary *query = AMAuthLeaseKeychainQuery();
    NSDictionary *attrs = @{
        (__bridge id)kSecValueData: payload,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    };
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
    if (status == errSecItemNotFound) {
        [query addEntriesFromDictionary:attrs];
        SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    }
}

static void AMAuthClearLeaseRecord(void) {
    SecItemDelete((__bridge CFDictionaryRef)AMAuthLeaseKeychainQuery());
}

static UIViewController *AMAuthTopViewController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *item in ((UIWindowScene *)scene).windows) {
            if (item.isKeyWindow && item.windowLevel == UIWindowLevelNormal) { window = item; break; }
        }
        if (window) break;
    }
    UIViewController *top = window.rootViewController;
    for (NSUInteger depth = 0; top && depth < 24; depth++) {
        UIViewController *next = top.presentedViewController;
        if (!next && [top isKindOfClass:UINavigationController.class]) next = ((UINavigationController *)top).visibleViewController;
        if (!next && [top isKindOfClass:UITabBarController.class]) next = ((UITabBarController *)top).selectedViewController;
        if (!next || next == top) break;
        top = next;
    }
    return top;
}

// ── 备份本机工程（防止未确认设备用户丢失本地工程） ──────────────────────

@interface AMAuthSceneRefs : NSObject <NSXMLParserDelegate>
@property(nonatomic, strong) NSMutableSet<NSString *> *names;
@property(nonatomic, copy) NSString *title;
@end

@implementation AMAuthSceneRefs
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qualifiedName attributes:(NSDictionary<NSString *, NSString *> *)attributes {
    (void)parser; (void)namespaceURI; (void)qualifiedName;
    if ([name isEqual:@"scene"] && !self.title) self.title = attributes[@"title"] ?: @"工程";
    for (NSString *value in attributes.allValues) {
        NSString *ref = nil;
        if ([value.lowercaseString hasPrefix:@"am-internal:///"]) ref = [value substringFromIndex:15];
        else if ([value.lowercaseString hasPrefix:@"amproj:"]) ref = [value substringFromIndex:7];
        if (ref.length) [self.names addObject:ref];
    }
}
@end

static NSArray<NSURL *> *AMAuthExportAllLocalProjects(NSURL *tempDir, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *library = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    NSArray<NSURL *> *roots = [fm contentsOfDirectoryAtURL:library includingPropertiesForKeys:nil options:0 error:error];
    if (!roots) return nil;
    NSMutableDictionary<NSString *, NSData *> *scenes = [NSMutableDictionary dictionary];
    for (NSURL *file in roots) {
        if (![file.pathExtension.lowercaseString isEqual:@"xml"] ||
            ![[NSUUID alloc] initWithUUIDString:file.lastPathComponent.stringByDeletingPathExtension]) continue;
        NSData *data = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedIfSafe error:error];
        if (data.length) scenes[file.lastPathComponent] = data;
    }
    if (!scenes.count) {
        if (error) *error = [NSError errorWithDomain:@"AMDeviceAuth" code:1 userInfo:@{NSLocalizedDescriptionKey: @"本机暂无可备份的工程"}];
        return nil;
    }
    NSMutableDictionary<NSString *, NSURL *> *resources = [NSMutableDictionary dictionary];
    NSURL *depDir = [library URLByAppendingPathComponent:@"project-dependencies" isDirectory:YES];
    if ([fm fileExistsAtPath:depDir.path]) {
        for (NSURL *file in ([fm contentsOfDirectoryAtURL:depDir includingPropertiesForKeys:nil options:0 error:nil] ?: @[])) {
            resources[file.lastPathComponent] = file;
        }
    }
    if (![fm createDirectoryAtURL:tempDir withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    NSMutableArray<NSURL *> *outputs = [NSMutableArray array];
    for (NSString *name in [scenes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        AMAuthSceneRefs *refs = [AMAuthSceneRefs new];
        refs.names = [NSMutableSet set];
        NSXMLParser *parser = [[NSXMLParser alloc] initWithData:scenes[name]];
        parser.shouldResolveExternalEntities = NO;
        parser.delegate = refs;
        [parser parse];
        NSMutableDictionary *included = [NSMutableDictionary dictionary];
        for (NSString *r in refs.names) {
            if (resources[r]) included[r] = resources[r];
        }
        NSString *title = refs.title ?: @"工程";
        title = [[title componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:\n\r"]] componentsJoinedByString:@"-"];
        if (title.length > 60) title = [title substringToIndex:60];
        NSURL *outURL = [tempDir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.amproj", title, name.stringByDeletingPathExtension]];
        if (AMProjZIPWriteProjectArchiveFiles(outURL, @{name: scenes[name]}, included, nil, error)) {
            [outputs addObject:outURL];
        }
    }
    return outputs;
}

// ── 网页确认容器（嵌入 WKWebView + 描述文件拉起 + JS/轮询双回传） ────────

@class AMDeviceAuthWebController;
@protocol AMDeviceAuthWebDelegate <NSObject>
- (void)authWebController:(AMDeviceAuthWebController *)controller
     didConfirmDeviceId:(NSString *)deviceId
                channel:(NSString *)channel
         confirmationId:(NSString *)confirmationId;
- (void)authWebControllerDidCancel:(AMDeviceAuthWebController *)controller errorMessage:(nullable NSString *)message;
@end

@interface AMDeviceAuthWebController : UIViewController <WKNavigationDelegate, WKScriptMessageHandler, NSURLSessionTaskDelegate>
@property(nonatomic, weak) id<AMDeviceAuthWebDelegate> delegate;
@property(nonatomic, strong) NSURL *confirmURL;
@property(nonatomic, copy) NSString *sessionToken;
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, strong) NSURLSession *pollSession;
@property(nonatomic, strong) id foregroundObserver;
@property(nonatomic) BOOL finished;
@end

@implementation AMDeviceAuthWebController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.title = @"网站设备确认";
    self.view.backgroundColor = [UIColor colorWithRed:0.961 green:0.973 blue:0.969 alpha:1];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(cancelTapped)];

    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    [cfg.userContentController addScriptMessageHandler:self name:@"amDeviceAuth"];
    self.webView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:cfg];
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.navigationDelegate = self;
    [self.view addSubview:self.webView];

    NSURLSessionConfiguration *sc = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    sc.timeoutIntervalForRequest = 15;
    sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    self.pollSession = [NSURLSession sessionWithConfiguration:sc delegate:self delegateQueue:NSOperationQueue.mainQueue];

    __weak typeof(self) weakSelf = self;
    self.foregroundObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        if (weakSelf && !weakSelf.finished) {
            [weakSelf.webView reload];
            [weakSelf pollStatusOnce];
        }
    }];

    [self.webView loadRequest:[NSURLRequest requestWithURL:self.confirmURL]];
    [self schedulePoll];
}

- (void)cleanup {
    self.finished = YES;
    if (self.foregroundObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.foregroundObserver];
        self.foregroundObserver = nil;
    }
    [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"amDeviceAuth"];
    self.webView.navigationDelegate = nil;
    [self.pollSession invalidateAndCancel];
}

- (void)dealloc {
    if (!self.finished) [self cleanup];
}

- (void)cancelTapped {
    [self cleanup];
    id<AMDeviceAuthWebDelegate> del = self.delegate;
    [self dismissViewControllerAnimated:YES completion:^{
        [del authWebControllerDidCancel:self errorMessage:nil];
    }];
}

- (void)completeWithDeviceId:(NSString *)deviceId channel:(NSString *)channel confirmationId:(NSString *)confirmationId {
    if (self.finished || !deviceId.length || !channel.length || !confirmationId.length) return;
    [self cleanup];
    id<AMDeviceAuthWebDelegate> del = self.delegate;
    [self dismissViewControllerAnimated:YES completion:^{
        [del authWebController:self didConfirmDeviceId:deviceId channel:channel confirmationId:confirmationId];
    }];
}

- (void)schedulePoll {
    if (self.finished) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (weakSelf && !weakSelf.finished) [weakSelf pollStatusOnce];
    });
}

- (void)pollStatusOnce {
    if (self.finished || !self.sessionToken.length) return;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/device-authorization/session/%@/status", AMDeviceAuthOrigin, self.sessionToken]];
    if (!AMAuthTrustedURL(url, @"/api/device-authorization/session/")) return;
    __weak typeof(self) weakSelf = self;
    [[self.pollSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!weakSelf || weakSelf.finished) return;
        NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id obj = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (!error && code == 200 && [obj isKindOfClass:NSDictionary.class]) {
            NSString *status = [obj[@"status"] isKindOfClass:NSString.class] ? obj[@"status"] : @"";
            if ([status isEqualToString:@"confirmed"]) {
                NSString *devId = [obj[@"deviceId"] isKindOfClass:NSString.class] ? obj[@"deviceId"] : @"";
                NSString *chan = [obj[@"channel"] isKindOfClass:NSString.class] ? obj[@"channel"] : @"";
                NSString *confId = [obj[@"confirmationId"] isKindOfClass:NSString.class] ? obj[@"confirmationId"] : @"";
                [weakSelf completeWithDeviceId:devId channel:chan confirmationId:confId];
                return;
            }
        }
        [weakSelf schedulePoll];
    }] resume];
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (self.finished || ![message.name isEqualToString:@"amDeviceAuth"]) return;
    NSURL *originURL = message.frameInfo.request.URL;
    if (!AMAuthTrustedURL(originURL, @"/authorize-device/")) return;
    if (![message.body isKindOfClass:NSDictionary.class]) return;
    NSDictionary *body = message.body;
    if ([body[@"status"] isEqual:@"confirmed"]) {
        NSString *devId = [body[@"deviceId"] isKindOfClass:NSString.class] ? body[@"deviceId"] : @"";
        NSString *chan = [body[@"channel"] isKindOfClass:NSString.class] ? body[@"channel"] : @"";
        NSString *confId = [body[@"confirmationId"] isKindOfClass:NSString.class] ? body[@"confirmationId"] : @"";
        [self completeWithDeviceId:devId channel:chan confirmationId:confId];
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSURL *url = action.request.URL;
    BOOL trusted = AMAuthTrustedURL(url, @"/");
    BOOL profile = trusted && [url.path hasPrefix:@"/udid/mobileconfig/"];
    if (profile) {
        decisionHandler(WKNavigationActionPolicyCancel);
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        return;
    }
    if (trusted) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)task; (void)response; (void)request;
    completionHandler(nil);
}
@end

// ── 严格居中拦截弹窗（不可跳过，保留“备份工程”入口） ────────────────────

@class AMDeviceAuthorizationManager;
@interface AMDeviceAuthGateController : UIViewController <UIDocumentPickerDelegate, AMDeviceAuthWebDelegate>
@property(nonatomic, weak) AMDeviceAuthorizationManager *manager;
@property(nonatomic, strong) UIView *promptStack;
@property(nonatomic, strong) UIView *successStack;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *descLabel;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic, strong) UIButton *primaryButton;
@property(nonatomic, strong) UIButton *backupButton;
@property(nonatomic, strong) UIButton *retryButton;
@property(nonatomic, strong) UIActivityIndicatorView *spinner;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL backupBusy;
@property(nonatomic, strong) NSURL *backupDir;
- (void)setBusy:(BOOL)busy status:(nullable NSString *)status;
- (void)showSuccessState;
@end

// ── 核心授权管理器 ──────────────────────────────────────────────────────

@interface AMDeviceAuthorizationManager : NSObject <NSURLSessionTaskDelegate>
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) AMDeviceAuthGateController *gate;
@property(nonatomic) BOOL installed;
@property(nonatomic) BOOL networkBusy;
@property(nonatomic) BOOL migrationAttempted;
@property(nonatomic) BOOL authorizedState;
@property(nonatomic) NSTimeInterval leaseExpiresAt;
@property(nonatomic) NSTimeInterval lastSilentCheckAt;
@property(nonatomic) NSUInteger presentRetries;
@property(nonatomic) BOOL presentRetryScheduled;
+ (instancetype)shared;
- (void)install;
- (BOOL)isAuthorized;
- (void)evaluateAndSync:(BOOL)force;
- (void)presentGateIfNeeded;
- (void)beginWebsiteConfirmationFromGate:(AMDeviceAuthGateController *)gate;
- (void)completeConfirmationWithDeviceId:(NSString *)deviceId
                                 channel:(NSString *)channel
                          confirmationId:(NSString *)confirmationId
                                fromGate:(AMDeviceAuthGateController *)gate;
- (void)dismissGateAfterSuccess;
@end

@implementation AMDeviceAuthGateController
- (UIButton *)makeSecondaryButton:(NSString *)title action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    [btn setTitleColor:AMAuthMuted() forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:0.65 alpha:1] forState:UIControlStateDisabled];
    [btn.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.view.backgroundColor = [UIColor colorWithRed:0.102 green:0.125 blue:0.141 alpha:0.36];

    UIView *card = [UIView new];
    card.backgroundColor = UIColor.whiteColor;
    card.layer.cornerRadius = 26;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.10;
    card.layer.shadowRadius = 24;
    card.layer.shadowOffset = CGSizeMake(0, 10);
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];

    // Prompt content
    UIView *badge = [UIView new];
    badge.backgroundColor = AMAuthAccentSoft();
    badge.layer.cornerRadius = 13;
    UIImageView *shield = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.shield.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:21 weight:UIImageSymbolWeightSemibold]]];
    shield.tintColor = AMAuthAccent();
    shield.translatesAutoresizingMaskIntoConstraints = NO;
    [badge addSubview:shield];
    [NSLayoutConstraint activateConstraints:@[
        [badge.widthAnchor constraintEqualToConstant:44], [badge.heightAnchor constraintEqualToConstant:44],
        [shield.centerXAnchor constraintEqualToAnchor:badge.centerXAnchor], [shield.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
    ]];

    UILabel *caption = [UILabel new];
    caption.text = @"猫鹤 AM";
    caption.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    caption.textColor = AMAuthMuted();
    UILabel *subhead = [UILabel new];
    subhead.text = @"设备授权";
    subhead.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    subhead.textColor = AMAuthInk();
    UIStackView *brandText = [[UIStackView alloc] initWithArrangedSubviews:@[caption, subhead]];
    brandText.axis = UILayoutConstraintAxisVertical;
    brandText.spacing = 2;
    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[badge, brandText]];
    heading.axis = UILayoutConstraintAxisHorizontal;
    heading.alignment = UIStackViewAlignmentCenter;
    heading.spacing = 12;

    self.titleLabel = [UILabel new];
    self.titleLabel.text = @"确认设备，继续使用";
    self.titleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    self.titleLabel.textColor = AMAuthInk();
    self.titleLabel.numberOfLines = 0;

    self.descLabel = [UILabel new];
    self.descLabel.text = @"首次使用此版本或更换签名证书时，需要确认你在网站登记的设备。完成一次后，即可正常离线使用。";
    self.descLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    self.descLabel.textColor = AMAuthMuted();
    self.descLabel.numberOfLines = 0;

    UILabel *note = [UILabel new];
    note.text = @"• 仅首次或换证书时确认，不会修改或清空本机工程";
    note.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    note.textColor = [UIColor colorWithRed:0.48 green:0.52 blue:0.50 alpha:1];
    note.numberOfLines = 0;

    self.primaryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.primaryButton setTitle:@"前往确认" forState:UIControlStateNormal];
    self.primaryButton.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    self.primaryButton.backgroundColor = AMAuthAccent();
    [self.primaryButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.primaryButton setTitleColor:[UIColor colorWithWhite:1 alpha:0.75] forState:UIControlStateDisabled];
    self.primaryButton.layer.cornerRadius = 13;
    [self.primaryButton.heightAnchor constraintEqualToConstant:49].active = YES;
    [self.primaryButton addTarget:self action:@selector(confirmTapped) forControlEvents:UIControlEventTouchUpInside];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = AMAuthAccent();
    self.spinner.hidesWhenStopped = YES;

    self.statusLabel = [UILabel new];
    self.statusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    self.statusLabel.textColor = AMAuthMuted();
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;

    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.spinner, self.statusLabel]];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.spacing = 8;

    UIView *divider = [UIView new];
    divider.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1];
    [divider.heightAnchor constraintEqualToConstant:1].active = YES;

    self.backupButton = [self makeSecondaryButton:@"备份本机工程" action:@selector(backupTapped)];
    self.retryButton = [self makeSecondaryButton:@"重新检查" action:@selector(retryTapped)];
    UIStackView *secondaryRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.backupButton, self.retryButton]];
    secondaryRow.axis = UILayoutConstraintAxisHorizontal;
    secondaryRow.distribution = UIStackViewDistributionFillEqually;
    secondaryRow.spacing = 8;

    UIStackView *prompt = [[UIStackView alloc] initWithArrangedSubviews:@[
        heading, self.titleLabel, self.descLabel, note, self.primaryButton, statusRow, divider, secondaryRow
    ]];
    prompt.axis = UILayoutConstraintAxisVertical;
    prompt.spacing = 14;
    [prompt setCustomSpacing:20 afterView:heading];
    [prompt setCustomSpacing:10 afterView:self.titleLabel];
    [prompt setCustomSpacing:18 afterView:note];
    [prompt setCustomSpacing:8 afterView:self.primaryButton];
    [prompt setCustomSpacing:6 afterView:divider];
    prompt.translatesAutoresizingMaskIntoConstraints = NO;
    self.promptStack = prompt;
    [card addSubview:prompt];

    // Success content (hidden initially)
    UIView *okCircle = [UIView new];
    okCircle.backgroundColor = AMAuthAccentSoft();
    okCircle.layer.cornerRadius = 28;
    UIImageView *okIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightBold]]];
    okIcon.tintColor = AMAuthAccent();
    okIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [okCircle addSubview:okIcon];
    [NSLayoutConstraint activateConstraints:@[
        [okCircle.widthAnchor constraintEqualToConstant:56], [okCircle.heightAnchor constraintEqualToConstant:56],
        [okIcon.centerXAnchor constraintEqualToAnchor:okCircle.centerXAnchor], [okIcon.centerYAnchor constraintEqualToAnchor:okCircle.centerYAnchor],
    ]];
    UIStackView *okWrap = [[UIStackView alloc] initWithArrangedSubviews:@[okCircle]];
    okWrap.axis = UILayoutConstraintAxisVertical;
    okWrap.alignment = UIStackViewAlignmentCenter;

    UILabel *okTitle = [UILabel new];
    okTitle.text = @"设备已确认";
    okTitle.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    okTitle.textColor = AMAuthInk();
    okTitle.textAlignment = NSTextAlignmentCenter;

    UILabel *okDesc = [UILabel new];
    okDesc.text = @"现在可以正常使用猫鹤 AM。\n本机工程都完好保留，继续创作吧。";
    okDesc.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    okDesc.textColor = AMAuthMuted();
    okDesc.numberOfLines = 0;
    okDesc.textAlignment = NSTextAlignmentCenter;

    UIButton *finishBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [finishBtn setTitle:@"继续使用" forState:UIControlStateNormal];
    finishBtn.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    finishBtn.backgroundColor = AMAuthAccent();
    [finishBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    finishBtn.layer.cornerRadius = 13;
    [finishBtn.heightAnchor constraintEqualToConstant:49].active = YES;
    [finishBtn addTarget:self action:@selector(finishTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *success = [[UIStackView alloc] initWithArrangedSubviews:@[okWrap, okTitle, okDesc, finishBtn]];
    success.axis = UILayoutConstraintAxisVertical;
    success.spacing = 14;
    [success setCustomSpacing:24 afterView:okDesc];
    success.translatesAutoresizingMaskIntoConstraints = NO;
    success.hidden = YES;
    self.successStack = success;
    [card addSubview:success];

    NSLayoutConstraint *preferredWidth = [card.widthAnchor constraintEqualToConstant:332];
    preferredWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
        preferredWidth,
        [card.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor constant:-44],
        [prompt.topAnchor constraintEqualToAnchor:card.topAnchor constant:24],
        [prompt.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
        [prompt.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22],
        [prompt.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22],
        [success.topAnchor constraintEqualToAnchor:card.topAnchor constant:30],
        [success.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-22],
        [success.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22],
        [success.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22],
    ]];
}

- (void)setBusy:(BOOL)busy status:(NSString *)status {
    self.busy = busy;
    self.primaryButton.enabled = !busy && !self.backupBusy;
    self.retryButton.enabled = !busy && !self.backupBusy;
    self.statusLabel.text = status ?: @"";
    if (busy) [self.spinner startAnimating];
    else [self.spinner stopAnimating];
}

- (void)showSuccessState {
    [self setBusy:NO status:nil];
    self.promptStack.hidden = YES;
    self.successStack.hidden = NO;
}

- (void)confirmTapped {
    if (self.busy || self.backupBusy) return;
    [self.manager beginWebsiteConfirmationFromGate:self];
}

- (void)retryTapped {
    if (self.busy || self.backupBusy) return;
    [self setBusy:YES status:@"正在重新检查设备授权…"];
    [self.manager evaluateAndSync:YES];
}

- (void)finishTapped {
    [self.manager dismissGateAfterSuccess];
}

- (void)backupTapped {
    if (self.backupBusy || self.busy) return;
    self.backupBusy = YES;
    self.backupButton.enabled = NO;
    self.primaryButton.enabled = NO;
    [self setBusy:YES status:@"正在打包本机工程，请勿退出应用…"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *err = nil;
        NSURL *dir = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:[@"AMAuthBackup-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
        NSArray<NSURL *> *files = AMAuthExportAllLocalProjects(dir, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!files.count) {
                [NSFileManager.defaultManager removeItemAtURL:dir error:nil];
                self.backupBusy = NO;
                self.backupButton.enabled = YES;
                [self setBusy:NO status:err.localizedDescription ?: @"本机暂无可备份的工程"];
                return;
            }
            self.backupDir = dir;
            [self setBusy:NO status:@"请选择保存位置以导出本机工程"];
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:files asCopy:YES];
            picker.delegate = self;
            [self presentViewController:picker animated:YES completion:nil];
        });
    });
}

- (void)finishBackup:(BOOL)saved {
    if (self.backupDir) [NSFileManager.defaultManager removeItemAtURL:self.backupDir error:nil];
    self.backupDir = nil;
    self.backupBusy = NO;
    self.backupButton.enabled = YES;
    [self setBusy:NO status:saved ? @"工程备份已导出，请继续完成设备确认。" : @"备份已取消，本机工程未受影响。"];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    [self finishBackup:urls.count > 0];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    [self finishBackup:NO];
}

- (void)authWebController:(AMDeviceAuthWebController *)controller didConfirmDeviceId:(NSString *)deviceId channel:(NSString *)channel confirmationId:(NSString *)confirmationId {
    (void)controller;
    [self.manager completeConfirmationWithDeviceId:deviceId channel:channel confirmationId:confirmationId fromGate:self];
}

- (void)authWebControllerDidCancel:(AMDeviceAuthWebController *)controller errorMessage:(NSString *)message {
    (void)controller;
    [self setBusy:NO status:message ?: @"未完成网站确认，请点击「前往确认」重试。"];
}
@end

@implementation AMDeviceAuthorizationManager
+ (instancetype)shared {
    static AMDeviceAuthorizationManager *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [self new];
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 18;
        cfg.timeoutIntervalForResource = 30;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        instance.session = [NSURLSession sessionWithConfiguration:cfg delegate:instance delegateQueue:NSOperationQueue.mainQueue];
    });
    return instance;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)task; (void)response; (void)request;
    // Never forward authorization tokens or device proofs across HTTP redirects.
    completionHandler(nil);
}

- (void)postJSONPath:(NSString *)path body:(NSDictionary *)body completion:(void (^)(NSDictionary * _Nullable, NSInteger, NSError * _Nullable))completion {
    NSURL *url = [NSURL URLWithString:[AMDeviceAuthOrigin stringByAppendingString:path]];
    if (!AMAuthTrustedURL(url, @"/api/device-authorization/")) {
        if (completion) completion(nil, 0, [NSError errorWithDomain:@"AMDeviceAuth" code:-1 userInfo:nil]);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body ?: @{} options:0 error:nil];
    [[self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSDictionary *dict = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(dict, code, error);
        });
    }] resume];
}

- (BOOL)refreshLocalLeaseValidity {
    NSDictionary *rec = am_dlv_loadStoredLeaseRecord();
    NSString *lease = [rec[@"lease"] isKindOfClass:NSString.class] ? rec[@"lease"] : nil;
    NSString *deviceId = [rec[@"deviceId"] isKindOfClass:NSString.class] ? rec[@"deviceId"] : nil;
    NSString *channel = [rec[@"channel"] isKindOfClass:NSString.class] ? rec[@"channel"] : nil;
    NSString *teamId = nil;
    NSTimeInterval exp = 0;
    BOOL valid = AMDeviceAuthorizationReadEmbeddedProfile(&teamId, NULL) &&
                 AMDeviceAuthorizationVerifyLeaseWithExpiry(lease, AMDeviceAuthorizationPinnedIssuerPoint(),
                     deviceId, teamId, channel, NSDate.date, &exp);
    BOOL changed = (self.authorizedState != valid);
    self.authorizedState = valid;
    self.leaseExpiresAt = valid ? exp : 0;
    if (changed) {
        AMDeviceLeaseVerifyStoredCached(YES);
        [NSNotificationCenter.defaultCenter postNotificationName:AMDeviceAuthorizationStateDidChangeNotification object:nil];
    }
    return valid;
}

- (BOOL)isAuthorized {
    if (self.authorizedState && self.leaseExpiresAt > NSDate.date.timeIntervalSince1970) {
        return YES;
    }
    return [self refreshLocalLeaseValidity];
}

- (void)install {
    if (self.installed) return;
    self.installed = YES;
    [self refreshLocalLeaseValidity];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    __weak typeof(self) weakSelf = self;
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        [weakSelf evaluateAndSync:NO];
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        [weakSelf evaluateAndSync:NO];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf evaluateAndSync:NO];
    });
}

- (void)acceptLease:(NSString *)lease deviceId:(NSString *)deviceId channel:(NSString *)channel interactive:(BOOL)interactive {
    NSString *teamId = nil;
    NSTimeInterval exp = 0;
    if (!AMDeviceAuthorizationReadEmbeddedProfile(&teamId, NULL) ||
        !AMDeviceAuthorizationVerifyLeaseWithExpiry(lease, AMDeviceAuthorizationPinnedIssuerPoint(),
            deviceId, teamId, channel, NSDate.date, &exp)) {
        if (interactive) [self.gate setBusy:NO status:@"授权凭证验签失败，请联系管理员或重试。"];
        return;
    }
    AMAuthSaveLeaseRecord(lease, deviceId, channel);
    self.authorizedState = YES;
    self.leaseExpiresAt = exp;
    AMDeviceLeaseVerifyStoredCached(YES);
    [NSNotificationCenter.defaultCenter postNotificationName:AMDeviceAuthorizationStateDidChangeNotification object:nil];
    if (interactive && self.gate) {
        [self.gate showSuccessState];
    } else if (self.gate.presentingViewController) {
        [self dismissGateAfterSuccess];
    }
}

- (void)handleRevokedOrConfirm:(NSInteger)statusCode clearLease:(BOOL)clearLease message:(nullable NSString *)message {
    if (clearLease) {
        AMAuthClearLeaseRecord();
        self.authorizedState = NO;
        self.leaseExpiresAt = 0;
        AMDeviceLeaseVerifyStoredCached(YES);
        [NSNotificationCenter.defaultCenter postNotificationName:AMDeviceAuthorizationStateDidChangeNotification object:nil];
    }
    [self presentGateIfNeeded];
    NSString *hint = message;
    if (!hint.length) {
        hint = (statusCode == 403) ? @"当前设备授权已失效，请联系管理员或前往网站核验。" : @"请完成一次网站设备确认后继续使用。";
    }
    [self.gate setBusy:NO status:hint];
}

- (void)signAndCompleteChallenge:(NSDictionary *)challenge
                        deviceId:(NSString *)deviceId
                          teamId:(NSString *)teamId
                        bundleId:(NSString *)bundleId
                         channel:(NSString *)channel
                  confirmationId:(nullable NSString *)confirmationId
                     interactive:(BOOL)interactive {
    NSData *msg = AMAuthChallengeBytes(challenge);
    if (!msg.length) {
        self.networkBusy = NO;
        if (interactive) [self.gate setBusy:NO status:@"授权挑战数据无效，请重试。"];
        return;
    }
    NSError *signErr = nil;
    NSData *sig = AMDeviceAuthorizationSignChallenge(msg, &signErr);
    if (!sig.length) {
        self.networkBusy = NO;
        if (interactive) [self.gate setBusy:NO status:@"无法调用本机安全密钥签名，请重启 App 后重试。"];
        return;
    }
    NSMutableDictionary *payload = [@{
        @"nonce": challenge[@"nonce"] ?: @"",
        @"signature": AMAuthBase64URL(sig),
        @"deviceId": deviceId,
        @"teamId": teamId,
        @"bundleId": bundleId,
        @"channel": channel,
    } mutableCopy];
    if (confirmationId.length) payload[@"confirmationId"] = confirmationId;
    [self postJSONPath:@"/api/device-authorization/complete" body:payload completion:^(NSDictionary *data, NSInteger code, NSError *error) {
        self.networkBusy = NO;
        if (!error && code == 200 && [data[@"state"] isEqual:@"authorized"] && [data[@"lease"] isKindOfClass:NSString.class]) {
            [self acceptLease:data[@"lease"] deviceId:deviceId channel:channel interactive:interactive];
            return;
        }
        if (code == 403 || code == 409) {
            [self handleRevokedOrConfirm:code clearLease:YES message:[data[@"error"] isKindOfClass:NSString.class] ? data[@"error"] : nil];
            return;
        }
        if (interactive) {
            [self.gate setBusy:NO status:@"无法连接授权服务器，请检查网络后重试。"];
        }
    }];
}

- (void)attemptSilentMigration {
    NSDictionary *authInfo = [NSBundle.mainBundle.infoDictionary[@"AMDeviceAuth"] isKindOfClass:NSDictionary.class]
        ? NSBundle.mainBundle.infoDictionary[@"AMDeviceAuth"] : nil;
    NSString *ticket = [authInfo[@"migrationTicket"] isKindOfClass:NSString.class] ? authInfo[@"migrationTicket"] : nil;
    NSString *teamId = nil, *profileSha256 = nil;
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    if (!ticket.length || !bundleId.length || !AMDeviceAuthorizationReadEmbeddedProfile(&teamId, &profileSha256)) {
        [self presentGateIfNeeded];
        return;
    }
    NSDictionary *jwk = AMDeviceAuthorizationPublicJWK(nil);
    if (!jwk) {
        [self presentGateIfNeeded];
        return;
    }
    self.networkBusy = YES;
    self.migrationAttempted = YES;
    [self postJSONPath:@"/api/device-authorization/migrate" body:@{
        @"migrationTicket": ticket,
        @"profileSha256": profileSha256,
        @"publicKey": jwk,
    } completion:^(NSDictionary *data, NSInteger code, NSError *error) {
        if (!error && code == 200 && [data[@"state"] isEqual:@"challenge"] && [data[@"challenge"] isKindOfClass:NSDictionary.class]) {
            NSString *devId = [data[@"deviceId"] isKindOfClass:NSString.class] ? data[@"deviceId"] : @"";
            NSString *chan = [data[@"channel"] isKindOfClass:NSString.class] ? data[@"channel"] : AMAuthDefaultChannel();
            NSString *confId = [data[@"confirmationId"] isKindOfClass:NSString.class] ? data[@"confirmationId"] : nil;
            [self signAndCompleteChallenge:data[@"challenge"] deviceId:devId teamId:teamId bundleId:bundleId channel:chan confirmationId:confId interactive:NO];
            return;
        }
        self.networkBusy = NO;
        if (code == 403) {
            [self handleRevokedOrConfirm:403 clearLease:YES message:@"当前设备授权已失效，请联系管理员。"];
        } else if (error) {
            // Network offline on first launch after update: allow retry when back online.
            self.migrationAttempted = NO;
            [self presentGateIfNeeded];
            [self.gate setBusy:NO status:@"首次升级需联网静默核验设备，请连网后点「重新检查」。"];
        } else {
            // Ticket rejected/consumed or new device -> require one-time website confirmation.
            [self presentGateIfNeeded];
        }
    }];
}

- (void)attemptSilentRenewalForRecord:(NSDictionary *)rec {
    NSString *deviceId = [rec[@"deviceId"] isKindOfClass:NSString.class] ? rec[@"deviceId"] : nil;
    NSString *channel = [rec[@"channel"] isKindOfClass:NSString.class] ? rec[@"channel"] : nil;
    NSString *teamId = nil;
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    if (!deviceId.length || !channel.length || !bundleId.length || !AMDeviceAuthorizationReadEmbeddedProfile(&teamId, NULL)) return;
    NSDictionary *jwk = AMDeviceAuthorizationPublicJWK(nil);
    if (!jwk) return;
    self.networkBusy = YES;
    self.lastSilentCheckAt = NSDate.date.timeIntervalSince1970;
    [self postJSONPath:@"/api/device-authorization/challenge" body:@{
        @"deviceId": deviceId,
        @"teamId": teamId,
        @"bundleId": bundleId,
        @"channel": channel,
        @"publicKey": jwk,
    } completion:^(NSDictionary *data, NSInteger code, NSError *error) {
        if (!error && code == 200 && [data[@"state"] isEqual:@"challenge"] && [data[@"challenge"] isKindOfClass:NSDictionary.class]) {
            [self signAndCompleteChallenge:data[@"challenge"] deviceId:deviceId teamId:teamId bundleId:bundleId channel:channel confirmationId:nil interactive:NO];
            return;
        }
        self.networkBusy = NO;
        if (code == 403 || code == 409) {
            // Device revoked or binding invalidated on server -> clear lease and lock immediately.
            [self handleRevokedOrConfirm:code clearLease:YES message:nil];
        }
        // Network error leaves an unexpired 24h lease valid offline.
    }];
}

- (void)evaluateAndSync:(BOOL)force {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive && !force) return;
    BOOL valid = [self refreshLocalLeaseValidity];
    if (valid) {
        if (self.gate.presentingViewController) [self dismissGateAfterSuccess];
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        NSTimeInterval remaining = self.leaseExpiresAt - now;
        BOOL due = force || remaining < AMDeviceAuthRenewThreshold || (now - self.lastSilentCheckAt) > 6 * 3600.0;
        if (due && !self.networkBusy) {
            NSDictionary *rec = am_dlv_loadStoredLeaseRecord();
            if (rec) [self attemptSilentRenewalForRecord:rec];
        }
        return;
    }

    if (self.networkBusy) return;
    // Try silent renewal if we previously had a stored deviceId (e.g. lease just expired after >24h offline).
    NSDictionary *staleRec = am_dlv_loadStoredLeaseRecord();
    if ([staleRec[@"deviceId"] isKindOfClass:NSString.class] && [staleRec[@"deviceId"] length]) {
        [self attemptSilentRenewalForRecord:staleRec];
        return;
    }
    // Try silent migration for pre-rollout old users carrying a website sign-job migration ticket.
    NSDictionary *authInfo = [NSBundle.mainBundle.infoDictionary[@"AMDeviceAuth"] isKindOfClass:NSDictionary.class]
        ? NSBundle.mainBundle.infoDictionary[@"AMDeviceAuth"] : nil;
    if ([authInfo[@"migrationTicket"] isKindOfClass:NSString.class] && [authInfo[@"migrationTicket"] length] &&
        (force || !self.migrationAttempted)) {
        [self attemptSilentMigration];
        return;
    }
    [self presentGateIfNeeded];
    if (force) [self.gate setBusy:NO status:@"请点击「前往确认」在网站完成一次设备确认。"];
}

- (void)presentGateIfNeeded {
    if ([self isAuthorized]) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (self.gate.presentingViewController) return;
    UIViewController *top = AMAuthTopViewController();
    if (!top || !top.viewIfLoaded.window || top.presentedViewController || top.transitionCoordinator ||
        top.isBeingPresented || top.isBeingDismissed) {
        if (!self.presentRetryScheduled && self.presentRetries < 16) {
            self.presentRetries++;
            self.presentRetryScheduled = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                weakSelf.presentRetryScheduled = NO;
                [weakSelf presentGateIfNeeded];
            });
        }
        return;
    }
    self.presentRetries = 0;
    AMDeviceAuthGateController *gate = [AMDeviceAuthGateController new];
    gate.manager = self;
    gate.modalPresentationStyle = UIModalPresentationOverFullScreen;
    gate.modalInPresentation = YES;
    self.gate = gate;
    [top presentViewController:gate animated:YES completion:nil];
}

- (void)beginWebsiteConfirmationFromGate:(AMDeviceAuthGateController *)gate {
    NSString *teamId = nil;
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    if (!bundleId.length || !AMDeviceAuthorizationReadEmbeddedProfile(&teamId, NULL)) {
        [gate setBusy:NO status:@"无法读取本机签名信息，请从官方网站重新安装。"];
        return;
    }
    NSError *keyErr = nil;
    NSDictionary *jwk = AMDeviceAuthorizationPublicJWK(&keyErr);
    if (!jwk) {
        [gate setBusy:NO status:@"无法初始化本机安全密钥，请重启 App 后重试。"];
        return;
    }
    [gate setBusy:YES status:@"正在创建网站设备确认会话…"];
    self.networkBusy = YES;
    [self postJSONPath:@"/api/device-authorization/session" body:@{
        @"teamId": teamId,
        @"bundleId": bundleId,
        @"channel": AMAuthDefaultChannel(),
        @"publicKey": jwk,
    } completion:^(NSDictionary *data, NSInteger code, NSError *error) {
        self.networkBusy = NO;
        NSString *token = [data[@"sessionToken"] isKindOfClass:NSString.class] ? data[@"sessionToken"] : nil;
        NSURL *confirmURL = [data[@"confirmUrl"] isKindOfClass:NSString.class] ? [NSURL URLWithString:data[@"confirmUrl"]] : nil;
        if (error || code != 200 || !token.length || !AMAuthTrustedURL(confirmURL, @"/authorize-device/")) {
            [gate setBusy:NO status:[data[@"error"] isKindOfClass:NSString.class] ? data[@"error"] : @"暂时无法连接确认服务，请检查网络后重试。"];
            return;
        }
        [gate setBusy:NO status:nil];
        AMDeviceAuthWebController *web = [AMDeviceAuthWebController new];
        web.delegate = gate;
        web.sessionToken = token;
        web.confirmURL = confirmURL;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:web];
        nav.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        nav.modalInPresentation = YES;
        [gate presentViewController:nav animated:YES completion:nil];
    }];
}

- (void)completeConfirmationWithDeviceId:(NSString *)deviceId
                                 channel:(NSString *)channel
                          confirmationId:(NSString *)confirmationId
                                fromGate:(AMDeviceAuthGateController *)gate {
    NSString *teamId = nil;
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    NSDictionary *jwk = AMDeviceAuthorizationPublicJWK(nil);
    if (!deviceId.length || !channel.length || !confirmationId.length || !bundleId.length || !jwk ||
        !AMDeviceAuthorizationReadEmbeddedProfile(&teamId, NULL)) {
        [gate setBusy:NO status:@"确认参数不完整，请重试。"];
        return;
    }
    [gate setBusy:YES status:@"正在完成安全密钥绑定…"];
    self.networkBusy = YES;
    [self postJSONPath:@"/api/device-authorization/challenge" body:@{
        @"deviceId": deviceId,
        @"teamId": teamId,
        @"bundleId": bundleId,
        @"channel": channel,
        @"confirmationId": confirmationId,
        @"publicKey": jwk,
    } completion:^(NSDictionary *data, NSInteger code, NSError *error) {
        if (!error && code == 200 && [data[@"state"] isEqual:@"challenge"] && [data[@"challenge"] isKindOfClass:NSDictionary.class]) {
            [self signAndCompleteChallenge:data[@"challenge"] deviceId:deviceId teamId:teamId bundleId:bundleId channel:channel confirmationId:confirmationId interactive:YES];
            return;
        }
        self.networkBusy = NO;
        [gate setBusy:NO status:[data[@"error"] isKindOfClass:NSString.class] ? data[@"error"] : @"设备授权验证未通过，请重试。"];
    }];
}

- (void)dismissGateAfterSuccess {
    AMDeviceAuthGateController *gate = self.gate;
    self.gate = nil;
    if (gate.presentingViewController) {
        [gate dismissViewControllerAnimated:YES completion:nil];
    }
}
@end

__attribute__((visibility("default")))
void AMDeviceAuthorizationInstall(void) {
    [AMDeviceAuthorizationManager.shared install];
}

__attribute__((visibility("default")))
BOOL AMDeviceAuthorizationIsAuthorized(void) {
    return [AMDeviceAuthorizationManager.shared isAuthorized];
}

__attribute__((visibility("default")))
void AMDeviceAuthorizationPresentGateIfNeeded(void) {
    [AMDeviceAuthorizationManager.shared presentGateIfNeeded];
}
