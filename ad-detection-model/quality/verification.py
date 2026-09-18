"""Calibrated proposal verification shared by candidate selection and evaluation."""
import argparse
import copy
import json
from pathlib import Path
import torch
from .schema import digest,canonical_hash,atomic_json,load
from .dataset import DEFAULT
from .learning import SpanVerifier,proposal_features,proposal_target
from .calibration import fit
from .replay import calibrate
from .feature_contract import producer_contract


class Verifier:
    def __init__(self,artifact):
        self.artifact=Path(artifact)
        self.metadata=json.loads(self.artifact.read_text())
        run=Path(self.metadata['run'])
        if digest(run/'best.pt')!=self.metadata['checkpoint_sha256'] or digest(run/'manifest.json')!=self.metadata['manifest_sha256']:
            raise ValueError('Verifier weights or manifest changed')
        self.manifest=json.loads((run/'manifest.json').read_text())
        self.model=SpanVerifier(self.manifest['width']).eval()
        state=torch.load(run/'best.pt',map_location='cpu',weights_only=True)
        if state.get('manifest')!=canonical_hash(self.manifest):raise ValueError('Verifier checkpoint provenance mismatch')
        self.model.load_state_dict(state['model'])

    def scores(self,record,item,intervals,calibrated=True):
        if producer_contract(item)!=self.manifest['encoder_contract']:
            raise ValueError('Verifier/base-model encoder contract mismatch')
        if record['split'] in {'calibration','test'} and record['group'] in set(self.manifest['train_groups'])|set(self.manifest['development_groups']):
            raise ValueError('Verifier evaluation group leaked into fitting')
        if canonical_hash(record)!=item['record_sha256']:raise ValueError('Changed verifier record')
        path=Path(item['features'])
        if digest(path)!=item['features_sha256']:raise ValueError('Changed verifier features')
        cache=torch.load(path,map_location='cpu',weights_only=True)
        if cache['record_sha256']!=item['record_sha256']:raise ValueError('Verifier feature/record mismatch')
        if cache['embeddings'].shape[1]!=self.manifest['width']:raise ValueError('Verifier embedding contract mismatch')
        if not intervals:return []
        x=torch.stack([proposal_features(cache['embeddings'],record['rows'],cache['scores'],a,b) for a,b in intervals])
        with torch.no_grad():values=self.model(x).sigmoid().tolist()
        if calibrated:values=[calibrate(v,self.metadata['calibration']['knots']) for v in values]
        return values


def proposal_policy_for_verification(policy):
    proposal_policy=copy.deepcopy(policy)
    # Short real sponsorships must reach the contextual verifier. This only
    # disables the heuristic duration veto; content/gap/boundary stops remain.
    span=proposal_policy['decode'].setdefault('span',{})
    # Swift policy decoding requires all fields when span is supplied.
    defaults={'maxExpansionSeconds':60,'maxGapSeconds':2,'maxBridgeSeconds':2,
        'contentStopProbability':.15,'shortSpanSeconds':12,'shortSpanProbability':.995,
        'boundaryThreshold':.7,'verifierThreshold':.8}
    proposal_policy['decode']['span']={**defaults,**span,'shortSpanSeconds':0}
    return proposal_policy


def decode_verified(bundle,records,requests,policy,artifact=None,threshold=.8):
    from .candidate import decode
    if artifact is None:return decode(requests,policy)
    if not 0<=threshold<=1:raise ValueError('Invalid verifier threshold')
    proposal_policy=proposal_policy_for_verification(policy)
    values=decode(requests,proposal_policy)
    verifier=Verifier(artifact);items={e['id']:e for e in bundle['episodes']}
    for result in values:
        scores=verifier.scores(records[result['id']],items[result['id']],result['intervals'])
        result['verification']=[{'start':a,'end':b,'probability':p,'accepted':p>=threshold}
            for (a,b),p in zip(result['intervals'],scores)]
        result['rejected'] += [{'start':a,'end':b,'reason':'span:contextualVerification'}
            for (a,b),p in zip(result['intervals'],scores) if p<threshold]
        result['intervals']=[v for v,p in zip(result['intervals'],scores) if p>=threshold]
    return values


def calibrate_verifier(args):
    from .candidate import inputs,decode
    bundle,records,requests=inputs(args.dataset,args.predictions,args.calibration,'calibration',getattr(args,'allow_machine_reviews',False))
    manifest=json.loads((args.run/'manifest.json').read_text())
    metadata={'schema':1,'run':str(args.run.resolve()),'checkpoint_sha256':digest(args.run/'best.pt'),
        'manifest_sha256':digest(args.run/'manifest.json'),'calibration':{'method':'isotonic','knots':[[0,0],[1,1]]},
        'base_model_identity':bundle['identity']['model'],'release_eligible':False}
    # A temporary identity map is only an inference adapter while fitting;
    # the final artifact is written once, after both classes are verified.
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        path=Path(tmp)/'verifier.json';atomic_json(path,metadata);verifier=Verifier(path)
        policy=json.loads(args.policy.read_text())
        values=decode_verified(bundle,records,requests,policy,path,threshold=0)
        predictions=[];targets=[]
        for result in values:
            r=records[result['id']]
            for v in result['verification']:
                predictions.append(v['probability']);targets.append(proposal_target(r,v['start'],v['end'],allow_machine=getattr(args,'allow_machine_reviews',False)))
        mapping,fit_report=fit(predictions,targets)
    metadata.update(calibration=mapping,fit=fit_report,records={k:canonical_hash(v) for k,v in records.items()},
        proposal_policy_sha256=digest(args.policy),gold=all(r['review']['status']!='machine_reviewed' for r in records.values()),
        label_basis='model_consensus' if any(r['review']['status']=='machine_reviewed' for r in records.values()) else 'audio_gold')
    if args.output.exists():raise ValueError('Verifier artifact is immutable; use a new output path')
    atomic_json(args.output,metadata)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--dataset',type=Path,default=DEFAULT)
    for name in ('run','predictions','calibration','policy','output'):p.add_argument('--'+name,type=Path,required=True)
    p.add_argument('--allow-machine-reviews',action='store_true')
    calibrate_verifier(p.parse_args())
