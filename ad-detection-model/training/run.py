"""Offline-first resumable BERT + whole-episode PU training.

Commands: setup (network for public pretrained weights only), cache, train.
Raw corpus and transcripts never leave this machine.
"""
import argparse
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import random
import time

import numpy as np
import torch
from transformers import AutoModel, AutoTokenizer
from model import EpisodeHead, episode_scores, pu_loss, time_features

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT/'data'/'production-training'
BACKBONE = 'google-bert/bert-base-uncased'
REVISION = '86b5e0934494bd15c9632b12f734a8a67f7235943'


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix+'.tmp')
    temp.write_text(json.dumps(value, indent=2, allow_nan=False)+'\n')
    temp.replace(path)


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix('.tmp')
    torch.save(value, temp)
    temp.replace(path)


def episodes(split):
    manifest = json.loads((ROOT/'data/training/latest.json').read_text())
    for tier in ('ready_pu', 'review_weak'):
        path = Path(manifest['path'])/f'{tier}-{split}.jsonl'
        if hashlib.sha256(path.read_bytes()).hexdigest() != manifest['files'][path.name]:
            raise ValueError('Dataset checksum changed')
        with path.open() as source:
            for line in source:
                e = json.loads(line)
                assert e['split'] == split and e['quality_tier'] == tier
                # User authorized existing-data weak fitting, not rewriting the
                # immutable prepared build or promoting these captures to gold.
                yield e


def device():
    return torch.device('mps' if torch.backends.mps.is_available() else 'cpu')


def load_features(episode):
    data = torch.load(WORK/'embeddings'/f"{episode['video_id']}.pt", weights_only=True)
    expected = hashlib.sha256((WORK/'backbone.json').read_bytes()).hexdigest()
    if (data['source_hash'] != expected or data['transcript_hash'] != episode['source_sha256']
            or data['split'] != episode['split'] or data['group_id'] != episode['group_id']):
        raise ValueError('Embedding provenance/split mismatch: '+episode['video_id'])
    return data


def setup():
    target = WORK/'backbone'
    tokenizer = AutoTokenizer.from_pretrained(BACKBONE, revision=REVISION, cache_dir=WORK/'hf')
    encoder = AutoModel.from_pretrained(BACKBONE, revision=REVISION, cache_dir=WORK/'hf', attn_implementation='eager')
    encoder.save_pretrained(target)
    tokenizer.save_pretrained(target)
    atomic_json(WORK/'backbone.json', {'repository': BACKBONE, 'revision': REVISION,
        'license': 'Apache-2.0', 'files': {p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in target.iterdir() if p.is_file()}})


def token_windows(rows, tokenizer):
    encoded = tokenizer([r['text'] for r in rows], add_special_tokens=False)['input_ids']
    tokens, mapping = [], []
    for i, ids in enumerate(encoded):
        tokens.extend(ids)
        mapping.extend([i]*len(ids))
    for start in range(0, len(tokens), 384):
        ids = tokens[start:start+510]
        actual = len(ids)
        yield start, [101]+ids+[102]+[0]*(510-actual), [1]*(actual+2)+[0]*(510-actual), mapping[start:start+510]
        if start+510 >= len(tokens):
            break


def cache():
    torch.set_num_threads(6)
    dev = device()
    tokenizer = AutoTokenizer.from_pretrained(WORK/'backbone', local_files_only=True)
    encoder = AutoModel.from_pretrained(WORK/'backbone', local_files_only=True, attn_implementation='eager').to(dev).eval()
    source_hash = hashlib.sha256((WORK/'backbone.json').read_bytes()).hexdigest()
    started = time.time()
    for split in ('train', 'validation', 'test'):
        for index, e in enumerate(episodes(split)):
            path = WORK/'embeddings'/f"{e['video_id']}.pt"
            if path.exists():
                old = torch.load(path, weights_only=True, map_location='cpu')
                if old['source_hash'] == source_hash and old['transcript_hash'] == e['source_sha256']:
                    continue
                raise ValueError('Stale embedding cache: '+str(path))
            windows = list(token_windows(e['rows'], tokenizer))
            # Average each TOKEN across overlapping windows before pooling rows.
            n_tokens = max((s+len(m) for s, _, _, m in windows), default=0)
            sums = torch.zeros(n_tokens, 768)
            counts = torch.zeros(n_tokens, 1)
            row_ids = torch.zeros(n_tokens, dtype=torch.long)
            with torch.inference_mode():
                for offset in range(0, len(windows), 8):
                    batch = windows[offset:offset+8]
                    hidden = encoder(input_ids=torch.tensor([w[1] for w in batch], device=dev),
                        attention_mask=torch.tensor([w[2] for w in batch], device=dev)).last_hidden_state.cpu()
                    for j, (s, _, _, mapping) in enumerate(batch):
                        sums[s:s+len(mapping)] += hidden[j, 1:len(mapping)+1]
                        counts[s:s+len(mapping)] += 1
                        row_ids[s:s+len(mapping)] = torch.tensor(mapping)
            sums /= counts.clamp_min(1)
            pooled = torch.zeros(len(e['rows']), 768)
            row_counts = torch.zeros(len(e['rows']), 1)
            pooled.index_add_(0, row_ids, sums)
            row_counts.index_add_(0, row_ids, torch.ones(n_tokens, 1))
            pooled /= row_counts.clamp_min(1)
            labels = torch.tensor([{'sponsor':2, 'weak_sponsor':1, 'unknown':0}[r['label']] for r in e['rows']])
            save(path, {'embeddings':pooled.half(), 'timing':time_features(e['rows'], e['duration']),
                'labels':labels, 'source_hash':source_hash, 'transcript_hash':e['source_sha256'],
                'split':split, 'group_id':e['group_id']})
            print(json.dumps({'stage':'cache','split':split,'episode':index+1,'id':e['video_id'],
                'rows':len(e['rows']),'windows':len(windows),'elapsed':round(time.time()-started), 'device':str(dev)}), flush=True)


def train(mode, prior, seed, epochs):
    torch.set_num_threads(6)
    torch.manual_seed(seed); random.seed(seed); np.random.seed(seed)
    # Tiny local heads are substantially faster on CPU than through dozens of
    # small Metal launches. Episode attention uses the accelerator.
    dev = torch.device('cpu') if mode == 'local' else device()
    model = EpisodeHead(mode).to(dev)
    optimizer = torch.optim.AdamW(model.parameters(), lr=1e-3, weight_decay=.01)
    run = WORK/'runs'/f'{mode}-p{prior}-s{seed}'
    checkpoint = run/'last.pt'
    train_episodes = {e['video_id']:e for e in episodes('train')}
    val_episodes = {e['video_id']:e for e in episodes('validation')}
    train_ids = list(train_episodes)
    val_ids = list(val_episodes)
    if (run/'COMPLETE.json').exists():
        old_manifest = json.loads((run/'manifest.json').read_text())
        if old_manifest['epochs'] != epochs:
            raise ValueError('Completed run configuration changed; use a new run ID')
        return
    start_epoch = 0; start_step = 0; best = float('inf'); stale = 0
    if checkpoint.exists():
        state = torch.load(checkpoint, map_location='cpu', weights_only=False)
        model.load_state_dict(state['model']); optimizer.load_state_dict(state['optimizer'])
        start_step = state.get('next_step', 0)
        start_epoch = state['epoch'] if start_step else state['epoch']+1
        best = state['best']; stale = state['stale']
        train_ids = state.get('order', train_ids)
        random.setstate(state['random']); torch.set_rng_state(state['rng'])
        if dev.type == 'mps' and state.get('mps_rng') is not None:
            torch.mps.set_rng_state(state['mps_rng'])
    atomic_json(run/'manifest.json', {'mode':mode,'prior':prior,'seed':seed,'epochs':epochs,
        'dataset':json.loads((ROOT/'data/training/latest.json').read_text())['build_id'],
        'backbone':json.loads((WORK/'backbone.json').read_text()),
        'dependencies':{p:importlib.metadata.version(p) for p in ['torch','transformers','numpy','coremltools']},
        'weak_policy':'existing-data-user-authorized-v2', 'device':str(dev),
        'limitations':['No independently reviewed negatives; validation PU risk is a proxy',
            'Frozen pretrained encoder in this head-training stage', 'Weak caption timing is not exact'],
        'code_sha256':{p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in Path(__file__).parent.glob('*.py')}})
    def snapshot(epoch, next_step=0):
        return {'model':model.state_dict(),'optimizer':optimizer.state_dict(),'epoch':epoch,
            'next_step':next_step, 'order':train_ids, 'best':best,'stale':stale,
            'random':random.getstate(),'rng':torch.get_rng_state(),
            'mps_rng':torch.mps.get_rng_state() if dev.type == 'mps' else None}
    for epoch in range(start_epoch, epochs):
        model.train()
        if not start_step: random.shuffle(train_ids)
        total = 0.; optimizer.zero_grad()
        for step, vid in enumerate(train_ids):
            if step < start_step: continue
            data = load_features(train_episodes[vid])
            x = data['embeddings'].float().to(dev); t = data['timing'].to(dev); y = data['labels'].to(dev)
            if random.random() < .25:
                t = t*0
            scores, local = episode_scores(model, x, t)
            loss = pu_loss(scores[0], y, prior) + .2*pu_loss(local[0], y, prior)
            if not torch.isfinite(loss):
                raise RuntimeError('Non-finite training loss')
            (loss/4).backward(); total += loss.item()
            if (step+1)%4 == 0 or step+1 == len(train_ids):
                fraction = (epoch+(step+1)/len(train_ids))/epochs
                scale = min(1., fraction/.1) if fraction <= .1 else max(0., (1-fraction)/.9)
                for group in optimizer.param_groups: group['lr'] = 1e-3*scale
                torch.nn.utils.clip_grad_norm_(model.parameters(), 1.)
                optimizer.step(); optimizer.zero_grad()
                if (step+1)%400 == 0: save(checkpoint, snapshot(epoch, step+1))
            if (step+1)%20 == 0:
                print(json.dumps({'stage':'train','run':run.name,'epoch':epoch,'step':step+1,'loss':total/(step+1)}), flush=True)
        model.eval(); losses = []
        with torch.inference_mode():
            for vid in val_ids:
                d = load_features(val_episodes[vid])
                scores, _ = episode_scores(model, d['embeddings'].float().to(dev), d['timing'].to(dev))
                losses.append(pu_loss(scores[0], d['labels'].to(dev), prior).item())
        value = float(np.mean(losses))
        improved = value < best
        stale = 0 if improved else stale+1; best = min(value, best)
        start_step = 0
        state = snapshot(epoch)
        if improved: save(run/'best.pt', state)
        save(checkpoint, state)
        atomic_json(run/'status.json', {'epoch':epoch,'validation_pu_risk':value,'best':best,'stale':stale})
        print(json.dumps({'stage':'epoch','run':run.name,'epoch':epoch,'validation_pu_risk':value}), flush=True)
        if stale >= 2: break
    atomic_json(run/'COMPLETE.json', {'best_validation_pu_risk':best,'checkpoint':'best.pt','not_gold_evaluation':True})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['setup','cache','train'])
    parser.add_argument('--mode', choices=['local','none','fraction','rich'], default='fraction')
    parser.add_argument('--prior', type=float, default=.05)
    parser.add_argument('--seed', type=int, default=17)
    parser.add_argument('--epochs', type=int, default=8)
    args = parser.parse_args()
    if args.command == 'setup': setup()
    elif args.command == 'cache': cache()
    else: train(args.mode, args.prior, args.seed, args.epochs)
