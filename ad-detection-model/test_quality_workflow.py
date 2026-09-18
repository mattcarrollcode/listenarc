import argparse
import copy
import json
from pathlib import Path
import tempfile
import unittest
from quality.schema import atomic_json,digest,canonical_hash
from quality.review import ingest
from quality.calibration import fit
from quality.gates import assess
from quality.metrics import report,score_episode
from quality.candidate import select,evaluate
from test_quality import fixture


class WorkflowTests(unittest.TestCase):
    def test_review_import_preserves_assets_split_and_history(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);r=fixture()
            for kind in ('audio','transcript'):
                path=root/kind;path.write_text(kind)
                r[kind].update(path=str(path),sha256=digest(path))
            atomic_json(root/'records/a.json',r)
            revised=copy.deepcopy(r);revised['review']['spans'][0]['end']=41
            p=root/'review.json';atomic_json(p,revised)
            ingest(root,p)
            self.assertEqual(len(list((root/'reviews/a').glob('*.json'))),2)
            revised['split']='train';atomic_json(p,revised)
            with self.assertRaises(ValueError):ingest(root,p)

    def test_calibration_monotonic_and_requires_both_classes(self):
        mapping,_=fit([.1,.2,.8,.9],[0,0,1,1])
        knots=mapping['knots']
        self.assertTrue(all(a[1]<=b[1] for a,b in zip(knots,knots[1:])))
        with self.assertRaises(ValueError):fit([.1,.2],[0,0])

    def test_perfect_tiny_or_legacy_report_cannot_pass_release(self):
        r=report([score_episode(fixture(),[[20,40]])],bootstrap=10)
        r.update(gold=False,split='challenge')
        result=assess(r,{},{},{})
        self.assertFalse(result['passed'])
        for required in ['independently_reviewed_gold','sealed_test','evaluation_hours','physical_device','parity']:
            self.assertIn(required,result['failed_criteria'])

    def test_nonfinite_metrics_and_mismatched_exports_fail_closed(self):
        r=report([score_episode(fixture(),[[20,40]])],bootstrap=10)
        r.update(gold=True,split='test',candidate_identity='candidate',slice_gates_passed=True)
        r['summary'].update(hours=100,groups=20,breaks=100)
        for metric in ('ad_time_recall','complete_break_rate'):
            r['show_cluster_bootstrap_95'][metric]=[1,1]
        for metric in ('content_loss_rate','false_events_per_hour','start_absolute_error_p95','end_absolute_error_p95'):
            r['show_cluster_bootstrap_95'][metric]=[0,0]
        r['zero_event_poisson_upper_95']=.03
        evidence=dict(candidate_identity='candidate',export_manifest_sha256='export',passed=True,
            physical_device=True,oldest_supported=True,background_passed=True,blind_review=True,reviewers=['synthetic'])
        self.assertTrue(assess(r,evidence,evidence,evidence)['passed'])
        broken={**evidence,'export_manifest_sha256':'other'}
        self.assertIn('qualified_export_identity',assess(r,broken,evidence,evidence)['failed_criteria'])
        r['show_cluster_bootstrap_95']['ad_time_recall']=[float('nan'),1]
        self.assertIn('ad_time_recall',assess(r,evidence,evidence,evidence)['failed_criteria'])

    def test_candidate_selection_and_sealed_evaluation_use_real_swift(self):
        from quality.candidate import RUNNER
        from quality.dataset import ROOT
        if not RUNNER.exists():self.skipTest('Build ad-quality-replay first')
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);cal=root/'cal.json'
            atomic_json(cal,{'gold':True,'model_identity':'model','calibration':{
                k:{'knots':[[0,0],[1,1]]} for k in ('ad','start','end')}})
            def bundle(split):
                r=fixture();r.update(id=split,group=split,split=split)
                r['rows']=[{'start':i*5,'end':(i+1)*5,'text':'Today our sponsor brings this offer' if 4<=i<8 else 'The conversation continues'} for i in range(20)]
                for kind in ('audio','transcript'):
                    path=root/(split+kind);path.write_text(split+kind)
                    r[kind].update(path=str(path),sha256=digest(path))
                atomic_json(root/'records'/f'{split}.json',r)
                return {'identity':{'split':split,'model':'model','records':{split:canonical_hash(r)}},
                    'episodes':[{'id':split,'record_sha256':canonical_hash(r),
                    'probabilities':[.99 if 4<=i<8 else .01 for i in range(20)],
                    'starts':[.99 if i==4 else .01 for i in range(20)],
                    'ends':[.99 if i==7 else .01 for i in range(20)]}]}
            pred=root/'dev.json';atomic_json(pred,bundle('development'))
            args=argparse.Namespace(dataset=root,predictions=pred,calibration=cal,
                policy=ROOT/'app/ListenArc/Resources/AdModel/engine-policy.json',
                enter=[.9],stay=[.5],output=root/'candidate.json')
            select(args);candidate=json.loads(args.output.read_text())
            test=bundle('test');test['identity']['candidate']=candidate['identity']
            args.candidate=args.output;args.output=root/'report.json';args.predictions=root/'test.json'
            atomic_json(args.predictions,test);evaluate(args)
            result=json.loads(args.output.read_text())
            self.assertTrue(result['gold']);self.assertFalse(result['release_eligible'])
            test['identity']['candidate']='changed';atomic_json(args.predictions,test)
            with self.assertRaises(ValueError):evaluate(args)

if __name__=='__main__':unittest.main()
