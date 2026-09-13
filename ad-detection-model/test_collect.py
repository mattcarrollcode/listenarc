import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from collect import Collector, Retry, dump, parse_chart, retry_after, sponsors, union_seconds, validate_pair


def annotation(**kw):
    return dict(segment=[120, 180], category="sponsor", actionType="skip", UUID="uuid", votes=2, locked=0, videoDuration=1200, **kw)


def captions():
    return {"snippets": [{"start": i, "duration": 10, "text": "words"} for i in range(0, 1200, 10)]}


class QualityTests(unittest.TestCase):
    def test_votes_and_categories(self):
        raw = [annotation(), {**annotation(), "votes": 0}, {**annotation(), "category": "selfpromo"}, {**annotation(), "votes": 0, "locked": 1}, {**annotation(), "votes": -1, "locked": 1}]
        good, excluded = sponsors(raw, 1)
        self.assertEqual(len(good), 2)
        self.assertEqual(len(excluded), 3)

    def test_bad_sponsor_timing(self):
        for segment in [[-1, 5], [10, 5], [float("nan"), 5], [1, float("inf")]]:
            self.assertFalse(sponsors([{**annotation(), "segment": segment}], 1)[0])

    def test_full_pair(self):
        quality, error = validate_pair({"duration": 1200}, [annotation()], captions())
        self.assertIsNone(error)
        self.assertEqual(quality["caption_time_coverage"], 1)

    def test_stale_annotation(self):
        self.assertEqual(validate_pair({"duration": 1210}, [annotation()], captions())[1], "annotation_video_duration_mismatch")

    def test_unknown_annotation_duration(self):
        self.assertEqual(validate_pair({"duration": 1200}, [{**annotation(), "videoDuration": 0}], captions())[1], "unknown_annotation_video_duration")

    def test_partial_caption(self):
        c = captions()
        c["snippets"] = c["snippets"][:60]
        self.assertEqual(validate_pair({"duration": 1200}, [annotation()], c)[1], "partial_transcript")

    def test_ad_without_captions(self):
        c = captions()
        c["snippets"] = [r for r in c["snippets"] if not 120 <= r["start"] < 180]
        self.assertEqual(validate_pair({"duration": 1200}, [annotation()], c)[1], "sponsor_region_missing_captions")

    def test_overlap_union(self):
        self.assertEqual(union_seconds([(0, 5), (2, 6), (8, 10)]), 8)

    def test_cue_overlap_allowed_not_out_of_order(self):
        c = captions()
        c["snippets"][0]["duration"] = 12
        self.assertIsNone(validate_pair({"duration": 1200}, [annotation()], c)[1])
        c["snippets"][1]["start"] = -1
        self.assertIsNotNone(validate_pair({"duration": 1200}, [annotation()], c)[1])

    def test_retry_after(self):
        self.assertEqual(retry_after("120"), 120)
        self.assertEqual(retry_after("Thu, 01 Jan 1970 00:02:00 GMT", now=60), 60)
        self.assertEqual(retry_after("nonsense"), 0)

    def test_chart_exact_100(self):
        rows = [{"externalPlaylistId": str(i), "chartEntryMetadata": {"currentPosition": i}} for i in range(1, 101)]
        chart = {"podcastShows": [{"endDate": "2026-08-30", "podcastShowEntries": rows}]}
        self.assertEqual(len(parse_chart(chart)[1]), 100)
        rows.pop()
        with self.assertRaises(ValueError):
            parse_chart(chart)

    def test_concurrent_atomic_reports(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'status.json'
            with ThreadPoolExecutor(max_workers=4) as pool:
                list(pool.map(lambda n: dump(path, {'number': n}), range(20)))
            self.assertIn(json.loads(path.read_text())['number'], range(20))
            self.assertEqual(list(Path(folder).glob('*.tmp')), [])


class ResumeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.args = argparse.Namespace(data=Path(self.temp.name), youtube_interval=20, sponsorblock_interval=2, min_votes=1, target=5000, page_size=100, run_hours=1)
        self.c = Collector(self.args)
        self.c.log = lambda *a, **kw: None

    def tearDown(self):
        self.c.db.close()
        self.c.http.close()
        self.temp.cleanup()

    def video(self, sb=None):
        self.c.db.execute("INSERT INTO videos(id,metadata,sb) VALUES ('abcdefghijk',?,?)", (json.dumps({"duration": 1200}), json.dumps(sb)))
        self.c.db.commit()
        return self.c.db.execute("SELECT * FROM videos WHERE id='abcdefghijk'").fetchone()

    def test_no_caption_without_sponsors(self):
        video = self.video({"eligible": []})
        with patch("youtube_transcript_api.YouTubeTranscriptApi") as api:
            with self.assertRaises(ValueError):
                self.c.transcript(video)
            api.assert_not_called()

    def test_negative_sponsor_cached(self):
        video = self.video()
        with patch.object(self.c, "request", return_value=[]):
            self.c.sponsor(video)
        self.assertEqual(self.c.db.execute("SELECT state FROM videos").fetchone()[0], "no_eligible_sponsor")
        self.assertIsNone(self.c.next_video("pending_sb"))

    def test_backoff_survives_restart(self):
        until = self.c.defer("youtube", Retry("429", delay=7200, blocked=True))
        self.c.db.close()
        self.c.http.close()
        self.c = Collector(self.args)
        self.assertFalse(self.c.ready("youtube"))
        self.assertGreaterEqual(until - time.time(), 7199)
        self.assertEqual(self.c.db.execute("SELECT interval FROM services WHERE name='youtube'").fetchone()[0], 40)

    def test_cached_caption_recovers_before_db_commit(self):
        video = self.video({"eligible": [annotation()]})
        self.c.db.execute("INSERT INTO shows(playlist,rank,name) VALUES ('playlist',1,'show')")
        self.c.db.execute("INSERT INTO membership VALUES ('playlist','abcdefghijk',1)")
        self.c.db.commit()
        dump(self.args.data / "transcripts/abcdefghijk.json", captions())
        with patch("youtube_transcript_api.YouTubeTranscriptApi") as api:
            self.c.transcript(video)
            api.assert_not_called()
        self.assertEqual(self.c.count(), 1)
        self.assertTrue((self.args.data / "pairs/abcdefghijk.json").exists())

    def test_duplicate_transcript_not_counted(self):
        quality, _ = validate_pair({"duration": 1200}, [annotation()], captions())
        self.c.db.execute("INSERT INTO videos(id,state,text_hash) VALUES ('old','accepted',?)", (quality["text_sha256"],))
        video = self.video({"eligible": [annotation()]})
        dump(self.args.data / "transcripts/abcdefghijk.json", captions())
        self.c.transcript(video)
        self.assertEqual(self.c.count(), 1)
        self.assertEqual(self.c.db.execute("SELECT state FROM videos WHERE id='abcdefghijk'").fetchone()[0], "duplicate_transcript")

    def test_rate_limit_header_reaches_retry(self):
        from unittest.mock import Mock
        response = Mock(status_code=429, headers={'Retry-After': '7200'})
        with patch.object(self.c.http, 'request', return_value=response):
            with self.assertRaises(Retry) as raised:
                self.c.request('sponsorblock', 'https://example.invalid')
        self.assertTrue(raised.exception.blocked)
        self.assertEqual(raised.exception.delay, 7200)

    def test_playlist_failure_preserves_cursor(self):
        from unittest.mock import Mock
        self.c.db.execute("INSERT INTO shows(playlist,rank,name,cursor) VALUES ('playlist',1,'show',101)")
        self.c.db.commit()
        show = self.c.db.execute('SELECT * FROM shows').fetchone()
        with patch('collect.subprocess.run', return_value=Mock(returncode=1, stderr='HTTP Error 429')):
            with self.assertRaises(Retry) as raised:
                self.c.playlist(show)
        self.assertTrue(raised.exception.blocked)
        self.assertEqual(self.c.db.execute('SELECT cursor FROM shows').fetchone()[0], 101)

    def test_missing_accepted_file_fails_audit(self):
        self.c.db.execute("INSERT INTO videos(id,state,pair_path) VALUES ('missing','accepted','pairs/missing.json')")
        self.c.db.commit()
        self.assertFalse(self.c.audit()['passed'])

    def test_transient_error_does_not_raise_interval(self):
        self.c.defer('sponsorblock', Retry('HTTP 503'))
        row = self.c.db.execute("SELECT * FROM services WHERE name='sponsorblock'").fetchone()
        self.assertEqual(row['interval'], 2)
        self.assertGreater(row['next_try'], time.time() + 59)

    def test_recovery_is_gradual_and_preserves_cooldown(self):
        self.c.db.execute("UPDATE services SET interval=12,next_try=9999999999 WHERE name='sponsorblock'")
        for _ in range(4):
            self.c.success('sponsorblock')
        self.assertEqual(self.c.db.execute("SELECT interval FROM services WHERE name='sponsorblock'").fetchone()[0], 12)
        self.c.success('sponsorblock')
        self.assertEqual(self.c.db.execute("SELECT interval FROM services WHERE name='sponsorblock'").fetchone()[0], 9)
        for _ in range(100):
            self.c.success('sponsorblock')
        row = self.c.db.execute("SELECT * FROM services WHERE name='sponsorblock'").fetchone()
        self.assertEqual(row['interval'], 2)
        self.assertEqual(row['next_try'], 9999999999)

    def test_status_does_not_change_configured_floor(self):
        self.c.db.execute("UPDATE services SET interval=40,base_interval=40 WHERE name='youtube'")
        self.c.db.commit()
        self.c.db.close()
        self.c.http.close()
        self.args.command = 'status'
        self.c = Collector(self.args)
        self.assertEqual(self.c.db.execute("SELECT base_interval FROM services WHERE name='youtube'").fetchone()[0], 40)

    def seed_scheduler(self):
        for name, checked, useful in [('productive',20,10), ('sparse',10,0)]:
            self.c.db.execute('INSERT INTO shows(playlist,rank,name,cursor) VALUES (?,?,?,101)', (name, 1 if name=='productive' else 2, name))
            for n in range(checked + 1):
                state = 'pending_sb' if n==checked else ('accepted' if n<useful else 'no_eligible_sponsor')
                vid = f'{name}-{n}'
                self.c.db.execute('INSERT INTO videos(id,state,sb) VALUES (?,?,?)', (vid,state,None if n==checked else '{}'))
                self.c.db.execute('INSERT INTO membership VALUES (?,?,?)', (name,vid,n+1))
        self.c.db.commit()

    def test_exploitation_prioritizes_yield_not_zero_accepted(self):
        self.seed_scheduler()
        self.assertTrue(self.c.next_video('pending_sb')['id'].startswith('productive'))

    def test_every_fifth_attempt_explores_sparse_show(self):
        self.seed_scheduler()
        self.c.db.execute("INSERT INTO settings VALUES ('sb_schedule_counter','4')")
        self.c.db.commit()
        self.assertTrue(self.c.next_video('pending_sb')['id'].startswith('sparse'))

    def test_productive_playlist_prefetch_is_bounded(self):
        self.seed_scheduler()
        self.assertEqual(self.c.next_playlist()['playlist'], 'productive')
        for n in range(20):
            vid = f'pending-{n}'
            self.c.db.execute('INSERT INTO videos(id) VALUES (?)', (vid,))
            self.c.db.execute("INSERT INTO membership VALUES ('productive',?,?)", (vid,100+n))
        self.c.db.commit()
        self.assertEqual(self.c.next_playlist()['playlist'], 'sparse')


if __name__ == "__main__":
    unittest.main()
