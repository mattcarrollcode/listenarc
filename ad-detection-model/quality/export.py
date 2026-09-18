"""Export a gold boundary checkpoint as a schema-5 Core ML research bundle.

Conversion parity is not a quality/device release gate. This command never installs
or publishes a model, and exported configs remain experimental with gatePassed=false.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import sys
import numpy as np
import torch
from torch import nn
import coremltools as ct
from transformers import AutoModel,AutoTokenizer
from .dataset import ROOT
from .schema import digest,canonical_hash,atomic_json
from .verification import Verifier
sys.path.insert(0,str(ROOT/'ad-detection-model/training'))
from model import EpisodeHead
from export_model import TextEncoder


class BoundaryExport(nn.Module):
    def __init__(self,head):super().__init__();self.head=head
    def forward(self,embeddings,timing,mask):
        scores,_,boundaries=self.head(embeddings,timing,mask)
        return scores,boundaries[:,:,0],boundaries[:,:,1]


def package_hash(path):
    h=hashlib.sha256()
    for p in sorted(path.rglob('*')):
        if p.is_file():
            h.update(('/'+str(p.relative_to(path))).encode());h.update(b'\0')
            with p.open('rb') as f:
                for chunk in iter(lambda:f.read(1024*1024),b''):h.update(chunk)
            h.update(b'\0')
    return h.hexdigest()


def convert_head(head,width=768):
    wrapper=BoundaryExport(head).eval()
    inputs=(torch.randn(1,32,width),torch.zeros(1,32,24),torch.ones(1,32))
    with torch.no_grad():trace=torch.jit.trace(wrapper,inputs)
    rows=ct.RangeDim(lower_bound=1,upper_bound=2048,default=32)
    model=ct.convert(trace,inputs=[ct.TensorType(name='embeddings',shape=(1,rows,width)),
        ct.TensorType(name='timing',shape=(1,rows,24)),ct.TensorType(name='mask',shape=(1,rows))],
        outputs=[ct.TensorType(name=k) for k in ('scores','starts','ends')],
        minimum_deployment_target=ct.target.iOS18,compute_precision=ct.precision.FLOAT32,
        compute_units=ct.ComputeUnit.CPU_ONLY)
    return wrapper,model


def head_parity(wrapper,model,width=768):
    checks=[]
    for n in (1,7,32,128,1280,2048):
        torch.manual_seed(n);x=torch.randn(1,n,width);t=torch.rand(1,n,24);m=torch.ones(1,n)
        with torch.no_grad():expected=wrapper(x,t,m)
        actual=model.predict({'embeddings':x.numpy(),'timing':t.numpy(),'mask':m.numpy()})
        errors={k:float(np.max(np.abs(actual[k]-value.numpy()))) for k,value in zip(('scores','starts','ends'),expected)}
        checks.append({'rows':n,'maximum_logit_error':errors})
    return checks


def export_verifier(artifact,output):
    verifier=Verifier(artifact)
    width=verifier.manifest['width']
    if width!=768:raise ValueError('Phone verifier requires 768-wide text embeddings')
    model=verifier.model.eval();example=torch.randn(1,width*3+8)
    with torch.no_grad():trace=torch.jit.trace(model,example)
    converted=ct.convert(trace,inputs=[ct.TensorType(name='features',shape=(1,width*3+8))],
        outputs=[ct.TensorType(name='verification')],minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT32,compute_units=ct.ComputeUnit.CPU_ONLY)
    errors=[]
    for _ in range(20):
        x=torch.randn(1,width*3+8)
        with torch.no_grad():expected=model(x).numpy()
        actual=converted.predict({'features':x.numpy()})['verification']
        errors.append(float(np.max(np.abs(expected-actual))))
    if max(errors)>.002:raise ValueError('Verifier conversion parity failed')
    converted.save(str(output/'AdVerifier.mlpackage'))
    atomic_json(output/'verifier-component-parity.json',{'passed':True,'maximum_logit_error':max(errors),
        'artifact_sha256':digest(artifact),'release_eligible':False})
    return verifier.metadata['calibration']


def export(args):
    torch.set_num_threads(1);torch.backends.mha.set_fastpath_enabled(False);torch.manual_seed(17)
    checkpoint_sha=digest(args.run/'best.pt')
    manifest=json.loads((args.run/'manifest.json').read_text())
    candidate=json.loads(args.candidate.read_text());identity=candidate.pop('identity')
    calibration=json.loads(args.calibration.read_text())
    if canonical_hash(candidate)!=identity or candidate['model_identity']!=digest(args.run/'best.pt'):
        raise ValueError('Selected candidate/checkpoint mismatch')
    if digest(args.calibration)!=candidate['calibration_sha256']:raise ValueError('Calibration changed')
    if manifest.get('audio') or manifest['window']!=512 or manifest['stride']!=384:
        raise ValueError('Phone export currently requires text-only BERT 512/384; research audio/long-context need separate qualified adapters')
    state=torch.load(args.run/'best.pt',map_location='cpu',weights_only=False)
    if state['manifest']!=canonical_hash(manifest):raise ValueError('Checkpoint manifest mismatch')
    backbone=Path(manifest['backbone_path'])
    raw=AutoModel.from_pretrained(backbone,local_files_only=True,attn_implementation='eager')
    tokenizer=AutoTokenizer.from_pretrained(backbone,local_files_only=True)
    if raw.config.model_type!='bert' or raw.config.hidden_size!=768 or [tokenizer.pad_token_id,tokenizer.cls_token_id,tokenizer.sep_token_id]!=[0,101,102]:
        raise ValueError('Unsupported phone encoder/tokenizer contract')
    raw.load_state_dict(state['encoder']);encoder=TextEncoder(raw).eval()
    head=EpisodeHead(manifest['mode'],width=768).eval();head.load_state_dict(state['head'])
    # Never overwrite an export being used for parity or device qualification.
    args.output.mkdir(parents=True,exist_ok=False)
    ids=torch.tensor([[101]+[2023]*32+[102]+[0]*478],dtype=torch.int32);mask=(ids!=0).to(torch.int32)
    with torch.no_grad():trace=torch.jit.trace(encoder,(ids,mask))
    text_model=ct.convert(trace,inputs=[ct.TensorType(name='input_ids',shape=(1,512),dtype=np.int32),
        ct.TensorType(name='attention_mask',shape=(1,512),dtype=np.int32)],outputs=[ct.TensorType(name='hidden')],
        minimum_deployment_target=ct.target.iOS18,compute_precision=ct.precision.FLOAT32 if getattr(args,'encoder_precision','fp16')=='fp32' else ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.CPU_ONLY)
    wrapper,context_model=convert_head(head)
    text_model.save(str(args.output/'AdClassifier.mlpackage'))
    context_model.save(str(args.output/'AdEpisode.mlpackage'))
    with torch.no_grad():expected=encoder(ids,mask).numpy()
    actual=text_model.predict({'input_ids':ids.numpy(),'attention_mask':mask.numpy()})['hidden']
    text_error=float(np.max(np.abs(expected-actual)));checks=head_parity(wrapper,context_model)
    passed=text_error<.1 and all(max(c['maximum_logit_error'].values())<.002 for c in checks)
    atomic_json(args.output/'component-parity.json',{'candidate_identity':identity,'passed':passed,
        'component_only':True,'text_embedding_max_error':text_error,'head':checks,
        'encoder_precision':getattr(args,'encoder_precision','fp16'),
        'release_eligible':False,'missing':['Swift end-to-end transcript/interval parity','physical-device qualification','gold quality gates']})
    if not passed:raise ValueError('Component parity failed; incomplete research export retained for diagnosis')
    version=('model-reviewed-boundary-' if manifest.get('label_basis')=='model_consensus' else 'gold-boundary-')+identity[:16]
    config={'schemaVersion':5,'modelVersion':version,'experimental':True,'gatePassed':False,
        'labelBasis':manifest.get('label_basis','audio_gold'),
        'failedCriteria':['gold_quality','end_to_end_export_parity','physical_device','blind_joins'],
        'windowTokens':512,'strideTokens':384,'calibration':calibration['calibration']['ad'],
        'startCalibration':calibration['calibration']['start'],'endCalibration':calibration['calibration']['end'],
        'episodeModelSHA256':package_hash(args.output/'AdEpisode.mlpackage')}
    if candidate.get('verifier'):
        v=candidate['verifier'];artifact=Path(v['artifact'])
        if digest(artifact)!=v['sha256']:raise ValueError('Verifier artifact changed')
        config.update(verifierCalibration=export_verifier(artifact,args.output),
            verifierModelSHA256=package_hash(args.output/'AdVerifier.mlpackage'),verifierThreshold=v['threshold'])
    atomic_json(args.output/'config.json',config)
    policy=candidate['policy'];policy['policyVersion']=version;atomic_json(args.output/'engine-policy.json',policy)
    (args.output/'tokenizer').mkdir();shutil.copy2(backbone/'vocab.txt',args.output/'tokenizer/vocab.txt')
    atomic_json(args.output/'release.json',{'schemaVersion':1,'releaseID':version,
        'modelSHA256':package_hash(args.output/'AdClassifier.mlpackage'),'configSHA256':digest(args.output/'config.json'),
        'vocabularySHA256':digest(args.output/'tokenizer/vocab.txt'),'policySHA256':digest(args.output/'engine-policy.json')})
    atomic_json(args.output/'research-manifest.json',{'candidate_identity':identity,'checkpoint_sha256':checkpoint_sha,
        'files':{str(p.relative_to(args.output)):digest(p) for p in args.output.rglob('*') if p.is_file()},'release_eligible':False})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('run','candidate','calibration','output'):p.add_argument('--'+name,type=Path,required=True)
    p.add_argument('--encoder-precision',choices=['fp16','fp32'],default='fp16')
    export(p.parse_args())
