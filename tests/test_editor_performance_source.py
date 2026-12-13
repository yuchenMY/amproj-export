import pathlib
import sys
import unittest

from tests.run_objc_audit_behavior_tests import run_macos_objc_behavior_suite

ROOT = pathlib.Path(__file__).resolve().parent.parent
PERF_SRC = (ROOT / "AMProjExport" / "AMEditorPerformance.m").read_text(encoding="utf-8")
HOME_SRC = (ROOT / "AMProjExport" / "AMHomeUI.m").read_text(encoding="utf-8")
EXPORT_SRC = (ROOT / "AMProjExport" / "AMProjExport.m").read_text(encoding="utf-8")
CLOUD_SRC = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
PLUGINS_SRC = (ROOT / "AMProjExport" / "AMCloudPlugins.m").read_text(encoding="utf-8")
MAKEFILE = (ROOT / "AMProjExport" / "Makefile").read_text(encoding="utf-8")


class EditorPerformanceContractTests(unittest.TestCase):
    def test_export_isolation_guards_present(self):
        for token in (
            "rc.highQualityRendering",
            "AMEditorPerfInstructionIsPreviewMode",
            "hooked_ShareVC_viewWillAppear",
            "atomic_store(&gExportActive, true)",
            "AMEditorPerfRequestRestoreFullResolution",
        ):
            self.assertIn(token, PERF_SRC)

    def test_safe_subclass_hook_never_uses_raw_method_setImplementation(self):
        # GEMINI-AUDIT-05: inherited methods must be overridden on subclass via class_addMethod
        self.assertIn("class_addMethod(cls, sel, replacement, types)", PERF_SRC)
        self.assertIn("class_replaceMethod(cls, sel, replacement, types)", PERF_SRC)
        self.assertNotIn("method_setImplementation(", PERF_SRC)
        for guard in (
            "isKindOfClass:gClsProjectEditVC",
            "isKindOfClass:gClsEditingPanelVC",
            "isKindOfClass:gClsShareVC",
            "isKindOfClass:gClsTimelineView",
            "isKindOfClass:gClsProjectPreviewView",
            "isKindOfClass:gClsTimeScaleView",
            "isKindOfClass:gClsAMCompositor",
        ):
            self.assertIn(guard, PERF_SRC)

    def test_segmented_prerender_and_audit_concurrency_guards(self):
        for token in (
            "COMPRESSION_LZ4",
            "vImageScale_ARGB8888",
            "kAMCacheMaxBytesNormal",
            "kAMPreRenderMemCeil",
            "AMEditorPerfCancelPreRender",
            "AMEditorPerfInvalidateTimeRange",
            "kept.generation = newGen;",
            "AMEditorPerfTryCommitFrameEntry",
            "gInFlightOrigInstrRenders",
            "gLiveRendersInFlightLocked",
            "AMEditorPerfClaimOwnerSession",
            "AMEditorPerfLayerBelongsToActiveEditor",
            "AMEditorPerfProcessPendingScaleTransitionsOnMain",
            "AMEditorPerfHandleDidEnterBackground",
            "AMEditorPerfHandleDidBecomeActive",
            "AMEditorPerfAttemptAutoResumeOnStall",
            "gInternalAutoResuming",
            "cancelPendingSeeks",
            "drawsAsynchronously = YES",
            "preComp.renderScale = 1.0f;",
            "AMTimelineCacheBarView",
            "AMEditorPerfHasActiveUserGesture",
            "AMEditorPerfDrainPendingScrubIfIdle",
            "AMEditorPerfEncodeAndStorePixelBufferWithQuality",
            "AMEditorPerfPrepareFullResolutionScrub",
            "AMEditorPerfIsFullScale(rc.renderScale)",
            "AMEditorPerfLookupFrameFiltered",
            "AMEditorPerfHasExactHighQualityFrame",
            "AMEditorPerfTraceEvent",
            "AMProjExport.perftrace.log",
            "AVPlayerItemFailedToPlayToEndTimeNotification",
        ):
            self.assertIn(token, PERF_SRC)

    def test_v10_zero_pixelbuffer_pool_retention_and_cloud_yield(self):
        # 严禁跨线程 Retain AVVideoCompositionRenderContext 的 CVPixelBuffer
        self.assertNotIn("CVPixelBufferRetain(", PERF_SRC)
        self.assertIn("gStatPoolFastCopy", PERF_SRC)
        self.assertIn("gConsecutivePreviewFrameErrors", PERF_SRC)
        self.assertIn("AMEditorPerfIsRecoverableTransientError", PERF_SRC)
        self.assertIn("AlightMotion.AMCompositorError", PERF_SRC)
        self.assertIn("activePlaybackIntent", PERF_SRC)
        self.assertIn("QOS_CLASS_UTILITY", PERF_SRC)
        self.assertIn("AMCloudEnforceForegroundAuthzHeartbeat", CLOUD_SRC)
        self.assertIn("did_become_active_editor_authz", CLOUD_SRC)
        self.assertIn("deferHeavyResources", CLOUD_SRC)

    def test_home_ui_and_welcome_scan_yield_in_editor(self):
        self.assertIn("AMHomeUIWindowHasActiveEditor", HOME_SRC)
        self.assertIn("AMEditorPerformanceInstall();", EXPORT_SRC)
        self.assertIn("AMEditorPerformanceIsEditorActive()", EXPORT_SRC)
        self.assertIn("AMEditorPerformanceMarkEditorEntering()", EXPORT_SRC)
        self.assertIn("AMEditorPerformanceIsEditorActiveOrEntering()", EXPORT_SRC)
        self.assertIn("kAMProjSuppressedEditorAccountNavKey", EXPORT_SRC)
        self.assertIn("AMEditorPerformanceIsEditorActive()", CLOUD_SRC)

    def test_v11_prerender_copy_and_bg_rebuild_resume_guards(self):
        for token in (
            "gStatPreRenderStored",
            "gStatPreRenderRejected",
            "gStatBgRebuildResumed",
            "gStatCacheMutationSeq",
            "draftCachedFrames",
            "installedPreComp",
            "AMEditorPerfMaybeRefreshPausedFrameOnMain",
            "AMEditorPerfCancelPendingBgRebuildResumeLocked",
            "AMEditorPerfExecuteBgRebuildResumeOnMain",
            "AMEditorPerfWrapSeekCompletionIfBgRebuild",
            "hooked_AVPlayer_seekComp",
            "comp.bg_resumed",
            "item.replace",
            "pre.start",
            "pre.done",
            "pthread_equal",
        ):
            self.assertIn(token, PERF_SRC)

    def test_v12_prerender_idle_wake_and_full_seek_trace_guards(self):
        for token in (
            "gPreRenderWaitingForIdle",
            "gPreRenderWaitSessionID",
            "gPreRenderWaitFgEpoch",
            "gPreRenderWaitScheduleSeq",
            "kAMPreRenderMaxWaitRetries",
            "AMEditorPerfClearWaitingPreRenderLocked",
            "AMEditorPerfConsumeWaitingPreRenderWakeLocked",
            "AMEditorPerfDispatchPreRenderWakeTicket",
            "pre.wait",
            "pre.wake",
            "hooked_AVPlayer_seek(",
            "AMEditorPerfTraceLiveSeek",
            "player.seek",
            "perf.refresh_seek",
            "item.set_comp",
        ):
            self.assertIn(token, PERF_SRC)

    def test_v13_bg_seek_retry_preempt_and_replay_cache_hit_wake_guards(self):
        for token in (
            "gBgRebuildSeekRetryCount",
            "gBgRebuildInternalSeeking",
            "needBoundedRetrySeek",
            "timeNearTarget",
            "comp.bg_seek_retry",
            "comp.bg_seek_abort",
            "AMEditorPerfOnExternalSeekObserved",
            "gPreRenderWaitingForIdleFast",
            "AMEditorPerfMaybeWakeWaitingPreRenderIfIdle",
            "replay_cache_hit",
            "replay_cancel_owner",
            "replay_cancel_stale",
            "dispatch_cancel_self",
        ):
            self.assertIn(token, PERF_SRC)

    def test_v14_orig_completion_snap_guard_window_anchor_and_thermal_prerender(self):
        for token in (
            "gBgRebuildInOrigCompletion",
            "gBgRebuildOrigCompletionThread",
            "gBgRebuildWindowAnchorSec",
            "isOrigCompFrameSnap",
            "comp.bg_seek_cb",
            "criticalThermal",
            "loopMemCeil",
        ):
            self.assertIn(token, PERF_SRC)

    def test_v15_first_seek_claim_provenance_gate(self):
        for token in (
            "gBgRebuildOriginThread",
            "gBgRebuildHasOriginThread",
            "gBgRebuildMatchedAt",
            "nearSavedTarget",
        ):
            self.assertIn(token, PERF_SRC)
        # Ensure seekTolComp never wraps awaiting bg rebuild
        stc_idx = PERF_SRC.index("static void hooked_AVPlayer_seekTolComp(")
        stc_end = PERF_SRC.index("static void hooked_AVPlayerItem_setVideoComp(", stc_idx)
        stc_body = PERF_SRC[stc_idx:stc_end]
        self.assertNotIn("AMEditorPerfWrapSeekCompletionIfBgRebuild", stc_body)
        self.assertIn("AMEditorPerfOnExternalSeekObserved", stc_body)

    def test_v16_defer_duration_rebuild_scale_and_project_cache_guards(self):
        for token in (
            "hooked_AVURLAsset_loadValuesAsync",
            "AMEditorPerfFlushDeferredDurationLoads",
            "vm.defer_duration",
            "vm.flush_duration",
            "gBgRebuildStatusWaitCount",
            "itemNotReadyTempZero",
            "AMParkedFrameSnapshot",
            "AMEditorPerfArchiveCacheSnapshotIfSafe",
            "AMEditorPerfScheduleProjectFingerprintAndRestore",
            "AMEditorPerfWriteSnapshotToDiskAtomic",
            "AMEditorPerfReadSnapshotFromDiskMatchingFingerprint",
            "AMFC0002",
            "AMFCEND2",
        ):
            self.assertIn(token, PERF_SRC)
        # Ensure AVURLAsset safe-hook never touches AVAsset base class
        self.assertIn("AMEditorPerfSafeHook(AVURLAsset.class, @selector(loadValuesAsynchronouslyForKeys:completionHandler:)", PERF_SRC)
        self.assertNotIn("AMEditorPerfSafeHook(AVAsset.class, @selector(loadValuesAsynchronouslyForKeys:completionHandler:)", PERF_SRC)

    def test_v17_complete_output_dependency_fingerprint_and_live_fixes(self):
        for token in (
            "AMEditorPerfComputeRendererIdentityDigest",
            "AMEditorPerfComputeCloudEffectsIdentityDigest",
            "AMEditorPerfMachOUUIDHexForHeader",
            "AMEditorPerfHashLocalDependencyFile",
            "AMProjectDepXMLScanner",
            "AMEditorPerfResolveAndHashXMLDependencies",
            "AMEditorPerfVerifyBaselineDependenciesStillMatch",
            "AMEditorPerfOnCloudPluginsStateChanged",
            "AMCloudPluginsActiveStateDidChangeNotification",
            "snapshot_v2.bin",
            "amfc_v2",
            "initialPlaceholderHydration",
            "kAMStartupPlaceholderMaxDur",
            "AMEditorPerfHandleMemoryWarning",
            "cache.fp_ok",
            "cache.cloud_inv",
            "cacheBar.attach",
            "cacheBar.draw",
            "app.bg",
        ):
            self.assertIn(token, PERF_SRC)
        self.assertIn("AMCloudPluginsActiveStateDidChangeNotification", PLUGINS_SRC)

    def test_v18_metal_sync_viewport_fp_and_frame_correctness_guards(self):
        for token in (
            "AMEditorPerfProbeCompositorMetalQueue",
            "gCompositorMetalQueue",
            "gMetalReadbackPool",
            "gStatMetalSyncBlits",
            "gStatMetalSyncDrops",
            "addCompletedHandler:",
            "MTLCommandBufferStatusCompleted",
            "copyFromTexture:",
            "AMEditorPerfIsStartupPlaceholderSession",
            "AMEditorPerfReloadFrameAuditConfig",
            "AMEditorPerfDumpBGRAForAuditIfNeeded",
            "AMProjExport.frameaudit",
            "fromRestoredSnapshot",
            "generator.maximumSize = CGSizeZero;",
            "hasReusedScaledInstr",
            "shouldRescheduleAfterLiveYield",
            "metal.queue_ok",
            "metal.queue_fail",
            "mSync=",
            "gSessionFingerprintAttemptSeq",
            "kAMMaxFingerprintAttemptsPerSession",
            "gSessionCurrentItemIsPlaceholder",
            "gSessionHasHydratedRealItem",
            "leavingPlaceholder",
            "resetScheduledIfCurrentAttempt",
        ):
            self.assertIn(token, PERF_SRC)
        self.assertIn("-framework Metal", MAKEFILE)
        self.assertIn("-framework IOSurface", MAKEFILE)
        self.assertIn("-framework ImageIO", MAKEFILE)

    def test_v19_codex_p2_dual_queue_placeholder_budget_and_gesture_guards(self):
        for token in (
            "AMCompositorMetalBinding",
            "kAMCompositorMetalBindingKey",
            "AMEditorPerfProbeCompositorMetalQueueResolved",
            "AMEditorPerfEncodeAndStorePixelBufferForCompositor",
            "kAMProjectAuthoritativeXMLPathKey",
            "hooked_ProjectEditVC_viewDidLoad",
            "hooked_NSFileManager_fileExistsAtPath",
            "AMEditorPerfAuthoritativeXMLPathForProjectVC",
            "AMEditorPerfAssetHasRealMediaSegments",
            "AMEditorPerfPreviewViewIsActivelyEditing",
            "AMEditorPerfInvalidateFullAfterStructuralEdit",
            "gLastFullExplicitEditAt",
            "gLastScopedExplicitEditAt",
            "forwardWindowBytes",
            "stopReason = @\"budget\"",
            "reason=auth_mismatch",
        ):
            self.assertIn(token, PERF_SRC)
        # Codex P2: viewport aspect tie-breaker MUST NOT exist in FP resolver!
        self.assertNotIn("aspectFiltered", PERF_SRC)
        self.assertNotIn("targetAspect", PERF_SRC)

    def test_v22_original_resolution_playback_and_forward_coverage(self):
        for token in (
            "AMEditorPerformance v22 installed (Build 865)",
            "AMEditorPerfPlayWindowFrames",
            "AMEditorPerfForwardCacheHitRatio",
            "AMEditorPerfRequestRestoreFullResolution",
        ):
            self.assertIn(token, PERF_SRC)
        for token in (
            "AMEditorPerfRequestEnterDraftMode",
            "kAMPlayAdaptForwardWindowFrames",
            "kAMPlayScaleMid",
            "kAMPlayScaleLow",
            "shouldReapplyPlayScale",
            "adaptivePlayScaleToRequest",
        ):
            self.assertNotIn(token, PERF_SRC)

    def test_v20_disk_pool_restore_guard_and_observability_guards(self):
        for token in (
            "gDiskRestoreInFlight",
            "AMEditorPerfBeginDiskRestoreInFlight",
            "AMEditorPerfEndDiskRestoreInFlight",
            "gPreRenderDeferredForDiskRestore",
            "kAMRestoreTightMemThreshold",
            "kAMRestoreTightMaxBytes",
            "reason=disk_restore",
            "stopReason = @\"disk_restore\"",
            "AMEditorPerfDiskSnapshotPathForFingerprint",
            "AMEditorPerfPruneDiskSnapshotPool",
            "kAMDiskSnapshotPoolMaxProjects",
            "kAMDiskSnapshotPoolMaxTotalBytes",
            "snap_%@.bin",
            "AMMetalLoggedBindingPair",
            "gMetalLoggedBindings",
            "bindIdx=%lu",
            "kAMCacheBarMaxDrawLogsPerSession",
            "gSessionCacheBarDrawLogCount",
        ):
            self.assertIn(token, PERF_SRC)

    def test_makefile_links_editor_performance(self):
        self.assertIn("AMEditorPerformance.m", MAKEFILE)
        self.assertIn("-framework Accelerate", MAKEFILE)
        self.assertIn("-framework CoreVideo", MAKEFILE)
        self.assertIn("-lcompression", MAKEFILE)

    @unittest.skipUnless(sys.platform == "darwin", "Native Objective-C runtime test runs on macOS")
    def test_native_objc_audit_behavior_suite(self):
        run_macos_objc_behavior_suite()


if __name__ == "__main__":
    unittest.main()
