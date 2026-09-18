import copy
import unittest
from quality.machine_review import consensus,validate_review
from quality.schema import validate,validate_supervision
from quality.learning import gold_targets
from quality.metrics import score_episode
from test_quality import fixture

class MachineReviewTests(unittest.TestCase):
    def setUp(self):
        self.record=fixture()
        self.record['rows']=[{'start':i*5,'end':(i+1)*5,'text':'synthetic'} for i in range(20)]
        self.review={'schema':1,'id':self.record['id'],'reviewer':'a','model':'luna',
            'basis':'transcript_only','audio_reviewed':False,'complete_transcript_review':True,
            'reviewed_row_ranges':[[0,20]],'audio_sha256':self.record['audio']['sha256'],
            'transcript_sha256':self.record['transcript']['sha256'],'spans':[
                {'start_row':4,'end_row':7,'start':20,'end':40,'category':'host_read','note':'Synthetic sponsor'}]}
    def test_consensus_never_impersonates_gold_and_needs_explicit_opt_in(self):
        second={**self.review,'reviewer':'b'}
        result=consensus(self.record,[self.review,second])
        validate_supervision(result,allow_machine=True)
        with self.assertRaises(ValueError):validate(result,require_gold=True)
        with self.assertRaises(ValueError):gold_targets(result)
        labels,_=gold_targets(result,allow_machine=True)
        self.assertEqual(labels.tolist(),[0]*4+[1]*4+[0]*12)
    def test_disagreement_is_unknown_in_training_and_metrics(self):
        second={**self.review,'reviewer':'b','spans':[]}
        result=consensus(self.record,[self.review,second])
        labels,_=gold_targets(result,allow_machine=True)
        self.assertEqual(labels[4:8].tolist(),[-1]*4)
        metrics=score_episode(result,[[20,40]],gold=False)
        self.assertEqual(metrics['uncertain_seconds'],20)
        self.assertEqual(metrics['lost_content_seconds'],0)
        self.assertEqual(metrics['ad_seconds'],0)
    def test_partial_review_wrong_asset_invented_timing_and_duplicate_reviewer_rejected(self):
        for field,value in [('audio_sha256','0'*64),('reviewed_row_ranges',[[0,19]]),('audio_reviewed',True)]:
            changed={**self.review,field:value}
            with self.assertRaises(ValueError):validate_review(self.record,changed)
        changed=copy.deepcopy(self.review);changed['spans'][0]['start']=20.2
        with self.assertRaises(ValueError):validate_review(self.record,changed)
        with self.assertRaises(ValueError):consensus(self.record,[self.review,self.review])

    def test_third_review_resolves_disagreement_but_records_new_disagreement(self):
        second={**self.review,'reviewer':'b','spans':[]}
        third={**self.review,'reviewer':'c','spans':[]}
        resolved=consensus(self.record,[self.review,second],third)
        self.assertEqual(resolved['review']['disagreement_rows'],[4,5,6,7])
        self.assertEqual(resolved['review']['unresolved_rows'],[])
        self.assertEqual(resolved['review']['adjudicator'],'c')
        contradiction=consensus(self.record,[self.review,{**self.review,'reviewer':'b'}],third)
        self.assertEqual(contradiction['review']['unresolved_rows'],[4,5,6,7])
        with self.assertRaises(ValueError):consensus(self.record,[self.review,second],self.review)

    def test_model_review_training_calibration_selection_and_sealed_evaluation_remain_nongold(self):
        import argparse,json,tempfile
        from pathlib import Path
        import torch
        from transformers import BertConfig,BertModel,BertTokenizerFast
        from quality.schema import atomic_json,digest
        from quality.train import run
        from quality.predict import predict
        from quality.calibration import calibrate
        from quality.candidate import select,evaluate
        from quality.dataset import ROOT
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);backbone=root/'backbone';backbone.mkdir()
            vocab=['[PAD]','[UNK]','[CLS]','[SEP]','[MASK]','synthetic']
            (backbone/'vocab.txt').write_text('\n'.join(vocab)+'\n')
            BertTokenizerFast(vocab_file=str(backbone/'vocab.txt')).save_pretrained(backbone)
            encoder=BertModel(BertConfig(vocab_size=len(vocab),hidden_size=32,num_hidden_layers=1,
                num_attention_heads=2,intermediate_size=64,max_position_embeddings=512))
            encoder.save_pretrained(backbone)
            for split in ('train','development','calibration','test'):
                r=copy.deepcopy(self.record);r.update(id=split,group=split,split=split)
                for kind in ('audio','transcript'):
                    asset=root/(split+kind);asset.write_text(split+kind)
                    r[kind].update(path=str(asset),sha256=digest(asset))
                review=copy.deepcopy(self.review);review.update(id=split,audio_sha256=r['audio']['sha256'],transcript_sha256=r['transcript']['sha256'])
                r=consensus(r,[review,{**review,'reviewer':'b'}])
                atomic_json(root/'records'/f'{split}.json',r)
            args=argparse.Namespace(dataset=root,backbone=backbone,output=root/'run',seed=17,epochs=2,
                fine_tune=False,mode='none',window=512,stride=384,device='cpu',exclude_group=[],audio=False,teacher=None)
            with self.assertRaises(ValueError):run(args)
            args.allow_machine_reviews=True;run(args)
            self.assertEqual(json.loads((args.output/'manifest.json').read_text())['label_basis'],'model_consensus')
            state=torch.load(args.output/'best.pt',weights_only=False)
            for key,value in encoder.state_dict().items():torch.testing.assert_close(state['encoder'][key],value,rtol=0,atol=0)
            prediction_args=argparse.Namespace(dataset=root,run=args.output,output=root/'scores-calibration',split='calibration',
                group=[],oof=False,sealed_test=False,candidate=None,allow_machine_reviews=True)
            predict(prediction_args)
            calargs=argparse.Namespace(dataset=root,predictions=prediction_args.output/'predictions.json',output=root/'calibration.json')
            with self.assertRaises(ValueError):calibrate(calargs)
            calargs.allow_machine_reviews=True;calibrate(calargs)
            self.assertFalse(json.loads(calargs.output.read_text())['gold'])
            prediction_args.split='development';prediction_args.output=root/'scores-development';predict(prediction_args)
            selected=argparse.Namespace(dataset=root,predictions=prediction_args.output/'predictions.json',calibration=calargs.output,
                output=root/'candidate.json',policy=ROOT/'app/ListenArc/Resources/AdModel/engine-policy.json',enter=[.9],stay=[.5])
            with self.assertRaises(ValueError):select(selected)
            selected.allow_machine_reviews=True;select(selected)
            prediction_args.split='test';prediction_args.output=root/'scores-test';prediction_args.sealed_test=True
            prediction_args.candidate=selected.output;predict(prediction_args)
            selected.candidate=selected.output;selected.output=root/'report.json'
            selected.predictions=prediction_args.output/'predictions.json';evaluate(selected)
            result=json.loads(selected.output.read_text())
            self.assertFalse(result['gold']);self.assertFalse(result['release_eligible'])
            self.assertEqual(result['label_basis'],'model_consensus')

if __name__=='__main__':unittest.main()
