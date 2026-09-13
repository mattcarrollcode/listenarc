"""Local-only acquisition. No media downloads, credentials, proxies, or model training."""
from __future__ import annotations

import argparse
import email.utils
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import random
import re
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parent
CHART_URL = "https://charts.youtube.com/podcasts/us"
SB_URL = "https://sponsor.ajay.app/api/skipSegments"
CHART_BODY = {
    "context": {"client": {"clientName": "WEB_MUSIC_ANALYTICS", "clientVersion": "2.0", "hl": "en", "gl": "US"}},
    "browseId": "FEmusic_analytics_charts_home",
    "query": "perspective=PODCAST_SHOW&chart_params_country_code=us&chart_params_chart_type=PODCAST_SHOWS_BY_WATCH_TIME&chart_params_period_type=WEEKLY",
}
SCHEMA = """
CREATE TABLE IF NOT EXISTS shows (
 playlist TEXT PRIMARY KEY, rank INTEGER, name TEXT, metadata TEXT,
 cursor INTEGER DEFAULT 1, exhausted INTEGER DEFAULT 0, attempts INTEGER DEFAULT 0,
 next_try REAL DEFAULT 0, error TEXT);
CREATE TABLE IF NOT EXISTS videos (
 id TEXT PRIMARY KEY, metadata TEXT, state TEXT DEFAULT 'pending_sb',
 attempts INTEGER DEFAULT 0, next_try REAL DEFAULT 0, error TEXT,
 sb TEXT, transcript TEXT, pair_path TEXT, text_hash TEXT);
CREATE TABLE IF NOT EXISTS membership (
 playlist TEXT, video TEXT, position INTEGER, PRIMARY KEY(playlist,video));
CREATE TABLE IF NOT EXISTS services (
 name TEXT PRIMARY KEY, next_try REAL DEFAULT 0, interval REAL,
 failures INTEGER DEFAULT 0);
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT);
CREATE INDEX IF NOT EXISTS work ON videos(state,next_try);
"""


def dump(path, obj):
    """Atomic file replacement; DB references only complete files."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=path.name + '.', suffix='.tmp', dir=path.parent)
    tmp = Path(name)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(obj, f, ensure_ascii=False, allow_nan=False, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


def walk(obj, key):
    if isinstance(obj, dict):
        if key in obj:
            yield obj[key]
        for value in obj.values():
            yield from walk(value, key)
    elif isinstance(obj, list):
        for value in obj:
            yield from walk(value, key)


def parse_chart(raw):
    charts = list(walk(raw, "podcastShows"))
    if not charts:
        raise ValueError("Chart schema changed: no podcastShows; refusing substitute sources")
    chart = charts[0][0]
    entries = chart["podcastShowEntries"]
    rows = sorted(entries, key=lambda x: x["chartEntryMetadata"]["currentPosition"])[:100]
    if len(rows) != 100 or len({r["externalPlaylistId"] for r in rows}) != 100:
        raise ValueError("Expected exactly 100 distinct podcast playlists")
    if [r["chartEntryMetadata"]["currentPosition"] for r in rows] != list(range(1, 101)):
        raise ValueError("Chart ranks must cover 1 through 100")
    return chart["endDate"], rows


def finite(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


def sponsors(raw, min_votes):
    good, excluded = [], []
    if not isinstance(raw, list):
        raise ValueError("Unexpected SponsorBlock response")
    for s in raw:
        p = s.get("segment", [])
        valid = (s.get("category") == "sponsor" and s.get("actionType") == "skip"
                 and len(p) == 2 and all(finite(x) for x in p) and 0 <= p[0] < p[1]
                 and finite(s.get("votes")) and s["votes"] >= 0
                 and (s["votes"] >= min_votes or s.get("locked", 0) == 1)
                 and bool(s.get("UUID")))
        (good if valid else excluded).append(s)
    return good, excluded


def union_seconds(spans):
    end, total = -1.0, 0.0
    for a, b in sorted(spans):
        total += max(0, b - max(a, end))
        end = max(end, b)
    return total


def validate_pair(metadata, segments, transcript):
    """Mechanical alignment checks, not a claim of independently verified labels."""
    duration = metadata.get("duration")
    if not finite(duration) or duration < 600:
        return None, "missing_duration_or_shorter_than_10_minutes"
    rows = transcript["snippets"]
    if len(rows) < 50:
        return None, "too_few_caption_cues"
    normalized, previous = [], -1.0
    for cue in rows:
        start, length = cue.get("start"), cue.get("duration")
        if not finite(start) or not finite(length) or start < 0 or length < 0 or start < previous:
            return None, "invalid_or_out_of_order_caption_timing"
        previous = start
        text = re.sub(r"\s+", " ", cue.get("text", "")).strip()
        if start + length > duration + 5:
            return None, "captions_exceed_video_duration"
        if text and length > 0:
            normalized.append({"start": start, "end": min(start + length, duration), "text": text})
    spans = [(r["start"], r["end"]) for r in normalized]
    if not spans or spans[0][0] > 90 or max(b for _, b in spans) < duration * .90:
        return None, "partial_transcript"
    coverage = union_seconds(spans) / duration
    if coverage < .65:
        return None, "low_caption_time_coverage"
    for s in segments:
        a, b = s["segment"]
        submitted_duration = s.get("videoDuration")
        if not finite(submitted_duration) or submitted_duration <= 0:
            return None, "unknown_annotation_video_duration"
        if abs(submitted_duration - duration) > 2:
            return None, "annotation_video_duration_mismatch"
        if b > duration or b - a < 2:
            return None, "invalid_sponsor_boundary"
        covered = union_seconds([(max(a, x), min(b, y)) for x, y in spans if x < b and y > a])
        if covered / (b - a) < .70:
            return None, "sponsor_region_missing_captions"
    text_hash = hashlib.sha256(" ".join(r["text"].lower() for r in normalized).encode()).hexdigest()
    return {"transcript": normalized, "caption_time_coverage": coverage, "text_sha256": text_hash}, None


def retry_after(value, now=None):
    now = time.time() if now is None else now
    try:
        return max(0, float(value))
    except (ValueError, TypeError):
        try:
            return max(0, email.utils.parsedate_to_datetime(value).timestamp() - now)
        except (TypeError, ValueError, OverflowError):
            return 0


class Retry(Exception):
    def __init__(self, message, delay=0, blocked=False):
        super().__init__(message)
        self.delay, self.blocked = delay, blocked


class Collector:
    def __init__(self, args):
        import requests
        self.args = args
        self.root = args.data.resolve()
        self.root.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(self.root / "state.sqlite")
        self.db.row_factory = sqlite3.Row
        self.db.executescript(SCHEMA)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.http = requests.Session()
        self.http.headers["User-Agent"] = "ListenArcCorpus/0.1 (local podcast research)"
        self.stop = False
        columns = {r[1] for r in self.db.execute('PRAGMA table_info(services)')}
        for name, definition in [('base_interval', 'REAL'), ('success_streak', 'INTEGER DEFAULT 0')]:
            if name not in columns:
                self.db.execute(f'ALTER TABLE services ADD COLUMN {name} {definition}')
        for service, delay in [("chart", 10), ("youtube", args.youtube_interval), ("sponsorblock", args.sponsorblock_interval)]:
            self.db.execute("INSERT OR IGNORE INTO services(name,interval) VALUES (?,?)", (service, delay))
            if getattr(args, 'command', 'run') not in {'status', 'audit'}:
                self.db.execute("UPDATE services SET interval=max(interval,?),base_interval=? WHERE name=?", (delay, delay, service))
            else:
                self.db.execute("UPDATE services SET base_interval=coalesce(base_interval,?) WHERE name=?", (delay, service))
        self.db.commit()

    def log(self, event, **fields):
        item = {"time": time.time(), "event": event, **fields}
        print(json.dumps(item), flush=True)
        with (self.root / "events.jsonl").open("a") as f:
            f.write(json.dumps(item) + "\n")

    def ready(self, service):
        return self.db.execute("SELECT next_try FROM services WHERE name=?", (service,)).fetchone()[0] <= time.time()

    def begin(self, service):
        row = self.db.execute("SELECT * FROM services WHERE name=?", (service,)).fetchone()
        if row["next_try"] > time.time():
            raise Retry("service cooling down", row["next_try"] - time.time())
        self.db.execute("UPDATE services SET next_try=? WHERE name=?", (time.time() + row["interval"] * random.uniform(1, 1.2), service))
        self.db.commit()

    def success(self, service):
        row = self.db.execute('SELECT * FROM services WHERE name=?', (service,)).fetchone()
        streak = row['success_streak'] + 1
        interval = row['interval']
        if streak >= 5:
            interval = max(row['base_interval'], interval * .75)
            streak = 0
        # Never change next_try here: successful recovery cannot erase cooldowns.
        self.db.execute("UPDATE services SET failures=0,success_streak=?,interval=? WHERE name=?", (streak, interval, service))
        self.db.commit()
        if interval < row['interval']:
            self.log('service_recovery', service=service, interval=interval)

    def defer(self, service, exc):
        row = self.db.execute("SELECT * FROM services WHERE name=?", (service,)).fetchone()
        failures = row["failures"] + 1
        delay = max(exc.delay, min(86400, (3600 if exc.blocked else 60) * 2 ** min(failures - 1, 10)))
        delay *= random.uniform(1, 1.1)
        until = time.time() + delay
        # Server/network failures warrant a pause, not permanent rate inflation.
        interval = max(row['base_interval'], min(900, row["interval"] * 2)) if exc.blocked else row['interval']
        self.db.execute("UPDATE services SET next_try=?,interval=?,failures=?,success_streak=0 WHERE name=?", (until, interval, failures, service))
        self.db.commit()
        self.log("service_backoff", service=service, seconds=round(delay), error=str(exc)[:300])
        return until

    def request(self, service, url, **kwargs):
        import requests
        self.begin(service)
        try:
            response = self.http.request("POST" if "json" in kwargs else "GET", url, timeout=(15, 45), **kwargs)
        except requests.RequestException as exc:
            raise Retry(type(exc).__name__) from exc
        if response.status_code in (429, 403) or response.status_code >= 500:
            raise Retry(f"HTTP {response.status_code}", retry_after(response.headers.get("Retry-After")), response.status_code in (429, 403))
        if response.status_code == 404 and service == "sponsorblock":
            self.success(service)
            return []
        if not response.ok:
            raise Retry(f"HTTP {response.status_code}")
        try:
            value = response.json()
        except ValueError as exc:
            raise Retry("non-JSON response") from exc
        self.success(service)
        return value

    def chart(self):
        if self.db.execute("SELECT count(*) FROM shows").fetchone()[0]:
            return
        path = self.root / "chart-response.json"
        if path.exists():
            raw = json.loads(path.read_text())
        else:
            raw = self.request("chart", "https://charts.youtube.com/youtubei/v1/browse?alt=json", json=CHART_BODY)
            dump(path, raw)
        date, entries = parse_chart(raw)
        dump(self.root / "chart.json", {"source": CHART_URL, "retrieved_at": time.time(), "chart_end_date": date, "shows": entries})
        for r in entries:
            self.db.execute("INSERT INTO shows(playlist,rank,name,metadata) VALUES (?,?,?,?)", (r["externalPlaylistId"], r["chartEntryMetadata"]["currentPosition"], r["name"], json.dumps(r)))
        self.db.commit()
        self.log("chart_frozen", shows=len(entries), chart_end_date=date)

    def playlist(self, show):
        self.begin("youtube")
        start = show["cursor"]
        cmd = [sys.executable, "-m", "yt_dlp", "--ignore-config", "--flat-playlist", "--dump-single-json", "--skip-download", "--no-warnings", "--retries", "0", "--extractor-retries", "0", "--socket-timeout", "30", "--playlist-start", str(start), "--playlist-end", str(start + self.args.page_size - 1), "https://www.youtube.com/playlist?list=" + show["playlist"]]
        try:
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
        except subprocess.TimeoutExpired as exc:
            raise Retry("playlist timeout") from exc
        if result.returncode:
            message = result.stderr[-500:]
            blocked = any(x in message.lower() for x in ["429", "403", "not a bot", "sign in", "too many"])
            raise Retry(message, blocked=blocked)
        try:
            raw = json.loads(result.stdout)
        except ValueError as exc:
            raise Retry("invalid playlist JSON") from exc
        entries = raw.get("entries")
        if not isinstance(entries, list):
            raise Retry("missing playlist entries")
        dump(self.root / "playlists" / show["playlist"] / f"{start:06d}.json", raw)
        for i, entry in enumerate(entries):
            if not entry or not re.fullmatch(r"[A-Za-z0-9_-]{11}", entry.get("id", "")):
                continue
            self.db.execute("INSERT OR IGNORE INTO videos(id,metadata) VALUES (?,?)", (entry["id"], json.dumps(entry)))
            self.db.execute("INSERT OR IGNORE INTO membership VALUES (?,?,?)", (show["playlist"], entry["id"], start + i))
        exhausted = len(entries) < self.args.page_size
        self.db.execute("UPDATE shows SET cursor=?,exhausted=?,attempts=0,error=NULL,next_try=0 WHERE playlist=?", (start + len(entries), int(exhausted), show["playlist"]))
        self.db.commit()
        self.success("youtube")
        self.log("playlist_page", rank=show["rank"], name=show["name"], start=start, entries=len(entries), exhausted=exhausted)

    def state(self, video, state, **values):
        values.update(state=state)
        self.db.execute("UPDATE videos SET " + ",".join(k + "=?" for k in values) + " WHERE id=?", (*values.values(), video))
        self.db.commit()

    def sponsor(self, video):
        raw = self.request("sponsorblock", SB_URL, params={"videoID": video["id"], "categories": '["sponsor"]', "actionTypes": '["skip"]'})
        good, excluded = sponsors(raw, self.args.min_votes)
        payload = {"fetched_at": time.time(), "url": SB_URL + "?" + urlencode({"videoID": video["id"]}), "raw": raw, "eligible": good, "excluded": excluded}
        dump(self.root / "sponsorblock" / (video["id"] + ".json"), payload)
        self.state(video["id"], "pending_transcript" if good else "no_eligible_sponsor", sb=json.dumps(payload), attempts=0, next_try=0, error=None)
        self.log("sponsor_checked", video=video["id"], eligible=len(good), returned=len(raw))

    def transcript(self, video):
        from youtube_transcript_api import YouTubeTranscriptApi
        # Hard invariant: do not even list captions before SponsorBlock eligibility.
        sb = json.loads(video["sb"])
        if not sb["eligible"]:
            raise ValueError("Transcript requested without eligible SponsorBlock data")
        path = self.root / "transcripts" / (video["id"] + ".json")
        if path.exists():
            payload = json.loads(path.read_text())
        else:
            self.begin("youtube")
            try:
                from requests import Session
                class TimedSession(Session):
                    def request(self, *a, **kw):
                        kw.setdefault("timeout", (15, 45))
                        return super().request(*a, **kw)
                with TimedSession() as session:
                    api = YouTubeTranscriptApi(http_client=session)
                    tracks = list(api.list(video["id"]))
                    english = [t for t in tracks if t.language_code.lower().split("-")[0] == "en"]
                    if not english:
                        self.state(video["id"], "no_english_transcript", error="No original English track")
                        self.success("youtube")
                        return
                    track = sorted(english, key=lambda t: t.is_generated)[0]
                    fetched = track.fetch()
                    payload = {"video_id": video["id"], "fetched_at": time.time(), "language": fetched.language_code, "is_generated": fetched.is_generated, "translated": False, "source": "youtube-transcript-api", "snippets": fetched.to_raw_data()}
            except Exception as exc:
                name = type(exc).__name__
                if name in {"TranscriptsDisabled", "VideoUnavailable", "NoTranscriptFound", "AgeRestricted", "VideoUnplayable", "InvalidVideoId"}:
                    self.state(video["id"], "unavailable_transcript", error=name)
                    self.success("youtube")
                    self.log("transcript_unavailable", video=video["id"], reason=name)
                    return
                response = getattr(exc, "response", None)
                status = getattr(response, "status_code", None)
                blocked = name in {"RequestBlocked", "IpBlocked", "TooManyRequests"} or status in (429, 403)
                raise Retry(name, retry_after(getattr(response, "headers", {}).get("Retry-After")), blocked) from exc
            dump(path, payload)
            self.success("youtube")
        metadata = json.loads(video["metadata"])
        quality, reason = validate_pair(metadata, sb["eligible"], payload)
        if reason:
            self.state(video["id"], "rejected_quality", transcript=str(path.relative_to(self.root)), error=reason)
            self.log("pair_rejected", video=video["id"], reason=reason)
            return
        duplicate = self.db.execute("SELECT id FROM videos WHERE state='accepted' AND text_hash=? AND id!=?", (quality["text_sha256"], video["id"])).fetchone()
        if duplicate:
            self.state(video["id"], "duplicate_transcript", error=duplicate[0])
            return
        shows = [dict(r) for r in self.db.execute("SELECT s.rank,s.playlist,s.name FROM shows s JOIN membership m ON m.playlist=s.playlist WHERE m.video=?", (video["id"],))]
        pair = {"schema_version": 1, "video_id": video["id"], "youtube_url": "https://www.youtube.com/watch?v=" + video["id"], "metadata": metadata, "shows": shows, "sponsorblock": sb, "caption_provenance": {k: v for k, v in payload.items() if k != "snippets"}, "unmarked_content_label": "unknown", "quality_policy": {"min_votes_or_locked": self.args.min_votes, "min_caption_coverage": .65, "min_sponsor_coverage": .70}, **quality}
        pair_path = Path("pairs") / (video["id"] + ".json")
        dump(self.root / pair_path, pair)
        self.state(video["id"], "accepted", pair_path=str(pair_path), text_hash=quality["text_sha256"], transcript=str(path.relative_to(self.root)), error=None, attempts=0)
        self.log("pair_accepted", video=video["id"], count=self.count(), rank=shows[0]["rank"])

    def count(self):
        return self.db.execute("SELECT count(*) FROM videos WHERE state='accepted'").fetchone()[0]

    def report(self):
        counts = {r[0]: r[1] for r in self.db.execute("SELECT state,count(*) FROM videos GROUP BY state")}
        shows = [dict(r) for r in self.db.execute("SELECT s.rank,s.name,s.cursor-1 AS playlist_positions_scanned,s.exhausted,s.error,count(v.id) AS discovered,coalesce(sum(v.state='accepted'),0) AS accepted FROM shows s LEFT JOIN membership m ON m.playlist=s.playlist LEFT JOIN videos v ON v.id=m.video GROUP BY s.playlist ORDER BY s.rank")]
        with (self.root / 'worker.lock').open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                running = False
            except BlockingIOError:
                running = True
        report = {"updated_at": time.time(), "worker_running": running, "stop_requested": (self.root / 'STOP').exists(), "target": self.args.target, "accepted_unique_pairs": self.count(), "states": counts, "shows": shows, "services": [dict(r) for r in self.db.execute("SELECT * FROM services")], "quality_reasons": {r[0]: r[1] for r in self.db.execute("SELECT error,count(*) FROM videos WHERE state='rejected_quality' GROUP BY error")}}
        dump(self.root / "status.json", report)
        return report

    def audit(self):
        errors = []
        checked = 0
        for row in self.db.execute("SELECT * FROM videos WHERE state='accepted'"):
            checked += 1
            try:
                pair = json.loads((self.root / row['pair_path']).read_text())
                transcript = json.loads((self.root / row['transcript']).read_text())
                raw_sb = json.loads((self.root / 'sponsorblock' / (row['id'] + '.json')).read_text())
                good, _ = sponsors(raw_sb['raw'], pair['quality_policy']['min_votes_or_locked'])
                quality, reason = validate_pair(pair['metadata'], good, transcript)
                if (reason or not good or pair['video_id'] != row['id']
                        or pair['sponsorblock'] != raw_sb
                        or pair['sponsorblock']['eligible'] != good
                        or quality['transcript'] != pair['transcript']
                        or quality['text_sha256'] != row['text_hash']
                        or pair['unmarked_content_label'] != 'unknown'):
                    raise ValueError(reason or 'pair provenance/content mismatch')
            except (OSError, ValueError, KeyError, TypeError) as exc:
                errors.append({'video': row['id'], 'error': str(exc)})
        result = {'checked': checked, 'errors': errors, 'passed': not errors}
        dump(self.root / 'audit.json', result)
        return result

    def next_video(self, state):
        if not self.db.execute('SELECT 1 FROM videos WHERE state=? AND next_try<=? LIMIT 1', (state, time.time())).fetchone():
            return None
        if state == 'pending_sb':
            counter = self.db.execute("SELECT value FROM settings WHERE key='sb_schedule_counter'").fetchone()
            explore = int(counter[0] if counter else 0) % 5 == 4
            order = ('p.checked,p.accepted,m.position,s.rank' if explore else
                     '(p.useful+1.0)/(p.checked+10.0)/(1.0+p.accepted/50.0) DESC,m.position,s.rank')
        else:
            order = 'p.accepted,m.position,s.rank'
        # Smoothed usable-pair yield with a soft diversity penalty. Every fifth
        # SB attempt explores the least-sampled show; caption fetching stays fair.
        return self.db.execute("""WITH priority AS (
            SELECT m.playlist, sum(v.state='accepted') accepted,
            sum(v.sb IS NOT NULL) checked,
            sum(v.state IN ('accepted','pending_transcript')) useful
            FROM membership m JOIN videos v ON v.id=m.video GROUP BY m.playlist)
            SELECT v.* FROM videos v JOIN membership m ON m.video=v.id
            JOIN shows s ON s.playlist=m.playlist JOIN priority p ON p.playlist=m.playlist
            WHERE v.state=? AND v.next_try<=? ORDER BY """ + order + ' LIMIT 1', (state, time.time())).fetchone()

    def next_playlist(self):
        # Refill productive shows before their queues run dry; bound prefetch so
        # discovery cannot create an unlimited backlog or monopolize YouTube.
        return self.db.execute("""WITH stats AS (
            SELECT m.playlist,sum(v.state='accepted') accepted,
            sum(v.sb IS NOT NULL) checked,
            sum(v.state IN ('accepted','pending_transcript')) useful,
            sum(v.state IN ('pending_sb','pending_transcript')) pending
            FROM membership m JOIN videos v ON v.id=m.video GROUP BY m.playlist)
            SELECT s.* FROM shows s LEFT JOIN stats p ON p.playlist=s.playlist
            WHERE s.exhausted=0 AND s.next_try<=? AND coalesce(p.pending,0)<20
            ORDER BY (coalesce(p.useful,0)+1.0)/(coalesce(p.checked,0)+10.0)
                /(1.0+coalesce(p.accepted,0)/50.0) DESC,s.cursor,s.rank LIMIT 1""", (time.time(),)).fetchone()

    def run(self):
        mode = self.db.execute("SELECT value FROM settings WHERE key='acquisition_mode'").fetchone()
        if mode and mode[0] == 'browser':
            raise ValueError('Browser backlog owns acquisition; do not run the API collector concurrently')
        policy = json.dumps({"schema": 1, "min_votes": self.args.min_votes}, sort_keys=True)
        stored = self.db.execute("SELECT value FROM settings WHERE key='quality_policy'").fetchone()
        if stored and stored[0] != policy:
            raise ValueError("Quality policy changed: use a separate --data directory to avoid mixing policies")
        self.db.execute("INSERT OR IGNORE INTO settings VALUES ('quality_policy',?)", (policy,))
        self.db.commit()
        if self.count() and not self.audit()['passed']:
            raise ValueError('Cached pair integrity check failed; inspect audit.json before resuming')
        started, last_report = time.time(), 0
        while not self.stop and not (self.root / 'STOP').exists() and time.time() - started < self.args.run_hours * 3600:
            if not self.db.execute("SELECT count(*) FROM shows").fetchone()[0]:
                if self.ready("chart"):
                    try:
                        self.chart()
                    except Retry as exc:
                        self.defer("chart", exc)
                else:
                    time.sleep(1)
                continue
            if time.time() - last_report > 60:
                self.report()
                last_report = time.time()
            if self.count() >= self.args.target:
                self.log("target_reached", accepted=self.count())
                break
            did = False
            # Enumerate the first page of every chart show before deeper harvesting.
            initial = self.db.execute("SELECT * FROM shows WHERE cursor=1 AND exhausted=0 AND next_try<=? ORDER BY rank LIMIT 1", (time.time(),)).fetchone()
            pending_transcript = self.next_video("pending_transcript")
            if self.ready("youtube"):
                # Interleave useful pairs with chart enumeration, while still giving
                # every show its first page before any show gets a deeper page.
                last_kind = self.db.execute("SELECT value FROM settings WHERE key='last_youtube_kind'").fetchone()
                show = initial if not pending_transcript or not last_kind or last_kind[0] != 'playlist' else None
                if not show and not pending_transcript:
                    show = self.next_playlist()
                if show:
                    try:
                        self.playlist(show)
                    except Retry as exc:
                        until = self.defer("youtube", exc)
                        self.db.execute("UPDATE shows SET attempts=attempts+1,next_try=?,error=? WHERE playlist=?", (max(until, time.time()+300), str(exc)[:500], show["playlist"]))
                        self.db.commit()
                    self.db.execute("INSERT OR REPLACE INTO settings VALUES ('last_youtube_kind','playlist')")
                    self.db.commit()
                    did = True
                elif pending_transcript:
                    try:
                        self.transcript(pending_transcript)
                    except Retry as exc:
                        until = self.defer("youtube", exc)
                        self.state(pending_transcript["id"], "pending_transcript", next_try=until, attempts=pending_transcript["attempts"]+1, error=str(exc))
                    self.db.execute("INSERT OR REPLACE INTO settings VALUES ('last_youtube_kind','transcript')")
                    self.db.commit()
                    did = True
            if self.ready("sponsorblock"):
                video = self.next_video("pending_sb")
                if video:
                    self.db.execute("INSERT INTO settings(key,value) VALUES ('sb_schedule_counter','1') ON CONFLICT(key) DO UPDATE SET value=CAST(value AS INTEGER)+1")
                    self.db.commit()
                    try:
                        self.sponsor(video)
                    except Retry as exc:
                        until = self.defer("sponsorblock", exc)
                        self.state(video["id"], "pending_sb", next_try=until, attempts=video["attempts"]+1, error=str(exc))
                    did = True
            remaining = self.db.execute("SELECT count(*) FROM videos WHERE state IN ('pending_sb','pending_transcript')").fetchone()[0]
            unfinished = self.db.execute("SELECT count(*) FROM shows WHERE exhausted=0").fetchone()[0]
            if not remaining and not unfinished:
                self.log("sources_exhausted", accepted=self.count(), target=self.args.target)
                break
            if not did:
                time.sleep(.2)
        self.report()
        self.log("worker_stopped", accepted=self.count(), interrupted=self.stop)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["run", "status", "chart", "audit"])
    parser.add_argument("--data", type=Path, default=ROOT / "data")
    parser.add_argument("--target", type=int, default=5000)
    parser.add_argument("--min-votes", type=int, default=1)
    parser.add_argument("--page-size", type=int, default=100)
    parser.add_argument("--youtube-interval", type=float, default=20)
    parser.add_argument("--sponsorblock-interval", type=float, default=2)
    parser.add_argument("--run-hours", type=float, default=168)
    args = parser.parse_args()
    if args.target < 1 or args.page_size < 1 or args.min_votes < 0 or args.youtube_interval < 1 or args.sponsorblock_interval < 1 or args.run_hours <= 0:
        parser.error("Targets/page sizes/hours must be positive; intervals >=1; min votes >=0")
    args.data.mkdir(parents=True, exist_ok=True)
    lock = None
    if args.command not in {"status", "audit"}:
        lock = (args.data / "worker.lock").open("w")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.exit(2, "Another collector already holds this dataset's lock\n")
    c = Collector(args)
    try:
        if args.command == "status":
            report = c.report()
            print(json.dumps({k: v for k, v in report.items() if k != "shows"}, indent=2))
        elif args.command == "audit":
            result = c.audit()
            print(json.dumps(result, indent=2))
            if not result['passed']:
                raise SystemExit(1)
        elif args.command == "chart":
            c.chart()
        else:
            def stop(signum, frame):
                c.stop = True
            signal.signal(signal.SIGINT, stop)
            signal.signal(signal.SIGTERM, stop)
            c.run()
    finally:
        c.http.close()
        c.db.close()
        if lock:
            lock.close()


if __name__ == "__main__":
    main()
