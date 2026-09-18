"""Whole-episode heads. No annotation-derived inputs; shared by training/export."""
import math
import torch
from torch import nn
from torch.nn import functional as F


def time_features(rows, duration):
    valid = duration is not None and math.isfinite(duration) and duration > 0
    result = []
    for i, row in enumerate(rows):
        t = row['start_seconds']
        p = min(1., max(0., t / duration)) if valid else 0.
        gap = min(120., max(0., t - rows[i-1]['start_seconds'])) if i else 0.
        end = row['end_seconds']
        result.append([p, float(valid), 1-p if valid else 0.,
            math.log1p(max(0., t))/10,
            math.log1p(max(0., duration-t))/10 if valid else 0.,
            math.log1p(duration)/10 if valid else 0.,
            *[abs(p-c) if valid else 0. for c in (0., .25, .5, .75, 1.)],
            *[math.exp(-32*(p-c/7)**2) if valid else 0. for c in range(8)],
            gap/120, float(i == 0), i/max(1, len(rows)-1),
            float(end is not None), min(120., max(0., end-t))/120 if end is not None else 0.])
    return torch.tensor(result, dtype=torch.float32).reshape(-1, 24)


class ContextBlock(nn.Module):
    """Explicit attention avoids fused PyTorch ops with shape-dependent exports."""
    def __init__(self):
        super().__init__()
        self.qkv = nn.Linear(256, 768)
        self.output = nn.Linear(256, 256)
        self.norm1 = nn.LayerNorm(256)
        self.norm2 = nn.LayerNorm(256)
        self.ff = nn.Sequential(nn.Linear(256,1024),nn.ReLU(),nn.Dropout(.1),nn.Linear(1024,256))
        self.dropout = nn.Dropout(.1)

    def forward(self, x, mask):
        q,k,v = self.qkv(x).chunk(3, dim=-1)
        q = q.reshape(1,-1,8,32).transpose(1,2)
        k = k.reshape(1,-1,8,32).transpose(1,2)
        v = v.reshape(1,-1,8,32).transpose(1,2)
        attention = torch.matmul(q,k.transpose(-1,-2)) / math.sqrt(32)
        attention = attention + (1-mask[:,None,None,:]) * -10000.
        weights = self.dropout(torch.softmax(attention,dim=-1))
        attended = torch.matmul(weights,v).transpose(1,2).reshape(1,-1,256)
        x = self.norm1(x+self.dropout(self.output(attended)))
        return self.norm2(x+self.dropout(self.ff(x)))


class EpisodeHead(nn.Module):
    def __init__(self, mode='fraction', width=768):
        super().__init__()
        self.mode = mode
        self.project = nn.Linear(width, 256)
        self.time = nn.Sequential(nn.Linear(24, 32), nn.GELU())
        self.fuse = nn.Linear(288, 256)
        self.layers = nn.ModuleList([ContextBlock() for _ in range(4)])
        self.ad = nn.Linear(256, 1)
        self.boundary = nn.Linear(256, 2)
        self.local = nn.Linear(width, 1)

    def forward(self, embeddings, timing, mask):
        local = self.local(embeddings).squeeze(-1)
        if self.mode == 'local':
            return local, local, embeddings.new_zeros(1, embeddings.shape[1], 2)
        if self.mode == 'none':
            timing = timing * 0
        elif self.mode == 'fraction':
            timing = torch.cat((timing[..., :2], timing[..., 2:] * 0), dim=-1)
        x = self.fuse(torch.cat((self.project(embeddings), self.time(timing)), dim=-1))
        # Sequence position is independent of wall-clock position and exists even
        # for the no-time ablation. Fixed sinusoidal encoding needs no fitted stats.
        positions = torch.arange(x.shape[1], device=x.device).float()
        frequencies = torch.exp(torch.arange(0, 256, 2, device=x.device).float() * (-math.log(10000.)/256))
        phase = positions[:, None] * frequencies[None, :]
        position = torch.stack((phase.sin(), phase.cos()), dim=-1).flatten(-2)
        x = x + position.unsqueeze(0)
        for layer in self.layers:
            x = layer(x, mask)
        return self.ad(x).squeeze(-1), local, self.boundary(x)


def summarize(values, bins=256):
    """Adaptive-average bins using gather/cumsum, including nondivisible MPS shapes."""
    n = len(values)
    indices = torch.arange(bins, device=values.device)
    starts = indices*n//bins
    ends = ((indices+1)*n+bins-1)//bins
    prefix = torch.cat((values.new_zeros(1, values.shape[1]), values.cumsum(0)),dim=0)
    return (prefix[ends]-prefix[starts])/(ends-starts)[:,None]


def episode_outputs(model, embeddings, timing):
    """Full coverage, bounded attention; overlap averaged with whole-episode summaries."""
    n = len(embeddings)
    def block(x, t):
        count = len(x)
        # A small set of shapes prevents Metal from compiling a new attention
        # graph for almost every transcript length. Masked padding is never a
        # training row and is removed before the loss/decoder sees the output.
        size = ((count+63)//64)*64
        padded_x = F.pad(x,(0,0,0,size-count))
        padded_t = F.pad(t,(0,0,0,size-count))
        mask = (torch.arange(size,device=x.device)<count).float()[None]
        return tuple(v[:,:count] for v in model(padded_x[None],padded_t[None],mask))
    if model.mode == 'local':
        return model(embeddings[None],timing[None],embeddings.new_ones(1,n))
    if n <= 2048:
        return block(embeddings,timing)
    summary = summarize(embeddings)
    summary_time = summarize(timing)
    sums = [embeddings.new_zeros(n), embeddings.new_zeros(n), embeddings.new_zeros(n, 2)]
    counts = embeddings.new_zeros(n)
    for start in range(0, n, 896):
        stop = min(n, start+1024)
        x = torch.cat((summary, embeddings[start:stop]))
        t = torch.cat((summary_time, timing[start:stop]))
        out = block(x,t)
        for target, values in zip(sums, out):
            target[start:stop] = target[start:stop] + values[0, 256:]
        counts[start:stop] += 1
        if stop == n:
            break
    return tuple((s/(counts[:,None] if s.ndim == 2 else counts))[None] for s in sums)


def episode_scores(model, embeddings, timing):
    """Compatibility path for V6: boundary outputs are not used by its decoder."""
    return episode_outputs(model, embeddings, timing)[:2]


def pu_loss(logits, labels, prior=.05, weak_weight=.25):
    """Nonnegative PU risk. Unknowns are a mixture, never supervised negatives.

    Weak positives contribute lower-weight positive risk and the PU correction;
    the selection bias of both sources remains a documented limitation.
    """
    # Full-length masked reductions avoid dynamic boolean-index shapes and
    # GPU->CPU synchronization for each positive/unlabeled selection.
    padding = (-logits.numel()) % 64
    logits = F.pad(logits,(0,padding))
    labels = F.pad(labels,(0,padding),value=-1)
    weights = torch.where(labels == 2, 1., torch.where(labels == 1, weak_weight, 0.))
    unknown = (labels == 0).to(logits.dtype)
    positive_count = weights.sum()
    unknown_count = unknown.sum()
    pos = (F.softplus(-logits)*weights).sum()/positive_count.clamp_min(1e-8)
    negative_losses = F.softplus(logits)
    pos_as_negative = (negative_losses*weights).sum()/positive_count.clamp_min(1e-8)
    unlabeled = (negative_losses*unknown).sum()/unknown_count.clamp_min(1)
    # Normalizing positive weights within an all-weak episode cancels their
    # common factor. Also weight that episode's PU risk, so browser-only
    # episodes genuinely have lower influence than exact-timed episodes.
    episode_weight = torch.where((labels == 2).any(), 1., weak_weight)
    eligible = ((positive_count > 0) & (unknown_count > 0)).to(logits.dtype)
    return eligible * episode_weight * (prior*pos + (unlabeled-prior*pos_as_negative).clamp_min(0))
