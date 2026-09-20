"""Versioned, asset-bound annotation records; drafts never become gold implicitly."""
import hashlib
import json
import math
from pathlib import Path
import tempfile
import os

CATEGORIES = {'host_read', 'produced', 'sponsorship', 'self_promo', 'network_promo',
              'editorial', 'quoted_ad', 'ambiguous'}
PAID = {'host_read', 'produced', 'sponsorship'}
SPLITS = {'train', 'development', 'calibration', 'test', 'challenge'}


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def canonical_hash(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':'),
                                     allow_nan=False).encode()).hexdigest()


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=path.name, suffix='.tmp')
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(value, f, indent=2, allow_nan=False)
            f.write('\n')
        os.replace(name, path)
    finally:
        if os.path.exists(name): os.unlink(name)


def interval(value, duration):
    a, b = value
    if (isinstance(a, bool) or isinstance(b, bool) or not all(isinstance(x, (float, int))
        and math.isfinite(x) for x in (a, b)) or not 0 <= a < b <= duration):
        raise ValueError(f'Invalid interval {value} for duration {duration}')
    return float(a), float(b)


def validate(record, verify_files=False, require_gold=False):
    if record.get('schema') != 1 or not record.get('id') or not record.get('show'):
        raise ValueError('Missing schema, episode ID or show')
    # Review history and feature caches use this ID as one path component.
    identifier = record['id']
    if (not isinstance(identifier, str) or identifier in {'.', '..'}
            or any(c in identifier for c in ('/', '\\', '\0'))):
        raise ValueError('Episode ID must be a single safe path component')
    if record.get('split') not in SPLITS or not record.get('group'):
        raise ValueError('Missing valid split/group')
    audio = record['audio']
    duration = audio['duration']
    if isinstance(duration, bool) or not isinstance(duration, (float, int)) or not math.isfinite(duration) or duration <= 0:
        raise ValueError('Invalid audio duration')
    for asset in (audio, record['transcript']):
        if len(asset.get('sha256', '')) != 64 or any(c not in '0123456789abcdef' for c in asset['sha256']):
            raise ValueError('Missing asset SHA-256')
        if verify_files and digest(asset['path']) != asset['sha256']:
            raise ValueError('Asset changed: ' + asset['path'])
    previous = -1
    for row in record['rows']:
        a, b = interval((row['start'], row['end']), duration)
        if a < previous or not isinstance(row['text'], str):
            raise ValueError('Unordered/invalid transcript')
        previous = a
    review = record['review']
    if review.get('status') not in {'draft', 'reviewed', 'adjudicated', 'legacy', 'machine_reviewed'}:
        raise ValueError('Unknown review status')
    ids = set()
    previous = 0
    for span in sorted(review['spans'], key=lambda s: s['start']):
        a, b = interval((span['start'], span['end']), duration)
        if span['id'] in ids or a < previous or span['category'] not in CATEGORIES:
            raise ValueError('Duplicate, overlapping or invalid annotation')
        ids.add(span['id']); previous = b
        for edge in ('start', 'end'):
            bounds = span.get(edge + '_uncertainty', [span[edge], span[edge]])
            if (len(bounds) != 2 or not all(isinstance(v, (int, float)) and math.isfinite(v) for v in bounds)
                    or not 0 <= bounds[0] <= span[edge] <= bounds[1] <= duration):
                raise ValueError('Invalid boundary uncertainty')
    for region in review.get('reviewed_ranges', []): interval(region, duration)
    if require_gold:
        if review['status'] not in {'reviewed', 'adjudicated'} or not review.get('audio_reviewed'):
            raise ValueError('Audio-reviewed gold required: ' + record['id'])
        if not review.get('complete') or review.get('reviewed_ranges') != [[0, duration]]:
            raise ValueError('Complete-episode review required')
        reviewers = set(review.get('reviewers', [])) - {''}
        if not reviewers or (record['split'] in {'test', 'calibration', 'development'} and len(reviewers) < 2):
            raise ValueError('Independent second review required for evaluation')
        if any(s['category'] == 'ambiguous' for s in review['spans']):
            raise ValueError('Adjudicate ambiguous spans before gold evaluation')
    return record


def load(path, **kwargs):
    return validate(json.loads(Path(path).read_text()), **kwargs)


def check_splits(records):
    """Reject duplicate assets, related shows and declared campaign leakage."""
    owners = {}
    identifiers = set()
    for r in records:
        validate(r)
        if r['id'] in identifiers:
            raise ValueError('Duplicate episode ID: ' + r['id'])
        identifiers.add(r['id'])
        keys = [('audio', r['audio']['sha256']), ('text', r['transcript']['sha256']),
                ('group', r['group'])]
        keys += [('campaign', c) for c in r.get('campaigns', [])]
        for key in keys:
            if key in owners and owners[key] != r['split']:
                raise ValueError(f'Cross-split leakage: {key}')
            owners[key] = r['split']


def validate_supervision(record, allow_machine=False):
    if record['review']['status'] != 'machine_reviewed':
        return validate(record, require_gold=True)
    validate(record)
    review = record['review']
    if not allow_machine:
        raise ValueError('Model-reviewed labels require explicit research opt-in')
    provenance = review.get('model_reviews', [])
    if (review.get('basis') != 'transcript_only' or review.get('audio_reviewed') is not False
            or review.get('gold') is not False or review.get('complete') is not True
            or review.get('reviewed_ranges') != [[0, record['audio']['duration']]]
            or len({v.get('reviewer') for v in provenance}) < 2
            or any(not v.get('model') or len(v.get('sha256','')) != 64 for v in provenance)):
        raise ValueError('Missing independent model review provenance')
    return record
