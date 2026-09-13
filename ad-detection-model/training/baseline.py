"""Replay frozen V3 with its original line-snapped windows and calibration."""
import json
import time
import numpy as np
import coremltools as ct
from transformers import AutoTokenizer
from run import WORK, episodes, atomic_json
from freeze_baseline import freeze


def run():
    freeze()
    source=WORK/'baseline-v3'
    config=json.loads((source/'AdModel/admodel-config.json').read_text())
    model=ct.models.MLModel(str(source/'AdModel/AdClassifier.mlpackage'),compute_units=ct.ComputeUnit.CPU_ONLY)
    tokenizer=AutoTokenizer.from_pretrained(WORK/'backbone',local_files_only=True,tokenize_chinese_chars=False)
    knots=np.asarray(config['calibration']['knots'])
    started=time.time()
    for episode in episodes('validation'):
        path=source/'validation'/f"{episode['video_id']}.json"
        if path.exists(): continue
        encoded=[ids[:510] for ids in tokenizer([r['text'] for r in episode['rows']],add_special_tokens=False)['input_ids']]
        values=[[] for _ in encoded]
        start=0; windows=0
        failure=None
        while start<len(encoded):
            end=start; count=0
            while end<len(encoded):
                if end>start and count+len(encoded[end])>510: break
                count+=len(encoded[end]); end+=1
                if count>=510: break
            raw=[token for row in encoded[start:end] for token in row]
            ids=np.array([[101]+raw+[102]+[0]*(510-len(raw))],dtype=np.int32)
            mask=np.array([[1]*(len(raw)+2)+[0]*(510-len(raw))],dtype=np.int32)
            output=model.predict({'input_ids':ids,'attention_mask':mask})['var_918'][0]
            if not np.isfinite(output).all():
                failure={'window':windows,'reason':'non_finite_CoreML_output'}
                break
            logits=output[:,1]-output[:,0]
            probability=1/(1+np.exp(-np.clip(logits,-80,80)))
            offset=1
            for row in range(start,end):
                if encoded[row]: values[row].append(float(probability[offset:offset+len(encoded[row])].mean()))
                offset+=len(encoded[row])
            windows+=1
            if end==len(encoded): break
            offset=0; next_start=max(start+1,end-1)
            for row in range(start,end):
                if offset>=config['strideTokens'] and encoded[row]: next_start=row; break
                offset+=len(encoded[row])
            start=max(start+1,next_start)
        if failure:
            atomic_json(path,{'video_id':episode['video_id'],'failure':failure,'scores':None})
            print(json.dumps({'stage':'baseline_failed','id':episode['video_id'],**failure}),flush=True)
            continue
        raw=np.array([np.mean(v) if v else 0 for v in values])
        scores=np.interp(raw,knots[:,0],knots[:,1])
        atomic_json(path,{'video_id':episode['video_id'],'scores':scores.tolist(),
            'positive':[r['label']!='unknown' for r in episode['rows']], 'windows':windows})
        print(json.dumps({'stage':'baseline','id':episode['video_id'],'windows':windows,'elapsed':round(time.time()-started)}),flush=True)


if __name__=='__main__': run()
