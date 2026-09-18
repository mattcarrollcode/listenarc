"""Generate verifier proposals through the same Swift span decoder used in replay."""
import argparse
import json
from pathlib import Path
import subprocess
from .dataset import ROOT,DEFAULT
from .schema import load,canonical_hash,atomic_json,digest


def generate(args):
    bundles=[json.loads(p.read_text()) for p in args.predictions]
    episodes=[e for b in bundles for e in b['episodes']]
    if len({e['id'] for e in episodes})!=len(episodes):raise ValueError('Duplicate proposed episode')
    requests=[]
    for e in episodes:
        r=load(args.dataset/'records'/f"{e['id']}.json",require_gold=True,verify_files=True)
        if r['split'] not in {'train','development'}:raise ValueError('Verifier proposal fitting accepts train/development only')
        if canonical_hash(r)!=e['record_sha256']:raise ValueError('Record changed since inference')
        producer=Path(e['producer_manifest'])
        if digest(producer)!=e['producer_manifest_sha256']:raise ValueError('Changed producer')
        metadata=json.loads(producer.read_text())
        if r['group'] in set(metadata['train_groups'])|set(metadata['development_groups']):
            raise ValueError('Proposals must be out of group, including checkpoint selection')
        requests.append({'id':r['id'],'rows':r['rows'],'duration':r['audio']['duration'],
            'probabilities':e['probabilities'],'mode':'span',
            'trained':{'starts':e['starts'],'ends':e['ends'],'verification':[]}})
    runner=ROOT/'app/Packages/AdDetectionCore/.build/debug/ad-quality-replay'
    raw=subprocess.run([str(runner),str(args.policy)],input='\n'.join(json.dumps(r) for r in requests)+'\n',
        capture_output=True,text=True,check=True)
    outputs={r['id']:r for r in map(json.loads,raw.stdout.splitlines())}
    if set(outputs)!={e['id'] for e in episodes}:raise ValueError('Incomplete proposal output')
    for e in episodes:
        result=outputs[e['id']]
        # Rejected short candidates are essential hard negatives; they are not
        # silently dropped from the verifier's training distribution.
        e['intervals']=list(map(list,sorted(set(tuple(v) for v in result['intervals']+
            [[v['start'],v['end']] for v in result['rejected']]))))
    atomic_json(args.output,{'schema':1,'policy_sha256':digest(args.policy),'episodes':episodes,
        'inputs':{str(p):digest(p) for p in args.predictions}})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--dataset',type=Path,default=DEFAULT)
    p.add_argument('--predictions',type=Path,nargs='+',required=True)
    p.add_argument('--policy',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    generate(p.parse_args())
