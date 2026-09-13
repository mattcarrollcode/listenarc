"""Existing-label proxy evaluation. No false-positive or real-world certification."""
import argparse
import hashlib
import json
from pathlib import Path
import numpy as np
import torch
from model import EpisodeHead, episode_scores
from run import WORK, episodes, device, atomic_json, load_features


def union(intervals):
    result = []
    for a,b in sorted((float(a),float(b)) for a,b in intervals if b > a):
        if result and a <= result[-1][1]: result[-1][1] = max(b, result[-1][1])
        else: result.append([a,b])
    return result


def duration(intervals):
    return sum(b-a for a,b in union(intervals))


def intersection(a,b):
    return duration((max(x,z),min(y,w)) for x,y in union(a) for z,w in union(b) if max(x,z)<min(y,w))


def evaluate(run, split):
    torch.set_num_threads(4)
    manifest = json.loads((run/'manifest.json').read_text())
    model = EpisodeHead(manifest['mode']).to(device()).eval()
    model.load_state_dict(torch.load(run/'best.pt',map_location='cpu',weights_only=False)['model'])
    all_scores, all_labels, details, timing_sources = [], [], [], []
    with torch.inference_mode():
        for episode in episodes(split):
            data = load_features(episode)
            logits, _ = episode_scores(model, data['embeddings'].float().to(device()), data['timing'].to(device()))
            scores = logits[0].sigmoid().cpu().numpy()
            labels = data['labels'].numpy()
            all_scores.extend(scores.tolist()); all_labels.extend((labels>0).tolist())
            timing_sources.extend([episode['timing_kind']]*len(scores))
            details.append({'video_id':episode['video_id'], 'group_id':episode['group_id'],
                'rows':len(scores),'annotated_positive_rows':int((labels>0).sum()),
                'source_timing':episode['timing_kind']})
    p = np.asarray(all_scores); y = np.asarray(all_labels,dtype=bool)
    thresholds=(.1,.2,.35,.5,.65,.8,.9,.95)
    if split=='test':
        development=json.loads((run/'validation-evaluation.json').read_text())
        thresholds=(development['selected_on_development_only']['threshold'],)
    def grid_for(scores, labels):
        grid=[]
        for threshold in thresholds:
            predicted=scores>=threshold
            tp=int((predicted & labels).sum()); flagged=int((predicted & ~labels).sum())
            recall=tp/max(1,int(labels.sum())); precision=tp/max(1,int(predicted.sum()))
            grid.append({'threshold':threshold,'annotated_positive_row_recall':recall,
                'unknown_row_flag_rate':flagged/max(1,int((~labels).sum())),
                'annotation_precision_proxy':precision,
                'annotation_f1_proxy':2*precision*recall/max(1e-12,precision+recall)})
        return grid
    grid=grid_for(p,y)
    sources=np.asarray(timing_sources)
    report = {'split':split,'run':run.name,'episodes':len(details),'rows':len(p),
        'checkpoint_sha256':hashlib.sha256((run/'best.pt').read_bytes()).hexdigest(),
        'grid':grid,'selected_on_development_only':max(grid,key=lambda g:g['annotation_f1_proxy']) if split=='validation' else None,
        'by_timing_source':{source:grid_for(p[sources==source],y[sources==source]) for source in sorted(set(timing_sources))},
        'limitations':['Unmarked rows are unknown, not verified non-ad.',
            'Annotation precision/F1 are incomplete-label proxies, not real-world precision/F1.',
            'Coarse captions do not support exact playback-boundary metrics.',
            'No claim that the 95% recall or 0.1% false-positive release targets are met.']}
    atomic_json(run/f'{split}-evaluation.json',report)
    np.savez_compressed(run/f'{split}-scores.npz',scores=p,annotated_positive=y)
    print(json.dumps(report),flush=True)
    return report


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run',type=Path)
    parser.add_argument('--split',choices=['validation','test'],default='validation')
    args=parser.parse_args()
    evaluate(args.run,args.split)
