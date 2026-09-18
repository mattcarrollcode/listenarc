"""Replay actual Core ML scores through the production Swift engine; never fit on test."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import bisect
from .dataset import ROOT, DEFAULT
from .schema import load, digest, canonical_hash, atomic_json
from .metrics import score_episode, report


def calibrate(value, knots):
    i = bisect.bisect_left([p[0] for p in knots], value)
    if i == 0: return knots[0][1]
    if i == len(knots): return knots[-1][1]
    x0,y0=knots[i-1]; x1,y1=knots[i]
    return y0+(value-x0)/(x1-x0)*(y1-y0)


def infer(record, output):
    if record['split']=='test': raise ValueError('Use sealed evaluation for test inference; no development cache')
    return _infer(record,output)


def infer_sealed_baseline(record, output, candidate_path, receipt_path):
    """Score the fixed shipped baseline only after candidate/holdout sealing."""
    candidate=json.loads(candidate_path.read_text());identity=candidate.pop('identity')
    receipt=json.loads(receipt_path.read_text())
    if (canonical_hash(candidate)!=identity or receipt.get('candidate_identity')!=identity
            or record['split']!='test'
            or receipt.get('records',{}).get(record['id'])!=canonical_hash(record)):
        raise ValueError('Baseline requires the exact sealed candidate and test record')
    return _infer(record,output)


def _infer(record, output):
    runner=ROOT/'ad-detection-model/data/production-training/parity-runner'
    release=ROOT/'app/ListenArc/Resources/AdModel'
    vocab=ROOT/'app/ListenArc/Resources/vocab.txt'
    config=json.loads((release/'admodel-config.json').read_text())
    identity={'audio':record['audio']['sha256'],'transcript':record['transcript']['sha256'],
              'model':config['modelVersion'],'config':digest(release/'admodel-config.json'),
              'runner':digest(runner),'rows':canonical_hash(record['rows']),
              'weights':canonical_hash({str(p.relative_to(release)):digest(p) for p in release.rglob('*') if p.is_file()}),
              'vocabulary':digest(vocab)}
    dest=output/'scores'/f"{record['id']}.json"
    if dest.exists():
        old=json.loads(dest.read_text())
        if old['identity']==identity: return old
        raise ValueError('Stale scores; use a new experiment directory')
    with tempfile.TemporaryDirectory() as tmp:
        path=Path(tmp)/'input.json'
        atomic_json(path,{'lines':record['rows'],'duration':record['audio']['duration']})
        result=subprocess.run([str(runner),str(release),str(vocab),str(path)],capture_output=True,text=True,check=True)
        values=json.loads(result.stdout)
    knots=config['calibration']['knots']
    p=[calibrate(v,knots) for v in values['probabilities']]
    value={'identity':identity,'probabilities':p,'raw_probabilities':values['probabilities'],
           'elapsed':values['elapsed'],'runtime':'actual app Swift/Core ML CPU inference'}
    atomic_json(dest,value)
    return value


def replay(records, scores, policy, modes):
    runner=ROOT/'app/Packages/AdDetectionCore/.build/debug/ad-quality-replay'
    requests=[{'id':r['id'],'rows':r['rows'],'duration':r['audio']['duration'],
               'probabilities':scores[r['id']]['probabilities'],'mode':mode}
              for r in records for mode in modes]
    response=subprocess.run([str(runner),str(policy)],input='\n'.join(json.dumps(r) for r in requests)+'\n',
                            capture_output=True,text=True,check=True)
    results=[json.loads(line) for line in response.stdout.splitlines()]
    if len(results)!=len(requests): raise ValueError('Missing replay outputs')
    return results


def evaluate(records, predictions, mode, legacy=False):
    if legacy and any(r['split']!='challenge' or r['review']['status']!='legacy' for r in records):
        raise ValueError('Legacy evaluation accepts historical challenge labels only')
    indexed={r['id']:r for r in records}
    selected=[p for p in predictions if p['mode']==mode]
    if len(selected)!=len(indexed) or {p['id'] for p in selected}!=set(indexed):
        raise ValueError('Every evaluated episode needs exactly one prediction, including empty results')
    rows=[score_episode(indexed[p['id']],p['intervals'],gold=not legacy) for p in selected]
    result=report(rows)
    result['mode']=mode; result['gold']=not legacy
    if legacy: result['limitations'].append('Historical transcript-derived development labels, not independently reviewed gold.')
    return result


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--dataset',type=Path,default=DEFAULT)
    p.add_argument('--output',type=Path,default=DEFAULT/'experiments/v6-decoder-asset-bound')
    p.add_argument('--split',choices=['train','development','calibration','challenge'],default='challenge')
    p.add_argument('--policy',type=Path,default=ROOT/'app/ListenArc/Resources/AdModel/engine-policy.json')
    p.add_argument('--legacy',action='store_true')
    p.add_argument('--modes',nargs='+',default=['shipped','model','lexical','hysteresis','semiCRF','span'])
    a=p.parse_args()
    records=[load(f,verify_files=True) for f in sorted((a.dataset/'records').glob('*.json'))]
    records=[r for r in records if r['split']==a.split]
    if not records: raise ValueError('No records for split')
    scores={}
    for r in records:
        print('Scoring '+r['id'],flush=True); scores[r['id']]=infer(r,a.output)
    predictions=replay(records,scores,a.policy,a.modes)
    atomic_json(a.output/'predictions.json',{'policy_sha256':digest(a.policy),
        'decoder_sha256':digest(ROOT/'app/Packages/AdDetectionCore/.build/debug/ad-quality-replay'),
        'records':{r['id']:canonical_hash(r) for r in records},'predictions':predictions})
    if a.legacy or all(r['review']['status'] in {'reviewed','adjudicated'} for r in records):
        reports={mode:evaluate(records,predictions,mode,a.legacy) for mode in a.modes}
        atomic_json(a.output/'report.json',reports)
        print(json.dumps({m:r['summary'] for m,r in reports.items()},indent=2))
    else: print('Scores saved. Gold evaluation awaits reviewed audio labels.')
