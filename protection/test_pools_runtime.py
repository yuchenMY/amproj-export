"""Run every generated C/NSString literal pool concurrently with Foundation."""
import json
from pathlib import Path
import subprocess
import sys

def array(data):return '{'+','.join(str(value) for value in data)+'}'

def main(root):
    root=Path(root).resolve();compiler=subprocess.check_output(['xcrun','--sdk','macosx','-f','clang'],text=True).strip()
    sdk=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True).strip()
    counts=[]
    for manifest in sorted(root.rglob('source-manifests.json')):
        for unit in json.loads(manifest.read_text()):
            if not unit['literalCount']:continue
            prelude=Path(unit['output']).read_bytes()[:unit['bodyOffset']].decode()
            values=bytearray();records=[]
            for item in unit['literals']:
                plain=bytes.fromhex(item['plain']);records.append((len(values),len(plain)));values.extend(plain)
            entries=','.join('{'+f'{offset},{size}'+'}' for offset,size in records)
            main_source=prelude+f'''
#include <assert.h>
#include <string.h>
static const unsigned char expected[]={array(values)};
static const struct {{unsigned offset,size;}} positions[]={{{entries}}};
int main(void) {{ @autoreleasepool {{
    dispatch_apply(8,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t worker) {{
        (void)worker;@autoreleasepool {{
            for(unsigned i=0;i<{len(records)};i++) {{
                const char *text=amp_c(i);
                assert(!memcmp(text,expected+positions[i].offset,positions[i].size));
                NSString *value=[[NSString alloc]initWithBytes:expected+positions[i].offset length:positions[i].size-1 encoding:NSUTF8StringEncoding];
                assert(value && [amp_ns(i) isEqualToString:value]);
                assert(amp_ns(i)==amp_ns(i));
            }}
        }}
    }});
}}return 0;}}
'''
            source=Path(unit['output']).with_suffix('.runtime-test.m');source.write_text(main_source)
            output=source.with_suffix('.exe')
            subprocess.run([compiler,'-isysroot',sdk,'-O2','-fobjc-arc','-I',str(Path(__file__).parent),str(source),'-framework','Foundation','-o',str(output)],check=True)
            subprocess.run([str(output)],check=True,timeout=60)
            counts.append({'file':Path(unit['source']).name,'literals':len(records),'concurrentWorkers':8})
    assert counts
    (root/'pool-runtime-validation.json').write_text(json.dumps(counts,indent=2))
    print('PASS: concurrent Foundation/C literal round trips:',sum(item['literals'] for item in counts),'literals')

if __name__=='__main__':main(sys.argv[1])
