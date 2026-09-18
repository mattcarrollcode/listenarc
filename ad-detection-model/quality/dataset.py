"""Freeze a release and import local RSS audio/transcripts as review drafts."""
import argparse
import json
from pathlib import Path
import random
import shutil
from .schema import digest, canonical_hash, atomic_json, validate, check_splits

ROOT = Path(__file__).resolve().parents[2]
DEFAULT = ROOT/'ad-detection-model/data/quality'


def freeze(output):
    source = ROOT/'app/ListenArc/Resources'
    config = json.loads((source/'AdModel/admodel-config.json').read_text())
    files = [p for p in (source/'AdModel').rglob('*') if p.is_file()] + [source/'vocab.txt']
    hashes = {str(p.relative_to(source)):digest(p) for p in files}
    release_id = canonical_hash(hashes)
    target = output/'baselines'/release_id
    marker = target/'manifest.json'
    if marker.exists():
        old = json.loads(marker.read_text())
        for rel, sha in old['files'].items():
            if digest(target/rel) != sha: raise ValueError('Frozen baseline changed')
        return old
    for p in files:
        dest = target/p.relative_to(source)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(p, dest)
    manifest = {'schema':1, 'id':release_id, 'model':config['modelVersion'], 'files':hashes}
    atomic_json(marker, manifest)
    return manifest


def import_local(output, seed=17):
    bench = ROOT/'benchmarks'
    manifest = json.loads((bench/'data/top100/manifest.json').read_text())
    candidates = []; skipped = []
    for e in manifest['episodes']:
        audio = bench/e['audio']; transcript = bench/e['transcript']
        if not audio.is_file() or not transcript.is_file():
            skipped.append({'id':e['slug'], 'reason':'missing audio or transcript'}); continue
        candidates.append((e['slug'], e.get('show') or e.get('collectionName') or e['slug'],
                           e.get('artistName') or e.get('collectionId') or e['slug'], audio, transcript, None))
    legacy = json.loads((bench/'ground_truth/ads.json').read_text())
    for e in legacy['episodes']:
        folder = bench/'data/audio'/e['slug']
        meta = json.loads((folder/'meta.json').read_text())
        candidates.append((e['slug'], meta['show'], meta['show'], folder/'episode.mp3',
                           bench/'data/transcripts'/f"{e['slug']}.json", e))
    historical_shows = {show.casefold() for _,show,_,_,_,old in candidates if old}
    excluded_groups = {group for _,show,group,_,_,old in candidates if old or show.casefold() in historical_shows}
    groups = sorted({group for _,_,group,_,_,_ in candidates if group not in excluded_groups})
    random.Random(seed).shuffle(groups)
    splits = {g:('train' if i/len(groups)<.60 else 'development' if i/len(groups)<.75
                  else 'calibration' if i/len(groups)<.85 else 'test') for i,g in enumerate(groups)}
    records = []
    for slug, show, group, audio, transcript, old in candidates:
        raw = json.loads(transcript.read_text()); duration = raw['audioDurationSec']
        rows = [{k:r[k] for k in ('start','end','text','words') if k in r}
                for r in raw['segments'] if r['end'] > r['start']]
        if any(r['start'] < 0 or r['end'] > duration+.1 for r in rows):
            skipped.append({'id':slug,'reason':'ASR outside audio duration'}); continue
        clipped = sum(r['end']>duration for r in rows)
        for r in rows: r['end'] = min(r['end'],duration)
        categories = {'hostReadSponsor':'host_read','programmaticSpot':'produced',
                      'selfPromo':'self_promo','networkCrossPromo':'network_promo'}
        spans = [] if not old else [{'id':str(i), 'break_id':str(i), 'start':a['startSec'],
                 'end':a['endSec'], 'category':categories[a['category']]} for i,a in enumerate(old['ads'])]
        record = {'schema':1, 'id':slug, 'show':show, 'group':group,
            'split':'challenge' if group in excluded_groups else splits[group],
            'selection':'historical-development' if old else 'existing-chart-pool',
            'campaigns':[], 'audio':{'path':str(audio.resolve()), 'sha256':digest(audio),'duration':duration},
            'transcript':{'path':str(transcript.resolve()),'sha256':digest(transcript),
                'asr':'Apple SpeechAnalyzer historical benchmark', 'eof_clipped_rows':clipped},
            'rows':rows, 'review':{'status':'legacy' if old else 'draft', 'audio_reviewed':False,
                'complete':False, 'reviewed_ranges':[], 'reviewers':[], 'spans':spans},
            'limitations':['Existing top-chart convenience sample, not representative sampling.',
                           'Campaign grouping and independent audio review pending.']}
        validate(record)
        dest = output/'records'/f'{slug}.json'
        if dest.exists():
            existing = json.loads(dest.read_text())
            if existing['audio']['sha256'] != record['audio']['sha256'] or existing['transcript']['sha256'] != record['transcript']['sha256']:
                raise ValueError('Asset changed; use a new dataset directory: '+slug)
            record = existing
        else: atomic_json(dest, record)
        records.append(record)
    check_splits(records)
    summary = {'schema':1,'seed':seed,'episodes':len(records),
        'hours':sum(r['audio']['duration'] for r in records)/3600,
        'splits':{s:sum(r['split']==s for r in records) for s in ('train','development','calibration','test','challenge')},
        'reviewed_gold':sum(is_gold(r) for r in records),
        'skipped':skipped,'records':{r['id']:canonical_hash(r) for r in records}}
    atomic_json(output/'inventory.json',summary)
    return summary


def is_gold(record):
    try:validate(record,require_gold=True);return True
    except ValueError:return False


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('command',choices=['freeze','import-local','audit'])
    p.add_argument('--output',type=Path,default=DEFAULT)
    a=p.parse_args()
    if a.command=='freeze': result=freeze(a.output)
    elif a.command=='import-local': result=import_local(a.output)
    else:
        records=[validate(json.loads(f.read_text()),verify_files=True) for f in sorted((a.output/'records').glob('*.json'))]
        check_splits(records); result={'audited':len(records)}
    print(json.dumps({k:v for k,v in result.items() if k not in ('files','records')},indent=2))
