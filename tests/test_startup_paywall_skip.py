"""Build 865 开局转圈页零闪烁独立跳过与防隐形挡板回归测试。"""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "AMProjExport" / "AMProjExport.m").read_text(encoding="utf-8")
MAKEFILE = (ROOT / "AMProjExport" / "Makefile").read_text(encoding="utf-8")


def slice_between(start_marker: str, end_marker: str) -> str:
    start = SOURCE.index(start_marker)
    end = SOURCE.index(end_marker, start)
    return SOURCE[start:end]


class StartupPaywallSkipTests(unittest.TestCase):
    def test_zero_flash_skip_is_scoped_and_independent_of_editor_perf(self):
        block = slice_between(
            "static BOOL amproj_containsStartupPaywallController(",
            "static NSString* amproj_projectTitleRecursive(",
        )
        for required in (
            "amproj_runtimeIsBuild865()",
            "amproj_containsStartupPaywallController(controller, 0)",
            "UIModalPresentationOverFullScreen",
            "controller.view.hidden = YES;",
            "controller.view.alpha = 0.0;",
            "controller.view.backgroundColor = UIColor.clearColor;",
            "controller.view.userInteractionEnabled = NO;",
            "865_outer_auto_skip",
            "865_retry_suppressed",
            "dismissViewControllerAnimated:NO",
            "orig_presentVC(selfObj, _cmd, controller, NO, trackedCompletion);",
        ):
            self.assertIn(required, block)
        self.assertNotIn("AMEditorPerformance", SOURCE)
        self.assertNotIn("AMEditorPerformance", MAKEFILE)

    def test_hidden_outer_stays_visible_to_snapshot_and_restores_on_fallback(self):
        inspect = slice_between(
            "static void amproj_inspectStartupController(",
            "static void amproj_startupPaywallSnapshot(",
        )
        self.assertIn("hiddenAutoSkipOuter", inspect)
        self.assertIn("controller == amproj_startupPaywallOuter", inspect)
        self.assertIn("controller.presentingViewController != nil", inspect)

        fallback = slice_between(
            "static void amproj_restoreHiddenStartupPaywallIfNeeded(",
            "static NSUInteger amproj_revealStartupPaywallControls(",
        )
        self.assertIn("view.hidden = NO;", fallback)
        self.assertIn("view.alpha = 1.0;", fallback)
        self.assertIn("view.userInteractionEnabled = YES;", fallback)
        self.assertIn("amproj_restoreHiddenStartupPaywallIfNeeded(amproj_startupPaywallOuter)", fallback)

    def test_hooked_present_vc_invokes_865_skip_only_in_non_legacy_branch(self):
        present = slice_between("static void hooked_presentVC(", "#if AMPROJ_DEBUG")
        gate_start = present.index("if (!amproj_runtimeUsesLegacyImportHooks())")
        gate_end = present.index('amproj_log865LegacyPathDisabled(@"presentation_interception");', gate_start)
        self.assertIn("amproj_handle865StartupPaywallPresentation(", present[gate_start:gate_end])
        self.assertNotIn("amproj_handle865StartupPaywallPresentation(", present[:gate_start])

    def test_release_code_is_bumped_to_187_without_touching_native_version(self):
        self.assertIn("RELEASE_CODE ?= 187", MAKEFILE)
        workflow = (ROOT / ".github/workflows/protect-dylibs.yml").read_text(encoding="utf-8")
        self.assertEqual(workflow.count("RELEASE_CODE=187"), 2)
        self.assertNotIn("RELEASE_CODE=186", workflow)
        self.assertNotIn("RELEASE_CODE=185", workflow)

    @unittest.skipUnless(sys.platform == "darwin", "Requires Objective-C/Foundation")
    def test_real_865_startup_skip_and_no_invisible_blocker(self):
        helpers = "\n".join([
            slice_between(
                "static BOOL amproj_isStartupPaywallClassName(",
                "static BOOL amproj_isStartupPaywallOuterClassName(",
            ),
            slice_between(
                "static void amproj_inspectStartupController(",
                "static void amproj_startupPaywallSnapshot(",
            ),
            slice_between(
                "static void amproj_restoreHiddenStartupPaywallIfNeeded(",
                "static void amproj_showStartupPaywallFallbackButton(",
            ),
            slice_between(
                "static BOOL amproj_containsStartupPaywallController(",
                "static NSString* amproj_projectTitleRecursive(",
            ),
        ])
        fixture = (ROOT / "tests/startup_paywall_skip_smoke.m").read_text(encoding="utf-8")
        fixture = fixture.replace("// AMPROJ_STARTUP_PAYWALL_HELPERS", helpers)
        with tempfile.TemporaryDirectory() as temporary:
            temp = Path(temporary)
            src = temp / "startup_skip.m"
            binary = temp / "startup_skip"
            src.write_text(fixture, encoding="utf-8")
            compiled = subprocess.run([
                "clang", "-fobjc-arc", "-fblocks", "-framework", "Foundation",
                str(src), "-o", str(binary),
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("STARTUP_PAYWALL_SKIP_PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
