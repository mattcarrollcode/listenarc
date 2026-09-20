"""Import a human review without allowing asset, transcript or split mutation."""
import argparse
import copy
import json
from pathlib import Path
from .dataset import DEFAULT
from .schema import load,atomic_json,canonical_hash,check_splits


def ingest(dataset, path):
    candidate=load(path,verify_files=True)
    # IDs are data, never paths supplied by an annotation file.
    entries=[(p,load(p)) for p in (dataset/'records').glob('*.json')]
    # Validate before indexing; a dict would silently discard a duplicate ID.
    check_splits([r for _,r in entries])
    records={r['id']:(p,r) for p,r in entries}
    if candidate['id'] not in records:raise ValueError('Review does not belong to this dataset')
    target,old=records[candidate['id']]
    expected=copy.deepcopy(old);expected['review']=candidate['review']
    if expected!=candidate:raise ValueError('Review may not change assets, transcript, grouping or split')
    check_splits([candidate if r['id']==candidate['id'] else r for _,r in records.values()])
    receipt=dataset/'reviews'/candidate['id']/f'{canonical_hash(candidate)}.json'
    # Immutable snapshots preserve both prior and revised labels for audit.
    atomic_json(dataset/'reviews'/old['id']/f'{canonical_hash(old)}.json',old)
    atomic_json(receipt,candidate)
    atomic_json(target,candidate)
    return receipt


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--dataset',type=Path,default=DEFAULT);p.add_argument('review',type=Path)
    a=p.parse_args();print(ingest(a.dataset,a.review))
