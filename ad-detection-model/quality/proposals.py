"""Generate verifier proposals through the same Swift span decoder used in replay."""
import argparse
import json
from pathlib import Path
import subprocess
from .dataset import ROOT,DEFAULT
from .schema import load,canonical_hash,atomic_json,digest,validate_supervision,PAID


def generate(args):
    bundles=[json.loads(p.read_text()) for p in args.predictions]
    episodes=[e for b in bundles for e in b['episodes']]
    if len({e['id'] for e in episodes})!=len(episodes):raise ValueError('Duplicate proposed episode')
    requests=[]
    for e in episodes:
        r=load(args.dataset/'records'/f"{e['id']}.json",verify_files=True)
        validate_supervision(r,allow_machine=getattr(args,'allow_machine_reviews',False))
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
        if getattr(args,'augment',False):
            r=load(args.dataset/'records'/f"{e['id']}.json")
            augmented=[]
            for s in r['review']['spans']:
                if s['category'] not in PAID:continue
                a,b=s['start'],s['end'];augmented.append([a,b])
                rows=[v for v in r['rows'] if v['start']>=a and v['end']<=b]
                if len(rows)>2:
                    augmented.extend([[rows[1]['start'],b],[a,rows[-2]['end']]])
            # Deterministic sentence and multi-sentence hard-negative coverage.
            for i in range(0,len(r['rows']),5):
                for width in (1,3,8):
                    end=min(len(r['rows'])-1,i+width-1)
                    augmented.append([r['rows'][i]['start'],r['rows'][end]['end']])
            e['intervals']=list(map(list,sorted(set(map(tuple,e['intervals']+augmented)))))
            e['augmentation']='Training-only labeled spans, clipped ads and deterministic transcript windows'
    atomic_json(args.output,{'schema':1,'policy_sha256':digest(args.policy),'episodes':episodes,
        'inputs':{str(p):digest(p) for p in args.predictions}})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--dataset',type=Path,default=DEFAULT)
    p.add_argument('--predictions',type=Path,nargs='+',required=True)
    p.add_argument('--policy',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--allow-machine-reviews',action='store_true')
    p.add_argument('--augment',action='store_true',help='Include train/development positive spans and hard-negative windows; never calibration/test')
    generate(p.parse_args())
