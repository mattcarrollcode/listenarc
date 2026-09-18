"""Interval/playback metrics. Uncertain boundary regions are reported separately."""
import math
import random
from .schema import PAID, interval, validate


def union(spans):
    result = []
    for a, b in sorted(spans):
        if b <= a: continue
        if result and a <= result[-1][1]: result[-1][1] = max(b, result[-1][1])
        else: result.append([a, b])
    return result


def seconds(spans): return sum(b-a for a, b in union(spans))


def intersect(a, b):
    return union((max(x, z), min(y, w)) for x, y in union(a) for z, w in union(b)
                 if max(x, z) < min(y, w))


def subtract(a, b):
    out = []
    for start, end in union(a):
        cursor = start
        for x, y in union(b):
            if y <= cursor: continue
            if x >= end: break
            if x > cursor: out.append([cursor, min(x, end)])
            cursor = max(cursor, y)
        if cursor < end: out.append([cursor, end])
    return out


def percentile(values, q):
    if not values: return None
    values = sorted(values)
    pos = (len(values)-1)*q
    lo = int(pos); hi = min(lo+1, len(values)-1)
    return values[lo] + (values[hi]-values[lo])*(pos-lo)


def score_episode(record, predictions, gold=True):
    validate(record, require_gold=gold)
    duration = record['audio']['duration']
    # Empty predictions are valid. Missing predictions are rejected by the caller.
    predicted = union(interval(p, duration) for p in predictions)
    ads = [s for s in record['review']['spans'] if s['category'] in PAID]
    truth = union((s['start'], s['end']) for s in ads)
    uncertain = union(s.get(edge+'_uncertainty', [s[edge], s[edge]])
                      for s in record['review']['spans'] for edge in ('start', 'end'))
    uncertain = union(uncertain + [[s['start'], s['end']] for s in record['review']['spans'] if s['category'] == 'ambiguous'])
    if record['review']['status'] == 'machine_reviewed':
        observed = union((r['start'], r['end']) for r in record['rows'])
        uncertain = union(uncertain + subtract([[0, duration]], observed))
    certain_ads = subtract(truth, uncertain)
    content = subtract([[0, duration]], truth + uncertain)
    lost = intersect(predicted, content)
    residual = subtract(certain_ads, predicted)
    # Break IDs describe consecutive ads, but intervening editorial time stays content.
    breaks = {}
    for s in ads: breaks.setdefault(s.get('break_id') or s['id'], []).append([s['start'], s['end']])
    successes = 0; missed = 0; starts = []; ends = []
    for parts in breaks.values():
        parts = union(parts); a, b = parts[0][0], parts[-1][1]
        matched = [p for p in predicted if seconds(intersect([p], parts)) > 0]
        if not matched:
            missed += 1; continue
        pa, pb = matched[0][0], matched[-1][1]
        starts.append(pa-a); ends.append(pb-b)
        covered = seconds(intersect(predicted, parts)) / seconds(parts)
        longest = max((y-x for x, y in subtract(parts, predicted)), default=0)
        before = seconds(intersect(matched, intersect(content, [[0, a]])))
        after = seconds(intersect(matched, intersect(content, [[b, duration]])))
        inside = seconds(intersect(matched, intersect(content, [[a, b]])))
        successes += covered >= .98 and longest <= 1 and before <= .5 and after <= .5 and inside == 0
    false_overlaps = [seconds(intersect([p], content)) for p in predicted]
    short = [s for s in ads if s['end']-s['start'] <= 10]
    return {'id':record['id'], 'show':record['show'], 'group':record['group'],
        'hours':duration/3600, 'ad_seconds':seconds(certain_ads), 'content_seconds':seconds(content),
        'removed_ad_seconds':seconds(intersect(predicted, certain_ads)),
        'lost_content_seconds':seconds(lost), 'uncertain_seconds':seconds(uncertain),
        'skipped_uncertain_seconds':seconds(intersect(predicted, uncertain)),
        'residual_ad_seconds':seconds(residual), 'breaks':len(breaks),
        'complete_breaks':int(successes), 'missed_breaks':missed,
        'false_events':sum(v > 0 for v in false_overlaps),
        'severe_false_events':sum(v > 1 for v in false_overlaps),
        'start_errors':starts, 'end_errors':ends, 'short_ads':len(short),
        'short_ads_recalled':sum(seconds(intersect(predicted, [[s['start'], s['end']]])) >=
                                  .95*(s['end']-s['start']) for s in short)}


def aggregate(rows):
    def total(k): return sum(r[k] for r in rows)
    def ratio(a, b): return total(a)/total(b) if total(b) else None
    result = {'episodes':len(rows), 'groups':len({r['group'] for r in rows}),
        'hours':total('hours'), 'ad_seconds':total('ad_seconds'), 'breaks':total('breaks'),
        'ad_time_recall':ratio('removed_ad_seconds','ad_seconds'),
        'content_loss_rate':ratio('lost_content_seconds','content_seconds'),
        'false_events_per_hour':ratio('false_events','hours'),
        'severe_false_events_per_hour':ratio('severe_false_events','hours'),
        'complete_break_rate':ratio('complete_breaks','breaks'),
        'short_ad_recall':ratio('short_ads_recalled','short_ads'),
        'missed_breaks':total('missed_breaks'), 'lost_content_seconds':total('lost_content_seconds'),
        'uncertain_seconds':total('uncertain_seconds'),
        'episodes_with_false_skips':sum(r['false_events'] > 0 for r in rows),
        'p95_residual_ad_seconds':percentile([r['residual_ad_seconds'] for r in rows], .95),
        'worst_content_loss_seconds':max((r['lost_content_seconds'] for r in rows), default=0)}
    for edge in ('start','end'):
        errors = [v for r in rows for v in r[edge+'_errors']]
        result[edge+'_absolute_error_p95'] = percentile([abs(v) for v in errors], .95)
        result[edge+'_early_error_p95'] = percentile([-v for v in errors if v < 0], .95)
        result[edge+'_late_error_p95'] = percentile([v for v in errors if v > 0], .95)
    return result


def report(rows, bootstrap=1000, seed=17):
    if not rows: raise ValueError('No evaluated episodes')
    base = aggregate(rows)
    groups = {}
    for row in rows: groups.setdefault(row['group'], []).append(row)
    rng = random.Random(seed); keys = sorted(groups)
    samples = [aggregate([r for key in rng.choices(keys, k=len(keys)) for r in groups[key]])
               for _ in range(bootstrap)]
    metrics = ('ad_time_recall','content_loss_rate','false_events_per_hour','complete_break_rate',
               'start_absolute_error_p95','end_absolute_error_p95')
    bounds = {k:[percentile([s[k] for s in samples if s[k] is not None], .025),
                percentile([s[k] for s in samples if s[k] is not None], .975)] for k in metrics}
    return {'summary':base, 'show_cluster_bootstrap_95':bounds,
        'zero_event_poisson_upper_95':-math.log(.05)/base['hours']
            if not sum(r['false_events'] for r in rows) else None,
        'limitations':['Zero-error bootstrap is degenerate; Poisson bound assumes independent events.',
                      'Matched boundary metrics exclude complete misses, which are reported separately.',
                      'Timestamp metrics alone do not establish audible-join quality.'],
        'by_show':{k:aggregate(v) for k,v in groups.items()}, 'episodes':rows,
        'certified':False}
