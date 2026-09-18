import argparse,copy,json,tempfile,unittest
from pathlib import Path
import torch
from quality.schema import atomic_json,canonical_hash,digest
from quality.learning import SpanVerifier
from quality.verification import Verifier,decode_verified
from quality.verifier import train
from quality.alignment import refine
from test_quality import fixture


class VerificationTests(unittest.TestCase):
    def test_bounded_observed_word_refinement_does_not_invent_timing(self):
        r=fixture();r['rows']=[{'start':0,'end':100,'text':'words','words':[
            {'s':19.9,'e':20.2,'t':'sponsor','c':.99},{'s':39.8,'e':40.1,'t':'offer','c':.99},
            {'s':60,'e':63,'t':'uncertain','c':.2}]}]
        results=refine(r,[[20,40],[61,62]])['predictions']
        self.assertEqual(results[0]['interval'],[19.9,40.1])
        self.assertEqual(results[1]['interval'],[61,62])
        r['rows'][0]['words'].append({'s':19.8,'e':20.3,'t':'overlap','c':.99})
        self.assertEqual(refine(r,[[20,40]])['predictions'][0]['interval'][0],20)

    def test_predeclared_slices_do_not_hide_missing_subtypes(self):
        from quality.slices import evaluate,DEFAULT_SPEC
        r=fixture();spec={**DEFAULT_SPEC,'bootstrap':20}
        result=evaluate({'a':r},{'a':[[20,40]]},spec)
        self.assertFalse(result['passed'])
        self.assertEqual(result['slices']['host_read']['ad_time_recall'],1)
        self.assertFalse(result['slices']['produced']['passed'])
        self.assertFalse(result['slices']['ad_free']['passed'])

    def test_real_verifier_training_inference_and_provenance(self):
        torch.set_num_threads(2)
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);items=[];records={}
            for split in ('train','development'):
                r=fixture();r.update(id=split,group=split,split=split)
                r['rows']=[{'start':i*5,'end':(i+1)*5,'text':'ordinary speech'} for i in range(20)]
                for kind in ('audio','transcript'):
                    p=root/(split+kind);p.write_text(split+kind);r[kind].update(path=str(p),sha256=digest(p))
                atomic_json(root/'records'/f'{split}.json',r);records[split]=r
                producer=root/(split+'-producer.json');atomic_json(producer,{'train_groups':['other'],'development_groups':['another'],
                    'fine_tune':False,'backbone':{'weights':'fixture'},'window':512,'stride':384,'audio':False,
                    'code':{'ad-detection-model/quality/train.py':'fixture'}})
                x=torch.randn(20,4);x[4:8]+=2;p=root/(split+'.pt')
                torch.save({'record_sha256':canonical_hash(r),'embeddings':x,'scores':torch.tensor([.99]*20)},p)
                items.append({'id':split,'audio_sha256':r['audio']['sha256'],'record_sha256':canonical_hash(r),
                    'producer_manifest':str(producer),'producer_manifest_sha256':digest(producer),
                    'features':str(p),'features_sha256':digest(p),'intervals':[[20,40],[0,5],[25,35]]})
            proposals=root/'proposals.json';atomic_json(proposals,{'schema':1,'episodes':items})
            args=argparse.Namespace(dataset=root,proposals=proposals,seed=17,epochs=2,output=root/'verifier')
            train(args)
            manifest=json.loads((args.output/'manifest.json').read_text())
            artifact=root/'verifier.json';atomic_json(artifact,{'run':str(args.output),
                'checkpoint_sha256':digest(args.output/'best.pt'),'manifest_sha256':digest(args.output/'manifest.json'),
                'calibration':{'knots':[[0,0],[1,1]]}})
            verifier=Verifier(artifact);r=records['development']
            probabilities=verifier.scores(r,items[1],[[20,40],[0,5]])
            self.assertEqual(len(probabilities),2);self.assertTrue(all(0<=p<=1 for p in probabilities))
            self.assertEqual(verifier.scores(r,items[1],[]),[])
            # Exercise the real shared Swift decoder and learned verifier together.
            from quality.dataset import ROOT
            policy=json.loads((ROOT/'app/ListenArc/Resources/AdModel/engine-policy.json').read_text())
            policy['passthrough']=False
            policy['decode'].update(mode='span',enterThreshold=.9,stayThreshold=.5)
            request={'id':r['id'],'rows':r['rows'],'duration':100,'mode':'span',
                'probabilities':[.01]*4+[.99]*4+[.01]*12,'trained':{'starts':[],'ends':[],'verification':[]}}
            bundle={'episodes':items}
            accepted=decode_verified(bundle,records,[request],policy,artifact,threshold=0)
            self.assertEqual(accepted[0]['intervals'],[[20,40]])
            rejected=decode_verified(bundle,records,[request],policy,artifact,threshold=1)
            self.assertEqual(rejected[0]['intervals'],[])
            self.assertTrue(any(v['reason']=='span:contextualVerification' for v in rejected[0]['rejected']))
            changed=copy.deepcopy(r);changed['rows'][0]['text']='changed'
            with self.assertRaises(ValueError):verifier.scores(changed,items[1],[[20,40]])
            producer=Path(items[1]['producer_manifest']);metadata=json.loads(producer.read_text())
            metadata['backbone']={'weights':'different'};atomic_json(producer,metadata)
            altered={**items[1],'producer_manifest_sha256':digest(producer)}
            with self.assertRaisesRegex(ValueError,'encoder contract'):verifier.scores(r,altered,[[20,40]])
            (args.output/'manifest.json').write_text('{}')
            with self.assertRaises(ValueError):Verifier(artifact)

if __name__=='__main__':unittest.main()
