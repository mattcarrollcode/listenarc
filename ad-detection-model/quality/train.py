"""Resumable supervised boundary training with optional end-to-end encoder tuning.

Only signed, reviewed training/development records are fitted. No test inference,
network downloads, gold promotion or replacement of the shipped release occurs.
"""
import argparse
import json
import random
import sys
from pathlib import Path
import torch
from torch.utils.checkpoint import checkpoint
from transformers import AutoModel,AutoTokenizer
from .schema import load,check_splits,canonical_hash,atomic_json,digest
from .dataset import ROOT,DEFAULT
from .learning import gold_targets,supervised_loss
from .audio import extract
from .distill import validate_teacher,distillation_loss
sys.path.insert(0,str(ROOT/'ad-detection-model/training'))
from model import EpisodeHead,episode_outputs,time_features


def embeddings_for(encoder,tokenizer,rows,window=512,stride=384,training=False):
    ids=tokenizer([r['text'] for r in rows],add_special_tokens=False)['input_ids']
    tokens=[v for row in ids for v in row]
    mapping=[i for i,row in enumerate(ids) for _ in row]
    dev=next(encoder.parameters()).device
    width=encoder.config.hidden_size
    if not tokens:return next(encoder.parameters()).new_zeros(len(rows),width)
    capacity=window-tokenizer.num_special_tokens_to_add(pair=False)
    if not 0<stride<=capacity:raise ValueError('Window stride leaves token gaps')
    starts=list(range(0,len(tokens),stride))
    starts=[s for i,s in enumerate(starts) if i==0 or starts[i-1]+capacity<len(tokens)]
    coverage=torch.zeros(len(tokens),device=dev)
    for start in starts:coverage[start:start+capacity]+=1
    row_count=torch.tensor([max(1,len(row)) for row in ids],device=dev)
    pooled=next(encoder.parameters()).new_zeros(len(rows),width)
    for start in starts:
        chunk=tokens[start:start+capacity]
        prepared=tokenizer.prepare_for_model(chunk,add_special_tokens=True,
            return_special_tokens_mask=False,return_attention_mask=True)
        inputs=torch.tensor([prepared['input_ids']],device=dev)
        mask=torch.tensor([prepared['attention_mask']],device=dev)
        def encode(input_ids,attention_mask):
            return encoder(input_ids=input_ids,attention_mask=attention_mask).last_hidden_state
        hidden=checkpoint(encode,inputs,mask,use_reentrant=False) if training else encode(inputs,mask)
        layout=tokenizer.build_inputs_with_special_tokens([-123456789])
        offset=layout.index(-123456789)
        if len(prepared['input_ids'])!=len(chunk)+len(layout)-1:
            raise ValueError('Unsupported tokenizer special-token layout')
        values=hidden[0,offset:offset+len(chunk)]
        indices=torch.tensor(mapping[start:start+len(chunk)],device=dev)
        weights=coverage[start:start+len(chunk)]*row_count[indices]
        pooled=pooled.index_add(0,indices,values/weights[:,None])
    return pooled


def run(args):
    torch.set_num_threads(4);torch.manual_seed(args.seed);random.seed(args.seed)
    if args.epochs <= 0: raise ValueError('Epochs must be positive')
    paths=sorted((args.dataset/'records').glob('*.json'))
    # Metadata split audit first; no held-out content enters tokenization or fitting.
    records=[load(p) for p in paths];check_splits(records)
    internal=set(getattr(args,'internal_development_group',[]))
    used_splits={'train'} if internal else {'train','development'}
    fitting=[r for r in records if r['split'] in used_splits and r['review']['status'] in {'reviewed','adjudicated'}]
    fitting=[r for r in fitting if r['group'] not in args.exclude_group]
    train=[r for r in fitting if r['split']=='train' and r['group'] not in internal]
    devset=[r for r in fitting if (r['group'] in internal if internal else r['split']=='development')]
    if not train or not devset:raise ValueError('Need audio-reviewed train and independent development records; drafts/legacy are not gold.')
    for r in fitting:
        load(args.dataset/'records'/f"{r['id']}.json",verify_files=True,require_gold=True)
    config={'used_splits':sorted(used_splits),'internal_development_groups':sorted(internal),
            'seed':args.seed,'epochs':args.epochs,'fine_tune':args.fine_tune,'mode':args.mode,
            'window':args.window,'stride':args.stride, 'audio':args.audio,
            'teacher_files':{str(p.relative_to(args.teacher)):digest(p) for p in args.teacher.rglob('*.json')} if args.teacher else None,
            'backbone_path':str(args.backbone.resolve()),
            'train_groups':sorted({r['group'] for r in train}),
            'development_groups':sorted({r['group'] for r in devset}),
            'records':{r['id']:canonical_hash(r) for r in fitting},
            'backbone':{str(p.relative_to(args.backbone)):digest(p) for p in args.backbone.rglob('*') if p.is_file()},
            'code':{str(p.relative_to(ROOT)):digest(p) for p in [Path(__file__),Path(__file__).with_name('learning.py'),ROOT/'ad-detection-model/training/model.py']}}
    args.output.mkdir(parents=True,exist_ok=True)
    manifest=args.output/'manifest.json'
    if manifest.exists() and json.loads(manifest.read_text())!=config:raise ValueError('Run inputs changed; choose a new output directory')
    atomic_json(manifest,config)
    device=torch.device(args.device)
    tokenizer=AutoTokenizer.from_pretrained(args.backbone,local_files_only=True)
    encoder=AutoModel.from_pretrained(args.backbone,local_files_only=True,attn_implementation='eager').to(device)
    for p in encoder.parameters():p.requires_grad_(args.fine_tune)
    head=EpisodeHead(args.mode,width=encoder.config.hidden_size+(8 if args.audio else 0)).to(device)
    groups=[{'params':head.parameters(),'lr':1e-4}]
    if args.fine_tune:groups.append({'params':encoder.parameters(),'lr':2e-5})
    optimizer=torch.optim.AdamW(groups,weight_decay=.01)
    state_path=args.output/'last.pt';start_epoch=0;best=float('inf');resume_order=None;resume_cursor=0;resume_total=0.
    if state_path.exists():
        state=torch.load(state_path,map_location=device,weights_only=False)
        if state.get('manifest')!=canonical_hash(config):raise ValueError('Checkpoint inputs changed')
        head.load_state_dict(state['head']);encoder.load_state_dict(state['encoder']);optimizer.load_state_dict(state['optimizer'])
        complete=state.get('epoch_complete',True)
        start_epoch=state['epoch']+int(complete);best=state['best'];random.setstate(state['random']);torch.set_rng_state(state['rng'].cpu())
        if not complete:resume_order=state['order'];resume_cursor=state['cursor'];resume_total=state['training_loss_sum']
        if device.type=='mps' and state.get('mps_rng') is not None:torch.mps.set_rng_state(state['mps_rng'].cpu())
    def loss_for(record,training):
        rows=record['rows']
        x=embeddings_for(encoder,tokenizer,rows,args.window,args.stride,training and args.fine_tune)
        if args.audio:
            features=extract(record,args.output/'audio'/f"{record['id']}.json")
            x=torch.cat((x,torch.tensor(features['features'],dtype=x.dtype,device=device)),dim=-1)
        timing=time_features([{'text':r['text'],'start_seconds':r['start'],'end_seconds':r['end']} for r in rows],record['audio']['duration']).to(device)
        labels,boundaries=gold_targets(record)
        outputs=episode_outputs(head,x,timing)
        loss=supervised_loss(outputs,labels.to(device),boundaries.to(device))
        if training and args.teacher:
            teacher=validate_teacher(record,json.loads((args.teacher/'manifest.json').read_text()),
                json.loads((args.teacher/f"{record['id']}.json").read_text()))
            loss=loss+.2*distillation_loss(outputs,torch.tensor(teacher['ad_logits'],device=device),
                torch.tensor(teacher['boundary_logits'],device=device))
        return loss
    steps_this_invocation=0
    def checkpoint_state(epoch,order,cursor,total,complete):
        return {'head':head.state_dict(),'encoder':encoder.state_dict(),'optimizer':optimizer.state_dict(),
            'epoch':epoch,'epoch_complete':complete,'order':order,'cursor':cursor,'training_loss_sum':total,
            'best':best,'random':random.getstate(),'rng':torch.get_rng_state(),
            'mps_rng':torch.mps.get_rng_state() if device.type=='mps' else None,'manifest':canonical_hash(config)}
    def save_state(name,state):
        tmp=args.output/(name+'.tmp');torch.save(state,tmp);tmp.replace(args.output/name)
    indexed={r['id']:r for r in train}
    for epoch in range(start_epoch,args.epochs):
        head.train();encoder.train(args.fine_tune)
        order=resume_order or list(indexed)
        if resume_order is None:random.shuffle(order)
        total=resume_total;cursor=resume_cursor
        for index in range(cursor,len(order)):
            r=indexed[order[index]]
            optimizer.zero_grad();loss=loss_for(r,True)
            if not torch.isfinite(loss):raise ValueError('Nonfinite training loss')
            loss.backward();torch.nn.utils.clip_grad_norm_([p for g in optimizer.param_groups for p in g['params']],1.)
            optimizer.step();total+=loss.item();steps_this_invocation+=1
            save_state('last.pt',checkpoint_state(epoch,order,index+1,total,False))
            print(json.dumps({'epoch':epoch,'episode':index+1,'loss':loss.item()}),flush=True)
            if getattr(args,'stop_after_steps',None) and steps_this_invocation>=args.stop_after_steps:
                atomic_json(args.output/'status.json',{'epoch':epoch,'next_episode':index+1,'paused':True,'release_eligible':False})
                return
        head.eval();encoder.eval()
        with torch.no_grad():validation=sum(loss_for(r,False).item() for r in devset)/len(devset)
        improved=validation<best;best=min(best,validation)
        state=checkpoint_state(epoch,order,len(order),total,True)
        save_state('last.pt',state)
        if improved:save_state('best.pt',state)
        atomic_json(args.output/'status.json',{'epoch':epoch,'training_loss':total/len(train),'development_loss':validation,
                    'boundaries_trained':True,'gold_evaluation_passed':False})
        resume_order=None;resume_cursor=0;resume_total=0.
    atomic_json(args.output/'COMPLETE.json',{'best_development_loss':best,'checkpoint':'best.pt','release_eligible':False})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--dataset',type=Path,default=DEFAULT);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--backbone',type=Path,default=ROOT/'ad-detection-model/data/production-training/backbone')
    p.add_argument('--audio',action='store_true',help='Research ablation: eight measured acoustic features')
    p.add_argument('--teacher',type=Path,help='Train-only teacher logits with provenance manifest')
    p.add_argument('--fine-tune',action='store_true');p.add_argument('--mode',choices=['none','fraction','rich'],default='none')
    p.add_argument('--stop-after-steps',type=int,help='Pause durably after this many episode optimizer steps')
    p.add_argument('--epochs',type=int,default=8);p.add_argument('--seed',type=int,default=17)
    p.add_argument('--window',type=int,default=512);p.add_argument('--stride',type=int,default=384)
    p.add_argument('--device',choices=['cpu','mps'],default='cpu')
    p.add_argument('--internal-development-group',action='append',default=[],help='Teacher fitting: use these TRAIN groups for checkpoint selection, never the development split')
    p.add_argument('--exclude-group',action='append',default=[],help='Exclude group from fitting AND checkpoint selection for OOF proposals')
    run(p.parse_args())
