import copy
import math
import tempfile
import unittest
from pathlib import Path
from quality.schema import validate, check_splits, atomic_json, digest
from quality.metrics import score_episode, aggregate, report, subtract, union


def fixture():
    return {'schema':1,'id':'a','show':'Show','group':'show','split':'development',
        'audio':{'path':'a.mp3','sha256':'a'*64,'duration':100},
        'transcript':{'path':'a.json','sha256':'b'*64},
        'rows':[{'start':0,'end':100,'text':'fixture'}],
        'review':{'status':'adjudicated','audio_reviewed':True,'complete':True,
        'reviewers':['alice','bob'],'reviewed_ranges':[[0,100]],
        'spans':[{'id':'ad','break_id':'break','start':20,'end':40,'category':'host_read'}]}}


class QualityTests(unittest.TestCase):
    def test_record_identity_cannot_escape_review_or_feature_directories(self):
        for identifier in ('../outside', '/absolute', 'nested/record', 'nested\\record', '.', '..', 'null\0id', 7):
            with self.subTest(identifier=identifier):
                record=fixture();record['id']=identifier
                with self.assertRaises(ValueError):validate(record)
    def test_duplicate_episode_ids_rejected_even_within_one_split(self):
        record=fixture();duplicate=copy.deepcopy(record)
        duplicate['audio']['sha256']='c'*64
        with self.assertRaisesRegex(ValueError, 'Duplicate episode ID'):
            check_splits([record,duplicate])
    def test_boolean_audio_duration_is_not_a_numeric_duration(self):
        record=fixture();record['audio']['duration']=True
        with self.assertRaisesRegex(ValueError, 'Invalid audio duration'):validate(record)
    def test_perfect_skip(self):
        r=score_episode(fixture(),[[20,40]])
        self.assertEqual(r['complete_breaks'],1)
        self.assertEqual(r['lost_content_seconds'],0)
        self.assertEqual(aggregate([r])['ad_time_recall'],1)
    def test_middle_only_is_not_complete(self):
        r=score_episode(fixture(),[[25,35]])
        self.assertEqual(r['complete_breaks'],0)
        self.assertEqual(r['start_errors'],[5]);self.assertEqual(r['end_errors'],[-5])
        self.assertEqual(r['residual_ad_seconds'],10)
    def test_whole_episode_skip_fails_content_and_completion(self):
        r=score_episode(fixture(),[[0,100]])
        self.assertEqual(r['complete_breaks'],0)
        self.assertEqual(r['lost_content_seconds'],80)
    def test_overlapping_predictions_are_union_scored(self):
        r=score_episode(fixture(),[[20,35],[30,40]])
        self.assertEqual(r['removed_ad_seconds'],20)
        self.assertEqual(r['complete_breaks'],1)
    def test_complete_miss_is_not_zero_boundary_error(self):
        r=score_episode(fixture(),[])
        self.assertEqual(r['missed_breaks'],1)
        self.assertIsNone(aggregate([r])['start_absolute_error_p95'])
    def test_short_dialogue_false_positive_counts_event(self):
        r=score_episode(fixture(),[[2,5],[20,40]])
        self.assertEqual(r['false_events'],1);self.assertEqual(r['lost_content_seconds'],3)
    def test_content_inside_break_not_silently_counted_as_ad(self):
        f=fixture();f['review']['spans'].append({'id':'ad2','break_id':'break','start':45,'end':55,'category':'produced'})
        r=score_episode(f,[[20,55]])
        self.assertEqual(r['complete_breaks'],0);self.assertEqual(r['lost_content_seconds'],5)
    def test_uncertainty_excluded_from_certain_time(self):
        f=fixture();f['review']['spans'][0]['start_uncertainty']=[18,22]
        r=score_episode(f,[[19,40]])
        self.assertEqual(r['uncertain_seconds'],4);self.assertEqual(r['lost_content_seconds'],0)
    def test_ad_free_episode_has_no_artificial_recall(self):
        f=fixture();f['review']['spans']=[]
        r=aggregate([score_episode(f,[])])
        self.assertIsNone(r['ad_time_recall']);self.assertEqual(r['content_loss_rate'],0)
    def test_promo_not_automatically_paid_ad(self):
        f=fixture();f['review']['spans'][0]['category']='self_promo'
        r=score_episode(f,[[20,40]])
        self.assertEqual(r['lost_content_seconds'],20)
    def test_nonfinite_and_out_of_range_predictions_rejected(self):
        for spans in ([[math.nan,2]],[[-1,2]],[[0,101]],[[4,3]]):
            with self.assertRaises(ValueError):score_episode(fixture(),spans)
    def test_draft_legacy_partial_and_single_review_not_gold(self):
        for changes in ({'status':'draft'},{'status':'legacy'},{'complete':False},{'reviewers':['alice']},{'audio_reviewed':False}):
            f=fixture();f['review'].update(changes)
            with self.assertRaises(ValueError):validate(f,require_gold=True)
    def test_overlap_and_boundary_uncertainty_rejected(self):
        f=fixture();f['review']['spans'].append({'id':'b','start':30,'end':50,'category':'host_read'})
        with self.assertRaises(ValueError):validate(f)
        f=fixture();f['review']['spans'][0]['start_uncertainty']=[23,25]
        with self.assertRaises(ValueError):validate(f)
    def test_split_leakage_detects_campaigns_assets_and_groups(self):
        a=fixture();b=copy.deepcopy(a);b['id']='b';b['split']='test'
        with self.assertRaises(ValueError):check_splits([a,b])
        b['audio']['sha256']='c'*64;b['transcript']['sha256']='d'*64;b['group']='different'
        a['campaigns']=['campaign'];b['campaigns']=['campaign']
        with self.assertRaises(ValueError):check_splits([a,b])
    def test_hash_verification_and_atomic_export(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/'source';p.write_bytes(b'a')
            f=fixture()
            for key in ('audio','transcript'):f[key].update(path=str(p),sha256=digest(p))
            validate(f,verify_files=True)
            atomic_json(Path(tmp)/'review.json',f)
            p.write_bytes(b'b')
            with self.assertRaises(ValueError):validate(f,verify_files=True)
    def test_bootstrap_preserves_group_units_and_exposes_zero_event_limit(self):
        r=report([score_episode(fixture(),[[20,40]])],bootstrap=20)
        self.assertFalse(r['certified']);self.assertGreater(r['zero_event_poisson_upper_95'],0)
        self.assertEqual(r['show_cluster_bootstrap_95']['ad_time_recall'],[1,1])
    def test_subtraction_splits_and_handles_empty_intervals(self):
        self.assertEqual(subtract([[0,10]],[[2,3],[5,8]]),[[0,2],[3,5],[8,10]])
        self.assertEqual(union([[0,3],[3,5]]),[[0,5]])

if __name__=='__main__':unittest.main()
