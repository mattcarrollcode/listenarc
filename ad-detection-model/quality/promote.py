"""Assemble a qualified release only after recomputing all evidence gates; never install it."""
import argparse,json,shutil,tempfile,os
from pathlib import Path
from .schema import digest,atomic_json
from .gates import assess


def promote(args):
    evidence={k:json.loads(getattr(args,k).read_text()) for k in ('report','device','parity','joins')}
    gate=assess(evidence['report'],evidence['device'],evidence['parity'],evidence['joins'])
    if not gate['passed']:raise ValueError('Release gates failed: '+', '.join(gate['failed_criteria']))
    manifest_path=args.export/'research-manifest.json';manifest=json.loads(manifest_path.read_text())
    if digest(manifest_path)!=gate['export_manifest_sha256'] or manifest['candidate_identity']!=gate['candidate_identity']:
        raise ValueError('Evidence qualifies a different export')
    for name,sha in manifest['files'].items():
        path=args.export/name
        if not path.resolve().is_relative_to(args.export.resolve()) or digest(path)!=sha:raise ValueError('Export changed: '+name)
    if args.output.exists():raise ValueError('Release destination already exists')
    args.output.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent,prefix='.qualified-') as tmp:
        staging=Path(tmp)/'release';shutil.copytree(args.export,staging)
        config=json.loads((staging/'config.json').read_text())
        config.update(experimental=False,gatePassed=True,failedCriteria=[]);atomic_json(staging/'config.json',config)
        descriptor=json.loads((staging/'release.json').read_text());descriptor['configSHA256']=digest(staging/'config.json')
        atomic_json(staging/'release.json',descriptor)
        atomic_json(staging/'qualification.json',{'gate':gate,'source_export_manifest_sha256':digest(manifest_path),
            'evidence':{k:digest(getattr(args,k)) for k in evidence},
            'promotion_changes':['config experimental=false, gatePassed=true, failedCriteria=[]','release config checksum'],
            'files':{str(p.relative_to(staging)):digest(p) for p in staging.rglob('*') if p.is_file()}})
        os.rename(staging,args.output)
    return gate


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('export','report','device','parity','joins','output'):p.add_argument('--'+name,type=Path,required=True)
    print(json.dumps(promote(p.parse_args()),indent=2))
