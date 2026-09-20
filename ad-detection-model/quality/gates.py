"""Explicit quality release gates. Proxy or synthetic results can never pass."""
import argparse
import json
import math
from pathlib import Path
from .schema import atomic_json


def assess(report,device,parity,joins,minimum_hours=100,minimum_groups=20):
    report=report if isinstance(report,dict) else {}
    device=device if isinstance(device,dict) else {}
    parity=parity if isinstance(parity,dict) else {}
    joins=joins if isinstance(joins,dict) else {}
    failures=[]
    summary=report.get('summary') if isinstance(report.get('summary'),dict) else {}
    ci=report.get('show_cluster_bootstrap_95') if isinstance(report.get('show_cluster_bootstrap_95'),dict) else {}
    finite=lambda value:isinstance(value,(int,float)) and not isinstance(value,bool) and math.isfinite(value)
    def bound(metric,index):
        interval=ci.get(metric)
        if not isinstance(interval,(list,tuple)) or len(interval)!=2 or not all(finite(v) for v in interval):return None
        if not 0<=interval[0]<=interval[1]:return None
        return interval[index]
    if report.get('gold') is not True:failures.append('independently_reviewed_gold')
    if report.get('split')!='test':failures.append('sealed_test')
    if not finite(summary.get('hours')) or summary.get('hours')<minimum_hours:failures.append('evaluation_hours')
    if not finite(summary.get('groups')) or summary.get('groups')<minimum_groups:failures.append('independent_groups')
    if not finite(summary.get('breaks')) or summary.get('breaks')<100:failures.append('ad_break_sample')
    for metric,target in [('ad_time_recall',.95),('complete_break_rate',.9)]:
        value=bound(metric,0)
        if not finite(value) or value<target:failures.append(metric)
    for metric,target in [('content_loss_rate',.0005),('false_events_per_hour',.05),
                          ('start_absolute_error_p95',2),('end_absolute_error_p95',2)]:
        value=bound(metric,1)
        if metric=='false_events_per_hour' and report.get('zero_event_poisson_upper_95') is not None:
            upper=report['zero_event_poisson_upper_95']
            value=max(value,upper) if finite(value) and finite(upper) else None
        if not finite(value) or value>target:failures.append(metric)
    # Evidence must refer to the same candidate, not a prior model/device run.
    identity=report.get('candidate_identity')
    for name,evidence in [('device',device),('parity',parity),('audible_joins',joins)]:
        if not identity or evidence.get('candidate_identity')!=identity or evidence.get('passed') is not True:
            failures.append(name)
    export_identity=parity.get('export_manifest_sha256')
    if not export_identity or device.get('export_manifest_sha256')!=export_identity or joins.get('export_manifest_sha256')!=export_identity:
        failures.append('qualified_export_identity')
    if device.get('physical_device') is not True:failures.append('physical_device')
    if device.get('oldest_supported') is not True or device.get('background_passed') is not True:failures.append('device_coverage')
    if joins.get('blind_review') is not True or not isinstance(joins.get('reviewers'),list) or not joins['reviewers'] or not all(isinstance(r,str) and r.strip() for r in joins['reviewers']):failures.append('blind_audible_join_review')
    # Distribution/slice floors must be predeclared and checked independently.
    if report.get('slice_gates_passed') is not True:failures.append('slice_gates')
    return {'schema':1,'candidate_identity':identity,'passed':not failures,'failed_criteria':failures,'export_manifest_sha256':export_identity,
            'limits':{'minimum_hours':minimum_hours,'minimum_groups':minimum_groups},
            'note':'No inference from missing evidence; promotion requires all criteria.'}


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('report','device','parity','joins','output'):p.add_argument('--'+name,type=Path,required=True)
    a=p.parse_args()
    result=assess(*[json.loads(getattr(a,k).read_text()) for k in ('report','device','parity','joins')])
    atomic_json(a.output,result);print(json.dumps(result,indent=2))
    raise SystemExit(0 if result['passed'] else 1)
