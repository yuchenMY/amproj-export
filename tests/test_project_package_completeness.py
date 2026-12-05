"""项目包完整性（r140）。

用户反馈：iOS 导出的 .amproj 拿到安卓二开版上，**部分叠层消失**。
复盘导出链路（native XML → 收集素材 → 改写引用 → 打 zip）后发现三个
可能"悄悄少件"的口子：

1. 素材引用以前只认固定属性名（uri/source/src/fillImage/fillVideo/font/file），
   挂在别的属性上的素材不会被打包；
2. 文本节点（`<font>xxx.ttf</font>` 这类）完全没看；
3. 引用改写按 XML 出现顺序做，若 A 是 B 的子串，先换短的会把长的改坏。

r140 的纪律：
  * 按"值像不像素材"判断，不再依赖属性名，并扫描文本节点；
  * 改长串优先；
  * 必须解析的引用（am-internal:/amproj:/file:/绝对路径/phasset-）解析失败就失败；
    只是"看起来像"的引用解析失败则跳过并记日志；
  * 改写完再扫一遍，还有 `am-internal:///` 或 `file:///` 就说明必然缺件，
    直接报错，不交付缺图的包。
"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "AMProjExport" / "AMProjExport.m").read_text(encoding="utf-8")


class ProjectPackageCompletenessTests(unittest.TestCase):
    @property
    def collect_block(self) -> str:
        start = SOURCE.index(
            "static NSDictionary* amproj_collectResourcesAndRewriteXML")
        return SOURCE[start:start + 9000]

    def test_attribute_name_whitelist_is_gone(self):
        probe = SOURCE.split("@implementation AMProjXMLProbe", 1)[1]
        probe = probe.split("@end", 1)[0]
        self.assertNotIn("containsObject:key", probe)
        self.assertIn("amproj_valueLooksLikeResource", probe)

    def test_text_nodes_are_scanned(self):
        self.assertIn("- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string", SOURCE)
        probe = SOURCE.split("@implementation AMProjXMLProbe", 1)[1]
        probe = probe.split("@end", 1)[0]
        self.assertIn("pendingCharacters", probe)

    def test_rewrite_is_longest_first(self):
        block = self.collect_block
        self.assertIn("sortedArrayUsingComparator", block)
        self.assertIn("left.length > right.length", block)

    def test_required_vs_optional_references(self):
        block = self.collect_block
        self.assertIn("amproj_referenceIsRequired(reference)", block)
        self.assertIn("skippedOptional", block)
        self.assertIn("direct.archive_skipped_soft_references", block)

    def test_unresolved_references_fail_the_export(self):
        block = self.collect_block
        self.assertIn("amproj_probeXML", block)
        self.assertIn("direct.archive_unresolved_references", block)
        self.assertIn("amproj_directError(24", block)

    def test_export_writes_cross_platform_amproj_package(self):
        # 跨端通用 .amproj 规范（Android AM / 原版 iOS AM / 旧版猫鹤 AM）：
        # 1. XML 内所有素材引用统一改写为 amproj:<UPPERCASE_SHA1>.<lowercase_ext>；
        # 2. 不再向导出包写入私有 am-internal:///；
        # 3. 补齐根 <scene type="project"> 和全部 <media sig="<UPPERCASE_SHA1>">。
        block = self.collect_block
        self.assertIn('@"amproj:" stringByAppendingString:archiveName', block)
        self.assertNotIn('@"am-internal:///" stringByAppendingString:archiveName', block)
        self.assertIn("amproj_normalizeExportedPackageXML", block)
        self.assertIn("foldedResourceNames", block)
        norm_start = SOURCE.index("static NSString *amproj_normalizeExportedPackageXML(")
        norm_block = SOURCE[norm_start:SOURCE.index("static NSDictionary* amproj_collectResourcesAndRewriteXML", norm_start)]
        self.assertIn('type=\\"project\\"', norm_block)
        self.assertIn('sig=\\"%@\\"', norm_block)

    def test_internal_resource_scan_prioritizes_dependency_roots_and_skips_plugins(self):
        start = SOURCE.index("static NSDictionary<NSString *, NSURL *>* amproj_resolveInternalResources(")
        end = SOURCE.index("static NSURL* amproj_resolveResourceReference(", start)
        block = SOURCE[start:end]
        self.assertIn('@"project-dependencies"', block)
        self.assertIn('@"amproj-deps-backup"', block)
        self.assertIn("amproj_internalResourceCacheRoot()", block)
        self.assertIn('@"AMCloudPlugins"', block)
        self.assertLess(block.index('@"project-dependencies"'), block.index("NSApplicationSupportDirectory"))

    def test_xml_extension_is_not_treated_as_a_media_resource(self):
        # 资源条目不允许 .xml（ZIP writer 会拒绝），别把它拉进素材表。
        block = SOURCE.split("static BOOL amproj_valueLooksLikeResource", 1)[1]
        block = block.split("static BOOL amproj_referenceIsRequired", 1)[0]
        self.assertNotIn('@"xml"', block)

    @unittest.skipUnless(sys.platform == "darwin", "Requires Foundation/CommonCrypto")
    def test_real_cross_platform_export_and_nested_group_roundtrip(self):
        def slice_between(start_marker: str, end_marker: str) -> str:
            s = SOURCE.index(start_marker)
            e = SOURCE.index(end_marker, s)
            return SOURCE[s:e]

        helpers = "\n".join([
            "static NSString* amproj_importedFontFilename(NSString *reference);",
            slice_between("static NSString* amproj_escapeXML(", "// ─── XML 构建 ───"),
            slice_between("static NSString *const AMProjDirectErrorDomain", "// 给用户看的失败原因："),
            slice_between("static NSError* amproj_directError(", "static BOOL amproj_dataStartsWithBytes("),
            slice_between("static BOOL amproj_pathIsWithinDirectory(", "// ═══════════════════════════════════════════\n// MARK: - 核心: 劫持 UIActivityViewController"),
        ])
        helpers = helpers.replace("NSFileManager.defaultManager", "AMExportSmokeManager()")
        fixture = (ROOT / "tests/project_export_cross_platform_smoke.m").read_text(encoding="utf-8")
        fixture = fixture.replace("// AMPROJ_EXPORT_PRODUCTION_HELPERS", helpers)
        with tempfile.TemporaryDirectory() as temporary:
            temp = Path(temporary)
            src = temp / "export_smoke.m"
            binary = temp / "export_smoke"
            sandbox = temp / "sandbox"
            sandbox.mkdir()
            src.write_text(fixture, encoding="utf-8")
            compiled = subprocess.run([
                "clang", "-fobjc-arc", "-fblocks", "-framework", "Foundation", "-lz",
                "-I", str(ROOT / "AMProjExport"),
                str(src),
                str(ROOT / "AMProjExport/AMProjZIPWriter.m"),
                str(ROOT / "AMProjExport/AMProjImportArchive.m"),
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([str(binary), str(sandbox)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("PROJECT_EXPORT_CROSS_PLATFORM_PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
