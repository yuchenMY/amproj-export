import ast
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from protect_source import json_objects,literal_edits,protect
from verify_sources import verify

HERE=Path(__file__).resolve().parent

class LiteralProtectionTests(unittest.TestCase):
    def test_actual_clang_ast_preserves_compile_time_and_identity_contexts(self):
        source=HERE/'fixtures/literals.m'
        zig=HERE.parents[1]/'.codex-staging/xy3d-replica/toolchain/ziglang/zig.exe'
        if os.name=='nt':
            command=[str(zig),'clang','-cc1','-triple','arm64-apple-ios14.4','-Wno-objc-root-class','-fsyntax-only','-ast-dump=json','-ast-dump-filter','AM',str(source)]
        else:
            compiler=subprocess.check_output(['xcrun','-f','clang'],text=True).strip()
            command=[compiler,'-Wno-objc-root-class','-fsyntax-only','-Xclang','-ast-dump=json','-Xclang','-ast-dump-filter','-Xclang','AM',str(source)]
        result=subprocess.run(command,check=True,capture_output=True,text=True)
        edits=literal_edits(source.read_bytes(),list(json_objects(result.stdout)))
        selected={plain[:-1].decode() for objc,plain in edits.values()}
        self.assertEqual(selected,{'safe-object','safe-c-string','another-safe','another-c','method-safe'})
        with tempfile.TemporaryDirectory() as folder:
            root=Path(folder);tree=root/'tree.json';tree.write_text(result.stdout)
            output=root/'copy.m';report=protect(source,[tree],output)
            self.assertEqual(report['literalCount'],5)
            self.assertEqual(source.read_bytes()[0:6],b'@class')
            (root/'source-manifests.json').write_text(json.dumps([report]))
            verify(root)

    def test_macro_and_header_locations_are_excluded(self):
        source=b'void AMTest(){const char *x="inside";}'
        start=source.index(b'"')
        literal={'kind':'StringLiteral','range':{'begin':{'spellingLoc':{'offset':start}},'end':{'offset':start,'tokLen':8}}}
        root={'kind':'FunctionDecl','name':'AMTest','loc':{'offset':5},'inner':[{'kind':'CompoundStmt','inner':[literal]}]}
        self.assertEqual(literal_edits(source,[root]),{})
        root['loc']['includedFrom']={'file':'header.h'}
        self.assertEqual(literal_edits(source,[root]),{})

if __name__=='__main__':unittest.main()
