import sys
import unittest
import importlib.util
import tempfile
import hashlib
from unittest.mock import patch
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent/'training'))
if any(importlib.util.find_spec(name) is None for name in ('torch','transformers','numpy','coremltools')):
    raise unittest.SkipTest('Install the training dependency group to run model tests')
import torch
from model import EpisodeHead, episode_scores, pu_loss, time_features, summarize
from run import token_windows
from evaluate import union, duration, intersection
import run


class Tokenizer:
    def __call__(self, texts, **kwargs):
        return {'input_ids': [[7]*len(s.split()) for s in texts]}


class TrainingTests(unittest.TestCase):
    def test_bucket_padding_preserves_real_row_scores(self):
        model=EpisodeHead('fraction').eval()
        x=torch.randn(137,768); t=torch.rand(137,24)
        with torch.no_grad():
            actual=episode_scores(model,x,t)[0]
            expected=model(x[None],t[None],torch.ones(1,137))[0]
        torch.testing.assert_close(actual,expected,atol=2e-6,rtol=2e-6)
    def test_epoch_resume_matches_uninterrupted_training(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory)
            run.atomic_json(root/'data/training/latest.json',{'build_id':'fixture'})
            fixtures={s:[] for s in ('train','validation')}
            torch.manual_seed(42)
            features={}
            for split,count in (('train',8),('validation',2)):
                for i in range(count):
                    vid=f'{split}-{i}'
                    e={'video_id':vid,'source_sha256':vid,'split':split,'group_id':vid}
                    fixtures[split].append(e)
                    features[vid]={'embeddings':torch.randn(12,768).half(),'timing':torch.zeros(12,24),
                        'labels':torch.tensor([2,2]+[0]*10),'source_hash':hashlib.sha256(b'{}').hexdigest(),
                        'transcript_hash':vid,'split':split,'group_id':vid}
            def initialize(work):
                work.mkdir(); (work/'backbone.json').write_text('{}')
                for vid,data in features.items(): run.save(work/'embeddings'/f'{vid}.pt',data)
            full=root/'full'; resumed=root/'resumed'
            initialize(full); initialize(resumed)
            with patch.object(run,'ROOT',root), patch.object(run,'episodes',side_effect=lambda s:iter(fixtures[s])), patch.object(run,'device',return_value=torch.device('cpu')):
                with patch.object(run,'WORK',full): run.train('local',.05,17,2)
                original=run.atomic_json
                def interrupt(path,value):
                    original(path,value)
                    if path.name=='status.json' and value['epoch']==0: raise InterruptedError('test interruption')
                with patch.object(run,'WORK',resumed):
                    with patch.object(run,'atomic_json',side_effect=interrupt):
                        with self.assertRaises(InterruptedError): run.train('local',.05,17,2)
                    run.train('local',.05,17,2)
            a=torch.load(full/'runs/local-p0.05-s17/last.pt',weights_only=False)['model']
            b=torch.load(resumed/'runs/local-p0.05-s17/last.pt',weights_only=False)['model']
            for name in a: torch.testing.assert_close(a[name],b[name],atol=1e-7,rtol=0)

    def test_summary_matches_adaptive_pool_for_nondivisible_length(self):
        values=torch.randn(2201,24)
        expected=torch.nn.functional.adaptive_avg_pool1d(values.T[None],256)[0].T
        torch.testing.assert_close(summarize(values),expected,atol=2e-5,rtol=2e-5)
    def test_interval_union_does_not_double_count(self):
        self.assertEqual(union([(1,5),(3,9),(10,12),(9,10)]), [[1.,12.]])
        self.assertEqual(duration([(1,5),(3,9)]),8)
        self.assertEqual(intersection([(0,10)],[(2,6),(4,8)]),6)
        self.assertEqual(intersection([],[(0,10)]),0)
    def test_complete_token_coverage_and_long_row(self):
        rows = [{'text':'word '*1400}, {'text':'next '*12}]
        windows = list(token_windows(rows, Tokenizer()))
        positions = set()
        for start, ids, mask, mapping in windows:
            self.assertEqual(len(ids), 512)
            self.assertEqual(sum(mask), len(mapping)+2)
            positions.update(range(start, start+len(mapping)))
        self.assertEqual(positions, set(range(1412)))

    def test_missing_duration_not_inferred(self):
        rows = [{'start_seconds':10.,'end_seconds':None}, {'start_seconds':20.,'end_seconds':None}]
        features = time_features(rows, None)
        self.assertEqual(features.shape, (2,24))
        self.assertTrue(torch.equal(features[:, :2], torch.zeros(2,2)))
        self.assertTrue(torch.equal(features[:, 22:], torch.zeros(2,2)))
        self.assertAlmostEqual(time_features(rows, 100.)[1,0].item(), .2)

    def test_pu_finite_gradient_and_no_negative_labels(self):
        logits = torch.tensor([1., -1., 0., 3.], requires_grad=True)
        loss = pu_loss(logits, torch.tensor([2, 0, 0, 1]))
        self.assertTrue(torch.isfinite(loss))
        loss.backward()
        self.assertTrue(torch.isfinite(logits.grad).all())
        self.assertEqual(pu_loss(logits, torch.zeros(4)).item(), 0.)
        exact=pu_loss(logits,torch.tensor([2,0,0,0]))
        weak=pu_loss(logits,torch.tensor([1,0,0,0]))
        torch.testing.assert_close(weak,.25*exact)

    def test_masked_pu_matches_indexed_objective_and_gradients(self):
        for labels in (torch.tensor([2,0,1,0,0]),torch.tensor([1,0,1,0,0])):
            a=torch.tensor([.2,-.4,1.,2.,-.5],requires_grad=True)
            b=a.detach().clone().requires_grad_()
            positive=labels>0; unknown=labels==0
            weights=torch.where(labels[positive]==2,1.,.25)
            pos=(torch.nn.functional.softplus(-b[positive])*weights).sum()/weights.sum()
            negpos=(torch.nn.functional.softplus(b[positive])*weights).sum()/weights.sum()
            neg=torch.nn.functional.softplus(b[unknown]).mean()
            reference=(1. if (labels==2).any() else .25)*(.05*pos+(neg-.05*negpos).clamp_min(0))
            actual=pu_loss(a,labels)
            actual.backward(); reference.backward()
            torch.testing.assert_close(actual,reference)
            torch.testing.assert_close(a.grad,b.grad)

    def test_no_time_ablation(self):
        torch.manual_seed(17)
        model = EpisodeHead('none').eval()
        x = torch.randn(1, 7, 768)
        with torch.inference_mode():
            a = model(x, torch.randn(1,7,24), torch.ones(1,7))[0]
            b = model(x, torch.zeros(1,7,24), torch.ones(1,7))[0]
        torch.testing.assert_close(a, b)

    def test_long_episode_coverage(self):
        # A cheap context stub must use the summary/overlap path: local mode
        # intentionally bypasses that path and cannot test its coverage.
        class ContextStub(torch.nn.Module):
            mode = 'fraction'
            def forward(self, embeddings, timing, mask):
                scores = embeddings[..., 0]
                return scores, scores, embeddings.new_zeros(1, embeddings.shape[1], 2)
        model = ContextStub().eval()
        x = torch.randn(2201,768)
        with torch.inference_mode():
            scores, local = episode_scores(model, x, torch.zeros(2201,24))
            expected = x[:, 0]
        torch.testing.assert_close(scores[0], expected)
        torch.testing.assert_close(local[0], expected)


if __name__ == '__main__':
    unittest.main()
