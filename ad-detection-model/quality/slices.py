"""Predeclared subtype/short-ad recall and ad-free false-skip gates, clustered by group."""
import random
from .metrics import intersect,subtract,seconds,percentile,score_episode,report
from .schema import PAID,canonical_hash

DEFAULT_SPEC={'schema':1,'minimum_groups':5,'minimum_ads':20,'minimum_ad_free_hours':20,
    'recall_floors':{'host_read':.95,'produced':.95,'sponsorship':.9,'short_paid':.9},
    'ad_free_false_events_per_hour':.05,'short_seconds':10,'bootstrap':1000,'seed':17}


def evaluate(records,predictions,spec):
    if spec.get('schema')!=1:raise ValueError('Unknown slice specification')
    if set(predictions)!=set(records):raise ValueError('Missing slice predictions')
    results={};rng=random.Random(spec['seed'])
    for category,target in spec['recall_floors'].items():
        if category not in PAID|{'short_paid'}:raise ValueError('Unknown slice category')
        groups={};count=0
        for r in records.values():
            ads=[s for s in r['review']['spans'] if s['category'] in PAID and
                ((s['end']-s['start']<=spec['short_seconds']) if category=='short_paid' else s['category']==category)]
            if not ads:continue
            truth=[[s['start'],s['end']] for s in ads]
            uncertain=[s.get(edge+'_uncertainty',[s[edge],s[edge]]) for s in ads for edge in ('start','end')]
            truth=subtract(truth,uncertain);count+=len(ads)
            values=groups.setdefault(r['group'],[0.,0.])
            values[0]+=seconds(intersect(truth,predictions[r['id']]))
            values[1]+=seconds(truth)
        keys=sorted(groups);samples=[]
        for _ in range(spec['bootstrap']):
            chosen=[groups[k] for k in rng.choices(keys,k=len(keys))] if keys else []
            denominator=sum(v[1] for v in chosen)
            if denominator:samples.append(sum(v[0] for v in chosen)/denominator)
        denominator=sum(v[1] for v in groups.values());lower=percentile(samples,.025)
        results[category]={'groups':len(groups),'ads':count,'ad_seconds':denominator,
            'ad_time_recall':sum(v[0] for v in groups.values())/denominator if denominator else None,
            'lower_95':lower,'target':target,'passed':len(groups)>=spec['minimum_groups'] and
                count>=spec['minimum_ads'] and lower is not None and lower>=target}
    free=[score_episode(r,predictions[r['id']],gold=r['review']['status']!='machine_reviewed') for r in records.values()
        if not any(s['category'] in PAID|{'ambiguous'} for s in r['review']['spans'])]
    if free:
        value=report(free,bootstrap=spec['bootstrap'],seed=spec['seed'])
        upper=max(value['show_cluster_bootstrap_95']['false_events_per_hour'][1] or 0,
                  value['zero_event_poisson_upper_95'] or 0)
        results['ad_free']={'hours':value['summary']['hours'],'groups':value['summary']['groups'],
            'upper_95':upper,'target':spec['ad_free_false_events_per_hour'],
            'passed':value['summary']['hours']>=spec['minimum_ad_free_hours'] and
                value['summary']['groups']>=spec['minimum_groups'] and upper<=spec['ad_free_false_events_per_hour']}
    else:results['ad_free']={'passed':False,'reason':'No reviewed ad-free episodes'}
    return {'spec_sha256':canonical_hash(spec),'slices':results,'passed':all(v['passed'] for v in results.values())}
