"""Produce asset-bound scores and OOF verifier features from a trained boundary run."""
import argparse
import json
from pathlib import Path
import sys
import torch
from transformers import AutoModel,AutoTokenizer
from .dataset import ROOT,DEFAULT
from .schema import load,digest,canonical_hash,atomic_json,check_splits,validate_supervision
from .train import embeddings_for,embedding_identity
from .audio import extract
sys.path.insert(0,str(ROOT/'ad-detection-model/training'))
from model import EpisodeHead,episode_outputs,time_features


def predict(args):
    torch.set_num_threads(4)
    manifest_path=args.run/'manifest.json';manifest=json.loads(manifest_path.read_text())
    if args.split=='test' and not args.sealed_test:raise ValueError('Test predictions require explicit --sealed-test')
    identity={'model':digest(args.run/'best.pt'),'manifest':digest(manifest_path),'split':args.split}
    records=[load(p,verify_files=True) for p in sorted((args.dataset/'records').glob('*.json'))]
    check_splits(records)
    records=[r for r in records if r['split']==args.split and (not args.group or r['group'] in args.group)]
    if not records:raise ValueError('No selected records')
    identity['records']={r['id']:canonical_hash(r) for r in records}
    receipt=args.dataset/'sealed-test-receipt.json'
    if args.split=='test':
        if not args.candidate:raise ValueError('Seal an immutable selected --candidate before test inference')
        candidate=json.loads(args.candidate.read_text());candidate_id=candidate.pop('identity')
        if canonical_hash(candidate)!=candidate_id or candidate['model_identity']!=identity['model']:
            raise ValueError('Candidate/model mismatch')
        identity['candidate']=candidate_id
        for r in records:validate_supervision(r,allow_machine=getattr(args,'allow_machine_reviews',False))
        if receipt.exists() and json.loads(receipt.read_text())!=identity:raise ValueError('Test already exposed to another candidate; seal a new holdout')
        atomic_json(receipt,identity)
    backbone=Path(manifest['backbone_path'])
    state=torch.load(args.run/'best.pt',map_location='cpu',weights_only=False)
    if state['manifest']!=canonical_hash(manifest):raise ValueError('Checkpoint manifest mismatch')
    device=torch.device(getattr(args,'device','cpu'))
    encoder=AutoModel.from_pretrained(backbone,local_files_only=True,attn_implementation='eager').eval()
    encoder.load_state_dict(state['encoder']);encoder.to(device)
    tokenizer=AutoTokenizer.from_pretrained(backbone,local_files_only=True)
    head=EpisodeHead(manifest['mode'],width=encoder.config.hidden_size+(8 if manifest.get('audio') else 0)).eval();head.load_state_dict(state['head']);head.to(device)
    episodes=[]
    with torch.no_grad():
        for r in records:
            if (args.oof or args.split in {'calibration','test'}) and r['group'] in set(manifest['train_groups'])|set(manifest['development_groups']):
                raise ValueError('OOF group was used in training or model selection')
            cache_root=getattr(args,'embedding_cache',None)
            encoded_identity=embedding_identity({**manifest,'device':str(device)},r)
            encoded_path=cache_root/(encoded_identity+'.pt') if cache_root and not manifest['fine_tune'] else None
            if encoded_path and encoded_path.exists():
                encoded=torch.load(encoded_path,map_location=device,weights_only=True)
                if encoded['identity']!=encoded_identity:raise ValueError('Frozen encoder cache changed')
                x=encoded['embeddings']
            else:
                x=embeddings_for(encoder,tokenizer,r['rows'],manifest['window'],manifest['stride'])
                if encoded_path:
                    encoded_path.parent.mkdir(parents=True,exist_ok=True)
                    temporary=encoded_path.with_suffix('.tmp')
                    torch.save({'identity':encoded_identity,'embeddings':x.detach().cpu()},temporary)
                    temporary.replace(encoded_path)
            if manifest.get('audio'):
                features=extract(r,args.output/'audio'/f"{r['id']}.json")
                x=torch.cat((x,torch.tensor(features['features'],dtype=x.dtype,device=device)),dim=-1)
            timing=time_features([{'start_seconds':v['start'],'end_seconds':v['end'],'text':v['text']} for v in r['rows']],r['audio']['duration']).to(device)
            scores,_,boundaries=episode_outputs(head,x,timing)
            dest=args.output/(r['id']+'.pt');dest.parent.mkdir(parents=True,exist_ok=True)
            observed=torch.tensor([bool(ids) for ids in tokenizer([v['text'] for v in r['rows']],add_special_tokens=False)['input_ids']],device=device)
            cache={'record_sha256':canonical_hash(r),'embeddings':x,'scores':scores[0].sigmoid()*observed,
                   'starts':boundaries[0,:,0].sigmoid()*observed,'ends':boundaries[0,:,1].sigmoid()*observed}
            cache={k:v.cpu() if isinstance(v,torch.Tensor) else v for k,v in cache.items()}
            temp=dest.with_suffix('.tmp');torch.save(cache,temp);temp.replace(dest)
            episodes.append({'id':r['id'],'audio_sha256':r['audio']['sha256'],
                'record_sha256':canonical_hash(r),'producer_manifest':str(manifest_path.resolve()),
                'producer_manifest_sha256':digest(manifest_path),'features':str(dest.resolve()),
                'features_sha256':digest(dest),'probabilities':cache['scores'].tolist(),
                'starts':cache['starts'].tolist(),'ends':cache['ends'].tolist()})
    atomic_json(args.output/'predictions.json',{'schema':1,'identity':identity,'episodes':episodes,
        'calibrated':False,'boundaries_trained':True})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--dataset',type=Path,default=DEFAULT);p.add_argument('--run',type=Path,required=True)
    p.add_argument('--output',type=Path,required=True);p.add_argument('--split',choices=['train','development','calibration','test','challenge'],required=True)
    p.add_argument('--allow-machine-reviews',action='store_true')
    p.add_argument('--embedding-cache',type=Path)
    p.add_argument('--device',choices=['cpu','mps'],default='cpu')
    p.add_argument('--group',action='append',default=[])
    p.add_argument('--candidate',type=Path);p.add_argument('--oof',action='store_true');p.add_argument('--sealed-test',action='store_true');predict(p.parse_args())
