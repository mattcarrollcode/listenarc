"""Compare cached real app predictions against model reviews without gold claims."""
import argparse,copy,json
from pathlib import Path
from .schema import load,atomic_json,canonical_hash
from .machine_review import validate_review
from .metrics import score_episode,report


def individual_record(record, review):
    validate_review(record, review)
    result=copy.deepcopy(record)
    result['review']['spans']=[{'id':f"review-{i}",'break_id':f"review-{i}",
        **{k:s[k] for k in ('start','end','category','note')}} for i,s in enumerate(review['spans'])]
    # Individual pass remains model-reviewed, including unknown ASR gaps.
    result['review']['reviewers']=[review['reviewer']]
    return result


def evaluate(args):
    records=[load(p,verify_files=True) for p in sorted((args.dataset/'records').glob('*.json'))]
    records=[r for r in records if r['split'] in args.splits]
    if any(r['split']=='test' for r in records):raise ValueError('Use sealed candidate evaluation for test')
    predictions=json.loads(args.predictions.read_text())
    modes=sorted({v['mode'] for v in predictions});output={}
    for mode in modes:
        values={v['id']:v['intervals'] for v in predictions if v['mode']==mode}
        if not {r['id'] for r in records}<=set(values):raise ValueError('Missing episode predictions')
        def measured(selected):
            result=report([score_episode(r,values[r['id']],gold=False) for r in selected])
            result.update(gold=False,label_basis='model_transcript_review',release_eligible=False)
            return result
        output[mode]={'consensus':measured(records),'individual_reviews':{}}
        for folder in args.reviews:
            selected=[individual_record(r,json.loads((folder/f"{r['id']}.json").read_text())) for r in records]
            output[mode]['individual_reviews'][folder.name]=measured(selected)
    result={'schema':1,'splits':args.splits,'records':{r['id']:canonical_hash(r) for r in records},
        'gold':False,'release_eligible':False,'modes':output,
        'limitations':['Model-family reviewer errors can correlate.','No human audio or audible-join review.',
            'Untranscribed gaps and unresolved labels are excluded, with excluded seconds reported.',
            'Individual-review scores retain disagreement sensitivity; consensus alone is insufficient.']}
    atomic_json(args.output,result)
    print(json.dumps({m:v['consensus']['summary'] for m,v in output.items()},indent=2))

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('dataset','predictions','output'):p.add_argument('--'+name,type=Path,required=True)
    p.add_argument('--reviews',type=Path,nargs='*',default=[])
    p.add_argument('--splits',nargs='+',choices=['train','development','calibration','challenge'],default=['development'])
    evaluate(p.parse_args())
