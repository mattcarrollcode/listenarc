"""Train isolated leave-group-out producers and cache genuinely held-out verifier features."""
import argparse,json,subprocess,sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from .schema import load,canonical_hash,atomic_json


def run(args):
    records=[load(p) for p in sorted((args.dataset/'records').glob('*.json'))]
    groups={s:sorted({r['group'] for r in records if r['split']==s}) for s in ('train','development')}
    if args.folds<2 or any(len(v)<args.folds for v in groups.values()):raise ValueError('Need distinct fitting/selection groups in every fold')
    plan={'folds':args.folds,'seed':17,'records':{r['id']:canonical_hash(r) for r in records if r['split'] in groups},
        'held_out':[{s:v[i::args.folds] for s,v in groups.items()} for i in range(args.folds)]}
    path=args.output/'folds.json'
    if path.exists() and json.loads(path.read_text())!=plan:raise ValueError('OOF group plan changed')
    atomic_json(path,plan)
    def worker(index):
        held=plan['held_out'][index];folder=args.output/f'fold-{index}'
        flags=['--allow-machine-reviews'] if args.allow_machine_reviews else []
        training=[sys.executable,'-m','quality.train','--dataset',str(args.dataset),'--output',str(folder),
            '--device',args.device,'--epochs',str(args.epochs),'--embedding-cache',str(args.embedding_cache),*flags]
        if args.initial_head:training+=['--initial-head',str(args.initial_head)]
        for group in sorted(set(sum(held.values(),[]))):training+=['--exclude-group',group]
        with (args.output/f'fold-{index}.log').open('a') as log:
            subprocess.run(training,stdout=log,stderr=subprocess.STDOUT,check=True)
            outputs=[]
            for split,selected in held.items():
                command=[sys.executable,'-m','quality.predict','--dataset',str(args.dataset),'--run',str(folder),
                    '--split',split,'--output',str(folder/f'oof-{split}'),'--device',args.device,
                    '--embedding-cache',str(args.embedding_cache),'--oof']
                for group in selected:command+=['--group',group]
                subprocess.run(command,stdout=log,stderr=subprocess.STDOUT,check=True)
                outputs.append(str((folder/f'oof-{split}'/'predictions.json').resolve()))
        print(json.dumps({'completed_fold':index,'outputs':outputs}),flush=True)
        return outputs
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        outputs=sum(list(pool.map(worker,range(args.folds))),[])
    atomic_json(args.output/'COMPLETE.json',{'fold_plan_sha256':canonical_hash(plan),'predictions':outputs,'release_eligible':False})

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('dataset','output','embedding-cache'):p.add_argument('--'+name,type=Path,required=True)
    p.add_argument('--initial-head',type=Path);p.add_argument('--epochs',type=int,default=4)
    p.add_argument('--folds',type=int,default=3);p.add_argument('--workers',type=int,default=1)
    p.add_argument('--device',choices=['cpu','mps'],default='cpu');p.add_argument('--allow-machine-reviews',action='store_true')
    run(p.parse_args())
