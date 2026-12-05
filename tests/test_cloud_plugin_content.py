"""Exercise production plugin crypto, serving files, and Bundle error handling."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "AMProjExport/AMCloudPlugins.m").read_text(encoding="utf-8")


def function(signature):
    start = SOURCE.index(signature)
    return SOURCE[start:SOURCE.index("\n}\n", start) + 3]


class CloudPluginContentTests(unittest.TestCase):
    def test_failed_serving_never_returns_ciphertext_to_bundle_consumers(self):
        hooks = SOURCE[SOURCE.index("static NSArray<NSURL *> *AMCloudBundleURLsHook("):
                       SOURCE.index("static IMP AMCloudPluginsInstallHook(")]
        self.assertNotIn("?: cloud", hooks)
        self.assertNotIn("?: URL", hooks)
        self.assertNotIn("served ?: URL", hooks)

    @unittest.skipUnless(sys.platform == "darwin", "Requires Foundation/CommonCrypto")
    def test_real_commoncrypto_and_filesystem(self):
        declarations = SOURCE[SOURCE.index("extern CCCryptorStatus"):
                              SOURCE.index("#import <UIKit/UIKit.h>")]
        parser = SOURCE[
            SOURCE.index("static NSString *AMCloudPluginsNormalizeEffectResourceReference("):
            SOURCE.index("static NSString *const AMCloudPluginsDirectoryName")
        ]
        signatures = [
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
            "static NSString *AMCloudPluginsNormalizeServingImageReference(",
            "static BOOL AMCloudPluginsWriteServingFile(",
            "static NSURL *AMCloudPluginsServingURLForCloudURL(",
            "static void AMCloudPluginsWipeServingCache(",
            "static void AMCloudPluginsRestoreServingCacheIfNeeded(void) {",
            "static NSArray<NSURL *> *AMCloudPluginsMergeServingResourceURLs(",
            "static NSArray<NSURL *> *AMCloudBundleURLsHook(",
            "static NSURL *AMCloudBundleURLHook(",
            "static NSArray<NSString *> *AMCloudBundlePathsHook(",
            "static NSString *AMCloudBundlePathHook(",
        ]
        functions = parser + "\n".join(function(signature) for signature in signatures)
        # Isolate the production file manager's cache directory in the test sandbox.
        functions = functions.replace("NSFileManager.defaultManager", "AMTestManager()")
        fixture = (ROOT / "tests/cloud_plugin_content_smoke.m").read_text(encoding="utf-8")
        fixture = fixture.replace("// AMPROJ_CRYPTO_DECLARATIONS", declarations)
        fixture = fixture.replace("// AMPROJ_CONTENT_FUNCTIONS", functions)
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary)
            source = path / "content.m"
            binary = path / "content"
            source.write_text(fixture, encoding="utf-8")
            compiled = subprocess.run([
                "clang", "-fobjc-arc", "-framework", "Foundation", "-framework", "Security",
                str(source), "-o", str(binary),
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([str(binary), str(path)], capture_output=True,
                                    text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("CLOUD_PLUGIN_CONTENT_PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
