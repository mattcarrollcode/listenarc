"""Core ML component export and numerical parity. Never installs untested assets."""
import argparse
import hashlib
import json
from pathlib import Path
import numpy as np
import torch
from torch import nn
import coremltools as ct
from transformers import AutoModel
from model import EpisodeHead
from run import WORK, atomic_json


class TextEncoder(nn.Module):
    def __init__(self, encoder):
        super().__init__()
        self.encoder = encoder

    def forward(self, input_ids, attention_mask):
        hidden = self.encoder.embeddings(input_ids=input_ids)
        # Finite mask sentinel survives FP16 conversion; finfo(float32).min
        # overflows to -inf and Core ML can propagate NaNs through mask folding.
        extended = (1-attention_mask[:,None,None,:].float()) * -10000.
        return self.encoder.encoder(hidden, attention_mask=extended).last_hidden_state


class HeadExport(nn.Module):
    def __init__(self, head):
        super().__init__()
        self.head = head

    def forward(self, embeddings, timing, mask):
        scores, local, _ = self.head(embeddings, timing, mask)
        return scores


def convert(mode, checkpoint=None, precision='fp16'):
    torch.set_num_threads(1)
    torch.backends.mha.set_fastpath_enabled(False)
    torch.manual_seed(17)
    target = WORK/'exports'/('smoke-'+mode if checkpoint is None else checkpoint.parent.name)
    target.mkdir(parents=True, exist_ok=True)
    encoder = TextEncoder(AutoModel.from_pretrained(WORK/'backbone', local_files_only=True,
        attn_implementation='eager')).eval()
    ids = torch.tensor([[101]+[2023]*32+[102]+[0]*478], dtype=torch.int32)
    mask = (ids != 0).to(torch.int32)
    with torch.no_grad():
        trace = torch.jit.trace(encoder, (ids, mask))
    text_model = ct.convert(trace, inputs=[ct.TensorType(name='input_ids',shape=(1,512),dtype=np.int32),
        ct.TensorType(name='attention_mask',shape=(1,512),dtype=np.int32)],
        outputs=[ct.TensorType(name='hidden')], minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16 if precision=='fp16' else ct.precision.FLOAT32,
        compute_units=ct.ComputeUnit.CPU_ONLY)
    text_model.save(str(target/'AdClassifier.mlpackage'))
    head = EpisodeHead(mode).eval()
    if checkpoint:
        head.load_state_dict(torch.load(checkpoint, map_location='cpu', weights_only=False)['model'])
    wrapper = HeadExport(head).eval()
    x = torch.randn(1,32,768); timing = torch.zeros(1,32,24); rowmask = torch.ones(1,32)
    with torch.no_grad():
        traced_head = torch.jit.trace(wrapper, (x,timing,rowmask))
    rows = ct.RangeDim(lower_bound=1, upper_bound=2048, default=32)
    context_model = ct.convert(traced_head, inputs=[
        ct.TensorType(name='embeddings',shape=(1,rows,768)),
        ct.TensorType(name='timing',shape=(1,rows,24)),
        ct.TensorType(name='mask',shape=(1,rows))],
        outputs=[ct.TensorType(name='scores')],
        minimum_deployment_target=ct.target.iOS18, compute_precision=ct.precision.FLOAT32,
        compute_units=ct.ComputeUnit.CPU_ONLY)
    context_model.save(str(target/'AdEpisode.mlpackage'))
    with torch.no_grad(): text_expected = encoder(ids,mask).numpy()
    text_actual = text_model.predict({'input_ids':ids.numpy(), 'attention_mask':mask.numpy()})['hidden']
    text_error = float(np.max(np.abs(text_actual-text_expected)))
    print('text parity maximum error', text_error, flush=True)
    errors = []
    for n in (1, 7, 32, 128, 1280, 2048):
        torch.manual_seed(n)
        x = torch.randn(1,n,768); timing = torch.rand(1,n,24); rowmask = torch.ones(1,n)
        with torch.no_grad(): expected = wrapper(x,timing,rowmask)
        actual = context_model.predict({'embeddings':x.numpy(),'timing':timing.numpy(),'mask':rowmask.numpy()})
        error = float(np.max(np.abs(actual['scores']-expected.numpy())))
        errors.append({'rows':n,'maximum_probability_error':error})
        print('head parity', n, error, flush=True)
    passed = text_error < .1 and all(e['maximum_probability_error'] < .002 for e in errors)
    atomic_json(target/'parity.json', {'passed':passed,'text_maximum_embedding_error':text_error,
        'head':errors,'random_smoke_only':checkpoint is None,'mode':mode,
        'encoder_precision':precision,
        'artifact_files':{str(p.relative_to(target)):hashlib.sha256(p.read_bytes()).hexdigest()
            for package in (target/'AdClassifier.mlpackage',target/'AdEpisode.mlpackage')
            for p in package.rglob('*') if p.is_file()},
        'checkpoint_sha256':hashlib.sha256(checkpoint.read_bytes()).hexdigest() if checkpoint else None})
    if not passed: raise RuntimeError('Core ML parity failed')
    print(json.dumps({'export':str(target),'parity_passed':passed}), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mode',default='fraction')
    parser.add_argument('--checkpoint',type=Path)
    parser.add_argument('--precision',choices=['fp16','fp32'],default='fp16')
    args = parser.parse_args()
    convert(args.mode,args.checkpoint,args.precision)
