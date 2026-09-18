"""End-to-end Python/Swift/Core ML boundary and final-interval parity on development audio."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
from .dataset import ROOT,DEFAULT
from .schema import digest,canonical_hash,atomic_json
from .candidate import inputs,decode,RUNNER
from .replay import calibrate
from .verification import Verifier,proposal_policy_for_verification


def build_runner(output):
    sources=ROOT/'app/ListenArc/Sources/AdModel'
    command=['swiftc','-O','-swift-version','6','-module-cache-path','/private/tmp/listenarc-swift-module-cache',
        str(ROOT/'app/Packages/AdDetectionCore/Sources/AdDetectionCore/DetectionTypes.swift'),
        *[str(sources/f) for f in ['WordPiece.swift','AdModelConfig.swift','AdModelAdapter.swift','AdModelDetector.swift','AdEpisodeAdapter.swift']],
        str(ROOT/'ad-detection-model/training/ParityMain.swift'),'-o',str(output)]
    subprocess.run(command,check=True,capture_output=True,text=True)


def run(args):
    candidate=json.loads(args.candidate.read_text());identity=candidate.pop('identity')
    if canonical_hash(candidate)!=identity or digest(RUNNER)!=candidate['decoder_sha256']:raise ValueError('Candidate or decoder changed')
    provenance=json.loads((args.export/'research-manifest.json').read_text())
    if provenance['candidate_identity']!=identity:raise ValueError('Export/candidate mismatch')
    for name,sha in provenance['files'].items():
        if digest(args.export/name)!=sha:raise ValueError('Export file changed: '+name)
    if digest(args.calibration)!=candidate['calibration_sha256']:raise ValueError('Calibration changed')
    split=getattr(args,'split','development')
    bundle,records,requests=inputs(args.dataset,args.predictions,args.calibration,split,getattr(args,'allow_machine_reviews',False))
    if bundle['identity']['model']!=candidate['model_identity']:raise ValueError('Prediction model mismatch')
    if split=='test':
        receipt=json.loads((args.dataset/'sealed-evaluation-receipt.json').read_text())
        if bundle['identity'].get('candidate')!=identity or receipt!={'candidate_identity':identity,'records':{k:canonical_hash(v) for k,v in records.items()}}:
            raise ValueError('Test parity requires the already sealed candidate and exact records')
    cal=json.loads(args.calibration.read_text())['calibration']
    swift_requests=[];checks=[]
    verification=candidate.get('verifier');verifier=None
    policy=candidate['policy']
    if verification:
        artifact=Path(verification['artifact'])
        if digest(artifact)!=verification['sha256']:raise ValueError('Verifier changed')
        verifier=Verifier(artifact);policy=proposal_policy_for_verification(policy)
    proposals={v['id']:v['intervals'] for v in decode(requests,policy)}
    verifier_scores={}

    with tempfile.TemporaryDirectory() as tmp:
        tmp=Path(tmp);runner=tmp/'parity';build_runner(runner);runner_sha=digest(runner)
        for expected in bundle['episodes']:
            record=records[expected['id']];path=tmp/'episode.json'
            payload={'lines':record['rows'],'duration':record['audio']['duration']}
            if verifier:payload['verificationSpans']=proposals[record['id']]
            atomic_json(path,payload)
            result=subprocess.run([str(runner),str(args.export),str(args.export/'tokenizer/vocab.txt'),str(path),'--boundary'],
                capture_output=True,text=True,check=True)
            actual=json.loads(result.stdout);errors={}
            for key in ('probabilities','starts','ends'):
                if len(actual[key])!=len(expected[key]):raise ValueError('Swift output shape mismatch')
                errors[key]=max((abs(a-b) for a,b in zip(actual[key],expected[key])),default=0)
            if verifier:
                expected_verification=verifier.scores(record,expected,proposals[record['id']])
                if len(actual['verification'])!=len(expected_verification):raise ValueError('Verifier output count mismatch')
                errors['verification']=max((abs(a-b) for a,b in zip(actual['verification'],expected_verification)),default=0)
                verifier_scores[record['id']]=(expected_verification,actual['verification'])
            checks.append({'id':record['id'],'maximum_probability_error':errors,'elapsed_seconds':actual['elapsed']})
            swift_requests.append({'id':record['id'],'rows':record['rows'],'duration':record['audio']['duration'],'mode':'span',
                'probabilities':[calibrate(v,cal['ad']['knots']) for v in actual['probabilities']],
                'trained':{'starts':[calibrate(v,cal['start']['knots']) for v in actual['starts']],
                           'ends':[calibrate(v,cal['end']['knots']) for v in actual['ends']],'verification':[]}})
    expected_intervals={v['id']:v['intervals'] for v in decode(requests,policy)}
    actual_intervals={v['id']:v['intervals'] for v in decode(swift_requests,policy)}
    for check in checks:
        left=expected_intervals[check['id']];right=actual_intervals[check['id']]
        check['intervals_match']=len(left)==len(right) and all(abs(a-c)<=.05 and abs(b-d)<=.05 for (a,b),(c,d) in zip(left,right))
        if verifier:
            check['intervals_match'] &= left==right
            expected_v,actual_v=verifier_scores[check['id']]
            # Proposal edges must agree before verifying matched spans.
            check['intervals_match'] &= all((a>=verification['threshold'])==(b>=verification['threshold']) for a,b in zip(expected_v,actual_v))
    passed=bool(checks) and all(max(c['maximum_probability_error'].values())<=.002 and c['intervals_match'] for c in checks)
    atomic_json(args.output,{'schema':1,'candidate_identity':identity,'passed':passed,
        'kind':'Swift CPU Core ML versus Python full transcript and decoded intervals',
        'runner_sha256':runner_sha,'export_manifest_sha256':digest(args.export/'research-manifest.json'),'checks':checks,'records':{k:canonical_hash(v) for k,v in records.items()},
        'physical_device':False,'release_eligible':False})
    if not passed:raise ValueError('End-to-end export parity failed')


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--dataset',type=Path,default=DEFAULT)
    p.add_argument('--allow-machine-reviews',action='store_true')
    p.add_argument('--split',choices=['development','test'],default='development')
    for name in ('export','candidate','calibration','predictions','output'):p.add_argument('--'+name,type=Path,required=True)
    run(p.parse_args())
