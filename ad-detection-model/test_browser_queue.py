import argparse
import json
from pathlib import Path
import tempfile
import time
import unittest
from collect import Collector, dump
from browser_queue import Bridge, digest, timestamp, validate_capture


def job():
    return {'video_id':'abcdefghijk','title':'Example','duration':600,'shows':[{'playlist':'show','rank':1}],
            'segments':[{'segment':[100,140],'videoDuration':600}], 'snapshot_id':'snap','annotation_sha256':'hash'}


def capture():
    return {'video_id':'abcdefghijk','url':'https://www.youtube.com/watch?v=abcdefghijk','observed_title':'Example',
            'observed_duration':600,'track_label':'English (auto-generated)', 'panel_complete':True,
            'rows':[{'timestamp':f'{n//60}:{n%60:02d}','text':'A repeated sentence'} for n in range(0,600,10)]}


class ValidationTests(unittest.TestCase):
    def test_timestamp(self):
        self.assertEqual(timestamp('1:02:03'),3723)
        for bad in ['-1:00','1:99','1.2','1:2','1:01:99']:
            with self.assertRaises(ValueError): timestamp(bad)

    def test_never_invents_end_time(self):
        result=validate_capture(capture(),job())
        self.assertEqual(result['warnings'],[])
        self.assertFalse(result['training_accepted'])
        self.assertTrue(all(r['end_seconds'] is None for r in result['rows']))

    def test_unknown_language_is_review(self):
        c=capture();c['track_label']=None
        self.assertIn('track_provenance_unknown_or_not_original_english',validate_capture(c,job())['warnings'])

    def test_wrong_video_rejected(self):
        c=capture();c['video_id']='wrong'
        with self.assertRaises(ValueError):validate_capture(c,job())

    def test_repeated_rows_preserved(self):
        c=capture();c['rows'].insert(1,dict(c['rows'][0]))
        self.assertEqual(len(validate_capture(c,job())['rows']),61)

    def test_partial_flag(self):
        c=capture();c['rows']=c['rows'][:20]
        self.assertIn('partial_capture',validate_capture(c,job())['warnings'])


class QueueTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.root=Path(self.temp.name)
        c=Collector(argparse.Namespace(data=self.root,youtube_interval=20,sponsorblock_interval=2))
        c.db.close();c.http.close()
        self.b=Bridge(self.root)
        self.b.db.execute('INSERT INTO browser_jobs(video_id,snapshot_id,job,updated_at) VALUES (?,?,?,?)',('abcdefghijk','snap',json.dumps(job()),time.time()))
        self.b.db.execute('INSERT INTO videos(id,sb) VALUES (?,?)',('abcdefghijk','{}'))
        j=job();j['annotation_sha256']=digest({})
        self.b.db.execute('UPDATE browser_jobs SET job=?',(json.dumps(j),));self.b.db.commit()

    def tearDown(self):self.b.close();self.temp.cleanup()

    def test_single_batch_owner(self):
        self.b.begin()
        with self.assertRaises(ValueError):self.b.begin()

    def test_claim_complete_resume(self):
        owner=self.b.begin()['owner'];j=self.b.claim(owner)
        self.assertEqual(j['status'],'claimed')
        self.b.complete(owner,j['video_id'],capture())
        self.assertTrue(self.b.audit()['passed'])
        self.b.stop();self.b.begin()
        self.assertEqual(self.b.status()['states'],{'captured_coarse':1})

    def test_active_job_blocks_second_claim(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        with self.assertRaises(ValueError):self.b.claim(owner)

    def test_api_lock_excludes_bridge(self):
        with self.assertRaises(ValueError):Bridge(self.root)

    def test_block_pauses_batch(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.assertTrue(self.b.fail(owner,'abcdefghijk','access_block')['batch_paused'])
        with self.assertRaises(ValueError):self.b.claim(owner)

    def test_corruption_fails_audit(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.b.complete(owner,'abcdefghijk',capture())
        dump(self.root/'browser-transcripts/abcdefghijk.json',{})
        self.assertFalse(self.b.audit()['passed'])

    def test_stop_preserves_api_state(self):
        self.b.begin();self.b.stop()
        self.assertEqual(self.b.db.execute('SELECT state FROM videos').fetchone()[0],'pending_sb')

    def test_snapshot_does_not_resurrect_user_exclusions(self):
        jobs=[job()]
        dump(self.root/'browser-backlog.json',{'snapshot_id':digest(jobs),'jobs':jobs})
        self.b.db.execute('DELETE FROM browser_jobs')
        self.b.db.execute('INSERT INTO browser_exclusions VALUES (?,?,?)',('abcdefghijk','user_requested_removal',time.time()))
        self.b.db.commit()
        self.b.snapshot()
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM browser_jobs').fetchone()[0],0)

    def test_removal_refuses_different_target_set(self):
        from prepare_training import remove_unresolved
        with self.assertRaises(ValueError):remove_unresolved(self.b)
        self.assertEqual(self.b.db.execute('SELECT count(*) FROM browser_jobs').fetchone()[0],1)

    def test_rollout_requires_real_pilot(self):
        with self.assertRaises(ValueError):self.b.begin(rollout=True)
        self.assertFalse(self.b.report()['rollout_allowed'])

    def test_checkpoint_filters_private_state(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.assertEqual(self.b.checkpoint(owner,'abcdefghijk',{'phase':'ready','cookie':'secret'}),{'phase':'ready'})

    def test_checkpoint_accepts_runner_description_and_open_phases(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.assertEqual(self.b.checkpoint(owner,'abcdefghijk',{'phase':'description'}),{'phase':'description'})
        self.assertEqual(self.b.checkpoint(owner,'abcdefghijk',{'phase':'open'}),{'phase':'open'})

    def test_requeue_requires_stopped_batch_and_preserves_attempts(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.b.fail(owner,'abcdefghijk','timeout')
        with self.assertRaises(ValueError): self.b.requeue('abcdefghijk','reviewed_retry')
        self.b.stop()
        result=self.b.requeue('abcdefghijk','reviewed_retry')
        self.assertEqual(result['state'],'pending')
        self.assertEqual(result['attempts_preserved'],1)

    def test_requeue_rejects_registered_artifact(self):
        owner=self.b.begin()['owner'];j=self.b.claim(owner)
        self.b.complete(owner,j['video_id'],capture())
        self.b.stop()
        with self.assertRaises(ValueError): self.b.requeue('abcdefghijk','reviewed_retry')

    def test_recover_registers_preserved_capture_after_batch_stop(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.b.stop()
        result=self.b.recover('abcdefghijk',capture())
        self.assertTrue(result['lease_recovered'])
        self.assertEqual(self.b.status()['states'],{'captured_coarse':1})

    def test_expired_lease_cannot_complete(self):
        owner=self.b.begin()['owner'];self.b.claim(owner)
        self.b.db.execute('UPDATE browser_jobs SET lease_expires=0');self.b.db.commit()
        with self.assertRaises(ValueError):self.b.complete(owner,'abcdefghijk',capture())

    def test_reconcile_uncommitted_artifact(self):
        owner=self.b.begin()['owner'];j=self.b.claim(owner)
        dump(self.root/'browser-transcripts/abcdefghijk.json',validate_capture(capture(),j))
        self.b.stop();self.b.begin()
        self.assertEqual(self.b.status()['states'],{'captured_coarse':1})

    def test_audit_revalidates_timestamps(self):
        owner=self.b.begin()['owner'];j=self.b.claim(owner)
        p=validate_capture(capture(),j);p['rows'][0]['start_seconds']=1000
        with self.assertRaises(ValueError):self.b.check_artifact(self.b.db.execute('SELECT * FROM browser_jobs').fetchone(),p)


if __name__=='__main__':unittest.main()
