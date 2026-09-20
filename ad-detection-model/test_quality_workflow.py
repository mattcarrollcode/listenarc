import argparse
import copy
import json
from pathlib import Path
import tempfile
import unittest
import torch
from quality.schema import atomic_json,digest,canonical_hash
from quality.review import ingest
from quality.calibration import fit
from quality.gates import assess
from quality.metrics import report,score_episode
from quality.candidate import select,evaluate,_combined_label_basis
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

    def test_candidate_basis_combines_calibration_and_verifier_provenance(self):
        records={'development':{'review':{'status':'reviewed'}}}
        self.assertEqual(_combined_label_basis(records,{'label_basis':'audio_gold'}),'audio_gold')
        self.assertEqual(_combined_label_basis(records,{'label_basis':'model_consensus'}),'model_consensus')
        self.assertEqual(_combined_label_basis(records,{'label_basis':'audio_gold'},
            {'label_basis':'model_consensus'}),'model_consensus')
        self.assertEqual(_combined_label_basis(records,{'label_basis':'audio_gold'},
            producers=['model_consensus']),'model_consensus')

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

    def test_missing_and_malformed_qualification_evidence_cannot_pass(self):
        for report_value in ({}, None, {'summary': [], 'show_cluster_bootstrap_95': 'missing'}):
            result = assess(report_value, {}, {}, {})
            self.assertFalse(result['passed'])
            self.assertIn('evaluation_hours', result['failed_criteria'])
            self.assertIn('ad_time_recall', result['failed_criteria'])
        result = assess({}, {'physical_device': True, 'oldest_supported': 'false', 'background_passed': 1}, {},
                        {'blind_review': 'yes', 'reviewers': 'someone'})
        self.assertIn('device_coverage', result['failed_criteria'])
        self.assertIn('blind_audible_join_review', result['failed_criteria'])

    def test_candidate_selection_and_sealed_evaluation_use_real_swift(self):
        from quality.candidate import RUNNER
        from quality.dataset import ROOT
        if not RUNNER.exists():self.skipTest('Build ad-quality-replay first')
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);cal=root/'cal.json';producer=root/'producer.json'
            atomic_json(producer,{'schema':1,'producer':'synthetic'})
            def bundle(split):
                r=fixture();r.update(id=split,group=split,split=split)
                r['rows']=[{'start':i*5,'end':(i+1)*5,'text':'Today our sponsor brings this offer' if 4<=i<8 else 'The conversation continues'} for i in range(20)]
                for kind in ('audio','transcript'):
                    path=root/(split+kind);path.write_text(split+kind)
                    r[kind].update(path=str(path),sha256=digest(path))
                atomic_json(root/'records'/f'{split}.json',r)
                probabilities=[.99 if 4<=i<8 else .01 for i in range(20)]
                starts=[.99 if i==4 else .01 for i in range(20)]
                ends=[.99 if i==7 else .01 for i in range(20)]
                features=root/(split+'.pt')
                torch.save({'record_sha256':canonical_hash(r),'embeddings':torch.zeros((20,1)),
                    'scores':torch.tensor(probabilities,dtype=torch.float64),'starts':torch.tensor(starts,dtype=torch.float64),
                    'ends':torch.tensor(ends,dtype=torch.float64)},features)
                return {'identity':{'split':split,'model':'model','manifest':digest(producer),
                    'records':{split:canonical_hash(r)}},'episodes':[{'id':split,
                    'record_sha256':canonical_hash(r),'audio_sha256':r['audio']['sha256'],
                    'producer_manifest':str(producer),'producer_manifest_sha256':digest(producer),
                    'features':str(features),'features_sha256':digest(features),
                    'probabilities':probabilities,'starts':starts,'ends':ends}]}
            calibration_bundle=bundle('calibration')
            atomic_json(cal,{'gold':True,'label_basis':'audio_gold','model_identity':'model',
                'records':{'calibration':calibration_bundle['episodes'][0]['record_sha256']},'calibration':{
                k:{'knots':[[0,0],[1,1]]} for k in ('ad','start','end')}})
            pred=root/'dev.json';atomic_json(pred,bundle('development'))
            args=argparse.Namespace(dataset=root,predictions=pred,calibration=cal,
                policy=ROOT/'app/ListenArc/Resources/AdModel/engine-policy.json',
                enter=[.9],stay=[.5],output=root/'candidate.json')
            bad_cal=root/'bad-cal.json';bad_manifest=json.loads(cal.read_text());bad_manifest['records']={'calibration':'0'*64}
            atomic_json(bad_cal,bad_manifest)
            bad_args=copy.copy(args);bad_args.calibration=bad_cal;bad_args.output=root/'bad-candidate.json'
            with self.assertRaises(ValueError):select(bad_args)
            select(args);candidate=json.loads(args.output.read_text())
            test=bundle('test');test['identity']['candidate']=candidate['identity']
            valid_test=copy.deepcopy(test)
            args.candidate=args.output;args.output=root/'report.json';args.predictions=root/'test.json'
            atomic_json(args.predictions,test);evaluate(args)
            result=json.loads(args.output.read_text())
            self.assertTrue(result['gold']);self.assertFalse(result['release_eligible'])
            for field in ('producer_manifest_sha256','features_sha256','probabilities'):
                broken=copy.deepcopy(valid_test)
                if field=='probabilities':broken['episodes'][0][field][0]=.5
                else:broken['episodes'][0][field]='0'*64
                atomic_json(args.predictions,broken)
                with self.assertRaises(ValueError):evaluate(args)

if __name__=='__main__':unittest.main()
