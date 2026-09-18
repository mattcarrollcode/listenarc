"""Research-only boundary probe: existing YouTube cue-timed community spans, never RSS gold."""
import argparse,json,random,sys,time
from pathlib import Path
import torch
from .dataset import ROOT,DEFAULT
from .schema import digest,canonical_hash,atomic_json
from .learning import masked_bce
sys.path.insert(0,str(ROOT/'ad-detection-model/training'))
from run import episodes,load_features,WORK,save
from model import EpisodeHead,episode_outputs


def targets(e):
    rows=e['rows'];y=torch.full((len(rows),2),-1.);edges=[]
    for s in e['segments']:
        if s.get('category')!='sponsor' or s.get('actionType')!='skip':continue
        a,b=s['segment']
        if not 0<=a<b:continue
        inside=[i for i,r in enumerate(rows) if r['start_seconds']>=a and r['end_seconds']<=b]
        y[inside]=0
        for side,(edge,key) in enumerate(((a,'start_seconds'),(b,'end_seconds'))):
            nearest=min(range(len(rows)),key=lambda i:abs(rows[i][key]-edge))
            y[nearest,side]=1;edges.append((side,edge,key))
    return y,edges


def contexts(model,e,device):
    data=load_features(e);n=len(data['embeddings']);captured=[]
    hook=model.boundary.register_forward_pre_hook(lambda _,args:captured.append(args[0].detach().cpu()))
    try:
        with torch.no_grad():episode_outputs(model,data['embeddings'].float().to(device),data['timing'].to(device))
    finally:hook.remove()
    if n<=2048:return captured[0][0,:n]
    x=torch.zeros(n,256);counts=torch.zeros(n,1)
    for start,block in zip(range(0,n,896),captured):
        end=min(n,start+1024);x[start:end]+=block[0,256:256+end-start];counts[start:end]+=1
        if end==n:break
    if (counts==0).any():raise ValueError('Missing long-episode context')
    return x/counts


def proxy(head,data):
    losses=[];errors=[]
    with torch.no_grad():
        for e,x,y in data:
            logits=head(x);losses.append(masked_bce(logits,y,positive_weight=20).item())
            for side,edge,key in targets(e)[1]:
                ids=[i for i,r in enumerate(e['rows']) if abs(r[key]-edge)<=30]
                if ids:
                    chosen=ids[logits[ids,side].argmax().item()];errors.append(abs(e['rows'][chosen][key]-edge))
    return {'weak_boundary_bce':sum(losses)/len(losses),'oracle_30s_mean_error':sum(errors)/len(errors),
        'annotated_edges':len(errors),'not_complete_break_metrics':True}


def run(args):
    torch.set_num_threads(4);torch.manual_seed(args.seed);random.seed(args.seed)
    selected=json.loads((WORK/'selected.json').read_text());initial=WORK/'runs'/selected['run']/'best.pt'
    data={s:[e for e in episodes(s) if e['quality_tier']=='ready_pu' and e['rows']] for s in ('train','validation')}
    groups={k:{e['group_id'] for e in v} for k,v in data.items()}
    if groups['train']&groups['validation']:raise ValueError('Cross-split groups')
    manifest={'schema':1,'seed':args.seed,'epochs':args.epochs,'initial_checkpoint':digest(initial),
        'dataset_manifest':digest(ROOT/'ad-detection-model/data/training/latest.json'),
        'records':{e['video_id']:canonical_hash(e) for values in data.values() for e in values},
        'train_groups':sorted(groups['train']),'development_groups':sorted(groups['validation']),
        'code':{p.name:digest(p) for p in [Path(__file__),ROOT/'ad-detection-model/training/model.py']},
        'gold':False,'release_eligible':False,'supervision':'cue-timed YouTube community spans; not RSS audio gold',
        'unknown_policy':'masked; never negative','classifier':'frozen V6; only boundary linear probe fitted'}
    args.output.mkdir(parents=True,exist_ok=True);path=args.output/'manifest.json'
    if path.exists() and json.loads(path.read_text())!=manifest:raise ValueError('Changed probe inputs')
    atomic_json(path,manifest)
    state=torch.load(initial,map_location='cpu',weights_only=False);model=EpisodeHead('none').eval();model.load_state_dict(state['model'])
    device=torch.device(args.device);model.to(device);features={};started=time.monotonic()
    for split,values in data.items():
        features[split]=[]
        for index,e in enumerate(values):
            path=args.output/'contexts'/f"{e['video_id']}.pt";identity={'record':canonical_hash(e),'initial':manifest['initial_checkpoint']}
            if path.exists():
                cache=torch.load(path,weights_only=True)
                if cache['identity']!=identity:raise ValueError('Stale context cache')
                x=cache['x']
            else:x=contexts(model,e,device);save(path,{'identity':identity,'x':x})
            features[split].append((e,x,targets(e)[0]))
            print(json.dumps({'stage':'context','split':split,'episode':index+1,'total':len(values),'seconds':round(time.monotonic()-started,1)}),flush=True)
    head=model.boundary.cpu();optimizer=torch.optim.AdamW(head.parameters(),lr=1e-3,weight_decay=.01)
    best=float('inf');start=0;order=None;cursor=0;last=args.output/'last.pt'
    if last.exists():
        saved=torch.load(last,weights_only=False)
        if saved['manifest']!=canonical_hash(manifest):raise ValueError('Probe checkpoint changed')
        head.load_state_dict(saved['head']);optimizer.load_state_dict(saved['optimizer'])
        start=saved['epoch'];cursor=saved['cursor'];order=saved['order'];best=saved['best'];random.setstate(saved['random'])
    if not (args.output/'baseline.json').exists():atomic_json(args.output/'baseline.json',proxy(head,features['validation']))
    for epoch in range(start,args.epochs):
        if order is None:order=list(range(len(features['train'])));random.shuffle(order)
        for step in range(cursor,len(order)):
            _,x,y=features['train'][order[step]]
            optimizer.zero_grad();loss=masked_bce(head(x),y,positive_weight=20);loss.backward();optimizer.step()
            save(last,{'head':head.state_dict(),'optimizer':optimizer.state_dict(),'epoch':epoch,'cursor':step+1,'order':order,
                'best':best,'random':random.getstate(),'manifest':canonical_hash(manifest)})
        result=proxy(head,features['validation']);improved=result['weak_boundary_bce']<best;best=min(best,result['weak_boundary_bce'])
        if improved:
            state['model'].update({'boundary.weight':head.weight.detach().clone(),'boundary.bias':head.bias.detach().clone()})
            save(args.output/'best.pt',{'model':state['model'],'manifest':canonical_hash(manifest),'gold':False,'release_eligible':False})
            atomic_json(args.output/'best-validation.json',result)
        print(json.dumps({'stage':'epoch','epoch':epoch,**result}),flush=True)
        order=None;cursor=0
        save(last,{'head':head.state_dict(),'optimizer':optimizer.state_dict(),'epoch':epoch+1,'cursor':0,'order':None,
            'best':best,'random':random.getstate(),'manifest':canonical_hash(manifest)})
    atomic_json(args.output/'COMPLETE.json',{'gold':False,'release_eligible':False,'best_weak_boundary_bce':best,
        'seconds':time.monotonic()-started,'limitations':['No independently reviewed negatives','Oracle-window error is not playback accuracy','YouTube/RSS domain shift remains unmeasured']})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--output',type=Path,default=DEFAULT/'runs/weak-boundary-probe')
    p.add_argument('--epochs',type=int,default=20);p.add_argument('--seed',type=int,default=17);p.add_argument('--device',choices=['cpu','mps'],default='mps')
    run(p.parse_args())
