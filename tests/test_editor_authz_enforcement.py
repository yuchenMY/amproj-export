"""Verify editor optimization preserves cloud authz heartbeat & revocation enforcement.

Covers both source-level contracts and real macOS Objective-C runtime execution against
production functions extracted from AMCloudPlugins.m and AMCloudSync.m:
1. Active editor returning to foreground with an EXPIRED heartbeat immediately lapses
   plugin authorization and triggers silent remote reauth (never skipped or throttled).
2. In-memory TTL expiry immediately blocks AMCloudPluginsIsAuthorizedForServing() and
   AMCloudPluginsCurrentState() even without a timer or foreground transition.
3. Active editor with a VALID fresh heartbeat keeps serving effects seamlessly while
   skipping redundant synchronous main-thread disk restore & home UI mount/scans.
4. Silent reauth recovery restores serving inside an active editor once heartbeat refreshes.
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
#include <assert.h>
#include <stdio.h>

static NSString *gMockLibraryDir = nil;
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
static int gMockRuntimeCacheClears = 0;

static void AMCloudPluginsClearRuntimeCaches(void) {
    gMockRuntimeCacheClears++;
}

// AMPROJ_PLUGINS_AUTHZ_FUNCS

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
        return YES;
    }
    return NO;
}

static void AMCloudQuietReauthAttempt(void) {
    gMockQuietReauthCalls++;
}

#define AMCloudAuthzHeartbeatURL AMCloudAuthzHeartbeatURL_UNUSED
// AMPROJ_SYNC_HEARTBEAT_FUNCS_BEFORE_URL
#undef AMCloudAuthzHeartbeatURL

static NSURL *AMCloudAuthzHeartbeatURL(void) {
    return [NSURL fileURLWithPath:[gMockLibraryDir stringByAppendingPathComponent:@"amproj-authz-heartbeat"]];
}

// AMPROJ_SYNC_HEARTBEAT_FUNCS_AFTER_URL

static void writeHeartbeatTimestamp(CFAbsoluteTime ts) {
    NSString *s = [NSString stringWithFormat:@"%.3f", ts];
    NSError *err = nil;
    BOOL ok = [s writeToURL:AMCloudAuthzHeartbeatURL() atomically:YES encoding:NSUTF8StringEncoding error:&err];
    assert(ok && err == nil);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        gMockLibraryDir = @(argv[1]);
        BOOL mk = [NSFileManager.defaultManager createDirectoryAtPath:gMockLibraryDir
                                          withIntermediateDirectories:YES attributes:nil error:nil];
        assert(mk);

        // --- POSITIVE CASE 1: Active editor + valid fresh heartbeat -> stays authorized, skips redundant disk restore ---
        gMockEditorActive = YES;
        AMCloudPluginsSetAuthorizationGeneration(gMockAuthGen);
        AMCloudAuthzHeartbeatRefresh();
        @synchronized (NSBundle.class) {
            AMCloudActiveState = @{@"effect_count": @12};
            AMCloudActiveAuthorizationGeneration = gMockAuthGen;
        }
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() != nil);

        gMockDiskRestoreCalls = 0;
        gMockQuietReauthCalls = 0;
        AMCloudEnforceForegroundAuthzHeartbeat();
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() != nil);
        // Already active in memory during active editor -> zero synchronous main-thread disk restore!
        assert(gMockDiskRestoreCalls == 0);
        // Lightweight async remote soft-reauth / revocation check still executes!
        assert(gMockQuietReauthCalls == 1);

        // --- NEGATIVE CASE 2: Active editor + return to foreground IMMEDIATELY after heartbeat expires ---
        // Even though AMCloudEnforceForegroundAuthzHeartbeat() just ran < 1s ago (inside 300s window),
        // an EXPIRED heartbeat MUST bypass the 300s throttle and immediately lapse authorization!
        writeHeartbeatTimestamp(CFAbsoluteTimeGetCurrent() - (25.0 * 60.0 * 60.0));
        assert(!AMCloudAuthzHeartbeatFresh());
        gMockQuietReauthCalls = 0;
        AMCloudEnforceForegroundAuthzHeartbeat();
        assert(!AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() == nil);
        assert(gMockQuietReauthCalls == 1);

        // --- POSITIVE CASE 3A: Silent reauth succeeds while in-memory state still present -> restores with 0 disk I/O! ---
        AMCloudAuthzHeartbeatRefresh();
        AMCloudRestorePluginAuthorization();
        assert(gMockDiskRestoreCalls == 0);
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() != nil);

        // --- POSITIVE CASE 3B: If in-memory state was cleared (cold restore), reauth runs disk restore! ---
        @synchronized (NSBundle.class) {
            AMCloudActiveState = nil;
            AMCloudActiveAuthorizationGeneration = 0;
        }
        assert(!AMCloudPluginsIsAuthorizedForServing());
        AMCloudRestorePluginAuthorization();
        assert(gMockDiskRestoreCalls == 1);
        assert(AMCloudPluginsIsAuthorizedForServing());
        assert(AMCloudPluginsCurrentState() != nil);

        // --- NEGATIVE CASE 4: In-memory TTL expires while staying in editor without any foreground event ---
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
        # Must NOT blanket-skip foreground_timer in active editor
        self.assertNotIn(
            'if ([reason isEqualToString:@"foreground_timer"] && AMEditorPerformanceIsEditorActive()) {\n        return;\n    }',
            fn,
        )
        self.assertIn("AMCloudEnforceForegroundAuthzHeartbeat();", fn)
        self.assertIn("lightweightEditorAuthz", fn)
        self.assertIn("deferHeavyResources:lightweightEditorAuthz", fn)
        self.assertIn("cloud.plugins.deferred_in_editor", fn)

    def test_serving_and_state_enforce_authorization_expiry_ttl(self):
        serving_fn = extract_function(CLOUD_PLUGINS_SRC, "static BOOL AMCloudPluginsIsAuthorizedForServing(void) {")
        state_fn = extract_function(CLOUD_PLUGINS_SRC, "NSDictionary<NSString *, id> *AMCloudPluginsCurrentState(void) {")
        self.assertIn("AMCloudAuthorizationExpiry", serving_fn)
        self.assertIn("CFAbsoluteTimeGetCurrent() >= AMCloudAuthorizationExpiry", serving_fn)
        self.assertIn("AMCloudAuthorizationExpiry", state_fn)
        self.assertIn("CFAbsoluteTimeGetCurrent() >= AMCloudAuthorizationExpiry", state_fn)

    @unittest.skipUnless(sys.platform == "darwin", "Requires Foundation on macOS")
    def test_real_macos_editor_authz_heartbeat_and_ttl_enforcement(self):
        plugins_funcs = "\n".join([
            extract_function(CLOUD_PLUGINS_SRC, "static BOOL AMCloudPluginsIsAuthorizedForServing(void) {"),
            extract_function(CLOUD_PLUGINS_SRC, "void AMCloudPluginsSetAuthorizationGeneration(uint64_t generation) {"),
            extract_function(CLOUD_PLUGINS_SRC, "void AMCloudPluginsSetAuthorizationExpiry(CFAbsoluteTime expiry) {"),
            extract_function(CLOUD_PLUGINS_SRC, "NSDictionary<NSString *, id> *AMCloudPluginsCurrentState(void) {"),
        ])
        ttl_line = "static const CFAbsoluteTime AMCloudAuthzHeartbeatTTL = 24.0 * 60.0 * 60.0;\n"
        sync_after_url = "\n".join([
            extract_function(CLOUD_SYNC_SRC, "static CFAbsoluteTime AMCloudAuthzHeartbeatRead(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudAuthzHeartbeatRefresh(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static BOOL AMCloudAuthzHeartbeatFresh(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudLapsePluginAuthorization(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudRestorePluginAuthorization(void) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudEnforceAuthzHeartbeat(BOOL allowRemoteRefresh) {"),
            extract_function(CLOUD_SYNC_SRC, "static void AMCloudEnforceForegroundAuthzHeartbeat(void) {"),
        ])
        code = (
            SMOKE_TEMPLATE
            .replace("// AMPROJ_PLUGINS_AUTHZ_FUNCS", plugins_funcs)
            .replace("// AMPROJ_SYNC_HEARTBEAT_FUNCS_BEFORE_URL", ttl_line)
            .replace("// AMPROJ_SYNC_HEARTBEAT_FUNCS_AFTER_URL", sync_after_url)
        )
        with tempfile.TemporaryDirectory(prefix="am_editor_authz_") as tmp:
            tmp_path = Path(tmp)
            src = tmp_path / "editor_authz_smoke.m"
            exe = tmp_path / "editor_authz_smoke"
            src.write_text(code, encoding="utf-8")
            comp = subprocess.run(
                ["clang", "-fobjc-arc", "-framework", "Foundation", str(src), "-o", str(exe)],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(comp.returncode, 0, comp.stderr)
            run = subprocess.run([str(exe), str(tmp_path / "lib")], capture_output=True, text=True, timeout=20)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("EDITOR_AUTHZ_ENFORCEMENT_PASS", run.stdout)


if __name__ == "__main__":
    unittest.main()
