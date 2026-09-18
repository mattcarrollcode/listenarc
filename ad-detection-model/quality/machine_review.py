"""Asset-bound, independent model reviews. Consensus never becomes human gold."""
import argparse
import copy
import json
from pathlib import Path
from .schema import atomic_json, canonical_hash, digest, load, PAID, CATEGORIES


def validate_review(record, review):
    if (review.get('schema') != 1 or review.get('id') != record['id']
            or review.get('basis') != 'transcript_only' or review.get('audio_reviewed') is not False
            or review.get('complete_transcript_review') is not True
            or not review.get('reviewer') or not review.get('model')):
        raise ValueError('Incomplete or misrepresented model review')
    for kind in ('audio', 'transcript'):
        if review.get(kind + '_sha256') != record[kind]['sha256']:
            raise ValueError('Review refers to different ' + kind)
    rows = record['rows']
    if review.get('reviewed_row_ranges') != [[0, len(rows)]]:
        raise ValueError('Review must cover the full transcript')
    covered = set()
    for span in review['spans']:
        a, b = span['start_row'], span['end_row']
        if type(a) is not int or type(b) is not int or not 0 <= a <= b < len(rows):
            raise ValueError('Invalid reviewed row range')
        if covered.intersection(range(a, b + 1)):
            raise ValueError('Overlapping model annotations')
        covered.update(range(a, b + 1))
        if span['category'] not in CATEGORIES or not span.get('note'):
            raise ValueError('Annotation needs a known category and rationale')
        if abs(span['start'] - rows[a]['start']) > .001 or abs(span['end'] - rows[b]['end']) > .001:
            raise ValueError('Model review invented timestamps outside observed row boundaries')
    return review


def row_labels(record, review):
    labels = ['editorial'] * len(record['rows'])
    for span in review['spans']:
        labels[span['start_row']:span['end_row'] + 1] = [span['category']] * (span['end_row'] - span['start_row'] + 1)
    return labels


def consensus(record, reviews, adjudication=None):
    if len(reviews) < 2 or len({v['reviewer'] for v in reviews}) != len(reviews):
        raise ValueError('At least two distinct blinded model reviews required')
    labels = [row_labels(record, validate_review(record, v)) for v in reviews]
    adjudicated = row_labels(record, validate_review(record, adjudication)) if adjudication else None
    if adjudication and adjudication['reviewer'] in {v['reviewer'] for v in reviews}:
        raise ValueError('Adjudication needs a distinct reviewer')
    decisions = []; disagreements = []
    for index, choices in enumerate(zip(*labels)):
        if 'ambiguous' in choices or len({v in PAID for v in choices}) > 1:
            value = 'ambiguous'; disagreements.append(index)
            if adjudicated is not None:
                value = adjudicated[index]
        elif all(v in PAID for v in choices):
            # Paid subtype disagreement is retained in provenance, not invented
            # as an acoustic distinction from text alone.
            value = choices[0] if len(set(choices)) == 1 else 'sponsorship'
        else:
            value = choices[0] if len(set(choices)) == 1 else 'editorial'
        if adjudicated is not None and index not in disagreements:
            if adjudicated[index]=='ambiguous' or (adjudicated[index] in PAID)!=(value in PAID):
                value='ambiguous'
        decisions.append(value)
    spans = []; index = 0; previous_paid_end = -1; break_id = None
    while index < len(decisions):
        value = decisions[index]; end = index + 1
        while end < len(decisions) and decisions[end] == value:
            end += 1
        if value != 'editorial':
            a, b = record['rows'][index]['start'], record['rows'][end - 1]['end']
            if value in PAID:
                if previous_paid_end != index:break_id=f'model-{index}'
                previous_paid_end=end
            spans.append({'id':f'model-{index}-{end}', 'break_id':break_id if value in PAID else f'model-{index}-{end}',
                'start':a, 'end':b, 'category':value,
                'start_uncertainty':[a, a], 'end_uncertainty':[b, b],
                'note':'Independent transcript-review agreement' if value != 'ambiguous' else 'Model reviewers disagree; exclude from supervised targets'})
        index = end
    result = copy.deepcopy(record)
    result['review'] = {'status':'machine_reviewed', 'basis':'transcript_only', 'audio_reviewed':False,
        'complete':True, 'reviewed_ranges':[[0, record['audio']['duration']]],
        'reviewers':[v['reviewer'] for v in reviews], 'spans':spans,
        'model_reviews':[{k:v[k] for k in ('reviewer','model','basis')} | {'sha256':canonical_hash(v)} for v in reviews + ([adjudication] if adjudication else [])],
        'disagreement_rows':disagreements, 'unresolved_rows':[i for i,v in enumerate(decisions) if v=='ambiguous'],
        'adjudicator':adjudication['reviewer'] if adjudication else None, 'gold':False,
        'limitations':['Same-family model errors may correlate.', 'ASR omissions and audible joins were not reviewed.',
                       'Unmarked transcript rows are model-assessed negatives, not human-verified audio negatives.']}
    return result


def build(args):
    result = []
    for path in sorted(args.inputs.glob('*.json')):
        original = load(args.dataset/'records'/path.name, verify_files=True)
        blinded = json.loads(path.read_text())
        if any(blinded[key] != original[key] for key in ('id','audio','transcript','rows')):
            raise ValueError('Blinded input changed')
        reviews = [json.loads((folder/path.name).read_text()) for folder in args.reviews]
        adjudication_path=args.adjudications/path.name if getattr(args,'adjudications',None) else None
        adjudication=json.loads(adjudication_path.read_text()) if adjudication_path and adjudication_path.exists() else None
        record = consensus(original, reviews, adjudication)
        target = args.output/'records'/path.name
        if target.exists() and json.loads(target.read_text()) != record:
            raise ValueError('Consensus records are immutable; choose a new output')
        atomic_json(target, record)
        for review in reviews + ([adjudication] if adjudication else []):
            atomic_json(args.output/'reviews'/review['reviewer']/path.name, review)
        result.append({'id':record['id'], 'split':record['split'], 'rows':len(record['rows']),
            'disagreement_rows':len(record['review']['disagreement_rows']), 'record_sha256':canonical_hash(record)})
    atomic_json(args.output/'manifest.json', {'schema':1,'basis':'independent_model_transcript_reviews',
        'gold':False,'release_eligible':False,'records':result,'code_sha256':digest(Path(__file__))})
    print(json.dumps({'episodes':len(result),'rows':sum(v['rows'] for v in result),
        'disagreement_rows':sum(v['disagreement_rows'] for v in result)},indent=2))


if __name__ == '__main__':
    from .dataset import DEFAULT
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dataset',type=Path,default=DEFAULT)
    for name in ('inputs','output'):parser.add_argument('--'+name,type=Path,required=True)
    parser.add_argument('--adjudications',type=Path)
    parser.add_argument('--reviews',type=Path,nargs='+',required=True)
    build(parser.parse_args())
