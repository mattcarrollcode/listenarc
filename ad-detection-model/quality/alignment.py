"""Exact-asset ASR word timing and bounded, measured boundary refinement.

Observed ASR times are estimates, not reviewed truth. No fabricated interpolation,
pause snapping or blanket padding. The caller must evaluate this optional ablation.
"""
import argparse,json,math
from pathlib import Path
from .schema import load,digest,canonical_hash,atomic_json,interval


def words_for(record):
    words=[];invalid=0
    for row in record['rows']:
        for w in row.get('words',[]):
            a=w.get('s');b=w.get('e');c=w.get('c')
            valid=all(isinstance(v,(int,float)) and not isinstance(v,bool) and math.isfinite(v) for v in (a,b,c))
            if not valid or not 0<=a<b<=record['audio']['duration'] or not 0<=c<=1 or not isinstance(w.get('t'),str) or len(w['t'].split())!=1:
                # Historical ASR exports sometimes substituted an utterance
                # range for an untimed run; multiword runs are not word alignment.
                invalid+=1;continue
            words.append({'start':a,'end':b,'confidence':c,'text':w['t']})
    words.sort(key=lambda w:(w['start'],w['end']))
    # Overlapping/duplicated ASR runs are ambiguous; never resolve by ordering.
    return words,invalid


def refine(record,predictions,max_shift=.35,min_confidence=.8):
    if not 0<=max_shift<=2 or not 0<=min_confidence<=1:raise ValueError('Invalid alignment limits')
    words,invalid=words_for(record);results=[]
    for value in predictions:
        start,end=interval(value,record['audio']['duration']);original=[start,end];evidence=[]
        for edge,current in [('start',start),('end',end)]:
            overlapping=[w for w in words if w['start']<current<w['end']]
            if len(overlapping)!=1:continue
            w=overlapping[0];target=w[edge]
            if w['confidence']<min_confidence or abs(target-current)>max_shift:continue
            if edge=='start':start=target
            else:end=target
            evidence.append({'edge':edge,'from':current,'to':target,'confidence':w['confidence'],
                'source':'observed_asr_run','word_start':w['start'],'word_end':w['end']})
        results.append({'original':original,'interval':[start,end],'changes':evidence})
    return {'schema':1,'audio_sha256':record['audio']['sha256'],'transcript_sha256':record['transcript']['sha256'],
        'record_sha256':canonical_hash(record),'max_shift':max_shift,'minimum_confidence':min_confidence,
        'invalid_word_runs':invalid,'words':len(words),'predictions':results,'gold':False,'release_eligible':False}


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('record',type=Path)
    p.add_argument('--predictions',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--max-shift',type=float,default=.35);p.add_argument('--min-confidence',type=float,default=.8)
    a=p.parse_args();r=load(a.record,verify_files=True)
    if r['split']=='test':raise ValueError('Alignment experiments use development/challenge data, not sealed test')
    atomic_json(a.output,refine(r,json.loads(a.predictions.read_text()),a.max_shift,a.min_confidence))
