"""Finish a completed campaign: evaluate, export, verify, integrate, test. Local only."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time

ROOT=Path(__file__).resolve().parents[1]
WORK=ROOT/'data/production-training'


def command(name,args):
    print(json.dumps({'stage':name,'state':'started'}),flush=True)
    with (WORK/(name+'.log')).open('w') as log:
        subprocess.run(args,cwd=ROOT.parent,stdout=log,stderr=subprocess.STDOUT,check=True)
    print(json.dumps({'stage':name,'state':'completed'}),flush=True)


def main(wait):
    while not (WORK/'selected.json').exists():
        if not wait: raise RuntimeError('Campaign is not complete')
        time.sleep(30)
    selected=json.loads((WORK/'selected.json').read_text())
    name=selected['run']
    if Path(name).name!=name: raise ValueError('Invalid run name')
    run=WORK/'runs'/name
    manifest=json.loads((run/'manifest.json').read_text())
    if not (run/'COMPLETE.json').exists(): raise RuntimeError('Selected training is incomplete')
    python=sys.executable
    command('final-validation',[python,str(ROOT/'training/evaluate.py'),str(run)])
    test_path=run/'test-evaluation.json'
    checksum=hashlib.sha256((run/'best.pt').read_bytes()).hexdigest()
    if not test_path.exists():
        command('final-test',[python,str(ROOT/'training/evaluate.py'),str(run),'--split','test'])
    elif json.loads(test_path.read_text()).get('checkpoint_sha256')!=checksum:
        raise RuntimeError('Test already used for different weights; explicit review required')
    sources=ROOT.parent/'app/ListenArc/Sources/AdModel'
    command('build-parity-runner',['swiftc','-O','-swift-version','6','-module-cache-path','/private/tmp/listenarc-swift-module-cache',
        str(ROOT.parent/'app/Packages/AdDetectionCore/Sources/AdDetectionCore/DetectionTypes.swift'),
        *[str(sources/f) for f in ['WordPiece.swift','AdModelConfig.swift','AdModelAdapter.swift','AdModelDetector.swift','AdEpisodeAdapter.swift']],
        str(ROOT/'training/ParityMain.swift'),'-o',str(WORK/'parity-runner')])
    command('final-export',[python,str(ROOT/'training/export_model.py'),'--mode',manifest['mode'],'--checkpoint',str(run/'best.pt')])
    try:
        command('final-swift-parity',[python,str(ROOT/'training/swift_parity.py'),str(run)])
    except subprocess.CalledProcessError:
        command('final-export-fp32',[python,str(ROOT/'training/export_model.py'),'--mode',manifest['mode'],
            '--checkpoint',str(run/'best.pt'),'--precision','fp32'])
        command('final-swift-parity-fp32',[python,str(ROOT/'training/swift_parity.py'),str(run)])
    command('install-model',[python,str(ROOT/'training/package_release.py'),str(run),'--install'])
    command('generate-app-fixture',[python,str(ROOT/'training/app_fixture.py'),str(run)])
    command('generate-project',['xcodegen','generate','--spec',str(ROOT.parent/'app/project.yml')])
    command('model-app-tests',['xcodebuild','-project',str(ROOT.parent/'app/ListenArc.xcodeproj'),'-scheme','ListenArc',
        '-destination','platform=iOS Simulator,id=CFB89ADA-7815-4891-A573-6D8867DCED15',
        '-derivedDataPath','/private/tmp/listenarc-training-build','CODE_SIGNING_ALLOWED=NO',
        *['-only-testing:ListenArcTests/'+t for t in ['AdEpisodeAdapterTests','WordPieceParityTests',
            'WindowingParityTests','AdModelAdapterTests','AdModelSampleTests']], 'test'])
    result={'completed':True,'selected':name,'installed':json.loads((WORK/'installed.json').read_text())}
    (WORK/'DELIVERED.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result),flush=True)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__); parser.add_argument('--wait',action='store_true')
    main(parser.parse_args().wait)
