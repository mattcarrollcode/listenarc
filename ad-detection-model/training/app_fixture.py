"""Generate a Torch reference for the existing app sample, without using test data."""
import argparse
import json
from pathlib import Path
import numpy as np
import torch
from transformers import AutoModel, AutoTokenizer
from model import EpisodeHead, episode_scores, time_features
from run import ROOT, WORK, token_windows, atomic_json


def generate(run):
    torch.set_num_threads(1)
    manifest=json.loads((run/'manifest.json').read_text())
    head=EpisodeHead(manifest['mode']).eval()
    head.load_state_dict(torch.load(run/'best.pt',map_location='cpu',weights_only=False)['model'])
    tokenizer=AutoTokenizer.from_pretrained(WORK/'backbone',local_files_only=True)
    encoder=AutoModel.from_pretrained(WORK/'backbone',local_files_only=True,attn_implementation='eager').eval()
    source=ROOT.parent/'app/Tests/Resources/sample-episode.jsonl'
    original=[json.loads(line) for line in source.read_text().splitlines()][:64]
    rows=[{'start_seconds':r['start'],'end_seconds':r['end'],'text':r['text']} for r in original]
    windows=list(token_windows(rows,tokenizer))
    n=max(s+len(m) for s,_,_,m in windows)
    sums=torch.zeros(n,768); counts=torch.zeros(n,1); mapping=torch.zeros(n,dtype=torch.long)
    with torch.no_grad():
        for start,ids,mask,indices in windows:
            h=encoder(input_ids=torch.tensor([ids]),attention_mask=torch.tensor([mask])).last_hidden_state[0,1:len(indices)+1]
            sums[start:start+len(indices)]+=h; counts[start:start+len(indices)]+=1
            mapping[start:start+len(indices)]=torch.tensor(indices)
        pooled=torch.zeros(len(rows),768); row_counts=torch.zeros(len(rows),1)
        pooled.index_add_(0,mapping,sums/counts); row_counts.index_add_(0,mapping,torch.ones(n,1))
        raw=episode_scores(head,pooled/row_counts.clamp_min(1),time_features(rows,None))[0][0].sigmoid().numpy()
    knots=np.asarray(json.loads((run/'calibration.json').read_text())['knots'])
    probabilities=np.interp(raw,knots[:,0],knots[:,1])
    atomic_json(ROOT.parent/'app/Tests/Resources/episode-model-expected.json',
        {'source':'Torch reference, existing training-only app fixture','run':run.name,
         'lineCount':len(rows),'probabilities':probabilities.tolist(),'duration':None})


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__); parser.add_argument('run',type=Path)
    generate(parser.parse_args().run)
