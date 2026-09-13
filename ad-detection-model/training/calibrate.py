"""Development-only PU score calibration, with explicit class-prior uncertainty."""
import argparse
import json
from pathlib import Path
import numpy as np
import torch
from model import pu_loss
from run import atomic_json


def calibrate(run):
    manifest=json.loads((run/'manifest.json').read_text())
    data=np.load(run/'validation-scores.npz')
    logits=torch.logit(torch.tensor(data['scores'],dtype=torch.float32).clamp(1e-6,1-1e-6))
    labels=torch.tensor(np.where(data['annotated_positive'],2,0))
    # Constrain the transform to be monotonic and avoid unbounded confidence.
    parameters=torch.zeros(2,requires_grad=True)
    optimizer=torch.optim.Adam([parameters],lr=.025)
    best=float('inf'); best_parameters=[1.,0.]
    for _ in range(300):
        a=parameters[0].clamp(-1.386294,1.386294).exp()
        b=parameters[1].clamp(-3.,3.)
        loss=pu_loss(a*logits+b,labels,manifest['prior'])
        optimizer.zero_grad(); loss.backward(); optimizer.step()
        if loss.item()<best:
            best=loss.item(); best_parameters=[a.detach().item(),b.detach().item()]
    a,b=best_parameters
    raw=torch.linspace(0,1,1001,dtype=torch.float64)
    calibrated=(a*torch.logit(raw.clamp(1e-6,1-1e-6))+b).sigmoid()
    metadata={'method':'isotonic','knots':[[float(x),float(y)] for x,y in zip(raw,calibrated)]}
    atomic_json(run/'calibration.json',metadata)
    atomic_json(run/'calibration-report.json',{'method':'monotonic_logit_affine_fitted_with_nnPU',
        'parameters':best_parameters,'development_pu_risk':best,'prior_assumption':manifest['prior'],
        'fit_split':'validation','gold_calibration':False,
        'limitation':'Calibration depends on the unverified PU class prior and selective annotation. It does not certify real-world probabilities.'})
    return metadata


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__); parser.add_argument('run',type=Path)
    calibrate(parser.parse_args().run)
