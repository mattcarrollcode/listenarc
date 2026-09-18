"""Random-fixture parity for Python features/Core ML and the actual Swift verifier actor."""
import argparse,json,subprocess,tempfile
from pathlib import Path
import torch
from .schema import canonical_hash,atomic_json,digest
from .dataset import ROOT,DEFAULT
from .learning import SpanVerifier,proposal_features
from .export import export_verifier


def run(output):
    torch.set_num_threads(1);torch.manual_seed(17)
    with tempfile.TemporaryDirectory() as tmp:
        tmp=Path(tmp);model=SpanVerifier().eval()
        manifest={'width':768,'train_groups':[],'development_groups':[]}
        atomic_json(tmp/'manifest.json',manifest)
        torch.save({'model':model.state_dict(),'manifest':canonical_hash(manifest)},tmp/'best.pt')
        artifact=tmp/'artifact.json';atomic_json(artifact,{'run':str(tmp),'checkpoint_sha256':digest(tmp/'best.pt'),
            'manifest_sha256':digest(tmp/'manifest.json'),'calibration':{'method':'isotonic','knots':[[0,0],[1,1]]}})
        export_verifier(artifact,tmp)
        sources=ROOT/'app/ListenArc/Sources/AdModel';runner=tmp/'runner'
        subprocess.run(['swiftc','-O','-swift-version','6','-module-cache-path','/private/tmp/listenarc-swift-module-cache',
            str(ROOT/'app/Packages/AdDetectionCore/Sources/AdDetectionCore/DetectionTypes.swift'),
            *[str(sources/f) for f in ['WordPiece.swift','AdModelConfig.swift','AdModelAdapter.swift','AdModelDetector.swift','AdEpisodeAdapter.swift']],
            str(Path(__file__).with_name('VerifierParityMain.swift')),'-o',str(runner)],check=True,capture_output=True,text=True)
        rows=[{'start':i*5,'end':i*5+5,'text':'fixture'} for i in range(30)]
        x=torch.randn(30,768);p=torch.rand(30);spans=[[0,5],[5,10],[25,60],[80,150]]
        inputs=tmp/'inputs.json';atomic_json(inputs,{'rows':rows,'embeddings':x.flatten().tolist(),'probabilities':p.tolist(),'spans':spans})
        raw=subprocess.run([str(runner),str(tmp/'AdVerifier.mlpackage'),str(inputs)],capture_output=True,text=True,check=True)
        actual=json.loads(raw.stdout)
        expected_x=torch.stack([proposal_features(x,rows,p,a,b) for a,b in spans])
        with torch.no_grad():expected_p=model(expected_x).sigmoid()
        feature_error=(expected_x-torch.tensor(actual['features'])).abs().max().item()
        probability_error=(expected_p-torch.tensor(actual['probabilities'])).abs().max().item()
        passed=feature_error<1e-5 and probability_error<.002
        result={'schema':1,'passed':passed,'random_smoke_only':True,'release_eligible':False,
            'maximum_feature_error':feature_error,'maximum_probability_error':probability_error,'spans':len(spans)}
        atomic_json(output,result);print(json.dumps(result))
        if not passed:raise ValueError('Swift verifier parity failed')


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--output',type=Path,default=DEFAULT/'experiments/swift-verifier-smoke.json')
    run(p.parse_args().output)
