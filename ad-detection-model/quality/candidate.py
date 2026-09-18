"""Select a policy on development data, then evaluate one sealed candidate on test."""
import argparse
import copy
import itertools
import json
import math
from pathlib import Path
import subprocess
import tempfile
import torch
from .dataset import ROOT,DEFAULT
from .schema import load,canonical_hash,digest,atomic_json,check_splits,validate_supervision
from .replay import calibrate
from .metrics import score_episode,aggregate,report
from .verification import decode_verified
from .slices import DEFAULT_SPEC,evaluate as evaluate_slices

RUNNER=ROOT/'app/Packages/AdDetectionCore/.build/debug/ad-quality-replay'


def _record_basis(records):
    return 'model_consensus' if any(r['review']['status']=='machine_reviewed' for r in records.values()) else 'audio_gold'


def _combined_label_basis(records, calibration, verifier=None, producers=()):
    bases=[_record_basis(records),calibration.get('label_basis','audio_gold')]
    if verifier is not None:bases.append(verifier.get('label_basis','audio_gold'))
    bases.extend(producers)
    if any(v not in {'audio_gold','model_consensus'} for v in bases):
        raise ValueError('Unknown label provenance')
    return 'model_consensus' if 'model_consensus' in bases else 'audio_gold'


def _validate_prediction_episode(e, record, bundle):
    rows=len(record['rows'])
    if e.get('audio_sha256')!=record['audio']['sha256']:
        raise ValueError('Prediction audio changed')
    if e.get('producer_manifest') is None or e.get('producer_manifest_sha256') is None:
        raise ValueError('Prediction producer provenance missing')
    producer=Path(e['producer_manifest'])
    if digest(producer)!=e['producer_manifest_sha256']:
        raise ValueError('Prediction producer manifest changed')
    if bundle['identity'].get('manifest')!=e['producer_manifest_sha256']:
        raise ValueError('Prediction producer does not match bundle')
    if e.get('features') is None or e.get('features_sha256') is None:
        raise ValueError('Prediction feature provenance missing')
    features=Path(e['features'])
    if digest(features)!=e['features_sha256']:
        raise ValueError('Prediction features changed')
    try:
        cache=torch.load(features,map_location='cpu',weights_only=True)
    except Exception as exc:
        raise ValueError('Unreadable prediction features') from exc
    if cache.get('record_sha256')!=e['record_sha256']:
        raise ValueError('Prediction feature/record mismatch')
    for field,cache_field in (('probabilities','scores'),('starts','starts'),('ends','ends')):
        values=e.get(field)
        if not isinstance(values,list) or len(values)!=rows:
            raise ValueError('Prediction array length mismatch')
        if any(isinstance(v,bool) or not isinstance(v,(int,float)) or not math.isfinite(v) or not 0<=v<=1 for v in values):
            raise ValueError('Invalid prediction array')
        observed=cache.get(cache_field)
        if observed is None or len(observed)!=rows or observed.tolist()!=values:
            raise ValueError('Prediction array/cache mismatch')
    embeddings=cache.get('embeddings')
    if embeddings is None or len(embeddings)!=rows:
        raise ValueError('Prediction embedding/record mismatch')


def _producer_bases(bundle):
    return [json.loads(Path(e['producer_manifest']).read_text()).get('label_basis','audio_gold')
        for e in bundle['episodes']]


def inputs(dataset,predictions,calibration,split,allow_machine=False):
    bundle=json.loads(predictions.read_text());cal=json.loads(calibration.read_text())
    if not cal['gold'] and not (allow_machine and cal.get('label_basis')=='model_consensus'):
        raise ValueError('Model-reviewed calibration requires explicit research opt-in')
    if cal['model_identity']!=bundle['identity']['model']:raise ValueError('Calibration/model mismatch')
    if bundle['identity']['split']!=split:raise ValueError('Prediction split mismatch')
    all_records=[load(p) for p in (dataset/'records').glob('*.json')];check_splits(all_records)
    expected_calibration={r['id']:canonical_hash(r) for r in all_records if r['split']=='calibration'}
    if cal.get('records')!=expected_calibration:
        raise ValueError('Calibration records do not match dataset')
    records={r['id']:r for r in all_records if r['split']==split}
    if set(records)!={e['id'] for e in bundle['episodes']} or len(records)!=len(bundle['episodes']):
        raise ValueError('Evaluate every episode in the split exactly once, including empty predictions')
    requests=[]
    for e in bundle['episodes']:
        r=records[e['id']];load(dataset/'records'/f"{r['id']}.json",verify_files=True)
        validate_supervision(r,allow_machine=allow_machine)
        if canonical_hash(r)!=e['record_sha256']:raise ValueError('Reviewed record changed after prediction')
        _validate_prediction_episode(e,r,bundle)
        requests.append({'id':r['id'],'rows':r['rows'],'duration':r['audio']['duration'],'mode':'span',
            'probabilities':[calibrate(v,cal['calibration']['ad']['knots']) for v in e['probabilities']],
            'trained':{'starts':[calibrate(v,cal['calibration']['start']['knots']) for v in e['starts']],
                       'ends':[calibrate(v,cal['calibration']['end']['knots']) for v in e['ends']],
                       'verification':[]}})
    return bundle,records,requests


def decode(requests,policy):
    with tempfile.TemporaryDirectory() as tmp:
        path=Path(tmp)/'policy.json';atomic_json(path,policy)
        result=subprocess.run([str(RUNNER),str(path)],input='\n'.join(json.dumps(r) for r in requests)+'\n',
            capture_output=True,text=True,check=True)
    values=[json.loads(v) for v in result.stdout.splitlines()]
    if len(values)!=len(requests) or {v['id'] for v in values}!={v['id'] for v in requests}:
        raise ValueError('Missing or duplicate decoded predictions')
    return values


def select(args):
    bundle,records,requests=inputs(args.dataset,args.predictions,args.calibration,'development',getattr(args,'allow_machine_reviews',False))
    original=json.loads(args.policy.read_text());trials=[]
    verifier=getattr(args,'verifier',None)
    if verifier:
        metadata=json.loads(verifier.read_text())
        if not metadata.get('gold') and not (getattr(args,'allow_machine_reviews',False) and metadata.get('label_basis')=='model_consensus'):
            raise ValueError('Model-reviewed verifier requires research opt-in')
        if metadata['base_model_identity']!=bundle['identity']['model']:raise ValueError('Verifier/base-model calibration mismatch')
    for enter,stay,verification_threshold in itertools.product(args.enter,args.stay,
            getattr(args,'verifier_threshold',[.8]) if verifier else [.8]):
        if not 0<=stay<=enter<=1:continue
        policy=copy.deepcopy(original);policy['passthrough']=False
        policy['decode'].update(mode='span',enterThreshold=enter,stayThreshold=stay)
        values=decode_verified(bundle,records,requests,policy,verifier,verification_threshold)
        metrics=aggregate([score_episode(records[v['id']],v['intervals'],gold=records[v['id']]['review']['status']!='machine_reviewed') for v in values])
        feasible=(metrics['content_loss_rate'] is not None and metrics['content_loss_rate']<=.0005
                  and metrics['false_events_per_hour']<=.05)
        trials.append({'policy':policy,'verifier_threshold':verification_threshold,'summary':metrics,'within_development_content_budget':feasible})
    if not trials:raise ValueError('No valid threshold pairs')
    best=max(trials,key=lambda t:(t['within_development_content_budget'],
        t['summary']['complete_break_rate'] or 0,t['summary']['ad_time_recall'] or 0,
        -t['summary']['lost_content_seconds']))
    calibration=json.loads(args.calibration.read_text())
    candidate={'schema':1,'label_basis':_combined_label_basis(records,calibration,metadata if verifier else None,
        _producer_bases(bundle)),'model_identity':bundle['identity']['model'],
        'calibration_sha256':digest(args.calibration),'policy':best['policy'],
        'decoder_sha256':digest(RUNNER),'development_records':bundle['identity']['records'],
        'development_summary':best['summary'],'development_content_budget_passed':best['within_development_content_budget'],
        'slice_spec':json.loads(args.slice_spec.read_text()) if getattr(args,'slice_spec',None) else DEFAULT_SPEC,
        'release_eligible':False}
    if verifier:candidate['verifier']={'artifact':str(verifier.resolve()),'sha256':digest(verifier),'threshold':best['verifier_threshold']}
    candidate['identity']=canonical_hash(candidate)
    if args.output.exists() and json.loads(args.output.read_text())!=candidate:
        raise ValueError('Candidate is immutable; choose a new output path')
    atomic_json(args.output,candidate);atomic_json(args.output.with_suffix('.trials.json'),trials)


def evaluate(args):
    candidate=json.loads(args.candidate.read_text());identity=candidate.pop('identity')
    if canonical_hash(candidate)!=identity:raise ValueError('Candidate changed after selection')
    if digest(args.calibration)!=candidate['calibration_sha256'] or digest(RUNNER)!=candidate['decoder_sha256']:
        raise ValueError('Candidate calibration/decoder changed')
    bundle,records,requests=inputs(args.dataset,args.predictions,args.calibration,'test',getattr(args,'allow_machine_reviews',False))
    if bundle['identity']['model']!=candidate['model_identity']:raise ValueError('Candidate model changed')
    if bundle['identity'].get('candidate')!=identity:raise ValueError('Test inference was not sealed to this candidate')
    receipt=args.dataset/'sealed-evaluation-receipt.json'
    seal={'candidate_identity':identity,'records':{k:canonical_hash(v) for k,v in records.items()}}
    if receipt.exists() and json.loads(receipt.read_text())!=seal:raise ValueError('Test was already exposed; obtain a fresh holdout')
    atomic_json(receipt,seal)
    verification=candidate.get('verifier')
    artifact=Path(verification['artifact']) if verification else None
    if artifact and digest(artifact)!=verification['sha256']:raise ValueError('Verifier artifact changed')
    values=decode_verified(bundle,records,requests,candidate['policy'],artifact,verification['threshold'] if verification else .8)
    result=report([score_episode(records[v['id']],v['intervals'],gold=records[v['id']]['review']['status']!='machine_reviewed') for v in values])
    slices=evaluate_slices(records,{v['id']:v['intervals'] for v in values},candidate['slice_spec'])
    label_basis=_combined_label_basis(records,{'label_basis':candidate.get('label_basis','audio_gold')})
    result.update(gold=label_basis=='audio_gold',label_basis=label_basis,split='test',candidate_identity=identity,records=seal['records'],
        slice_gates_passed=slices['passed'],slices=slices,release_eligible=False)
    result['limitations'].append('Audio join, distribution slice, physical-device and export parity evidence still required.')
    atomic_json(args.output,result)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('action',choices=['select','evaluate'])
    p.add_argument('--dataset',type=Path,default=DEFAULT);p.add_argument('--predictions',type=Path,required=True)
    p.add_argument('--calibration',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--policy',type=Path,default=ROOT/'app/ListenArc/Resources/AdModel/engine-policy.json')
    p.add_argument('--allow-machine-reviews',action='store_true')
    p.add_argument('--slice-spec',type=Path)
    p.add_argument('--verifier',type=Path);p.add_argument('--verifier-threshold',type=float,nargs='+',default=[.5,.8,.95])
    p.add_argument('--candidate',type=Path);p.add_argument('--enter',type=float,nargs='+',default=[.7,.8,.9,.95])
    p.add_argument('--stay',type=float,nargs='+',default=[.2,.35,.5,.65])
    a=p.parse_args()
    if a.action=='evaluate' and a.candidate is None:p.error('evaluate requires --candidate')
    (select if a.action=='select' else evaluate)(a)
