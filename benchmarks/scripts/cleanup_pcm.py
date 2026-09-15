#!/usr/bin/env python3
"""Back up text/provenance, restore-verify it, then optionally remove top100 PCM.

No MP3s, transcripts, checkpoints, labels, or training data are ever removed.
Run with transcription/training writers stopped. Archive paths must be new.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def sha256(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def read(path):
    return json.loads(path.read_text())


def retained_files(root):
    roots = ['benchmarks/data', 'benchmarks/ground_truth', 'benchmarks/scripts',
             'benchmarks/transcribe', 'benchmarks/matrix',
             'ad-detection-model/data/training', 'ad-detection-model/configs',
             'ad-detection-model/training', 'ad-detection-model/prepare_training.py',
             'ad-detection-model/collect.py', 'ad-detection-model/browser_queue.py',
             'ad-detection-model/requirements.lock', 'ad-detection-model/README.md']
    files = []
    for name in roots:
        base = root / name
        if not base.exists():
            continue
        for p in ([base] if base.is_file() else sorted(base.rglob('*'))):
            rel = p.relative_to(root)
            if any(x in rel.parts for x in ('audio', '_pcm_cache', '.build', '__pycache__', '.pytest_cache')):
                continue
            if p.is_symlink():
                raise ValueError(f'Refuse to omit or dereference symlink: {p}')
            if p.is_file():
                files.append(p)
    files.extend(p for p in sorted((root / 'benchmarks').glob('*.md')) if p.is_file())
    return sorted(set(files))


def candidates(root):
    root = root.resolve()
    manifest = read(root / 'benchmarks/data/top100/manifest.json')
    episodes = {r['slug']: r for r in manifest['episodes']}
    result = []
    cache = root / 'benchmarks/data/transcripts/top100/_pcm_cache'
    if cache.is_symlink():
        raise ValueError('PCM cache must not be a symlink')
    for pcm in sorted(cache.glob('*')):
        if pcm.is_symlink() or not pcm.is_file() or not pcm.name.endswith('-16k-mono.wav'):
            raise ValueError(f'Unexpected cache entry: {pcm}')
        slug = pcm.name.removesuffix('-16k-mono.wav')
        row = episodes[slug]
        transcript = (root / 'benchmarks' / row['transcript']).resolve()
        expected = root / 'benchmarks/data/transcripts/top100' / (slug + '.json')
        if transcript != expected:
            raise ValueError(f'Unexpected transcript path: {transcript}')
        data = read(transcript)
        state = read(transcript.with_name(slug + '.state.json'))
        if not (state['complete'] and state['slug'] == data['slug'] == slug
                and data['segmentCount'] == len(data['segments']) == state['segmentsWritten']
                and data['segments']):
            raise ValueError(f'Incomplete or inconsistent transcript: {slug}')
        audio = (root / 'benchmarks' / row['audio']).resolve()
        audio.relative_to(root / 'benchmarks/data/audio')
        if sha256(audio) != row['audioSha256']:
            raise ValueError(f'Original audio hash mismatch: {slug}')
        s = pcm.stat()
        result.append({'path': str(pcm.relative_to(root)), 'size': s.st_size,
                       'mtime_ns': s.st_mtime_ns, 'inode': s.st_ino,
                       'audio': str(audio.relative_to(root)), 'audio_sha256': row['audioSha256']})
    return result


def archive_and_verify(root, archive, inventory):
    archive.parent.mkdir(parents=True, exist_ok=True)
    with archive.open('xb') as output:
        with tarfile.open(fileobj=output, mode='w:gz') as tar:
            for name in inventory:
                tar.add(root / name, arcname=name, recursive=False)
    # Actually restore every member, then compare bytes with the source inventory.
    with tempfile.TemporaryDirectory(prefix='corpus-restore-', dir=archive.parent) as tmp:
        dest = Path(tmp)
        with tarfile.open(archive, 'r:gz') as tar:
            names = []
            for member in tar:
                if not member.isfile() or member.name not in inventory or member.name in names:
                    raise ValueError(f'Unexpected archive member: {member.name}')
                target = dest / member.name
                target.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(member) as source, target.open('xb') as output:
                    shutil.copyfileobj(source, output)
                names.append(member.name)
            if set(names) != set(inventory):
                raise ValueError('Archive inventory mismatch')
        for name, metadata in inventory.items():
            if sha256(dest / name) != metadata['sha256']:
                raise ValueError(f'Restored checksum mismatch: {name}')
    # Prevent removal if a source changed while the backup was being made.
    current = {str(p.relative_to(root)): p for p in retained_files(root)}
    if set(current) != set(inventory):
        raise ValueError('Retained file inventory changed during backup')
    for name, p in current.items():
        if sha256(p) != inventory[name]['sha256']:
            raise ValueError(f'Source changed during backup: {name}')


def run(root, archive, remove=False):
    root = root.resolve()
    archive = archive.resolve()
    pcm = candidates(root)
    inventory = {str(p.relative_to(root)): {'bytes': p.stat().st_size, 'sha256': sha256(p)}
                 for p in retained_files(root)}
    report_path = archive.with_name(archive.name + '.manifest.json')
    if archive.exists() or report_path.exists():
        raise ValueError('Choose a new archive path; existing backups are never overwritten')
    archive.parent.mkdir(parents=True, exist_ok=True)
    report = {'schema': 1, 'files': inventory, 'pcm_candidates': pcm,
              'archive': str(archive), 'restore_verified': False,
              'removed': [], 'note': 'Text recovery archive; original MP3s remain in place. '
              'Top100 is unlabeled; predictions are not ground truth. Existing splits are preserved.'}
    report_path.write_text(json.dumps(report, indent=2) + '\n')
    archive_and_verify(root, archive, inventory)
    report.update(restore_verified=True, archive_sha256=sha256(archive))
    report_path.write_text(json.dumps(report, indent=2) + '\n')
    # Recheck every candidate and its original MP3 immediately before deletion.
    if candidates(root) != pcm:
        raise ValueError('PCM/audio inventory changed; nothing removed')
    if remove:
        for item in pcm:
            path = root / item['path']
            s = path.lstat()
            if path.is_symlink() or (s.st_size, s.st_mtime_ns, s.st_ino) != (item['size'], item['mtime_ns'], item['inode']):
                raise ValueError(f'PCM changed: {path}')
            path.unlink()
            report['removed'].append(item['path'])
            report_path.write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps({'archive': str(archive), 'manifest': str(report_path),
                      'restore_verified': True, 'retained_files': len(inventory),
                      'pcm_files_removed': len(report['removed']),
                      'pcm_bytes': sum(x['size'] for x in pcm)}, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--archive', required=True, type=Path)
    parser.add_argument('--remove-pcm', action='store_true', help='Remove only verified top100 WAV caches')
    args = parser.parse_args()
    run(ROOT, args.archive.expanduser().resolve(), args.remove_pcm)
