"""Offline, reproducible positive/unlabeled corpus preparation. No training/network."""
from __future__ import annotations
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
import shutil
import sqlite3
import time

from browser_queue import Bridge, digest
from collect import dump, validate_pair

UNRESOLVED = {'1MYxSLqMXFg','5P3Ib8kHLOk','FP30XiMeqIg','I1z1OGByyhw','WaHG8fXDt3M',
              '_Vusd3fkJKU','hs4lvbYJyUg','naUsB1EQS9U','pUa9GPiUI40','qtvFCWpMkW8','wKcbkiD4W_0'}
HARD_FLAGS = {'annotation_duration_mismatch','partial_capture','short_capture',
              'large_internal_timestamp_gap','sponsor_region_without_cue_start'}

def normalized(text):
    return ' '.join(re.findall(r"[a-z0-9]+", text.lower()))

def remove_unresolved(bridge):
    """Remove only the user-approved IDs; retain a recovery archive and tombstones."""
    db,root=bridge.db,bridge.root
    rows=[dict(r) for r in db.execute('SELECT * FROM browser_jobs WHERE artifact_path IS NULL')]
    excluded={r[0] for r in db.execute('SELECT video_id FROM browser_exclusions')}
    if not rows and UNRESOLVED<=excluded:
        return {'removed':sorted(UNRESOLVED),'archive':'excluded-unresolved','already_done':True}
    if {r['video_id'] for r in rows}!=UNRESOLVED:
        raise ValueError('Unresolved IDs changed; refuse to delete a different scope')
    if any(r['state'] not in {'blocked','unavailable'} for r in rows):
        raise ValueError('Expected only blocked/unavailable entries')
    archive=root/'excluded-unresolved'
    archive.mkdir(exist_ok=True)
    backup=archive/'state-before.sqlite'
    if not backup.exists():
        with sqlite3.connect(backup) as dest: db.backup(dest)
    dump(archive/'jobs.json',rows)
    # Move only explicitly resolved per-video artifacts. Historical manifests/logs
    # remain immutable; tombstones prevent snapshot replay from resurrecting jobs.
    moved=[]
    for vid in sorted(UNRESOLVED):
        for folder in ('sponsorblock','transcripts','browser-inbox','browser-transcripts'):
            path=root/folder/(vid+'.json')
            if path.exists():
                dest=archive/folder/path.name
                dest.parent.mkdir(exist_ok=True)
                if dest.exists() and dest.read_bytes()!=path.read_bytes():
                    raise ValueError('Recovery archive conflict: '+str(dest))
                shutil.move(str(path),str(dest));moved.append(str(path.relative_to(root)))
    with db:
        db.execute('UPDATE browser_batch SET stopped=1')
        for vid in sorted(UNRESOLVED):
            db.execute('INSERT OR REPLACE INTO browser_exclusions VALUES (?,?,?)',(vid,'user_requested_removal',time.time()))
            db.execute('DELETE FROM browser_checkpoints WHERE video_id=?',(vid,))
            db.execute('DELETE FROM browser_jobs WHERE video_id=?',(vid,))
            db.execute("UPDATE videos SET state='excluded_by_user' WHERE id=?",(vid,))
    result={'removed':sorted(UNRESOLVED),'moved_files':moved,'archive':str(archive)}
    dump(archive/'removal.json',result)
    return result

def label_rows(rows,segments):
    """No inferred negative labels or manufactured cue ends."""
    out=[]
    for r in rows:
        start,end=r['start_seconds'],r['end_seconds']
        label='unknown';evidence=None
        if end is not None:
            if end<=start: raise ValueError('invalid exact cue duration')
            # Strictly interior exact cues only; crossing boundaries is uncertain.
            if any(a<=start and end<=b for a,b in segments):
                label='sponsor';evidence='exact_cue_inside_annotation'
        elif any(a+10<=start<=b-10 for a,b in segments):
            label='weak_sponsor';evidence='coarse_start_inside_annotation_10s_margin'
        out.append({**r,'label':label,'label_evidence':evidence,
                    'supervised_negative':False,'boundary_target':None})
    return out

def read_episodes(bridge):
    episodes=[];root=bridge.root
    for row in bridge.db.execute('SELECT * FROM browser_jobs WHERE artifact_path IS NOT NULL ORDER BY video_id'):
        p=root/row['artifact_path'];a=json.loads(p.read_text());j=json.loads(row['job'])
        metadata=json.loads(bridge.db.execute('SELECT metadata FROM videos WHERE id=?',(row['video_id'],)).fetchone()[0])
        flags=set(a['warnings'])
        tier='quarantine' if flags&HARD_FLAGS else 'review_weak'
        episodes.append({'video_id':row['video_id'],'title':a['observed_title'],'duration':a['observed_duration'],
            'shows':j['shows'],'channel_id':metadata.get('channel_id'),'source_path':row['artifact_path'],
            'source_sha256':hashlib.sha256(p.read_bytes()).hexdigest(),'annotation_sha256':j['annotation_sha256'],
            'timing_kind':'display_start_seconds','track_label':a['track_label'],'quality_tier':tier,
            'warnings':sorted(flags),'segments':j['segments'],'rows':a['rows']})
    for row in bridge.db.execute("SELECT * FROM videos WHERE state='accepted' ORDER BY id"):
        p=root/row['pair_path'];a=json.loads(p.read_text())
        raw=json.loads((root/row['transcript']).read_text())
        _,reason=validate_pair(a['metadata'],a['sponsorblock']['eligible'],raw)
        if reason:raise ValueError('API validation failed: '+row['id']+': '+reason)
        episodes.append({'video_id':row['id'],'title':a['metadata']['title'],'duration':a['metadata']['duration'],
            'shows':a['shows'],'channel_id':a['metadata'].get('channel_id'),'source_path':row['pair_path'],
            'source_sha256':hashlib.sha256(p.read_bytes()).hexdigest(),'annotation_sha256':digest(a['sponsorblock']),
            'timing_kind':'exact_cue_intervals','track_label':a['caption_provenance'].get('language'),
            'quality_tier':'ready_pu','warnings':[],'segments':a['sponsorblock']['eligible'],
            'rows':[{'start_seconds':r['start'],'end_seconds':r['end'],'text':r['text']} for r in a['transcript']]})
    if len({e['video_id'] for e in episodes})!=len(episodes):raise ValueError('duplicate video ID')
    return sorted(episodes,key=lambda e:e['video_id'])

def group_splits(episodes):
    """Union shared shows/channels, exact duplicate text, repeated 24-word ad scripts."""
    parent={e['video_id']:e['video_id'] for e in episodes}
    def find(x):
        while parent[x]!=x:parent[x]=parent[parent[x]];x=parent[x]
        return x
    seen={}
    for e in episodes:
        vid=e['video_id']
        keys=['show:'+s['playlist'] for s in e['shows']]
        if e['channel_id']:keys.append('channel:'+e['channel_id'])
        keys.append('text:'+digest(normalized(' '.join(r['text'] for r in e['rows']))))
        for seg in e['segments']:
            a,b=seg['segment']
            words=normalized(' '.join(r['text'] for r in e['rows'] if a<=r['start_seconds']<b)).split()
            # Strong lexical overlap is conservative evidence of a repeated script.
            keys.extend('ad:'+digest(words[i:i+24]) for i in range(max(0,len(words)-23)))
        for key in keys:
            if key in seen:
                x,y=find(vid),find(seen[key]);parent[max(x,y)]=min(x,y)
            else:seen[key]=vid
    groups=defaultdict(list)
    for vid in parent:groups[find(vid)].append(vid)
    result={}
    for members in groups.values():
        gid=digest(sorted(members));bucket=int(gid[:8],16)%100
        split='train' if bucket<80 else 'validation' if bucket<90 else 'test'
        for vid in members:result[vid]=(gid,split)
    return result

def prepare(bridge):
    if not bridge.audit()['passed']:raise ValueError('Browser audit failed')
    episodes=read_episodes(bridge);splits=group_splits(episodes)
    policy={'schema':1,'split':'connected_show_channel_duplicate_24word_script_hash_80_10_10',
            'coarse_margin_seconds':10,'unmarked':'unknown','review_weak_training_enabled':False,
            'gold_evaluation':False,'negative_labels_available':False}
    manifest=[{'video_id':e['video_id'],'source_sha256':e['source_sha256'],'annotation_sha256':e['annotation_sha256'],
               'quality_tier':e['quality_tier'],'group_id':splits[e['video_id']][0],'split':splits[e['video_id']][1]} for e in episodes]
    build_id=digest({'policy':policy,'episodes':manifest})
    target=bridge.root/'training'/build_id
    if (target/'COMPLETE.json').exists():return json.loads((target/'COMPLETE.json').read_text())
    target.mkdir(parents=True,exist_ok=True)
    counts=Counter();labels=Counter();groups=Counter();files={};handles={}
    try:
        for e in episodes:
            gid,split=splits[e['video_id']];tier=e['quality_tier'];groups[gid]+=1
            name=tier+'-'+split+'.jsonl'
            if name not in handles:handles[name]=(target/(name+'.tmp')).open('w')
            rows=label_rows(e['rows'],[s['segment'] for s in e['segments']])
            labels.update(r['label'] for r in rows)
            record={**e,'schema_version':1,'rows':rows,'split':split,'group_id':gid,
                    'training_enabled':tier=='ready_pu' and split=='train',
                    'evaluation_gold':False,'unmarked_content_label':'unknown'}
            handles[name].write(json.dumps(record,ensure_ascii=False,allow_nan=False)+'\n')
            counts[tier+'/'+split]+=1
    finally:
        for h in handles.values():h.flush();h.close()
    for name in sorted(handles):
        p=target/(name+'.tmp');p.replace(target/name)
        files[name]=hashlib.sha256((target/name).read_bytes()).hexdigest()
    dump(target/'manifest.json',{'build_id':build_id,'policy':policy,'episodes':manifest})
    report={'build_id':build_id,'path':str(target),'episodes':len(episodes),'counts':dict(counts),
            'row_labels':dict(labels),'split_groups':len(groups),'largest_group':max(groups.values(),default=0),
            'files':files,'policy':policy,'limitations':['Browser language/completeness require review',
            'No verified negative examples; not a conventional binary supervised dataset',
            'No fully annotated real-world evaluation set',
            'Lexical script grouping cannot guarantee semantic campaign deduplication',
            'Source rights/commercial training permission not established by preparation']}
    dump(target/'COMPLETE.json',report);dump(bridge.root/'training'/'latest.json',report)
    return report

def audit_prepared(bridge):
    report=json.loads((bridge.root/'training'/'latest.json').read_text())
    target=Path(report['path']);manifest=json.loads((target/'manifest.json').read_text())
    if digest({'policy':manifest['policy'],'episodes':manifest['episodes']})!=report['build_id']:
        raise ValueError('manifest hash mismatch')
    expected={e['video_id']:e for e in manifest['episodes']};seen=set();groups={}
    for name,checksum in report['files'].items():
        p=target/name
        if hashlib.sha256(p.read_bytes()).hexdigest()!=checksum:raise ValueError('shard hash mismatch')
        with p.open() as f:
            for line in f:
                e=json.loads(line);vid=e['video_id']
                if vid in seen or vid not in expected:raise ValueError('duplicate/unexpected episode')
                seen.add(vid)
                for k in ('quality_tier','group_id','split','source_sha256','annotation_sha256'):
                    if e[k]!=expected[vid][k]:raise ValueError('manifest record mismatch')
                if hashlib.sha256((bridge.root/e['source_path']).read_bytes()).hexdigest()!=e['source_sha256']:
                    raise ValueError('source changed')
                if e['group_id'] in groups and groups[e['group_id']]!=e['split']:raise ValueError('split leakage')
                groups[e['group_id']]=e['split']
                if e['training_enabled']!=(e['quality_tier']=='ready_pu' and e['split']=='train'):
                    raise ValueError('training gate mismatch')
                if e['evaluation_gold'] or e['unmarked_content_label']!='unknown':raise ValueError('label policy mismatch')
                if e['timing_kind']=='display_start_seconds' and any(r['end_seconds'] is not None for r in e['rows']):
                    raise ValueError('synthetic end time')
                base=[{k:r[k] for k in ('start_seconds','end_seconds','text')} for r in e['rows']]
                checked=label_rows(base,[s['segment'] for s in e['segments']])
                for actual,want in zip(e['rows'],checked):
                    if any(actual[k]!=want[k] for k in ('label','label_evidence','supervised_negative','boundary_target')):
                        raise ValueError('row label mismatch')
    if seen!=set(expected):raise ValueError('missing episodes')
    if seen&UNRESOLVED:raise ValueError('excluded ID resurrected')
    return {'passed':True,'episodes':len(seen),'shards':len(report['files']),'groups':len(groups)}

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--data',type=Path,default=Path(__file__).parent/'data')
    p.add_argument('--remove-unresolved',action='store_true');p.add_argument('--audit',action='store_true');a=p.parse_args()
    b=Bridge(a.data)
    try:
        if a.audit:print(json.dumps(audit_prepared(b),indent=2))
        else:
            if a.remove_unresolved:print(json.dumps(remove_unresolved(b),indent=2))
            print(json.dumps(prepare(b),indent=2))
    finally:b.close()

if __name__=='__main__':main()
