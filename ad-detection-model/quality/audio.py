"""Local acoustic ablation features, bound to the exact audio hash.

These are measured signal features, not speaker identity or an ad classifier.
"""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import numpy as np
from .schema import load,digest,atomic_json,canonical_hash


def extract(record,output):
    audio=Path(record['audio']['path'])
    if digest(audio)!=record['audio']['sha256']:raise ValueError('Audio hash mismatch')
    identity={'audio_sha256':record['audio']['sha256'],'version':'signal-100ms-v1','rows':canonical_hash(record['rows'])}
    if output.exists():
        saved=json.loads(output.read_text())
        if saved['identity']!=identity:raise ValueError('Stale audio features')
        return saved
    rate=16000;size=1600;frames=[];previous=None
    with tempfile.TemporaryFile() as errors:
        process=subprocess.Popen(['ffmpeg','-v','error','-i',str(audio),'-vn','-ac','1','-ar',str(rate),
                                  '-f','f32le','pipe:1'],stdout=subprocess.PIPE,stderr=errors)
        try:
            pending=b''
            while True:
                block=process.stdout.read(size*4-len(pending))
                if not block:break
                pending+=block
                if len(pending)<size*4:continue
                x=np.frombuffer(pending,dtype='<f4');pending=b''
                if not np.isfinite(x).all():raise ValueError('Nonfinite decoded audio')
                rms=float(np.sqrt(np.mean(x*x)));peak=float(np.max(np.abs(x)))
                zcr=float(np.mean(x[1:]*x[:-1]<0))
                spectrum=np.abs(np.fft.rfft(x*np.hanning(size)))
                spectrum=spectrum/max(float(spectrum.sum()),1e-9)
                flux=float(np.maximum(spectrum-previous,0).sum()) if previous is not None else 0.
                previous=spectrum
                frames.append([np.log10(max(rms,1e-6))/6,peak,zcr,flux])
            if process.wait()!=0:
                errors.seek(0);raise RuntimeError('Audio decode failed: '+errors.read(1000).decode(errors='replace'))
        finally:
            if process.poll() is None:process.kill();process.wait()
            process.stdout.close()
    values=np.asarray(frames,dtype=np.float32).reshape(-1,4)
    features=[]
    for row in record['rows']:
        lo=max(0,int(row['start']*10));hi=min(len(values),max(lo+1,int(np.ceil(row['end']*10))))
        selected=values[lo:hi]
        features.append(np.concatenate((selected.mean(0),selected.std(0))).tolist() if len(selected) else [0.]*8)
    result={'schema':1,'identity':identity,'frame_seconds':.1,'decoded_seconds':len(frames)/10,
            'columns':['log_rms_mean','peak_mean','zero_crossing_mean','spectral_flux_mean',
                       'log_rms_std','peak_std','zero_crossing_std','spectral_flux_std'],
            'features':features,'missing_rows':[i for i,r in enumerate(record['rows']) if r['start']>=len(frames)/10]}
    atomic_json(output,result);return result


def word_boundaries(record):
    """Expose observed ASR word timing for review; do not invent forced alignment."""
    result=[]
    for row in record['rows']:
        for w in row.get('words',[]):
            if all(k in w for k in ('s','e','t')) and 0<=w['s']<w['e']<=record['audio']['duration']:
                result.append({'start':w['s'],'end':w['e'],'text':w['t'],'confidence':w.get('c'),
                               'source':'observed_asr_word'})
    return result


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('record',type=Path);p.add_argument('--output',type=Path,required=True)
    a=p.parse_args();r=load(a.record,verify_files=True)
    if r['split']=='test':raise ValueError('Test feature extraction belongs to the sealed evaluation run')
    result=extract(r,a.output);print(json.dumps({'rows':len(result['features']),'seconds':result['decoded_seconds']}))
