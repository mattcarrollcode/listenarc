"""Package a trained, parity-checked candidate. Installation is explicit and reversible."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import time
import torch
from run import ROOT, WORK, atomic_json
from freeze_baseline import freeze
from calibrate import calibrate


def content_hash(path):
    digest=hashlib.sha256()
    if path.is_file(): return hashlib.sha256(path.read_bytes()).hexdigest()
    for file in sorted(p for p in path.rglob('*') if p.is_file()):
        digest.update(('/'+file.relative_to(path).as_posix()).encode())
        digest.update(b'\0'); digest.update(file.read_bytes()); digest.update(b'\0')
    return digest.hexdigest()


def package(run, install=False):
    freeze()
    manifest=json.loads((run/'manifest.json').read_text())
    completed=json.loads((run/'COMPLETE.json').read_text())
    export=WORK/'exports'/run.name
    parity=json.loads((export/'parity.json').read_text())
    swift_parity=json.loads((export/'swift-parity.json').read_text())
    if not parity['passed'] or parity['random_smoke_only']:
        raise ValueError('Cannot ship smoke/unverified weights')
    if not swift_parity['passed']:
        raise ValueError('Actual app adapter parity must pass before installation')
    if swift_parity['artifact_files'] != parity['artifact_files'] or swift_parity['checkpoint_sha256'] != parity['checkpoint_sha256']:
        raise ValueError('Swift parity does not match this export')
    if parity['checkpoint_sha256'] != hashlib.sha256((run/'best.pt').read_bytes()).hexdigest() or parity['mode'] != manifest['mode']:
        raise ValueError('Export does not match the selected checkpoint/architecture')
    for name, checksum in parity['artifact_files'].items():
        if hashlib.sha256((export/name).read_bytes()).hexdigest() != checksum:
            raise ValueError('Exported model changed after parity verification')
    checkpoint=torch.load(run/'best.pt',map_location='cpu',weights_only=False)
    if checkpoint['epoch'] < 0 or not all(torch.isfinite(t).all() for t in checkpoint['model'].values()):
        raise ValueError('Invalid trained checkpoint')
    development=json.loads((run/'validation-evaluation.json').read_text())
    test_evaluation=json.loads((run/'test-evaluation.json').read_text())
    if test_evaluation['split'] != 'test' or test_evaluation['checkpoint_sha256'] != parity['checkpoint_sha256']:
        raise ValueError('Held-out evaluation must match the selected checkpoint')
    calibration=calibrate(run)
    raw_threshold=development['selected_on_development_only']['threshold']
    import numpy as np
    knots=np.asarray(calibration['knots'])
    threshold=float(np.interp(raw_threshold,knots[:,0],knots[:,1]))
    identity_material={'artifacts':parity['artifact_files'],'calibration':calibration,'threshold':threshold,
        'base_policy':hashlib.sha256((WORK/'baseline-v3/AdModel/engine-policy.json').read_bytes()).hexdigest()}
    artifact_id=hashlib.sha256(json.dumps(identity_material,sort_keys=True).encode()).hexdigest()[:12]
    release_id='v6-episode-pu-20260912-'+run.name+'-'+parity['encoder_precision']+'-'+artifact_id
    target=WORK/'releases'/release_id
    target.mkdir(parents=True,exist_ok=True)
    for name in ('AdClassifier.mlpackage','AdEpisode.mlpackage'):
        shutil.copytree(export/name,target/name,dirs_exist_ok=True)
    (target/'tokenizer').mkdir(exist_ok=True)
    shutil.copy2(WORK/'backbone/vocab.txt',target/'tokenizer/vocab.txt')
    config={'schemaVersion':4,'modelVersion':release_id,'experimental':True,'gatePassed':False,
        'failedCriteria':['representativeGoldEvaluation','physicalDeviceBenchmark'],
        'windowTokens':512,'strideTokens':384,'episodeModelSHA256':content_hash(target/'AdEpisode.mlpackage'),
        'calibration':calibration}
    atomic_json(target/'config.json',config)
    policy=json.loads((WORK/'baseline-v3/AdModel/engine-policy.json').read_text())
    policy['policyVersion']=release_id
    # Retain the shipped pass-through/lexical contract. Whole-episode context is
    # learned in the model; do not add unvalidated boundary expansion at release.
    policy['decode']['enterThreshold']=threshold
    atomic_json(target/'engine-policy.json',policy)
    descriptor={'schemaVersion':1,'releaseID':release_id,
        'modelSHA256':content_hash(target/'AdClassifier.mlpackage'),
        'configSHA256':content_hash(target/'config.json'),
        'vocabularySHA256':content_hash(target/'tokenizer/vocab.txt'),
        'policySHA256':content_hash(target/'engine-policy.json')}
    atomic_json(target/'release.json',descriptor)
    atomic_json(target/'model-card.json',{'release':release_id,'training':manifest,
        'completed':completed,'development_proxy':development,'test_proxy':test_evaluation,
        'parity':parity,'swift_parity':swift_parity,
        'inference_precision':{'encoder':parity['encoder_precision'],'episode_head':'FP32'},
        'deployment_authorized':True,'accuracy_targets_certified':False,
        'data_program':'Existing corpus only; no additional source collection or cloud processing.',
        'limitations':['No gold negatives or representative app-ASR evaluation.',
            'PU prior and label-selection assumptions are unverified.',
            'Browser captures retain uncertain timing and language provenance.',
            'Source rights were not independently reviewed; no external app release is performed by this tool.',
            'Frozen text backbone: this delivery trains episode/local heads, not all BERT weights.',
            'R4/R5, fine-tuning and independent gold benchmarking remain follow-up experiments.']})
    if install:
        destination=ROOT.parent/'app/ListenArc/Resources/AdModel'
        staged=destination.with_name('AdModel.staged-'+release_id)
        if staged.exists():
            abandoned=WORK/'abandoned-staging'/str(time.time_ns())
            abandoned.parent.mkdir(parents=True,exist_ok=True)
            shutil.move(str(staged),str(abandoned))
        staged.mkdir(parents=True)
        for name in ('AdClassifier.mlpackage','AdEpisode.mlpackage'):
            shutil.copytree(target/name,staged/name)
        shutil.copy2(target/'config.json',staged/'admodel-config.json')
        shutil.copy2(target/'engine-policy.json',staged/'engine-policy.json')
        previous=WORK/'replaced-bundle'/str(time.time_ns())
        previous.mkdir(parents=True)
        shutil.copy2(destination.parent/'vocab.txt',previous/'vocab.txt')
        shutil.move(str(destination),str(previous/'AdModel'))
        try:
            staged.replace(destination)
        except BaseException:
            shutil.move(str(previous/'AdModel'),str(destination))
            raise
        shutil.copy2(target/'tokenizer/vocab.txt',destination.parent/'vocab.txt')
        atomic_json(WORK/'installed.json',{'release':release_id,'artifact':str(target),'rollback':str(WORK/'baseline-v3')})
    print(json.dumps({'release':str(target),'installed':install}),flush=True)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run',type=Path); parser.add_argument('--install',action='store_true')
    args=parser.parse_args(); package(args.run,args.install)
