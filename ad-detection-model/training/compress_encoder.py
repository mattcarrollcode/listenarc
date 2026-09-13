"""Optional six-bit weight experiment; never replaces the selected FP16 export."""
import json
import time
import numpy as np
import coremltools as ct
from run import WORK, atomic_json


def compress():
    source=WORK/'exports/smoke-fraction/AdClassifier.mlpackage'
    target=WORK/'compression/AdClassifier6bit.mlpackage'
    target.parent.mkdir(parents=True,exist_ok=True)
    model=ct.models.MLModel(str(source),skip_model_load=True)
    configuration=ct.optimize.coreml.OptimizationConfig(global_config=ct.optimize.coreml.OpPalettizerConfig(
        mode='uniform',nbits=6,granularity='per_grouped_channel',group_size=1,channel_axis=0))
    started=time.time()
    compressed=ct.optimize.coreml.palettize_weights(model,config=configuration)
    compressed.save(str(target))
    original=ct.models.MLModel(str(source),compute_units=ct.ComputeUnit.CPU_ONLY)
    candidate=ct.models.MLModel(str(target),compute_units=ct.ComputeUnit.CPU_ONLY)
    errors=[]
    for length in (32,128,510):
        ids=np.array([[101]+[2023,2003,1037,3231]*(length//4)+[102]+[0]*(510-length)],dtype=np.int32)
        if ids.shape[1]!=512: continue
        mask=(ids!=0).astype(np.int32)
        reference=original.predict({'input_ids':ids,'attention_mask':mask})['hidden']
        actual=candidate.predict({'input_ids':ids,'attention_mask':mask})['hidden']
        errors.append({'length':length,'mean_embedding_error':float(np.abs(reference-actual).mean()),
            'maximum_embedding_error':float(np.abs(reference-actual).max())})
    report={'seconds':time.time()-started,'bytes':sum(p.stat().st_size for p in target.rglob('*') if p.is_file()),
        'errors':errors,'selected_for_release':False,
        'limitation':'Synthetic embedding parity only; trained-head and development parity required before release use.'}
    atomic_json(WORK/'compression/report.json',report)
    print(json.dumps(report),flush=True)


if __name__=='__main__': compress()
