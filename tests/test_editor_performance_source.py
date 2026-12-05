import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
PERF_SRC = (ROOT / "AMProjExport" / "AMEditorPerformance.m").read_text(encoding="utf-8")
EXPORT_SRC = (ROOT / "AMProjExport" / "AMProjExport.m").read_text(encoding="utf-8")
CLOUD_SRC = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
MAKEFILE = (ROOT / "AMProjExport" / "Makefile").read_text(encoding="utf-8")


class EditorPerformanceContractTests(unittest.TestCase):
    def test_export_isolation_guards_present(self):
        for token in (
            "rc.highQualityRendering",
            "AMEditorPerfInstructionIsPreviewMode",
            "hooked_ShareVC_viewWillAppear",
            "atomic_store(&gExportActive, true)",
            "AMEditorPerfRestoreFullResolutionIfNeeded",
        ):
            self.assertIn(token, PERF_SRC)

    def test_segmented_prerender_and_cancel_yield(self):
        for token in (
            "COMPRESSION_LZ4",
            "vImageScale_ARGB8888",
            "kAMCacheMaxBytesNormal",
            "kAMPreRenderMemCeil",
            "AMEditorPerfCancelPreRender",
            "AMEditorPerfInvalidateTimeRange",
            "AMEditorPerfSelectedLayerTimeRange",
            "cancelAllCGImageGeneration",
            "finishCancelledRequest",
            "preComp.renderScale = 1.0f;",
            "AMTimelineCacheBarView",
        ):
            self.assertIn(token, PERF_SRC)

    def test_welcome_scan_and_cloud_overlay_yield_in_editor(self):
        self.assertIn("AMEditorPerformanceInstall();", EXPORT_SRC)
        self.assertIn("AMEditorPerformanceIsEditorActive()", EXPORT_SRC)
        self.assertIn("amproj_isKnownSafeOverlayWindow", EXPORT_SRC)
        self.assertIn("UIModalPresentationOverFullScreen", EXPORT_SRC)
        self.assertIn("AMEditorPerformanceIsEditorActive()", CLOUD_SRC)

    def test_playback_smart_scale_and_account_popup_suppression(self):
        for token in (
            "AMEditorPerfEnterPlaybackScaleIfSafe",
            "AMEditorPerfBaseScalesForInstruction",
            "kAMInstrBaseScaleAssocKey",
            "kAMPlaybackRenderScaleHi",
            "gBypassCacheForNextRefresh",
            "aspectChanged",
            "renderCostMS",
            "kAMCacheMaxBytesMemWarn",
            "AMEditorPerformanceMarkEditorEntering",
            "AMEditorPerformanceIsEditorActiveOrEntering",
        ):
            self.assertIn(token, PERF_SRC)
        for token in (
            "kAMProjSuppressedEditorAccountNavKey",
            "amproj_controllerContainsAccountOrNativeAccount",
            "AMEditorPerformanceMarkEditorEntering()",
            "AMEditorPerformanceIsEditorActiveOrEntering()",
        ):
            self.assertIn(token, EXPORT_SRC)

    def test_makefile_links_editor_performance(self):
        self.assertIn("AMEditorPerformance.m", MAKEFILE)
        self.assertIn("-framework Accelerate", MAKEFILE)
        self.assertIn("-framework CoreVideo", MAKEFILE)
        self.assertIn("-lcompression", MAKEFILE)


if __name__ == "__main__":
    unittest.main()
