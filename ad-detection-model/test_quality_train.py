import argparse
import copy
import json
from pathlib import Path
import tempfile
import unittest
import torch
from transformers import BertConfig,BertModel,BertTokenizerFast
from quality.schema import atomic_json,digest
from quality.train import run
from quality.predict import predict
from test_quality import fixture


class EndToEndTrainingTests(unittest.TestCase):
    def test_real_optimizer_updates_encoder_and_boundary_and_resumes(self):
        torch.set_num_threads(2)
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);backbone=root/'backbone';backbone.mkdir()
            vocab=['[PAD]','[UNK]','[CLS]','[SEP]','[MASK]','a','sentence','sponsor','dialogue','.']
            (backbone/'vocab.txt').write_text('\n'.join(vocab)+'\n')
            tokenizer=BertTokenizerFast(vocab_file=str(backbone/'vocab.txt'));tokenizer.save_pretrained(backbone)
            encoder=BertModel(BertConfig(vocab_size=len(vocab),hidden_size=32,num_hidden_layers=1,
                num_attention_heads=2,intermediate_size=64,max_position_embeddings=512))
            initial=copy.deepcopy(encoder.state_dict());encoder.save_pretrained(backbone)
            dataset=root/'dataset';(dataset/'records').mkdir(parents=True)
            for name in ('train','train2','development'):
                split='train' if name=='train2' else name
                record=fixture();record.update(id=name,group=name,split=split)
                record['rows']=[{'start':i*5,'end':(i+1)*5,'text':'sponsor sentence' if 4<=i<8 else 'dialogue sentence'} for i in range(20)]
                for kind in ('audio','transcript'):
                    source=root/(name+kind);source.write_text(name+kind)
                    record[kind].update(path=str(source),sha256=digest(source))
                atomic_json(dataset/'records'/f'{name}.json',record)
            args=argparse.Namespace(dataset=dataset,backbone=backbone,output=root/'run',seed=17,
                epochs=1,fine_tune=True,mode='none',window=512,stride=384,device='cpu',exclude_group=[],audio=False,teacher=None)
            run(args)
            state=torch.load(args.output/'last.pt',weights_only=False)
            self.assertTrue(any(not torch.equal(initial[k],state['encoder'][k]) for k in initial))
            self.assertTrue((args.output/'COMPLETE.json').exists())
            self.assertFalse(json.loads((args.output/'COMPLETE.json').read_text())['release_eligible'])
            before=digest(args.output/'last.pt');run(args)
            self.assertEqual(before,digest(args.output/'last.pt'))
            prediction_args=argparse.Namespace(dataset=dataset,run=args.output,output=root/'predicted',
                split='development',group=[],oof=False,sealed_test=False,candidate=None)
            predict(prediction_args)
            prediction=json.loads((root/'predicted/predictions.json').read_text())
            self.assertEqual(len(prediction['episodes'][0]['starts']),20)
            self.assertEqual(len(prediction['episodes'][0]['ends']),20)
            self.assertTrue(prediction['boundaries_trained'])
            # Stop after an optimizer step but before validation. Resume must
            # reproduce the uninterrupted weights and validation selection.
            resumed=copy.copy(args);resumed.output=root/'resumed';resumed.stop_after_steps=1
            run(resumed)
            self.assertFalse((resumed.output/'COMPLETE.json').exists())
            resumed.stop_after_steps=None;run(resumed)
            restored=torch.load(resumed.output/'last.pt',weights_only=False)
            for key,value in state['head'].items():torch.testing.assert_close(value,restored['head'][key],rtol=0,atol=0)
            for key,value in state['encoder'].items():torch.testing.assert_close(value,restored['encoder'][key],rtol=0,atol=0)
            self.assertEqual(restored['best'],state['best'])
            from quality.teacher import produce
            from quality.distill import validate_teacher
            teacher_args=copy.copy(args);teacher_args.output=root/'teacher-run'
            teacher_args.internal_development_group=['train2']
            run(teacher_args)
            teacher_output=root/'teacher'
            produce(argparse.Namespace(dataset=dataset,runs=[teacher_args.output],output=teacher_output,device='cpu'))
            teacher_manifest=json.loads((teacher_output/'manifest.json').read_text())
            record=json.loads((dataset/'records/train.json').read_text())
            logits=json.loads((teacher_output/'train.json').read_text())
            validate_teacher(record,teacher_manifest,logits)
            self.assertFalse(logits['gold'])
            logits['record_sha256']='changed'
            with self.assertRaises(ValueError):validate_teacher(record,teacher_manifest,logits)
            args.fine_tune=False
            with self.assertRaises(ValueError):run(args)

if __name__=='__main__':unittest.main()
