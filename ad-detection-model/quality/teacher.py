"""Export train-only teacher ensemble logits with asset and model provenance."""
import argparse,json
from pathlib import Path
import torch
from transformers import AutoModel,AutoTokenizer
from .dataset import DEFAULT,ROOT
from .schema import load,digest,canonical_hash,atomic_json,check_splits
from .train import embeddings_for,EpisodeHead,episode_outputs,time_features
from .audio import extract


def produce(args):
    records=[load(p) for p in (args.dataset/'records').glob('*.json')];check_splits(records)
    records=[r for r in records if r['split']=='train']
    if not records:raise ValueError('No training episodes')
    for r in records:load(args.dataset/'records'/f"{r['id']}.json",require_gold=True,verify_files=True)
    manifests=[json.loads((run/'manifest.json').read_text()) for run in args.runs]
    for manifest in manifests:
        if manifest.get('used_splits')!=['train']:raise ValueError('Teachers must fit/select using training data only')
    identity={'schema':1,'used_splits':['train'],'gold':False,'teacher_generated':True,
        'models':{str(run.resolve()):{'checkpoint':digest(run/'best.pt'),'manifest':digest(run/'manifest.json')} for run in args.runs},
        'records':{r['id']:canonical_hash(r) for r in records},'code_sha256':digest(Path(__file__))}
    args.output.mkdir(parents=True,exist_ok=True);path=args.output/'manifest.json'
    if path.exists() and json.loads(path.read_text())!=identity:raise ValueError('Changed teacher inputs')
    atomic_json(path,identity)
    device=torch.device(args.device);torch.set_num_threads(4)
    # Each member is loaded separately; summed CPU logits bound ensemble memory.
    sums={r['id']:(torch.zeros(len(r['rows'])),torch.zeros(len(r['rows']),2)) for r in records}
    with torch.no_grad():
        for run,manifest in zip(args.runs,manifests):
            state=torch.load(run/'best.pt',map_location='cpu',weights_only=False)
            if state['manifest']!=canonical_hash(manifest):raise ValueError('Teacher checkpoint manifest mismatch')
            backbone=Path(manifest['backbone_path'])
            encoder=AutoModel.from_pretrained(backbone,local_files_only=True,attn_implementation='eager').to(device).eval()
            encoder.load_state_dict(state['encoder']);tokenizer=AutoTokenizer.from_pretrained(backbone,local_files_only=True)
            head=EpisodeHead(manifest['mode'],width=encoder.config.hidden_size+(8 if manifest.get('audio') else 0)).to(device).eval()
            head.load_state_dict(state['head'])
            for r in records:
                x=embeddings_for(encoder,tokenizer,r['rows'],manifest['window'],manifest['stride'])
                if manifest.get('audio'):
                    values=extract(r,args.output/'audio'/f"{r['id']}.json")
                    x=torch.cat((x,torch.tensor(values['features'],dtype=x.dtype,device=device)),dim=-1)
                timing=time_features([{'start_seconds':v['start'],'end_seconds':v['end'],'text':v['text']} for v in r['rows']],r['audio']['duration']).to(device)
                ad,_,boundary=episode_outputs(head,x,timing)
                sums[r['id']][0].add_(ad[0].cpu()/len(args.runs));sums[r['id']][1].add_(boundary[0].cpu()/len(args.runs))
            del encoder,head
    for r in records:
        ad,boundary=sums[r['id']]
        if not torch.isfinite(ad).all() or not torch.isfinite(boundary).all():raise ValueError('Nonfinite teacher output')
        atomic_json(args.output/f"{r['id']}.json",{'audio_sha256':r['audio']['sha256'],
            'transcript_sha256':r['transcript']['sha256'],'record_sha256':canonical_hash(r),
            'teacher_manifest_sha256':canonical_hash(identity),'ad_logits':ad.tolist(),'boundary_logits':boundary.tolist(),
            'gold':False,'teacher_generated':True})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--dataset',type=Path,default=DEFAULT)
    p.add_argument('--runs',type=Path,nargs='+',required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--device',choices=['cpu','mps'],default='cpu');produce(p.parse_args())
