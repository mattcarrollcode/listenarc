"""Resumable existing-corpus campaign; never downloads additional source data."""
import argparse
import json
from run import WORK, cache, train, atomic_json
from evaluate import evaluate


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--research', action='store_true',
        help='Also compare rich timestamps and repeat finalists with additional seeds')
    args = parser.parse_args()
    cache()
    reports = []
    modes = ('local','none','fraction','rich') if args.research else ('local','none','fraction')
    for mode in modes:
        train(mode,.05,17,8)
        reports.append(evaluate(WORK/'runs'/f'{mode}-p0.05-s17','validation'))
        atomic_json(WORK/'comparisons.json',reports)
    ranked = sorted(reports,key=lambda r:r['selected_on_development_only']['annotation_f1_proxy'],reverse=True)
    for report in ranked[:2] if args.research else []:
        mode = report['run'].split('-')[0]
        for seed in (29,43):
            train(mode,.05,seed,8)
            reports.append(evaluate(WORK/'runs'/f'{mode}-p0.05-s{seed}','validation'))
            atomic_json(WORK/'comparisons.json',reports)
    selected = max(reports,key=lambda r:r['selected_on_development_only']['annotation_f1_proxy'])
    atomic_json(WORK/'selected.json',selected)
    print(json.dumps({'stage':'campaign_complete','selected':selected['run']}),flush=True)
