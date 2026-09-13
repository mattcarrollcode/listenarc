"""Start/resume a detached collector or ask it to stop after its current operation."""
import argparse
import fcntl
import json
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', choices=['start', 'stop'])
    p.add_argument('--data', type=Path, default=ROOT / 'data')
    args, extra = p.parse_known_args()
    data = args.data.resolve()
    data.mkdir(parents=True, exist_ok=True)
    if args.command == 'stop':
        (data / 'STOP').touch()
        print('Stop requested. Worker will finish its current operation and save status.')
        return
    with (data / 'worker.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            p.exit(2, 'A collector is already running for this dataset.\n')
        (data / 'STOP').unlink(missing_ok=True)
    with (data / 'worker.log').open('ab', buffering=0) as log:
        child = subprocess.Popen([sys.executable, str(ROOT / 'collect.py'), 'run', '--data', str(data), *extra], cwd=ROOT, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    time.sleep(1)
    if child.poll() is not None:
        p.exit(1, f'Worker exited with {child.returncode}; inspect {data / "worker.log"}\n')
    print(json.dumps({'pid': child.pid, 'log': str(data / 'worker.log'), 'status': str(data / 'status.json')}))


if __name__ == '__main__':
    main()
