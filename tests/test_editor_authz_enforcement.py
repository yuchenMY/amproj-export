"""Verify editor optimization preserves cloud authz heartbeat, revocation, and serving-cache restoration.

Covers both source-level contracts and real macOS Objective-C + CommonCrypto + filesystem execution
against production functions extracted from AMCloudPlugins.m and AMCloudSync.m:
1. Active editor returning to foreground with an EXPIRED heartbeat immediately lapses
   plugin authorization and triggers silent remote reauth (never skipped or throttled).
2. Real file-level hot-reauth icon recovery:
   - Serve encrypted effect XML + companion PNG icon -> original URLs readable & valid;
   - Enter background -> wipe plaintext serving cache (files deleted, registry kept);
   - Heartbeat TTL expires -> return to foreground -> serving restore refused, files stay absent;
   - While lapsed -> serving restore refused, zero plaintext written;
   - Silent reauth succeeds inside active editor (hot recovery: 0 full catalog disk reload!) ->
     original cached XML & PNG icon URLs are restored asynchronously on disk with exact plaintext!
3. Background race protection: queued or direct serving restore never writes plaintext while backgrounded
   or after background epoch advances.
4. In-memory TTL expiry immediately blocks AMCloudPluginsIsAuthorizedForServing() and
   AMCloudPluginsCurrentState() even without a timer or foreground transition.
"""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLOUD_SYNC_SRC = (ROOT / "AMProjExport/AMCloudSync.m").read_text(encoding="utf-8")
CLOUD_PLUGINS_SRC = (ROOT / "AMProjExport/AMCloudPlugins.m").read_text(encoding="utf-8")


def extract_function(source: str, signature: str) -> str:
    start = source.index(signature)
    end = source.index("\n}\n", start) + 3
    return source[start:end]


SMOKE_TEMPLATE = r'''
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <stdatomic.h>
#include <assert.h>
#include <stdio.h>

// AMPROJ_CRYPTO_DECLARATIONS

static NSURL *gMockRoot = nil;
static NSURL *gMockCaches = nil;
static NSURL *gMockBundledEffects = nil;
static NSString *gMockLibraryDir = nil;
static NSData *gMockContentKey = nil;
static NSString *gMockToken = @"valid-bearer-token";
static uint64_t gMockAuthGen = 1;
static NSString *gMockAuthKey = @"auth-key-sha";
static BOOL gMockEditorActive = YES;
static int gMockQuietReauthCalls = 0;
static int gMockDiskRestoreCalls = 0;
static BOOL gMockDiskRestoreResult = YES;

static NSDictionary<NSString *, id> *AMCloudActiveState = nil;
static uint64_t AMCloudAuthorizationGeneration = 0;
static uint64_t AMCloudActiveAuthorizationGeneration = 0;
static CFAbsoluteTime AMCloudAuthorizationExpiry = 0;
static BOOL AMCloudServingCacheWiped = NO;
static _Atomic BOOL AMCloudServingInBackground = false;
static _Atomic uint64_t AMCloudServingBgEpoch = 0;
static int gMockRuntimeCacheClears = 0;

@interface AMAuthzTestFileManager : NSFileManager @end
@implementation AMAuthzTestFileManager
- (NSArray<NSURL *> *)URLsForDirectory:(NSSearchPathDirectory)directory
                            inDomains:(NSSearchPathDomainMask)domains {
    (void)domains;
    if (directory == NSCachesDirectory) return @[gMockCaches];
    return @[[NSURL fileURLWithPath:gMockLibraryDir isDirectory:YES]];
}
@end

static NSFileManager *AMTestManager(void) {
    static AMAuthzTestFileManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ manager = [AMAuthzTestFileManager new]; });
    return manager;
}

static NSURL *AMCloudPluginsRootURL(void) { return gMockRoot; }
static NSURL *AMCloudPluginsBundledEffectsURL(void) { return gMockBundledEffects; }
static NSData *AMCloudPluginsContentKey(void) { return gMockContentKey; }
static NSError *AMCloudPluginsValidationError(NSString *message) {
    return [NSError errorWithDomain:@"Test" code:1 userInfo:@{NSLocalizedDescriptionKey: message ?: @"err"}];
}
static void AMCloudPluginsClearRuntimeCaches(void) {
    gMockRuntimeCacheClears++;
}
static NSData *AMCloudPluginsReadContentData(NSURL *URL);
static BOOL AMCloudPluginsResourceNameIsSafe(NSString *name);

// AMPROJ_PLUGINS_FUNCS

static BOOL AMEditorPerformanceIsEditorActive(void) {
    return gMockEditorActive;
}

static void AMCloudReadAuthContext(NSString **token, uint64_t *generation, NSString **authorizationKey) {
    if (token) *token = gMockToken;
    if (generation) *generation = gMockAuthGen;
    if (authorizationKey) *authorizationKey = gMockAuthKey;
}

static BOOL AMCloudPluginsRestoreInstalledReleaseForAuthorization(NSString *key, uint64_t gen) {
    (void)key;
    gMockDiskRestoreCalls++;
    if (gMockDiskRestoreResult && gen != 0 && gen == AMCloudAuthorizationGeneration) {
        @synchronized (NSBundle.class) {
            AMCloudActiveState = @{@"effect_count": @12};
            AMCloudActiveAuthorizationGeneration = gen;
        }
        AMCloudPluginsRestoreServingCacheIfNeeded();
        return YES;
    }
    return NO;
}

static void AMCloudQuietReauthAttempt(void) {
    gMockQuietReauthCalls++;
}

// AMPROJ_SYNC_HEARTBEAT_TTL

static NSURL *AMCloudAuthzHeartbeatURL(void) {
    return [NSURL fileURLWithPath:[gMockLibraryDir stringByAppendingPathComponent:@"amproj-authz-heartbeat"]];
}

// AMPROJ_SYNC_HEARTBEAT_FUNCS

static void writeHeartbeatTimestamp(CFAbsoluteTime ts) {
    NSString *s = [NSString stringWithFormat:@"%.3f", ts];
    NSError *err = nil;
    BOOL ok = [s writeToURL:AMCloudAuthzHeartbeatURL() atomically:YES encoding:NSUTF8StringEncoding error:&err];
    assert(ok && err == nil);
}

static void writeFileData(NSData *data, NSURL *url) {
    BOOL mk = [AMTestManager() createDirectoryAtURL:url.URLByDeletingLastPathComponent
                        withIntermediateDirectories:YES attributes:nil error:nil];
    assert(mk);
    BOOL wr = [data writeToURL:url atomically:YES];
    assert(wr);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        NSURL *tmpRoot = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        gMockRoot = [tmpRoot URLByAppendingPathComponent:@"plugins" isDirectory:YES];
        gMockCaches = [tmpRoot URLByAppendingPathComponent:@"caches" isDirectory:YES];
        gMockBundledEffects = [tmpRoot URLByAppendingPathComponent:@"bundled" isDirectory:YES];
        gMockLibraryDir = [tmpRoot URLByAppendingPathComponent:@"lib" isDirectory:YES].path;
        gMockContentKey = [NSMutableData dataWithLength:32];
        BOOL mk1 = [AMTestManager() createDirectoryAtPath:gMockLibraryDir withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL mk2 = [AMTestManager() createDirectoryAtURL:gMockCaches withIntermediateDirectories:YES attributes:nil error:nil];
        assert(mk1 && mk2);

        // Prepare real AES-256-GCM encrypted cloud effect XML + companion PNG icon
        NSData *effectXML = [@"<effect id='com.autfeng.effects.Glitch' thumb='thumb/Glitch.png'/>"
            dataUsingEncoding:NSUTF8StringEncoding];
        const unsigned char pngBytes[] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x11, 0x22, 0x33, 0x44};
        NSData *iconPNG = [NSData dataWithBytes:pngBytes length:sizeof(pngBytes)];

        NSURL *cloudXML = [gMockRoot URLByAppendingPathComponent:@"catalog/BuiltinEffects/glitch.xml"];
        NSURL *cloudIcon = [gMockRoot URLByAppendingPathComponent:@"catalog/BuiltinEffects/thumb/Glitch.png"];
        writeFileData(AMCloudPluginsEncryptContentData(effectXML, nil), cloudXML);
        writeFileData(AMCloudPluginsEncryptContentData(iconPNG, nil), cloudIcon);

        // --- STEP 1: Active editor + valid fresh heartbeat -> serve & cache original icon URL ---
        gMockEditorActive = YES;
        AMCloudPluginsSetAuthorizationGeneration(gMockAuthGen);
        AMCloudAuthzHeartbeatRefresh();
        @synchronized (NSBundle.class) {
            AMCloudActiveState = @{@"effect_count": @12};
            AMCloudActiveAuthorizationGeneration = gMockAuthGen;
        }
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() != nil);

        NSURL *servedXML = AMCloudPluginsServingURLForCloudURL(cloudXML);
        assert(servedXML != nil && ![servedXML isEqual:cloudXML]);
        NSURL *servedIcon = [servedXML.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"thumb/Glitch.png"];
        BOOL xmlOK = [[NSData dataWithContentsOfURL:servedXML] isEqualToData:effectXML];
        BOOL iconOK = [[NSData dataWithContentsOfURL:servedIcon] isEqualToData:iconPNG];
        assert(xmlOK && iconOK);

        // Positive fresh foreground check: stays authorized, 0 redundant full disk catalog reload, async soft-reauth runs
        gMockDiskRestoreCalls = 0;
        gMockQuietReauthCalls = 0;
        AMCloudEnforceForegroundAuthzHeartbeat();
        dispatch_sync(AMCloudPluginsServingRestoreQueue(), ^{});
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(gMockDiskRestoreCalls == 0);
        assert(gMockQuietReauthCalls == 1);

        // --- STEP 2: Background wipe deletes plaintext serving files while keeping registry & in-memory state ---
        atomic_store(&AMCloudServingInBackground, true);
        atomic_fetch_add(&AMCloudServingBgEpoch, 1);
        AMCloudPluginsWipeServingCache();
        assert(![AMTestManager() fileExistsAtPath:servedXML.path]);
        assert(![AMTestManager() fileExistsAtPath:servedIcon.path]);

        // --- STEP 3: Heartbeat TTL expires in background -> foreground return MUST reject serving restore & lapse auth ---
        writeHeartbeatTimestamp(CFAbsoluteTimeGetCurrent() - (25.0 * 60.0 * 60.0));
        AMCloudPluginsSetAuthorizationExpiry(CFAbsoluteTimeGetCurrent() - 3600.0);
        assert(!AMCloudAuthzHeartbeatFresh());

        // Return to foreground: Plugins foreground observer runs RestoreServingCacheIfNeeded -> refused while unauthorized!
        atomic_store(&AMCloudServingInBackground, false);
        AMCloudPluginsRestoreServingCacheIfNeeded();
        assert(!AMCloudPluginsIsAuthorizedForServing());
        assert(![AMTestManager() fileExistsAtPath:servedXML.path]);
        assert(![AMTestManager() fileExistsAtPath:servedIcon.path]);

        // Foreground authz enforcement bypasses 300s throttle on expired heartbeat, lapses auth & triggers quiet reauth
        gMockQuietReauthCalls = 0;
        AMCloudEnforceForegroundAuthzHeartbeat();
        assert(!AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() == nil);
        assert(gMockQuietReauthCalls == 1);

        // While STILL lapsed, direct/async serving restore MUST NOT write any plaintext!
        AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(gMockAuthGen, NO);
        AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(gMockAuthGen, YES);
        dispatch_sync(AMCloudPluginsServingRestoreQueue(), ^{});
        assert(![AMTestManager() fileExistsAtPath:servedXML.path]);
        assert(![AMTestManager() fileExistsAtPath:servedIcon.path]);

        // --- STEP 4: Silent reauth succeeds inside active editor (HOT RECOVERY) ---
        // Must skip full catalog disk reload (gMockDiskRestoreCalls == 0), YET asynchronously restore
        // the EXACT original cached XML & PNG icon URLs with exact plaintext contents!
        gMockDiskRestoreCalls = 0;
        AMCloudAuthzHeartbeatRefresh();
        AMCloudRestorePluginAuthorization();
        dispatch_sync(AMCloudPluginsServingRestoreQueue(), ^{});
        assert(gMockDiskRestoreCalls == 0);
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() != nil);
        assert([AMTestManager() fileExistsAtPath:servedXML.path]);
        assert([AMTestManager() fileExistsAtPath:servedIcon.path]);
        BOOL xmlRestored = [[NSData dataWithContentsOfURL:servedXML] isEqualToData:effectXML];
        BOOL iconRestored = [[NSData dataWithContentsOfURL:servedIcon] isEqualToData:iconPNG];
        assert(xmlRestored && iconRestored);

        // --- STEP 5: Background race guard — queued async restore MUST abort when app enters background before execution ---
        atomic_store(&AMCloudServingInBackground, true);
        atomic_fetch_add(&AMCloudServingBgEpoch, 1);
        AMCloudPluginsWipeServingCache();
        assert(![AMTestManager() fileExistsAtPath:servedIcon.path]);

        // Direct call while backgrounded is ignored
        AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(gMockAuthGen, NO);
        assert(![AMTestManager() fileExistsAtPath:servedIcon.path]);

        // Return foreground -> suspend queue -> enqueue async restore -> enter background before worker runs -> resume -> 0 plaintext!
        atomic_store(&AMCloudServingInBackground, false);
        dispatch_suspend(AMCloudPluginsServingRestoreQueue());
        AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(gMockAuthGen, YES);
        atomic_store(&AMCloudServingInBackground, true);
        atomic_fetch_add(&AMCloudServingBgEpoch, 1);
        AMCloudPluginsWipeServingCache();
        dispatch_resume(AMCloudPluginsServingRestoreQueue());
        dispatch_sync(AMCloudPluginsServingRestoreQueue(), ^{});
        assert(![AMTestManager() fileExistsAtPath:servedXML.path]);
        assert(![AMTestManager() fileExistsAtPath:servedIcon.path]);

        // --- STEP 6: Cold restore (in-memory state cleared) + In-memory TTL expiry ---
        atomic_store(&AMCloudServingInBackground, false);
        @synchronized (NSBundle.class) {
            AMCloudActiveState = nil;
            AMCloudActiveAuthorizationGeneration = 0;
        }
        assert(!AMCloudPluginsIsAuthorizedForServing());
        AMCloudRestorePluginAuthorization();
        assert(gMockDiskRestoreCalls == 1);
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert([[NSData dataWithContentsOfURL:servedIcon] isEqualToData:iconPNG]);

        // In-memory TTL expires while staying in editor without any foreground notification -> immediately unauthorized!
        AMCloudPluginsSetAuthorizationExpiry(CFAbsoluteTimeGetCurrent() - 1.0);
        assert(!AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() == nil);

        puts("EDITOR_AUTHZ_ENFORCEMENT_PASS");
    }
    return 0;
}
'''


class EditorAuthzEnforcementTests(unittest.TestCase):
    def test_application_did_become_active_enforces_heartbeat_before_editor_early_return(self):
        fn = extract_function(CLOUD_SYNC_SRC, "- (void)applicationDidBecomeActive:(NSNotification *)notification {")
        enforce_idx = fn.index("AMCloudEnforceForegroundAuthzHeartbeat();")
        editor_idx = fn.index("if (AMEditorPerformanceIsEditorActive())")
        self.assertLess(enforce_idx, editor_idx)
        self.assertIn('syncPluginsNow:@"did_become_active_editor_authz"', fn)

    def test_foreground_timer_keeps_manifest_revocation_and_only_defers_heavy_downloads(self):
        fn = extract_function(CLOUD_SYNC_SRC, "- (void)syncPluginsNow:(NSString *)reason {")
        self.assertNotIn(
            'if ([reason isEqualToString:@"foreground_timer"] && AMEditorPerformanceIsEditorActive()) {\n        return;\n    }',
            fn,
        )
        self.assertIn("AMCloudEnforceForegroundAuthzHeartbeat();", fn)
        self.assertIn("lightweightEditorAuthz", fn)
        self.assertIn("deferHeavyResources:lightweightEditorAuthz", fn)
        self.assertIn("cloud.plugins.deferred_in_editor", fn)

    def test_hot_reauth_restores_serving_cache_without_full_catalog_reload(self):
        restore_fn = extract_function(CLOUD_SYNC_SRC, "static void AMCloudRestorePluginAuthorization(void) {")
        enforce_fn = extract_function(CLOUD_SYNC_SRC, "static void AMCloudEnforceAuthzHeartbeat(BOOL allowRemoteRefresh) {")
        self.assertIn("AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(generation, YES);", restore_fn)
        self.assertIn("AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(generation, YES);", enforce_fn)

    def test_serving_and_state_enforce_authorization_expiry_ttl(self):
        serving_fn = extract_function(CLOUD_PLUGINS_SRC, "static BOOL AMCloudPluginsIsAuthorizedForServing(void) {")
        state_fn = extract_function(CLOUD_PLUGINS_SRC, "NSDictionary<NSString *, id> *AMCloudPluginsCurrentState(void) {")
        self.assertIn("AMCloudAuthorizationExpiry", serving_fn)
        self.assertIn("CFAbsoluteTimeGetCurrent() >= AMCloudAuthorizationExpiry", serving_fn)
        self.assertIn("AMCloudAuthorizationExpiry", state_fn)
        self.assertIn("CFAbsoluteTimeGetCurrent() >= AMCloudAuthorizationExpiry", state_fn)

    @unittest.skipUnless(sys.platform == "darwin", "Requires Foundation/CommonCrypto on macOS")
    def test_real_macos_editor_authz_heartbeat_and_serving_cache_hot_recovery(self):
        declarations = CLOUD_PLUGINS_SRC[
            CLOUD_PLUGINS_SRC.index("extern CCCryptorStatus"):
            CLOUD_PLUGINS_SRC.index("#import <UIKit/UIKit.h>")
        ]
        parser = CLOUD_PLUGINS_SRC[
            CLOUD_PLUGINS_SRC.index("static NSString *AMCloudPluginsNormalizeEffectResourceReference("):
            CLOUD_PLUGINS_SRC.index("static NSString *const AMCloudPluginsDirectoryName")
        ]
        plugin_sigs = [
            "static dispatch_queue_t AMCloudPluginsServingRestoreQueue(void) {",
            "static AMCloudPluginsEffectIdentityParser *AMCloudPluginsParseEffectData(",
            "static BOOL AMCloudPluginsContentDataIsEncrypted(",
            "static NSData *AMCloudPluginsEncryptContentData(",
            "static NSData *AMCloudPluginsDecryptContentData(",
            "static BOOL AMCloudPluginsURLIsUnderCloudRoot(",
            "static NSData *AMCloudPluginsReadContentData(NSURL *URL) {",
            "static BOOL AMCloudPluginsResourceNameIsSafe(NSString *name) {",
            "static NSURL *AMCloudPluginsServeRootURL(void) {",
            "static id AMCloudPluginsServeLock(void) {",
            "static NSMutableDictionary<NSString *, NSURL *> *AMCloudPluginsServedRegistry(void) {",
            "static void AMCloudPluginsRecordServedFile(",
            "static void AMCloudPluginsClearServedRegistry(void) {",
            "static BOOL AMCloudPluginsIsAuthorizedForServing(void) {",
            "static NSString *AMCloudPluginsNormalizeServingImageReference(",
            "static BOOL AMCloudPluginsWriteServingFile(",
            "static NSURL *AMCloudPluginsServingURLForCloudURL(",
            "static void AMCloudPluginsWipeServingCache(",
            "static void AMCloudPluginsRestoreServingCacheIfNeeded(void) {",
            "static uint64_t AMCloudPluginsAuthorizationGeneration(void) {",
            "void AMCloudPluginsRestoreServingCacheIfNeededForAuthorization(",
            "void AMCloudPluginsSetAuthorizationGeneration(uint64_t generation) {",
            "void AMCloudPluginsSetAuthorizationExpiry(CFAbsoluteTime expiry) {",
            "NSDictionary<NSString *, id> *AMCloudPluginsCurrentState(void) {",
        ]
        plugins_code = parser + "\n".join(extract_function(CLOUD_PLUGINS_SRC, sig) for sig in plugin_sigs)
        plugins_code = plugins_code.replace("NSFileManager.defaultManager", "AMTestManager()")

        ttl_line = "static const CFAbsoluteTime AMCloudAuthzHeartbeatTTL = 24.0 * 60.0 * 60.0;\n"
        sync_funcs = "\n".join([
            extract_function(CLOUD_SYNC_SRC, "static CFAbsoluteTime AMCloudAuthzHeartbeatRead(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudAuthzHeartbeatRefresh(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static BOOL AMCloudAuthzHeartbeatFresh(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudLapsePluginAuthorization(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudRestorePluginAuthorization(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudEnforceAuthzHeartbeat(BOOL allowRemoteRefresh) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudEnforceForegroundAuthzHeartbeat(void) {"),
        ])
        sync_funcs = sync_funcs.replace("NSFileManager.defaultManager", "AMTestManager()")

        code = (
            SMOKE_TEMPLATE
            .replace("// AMPROJ_CRYPTO_DECLARATIONS", declarations)
            .replace("// AMPROJ_PLUGINS_FUNCS", plugins_code)
            .replace("// AMPROJ_SYNC_HEARTBEAT_TTL", ttl_line)
            .replace("// AMPROJ_SYNC_HEARTBEAT_FUNCS", sync_funcs)
        )
        with tempfile.TemporaryDirectory(prefix="am_editor_authz_") as tmp:
            tmp_path = Path(tmp)
            src = tmp_path / "editor_authz_smoke.m"
            exe = tmp_path / "editor_authz_smoke"
            src.write_text(code, encoding="utf-8")
            comp = subprocess.run(
                ["clang", "-fobjc-arc", "-framework", "Foundation", "-framework", "Security", str(src), "-o", str(exe)],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(comp.returncode, 0, comp.stderr)
            run = subprocess.run([str(exe), str(tmp_path / "work")], capture_output=True, text=True, timeout=20)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("EDITOR_AUTHZ_ENFORCEMENT_PASS", run.stdout)


if __name__ == "__main__":
    unittest.main()
