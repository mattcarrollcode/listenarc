"""Copy the currently bundled release to a local immutable rollback artifact."""
import hashlib
from pathlib import Path
import shutil
from run import ROOT, WORK, atomic_json


def freeze():
    source = ROOT.parent/'app/ListenArc/Resources'
    target = WORK/'baseline-v3'
    if (target/'COMPLETE.json').exists():
        return
    target.mkdir(parents=True,exist_ok=True)
    shutil.copytree(source/'AdModel',target/'AdModel',dirs_exist_ok=True)
    shutil.copy2(source/'vocab.txt',target/'vocab.txt')
    hashes = {str(p.relative_to(target)):hashlib.sha256(p.read_bytes()).hexdigest()
        for p in sorted(target.rglob('*')) if p.is_file()}
    atomic_json(target/'COMPLETE.json',{'files':hashes,'source':'currently bundled V3'})


if __name__=='__main__': freeze()
