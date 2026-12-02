"""Verify protected core libraries preserve their public runtime contracts."""
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys

def inspect(data):
    assert struct.unpack_from('<I',data)[0]==0xfeedfacf
    count=struct.unpack_from('<I',data,16)[0];cursor=32
    sections={};loads=[];constructors=0
    for _ in range(count):
        kind,size=struct.unpack_from('<II',data,cursor)
        assert size>=8
        if kind==0x19:
            for index in range(struct.unpack_from('<I',data,cursor+64)[0]):
                item=cursor+72+80*index
                name=data[item:item+16].split(b'\0')[0].decode()
                segment=data[item+16:item+32].split(b'\0')[0].decode()
                address,length,offset=struct.unpack_from('<QQI',data,item+32)
                if name=='__mod_init_func':constructors+=length//8
                if name in ('__objc_classname','__objc_methname','__objc_methtype'):
                    sections[name]=set(part for part in data[offset:offset+length].split(b'\0') if part)
        if kind in (0xc,0x80000018,0x8000001f):
            offset=struct.unpack_from('<I',data,cursor+8)[0]
            loads.append(data[cursor+offset:cursor+size].split(b'\0')[0].decode())
        cursor+=size
    return sections,loads,constructors

def public(path):
    output=subprocess.check_output(['xcrun','nm','-gU',str(path)],text=True)
    return {line.split()[-1] for line in output.splitlines() if line.strip()}

def main(root):
    root=Path(root);results=[]
    for name in ('AMHomeUI.dylib','AMProjExport.dylib'):
        before=root/'baseline'/name;after=root/'release'/name
        a,aloads,ainit=inspect(before.read_bytes());b,bloads,binit=inspect(after.read_bytes())
        assert public(before)==public(after),(name,'public symbols changed')
        assert aloads==bloads,(name,'library dependencies changed')
        assert ainit==binit,(name,'constructor count changed')
        assert a.get('__objc_classname',set())==b.get('__objc_classname',set()),(name,'class names changed')
        assert a.get('__objc_methname',set())<=b.get('__objc_methname',set()),(name,'selectors removed')
        assert a.get('__objc_methtype',set())<=b.get('__objc_methtype',set()),(name,'method encodings removed')
        results.append({'name':name,'publicSymbolsPreserved':True,'objcClassesPreserved':True,
            'selectorsAndMethodTypesPreserved':True,'dependenciesPreserved':True,
            'constructors':binit,'sha256':hashlib.sha256(after.read_bytes()).hexdigest()})
    (root/'binary-validation.json').write_text(json.dumps(results,indent=2),encoding='utf-8')
    print('PASS: protected core dylib public exports, Objective-C metadata and dependency contracts')

if __name__=='__main__':main(sys.argv[1])
