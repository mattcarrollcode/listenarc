"""Require compatible frozen encoders across out-of-group verifier producers."""
import json
from pathlib import Path
from .schema import canonical_hash,digest


def producer_contract(item):
    path=Path(item['producer_manifest'])
    if digest(path)!=item['producer_manifest_sha256']:
        raise ValueError('Verifier producer manifest changed')
    manifest=json.loads(path.read_text())
    if manifest.get('fine_tune') is not False:
        raise ValueError('Cross-fold verifier requires a shared frozen encoder')
    return canonical_hash({k:manifest[k] for k in ('backbone','window','stride','audio')} | {
        'embedding_code':manifest['code']['ad-detection-model/quality/train.py']})
