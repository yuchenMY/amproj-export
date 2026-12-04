import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CLOUD = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
HEADER = (ROOT / "AMProjExport" / "AMCloudSync.h").read_text(encoding="utf-8")
EXPORT = (ROOT / "AMProjExport" / "AMProjExport.m").read_text(encoding="utf-8")
MAKEFILE = (ROOT / "AMProjExport" / "Makefile").read_text(encoding="utf-8")
DEBUG_HEADER = (ROOT / "AMProjExport" / "AMDebugTransport.h").read_text(
    encoding="utf-8"
)
DEBUG_SOURCE = (ROOT / "AMProjExport" / "AMDebugTransport.m").read_text(
    encoding="utf-8"
)
PLUGINS = (ROOT / "AMProjExport" / "AMCloudPlugins.m").read_text(
    encoding="utf-8"
)
PLUGIN_HEADER = (ROOT / "AMProjExport" / "AMCloudPlugins.h").read_text(
    encoding="utf-8"
)
EDITOR = (ROOT / "AMProjExport" / "AMEditorCustomization.m").read_text(
    encoding="utf-8"
)
IMPORT_ARCHIVE = (ROOT / "AMProjExport" / "AMProjImportArchive.m").read_text(
    encoding="utf-8"
)


class MirroredQuickActionsModel:
    @staticmethod
    def matches(root_size, add_frame, candidate_frame, safe_bottom=34):
        root_width, root_height = root_size
        add_x, add_y, add_width, add_height = add_frame
        candidate_x, candidate_y, candidate_width, candidate_height = candidate_frame
        add_mid_x = add_x + add_width / 2
        add_mid_y = add_y + add_height / 2
        candidate_mid_x = candidate_x + candidate_width / 2
        candidate_mid_y = candidate_y + candidate_height / 2
        root_mid_x = root_width / 2
        bottom_edge_y = root_height - max(0, safe_bottom)
        maximum_bottom_distance = max(44, min(72, add_height * 1.25))
        if (
            root_width <= 0
            or root_height <= 0
            or add_width <= 0
            or add_height <= 0
            or add_mid_x <= root_mid_x + max(24, add_width * 0.5)
            or abs(bottom_edge_y - (add_y + add_height))
            > maximum_bottom_distance
        ):
            return False
        expected_x = root_width - add_mid_x
        horizontal_tolerance = max(8, min(16, add_width * 0.22))
        vertical_tolerance = max(6, min(14, add_height * 0.18))
        width_tolerance = max(5, add_width * 0.12)
        height_tolerance = max(5, add_height * 0.12)
        return (
            candidate_mid_x < root_mid_x - max(24, add_width * 0.5)
            and abs(bottom_edge_y - (candidate_y + candidate_height))
            <= maximum_bottom_distance
            and abs(candidate_mid_x - expected_x) <= horizontal_tolerance
            and abs(candidate_mid_y - add_mid_y) <= vertical_tolerance
            and abs(candidate_width - add_width) <= width_tolerance
            and abs(candidate_height - add_height) <= height_tolerance
        )


class CloudSyncSourceTests(unittest.TestCase):
    def test_cloud_build_is_isolated_from_release_and_debug_targets(self):
        cloud_rule = MAKEFILE.split("AMProjExport.dylib:", 1)[1].split(
            "AMProjExportOffline.dylib:", 1
        )[0]
        self.assertIn("-DAMPROJ_CLOUD_SYNC=1", cloud_rule)
        self.assertIn("AMCloudSync.m", cloud_rule)
        self.assertIn("AMCloudPlugins.m", cloud_rule)
        self.assertIn("AMEditorCustomization.m", cloud_rule)
        self.assertIn("-framework Security", cloud_rule)
        self.assertIn("-framework WebKit", cloud_rule)
        self.assertIn("-install_name @rpath/AMProjExport.dylib", cloud_rule)
        self.assertNotIn("AMProjExportCloud.dylib", MAKEFILE)
        self.assertIn("#if AMPROJ_CLOUD_SYNC", EXPORT)

    def test_editor_buttons_are_customized_only_on_project_edit_controller(self):
        self.assertIn('@"AlightMotion.ProjectEditVC"', EDITOR)
        self.assertIn('objc_getClass("_TtC12AlightMotion13ProjectEditVC")', EDITOR)
        self.assertIn('@"quickActionsButton"', EDITOR)
        self.assertIn("AMEditorFindMirroredQuickActionsControl", EDITOR)
        self.assertIn("AMEditorCollectControls", EDITOR)
        self.assertIn("bottomEdgeY", EDITOR)
        self.assertIn("rootView.safeAreaInsets.bottom", EDITOR)
        self.assertIn("maximumBottomDistance", EDITOR)
        self.assertIn("fabs(dx) > horizontalTolerance", EDITOR)
        self.assertIn("fabs(dy) > verticalTolerance", EDITOR)
        self.assertIn("widthDelta > widthTolerance", EDITOR)
        self.assertIn("heightDelta > heightTolerance", EDITOR)
        self.assertIn("AMEditorHideView(quickActionsView)", EDITOR)
        self.assertIn("view.hidden = YES", EDITOR)
        self.assertIn("view.userInteractionEnabled = NO", EDITOR)
        self.assertNotIn("AMEditorMirroredQuickActionsButton", EDITOR)
        self.assertIn('@"addLibraryButton"', EDITOR)
        self.assertIn('@"autfeng_add_layer_button"', EDITOR)
        self.assertIn("UIImageRenderingModeAlwaysOriginal", EDITOR)
        self.assertIn("configuration.image = image", EDITOR)
        self.assertIn("@selector(viewDidLayoutSubviews)", EDITOR)
        self.assertNotIn("class_getInstanceMethod(UIButton.class", EDITOR)
        self.assertIn("AMEditorCustomizationInstall();", CLOUD)

    def test_mirrored_quick_actions_requires_close_position_and_matching_size(self):
        root = (390, 844)
        add = (326, 760, 48, 48)
        self.assertTrue(
            MirroredQuickActionsModel.matches(root, add, (16, 760, 48, 48))
        )
        self.assertFalse(
            MirroredQuickActionsModel.matches(root, add, (70, 760, 48, 48))
        )
        self.assertFalse(
            MirroredQuickActionsModel.matches(root, add, (16, 760, 84, 48))
        )
        self.assertFalse(
            MirroredQuickActionsModel.matches(root, add, (16, 500, 48, 48))
        )
        self.assertFalse(
            MirroredQuickActionsModel.matches(
                root,
                (326, 526, 48, 48),
                (16, 526, 48, 48),
            )
        )

    def test_other_effect_category_uses_its_dedicated_background(self):
        self.assertIn('@"AlightMotion.EffectBrowser"', EDITOR)
        self.assertIn('objc_getClass("_TtC12AlightMotion13EffectBrowser")', EDITOR)
        self.assertIn('@"AlightMotion.CategoryCell"', EDITOR)
        self.assertIn('objc_getClass("_TtC12AlightMotion12CategoryCell")', EDITOR)
        self.assertIn('@"AlightMotion.EffectPickerMainCell"', EDITOR)
        self.assertIn(
            'objc_getClass("_TtC12AlightMotion20EffectPickerMainCell")',
            EDITOR,
        )
        self.assertIn('@selector(collectionView:cellForItemAtIndexPath:)', EDITOR)
        self.assertIn('@selector(layoutSubviews)', EDITOR)
        self.assertIn("AMEditorOriginalCategoryCellLayout", EDITOR)
        self.assertIn("AMEditorCategoryCellLayout", EDITOR)
        self.assertIn("AMEditorInstallCategoryCellCustomization", EDITOR)
        self.assertIn(
            "AMEditorInstallCategoryCellCustomization();",
            EDITOR,
        )
        self.assertIn("AMEditorOriginalEffectPickerMainCellLayout", EDITOR)
        self.assertIn("AMEditorEffectPickerMainCellLayout", EDITOR)
        self.assertIn("AMEditorInstallEffectPickerMainCellCustomization", EDITOR)
        self.assertIn(
            "AMEditorInstallEffectPickerMainCellCustomization();",
            EDITOR,
        )
        self.assertIn('@"fxcat_other"', EDITOR)
        self.assertIn('@"ic_category_thumbnail_other"', EDITOR)
        self.assertIn('@"BuiltinCategory/thumb"', EDITOR)
        self.assertIn("AMEditorCollectLabels", EDITOR)
        self.assertIn("AMEditorCategoryBackgroundImageView", EDITOR)
        self.assertIn("AMEditorCategoryCellLabel", EDITOR)
        self.assertIn('AMEditorViewForKey(cell, @"label")', EDITOR)
        self.assertIn('AMEditorViewForKey(cell, @"titleLabel")', EDITOR)
        self.assertIn("AMEditorViewContainsOtherAccessibilityTitle", EDITOR)
        self.assertIn('AMEditorViewForKey(cell, @"thumbnailImageView")', EDITOR)
        self.assertIn("[target addSubview:imageView]", EDITOR)
        self.assertIn("[cell.contentView insertSubview:imageView atIndex:0]", EDITOR)
        self.assertIn("installedView.frame = installedView.superview.bounds", EDITOR)
        self.assertIn("UIViewContentModeScaleAspectFill", EDITOR)
        self.assertNotIn("indexPath.item == 11", EDITOR)
        self.assertNotIn("indexPath.item == itemCount - 1", EDITOR)
        self.assertNotIn("numberOfItemsInSection", EDITOR)

    def test_effect_addition_requires_login_without_gating_existing_rendering(self):
        self.assertIn("AMCloudSyncHasLoggedInAccount", HEADER)
        self.assertIn("AMCloudSyncShowAccountLoginFrom", HEADER)
        status = CLOUD.split("BOOL AMCloudSyncHasLoggedInAccount", 1)[1].split(
            "void AMCloudSyncShowAccountLoginFrom", 1
        )[0]
        self.assertIn("AMCloudReadToken().length > 0", status)
        self.assertNotIn("authorizeFeature", status)
        login_route = CLOUD.split("void AMCloudSyncShowAccountLoginFrom", 1)[1].split(
            "void AMCloudAuthorizeFeature", 1
        )[0]
        self.assertIn("dispatch_get_main_queue()", login_route)
        self.assertIn("showAccountFrom:top", login_route)
        self.assertNotIn("showAuthenticationFrom", login_route)

        self.assertIn('#import "AMCloudSync.h"', EDITOR)
        for class_name, mangled_name in (
            (
                '@"AlightMotion.EffectGroupController"',
                '"_TtC12AlightMotion21EffectGroupController"',
            ),
            (
                '@"AlightMotion.EffectPickerPanelContentVC"',
                '"_TtC12AlightMotion26EffectPickerPanelContentVC"',
            ),
            (
                '@"AlightMotion.EffectPickerPersistCollectionView"',
                '"_TtC12AlightMotion33EffectPickerPersistCollectionView"',
            ),
            (
                '@"AlightMotion.EffectPickerCategoryVC"',
                '"_TtC12AlightMotion22EffectPickerCategoryVC"',
            ),
            (
                '@"AlightMotion.EffectPickerRecommendCollectionView"',
                '"_TtC12AlightMotion35EffectPickerRecommendCollectionView"',
            ),
            (
                '@"AlightMotion.EffectPickerSearchVC"',
                '"_TtC12AlightMotion20EffectPickerSearchVC"',
            ),
        ):
            self.assertIn(class_name, EDITOR)
            self.assertIn(mangled_name, EDITOR)

        gate = EDITOR.split("static BOOL AMEditorAllowEffectSelection", 1)[1].split(
            "static void AMEditorEffectGroupSelection", 1
        )[0]
        self.assertIn("AMCloudSyncHasLoggedInAccount()", gate)
        self.assertIn("AMEditorDeselectEffectItem", gate)
        self.assertIn("AMCloudSyncShowAccountLoginFrom", gate)
        self.assertIn('alertControllerWithTitle:@"请先登录"', gate)
        self.assertNotIn("AMCloudAuthorizeFeature", gate)

        wrappers = (
            ("AMEditorEffectGroupSelection", "AMEditorOriginalEffectGroupSelection"),
            (
                "AMEditorEffectPanelPresetSelection",
                "AMEditorOriginalEffectPanelPresetSelection",
            ),
            (
                "AMEditorEffectPersistSelection",
                "AMEditorOriginalEffectPersistSelection",
            ),
            (
                "AMEditorEffectCategorySelection",
                "AMEditorOriginalEffectCategorySelection",
            ),
            (
                "AMEditorEffectRecommendSelection",
                "AMEditorOriginalEffectRecommendSelection",
            ),
            (
                "AMEditorEffectSearchSelection",
                "AMEditorOriginalEffectSearchSelection",
            ),
        )
        for index, (wrapper_name, original_name) in enumerate(wrappers):
            start = EDITOR.index(f"static void {wrapper_name}")
            if index + 1 < len(wrappers):
                end = EDITOR.index(f"static void {wrappers[index + 1][0]}", start)
            else:
                end = EDITOR.index("static UIView *AMEditorViewForKey", start)
            wrapper = EDITOR[start:end]
            self.assertIn("if (!AMEditorAllowEffectSelection", wrapper)
            self.assertIn("return;", wrapper)
            if wrapper_name != "AMEditorEffectSearchSelection":
                self.assertLess(
                    wrapper.index("AMEditorAllowEffectSelection"),
                    wrapper.index(original_name),
                )

        search_start = EDITOR.index("static void AMEditorEffectSearchSelection")
        search_end = EDITOR.index("static UIView *AMEditorViewForKey", search_start)
        search_wrapper = EDITOR[search_start:search_end]
        self.assertIn('@"resultCollectionView"', search_wrapper)
        self.assertIn("collectionView != resultCollectionView", search_wrapper)
        self.assertLess(
            search_wrapper.index("collectionView != resultCollectionView"),
            search_wrapper.index("AMEditorAllowEffectSelection"),
        )
        self.assertGreaterEqual(
            search_wrapper.count("AMEditorOriginalEffectSearchSelection"), 4
        )
        self.assertGreater(
            search_wrapper.rindex("AMEditorOriginalEffectSearchSelection"),
            search_wrapper.index("AMEditorAllowEffectSelection"),
        )

        self.assertIn("AMEditorInstallEffectGroupLoginGate();", EDITOR)
        self.assertIn("AMEditorInstallEffectPanelPresetLoginGate();", EDITOR)
        self.assertIn("AMEditorInstallEffectPersistLoginGate();", EDITOR)
        self.assertIn("AMEditorInstallEffectCategoryLoginGate();", EDITOR)
        self.assertIn("AMEditorInstallEffectRecommendLoginGate();", EDITOR)
        self.assertIn("AMEditorInstallEffectSearchLoginGate();", EDITOR)
        self.assertNotIn("AMEditorInstallEffectBrowserLoginGate", EDITOR)
        self.assertNotIn("AMEditorEffectRender", EDITOR)

    def test_token_is_stored_only_in_keychain(self):
        self.assertIn("SecItemCopyMatching", CLOUD)
        self.assertIn("SecItemUpdate", CLOUD)
        self.assertIn("SecItemAdd", CLOUD)
        self.assertIn("SecItemDelete", CLOUD)
        self.assertIn("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly", CLOUD)
        self.assertNotIn("NSUserDefaults", CLOUD)

    def test_auth_and_cloud_routes_match_server_contract(self):
        for route in (
            "/auth/login",
            "/auth/register",
            "/auth/logout",
            "/ios/session/activate",
            "/ios/authorize",
            "/ios/plugins/manifest",
            "/ios/plugins/releases/",
            "/user/me",
            "/cloud/projects",
            "/upload",
            "/download",
            "/versions",
            "/restore",
        ):
            self.assertIn(route, CLOUD)
        self.assertIn('[@"Bearer " stringByAppendingString:token]', CLOUD)
        self.assertIn('forHTTPHeaderField:@"Authorization"', CLOUD)
        self.assertIn('json[@"code"]', CLOUD)
        self.assertIn('json[@"data"]', CLOUD)

    def test_plugin_network_methods_belong_to_cloud_client(self):
        client = CLOUD.split("@implementation AMCloudClient", 1)[1].split("\n@end", 1)[0]
        webview = CLOUD.split("@implementation AMCloudAccountWebViewController", 1)[1]
        webview = webview.split("\n@end", 1)[0]
        for method in ("loadPluginManifest:", "downloadPluginRelease:"):
            self.assertIn(method, client)
            self.assertNotIn(method, webview)
        self.assertIn("[self performMethod:", client)
        self.assertIn("self.session", client)

    def test_cloud_plugins_are_downloaded_installed_and_removed_automatically(self):
        for symbol in (
            "AMCloudPluginsInstallBundleHooks",
            "AMCloudPluginsRestoreInstalledReleaseForAuthorization",
            "AMCloudPluginsCurrentState",
            "AMCloudPluginsInstallArchive",
            "AMCloudPluginsRemoveAllIf",
            "AMCloudPluginsRemoveAll",
        ):
            self.assertIn(symbol, PLUGIN_HEADER)
            self.assertIn(symbol, PLUGINS)
        for trigger in (
            '@"install"',
            '@"did_become_active"',
            '@"foreground_timer"',
            '@"token_changed"',
            '@"account_activation"',
        ):
            self.assertIn(trigger, CLOUD)
        self.assertIn("scheduledTimerWithTimeInterval:60.0", CLOUD)
        self.assertIn("downloadPluginRelease", CLOUD)
        self.assertIn("AMCloudPluginsActivateInstalledRelease", CLOUD)
        self.assertIn('valueForHTTPHeaderField:@"X-AM-Plugin-SHA256"', CLOUD)
        self.assertIn("AMCloudPluginsRemoveAllIf", CLOUD)
        self.assertIn("permission_disabled", CLOUD)
        self.assertNotIn("plugin picker", CLOUD.lower())

    def test_plugin_sync_activates_ios_session_before_manifest(self):
        sync = CLOUD.rsplit("- (void)syncPluginsNow:", 1)[1].split(
            "- (void)syncPluginCatalog:", 1
        )[0]
        self.assertIn("pluginIOSSessionToken", CLOUD)
        self.assertIn("pluginIOSSessionActivationInFlight", CLOUD)
        self.assertIn("pluginIOSSessionActivationOperationID", CLOUD)
        self.assertIn("activateIOSSessionThenSyncPlugins:reason", sync)
        self.assertLess(
            sync.index("activateIOSSessionThenSyncPlugins:reason"),
            sync.index("self.pluginSyncInFlight = YES"),
        )
        activation = CLOUD.rsplit(
            "- (void)activateIOSSessionThenSyncPlugins:", 1
        )[1].split("- (void)downloadPluginCatalogItems:", 1)[0]
        self.assertIn("[self.client activateIOSSession", activation)
        self.assertIn("NSString *operationID = NSUUID.UUID.UUIDString", activation)
        self.assertIn(
            "if (![self.pluginIOSSessionActivationOperationID isEqualToString:operationID]) return;",
            activation,
        )
        self.assertIn("self.pluginIOSSessionActivationOperationID = operationID", activation)
        self.assertIn("self.pluginIOSSessionActivationOperationID = nil", activation)
        self.assertIn("self.pluginIOSSessionToken = token", activation)
        self.assertIn("[self syncPluginsNow:@\"session_activation\"]", activation)
        self.assertIn("cloud.plugins.session_activation_failed", activation)
        self.assertIn("self.pluginIOSSessionToken = nil", CLOUD)
        self.assertNotIn("self.pluginSyncPending = YES", activation)

    def test_cloud_plugins_support_per_item_incremental_delivery(self):
        for symbol in (
            "AMCloudPluginsInstallItemArchive",
            "AMCloudPluginsInstallItemArchiveWithMetadata",
            "AMCloudPluginsActivateCatalog",
        ):
            self.assertIn(symbol, PLUGIN_HEADER)
            self.assertIn(symbol, PLUGINS)
        self.assertIn("downloadPluginItem:", CLOUD)
        self.assertIn("syncPluginCatalog:", CLOUD)
        self.assertIn('manifest[@"protocolVersion"]', CLOUD)
        self.assertIn('manifest[@"catalogRevision"]', CLOUD)
        self.assertIn('manifest[@"plugins"]', CLOUD)
        self.assertIn('@"/ios/plugins/items/%@/versions/%@/download"', CLOUD)
        self.assertIn('AMCloudPluginsCatalogProtocolVersion = 8', PLUGINS)
        self.assertIn('@"protocol_version": @(AMCloudPluginsCatalogProtocolVersion)', PLUGINS)
        self.assertIn('AMCloudPluginsCatalogProtocolVersion', PLUGIN_HEADER)
        self.assertIn('@"catalog_revision"', PLUGINS)
        self.assertIn('@"plugins": statePlugins', PLUGINS)
        self.assertIn("AMCloudPluginsCopyCatalogDirectory", PLUGINS)
        self.assertIn("AMCloudPluginsCopyCatalogDirectorySkippingPaths", PLUGINS)
        self.assertIn("AMCloudPluginsValidateCatalogItemFiles", PLUGINS)
        self.assertIn("Cloud plugin items contain conflicting resource paths", PLUGINS)
        self.assertIn("Builtin override may contain only its target XML", PLUGINS)
        self.assertIn("legacy_path_override", PLUGINS)
        self.assertIn("AMCloudPluginsItemAllowsLegacyPathOverride", PLUGINS)
        self.assertIn("AMCloudPluginsLegacyXMLCanOverrideBundledOfficial", PLUGINS)
        self.assertIn("AMCloudPluginsIsLegacyCustomEffectID", PLUGINS)
        self.assertIn("AMCloudPluginsIsOfficialEffectID", PLUGINS)
        self.assertIn("Legacy plugin target XML effect id does not match metadata", PLUGINS)
        self.assertIn("isLegacyImageReplacement", PLUGINS)
        self.assertIn("isBuiltinImageReplacement", PLUGINS)
        self.assertIn("targetReferences containsObject", PLUGINS)
        self.assertIn("targetReferencedEffectIDs", PLUGINS)
        self.assertIn("AMCloudPluginsReferencedEffectIDsForXMLURL", PLUGINS)
        self.assertIn("AMCloudPluginsParseEffectData", PLUGINS)
        self.assertIn("narrow root-tag fallback", PLUGINS)
        self.assertIn("AMCloudPluginsIsLegacyCustomEffectID(sourceID)", PLUGINS)
        self.assertIn("resourceOwners[relativeKey]", PLUGINS)
        self.assertIn("sourceData isEqualToData:bundledData", PLUGINS)
        self.assertIn("AMCloudPluginsValidateLegacyCustomOverride", PLUGINS)
        self.assertIn("Conflicting cloud plugin targetPath or effectId", PLUGINS)
        self.assertIn("bundledEffectsURL, NSError **error", PLUGINS)
        self.assertIn("sourceID caseInsensitiveCompare:bundledID", PLUGINS)
        self.assertIn("isLegacyOfficialDependency", PLUGINS)
        self.assertIn("legacyPathOverride", CLOUD)
        activation = PLUGINS.split(
            "NSMutableArray *statePlugins", 1
        )[1].split("NSObject *commitLock", 1)[0]
        self.assertLess(
            activation.index("AMCloudPluginsValidateCatalogItemFiles"),
            activation.index("AMCloudPluginsCopyCatalogDirectorySkippingPaths"),
        )
        self.assertIn("AMCloudPluginsBundledEffectsURL", PLUGINS)
        self.assertIn("replaceExisting", PLUGINS)
        self.assertIn("Plugin dependency conflict", PLUGINS)
        self.assertIn("installed.count == plugins.count", CLOUD)

    def test_catalog_deduplicates_root_effect_ids_and_drops_legacy_releases(self):
        self.assertIn("AMCloudPluginsDedupeCatalogRootEffects", PLUGINS)
        self.assertIn("builtinOverridePaths", PLUGINS)
        self.assertIn("isBuiltinOverride", PLUGINS)
        self.assertIn("com.autfeng ID is a separate custom plugin", PLUGINS)
        self.assertIn("Official ids must stay at their IPA filename", PLUGINS)
        self.assertIn("A repaired official", PLUGINS)
        self.assertNotIn("AMCloudPluginsOfficialNamespaceAliasID", PLUGINS)
        self.assertNotIn("namespace-renamed copy of an IPA built-in", PLUGINS)
        self.assertIn("multiple primary XML files for effect id", PLUGINS)
        activation = PLUGINS.split(
            "NSMutableArray *statePlugins", 1
        )[1].split("NSObject *commitLock", 1)[0]
        self.assertIn("AMCloudPluginsDedupeCatalogRootEffects", activation)
        self.assertIn('URLByAppendingPathComponent:@"releases"', PLUGINS)
        self.assertIn("AMCloudPluginsCatalogProtocolVersion = 8", PLUGINS)
        legacy_restore = PLUGINS.split(
            "BOOL AMCloudPluginsRestoreInstalledReleaseForAuthorization", 1
        )[1]
        self.assertIn("Legacy full-release state predates the per-effect catalog", legacy_restore)
        self.assertIn('URLByAppendingPathComponent:@"releases"', legacy_restore)
        legacy_install = PLUGINS.split(
            "BOOL AMCloudPluginsInstallArchive", 1
        )[1].split("BOOL AMCloudPluginsRemoveAllIf", 1)[0]
        self.assertIn("AMCloudPluginsDedupeCatalogRootEffects", legacy_install)

    def test_client_skips_only_explicit_official_alias_manifest_items(self):
        self.assertIn("AMCloudManifestItemIsOfficialAlias", CLOUD)
        helper = CLOUD.split("static BOOL AMCloudManifestItemIsOfficialAlias", 1)[1]
        helper = helper.split("static NSError *AMCloudError", 1)[0]
        self.assertIn('[@"kind"]', helper)
        self.assertIn('[@"type"]', helper)
        self.assertIn('[@"officialAlias"]', helper)
        self.assertIn('[@"official_alias"]', helper)
        self.assertIn('@"custom_plugin"', helper)
        sync = CLOUD.rsplit("- (void)syncPluginCatalog:", 1)[1].split(
            "NSDictionary *state", 1
        )[0]
        self.assertIn("visiblePlugins", sync)
        self.assertIn("AMCloudManifestItemIsOfficialAlias", sync)
        self.assertIn("plugins = visiblePlugins", sync)
        self.assertNotIn("hasPrefix:@\"com.autfeng.\"", helper)

    def test_catalog_failure_clears_legacy_release_state(self):
        self.assertIn("cloud.plugins.legacy_release_cleared", CLOUD)
        failure = CLOUD.split("if (!activated) {", 1)[1].split(
            "NSDictionary *newState", 1
        )[0]
        self.assertIn('failedState[@"release_id"]', failure)
        self.assertIn("AMCloudPluginsRemoveAllIf", failure)
        self.assertIn("catalog_activation_failed", failure)

    def test_custom_plugins_cannot_claim_a_bundled_official_effect_path(self):
        self.assertIn(
            "AMCloudPluginsCustomPluginTargetsBundledEffect", PLUGINS
        )
        helper = PLUGINS.split(
            "static BOOL AMCloudPluginsCustomPluginTargetsBundledEffect", 1
        )[1].split("static BOOL AMCloudPluginsValidateBuiltinOverride", 1)[0]
        self.assertIn('isEqualToString:@"custom_plugin"', helper)
        self.assertIn("AMCloudPluginsBuiltinTargetURL", helper)
        self.assertIn("AMCloudPluginsBundledEffectsURL", helper)
        self.assertIn("AMCloudPluginsEffectIDForXMLURL", helper)
        self.assertIn("AMCloudPluginsIsOfficialEffectID(bundledID)", helper)

        catalog_entry = PLUGINS.split(
            "static BOOL AMCloudPluginsCatalogEntryIsSafe", 1
        )[1].split("static NSURL *AMCloudPluginsBuiltinTargetURL", 1)[0]
        self.assertIn(
            "AMCloudPluginsCustomPluginTargetsBundledEffect(plugin)) return NO;",
            catalog_entry,
        )

        identity = PLUGINS.split(
            "static BOOL AMCloudPluginsValidateCatalogIdentity", 1
        )[1].split("static void AMCloudPluginsSetActiveState", 1)[0]
        self.assertIn("AMCloudPluginsCustomPluginTargetsBundledEffect", identity)
        self.assertIn("cannot reuse an IPA built-in effect id", identity)
        self.assertIn(
            "Custom plugins may not replace a bundled official effect", identity
        )

        installer = PLUGINS.split(
            "BOOL AMCloudPluginsInstallItemArchiveWithMetadata", 1
        )[1].split("static NSURL *AMCloudPluginsBundledEffectsURL", 1)[0]
        self.assertIn("AMCloudPluginsCustomPluginTargetsBundledEffect", installer)
        self.assertIn("return NO;", installer)

    def test_custom_plugin_identity_is_checked_before_item_commit_and_catalog_copy(self):
        self.assertIn("AMCloudPluginsValidateCustomPluginIdentity", PLUGINS)
        self.assertIn("Custom plugin XML effect id does not match metadata", PLUGINS)
        self.assertIn("Custom plugin cannot use an IPA official effect id", PLUGINS)
        installer = PLUGINS.split(
            "BOOL AMCloudPluginsInstallItemArchiveWithMetadata", 1
        )[1].split("static NSURL *AMCloudPluginsBundledEffectsURL", 1)[0]
        self.assertLess(
            installer.index("AMCloudPluginsValidateCustomPluginIdentity"),
            installer.index("moveItemAtURL:stagingURL toURL:finalURL"),
        )
        validator = PLUGINS.split(
            "static BOOL AMCloudPluginsValidateCatalogItemFiles", 1
        )[1].split("BOOL AMCloudPluginsActivateCatalog", 1)[0]
        self.assertIn("AMCloudPluginsValidateCustomPluginIdentity", validator)

    def test_legacy_full_release_validates_official_ids_at_original_paths(self):
        self.assertIn("AMCloudPluginsValidateLegacyReleaseEffects", PLUGINS)
        self.assertIn("Legacy release official XML id does not match the IPA baseline", PLUGINS)
        self.assertIn("Legacy release cannot relocate an IPA official effect id", PLUGINS)
        restore = PLUGINS.split(
            "static BOOL AMCloudPluginsActivatePersistedState", 1
        )[1].split("static BOOL AMCloudPluginsActivatePersistedCatalog", 1)[0]
        self.assertIn("AMCloudPluginsValidateLegacyReleaseEffects", restore)
        install = PLUGINS.split(
            "BOOL AMCloudPluginsInstallArchive", 1
        )[1].split("BOOL AMCloudPluginsRemoveAllIf", 1)[0]
        self.assertIn("AMCloudPluginsValidateLegacyReleaseEffects", install)

    def test_catalog_identity_errors_include_item_context(self):
        self.assertIn("AMCloudPluginsValidationErrorForItem", PLUGINS)
        self.assertIn('plugin=%@', PLUGINS)
        self.assertIn('name=%@', PLUGINS)
        self.assertIn('version=%@', PLUGINS)
        self.assertIn('effectId=%@', PLUGINS)
        self.assertIn('targetPath=%@', PLUGINS)
        self.assertIn('sourceId=%@', PLUGINS)
        self.assertIn('source=%@', PLUGINS)
        self.assertIn(
            "Legacy plugin override XML effect id does not match metadata (sourceId=%@)",
            PLUGINS,
        )

    def test_builtin_override_repairs_ios_compatibility_from_ipa_baseline(self):
        self.assertIn("rootAttributes", PLUGINS)
        self.assertIn("AMCloudPluginsRootAttributeForXMLURL", PLUGINS)
        self.assertIn("AMCloudPluginsEnsureRootAttribute", PLUGINS)
        self.assertIn("AMCloudPluginsRepairBuiltinCompatibility", PLUGINS)
        self.assertIn('@"compat"', PLUGINS)
        self.assertIn('@"maxoverdraw"', PLUGINS)
        self.assertIn('@"max-overdraw"', PLUGINS)
        self.assertIn("Builtin override compat does not match the IPA baseline", PLUGINS)
        self.assertIn("AMCloudPluginsRepairBuiltinCompatibility(cloudURL, bundledURL, error)", PLUGINS)
        self.assertIn("AMCloudPluginsRepairBuiltinCompatibility(sourceURL, bundledURL, error)", PLUGINS)
        validation = PLUGINS.split(
            "static BOOL AMCloudPluginsValidateBuiltinOverride(", 1
        )[1].split("static BOOL AMCloudPluginsValidateLegacyCustomOverride(", 1)[0]
        self.assertLess(
            validation.index("AMCloudPluginsRepairBuiltinCompatibility"),
            validation.index("AMCloudPluginsEffectIDForXMLURL(cloudURL"),
        )

    def test_catalog_activation_repairs_stale_cached_items_once(self):
        self.assertIn("pluginCatalogRepairAttempted", CLOUD)
        # r89：修复不再限 4 种错误字符串——任何激活失败都触发一次修复。
        self.assertIn("cloud.plugins.catalog_repair_reason", CLOUD)
        self.assertIn("cloud.plugins.catalog_repair_begin", CLOUD)
        self.assertIn("cloud.plugins.catalog_repair_retry", CLOUD)
        self.assertIn("cloud.plugins.catalog_repair_failed", CLOUD)
        self.assertIn("AMCloudPluginsRemoveAllIf", CLOUD)
        self.assertIn("self.pluginCatalogRepairAttempted = YES", CLOUD)
        self.assertIn("[self syncPluginCatalog:plugins revision:revision", CLOUD)
        repair = CLOUD.split(
            "if (!activated && !self.pluginCatalogRepairAttempted", 1
        )[1].split("NSDictionary *newState", 1)[0]
        self.assertIn("AMCloudAuthMatches(token, authorizationGeneration)", repair)
        self.assertIn("if (cleared)", repair)

    def test_persisted_catalog_is_invalidated_when_ipa_builtin_effects_change(self):
        self.assertIn("AMCloudPluginsBundledEffectsFingerprint", PLUGINS)
        self.assertIn('bundled_effects_fingerprint', PLUGINS)
        self.assertIn('The IPA was replaced while the app data survived', PLUGINS)
        self.assertIn("AMCloudPluginsInvalidateStaleCatalog", PLUGINS)
        self.assertIn("AMCloudPluginsInvalidatePersistedState(manager)", PLUGINS)
        self.assertIn("removeItemAtURL:catalogURL", PLUGINS)
        restore = PLUGINS.split(
            "static BOOL AMCloudPluginsActivatePersistedCatalog", 1
        )[1].split("BOOL AMCloudPluginsRestoreInstalledReleaseForAuthorization", 1)[0]
        self.assertIn("storedFingerprint", restore)
        self.assertIn("currentFingerprint", restore)
        self.assertIn("AMCloudPluginsSetActiveState(nil, nil, 0)", restore)
        self.assertIn("AMCloudPluginsInvalidateStaleCatalog(manager)", restore)
        self.assertIn("AMCloudPluginsCatalogContainsBundledEffects", PLUGINS)
        self.assertIn("Older catalogs could contain only cloud-delivered files", PLUGINS)
        self.assertIn("persistedEffectsURL", restore)
        self.assertLess(
            restore.index("storedFingerprint"),
            restore.index("for (NSDictionary *plugin in plugins)"),
        )
        legacy_restore = PLUGINS.split(
            "static BOOL AMCloudPluginsActivatePersistedState", 1
        )[1].split("static BOOL AMCloudPluginsActivatePersistedCatalog", 1)[0]
        self.assertIn("Legacy release state predates the merged-catalog fingerprint", PLUGINS)
        self.assertIn("AMCloudPluginsCatalogContainsBundledEffects", legacy_restore)
        self.assertIn("AMCloudPluginsInvalidateStaleCatalog(manager)", legacy_restore)
        self.assertIn("AMCloudPluginsCatalogProtocolVersion", restore)
        self.assertIn("AMCloudPluginsInvalidateStaleCatalog(NSFileManager.defaultManager)", PLUGINS)

    def test_catalog_passive_dependencies_do_not_claim_or_overwrite_paths(self):
        validator = PLUGINS.split(
            "static BOOL AMCloudPluginsValidateCatalogItemFiles(", 1
        )[1].split("BOOL AMCloudPluginsActivateCatalog", 1)[0]
        self.assertIn(
            "BOOL baselineIdentical = bundled.length && [bundled isEqualToData:incoming]",
            validator,
        )
        passive_branch = validator.split("if (baselineIdentical) {", 1)[1].split(
            "if (!ownedURL && resourceOwners)", 1
        )[0]
        self.assertIn("[skipRelativePaths addObject:relativeKey]", passive_branch)
        self.assertNotIn("resourceOwners[relativeKey] =", passive_branch)
        self.assertLess(
            validator.index("if (baselineIdentical) {"),
            validator.index("resourceOwners[relativeKey] = sourceURL"),
        )

        copier = PLUGINS.split(
            "static BOOL AMCloudPluginsCopyCatalogDirectorySkippingPaths(", 1
        )[1].split("static BOOL AMCloudPluginsCopyCatalogDirectory(", 1)[0]
        self.assertIn("[skipRelativePaths containsObject:relativeKey]", copier)

        activation = PLUGINS.split(
            "NSMutableArray *statePlugins", 1
        )[1].split("NSObject *commitLock", 1)[0]
        self.assertIn("NSMutableSet<NSString *> *skipRelativePaths", activation)
        self.assertIn("resourceOwners, skipRelativePaths", activation)
        self.assertIn("skipRelativePaths,\n\t\t\t\t\tsourceEffects", activation)

    def test_non_target_dependencies_require_target_xml_authorization(self):
        validator = PLUGINS.split(
            "static BOOL AMCloudPluginsValidateCatalogItemFiles(", 1
        )[1].split("BOOL AMCloudPluginsActivateCatalog", 1)[0]
        self.assertIn(
            "targetReferencedEffectIDs = AMCloudPluginsReferencedEffectIDsForXMLURL(\n"
            "            targetURL",
            validator,
        )
        self.assertNotIn("[referencedEffectIDs unionSet:", validator)
        self.assertIn(
            "bundledURL, targetReferencedEffectIDs)",
            validator,
        )
        self.assertIn(
            "BOOL isReferencedByTarget = [targetReferences containsObject:relativeKey]",
            validator,
        )
        self.assertIn(
            "isLegacyImageReplacement = legacyPathOverride && imageReplacement &&\n"
            "            isReferencedByTarget && bundled.length",
            validator,
        )
        self.assertIn(
            "isBuiltinImageReplacement = [kind isEqualToString:@\"builtin_override\"] &&\n"
            "            imageReplacement && isReferencedByTarget && bundled.length",
            validator,
        )
        self.assertIn(
            "BOOL isSharedNewResource = !bundled.length && ownedURL && ownedIdentical",
            validator,
        )
        self.assertNotIn("BOOL identical = existing", validator)
        rejection = validator.split(
            "if (!isSharedNewResource && !isTarget", 1
        )[1].split("return NO;", 1)[0]
        for required_gate in (
            "!isLegacyOfficialDependency",
            "!isBuiltinImageReplacement",
            "!isLegacyImageReplacement",
        ):
            self.assertIn(required_gate, rejection)
        self.assertIn("Builtin override may contain only its target XML", validator)

    def test_catalog_state_restore_accepts_flattened_item_metadata(self):
        version_helper = PLUGINS.split(
            "static NSString *AMCloudPluginsItemVersionID", 1
        )[1].split("static NSString *AMCloudPluginsItemSHA", 1)[0]
        sha_helper = PLUGINS.split(
            "static NSString *AMCloudPluginsItemSHA", 1
        )[1].split("static BOOL AMCloudPluginsCatalogEntryIsSafe", 1)[0]
        self.assertIn('plugin[@"version_id"]', version_helper)
        self.assertIn('plugin[@"sha256"]', sha_helper)
        self.assertIn('version[@"id"]', version_helper)
        self.assertIn('version[@"sha256"]', sha_helper)
        self.assertIn("AMCloudPluginsInstallItemArchiveWithMetadata", PLUGINS)
        self.assertIn(
            "AMCloudPluginsInstallItemArchiveWithMetadata(\n                archiveURL, pluginID, versionID, sha, plugin",
            CLOUD,
        )
        install = PLUGINS.split(
            "BOOL AMCloudPluginsInstallItemArchiveWithMetadata", 1
        )[1].split("static NSURL *AMCloudPluginsBundledEffectsURL", 1)[0]
        self.assertIn("AMCloudPluginsValidateBuiltinOverride", install)
        self.assertIn('@"kind": kind', install)
        self.assertIn('storedMetadata[@"target_path"]', install)

    def test_plugin_download_has_visible_start_and_result_alerts(self):
        self.assertIn("beginPluginDownloadNoticeForRelease", CLOUD)
        self.assertIn("finishPluginDownloadNoticeInstalled", CLOUD)
        self.assertIn('@"正在下载云端插件"', CLOUD)
        self.assertIn('@"云端插件下载完成"', CLOUD)
        self.assertIn('@"云端插件下载失败"', CLOUD)
        sync = CLOUD.rsplit("- (void)syncPluginsNow:", 1)[1].split(
            "- (void)finishPluginSync", 1
        )[0]
        self.assertLess(
            sync.index("beginPluginDownloadNoticeForRelease"),
            sync.index("downloadPluginRelease:release"),
        )
        self.assertIn("effect_count", sync)
        self.assertIn("showPluginDownloadNoticeIfPossible", CLOUD)
        self.assertIn("hidePluginDownloadNotice", CLOUD)
        self.assertIn("cancelPluginDownloadNotice", CLOUD)
        self.assertIn("[window addSubview:overlay]", CLOUD)
        self.assertIn('@"后台继续下载" : @"知道了"', CLOUD)
        self.assertIn("pluginDownloadNoticeGeneration", CLOUD)
        self.assertIn("pluginDownloadNoticeOperationID", CLOUD)
        self.assertIn("AMCloudGradientProgressView", CLOUD)
        self.assertIn("AMCloudGradientButton", CLOUD)
        self.assertIn("#import <QuartzCore/QuartzCore.h>", CLOUD)
        self.assertIn("updatePluginDownloadNoticeCompletedBytes", CLOUD)
        self.assertIn("AMCloudTrackDownloadTask", CLOUD)
        self.assertIn("systemImageNamed:", CLOUD)
        self.assertIn("panel.layer.cornerRadius = 24", CLOUD)
        self.assertIn("pluginSyncOperationID = nil", CLOUD)
        self.assertIn("pluginSyncInFlight = NO", CLOUD)
        self.assertIn("AMCloudPostTokenChanged();", CLOUD)
        self.assertLess(
            CLOUD.index("AMCloudPostTokenChanged();", CLOUD.index("if (changed)")),
            CLOUD.index("AMCloudCleanupPluginsForAuth(token, generation);"),
        )
        cleanup = CLOUD.split("static void AMCloudCleanupPluginsForAuth", 1)[1].split(
            "static BOOL AMCloudWriteToken", 1
        )[0]
        self.assertNotIn("AMCloudPostTokenChanged", cleanup)
        self.assertIn("if (cleanupURL)", sync)
        self.assertGreaterEqual(
            sync.count("[self.pluginSyncOperationID isEqualToString:operationID]"),
            4,
        )
        self.assertIn("UILayoutPriorityDefaultHigh", CLOUD)
        self.assertIn("constraintLessThanOrEqualToAnchor:overlay.widthAnchor", CLOUD)
        self.assertIn("finishPluginSyncAllowingPending:NO", sync)
        item_progress = CLOUD.split(
            "[self.client downloadPluginItem:plugin progress:", 1
        )[1].split("long long delta", 1)[0]
        self.assertIn(
            "[self.pluginSyncOperationID isEqualToString:operationID]",
            item_progress,
        )
        self.assertIn(
            "[self.pluginDownloadNoticeOperationID isEqualToString:operationID]",
            item_progress,
        )
        self.assertIn("AMCloudAuthMatches(token, authorizationGeneration)", item_progress)
        initial_progress = CLOUD.split("progressLabel.text =", 1)[1].split(
            ': @"正在连接云端";', 1
        )[0]
        self.assertIn("self.pluginDownloadCompletedBytes", initial_progress)
        self.assertIn("self.pluginDownloadCompletedItems", initial_progress)
        timer = CLOUD.split("- (void)pluginSyncTimerFired:", 1)[1].split(
            "- (void)syncPluginsNow:", 1
        )[0]
        self.assertIn('@"foreground_timer"', timer)
        in_flight = sync.split("if (self.pluginSyncInFlight)", 1)[1].split(
            "self.pluginSyncInFlight = YES", 1
        )[0]
        self.assertIn('![reason isEqualToString:@"foreground_timer"]', in_flight)

    def test_stale_authenticated_responses_cannot_delete_a_new_token(self):
        self.assertIn("AMCloudInvalidateTokenForRequest", CLOUD)
        self.assertIn('valueForHTTPHeaderField:@"Authorization"', CLOUD)
        self.assertIn("AMCloudInvalidateToken(logoutToken)", CLOUD)
        self.assertNotIn("AMCloudInvalidateToken(activationToken)", CLOUD)
        self.assertIn("if (response.statusCode == 401 && authenticated)", CLOUD)
        self.assertGreaterEqual(
            CLOUD.count("AMCloudInvalidateTokenForRequest(request)"), 3
        )
        self.assertIn("AMCloudAuthPerformSync", CLOUD)
        self.assertIn("AMCloudDeleteTokenMatching(token, YES)", CLOUD)
        self.assertIn("AMCloudPluginsSetAuthorizationGeneration", CLOUD)
        self.assertIn("if (hadToken) AMCloudPostTokenChanged();", CLOUD)
        self.assertIn("AMCloudCleanupPluginsForAuth(nil, generation);", CLOUD)
        self.assertNotIn(
            "if (response.statusCode == 401) AMCloudDeleteToken();", CLOUD
        )
        self.assertNotIn(
            "if (response.statusCode == 401 && authenticated) AMCloudDeleteToken();",
            CLOUD,
        )

    def test_plugin_install_and_cleanup_share_a_serial_commit_lane(self):
        self.assertIn("AMCloudPluginsMutationQueue", PLUGINS)
        self.assertIn("DISPATCH_QUEUE_SERIAL", PLUGINS)
        self.assertIn("AMCloudPluginsPerformMutation", PLUGINS)
        self.assertIn("AMCloudPluginsCommitGuard", PLUGIN_HEADER)
        self.assertIn("commitGuard(commit)", PLUGINS)
        self.assertIn("if (commitGuardReturned || commitInvoked) return;", PLUGINS)
        self.assertIn("@synchronized (commitLock)", PLUGINS)
        self.assertIn("不得保存或逃逸 commit", PLUGIN_HEADER)
        self.assertIn("返回 NO 时不得调用 commit", PLUGIN_HEADER)
        self.assertIn("if (!authorized && commitAccepted && installed)", PLUGINS)
        self.assertIn("AMCloudCommitIfAuthMatches", CLOUD)
        self.assertIn("authorizationGeneration", PLUGINS)
        self.assertIn('@"authorization_key"', PLUGINS)

    def test_plugin_state_restore_and_cleanup_are_fail_closed(self):
        load_state = PLUGINS.split("static BOOL AMCloudPluginsActivatePersistedState", 1)[1]
        load_state = load_state.split("static NSString *AMCloudPluginsRelativeDirectory", 1)[0]
        self.assertIn("id object =", load_state)
        self.assertIn("[object isKindOfClass:NSDictionary.class]", load_state)
        self.assertIn("AMCloudPluginsRevocationURL", load_state)

        cleanup = PLUGINS.split("BOOL AMCloudPluginsRemoveAllIf", 1)[1]
        cleanup = cleanup.split("void AMCloudPluginsRemoveAll", 1)[0]
        invalidate_at = cleanup.index("AMCloudPluginsInvalidatePersistedState")
        remove_root_at = cleanup.index("removeItemAtURL:rootURL")
        self.assertLess(invalidate_at, remove_root_at)
        self.assertIn("AMCloudPluginsPersistRevocationMarker", cleanup)
        self.assertIn("removed = rootKnown && !rootExists", cleanup)
        self.assertIn("attributesOfItemAtPath", PLUGINS)
        self.assertNotIn("fileExistsAtPath", PLUGINS)
        self.assertIn("NSDataWritingAtomic", PLUGINS)
        self.assertIn("插件根目录已不存在", PLUGIN_HEADER)

        hook_install = PLUGINS.split("void AMCloudPluginsInstallBundleHooks", 1)[1]
        hook_install = hook_install.split("BOOL AMCloudPluginsActivateInstalledRelease", 1)[0]
        self.assertNotIn("ActivatePersistedState", hook_install)

        early_restore = CLOUD.split("void AMCloudSyncInstallPluginHooksEarly", 1)[1]
        early_restore = early_restore.split("void AMCloudSyncInstall", 1)[0]
        self.assertIn("AMCloudReadAuthContext", early_restore)
        # 2026-10 起恢复由授权心跳执法门控（心跳过期即锁特效，续期成功才
        # 恢复）：早启动路径不再允许无条件恢复插件。
        self.assertIn("AMCloudEnforceAuthzHeartbeat(NO);", early_restore)
        self.assertNotIn("AMCloudPluginsRestoreInstalledReleaseForAuthorization",
                         early_restore)
        self.assertIn("不会从磁盘恢复插件", PLUGIN_HEADER)

        manifest = CLOUD.split("BOOL enabled =", 1)[1].split(
            "[self.client downloadPluginRelease", 1
        )[0]
        activate_at = manifest.index("AMCloudPluginsActivateInstalledRelease")
        up_to_date_at = manifest.index('AMCloudDiagnostic(@"cloud.plugins.up_to_date"')
        self.assertLess(activate_at, up_to_date_at)

    def test_bundle_hook_overrides_only_changed_resources_and_appends_new_effects(self):
        for selector in (
            "URLsForResourcesWithExtension:subdirectory:",
            "URLForResource:withExtension:subdirectory:",
            "pathsForResourcesOfType:inDirectory:",
            "pathForResource:ofType:inDirectory:",
        ):
            self.assertIn(selector, PLUGINS)
        self.assertIn('caseInsensitiveCompare:@"BuiltinEffects"', PLUGINS)
        self.assertIn("remaining[key] = URL", PLUGINS)
        self.assertIn("AMCloudPluginsShouldUseCloudResource", PLUGINS)
        self.assertIn("[merged addObject:served ?: bundledURL]", PLUGINS)
        self.assertIn("if (served) [merged addObject:served]", PLUGINS)
        self.assertIn("contentsOfDirectoryAtURL", PLUGINS)
        # r90：禁令针对 Hook 服务路径；后台加密巡检（插件队列维护路径）
        # 用 enumeratorAtURL 做整树深扫，不影响服务语义。
        hook_region = PLUGINS[PLUGINS.index("static NSArray<NSURL *> *AMCloudBundleURLsHook"):
                              PLUGINS.index("static IMP AMCloudPluginsInstallHook")]
        self.assertNotIn("enumeratorAtURL", hook_region)
        self.assertIn("AMCloudPluginsRelativeDirectory", PLUGINS)
        self.assertNotIn("AMCloudPluginsBuiltinEffectsRootURL", PLUGINS)
        self.assertIn("NSURL *bundled = AMCloudOriginalBundleURL", PLUGINS)
        self.assertIn("NSString *bundled = AMCloudOriginalBundlePath", PLUGINS)
        self.assertIn("AMCloudPluginsShouldUseCloudResource(cloud, bundled)", PLUGINS)
        self.assertIn("AMCloudPluginsShouldUseCloudResource(cloud, bundledURL)", PLUGINS)
        self.assertNotIn("@selector(URLForResource:withExtension:),", PLUGINS)
        self.assertNotIn("@selector(pathForResource:ofType:),", PLUGINS)
        self.assertIn("AMCloudBundleHookGuardKey", PLUGINS)
        self.assertIn("AMCloudSyncInstallPluginHooksEarly();", EXPORT)

    def test_bundle_resource_hot_path_uses_bounded_caches_and_invalidates_them(self):
        self.assertIn("AMCloudPluginsFilesCache", PLUGINS)
        self.assertIn("AMCloudPluginsResourceDecisionCache", PLUGINS)
        self.assertIn("cache.countLimit = 256", PLUGINS)
        self.assertIn("cache.countLimit = 1024", PLUGINS)
        self.assertIn("AMCloudPluginsClearRuntimeCaches();", PLUGINS)
        self.assertIn("[AMCloudPluginsFilesCache() removeAllObjects]", PLUGINS)
        self.assertIn("[AMCloudPluginsResourceDecisionCache() removeAllObjects]", PLUGINS)
        active_state = PLUGINS.split("static void AMCloudPluginsSetActiveState", 1)[1]
        active_state = active_state.split("void AMCloudPluginsSetAuthorizationGeneration", 1)[0]
        self.assertIn("AMCloudPluginsClearRuntimeCaches();", active_state)
        generation = PLUGINS.split("void AMCloudPluginsSetAuthorizationGeneration", 1)[1]
        generation = generation.split("static uint64_t AMCloudPluginsAuthorizationGeneration", 1)[0]
        self.assertIn("AMCloudPluginsClearRuntimeCaches();", generation)
        files = PLUGINS.split("static NSArray<NSURL *> *AMCloudPluginsFiles", 1)[1]
        files = files.split("static BOOL AMCloudPluginsShouldUseCloudResource", 1)[0]
        self.assertIn("objectForKey:cacheKey", files)
        self.assertIn("setObject:result forKey:cacheKey", files)
        decision = PLUGINS.split("static BOOL AMCloudPluginsShouldUseCloudResource", 1)[1]
        decision = decision.split("static NSArray<NSURL *> *AMCloudPluginsMergeServingResourceURLs", 1)[0]
        self.assertIn("objectForKey:cacheKey", decision)
        self.assertIn("setObject:@(useCloud) forKey:cacheKey", decision)

    def test_plugin_zip_uses_existing_strict_extractor(self):
        self.assertIn("AMProjExtractPluginArchive", IMPORT_ARCHIVE)
        for required in (
            "AMProjImportReadDirectory",
            "AMProjImportValidateLocalHeaders",
            "AMProjImportExtractEntry",
            '@"BuiltinEffects/"',
            '@"xml", @"png", @"jpg", @"webp"',
            "AMProjImportArchiveErrorUnsafeEntry",
        ):
            self.assertIn(required, IMPORT_ARCHIVE)

    def test_upload_is_file_backed_and_integrity_claimed(self):
        self.assertIn("uploadTaskWithRequest:request fromFile:fileURL", CLOUD)
        self.assertIn('forHTTPHeaderField:@"Content-Length"', CLOUD)
        self.assertIn('forHTTPHeaderField:@"X-AMProj-Filename"', CLOUD)
        self.assertIn('forHTTPHeaderField:@"X-AMProj-SHA256"', CLOUD)
        self.assertIn("AMCloudSHA256(fileURL", CLOUD)

    def test_project_download_is_verified_then_staged_without_claiming_import_success(self):
        self.assertIn("downloadTaskWithRequest:request", CLOUD)
        self.assertIn("caseInsensitiveCompare:expectedSHA", CLOUD)
        self.assertIn("response.expectedContentLength", CLOUD)
        download_start = CLOUD.rindex("- (void)downloadAndImportProject:")
        project_download = CLOUD[download_start:]
        project_download = project_download.split(
            "- (void)showVersionsForProject:", 1
        )[0]
        self.assertIn("AMCloudManager *manager = weakSelf", project_download)
        self.assertIn(
            "AMCloudImportAsyncHandler asyncHandler = manager.asyncImportHandler",
            project_download,
        )
        self.assertIn(
            "asyncHandler(URL, filename, cleanupURL, handoffCompletion)",
            project_download,
        )
        self.assertIn("AMCloudImportHandler importHandler = manager.importHandler", project_download)
        self.assertIn("importHandler(URL, filename, cleanupURL)", project_download)
        self.assertNotIn("weakSelf.asyncImportHandler(", project_download)
        self.assertNotIn("weakSelf.importHandler(", project_download)
        self.assertIn("AMCloudRetainProjectDownloadForRetry", project_download)
        self.assertIn("@catch (NSException *exception)", project_download)
        self.assertNotIn("@finally", project_download)
        self.assertIn('@"cloud.project_handoff_staged"', project_download)
        self.assertIn('@"import_confirmed": @NO', project_download)
        self.assertIn("if (!staged)", project_download)
        self.assertIn("dispatch_get_global_queue(QOS_CLASS_UTILITY, 0)", project_download)
        self.assertIn("completionCalled", project_download)
        self.assertIn("AMCloudProjectHandoffTimeout", project_download)
        self.assertIn('cloud.project_handoff_timeout', project_download)
        self.assertIn("AMProjV865ProjectFlowCancelDocument(URL)", project_download)
        self.assertIn('cloud.project_handoff_manager_deallocated', project_download)
        self.assertIn('cloud.project_handoff_completion_exception', project_download)

    def test_project_download_retention_is_marked_and_only_cleans_its_own_uuid_directory(self):
        self.assertIn('AMCloudProjectRetryMarkerFilename = @".amproj-retry.plist"', CLOUD)
        self.assertIn('AMCloudProjectRetryRetention = 24 * 60 * 60', CLOUD)
        self.assertIn("AMCloudProjectDownloadDirectoryIsDirectChild", CLOUD)
        self.assertIn("AMCloudCleanupExpiredProjectDownloads", CLOUD)
        self.assertIn("NSPropertyListSerialization", CLOUD)
        self.assertIn("marker_written", CLOUD)
        self.assertIn("currentExpiry", CLOUD)

    def test_cloud_import_handler_installers_are_mutually_exclusive(self):
        sync = CLOUD.split("- (void)installWithImportHandler:", 1)[1].split(
            "- (void)applicationDidBecomeActive:", 1
        )[0]
        async_install = CLOUD.split("- (void)installWithAsyncImportHandler:", 1)[1].split(
            "- (void)applicationDidBecomeActive:", 1
        )[0]
        self.assertIn("self.asyncImportHandler = nil", sync)
        self.assertIn("[self installWithImportHandler:nil]", async_install)

    def test_async_cloud_install_entrypoint_is_explicit(self):
        self.assertIn("AMCloudImportAsyncHandler", HEADER)
        self.assertIn("AMCloudSyncInstallAsync", HEADER)
        self.assertIn("void AMCloudSyncInstallAsync", CLOUD)
        self.assertIn("installWithAsyncImportHandler", CLOUD)

    def test_json_envelope_requires_explicit_zero_code(self):
        self.assertIn("|| !code", CLOUD)
        self.assertIn("if (code.integerValue != 0)", CLOUD)

    def test_projects_account_entry_replaces_the_existing_rightmost_item(self):
        self.assertIn('hasSuffix:@"ProjectsVC"', CLOUD)
        self.assertIn('hasSuffix:@"ProjectsListVC"', CLOUD)
        self.assertIn("AMCloudProjectsViewDidAppear", CLOUD)
        self.assertIn("if (updated.count) updated[0] = accountItem", CLOUD)
        self.assertIn("person.crop.circle", CLOUD)
        self.assertIn("AMCloudAccountWebViewController", CLOUD)
        self.assertIn("WKWebView", CLOUD)
        self.assertIn("https://am.meowcr.cn/%@?embed=1&platform=ios", CLOUD)
        self.assertIn('isEqualToString:@"backup"] ? @"backup.html" : @"me.html"', CLOUD)
        self.assertIn('name:@"amAccount"', CLOUD)

    def test_native_my_account_route_is_replaced_before_presentation_or_push(self):
        for symbol in (
            "AMCloudSyncReplacementForNativeAccountPresentation",
            "AMCloudSyncReplacementForNativeAccountPush",
        ):
            self.assertIn(symbol, HEADER)
            self.assertIn(symbol, CLOUD)
            self.assertIn(symbol, EXPORT)
        self.assertIn('isEqualToString:@"AlightMotion.MyAccountVC"', CLOUD)
        self.assertIn(
            'isEqualToString:@"_TtC12AlightMotion11MyAccountVC"', CLOUD
        )
        self.assertNotIn('hasSuffix:@"MyAccountVC"', CLOUD)
        self.assertIn("AMCloudContainsNativeAccountController", CLOUD)
        detector = CLOUD.split(
            "static BOOL AMCloudContainsNativeAccountController", 1
        )[1].split("static IMP AMCloudOriginalProjectsViewDidAppear", 1)[0]
        self.assertIn(".topViewController", detector)
        self.assertIn(".selectedViewController", detector)
        self.assertNotIn("childViewControllers", detector)
        self.assertIn("![NSThread isMainThread]", CLOUD)
        presentation_handler = CLOUD.split(
            "AMCloudSyncReplacementForNativeAccountPresentation", 1
        )[1].split("AMCloudSyncReplacementForNativeAccountPush", 1)[0]
        self.assertIn("newAccountControllerForRoute", presentation_handler)
        self.assertIn("return navigation;", presentation_handler)
        self.assertNotIn("dispatch_async", presentation_handler)

        push_handler = CLOUD.split(
            "AMCloudSyncReplacementForNativeAccountPush", 1
        )[1].split("AMCloudSyncUploadActivities", 1)[0]
        self.assertIn("newAccountControllerForRoute", push_handler)
        self.assertIn("return account;", push_handler)
        self.assertNotIn("dispatch_async", push_handler)
        self.assertNotIn("weakNavigationController", push_handler)

        presentation = EXPORT.split("static void hooked_presentVC", 1)[1]
        presentation = presentation.split("#if AMPROJ_DEBUG", 1)[0]
        replacement = presentation.index(
            "AMCloudSyncReplacementForNativeAccountPresentation"
        )
        native_forward = presentation.index("orig_presentVC(self", replacement)
        self.assertLess(replacement, native_forward)
        self.assertIn(
            "orig_presentVC(self, _cmd, accountReplacement, animated, nil)",
            presentation,
        )

        navigation = EXPORT.split("static void hooked_navigationPush", 1)[1]
        navigation = navigation.split("static void amproj_forwardPresentation", 1)[0]
        replacement = navigation.index(
            "AMCloudSyncReplacementForNativeAccountPush"
        )
        native_push = navigation.index("orig_navigationPush", replacement)
        self.assertLess(replacement, native_push)
        self.assertIn(
            "orig_navigationPush(self, _cmd, accountReplacement, animated)",
            navigation,
        )

    def test_account_webview_syncs_keychain_token_and_device_context(self):
        self.assertIn("AMCloudDeviceKeychainAccount", CLOUD)
        self.assertIn("AMCloudDeviceIdentifier", CLOUD)
        self.assertIn("AMCloudDeviceName", CLOUD)
        self.assertIn("window.AF_NATIVE_CONTEXT", CLOUD)
        self.assertIn("localStorage.setItem('af-token'", CLOUD)
        self.assertIn("AMCloudWriteToken(token)", CLOUD)
        self.assertIn("activateIOSSession", CLOUD)
        self.assertIn('forHTTPHeaderField:@"X-AM-Device-ID"', CLOUD)

        account_impl = CLOUD.split(
            "@implementation AMCloudAccountWebViewController", 1
        )[1].split("@implementation AMCloudWeakScriptMessageHandler", 1)[0]
        account = account_impl.split("- (void)viewDidLoad", 1)[1].split(
            "- (void)loadAccountWebsiteWithToken:", 1
        )[0]
        self.assertIn("pluginIOSSessionToken", account)
        self.assertIn("pluginIOSSessionActivationInFlight", account)
        self.assertIn(
            "[self loadAccountWebsiteWithToken:token activationError:nil]", account
        )

        device_identifier = CLOUD.split(
            "static NSString *AMCloudDeviceIdentifier", 1
        )[1].split("static NSString *AMCloudDeviceName", 1)[0]
        self.assertIn("AMCloudIsValidDeviceIdentifier", device_identifier)
        self.assertIn("status != errSecItemNotFound", device_identifier)
        self.assertIn("writeStatus == errSecSuccess", device_identifier)
        self.assertIn("errSecDuplicateItem", device_identifier)
        self.assertNotIn("SecItemDelete", device_identifier)

        webview = CLOUD.split("@implementation AMCloudAccountWebViewController", 1)[1]
        webview = webview.split("@implementation AMCloudWeakScriptMessageHandler", 1)[0]
        self.assertIn("AMCloudIsTrustedAccountURL", webview)
        self.assertIn("location.protocol!=='https:'", webview)
        self.assertIn("location.hostname!=='am.meowcr.cn'", webview)
        self.assertIn("message.frameInfo", webview)
        self.assertIn("frameInfo.isMainFrame", webview)
        self.assertIn("frameInfo.securityOrigin", webview)
        self.assertIn("WKNavigationActionPolicyCancel", webview)

    def test_account_refresh_only_targets_the_legacy_native_controller(self):
        self.assertNotIn("[weakSelf.accountController reloadCloudData]", CLOUD)
        refresh = CLOUD.split("- (void)reloadAccountControllerIfSupported", 1)[1]
        refresh = refresh.split("- (void)showAccountFrom", 1)[0]
        self.assertIn("respondsToSelector:@selector(reloadCloudData)", refresh)
        self.assertIn("(AMCloudAccountViewController *)account", refresh)

    def test_account_avatar_is_synced_to_home_and_web_account(self):
        self.assertIn('profile[@"avatarUrl"]', CLOUD)
        self.assertIn("loadAvatarURL", CLOUD)
        self.assertIn("circularAvatarImage", CLOUD)
        self.assertIn("UIImageRenderingModeAlwaysOriginal", CLOUD)
        self.assertIn("self.accountAvatarImage", CLOUD)
        self.assertIn("updateAccountEntryImage", CLOUD)
        self.assertIn("AMCloudAvatarCacheFilename", CLOUD)
        self.assertIn("AMCloudAvatarChangedNotification", CLOUD)
        self.assertIn("AMHomeUIShowAccountNotification", CLOUD)
        self.assertIn("handleHomeAccountNotification", CLOUD)
        self.assertIn('[body[@"type"] isEqualToString:@"profile"]', CLOUD)
        self.assertIn("[self.manager applyAccountProfile:profile]", CLOUD)
        self.assertIn("[self clearAccountAvatar]", CLOUD)
        install = CLOUD.split("- (void)installWithImportHandler:", 1)[1].split(
            "- (void)applicationDidBecomeActive:", 1
        )[0]
        self.assertIn("if (startupToken.length)", install)
        self.assertIn("[self loadCachedAccountAvatar]", install)
        self.assertIn("[self refreshAccountAvatar]", install)
        self.assertIn("[self clearAccountAvatar]", install)
        cached_avatar = CLOUD.split("- (void)loadCachedAccountAvatar", 1)[1].split(
            "- (UIImage *)circularAvatarImage", 1
        )[0]
        self.assertIn("UIImageRenderingModeAlwaysOriginal", cached_avatar)
        update_entry = CLOUD.split("- (void)updateAccountEntryImage", 1)[1].split(
            "- (void)pluginSyncTimerFired", 1
        )[0]
        self.assertIn("AMCloudAttachVisibleProjectsControllers();", update_entry)

    def test_home_ui_is_not_linked_or_installed_by_cloud(self):
        self.assertNotIn('#import "AMHomeUI.h"', CLOUD)
        install = CLOUD.split("void AMCloudSyncInstall(", 1)[1].split(
            "void AMCloudAuthorizeFeature", 1
        )[0]
        self.assertNotIn("AMHomeUIInstall();", install)
        self.assertNotIn('cloud.home_ui.linked_install', install)
        self.assertNotIn("AMCloudLoadHomeUI", CLOUD)
        self.assertNotIn("AMCloudScheduleHomeUILoad", CLOUD)
        self.assertNotIn("dlopen(", CLOUD)
        self.assertNotIn("dlsym(", CLOUD)

    def test_account_route_emits_immediately_flushable_diagnostic_stages(self):
        self.assertIn("emitCriticalEvent", DEBUG_HEADER)
        self.assertIn("- (void)emitCriticalEvent", DEBUG_SOURCE)
        critical = DEBUG_SOURCE.split("- (void)emitCriticalEvent", 1)[1].split(
            "- (void)appendEvent", 1
        )[0]
        self.assertIn("[self performSync:", critical)
        self.assertIn("[self flushEvents]", critical)
        header_contract = DEBUG_HEADER.split("- (void)emitCriticalEvent", 1)[0]
        self.assertIn("best-effort", header_contract)
        self.assertIn("任意线程", header_contract)
        self.assertIn("内存队列", header_contract)
        for event in (
            "cloud.account.tap",
            "cloud.account.route",
            "cloud.account.controller_create_begin",
            "cloud.account.controller_created",
            "cloud.account.present_begin",
            "cloud.account.present_completed",
            "cloud.account.view_load_enter",
            "cloud.account.view_load_super_returned",
            "cloud.account.view_load_configured",
            "cloud.account.reload_begin",
            "cloud.account.exception",
            "cloud.account.native_present_intercepted",
            "cloud.account.native_push_intercepted",
            "cloud.account.native_present_replacement_ready",
            "cloud.account.native_push_replacement_ready",
            "cloud.account.token_read_begin",
            "cloud.account.token_read_end",
            "cloud.account.view_did_appear",
        ):
            self.assertIn(f'@"{event}"', CLOUD)
        manager = CLOUD.split("@implementation AMCloudManager", 1)[1]
        account_route = manager.split("- (void)showAccountFrom:", 1)[1].split(
            "- (void)handleHomeAccountNotification", 1
        )[0]
        self.assertIn("} @catch (NSException *exception)", account_route)
        self.assertIn(
            'AMCloudDiagnostic(@"cloud.account.exception"', account_route
        )
        self.assertNotIn("showError:", account_route)

    def test_export_share_exposes_cloud_upload_activity(self):
        self.assertIn("AMCloudSyncUploadActivities", HEADER)
        self.assertIn("AMCloudSyncUploadActivities(fileURL", EXPORT)
        self.assertIn("applicationActivities:cloudActivities", EXPORT)
        self.assertIn('return @"备份到云端"', CLOUD)

    def test_native_cloud_export_saves_to_autfeng_hub_only_when_selected(self):
        self.assertIn("AMCloudSyncBeginUploadFile", HEADER)
        direct_upload = EXPORT.split(
            "static void amproj_beginDirectCloudUpload", 1
        )[1].split("static void amproj_presentDirectShare", 1)[0]
        self.assertIn("AMCloudSyncBeginUploadFile(fileURL", direct_upload)
        self.assertIn('amproj_finishDirectFlow(@"cloud_upload_ready")', direct_upload)

        export_action = EXPORT.split(
            "static void hooked_shareNCOnTapExport", 1
        )[1].split("static void hooked_navigationPush", 1)[0]
        self.assertIn("AMProjShareCloudUploadOption = 6", EXPORT)
        self.assertIn(
            "selectedExportOption == AMProjShareCloudUploadOption", export_action
        )
        self.assertIn("amproj_startCloudUpload(shareController, title)", export_action)
        self.assertIn("orig_shareNCOnTapExport", export_action)
        self.assertIn("(!isProjectPackage && !isCloudUpload)", export_action)
        self.assertIn("amproj_directAuthorizationPending", export_action)
        self.assertIn('reason\": @"new_export_tap"', export_action)

        authorization = EXPORT.split(
            "static void amproj_startDirectExportWithDestination", 1
        )[1].split("static void amproj_startDirectExport", 1)[0]
        self.assertIn("++amproj_directAuthorizationGeneration", authorization)
        self.assertIn(
            "authorizationGeneration != amproj_directAuthorizationGeneration",
            authorization,
        )
        self.assertIn(
            "selectedExportOption != AMProjShareCloudUploadOption", authorization
        )
        self.assertIn('direct.authorization_selection_changed', authorization)

        archive_ready = EXPORT.split(
            "static void amproj_writeDirectArchive", 1
        )[1].split("static void amproj_buildDirectPackage", 1)[0]
        self.assertIn("if (request.uploadToCloud)", archive_ready)
        self.assertIn("amproj_beginDirectCloudUpload(request, outputURL)", archive_ready)
        self.assertIn("amproj_presentDirectShare(request, outputURL)", archive_ready)

    def test_native_cloud_export_uses_autfeng_hub_copy(self):
        self.assertIn('@"备份到云端"', EXPORT)
        self.assertIn('@"备份到猫鹤云，随时找回"', EXPORT)
        self.assertIn('@"备份到云端"', CLOUD)
        self.assertNotIn('@"上传到云项目"', EXPORT)
        self.assertNotIn('@"上传到云项目"', CLOUD)
        self.assertNotIn('@"保存到 AutFeng Hub"', EXPORT)
        self.assertNotIn('@"保存到 AutFeng Hub"', CLOUD)
        self.assertIn('@"新建云工程"', CLOUD)
        self.assertIn("chooseUploadTarget", CLOUD)

    def test_cloud_project_upload_can_retry_the_generated_package(self):
        upload = CLOUD.rsplit("- (void)uploadFile:(NSURL *)fileURL", 1)[1].split(
            "- (void)showActionsForProject", 1
        )[0]
        self.assertIn('@"云工程上传失败"', upload)
        self.assertIn('actionWithTitle:@"重试"', upload)
        self.assertIn("[weakSelf uploadFile:fileURL title:title", upload)
        self.assertIn("error.code == 401", upload)
        self.assertIn("showAuthenticationFrom:retryPresenter", upload)
        self.assertIn('AMCloudAuthorizeFeature(@"export", retryPresenter', upload)
        self.assertIn("if (!allowed) return", upload)

    def test_cloud_export_revalidates_its_visible_presenter(self):
        top_controller = CLOUD.split(
            "static UIViewController *AMCloudTopController", 1
        )[1].split("static NSDictionary *AMCloudEnvelope", 1)[0]
        self.assertIn("!controller.viewIfLoaded.window", top_controller)
        self.assertIn("NSMutableSet<NSValue *> *visited", top_controller)
        self.assertIn("!next || !next.viewIfLoaded.window", top_controller)
        self.assertNotIn("return AMCloudTopController", top_controller)

        cloud_ready = EXPORT.split(
            "static UIViewController *amproj_visibleCloudUploadPresenter", 1
        )[1].split("static void amproj_presentDirectShare", 1)[0]
        self.assertIn("amproj_topViewController(preferred)", cloud_ready)
        self.assertIn("amproj_keyWindow().rootViewController", cloud_ready)
        self.assertLess(
            cloud_ready.index("amproj_visibleCloudUploadPresenter(request.presenter)"),
            cloud_ready.index("amproj_directRequest = nil"),
        )

        authorization = EXPORT.split(
            "static void amproj_startDirectExportWithDestination", 1
        )[1].split("static void amproj_startDirectExport", 1)[0]
        self.assertIn("if (!activePresenter.viewIfLoaded.window)", authorization)
        self.assertIn("amproj_safeDirectPresenter(presenter)", authorization)
        self.assertIn("direct.authorization_presenter_detached", authorization)

    def test_import_and_export_require_server_authorization(self):
        self.assertIn("AMCloudAuthorizeFeature", HEADER)
        self.assertIn('AMCloudAuthorizeFeature(@"export"', EXPORT)
        self.assertIn('AMCloudAuthorizeFeature(@"import"', EXPORT)
        self.assertIn("amproj_importAuthorizationPending", EXPORT)
        self.assertIn('body:@{ @"feature": feature ?: @"" }', CLOUD)

        export_boundary = EXPORT.split(
            "static void amproj_startDirectExport", 1
        )[1].split("static void amproj_finishDirectFailure", 1)[0]
        self.assertIn('AMCloudAuthorizeFeature(@"export"', export_boundary)
        self.assertIn("amproj_startAuthorizedDirectExport", export_boundary)
        retry = EXPORT.split('actionWithTitle:@"重试"', 1)[1].split(
            "actionWithTitle", 1
        )[0]
        self.assertIn("amproj_startDirectExport", retry)
        self.assertNotIn("amproj_startAuthorizedDirectExport", retry)

        import_dispatch = EXPORT.rsplit(
            "static void amproj_tryDispatchPendingImport(NSUInteger generation) {", 1
        )[1].split("static void amproj_queuePreparedImport", 1)[0]
        authorize_at = import_dispatch.index('AMCloudAuthorizeFeature(@"import"')
        starter_at = import_dispatch.index("AMProjNativePackageImportStarter starter")
        self.assertGreater(authorize_at, starter_at)
        authorization_callback = import_dispatch[authorize_at:]
        self.assertIn("BOOL stillReady", authorization_callback)
        self.assertIn("startAuthorized();", authorization_callback)
        self.assertNotIn("amproj_importAuthorizedGeneration", EXPORT)

    def test_account_summary_renders_ios_membership_term(self):
        self.assertIn('self.account[@"iosAccess"]', CLOUD)
        self.assertIn('membershipPermanent', CLOUD)
        self.assertIn('iOS 月卡', CLOUD)
        self.assertIn('iOS 永久会员', CLOUD)


if __name__ == "__main__":
    unittest.main()

class TokenCacheSourceTests(unittest.TestCase):
    """真机 309 看门狗崩溃栈顶是 SecItemAdd：重签后每次读 token 都做
    自愈回写，场景切换 10s 预算被 securityd 同步调用烧光。读路径必须
    缓存命中、自愈回写进程内最多一次且异步、Keychain 写失败即降级。"""

    def test_token_reads_are_cached_and_heal_is_throttled(self):
        cloud = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
        region = cloud[cloud.index("static NSString *AMCloudCachedToken = nil;"):]
        region = region[:region.index("static OSStatus AMCloudDeleteTokenUnlocked")]
        self.assertIn("if (AMCloudTokenCacheLoaded) return AMCloudCachedToken;", region)
        self.assertIn("AMCloudMirrorHealScheduled", region)
        self.assertIn("dispatch_async(dispatch_get_global_queue", region)
        self.assertIn("AMCloudKeychainWriteAvailable = NO;", region)
        self.assertIn("cloud.token.restored_from_mirror", region)

    def test_write_degrades_to_mirror_only(self):
        cloud = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
        write = cloud[cloud.index("static BOOL AMCloudWriteTokenUnlocked(NSString *token) {"):]
        write = write[:write.index("static OSStatus AMCloudDeleteTokenUnlocked")]
        self.assertIn("if (AMCloudKeychainWriteAvailable) {", write)
        self.assertIn("AMCloudWriteTokenMirror(token);", write)
        self.assertIn("AMCloudCachedToken = token;", write)

class AuthzHeartbeatSourceTests(unittest.TestCase):
    """授权心跳 = 杀伤开关（防二卖）：24h 内离线照常，过期/被拒即锁特效与
    导入导出；未登录天然锁死。任何"缓存永久放行"的改动都会破坏该契约。"""

    def test_authorize_uses_heartbeat_window_and_lapses_on_deny(self):
        cloud = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
        feature = cloud[cloud.index("void AMCloudAuthorizeFeature("):]
        feature = feature[:feature.index("UIViewController *AMCloudSyncReplacementForNativeAccountPresentation(")]
        self.assertIn("AMCloudAuthzHeartbeatFresh()", feature)
        self.assertIn("AMCloudAuthzHeartbeatRefresh();", feature)
        self.assertIn("AMCloudLapsePluginAuthorization();", feature)
        self.assertIn("AMCloudRestorePluginAuthorization();", feature)
        self.assertIn("24.0 * 60.0 * 60.0", cloud)

    def test_heartbeat_enforcement_gates_plugin_restore(self):
        cloud = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
        self.assertIn("AMCloudEnforceAuthzHeartbeat(NO);", cloud)
        self.assertIn("AMCloudEnforceAuthzHeartbeat(YES);", cloud)
        # 锁 = 授权代数归零（可恢复），不销毁已装特效状态
        lapse = cloud[cloud.index("static void AMCloudLapsePluginAuthorization(void) {"):]
        lapse = lapse[:lapse.index("static void AMCloudRestorePluginAuthorization")]
        self.assertIn("AMCloudPluginsSetAuthorizationGeneration(0);", lapse)

    def test_quiet_reauth_lapses_only_on_explicit_deny(self):
        cloud = (ROOT / "AMProjExport" / "AMCloudSync.m").read_text(encoding="utf-8")
        quiet = cloud[cloud.index("static void AMCloudQuietReauthAttempt(void) {"):]
        quiet = quiet[:quiet.index("void AMCloudSyncInstallPluginHooksEarly(void) {")]
        self.assertIn("NSURLErrorDomain", quiet)
        self.assertIn("AMCloudLapsePluginAuthorization();", quiet)
        self.assertIn("AMCloudAuthzHeartbeatRefresh();", quiet)


class CloudGateAndBannerV3Tests(unittest.TestCase):
    """r78：登录墙呈现层拦截（文案改从 AM bundle 表取）+ 云储存白卡只在云端页显示。"""

    def test_cloud_gate_texts_come_from_homepage_bundle_table(self):
        # r77 根因：NSLocalizedString 只查主表，而 key 在 Homepage bundle 的
        # Localizable_cloud 表里 → 匹配永远失败、登录墙照弹。r78 直接读该 bundle。
        self.assertIn("AlightMotion_Homepage.bundle", EXPORT)
        self.assertIn('table:@"Localizable_cloud"', EXPORT)
        self.assertIn("sign_in_cloud_alert_title", EXPORT)
        self.assertIn("sign_in_cloud_alert_body", EXPORT)
        # 硬编码兜底不能少（表结构变化时仍认得这面墙）
        self.assertIn('@"您必须登录到您的Alight Motion账户，才能将项目上传到云端。"', EXPORT)

    def test_cloud_login_wall_never_presents(self):
        # 呈现层拦截先行：alert 压根不上屏，直接改走自有云备份。
        self.assertIn("AMProjIsCloudGateAlert((UIAlertController *)controller)", EXPORT)
        self.assertIn("AMProjStartSelfCloudUpload();", EXPORT)
        # addAction 剥按钮与事后接管共用同一判定
        self.assertIn("AMProjIsCloudGateAlert((UIAlertController *)self)", EXPORT)
        self.assertIn("AMProjIsCloudGateAlert(onScreen)", EXPORT)

    def test_banner_renders_p4_storage_card(self):
        # r82：原生浮层横幅撤销，云端子页换成自有 backup.html 盖层
        # （云储存+我的工程列表融合在页面里，传了必看到）。
        self.assertNotIn('titleLabel.text = @"云储存";', CLOUD)
        self.assertIn("AMCloudOfficialCloudContentOnScreen", CLOUD)
        # r115：云 tab 的内容从网页换成了原生云空间列表
        self.assertIn("AMCloudLibraryView", CLOUD)
        self.assertIn("loadProjects", CLOUD)
        self.assertIn("cloud tab embedded host=", CLOUD)

    def test_banner_shows_only_on_cloud_subtab(self):
        # 分段控件监听：AMSegmentedControl setSelectedIndex: 纯观察 hook。
        self.assertIn("AMCloudInstallSegmentObserverHooks(void)", CLOUD)
        self.assertIn('NSSelectorFromString(@"setSelectedIndex:")', CLOUD)
        self.assertIn('containsString:@"AMSegmentedControl"', CLOUD)
        self.assertIn("cloudSegmentSelectionDidChange", CLOUD)
        # 云端档位识别用 AM 自家 cloud_subtab_title 文案；读不到分段信息则降级常显
        self.assertIn('@"cloud_subtab_title"', CLOUD)
        # 未确认真实子标签选中态时，不能因为文案或临时埋点直接显示。
        self.assertIn("NSInteger state = AMCloudDetectCloudPillSelected(header, &tabFrame, &pillFrame);", CLOUD)
        self.assertIn("if (!header || !AMCloudTabAllowsDisplay((int)state", CLOUD)

    def test_segment_observer_keeps_original_implementation(self):
        # 只观察不改行为：原 IMP 必须被保留并在 hook 里原样调用。
        self.assertIn("AMCloudOriginalSegmentSetSelectedIndex(object_getClass(self))", CLOUD)
        self.assertIn("((void (*)(id, SEL, NSInteger))original)(self, _cmd, index);", CLOUD)


class ExportFlowR79Tests(unittest.TestCase):
    """r79：插件目录磁盘对账（状态失效不再整包重下）+ 导出卡死看门狗 +
    云端选择弹窗稳妥呈现 + 登录墙宿主优先接管。"""

    def test_plugin_sync_reuses_installed_items_from_disk(self):
        # 状态失效（授权代数/协议版本/底包指纹变化）时 items/ 目录仍在：
        # 同步对账必须回退到磁盘 item.json，全部命中就零下载重建目录。
        self.assertIn("AMCloudPluginsInstalledItemMetadataFromDisk", CLOUD)
        self.assertIn("AMCloudPluginsInstalledItemMetadataFromDisk", (
            (ROOT / "AMProjExport" / "AMCloudPlugins.h").read_text(encoding="utf-8")))
        plugins_m = (ROOT / "AMProjExport" / "AMCloudPlugins.m").read_text(encoding="utf-8")
        self.assertIn("AMCloudPluginsInstalledItemMetadataFromDisk(", plugins_m)
        # 回退只在状态缺失时发生，且以 versionID 定位
        self.assertIn("if (!local && pluginID.length && versionID.length)", CLOUD)

    def test_direct_export_has_stuck_flow_watchdog(self):
        # r78 现象：一次流程卡住后 amproj_directRequest 常驻，之后所有导出
        # 在入口静默 no-op。看门狗在 10 分钟无阶段推进时失败收尾复位。
        self.assertIn("amproj_directRequestProgressAt", EXPORT)
        self.assertIn(
            "amproj_setPersistentStage(NSString *stage) {\n"
            "    amproj_directRequestProgressAt", EXPORT)
        self.assertIn("600 * NSEC_PER_SEC", EXPORT)
        self.assertIn("导出流程超时卡住，已自动复位，请重试", EXPORT)

    def test_cloud_choice_presentation_waits_for_settled_top(self):
        # r82：弹窗合回上传入口（完整/仅工程都在"上传到云端"里选），
        # web 按钮可带 media 预选跳过弹窗；呈现失败出可见中止提示。
        self.assertIn("云端备份方式", EXPORT)
        self.assertIn("完整备份（含素材）", EXPORT)
        self.assertIn("仅工程（不含素材，更省空间）", EXPORT)
        self.assertIn("amproj_cloudForcedMedia", EXPORT)
        self.assertIn("direct.cloud_choice_present_exception", EXPORT)

    def test_login_wall_takeover_prefers_gate_host(self):
        # 呈现层接管改走墙的呈现者（导出面板宿主），保证 shareVC/选项识别
        # 发生在正确上下文；宿主不可用回退全局 top。
        self.assertIn("AMProjStartSelfCloudUploadFromPresenter(gateHost)", EXPORT)
        self.assertIn("BOOL AMProjStartSelfCloudUploadFromPresenter(", EXPORT)
        self.assertIn(
            "if (!AMProjStartSelfCloudUploadFromPresenter(gateHost))", EXPORT)

    def test_banner_visibility_logs_runtime_state(self):
        # r78 降级路径（控件没找到/索引读不到）必须留有运行时证据。
        self.assertIn("cloud tab embedded host=%@ header=%@ frame=%@", CLOUD)
        self.assertIn("segment observer install matched=%d", CLOUD)


class ExportDeadTapR80Tests(unittest.TestCase):
    """r80：云端/项目包导出点了没反应的根因修复。

    根因一：amproj_readShareExportOption 写死 CFBundleVersion==862，865 上
    恒为 NO，云端流程在选项校验处 fail-closed 静默死亡。
    根因二：r78 的登录墙判定过宽（标题"需要登录"+正文含 AlightMotion 即命中），
    把项目包导出的登录墙误吞进云端流程再死在同一条校验上。
    """

    def test_cloud_gate_requires_cloud_specific_body(self):
        # 标题撞名时正文必须指向"上传到云端"，项目包墙不再被误吞。
        self.assertIn("cloudShaped", EXPORT)
        self.assertIn('[message containsString:@"上传到云端"]', EXPORT)
        self.assertIn("return cloudShaped;", EXPORT)
        # 品牌词卫兵不再单独放行
        self.assertNotIn(
            'return [message containsString:@"AlightMotion"] &&', EXPORT)

    def test_explicit_intent_skips_legacy_option_check(self):
        # 显式意图（登录墙/上传页拦截）跳过 862 专用校验；校验失败也不再静默。
        self.assertIn("amproj_cloudIntentExplicit", EXPORT)
        self.assertIn("amproj_cloudIntentExplicit = YES;", EXPORT)
        self.assertIn("BOOL intentExplicit = amproj_cloudIntentExplicit;", EXPORT)
        self.assertIn("if (!intentExplicit) {", EXPORT)
        self.assertIn("未能确认导出选项，请在导出面板重新选择后再试", EXPORT)

    def test_stale_request_self_heals_at_entries(self):
        # 残留卡死请求不再吞掉后续点击（60 秒无阶段推进自愈）。
        self.assertIn("amproj_shouldResetStaleDirectRequest", EXPORT)
        self.assertIn("now - amproj_directRequestProgressAt > 60", EXPORT)
        self.assertIn('@"stage": @"destination_entry"', EXPORT)
        self.assertIn('@"stage": @"authorized_export_entry"', EXPORT)
        self.assertIn('@"stage": @"gate_intercept"', EXPORT)
        self.assertIn("上一次导出还在进行中，请稍候再试", EXPORT)

    def test_no_silent_abort_without_visible_feedback(self):
        # "跟没按一样"从根上消灭：中止必须弹可见提示。
        self.assertIn("amproj_presentExportAbortAlert", EXPORT)
        self.assertIn("导出未启动", EXPORT)
        self.assertIn("原页面已关闭，请回到项目页再试一次", EXPORT)
        self.assertIn("上一次导出还在进行中，请稍候再试", EXPORT)

    def test_package_gate_has_shape_fallback(self):
        # 项目包登录墙兜底匹配（本地化表读不到时按正文形态识别）。
        self.assertIn("packageShaped", EXPORT)
        self.assertIn('[normalizedMessage containsString:@"共享项目包"]', EXPORT)

    def test_banner_discovers_segment_by_capability_and_watches(self):
        # 横幅：能力探测找分段控件 + 0.8 秒低频复查兜底 + AFC 面包屑。
        self.assertIn("AMCloudViewLooksLikeSegmentControl", CLOUD)
        self.assertIn('NSSelectorFromString(@"setSelectedIndex:")', CLOUD)
        self.assertIn("cloudBannerVisibilityTickLoop", CLOUD)
        self.assertNotIn("AMCloudBannerTickRunning", CLOUD)
        self.assertIn("generation != self.cloudSelectionGeneration", CLOUD)


class NativeXMLScanR81Tests(unittest.TestCase):
    """r81：'无法生成 .amproj / Unable to locate saved project XML' 根因修复 +
    云端=不含素材、项目包=含素材完整版的语义固化。"""

    def test_probe_cache_collects_before_eligibility_filter(self):
        # 兜底池必须先收全部有效场景 XML：标题为空+工程不新时命中过滤
        # 会全军覆没，兜底靠它拿"最新工程"（r80 死因）。
        self.assertIn("兜底池必须先收全部有效场景 XML", EXPORT)
        loop = EXPORT.split("static NSDictionary* amproj_selectNativeXML", 1)[1]
        loop = loop.split("static NSString* amproj_safeFilename", 1)[0]
        add_idx = loop.index("[probed addObject:")
        filter_idx = loop.index("if (!titleMatches && !modifiedForSave) continue;")
        self.assertLess(add_idx, filter_idx)

    def test_scan_skips_plugin_catalog_directories(self):
        self.assertIn("[URL.lastPathComponent isEqualToString:@\"AMCloudPlugins\"]", EXPORT)
        self.assertIn("skipDescendants", EXPORT)

    def test_ambiguous_candidates_fall_back_instead_of_failing(self):
        # 同分同秒双候选不再一票否决，降级交给兜底按最近修改裁决。
        self.assertIn("direct.native_xml_ambiguous", EXPORT)
        self.assertNotIn("return ambiguous ? nil : best;", EXPORT)

    def test_cloud_entries_capture_project_title(self):
        # 严格匹配靠标题；两个自云入口都补了标题捕获。
        self.assertEqual(EXPORT.count("amproj_startCloudUpload(presenter, amproj_currentProjectTitle(presenter));"), 2)

    def test_cloud_upload_is_project_only_and_package_is_full(self):
        # r82：上传入口不拆开——完整/仅工程在"云端备份方式"弹窗里选；
        # web 按钮 (?media=full|project) 预选直进打包上传。
        self.assertIn("AMProjStartSelfCloudUploadWithMedia", EXPORT)
        self.assertIn("amproj_cloudForcedMedia = includeMedia ? 1 : 0;", EXPORT)
        self.assertIn('@"include_media": @(includeMedia)', EXPORT)
        self.assertIn('if ([media isEqualToString:@"full"] || [media isEqualToString:@"project"])', CLOUD)

    def test_banner_searches_the_projects_page_only(self):
        # r82：云端 tab 用自有 backup.html 盖层接管官方空列表，
        # 检测信号=官方云内容在屏（空态文案/云列表视图）。
        # r144：扫描根从"整个窗口"收窄到工程页自己——窗口里还盖着编辑器，
        # 以前每 0.8 秒把编辑器整棵树也走一遍，就是工作台卡顿的来源。
        self.assertIn("AMCloudOfficialCloudContentOnScreen", CLOUD)
        self.assertIn('@"没有项目"', CLOUD)
        self.assertIn("AMCloudProjectContainerEligible(header)", CLOUD)
        self.assertIn("constraintEqualToAnchor:header.topAnchor constant:CGRectGetMaxY(row) + 8", CLOUD)
        self.assertNotIn("[window addSubview:overlayView]", CLOUD)
        self.assertIn("AMCloudSegmentTitles", CLOUD)


class ProjectPickerR83Tests(unittest.TestCase):
    """r83：备份前选工程（点了云按钮要能选备份哪一个）+ 官方云内容窗口级
    检测（r82 盖层从不显示的根因：官方云内容不在工程控制器子树）。"""

    def test_backup_asks_which_project_first(self):
        self.assertIn("amproj_pickProjectFromScan", EXPORT)
        self.assertIn("备份哪个工程？", EXPORT)
        self.assertIn("amproj_normalizedProjectTitle", EXPORT)
        # 选择结果回调里才弹"云端备份方式"（先工程后方式）
        self.assertIn("void (^afterProjectPicked)(NSString *, BOOL)", EXPORT)
        self.assertIn("amproj_pickProjectFromScan(activePresenter, afterProjectPicked);", EXPORT)

    def test_detection_is_tightened_and_window_wide(self):
        self.assertIn("没有项目", CLOUD)
        # 导出面板"上传到云端 PRO"行不再误判：必须同时含"没有项目"
        rule = CLOUD.split("AMCloudCloudEmptyStateText(NSString *text)", 1)[1]
        rule = rule.split("static BOOL AMCloudOfficialCloudContentOnScreen", 1)[0]
        self.assertIn('containsString:@"没有项目"', rule)
        self.assertIn("hasProject && hasCloud", rule)
        # 无障碍与 KVC text 通道（SwiftUI 画布无 UILabel 的兜底）
        self.assertIn("view.accessibilityLabel", CLOUD)
        self.assertIn('valueForKey:@"text"', CLOUD)

    def test_picker_cancellation_does_not_start_upload(self):
        self.assertIn("if (cancelled) return;", EXPORT)
        self.assertIn("direct.project_pick_present_exception", EXPORT)


class ThumbPickerR84Tests(unittest.TestCase):
    """r84：导出面板路径直传（不再弹项目选择）、通用备份入口的选择器带缩略图、
    云端子标签旁证信号（cloudSubtabOpened 观察）。"""

    def test_export_flow_skips_project_picker(self):
        # 登录墙拦截（导出面板）工程已知：置跳过标志直进方式弹窗。
        self.assertIn("amproj_cloudSkipProjectPicker", EXPORT)
        self.assertIn("amproj_cloudSkipProjectPicker = YES;", EXPORT)
        self.assertIn("afterProjectPicked(nil, NO);", EXPORT)

    def test_picker_has_thumbnails(self):
        self.assertIn("AMProjProjectPickViewController", EXPORT)
        self.assertIn("amproj_projectThumbnailPath", EXPORT)
        self.assertIn('@"备份哪个工程？"', EXPORT)

    def test_cloud_subtab_signal_observer(self):
        self.assertIn("AMCloudInstallSubtabObserverHooks", CLOUD)
        self.assertIn('NSSelectorFromString(@"cloudSubtabOpened")', CLOUD)
        self.assertNotIn("AMCloudSubtabSignalAt", CLOUD)
        self.assertIn("[[AMCloudManager shared] cloudSegmentSelectionDidChange];", CLOUD)


class SwiftClassSafetyR86Tests(unittest.TestCase):
    """r86：闪退修复——对纯 Swift 根类发 isSubclassOfClass: 会 unrecognized
    selector（EXC_BREAKPOINT）；类过滤只准用 C API。"""

    def test_class_filters_never_message_class_objects(self):
        self.assertIn("AMCloudClassIsNSObjectDerived", CLOUD)
        self.assertIn("class_getSuperclass", CLOUD)
        self.assertNotIn("isSubclassOfClass:NSObject.class", CLOUD)


class StablePluginKeyR87Tests(unittest.TestCase):
    """r87：插件循环下载根因修复——目录状态原绑 SHA256(会话token)，token
    随登录/心跳轮换，每次轮换都清空已装目录触发全量重下（老版本用户
    单 IP 下载数万次的循环）。状态改绑设备派生的稳定密钥。"""

    def test_plugin_key_is_device_derived_not_token_derived(self):
        self.assertIn("AMCloudStablePluginAuthorizationKey", CLOUD)
        self.assertIn('@"amproj-plugin-v1:%@"', CLOUD)
        self.assertIn(
            "if (authorizationKey) *authorizationKey = AMCloudStablePluginAuthorizationKey();",
            CLOUD)

    def test_empty_manifest_never_wipes_installed_catalog(self):
        self.assertIn("cloud.plugins.empty_manifest_kept_installed", CLOUD)
        guard = CLOUD.split("if (plugins.count == 0 && preInstalled.count > 0)", 1)[1]
        keep = guard.split("return;", 1)[0]
        self.assertIn("finishPluginSyncAllowingPending:YES", keep)
        self.assertNotIn("AMCloudPluginsRemoveAllIf", keep)


class A11yDetectionR88Tests(unittest.TestCase):
    """r88 曾把云端 tab 检测押在无障碍树上；真机日志显示这条通道从未返回过 1，
    而它在每秒一次的定时器里遍历 SwiftUI 的 a11y 数组，正是 r137 之前
    多份 .ips 的 SIGSEGV 栈顶（工单 17 / 18）。r137 整条删除，只留下
    文案 / 分段控件 / 埋点三条通道；点击路径的数组读取补了类型防护。"""

    def test_a11y_helpers_exist(self):
        self.assertIn("AMCloudAccessibilityLabelOf", CLOUD)
        self.assertIn("AMCloudAccessibilitySelected", CLOUD)

    def test_selected_pill_channel_is_removed(self):
        self.assertNotIn("AMCloudScanAccessibilityForSelectedTab", CLOUD)

    def test_timer_path_no_longer_enumerates_a11y_arrays(self):
        self.assertNotIn("AMCloudCloudEmptyStateText(label)", CLOUD)
        # 点击路径仍会读，但必须先确认拿到的是数组。
        self.assertIn("isKindOfClass:NSArray.class", CLOUD)

    def test_other_channels_still_present(self):
        self.assertNotIn("signalRecent ||", CLOUD)
        self.assertIn("AMCloudSelectedPillGeometryRGBA", CLOUD)


class RuntimeReactivationR89Tests(unittest.TestCase):
    """r89：无下载死锁自愈——磁盘 items 全在、state.json 与清单一致但运行时
    激活态丢失（权限闪断/底包指纹变化后 ActivatePersistedCatalog 失败）时，
    catalog_up_to_date 分支以前直接 return：零下载、零激活，效果永远显示
    "?"（服务器日志实锤：manifest 200 后 0 个 item 下载）。"""

    def test_up_to_date_branch_checks_runtime_activation(self):
        self.assertIn("cloud.plugins.runtime_reactivation_needed", CLOUD)
        block = CLOUD.split("cloud.plugins.catalog_up_to_date", 2)[2]
        block = block.split("finishPluginSyncAllowingPending:YES];", 1)[0]
        self.assertIn("AMCloudPluginsCurrentState()", block)
        self.assertIn("activatePersistedCatalogAfterSync", block)

    def test_reactivation_helper_restores_then_falls_back_to_rebuild(self):
        self.assertIn("activatePersistedCatalogAfterSync:", CLOUD)
        helper = CLOUD[CLOUD.rindex(
            "- (void)activatePersistedCatalogAfterSync:"):]
        helper = helper.split("- (void)syncPluginCatalog:", 1)[0]
        self.assertIn("AMCloudPluginsRestoreInstalledReleaseForAuthorization", helper)
        self.assertIn("cloud.plugins.runtime_reactivated", helper)
        self.assertIn("cloud.plugins.runtime_reactivation_failed", helper)
        # r92：这条自愈路径只准作废 catalog/state，不许连 items/ 一起删。
        # 覆盖更新换了 IPA 底包指纹后必然走到这里，删 items 的结果就是
        # 223 个已下载插件包全部重下（用户完全无感知）。
        self.assertIn("AMCloudPluginsInvalidateCatalogPreservingItemsIf", helper)
        self.assertNotIn("AMCloudPluginsRemoveAllIf", helper)

    def test_quiet_reauth_throttle_shrunk(self):
        self.assertIn("now - lastAttempt < 90.0", CLOUD)

    def test_plugin_sync_events_have_file_breadcrumb(self):
        self.assertIn("AMProjExport.pluginlog", CLOUD)
        self.assertIn("cloud.plugins.runtime_reactivation_failed", CLOUD)
        self.assertIn("cloud.plugins.catalog_activation_failed", CLOUD)
    def test_breadcrumb_timestamp_is_boxed_number(self):
        """r89b：%@ 遇到裸 double 会把位模式当对象指针调 respondsToSelector，
        直接 EXC_BAD_ACCESS（r89 交付闪退根因，.ips 栈顶实锤）。时间戳必须
        装箱为 NSNumber。"""
        self.assertIn("@([NSDate date].timeIntervalSince1970), name", CLOUD)
        # 旧的裸 double 传参不允许再出现
        self.assertNotIn(
            "[NSDate date].timeIntervalSince1970, name];", CLOUD)



class AntiExtractionR90Tests(unittest.TestCase):
    """r90：防本地提取——已装插件内容以 AES-256-GCM 落盘，密钥本机随机
    （Keychain ThisDeviceOnly + Library 镜像），不随备份/容器拷贝流转；
    运行时 Bundle Hook 返回解密后的 Caches 临时副本，退后台/授权失效即清；
    存量明文在激活后后台原子加密，迁移零下载。"""

    def test_content_encryption_gcm_exists(self):
        self.assertIn("CCCryptorGCMOneshotEncrypt", PLUGINS)
        self.assertIn("CCCryptorGCMOneshotDecrypt", PLUGINS)
        self.assertIn('"AMPE1"', PLUGINS)

    def test_key_is_device_only_and_mirrored(self):
        self.assertIn(
            "kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly", PLUGINS)
        self.assertIn("amplug-content-key", PLUGINS)
        self.assertIn("NSFilePosixPermissions: @0600", PLUGINS)

    def test_backup_exclusion_applied(self):
        self.assertIn("NSURLIsExcludedFromBackupKey", PLUGINS)
        self.assertIn("AMCloudPluginsExcludeFromBackup(AMCloudPluginsRootURL())", PLUGINS)

    def test_metadata_files_stay_plaintext(self):
        self.assertIn('@"item.json", @"state.json", AMCloudPluginsRevocationName', PLUGINS)

    def test_hooks_serve_decrypted_copies(self):
        for hook in ["AMCloudPluginsMergeServingResourceURLs(bundled, cloud)",
                     "AMCloudPluginsServingURLForCloudURL(cloud) ?: bundled"]:
            self.assertIn(hook, PLUGINS)
        self.assertIn("AMCloudPluginsServe", PLUGINS)

    def test_serving_cache_wiped_on_background_and_lapse(self):
        self.assertIn(
            "UIApplicationDidEnterBackgroundNotification", PLUGINS)
        self.assertIn("if (!state) AMCloudPluginsWipeServingCache();", PLUGINS)

    def test_internal_reads_are_decrypt_aware(self):
        self.assertIn("return AMCloudPluginsReadContentData(URL);", PLUGINS)
        self.assertIn("static NSData *AMCloudPluginsReadContentData(NSURL *URL);", PLUGINS)
        self.assertIn("NSData *existing = AMCloudPluginsReadContentData(destination);", PLUGINS)

    def test_encryption_scheduled_after_activation_and_install(self):
        self.assertEqual(PLUGINS.count("AMCloudPluginsScheduleContentEncryption()"), 3)

    def test_encryption_pass_runs_on_mutation_queue(self):
        block = PLUGINS.split(
            "static void AMCloudPluginsScheduleContentEncryption(void) {", 1)[1]
        block = block.split("}", 1)[0]
        self.assertIn("AMCloudPluginsPerformMutation", block)

    def test_serving_uses_deterministic_temp_names(self):
        block = PLUGINS.split(
            "static NSURL *AMCloudPluginsServingURLForCloudURL(NSURL *cloudURL) {", 1)[1]
        block = block.split("static void AMCloudPluginsWipeServingCache", 1)[0]
        self.assertIn("CC_SHA256(pathData.bytes", block)
        writer = PLUGINS.split("static BOOL AMCloudPluginsWriteServingFile(", 1)[1]
        writer = writer.split("\n}\n", 1)[0]
        self.assertIn("NSURLIsRegularFileKey", writer)

    def test_token_mirror_excluded_from_backup(self):
        self.assertIn("NSURLIsExcludedFromBackupKey", CLOUD)
