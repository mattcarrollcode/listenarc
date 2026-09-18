"""Fit a contextual span verifier using group-held-out proposals, never in-sample ones."""
import argparse
import json
from pathlib import Path
import random
import torch
from torch.nn import functional as F
from .dataset import DEFAULT
from .schema import load,digest,atomic_json,canonical_hash,validate_supervision
from .learning import SpanVerifier,proposal_features,proposal_target
from .feature_contract import producer_contract


def examples(dataset,proposals_path,split,allow_machine=False):
    bundle=json.loads(proposals_path.read_text())
    if bundle.get('schema')!=1:raise ValueError('Unknown proposal schema')
    values=[]; identities=[]
    for item in bundle['episodes']:
        record=load(dataset/'records'/f"{item['id']}.json")
        if record['split']!=split:continue
        validate_supervision(record,allow_machine=allow_machine)
        if record['audio']['sha256']!=item['audio_sha256'] or canonical_hash(record)!=item['record_sha256']:
            raise ValueError('Proposal asset or annotation changed')
        producer=Path(item['producer_manifest'])
        if digest(producer)!=item['producer_manifest_sha256']:raise ValueError('Producer manifest changed')
        manifest=json.loads(producer.read_text())
        used=set(manifest['train_groups'])|set(manifest['development_groups'])
        if record['group'] in used:raise ValueError('Verifier proposals must be produced out of group, including model selection')
        path=Path(item['features'])
        if digest(path)!=item['features_sha256']:raise ValueError('Feature checksum mismatch')
        cache=torch.load(path,map_location='cpu',weights_only=True)
        if cache['record_sha256']!=item['record_sha256']:raise ValueError('Feature episode mismatch')
        x=cache['embeddings'];scores=cache['scores']
        for start,end in item['intervals']:
            if not 0<=start<end<=record['audio']['duration']:raise ValueError('Invalid proposed span')
            target=proposal_target(record,start,end,allow_machine=allow_machine)
            if target>=0:values.append((proposal_features(x,record['rows'],scores,start,end),target))
        identities.append(item['id'])
    if not values:raise ValueError('No gold, out-of-group proposals for '+split)
    return torch.stack([x for x,_ in values]),torch.tensor([y for _,y in values]),identities


def train(args):
    torch.set_num_threads(4);torch.manual_seed(args.seed);random.seed(args.seed)
    allow_machine=getattr(args,'allow_machine_reviews',False)
    proposal_bundle=json.loads(args.proposals.read_text())
    contracts={producer_contract(e) for e in proposal_bundle['episodes']}
    if len(contracts)!=1:raise ValueError('Verifier proposal encoder contracts differ')
    x,y,ids=examples(args.dataset,args.proposals,'train',allow_machine)
    vx,vy,vids=examples(args.dataset,args.proposals,'development',allow_machine)
    if y.unique().numel()!=2:raise ValueError('Need positive and negative training proposals')
    if vx.shape[1]!=x.shape[1]:raise ValueError('Verifier producer feature widths differ')
    width=(x.shape[1]-8)//3;model=SpanVerifier(width)
    optimizer=torch.optim.AdamW(model.parameters(),lr=1e-4)
    config={'schema':1,'encoder_contract':next(iter(contracts)),'label_basis':'model_consensus' if allow_machine else 'audio_gold','seed':args.seed,'epochs':args.epochs,'proposals':digest(args.proposals),
            'train':ids,'development':vids,'width':width,
            'train_groups':sorted({load(args.dataset/'records'/f'{i}.json')['group'] for i in ids}),
            'development_groups':sorted({load(args.dataset/'records'/f'{i}.json')['group'] for i in vids}),
            'code':{p.name:digest(p) for p in [Path(__file__),Path(__file__).with_name('learning.py')]}}
    args.output.mkdir(parents=True,exist_ok=True)
    manifest=args.output/'manifest.json'
    if manifest.exists() and json.loads(manifest.read_text())!=config:raise ValueError('Changed verifier run inputs')
    atomic_json(manifest,config)
    start=0;best=float('inf');last=args.output/'last.pt'
    if last.exists():
        state=torch.load(last,map_location='cpu',weights_only=False)
        if state.get('manifest')!=canonical_hash(config):raise ValueError('Changed verifier checkpoint manifest')
        model.load_state_dict(state['model']);optimizer.load_state_dict(state['optimizer'])
        torch.set_rng_state(state['rng']);start=state['epoch']+1;best=state['best']
    for epoch in range(start,args.epochs):
        model.train()
        order=torch.randperm(len(x))
        for batch in order.split(32):
            optimizer.zero_grad();loss=F.binary_cross_entropy_with_logits(model(x[batch]),y[batch])
            loss.backward();torch.nn.utils.clip_grad_norm_(model.parameters(),1.);optimizer.step()
        model.eval()
        with torch.no_grad():value=F.binary_cross_entropy_with_logits(model(vx),vy).item()
        improved=value<best;best=min(value,best)
        state={'model':model.state_dict(),'optimizer':optimizer.state_dict(),'epoch':epoch,'best':best,'rng':torch.get_rng_state(),'manifest':canonical_hash(config)}
        for name in (['last.pt','best.pt'] if improved else ['last.pt']):
            tmp=args.output/(name+'.tmp');torch.save(state,tmp);tmp.replace(args.output/name)
        atomic_json(args.output/'status.json',{'epoch':epoch,'development_bce':value,'release_eligible':False})
    atomic_json(args.output/'COMPLETE.json',{'best_development_bce':best,'release_eligible':False})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--dataset',type=Path,default=DEFAULT);p.add_argument('--proposals',type=Path,required=True)
    p.add_argument('--output',type=Path,required=True);p.add_argument('--seed',type=int,default=17)
    p.add_argument('--allow-machine-reviews',action='store_true')
    p.add_argument('--epochs',type=int,default=20);train(p.parse_args())
