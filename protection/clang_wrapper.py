"""Invoke the existing build command against temporary protected .m sources."""
import json
import os
from pathlib import Path
import subprocess
import sys
from protect_source import protect

HERE=Path(__file__).resolve().parent

def ast_flags(arguments):
    result=[];skip=False
    for item in arguments:
        if skip:skip=False;continue
        if item in ('-o','-framework','-install_name'):skip=True;continue
        if item=='-dynamiclib' or item.startswith(('-L','-l','-Wl,')) or item.endswith(('.m','.S','.o')):continue
        result.append(item)
    return result

def main():
    args=sys.argv[1:]
    compiler=subprocess.check_output(['xcrun','--sdk','iphoneos','-f','clang'],text=True).strip()
    name=Path(args[args.index('-o')+1]).stem
    root=Path(os.environ['AM_PROTECTION_OUTPUT']).resolve()/name
    root.mkdir(parents=True,exist_ok=True)
    changed=list(args);reports=[]
    for index,argument in enumerate(args):
        if not argument.endswith('.m'):continue
        source=Path(argument).resolve();trees=[]
        for prefix in ('AM','amproj','amcloud'):
            tree=root/(source.stem+'.'+prefix+'.ast.json')
            command=[compiler,*ast_flags(args),'-fsyntax-only','-Xclang','-ast-dump=json',
                     '-Xclang','-ast-dump-filter','-Xclang',prefix,str(source)]
            with tree.open('wb') as output:subprocess.run(command,stdout=output,check=True)
            trees.append(tree)
        output=root/source.name
        report=protect(source,trees,output);reports.append(report)
        changed[index]=str(output)
        for tree in trees:tree.unlink()
    changed.extend(['-I',str(Path.cwd()),'-I',str(HERE)])
    subprocess.run([compiler,*changed],check=True)
    (root/'source-manifests.json').write_text(json.dumps(reports,indent=2),encoding='utf-8')
    print('Protected',name,'literal expressions:',sum(r['replacementCount'] for r in reports))

if __name__=='__main__':main()
