"""Fit monotonic gold calibration on the calibration split only."""
import argparse
import json
from pathlib import Path
import torch
from .dataset import DEFAULT
from .schema import load,canonical_hash,atomic_json,digest,validate_supervision
from .learning import gold_targets


def fit(probabilities,targets):
    p=torch.tensor(probabilities,dtype=torch.float64).clamp(1e-6,1-1e-6)
    y=torch.tensor(targets,dtype=torch.float64);valid=y>=0;p=p[valid];y=y[valid]
    if len(p)<2 or not (y>0).any() or not (y==0).any():raise ValueError('Calibration needs positive and negative reviewed examples')
    logits=torch.logit(p);parameters=torch.zeros(2,dtype=torch.float64,requires_grad=True)
    optimizer=torch.optim.LBFGS([parameters],max_iter=100,line_search_fn='strong_wolfe')
    def closure():
        optimizer.zero_grad()
        slope=parameters[0].clamp(-4,4).exp();bias=parameters[1].clamp(-10,10)
        loss=torch.nn.functional.binary_cross_entropy_with_logits(slope*logits+bias,y)
        loss.backward();return loss
    optimizer.step(closure)
    a=parameters[0].clamp(-4,4).exp().item();b=parameters[1].clamp(-10,10).item()
    grid=torch.linspace(0,1,1001,dtype=torch.float64)
    values=(a*torch.logit(grid.clamp(1e-6,1-1e-6))+b).sigmoid()
    return {'method':'isotonic','knots':list(map(list,zip(grid.tolist(),values.tolist())))}, {'logit_slope':a,'logit_bias':b,'rows':len(y)}


def calibrate(args):
    bundle=json.loads(args.predictions.read_text())
    if bundle['identity']['split']!='calibration':raise ValueError('Fit calibration only on the calibration split')
    allow_machine=getattr(args,'allow_machine_reviews',False)
    machine=False
    values={k:[] for k in ('ad','start','end')};targets={k:[] for k in values};records={}
    if len({e['id'] for e in bundle['episodes']})!=len(bundle['episodes']):raise ValueError('Duplicate calibration episode')
    for e in bundle['episodes']:
        record=load(args.dataset/'records'/f"{e['id']}.json",verify_files=True)
        validate_supervision(record,allow_machine=allow_machine)
        machine |= record['review']['status']=='machine_reviewed'
        if record['split']!='calibration' or canonical_hash(record)!=e['record_sha256']:raise ValueError('Calibration record mismatch')
        producer=Path(e['producer_manifest'])
        if digest(producer)!=e['producer_manifest_sha256']:raise ValueError('Changed producer manifest')
        metadata=json.loads(producer.read_text())
        if record['group'] in set(metadata['train_groups'])|set(metadata['development_groups']):raise ValueError('Calibration group leaked into fitting')
        y,b=gold_targets(record,allow_machine=allow_machine)
        for key,pred,label in [('ad',e['probabilities'],y.tolist()),('start',e['starts'],b[:,0].tolist()),('end',e['ends'],b[:,1].tolist())]:
            if len(pred)!=len(label):raise ValueError('Score length mismatch')
            values[key].extend(pred);targets[key].extend(label)
        records[e['id']]=e['record_sha256']
    result={'schema':1,'gold':not machine,'label_basis':'model_consensus' if machine else 'audio_gold','model_identity':bundle['identity']['model'],
            'records':records,'calibration':{},'fit':{},'release_eligible':False}
    for key in values:result['calibration'][key],result['fit'][key]=fit(values[key],targets[key])
    atomic_json(args.output,result)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--dataset',type=Path,default=DEFAULT)
    p.add_argument('--predictions',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--allow-machine-reviews',action='store_true')
    calibrate(p.parse_args())
