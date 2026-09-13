"""Run the actual app adapter locally and compare with the trained Torch graph."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import numpy as np
import torch
from transformers import AutoTokenizer
from model import EpisodeHead, episode_scores, time_features
from run import ROOT, WORK, episodes, atomic_json


def check(run):
    torch.set_num_threads(1)
    manifest=json.loads((run/'manifest.json').read_text())
    model=EpisodeHead(manifest['mode']).eval()
    model.load_state_dict(torch.load(run/'best.pt',map_location='cpu',weights_only=False)['model'])
    tokenizer=AutoTokenizer.from_pretrained(WORK/'backbone',local_files_only=True)
    cases=[]
    # Fixed training-only fixtures exercise normal and long-episode pooling.
    for e in episodes('train'):
        if e['video_id'] not in {'-lGj0zkLkz8','33Fc_mLqY90'}: continue
        fixture={'duration':e['duration'],'lines':[{'start':r['start_seconds'],'end':r['end_seconds'],'text':r['text']} for r in e['rows']]}
        path=WORK/'parity-inputs'/f"{e['video_id']}.json"
        atomic_json(path,fixture)
        result=subprocess.run([str(WORK/'parity-runner'),str(WORK/'exports'/run.name),
            str(WORK/'backbone/vocab.txt'),str(path)],capture_output=True,text=True,check=True)
        actual=json.loads(result.stdout)
        tokens=tokenizer([r['text'] for r in e['rows']],add_special_tokens=False)['input_ids']
        token_match=tokens==actual['tokens']
        features=time_features(e['rows'],e['duration'])
        time_error=float(np.max(np.abs(features.numpy().ravel()-actual['timing'])))
        embeddings=torch.load(WORK/'embeddings'/f"{e['video_id']}.pt",weights_only=True)['embeddings'].float()
        with torch.no_grad(): expected=episode_scores(model,embeddings,features)[0][0].sigmoid().numpy()
        errors=np.abs(expected-np.asarray(actual['probabilities']))
        cases.append({'video_id':e['video_id'],'rows':len(e['rows']), 'tokens_match':token_match,
            'maximum_time_feature_error':time_error,'maximum_probability_error':float(errors.max()),
            'mean_probability_error':float(errors.mean()),'swift_cpu_inference_seconds':actual['elapsed']})
        atomic_json(WORK/'exports'/run.name/'swift-parity-progress.json',cases)
    passed=len(cases)==2 and all(c['tokens_match'] and c['maximum_time_feature_error']<1e-5
        and c['maximum_probability_error']<.05 and c['mean_probability_error']<.005 for c in cases)
    report={'passed':passed,'cases':cases,'device':'local macOS CPU, not an iPhone performance claim',
        'checkpoint_sha256':hashlib.sha256((run/'best.pt').read_bytes()).hexdigest(),
        'runner_sha256':hashlib.sha256((WORK/'parity-runner').read_bytes()).hexdigest(),
        'artifact_files':json.loads((WORK/'exports'/run.name/'parity.json').read_text())['artifact_files'],
        'app_sources':{p.name:hashlib.sha256(p.read_bytes()).hexdigest()
            for p in (ROOT.parent/'app/ListenArc/Sources/AdModel').glob('*.swift')}}
    atomic_json(WORK/'exports'/run.name/'swift-parity.json',report)
    if not passed: raise RuntimeError('Swift/Python parity failed: '+json.dumps(report))
    print(json.dumps(report),flush=True)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__); parser.add_argument('run',type=Path)
    check(parser.parse_args().run)
