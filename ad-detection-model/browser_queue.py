"""Local, resumable browser acquisition bridge. Never accesses a browser/network."""
from __future__ import annotations
import argparse
from collections import Counter
import fcntl
import hashlib
import json
from pathlib import Path
import random
import re
import sqlite3
import time
import uuid

from collect import ROOT, dump, finite, sponsors


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False).encode()).hexdigest()


def timestamp(value):
    if not isinstance(value, str) or not re.fullmatch(r'\d+:\d{2}(?::\d{2})?', value):
        raise ValueError('invalid_display_timestamp')
    parts = list(map(int, value.split(':')))
    if any(n >= 60 for n in parts[1:]):
        raise ValueError('invalid_display_timestamp')
    return sum(n * 60**i for i, n in enumerate(reversed(parts)))


def validate_capture(capture, job):
    """Coarse-tier checks. No synthetic durations or exact-pair promotion."""
    if capture.get('video_id') != job['video_id'] or capture.get('url') != 'https://www.youtube.com/watch?v=' + job['video_id']:
        raise ValueError('video_identity_mismatch')
    if capture.get('observed_title', '').strip() != job['title'].strip():
        raise ValueError('video_title_mismatch')
    duration = capture.get('observed_duration')
    if not finite(duration) or not finite(job['duration']) or abs(duration - job['duration']) > 2:
        raise ValueError('video_duration_mismatch')
    rows, warnings, previous = [], [], -1
    for item in capture.get('rows', []):
        start = timestamp(item.get('timestamp'))
        text = re.sub(r'\s+', ' ', item.get('text', '')).strip()
        if start < previous or start > duration or not text:
            raise ValueError('invalid_transcript_row')
        if previous >= 0 and start-previous > 90:
            warnings.append('large_internal_timestamp_gap')
        rows.append({'display_timestamp': item['timestamp'], 'start_seconds': start, 'end_seconds': None, 'text': text})
        previous = start
    if len(rows) < 50:
        warnings.append('short_capture')
    if not rows or rows[0]['start_seconds'] > 90 or rows[-1]['start_seconds'] < duration*.9:
        warnings.append('partial_capture')
    if not capture.get('panel_complete'):
        warnings.append('panel_completeness_unconfirmed')
    for segment in job['segments']:
        if not any(segment['segment'][0] <= r['start_seconds'] < segment['segment'][1] for r in rows):
            warnings.append('sponsor_region_without_cue_start')
        submitted = segment.get('videoDuration')
        if not finite(submitted) or abs(submitted-duration) > 2:
            warnings.append('annotation_duration_mismatch')
    label = capture.get('track_label')
    # Require a visibly identified original English track. Unknown remains unknown.
    english = isinstance(label, str) and label.strip().lower() in {'english', 'english (auto-generated)', 'english (original)', 'english (auto-generated, original)'}
    if not english:
        warnings.append('track_provenance_unknown_or_not_original_english')
    return {'schema_version': 1, 'video_id': job['video_id'], 'url': capture['url'],
            'observed_title': capture['observed_title'], 'observed_duration': duration,
            'source': 'youtube_browser_rendered_dom', 'adapter_version': capture.get('adapter_version'),
            'captured_at': time.time(), 'timing_kind': 'display_start_seconds',
            'track_label': label, 'original_english_confirmed': english,
            'is_generated': ('auto-generated' in label.lower()) if english else None,
            'snapshot_id': job['snapshot_id'], 'annotation_sha256': job['annotation_sha256'],
            'shows': job['shows'], 'rows': rows, 'panel_complete': capture.get('panel_complete') is True,
            'warnings': sorted(set(warnings)), 'text_sha256': digest(' '.join(r['text'].lower() for r in rows)),
            'training_accepted': False, 'unmarked_content_label': 'unknown'}


SCHEMA = '''
CREATE TABLE IF NOT EXISTS browser_exclusions(video_id TEXT PRIMARY KEY, reason TEXT, archived_at REAL);
CREATE TABLE IF NOT EXISTS browser_jobs(
 video_id TEXT PRIMARY KEY, snapshot_id TEXT, job TEXT, state TEXT DEFAULT 'pending',
 attempts INTEGER DEFAULT 0, next_try REAL DEFAULT 0, lease_owner TEXT,
 lease_expires REAL DEFAULT 0, artifact_path TEXT, artifact_sha256 TEXT,
 last_error TEXT, updated_at REAL);
CREATE TABLE IF NOT EXISTS browser_batch(
 singleton INTEGER PRIMARY KEY CHECK(singleton=1), owner TEXT, expires REAL,
 claimed INTEGER DEFAULT 0, failures INTEGER DEFAULT 0, next_navigation REAL DEFAULT 0,
 stopped INTEGER DEFAULT 0, max_jobs INTEGER DEFAULT 20);
CREATE TABLE IF NOT EXISTS browser_checkpoints(
 video_id TEXT PRIMARY KEY, progress TEXT NOT NULL, updated_at REAL NOT NULL);
'''


class Bridge:
    def __init__(self, root):
        self.root = Path(root).resolve()
        if not (self.root/'state.sqlite').exists():
            raise ValueError('No existing acquisition database')
        self.lock = (self.root/'worker.lock').open('a')
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.lock.close()
            raise ValueError('API collector is still active; stop it and wait for its lock')
        self.db = sqlite3.connect(self.root/'state.sqlite')
        self.db.row_factory = sqlite3.Row
        self.db.executescript(SCHEMA)

    def close(self):
        self.db.close()
        self.lock.close()

    def event(self, event, **values):
        with (self.root/'browser-events.jsonl').open('a') as f:
            f.write(json.dumps({'time': time.time(), 'event': event, **values})+'\n')

    def snapshot(self):
        path = self.root/'browser-backlog.json'
        if path.exists():
            payload = json.loads(path.read_text())
            if digest(payload['jobs']) != payload['snapshot_id']:
                raise ValueError('snapshot_checksum_mismatch')
        else:
            backup = self.root/'browser-backup.sqlite'
            if not backup.exists():
                dest = sqlite3.connect(backup)
                self.db.backup(dest)
                dest.close()
            jobs = []
            for row in self.db.execute("SELECT * FROM videos WHERE state='pending_transcript' ORDER BY id"):
                sb = json.loads(row['sb'])
                good, _ = sponsors(sb['raw'], 1)
                if not good or good != sb['eligible']:
                    raise ValueError('cached_sponsor_eligibility_mismatch: '+row['id'])
                metadata = json.loads(row['metadata'])
                shows = [dict(r) for r in self.db.execute('SELECT s.playlist,s.name,s.rank FROM shows s JOIN membership m ON s.playlist=m.playlist WHERE m.video=? ORDER BY s.rank', (row['id'],))]
                jobs.append({'video_id': row['id'], 'duration': metadata.get('duration'), 'title': metadata.get('title',''), 'shows': shows, 'segments': good, 'annotation_sha256': digest(sb)})
            policy = self.db.execute("SELECT value FROM settings WHERE key='quality_policy'").fetchone()
            payload = {'schema_version': 1, 'snapshot_id': digest(jobs), 'created_at': time.time(),
                       'backup_sha256': hashlib.sha256(backup.read_bytes()).hexdigest(),
                       'collector_sha256': hashlib.sha256((ROOT/'collect.py').read_bytes()).hexdigest(),
                       'quality_policy': json.loads(policy[0]) if policy else None, 'jobs': jobs}
            dump(path, payload)
        for job in payload['jobs']:
            if self.db.execute('SELECT 1 FROM browser_exclusions WHERE video_id=?',(job['video_id'],)).fetchone():
                continue
            item = {**job, 'snapshot_id': payload['snapshot_id']}
            self.db.execute('INSERT OR IGNORE INTO browser_jobs(video_id,snapshot_id,job,updated_at) VALUES (?,?,?,?)', (job['video_id'],payload['snapshot_id'],json.dumps(item),time.time()))
        self.db.execute("INSERT OR REPLACE INTO settings VALUES ('acquisition_mode','browser')")
        self.db.commit()
        return {'snapshot_id': payload['snapshot_id'], 'jobs': len(payload['jobs'])}

    def batch(self, owner=None):
        if not owner:
            raise ValueError('An explicit batch owner is required')
        row = self.db.execute('SELECT * FROM browser_batch WHERE singleton=1').fetchone()
        if not row or row['stopped'] or row['expires'] <= time.time() or (owner is not None and row['owner'] != owner):
            raise ValueError('No active matching browser batch; run begin')
        return row

    def begin(self, rollout=False):
        if rollout and not self.report()['rollout_allowed']:
            raise ValueError('Pilot gate has not passed')
        if not self.db.execute('SELECT 1 FROM browser_jobs LIMIT 1').fetchone():
            raise ValueError('Create snapshot first')
        old = self.db.execute('SELECT * FROM browser_batch WHERE singleton=1').fetchone()
        if old and not old['stopped'] and old['expires'] > time.time():
            raise ValueError('A browser batch already owns the queue')
        if not self.reconcile()['passed']:
            raise ValueError('Artifact audit failed; repair before resuming')
        owner = str(uuid.uuid4())
        self.db.execute("UPDATE browser_jobs SET state='pending',lease_owner=NULL WHERE state='in_progress'")
        self.db.execute('INSERT OR REPLACE INTO browser_batch VALUES (1,?,?,0,0,?,0,20)', (owner,time.time()+2700,old['next_navigation'] if old else 0))
        self.db.commit()
        self.event('batch_started', owner=owner)
        return {'owner': owner, 'budget_minutes': 45, 'max_jobs': 20}

    def checkpoint(self, owner, video_id, progress):
        self.batch(owner)
        row = self.db.execute('SELECT * FROM browser_jobs WHERE video_id=?',(video_id,)).fetchone()
        if not row or row['state']!='in_progress' or row['lease_owner']!=owner or row['lease_expires']<time.time():
            raise ValueError('job_lease_mismatch_or_expired')
        phases={'navigate','ready','expand','expand_wait','description','open','find_button','panel','captured'}
        if progress.get('phase') not in phases:
            raise ValueError('invalid_checkpoint_phase')
        # Never persist browser handles, arbitrary page snapshots, or credentials.
        allowed={'phase','observed_title','observed_duration','scrolls','expand_retry','waiting','transient_retries'}
        safe={k:v for k,v in progress.items() if k in allowed}
        self.db.execute('INSERT OR REPLACE INTO browser_checkpoints VALUES (?,?,?)',
                        (video_id,json.dumps(safe),time.time()))
        self.db.commit()
        self.event('checkpoint',video_id=video_id,stage=safe['phase'],attempt=row['attempts'])
        return safe

    def requeue(self, video_id, reason):
        """Requeue one explicitly reviewed job without erasing its history."""
        row = self.db.execute('SELECT * FROM browser_jobs WHERE video_id=?', (video_id,)).fetchone()
        if not row:
            raise ValueError('unknown_video')
        batch = self.db.execute('SELECT * FROM browser_batch WHERE singleton=1').fetchone()
        if batch and not batch['stopped'] and batch['expires'] > time.time():
            raise ValueError('active_browser_batch')
        if row['artifact_path']:
            raise ValueError('artifact_already_registered')
        if row['state'] not in {'blocked', 'unavailable', 'needs_review', 'retry_wait'}:
            raise ValueError('job_not_requeueable')
        if reason not in {'reviewed_unavailable', 'reviewed_retry', 'browser_recovered'}:
            raise ValueError('invalid_requeue_reason')
        self.db.execute("""UPDATE browser_jobs
            SET state='pending', next_try=0, lease_owner=NULL, lease_expires=0,
                last_error=?, updated_at=? WHERE video_id=?""",
            ('requeued:'+reason, time.time(), video_id))
        self.db.commit()
        self.event('job_requeued', video_id=video_id, reason=reason)
        return {'video_id': video_id, 'state': 'pending', 'reason': reason,
                'attempts_preserved': row['attempts']}

    def claim(self, owner, video_id=None):
        batch = self.batch(owner)
        if (self.root/'BROWSER_STOP').exists():
            raise ValueError('Browser stop requested')
        if batch['claimed'] >= batch['max_jobs']:
            return {'status': 'batch_limit'}
        if self.db.execute("SELECT 1 FROM browser_jobs WHERE state='in_progress' LIMIT 1").fetchone():
            raise ValueError('Finish or fail the active job before claiming another')
        if batch['next_navigation'] > time.time():
            return {'status': 'cooldown', 'seconds': batch['next_navigation']-time.time()}
        # Round robin by the least attempted show's jobs; deterministic within a show.
        candidates = list(self.db.execute("SELECT * FROM browser_jobs WHERE state IN ('pending','retry_wait') AND next_try<=?", (time.time(),)))
        per_show = Counter()
        for r in self.db.execute('SELECT job,attempts FROM browser_jobs'):
            per_show[json.loads(r['job'])['shows'][0]['playlist']] += r['attempts']
        if video_id:
            candidates = [r for r in candidates if r['video_id']==video_id]
        candidates.sort(key=lambda r:(per_show[json.loads(r['job'])['shows'][0]['playlist']],r['attempts'],json.loads(r['job'])['shows'][0]['rank'],r['video_id']))
        if not candidates:
            return {'status': 'no_ready_jobs'}
        row = candidates[0]
        job = json.loads(row['job'])
        current = self.db.execute('SELECT sb FROM videos WHERE id=?',(row['video_id'],)).fetchone()
        if not current or digest(json.loads(current[0])) != job['annotation_sha256']:
            raise ValueError('source_annotation_changed')
        self.db.execute("UPDATE browser_jobs SET state='in_progress',attempts=attempts+1,lease_owner=?,lease_expires=?,updated_at=? WHERE video_id=?", (owner,min(batch['expires'],time.time()+180),time.time(),row['video_id']))
        self.db.execute('UPDATE browser_batch SET claimed=claimed+1,next_navigation=? WHERE singleton=1',(time.time()+random.uniform(60,70),))
        self.db.commit()
        self.event('job_claimed',video_id=row['video_id'],owner=owner)
        return {'status': 'claimed', **job}

    def complete(self, owner, video_id, capture):
        self.batch(owner)
        row = self.db.execute('SELECT * FROM browser_jobs WHERE video_id=?',(video_id,)).fetchone()
        if not row or row['state']!='in_progress' or row['lease_owner']!=owner or row['lease_expires']<time.time():
            raise ValueError('job_lease_mismatch_or_expired')
        payload = validate_capture(capture,json.loads(row['job']))
        path = self.root/'browser-transcripts'/f'{video_id}.json'
        dump(path,payload)
        self.record_artifact(row, path, payload)
        self.db.execute('UPDATE browser_batch SET failures=0 WHERE singleton=1')
        self.db.commit()
        return {'video_id':video_id,'state':'needs_review' if payload['warnings'] else 'captured_coarse','rows':len(payload['rows']),'warnings':payload['warnings']}

    def recover(self, video_id, capture):
        """Register a preserved staged capture after its browser lease expired."""
        row = self.db.execute('SELECT * FROM browser_jobs WHERE video_id=?', (video_id,)).fetchone()
        if not row:
            raise ValueError('unknown_video')
        batch = self.db.execute('SELECT * FROM browser_batch WHERE singleton=1').fetchone()
        if batch and not batch['stopped'] and batch['expires'] > time.time():
            raise ValueError('active_browser_batch')
        if row['artifact_path']:
            raise ValueError('artifact_already_registered')
        payload = validate_capture(capture, json.loads(row['job']))
        path = self.root/'browser-transcripts'/f'{video_id}.json'
        dump(path, payload)
        self.record_artifact(row, path, payload)
        return {'video_id':video_id,'state':'needs_review' if payload['warnings'] else 'captured_coarse',
                'rows':len(payload['rows']),'warnings':payload['warnings'],'lease_recovered':True}

    def record_artifact(self,row,path,payload):
        state = 'needs_review' if payload['warnings'] else 'captured_coarse'
        self.db.execute('UPDATE browser_jobs SET state=?,artifact_path=?,artifact_sha256=?,lease_owner=NULL,last_error=NULL,updated_at=? WHERE video_id=?',(state,str(path.relative_to(self.root)),hashlib.sha256(path.read_bytes()).hexdigest(),time.time(),row['video_id']))
        self.db.commit()
        self.event('capture_saved',video_id=row['video_id'],state=state,rows=len(payload['rows']))

    def fail(self,owner,video_id,kind,detail=''):
        batch = self.batch(owner)
        row = self.db.execute('SELECT * FROM browser_jobs WHERE video_id=?',(video_id,)).fetchone()
        if not row or row['state']!='in_progress' or row['lease_owner']!=owner:
            raise ValueError('job_lease_mismatch')
        blockers = {'access_block','captcha','sign_in','account_warning','browser_disconnected','user_interruption'}
        if kind in blockers:
            state='blocked'
        elif kind in {'video_unavailable','no_transcript_confirmed'}:
            state='unavailable'
        else:
            state='retry_wait' if row['attempts']<3 else 'needs_review'
        # Store allowlisted codes only. Arbitrary error strings may contain tokens.
        allowed = blockers | {'video_unavailable','no_transcript_confirmed','navigation','timeout','schema_change','partial_capture','unknown'}
        kind=kind if kind in allowed else 'unknown'
        self.db.execute('UPDATE browser_jobs SET state=?,last_error=?,next_try=?,lease_owner=NULL,updated_at=? WHERE video_id=?',(state,kind,time.time()+60*2**min(row['attempts'],6),time.time(),video_id))
        self.db.execute('UPDATE browser_batch SET failures=failures+1,stopped=? WHERE singleton=1',(int(kind in blockers or batch['failures']>=2),))
        self.db.commit()
        self.event('job_failed',video_id=video_id,kind=kind,state=state,attempt=row['attempts'])
        return {'state':state,'kind':kind,'batch_paused':kind in blockers or batch['failures']>=2}

    def reconcile(self):
        # Only called with no active batch; recover atomic writes preceding DB commits.
        for row in self.db.execute("SELECT * FROM browser_jobs WHERE artifact_path IS NULL").fetchall():
            path=self.root/'browser-transcripts'/f"{row['video_id']}.json"
            if path.exists():
                payload=json.loads(path.read_text())
                self.check_artifact(row,payload)
                self.record_artifact(row,path,payload)
        return self.audit()

    def check_artifact(self,row,payload):
        job=json.loads(row['job'])
        if payload['video_id']!=row['video_id'] or payload['snapshot_id']!=row['snapshot_id'] or payload['annotation_sha256']!=job['annotation_sha256'] or payload['training_accepted'] is not False:
            raise ValueError('artifact_provenance_mismatch')
        if payload['timing_kind']!='display_start_seconds' or any(r['end_seconds'] is not None for r in payload['rows']):
            raise ValueError('coarse_timing_contaminated')
        if digest(' '.join(r['text'].lower() for r in payload['rows']))!=payload['text_sha256']:
            raise ValueError('text_hash_mismatch')
        capture={**payload,'rows':[{'timestamp':r['display_timestamp'],'text':r['text']} for r in payload['rows']]}
        checked=validate_capture(capture,job)
        for key in ('rows','warnings','original_english_confirmed','text_sha256'):
            if checked[key]!=payload[key]:
                raise ValueError('artifact_validation_mismatch:'+key)

    def report(self):
        rows=list(self.db.execute('SELECT * FROM browser_jobs'))
        attempted=[r for r in rows if r['attempts']]
        artifacts=[(r,json.loads((self.root/r['artifact_path']).read_text())) for r in rows if r['artifact_path']]
        full=[(r,p) for r,p in artifacts if p['panel_complete'] and not set(p['warnings'])-{'track_provenance_unknown_or_not_original_english'}]
        unavailable=[r for r in attempted if r['state']=='unavailable']
        denominator=len(attempted)-len(unavailable)
        shows={json.loads(r['job'])['shows'][0]['playlist'] for r in attempted}
        hashes=Counter(p['text_sha256'] for _,p in artifacts)
        duplicates=[r['video_id'] for r,p in artifacts if hashes[p['text_sha256']]>1]
        # Human fidelity checks are deliberately not inferred from timestamp span.
        review_path=self.root/'browser-pilot-review.json'
        review=json.loads(review_path.read_text()) if review_path.exists() else {}
        evidence=digest([(r['video_id'],r['artifact_sha256']) for r,_ in artifacts])
        reviewed=review.get('evidence_sha256')==evidence and all(review.get(k) is True for k in ('controls_passed','boundaries_inspected','stop_resume_passed','no_unhandled_errors'))
        artifact_ids={r['video_id'] for r,_ in artifacts}
        outcome_counts=Counter(r['state'] for r in rows)
        uncaptured=[r['video_id'] for r in rows if r['video_id'] not in artifact_ids]
        result={'attempted_videos':len(attempted),'shows_attempted':len(shows),'full_captures':len(full),
                'excluded_unavailable':[r['video_id'] for r in unavailable],'success_denominator':denominator,
                'full_capture_rate':len(full)/denominator if denominator else 0,
                'duplicate_text_video_ids':duplicates,'evidence_sha256':evidence,
                'manual_review_complete':reviewed,'audit':self.audit(),
                'remaining':sum(r['state'] in {'pending','in_progress','retry_wait','blocked'} for r in rows),
                'snapshot_total':len(rows), 'artifact_total':len(artifacts),
                'outcome_counts':dict(sorted(outcome_counts.items())),
                'uncaptured_video_ids':uncaptured, 'uncaptured_total':len(uncaptured)}
        result['rollout_allowed']=len(attempted)>=20 and len(shows)>=10 and result['full_capture_rate']>=.9 and reviewed and not duplicates and result['audit']['passed']
        dump(self.root/'browser-report.json',result)
        return result

    def audit(self):
        errors=[]
        for row in self.db.execute('SELECT * FROM browser_jobs WHERE artifact_path IS NOT NULL'):
            try:
                path=self.root/row['artifact_path']
                if hashlib.sha256(path.read_bytes()).hexdigest()!=row['artifact_sha256']:
                    raise ValueError('artifact_checksum_mismatch')
                self.check_artifact(row,json.loads(path.read_text()))
            except (OSError,ValueError,KeyError,TypeError) as exc:
                errors.append({'video_id':row['video_id'],'error':str(exc)})
        return {'passed':not errors,'errors':errors}

    def stop(self):
        self.db.execute('UPDATE browser_batch SET stopped=1 WHERE singleton=1')
        self.db.commit()
        return {'stopped':True,'api_mode_still_disabled':True}

    def status(self):
        counts=dict(self.db.execute('SELECT state,count(*) FROM browser_jobs GROUP BY state'))
        batch=self.db.execute('SELECT * FROM browser_batch WHERE singleton=1').fetchone()
        result={'snapshot_total':sum(counts.values()),'states':counts,'batch':dict(batch) if batch else None,
                'exact_pairs_unchanged':self.db.execute("SELECT count(*) FROM videos WHERE state='accepted'").fetchone()[0],
                'note':'Browser work requires an active connected session; no detached browser worker.'}
        dump(self.root/'browser-status.json',result)
        return result


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('command',choices=['snapshot','begin','claim','complete','recover','fail','stop','status','audit','checkpoint','requeue','report'])
    p.add_argument('--data',type=Path,default=ROOT/'data')
    p.add_argument('--owner')
    p.add_argument('--video')
    p.add_argument('--capture',type=Path)
    p.add_argument('--kind',default='unknown')
    p.add_argument('--rollout',action='store_true')
    p.add_argument('--reason')
    a=p.parse_args()
    b=Bridge(a.data)
    try:
        if a.command=='claim': result=b.claim(a.owner,a.video)
        elif a.command=='begin': result=b.begin(a.rollout)
        elif a.command=='checkpoint': result=b.checkpoint(a.owner,a.video,json.loads(a.capture.read_text()))
        elif a.command=='requeue': result=b.requeue(a.video,a.reason)
        elif a.command=='complete': result=b.complete(a.owner,a.video,json.loads(a.capture.read_text()))
        elif a.command=='recover': result=b.recover(a.video,json.loads(a.capture.read_text()))
        elif a.command=='fail': result=b.fail(a.owner,a.video,a.kind)
        else: result=getattr(b,a.command)()
        print(json.dumps(result,ensure_ascii=False,indent=2))
        if a.command=='audit' and not result['passed']: raise SystemExit(1)
    finally: b.close()


if __name__=='__main__': main()
