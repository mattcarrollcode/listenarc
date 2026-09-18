import copy
import sys
import unittest
from pathlib import Path
import torch
from quality.learning import gold_targets, supervised_loss, SpanVerifier, proposal_features, proposal_target
from test_quality import fixture
sys.path.insert(0,str(Path(__file__).parent/'training'))
from model import EpisodeHead,episode_outputs,episode_scores


class QualityLearningTests(unittest.TestCase):
    def record(self):
        r=fixture();r['split']='train'
        r['rows']=[{'start':i*5,'end':(i+1)*5,'text':'A sentence'} for i in range(20)]
        return r
    def test_supervised_negatives_and_boundary_heads_have_gradients(self):
        r=self.record();labels,boundaries=gold_targets(r)
        self.assertEqual(labels.tolist(),[0]*4+[1]*4+[0]*12)
        self.assertEqual(boundaries[4,0].item(),1)
        self.assertEqual(boundaries[7,1].item(),1)
        model=EpisodeHead('none');x=torch.randn(20,768,requires_grad=True)
        loss=supervised_loss(episode_outputs(model,x,torch.zeros(20,24)),labels,boundaries)
        loss.backward()
        self.assertGreater(model.boundary.weight.grad.abs().sum().item(),0)
        self.assertGreater(x.grad.abs().sum().item(),0)
    def test_drafts_are_not_supervised_negatives(self):
        r=self.record();r['review']['status']='draft'
        with self.assertRaises(ValueError):gold_targets(r)
    def test_partial_review_masks_unknown_and_uncertain_regions(self):
        r=self.record();r['review']['reviewed_ranges']=[[10,50]]
        r['review']['spans'][0]['start_uncertainty']=[18,22]
        labels,_=gold_targets(r)
        self.assertTrue(torch.all(labels[:2]==-1))
        self.assertEqual(labels[3].item(),-1);self.assertEqual(labels[4].item(),-1)
        self.assertTrue(torch.all(labels[10:]==-1))
    def test_all_negative_episode_still_trains(self):
        r=self.record();r['review']['spans']=[]
        labels,boundaries=gold_targets(r)
        logits=torch.ones(1,20,requires_grad=True)
        output=(logits,logits,torch.ones(1,20,2,requires_grad=True))
        loss=supervised_loss(output,labels,boundaries);loss.backward()
        self.assertGreater(logits.grad.sum().item(),0)
    def test_boundary_outputs_keep_legacy_scores_and_long_coverage(self):
        torch.manual_seed(17)
        model=EpisodeHead('none').eval()
        x=torch.randn(2100,768);t=torch.zeros(2100,24)
        with torch.no_grad():
            outputs=episode_outputs(model,x,t)
            legacy=episode_scores(model,x,t)
        self.assertEqual(outputs[2].shape,(1,2100,2))
        self.assertTrue(torch.isfinite(outputs[2]).all())
        torch.testing.assert_close(outputs[0],legacy[0])
    def test_verifier_rejects_dialogue_but_keeps_pure_partial_ads(self):
        r=self.record()
        self.assertEqual(proposal_target(r,20,40),1)
        self.assertEqual(proposal_target(r,25,35),1)
        self.assertEqual(proposal_target(r,0,40),0)
        self.assertEqual(proposal_target(r,0,5),0)
        x=torch.randn(20,768,requires_grad=True)
        features=proposal_features(x,r['rows'],torch.ones(20),20,40)
        self.assertEqual(features.shape,(2312,))
        verifier=SpanVerifier();verifier(features).backward()
        self.assertGreater(x.grad.abs().sum().item(),0)

if __name__=='__main__':unittest.main()
