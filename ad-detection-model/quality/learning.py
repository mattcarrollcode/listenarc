"""Gold supervision and proposal verification. Unknown is never a negative."""
import math
import torch
from torch import nn
from torch.nn import functional as F
from .schema import PAID, validate, validate_supervision
from .metrics import seconds, intersect, subtract


def gold_targets(record, allow_machine=False):
    validate(record)
    review=record['review']
    if review['status'] == 'machine_reviewed':
        validate_supervision(record, allow_machine=allow_machine)
    elif review['status'] not in {'reviewed','adjudicated'} or not review.get('audio_reviewed') or not review.get('reviewers'):
        raise ValueError('Training gold requires signed audio review')
    spans=review['spans']; ranges=review['reviewed_ranges']
    ads=[[s['start'],s['end']] for s in spans if s['category'] in PAID]
    uncertain=[s.get(edge+'_uncertainty',[s[edge],s[edge]]) for s in spans for edge in ('start','end')]
    uncertain += [[s['start'],s['end']] for s in spans if s['category']=='ambiguous']
    certain=subtract(ranges,uncertain)
    labels=torch.full((len(record['rows']),),-1.,dtype=torch.float32)
    boundary=torch.full((len(record['rows']),2),-1.,dtype=torch.float32)
    for i,row in enumerate(record['rows']):
        span=[[row['start'],row['end']]]; duration=row['end']-row['start']
        if seconds(intersect(span,certain)) < duration-1e-6: continue
        overlap=seconds(intersect(span,ads))
        if overlap<1e-6:labels[i]=0
        elif overlap>=duration-1e-6:labels[i]=1
        # Rows straddling an ad edge do not receive invented class labels.
        boundary[i]=0
    for ad in (s for s in spans if s['category'] in PAID):
        for side,edge in enumerate(('start','end')):
            lo,hi=ad.get(edge+'_uncertainty',[ad[edge],ad[edge]])
            # Localization on the original observed row grid. Never claim word
            # accuracy for coarse rows. Uncertain candidates share a soft target.
            candidates=[i for i,r in enumerate(record['rows']) if lo<=r[edge]<=hi]
            if not candidates:
                distances=[abs(r[edge]-ad[edge]) for r in record['rows']]
                if not distances:continue
                candidates=[min(range(len(distances)),key=distances.__getitem__)]
            for i in candidates:
                r=record['rows'][i]
                if seconds(intersect([[r['start'],r['end']]],ranges))>0:
                    boundary[i,side]=1/len(candidates)
    return labels,boundary


def masked_bce(logits, targets, positive_weight=1.):
    mask=targets>=0
    safe=targets.clamp_min(0)
    loss=F.binary_cross_entropy_with_logits(logits,safe,reduction='none',
           pos_weight=logits.new_tensor(positive_weight))
    return (loss*mask).sum()/mask.sum().clamp_min(1)


def supervised_loss(outputs, labels, boundaries):
    ad,local,boundary=outputs
    ad=ad[0];local=local[0];boundary=boundary[0]
    classification=masked_bce(ad,labels)+.2*masked_bce(local,labels)
    localization=masked_bce(boundary,boundaries,positive_weight=10)
    known=(labels>=0).to(ad.dtype); positive=labels.clamp_min(0)
    probabilities=ad.sigmoid()*known
    # Segment overlap term only where positive gold exists. Negative-only
    # episodes still contribute BCE and are never dropped from supervised fitting.
    dice=(1-(2*(probabilities*positive).sum()+1)/(probabilities.sum()+positive.sum()+1))
    dice=dice*(positive.sum()>0)
    return classification+.5*localization+.2*dice


class SpanVerifier(nn.Module):
    """Pooled preceding/span/following context plus duration and score evidence."""
    def __init__(self,width=768):
        super().__init__()
        self.network=nn.Sequential(nn.Linear(width*3+8,256),nn.GELU(),nn.Dropout(.1),nn.Linear(256,1))
    def forward(self,features):return self.network(features).squeeze(-1)


def proposal_features(embeddings,rows,scores,start,end,context=60):
    def pooled(a,b):
        ids=[i for i,r in enumerate(rows) if max(a,r['start'])<min(b,r['end'])]
        return embeddings[ids].mean(0) if ids else embeddings.new_zeros(embeddings.shape[-1])
    indices=[i for i,r in enumerate(rows) if max(start,r['start'])<min(end,r['end'])]
    if not indices:raise ValueError('Proposal has no transcript evidence')
    p=scores[indices]
    numeric=torch.stack([p.mean(),p.min(),p.max(),p[0],p[-1],
        p.new_tensor(math.log1p(end-start)/10),p.new_tensor(len(indices)/100),p.new_tensor(context/120)])
    return torch.cat((pooled(max(0,start-context),start),pooled(start,end),pooled(end,end+context),numeric))


def proposal_target(record,start,end,allow_machine=False):
    """Judge skip purity; incomplete but genuine ads are not dialogue negatives.

    Boundary completeness is optimized by the boundary head and measured by
    complete-break recall. Teaching a safety verifier that clipped genuine ads
    are negatives makes it reject the very partial detections we need to extend.
    """
    validate_supervision(record,allow_machine=allow_machine)
    unknown=[[s['start'],s['end']] for s in record['review']['spans'] if s['category']=='ambiguous']
    unknown += [s.get(edge+'_uncertainty',[s[edge],s[edge]]) for s in record['review']['spans'] for edge in ('start','end')]
    if seconds(intersect([[start,end]],unknown))>0:return -1.
    ads=[[s['start'],s['end']] for s in record['review']['spans'] if s['category'] in PAID]
    matched=[a for a in ads if seconds(intersect([[start,end]],[a]))>0]
    if not matched:return 0.
    retained=seconds(intersect([[start,end]],matched))
    lost=(end-start)-retained
    return float(lost<=.5 and retained/(end-start)>=.95)
