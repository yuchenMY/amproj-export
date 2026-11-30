"""Render the unchanged production dark completion through its Swift source entry."""
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

ROOT=Path(__file__).resolve().parents[1]
OUTPUT=ROOT/'export-share-preview'
BUNDLE='cn.ayakameow.export-share-preview'

def run(*args,timeout=180):
    print('SHARE_UI_STEP',' '.join(str(a) for a in args[:5]),flush=True)
    result=subprocess.run([str(a) for a in args],capture_output=True,text=True,timeout=timeout)
    if result.returncode: raise RuntimeError(result.stdout+result.stderr)
    return result.stdout.strip()

def main(tablet):
    OUTPUT.mkdir(exist_ok=True)
    code=(ROOT/'AMProjExport/AMProjExport.m').read_text(encoding='utf-8')
    start=code.index('// ── 导出完成页替换')
    production=code[start:code.index('// ── 音量写回救援',start)]
    fixture=(ROOT/'tests/export_share_ui_preview.m').read_text(encoding='utf-8')
    fixture=fixture.replace('// AMPROJ_PRODUCTION_SHARE_UI',production)
    runtimes=json.loads(run('xcrun','simctl','list','runtimes','--json'))['runtimes']
    runtime=next(r['identifier'] for r in reversed(runtimes) if r.get('isAvailable') and '.iOS-' in r['identifier'])
    if tablet:
        types=json.loads(run('xcrun','simctl','list','devicetypes','--json'))['devicetypes']
        tablets=[t for t in types if t['name'].startswith('iPad')]
        if not tablets:
            raise RuntimeError('This Xcode installation has no iPad simulator device types')
        selected=next((t for t in tablets if '11' in t['name'] and 'M4' in t['name']),tablets[-1])
        device_type=selected['identifier']
    else:
        device_type='com.apple.CoreSimulator.SimDeviceType.iPhone-13-Pro'
    lease_file=ROOT/'update-ui-preview/simulator.json'
    device=None
    reused=False
    if not tablet and lease_file.exists():
        lease=json.loads(lease_file.read_text())
        devices=json.loads(run('xcrun','simctl','list','devices','--json'))['devices'].get(runtime,[])
        owned=next((d for d in devices if d['udid']==lease.get('device') and d['name']=='AM Update UI Check' and d['state']=='Booted'),None)
        if owned and lease.get('runtime')==runtime:
            device=owned['udid'];reused=True
            print('SHARE_UI_REUSE_WARM_IPHONE',flush=True)
    if device is None:
        device=run('xcrun','simctl','create','AM Export Share Check',device_type,runtime)
    try:
        with tempfile.TemporaryDirectory(prefix='am-share-ui-') as tmp:
            directory=Path(tmp)
            app=directory/'SharePreview.app'; app.mkdir()
            with (app/'Info.plist').open('wb') as f:
                plistlib.dump({'CFBundleIdentifier':BUNDLE,'CFBundleExecutable':'SharePreview','CFBundleName':'Export Share Preview','CFBundleVersion':'1','CFBundleShortVersionString':'1.0','CFBundlePackageType':'APPL','MinimumOSVersion':'14.0','UIDeviceFamily':[1,2],'UILaunchScreen':{}},f)
            source=directory/'preview.m'; source.write_text(fixture,encoding='utf-8')
            sdk=run('xcrun','--sdk','iphonesimulator','--show-sdk-path')
            swift_libraries=Path(run('xcrun','-f','swiftc')).parent.parent/'lib/swift/iphonesimulator'
            architecture=run('uname','-m')
            swift=directory/'source.o'
            source_fixture=directory/'fixture.o'
            for path,out in [(ROOT/'AMProjExport/AMProjExportSource.swift',swift),(ROOT/'tests/export_source_fixture.swift',source_fixture)]:
                run('xcrun','swiftc','-sdk',sdk,'-target',f'{architecture}-apple-ios14.0-simulator','-parse-as-library','-O','-module-name','AlightMotion','-emit-object',path,'-o',out)
            run('xcrun','--sdk','iphonesimulator','clang','-fobjc-arc','-isysroot',sdk,'-mios-simulator-version-min=14.0','-I',ROOT/'tests',f'-L{sdk}/usr/lib/swift',f'-L{swift_libraries}','-Wl,-rpath,/usr/lib/swift','-framework','UIKit','-framework','Foundation','-framework','Photos','-framework','AVFoundation','-framework','CoreMedia','-framework','CoreVideo',source,swift,source_fixture,'-o',app/'SharePreview')
            run('codesign','--force','--sign','-',app)
            if not reused:
                run('xcrun','simctl','boot',device)
                run('xcrun','simctl','bootstatus',device,'-b',timeout=360)
            run('xcrun','simctl','install',device,app,timeout=360)
            container=Path(run('xcrun','simctl','get_app_container',device,BUNDLE,'data'))
            report_file=container/'Documents/share-ui-report.json'
            run('xcrun','simctl','launch',device,BUNDLE,*(['--ipad'] if tablet else []))
            deadline=time.monotonic()+60
            while not report_file.exists() and time.monotonic()<deadline: time.sleep(.25)
            if not report_file.exists():
                logs=run('xcrun','simctl','spawn',device,'log','show','--last','2m','--predicate','process == "SharePreview"',timeout=60)
                raise RuntimeError('Missing UI report: '+logs[-12000:])
            reports=json.loads(report_file.read_text())
            for name,report in reports.items():
                assert report['darkPage'] and report['currentOutput'] and report['fullScreen'] and report['conflictingOutputRejected'],report
                assert report['tabletTraits']==tablet,report
                assert report['controlsVisible'] and report['playerFits'],report
                assert sorted(report['buttons'])==sorted(['节省','分享','关闭']),report
                assert 100 < report['previewWidth'] <= min(640,report['width']),report
                assert report['filmstripFrames'] > 0,report
                shutil.copyfile(container/f'Documents/{name}.png',OUTPUT/f'{name}.png')
            report_path=OUTPUT/'validation.json'
            previous=json.loads(report_path.read_text()) if tablet and report_path.exists() else {}
            previous.update(reports)
            report_path.write_text(json.dumps(previous,ensure_ascii=False,indent=2),encoding='utf-8')
            print('EXPORT_SHARE_UI_PASS',json.dumps(reports,ensure_ascii=False),flush=True)
    finally:
        subprocess.run(['xcrun','simctl','shutdown',device],capture_output=True,timeout=60)
        subprocess.run(['xcrun','simctl','delete',device],capture_output=True,timeout=60)
        if reused:
            lease_file.unlink(missing_ok=True)

if __name__=='__main__':
    main(False)
    main(True)
