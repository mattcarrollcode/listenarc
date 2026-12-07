"""Run the structure model's fine-tuning sweep on a TPU VM.

    python -m structure_model.session runs/structure-model/sweep-1 \
        --base runs/structure-model/base \
        --windows runs/structure-model/windows-t5g2 --windows-4k runs/structure-model/windows-4k

Works like the labeling session (``structure_labels.session``), whose
helpers it uses. A v6e-1 is queued, spot and on-demand, in several zones;
the first VM to start takes the lock in the bucket and the other requests
are cancelled. The VM (``vm_train.sh``) installs JAX, runs
``structure_model.sweep``, copies its results to the bucket and deletes
itself. If spot capacity is taken back, the session queues again and the
new VM skips the runs already in the bucket. If the sweep fails, the VM is
kept to be fixed. When no VM is kept, the bucket is copied to
``RUN/bucket``, checked, deleted, and the project is checked to be empty.
"""

from __future__ import annotations

import argparse
import io
import json
from pathlib import Path
import tarfile
import time

from structure_labels.session import (
    BUCKET, CHIP_HOUR_ON_DEMAND, require_project, RUNTIME, WAITING, clean_up, ensure_bucket, gcloud, lock_winner, qr_delete,
    qr_state, storage_text, tpu_requests)

# v6e zones this project used for labeling; spot first, on-demand as a
# fallback where the project may run on-demand v6e.
TARGETS = (
    ("v6e-1", "us-east5-a", "spot"), ("v6e-1", "us-east5-b", "spot"),
    ("v6e-1", "us-east1-d", "spot"), ("v6e-1", "us-central1-a", "spot"),
    ("v6e-1", "europe-west4-a", "spot"), ("v6e-1", "us-south1-a", "spot"),
    ("v6e-1", "us-east5-a", "on-demand"), ("v6e-1", "us-south1-a", "on-demand"),
)
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
# What the sweep imports, and nothing that needs torch or transformers.
SHIPPED = ("corpus.py", "text_ads/__init__.py", "text_ads/data.py", "text_ads/windows.py",
           "text_ads/time_features.py", "structure_labels/__init__.py",
           "structure_model/__init__.py", "structure_model/data.py", "structure_model/model.py",
           "structure_model/prune.py", "structure_model/t5gemma2.py", "structure_model/train.py",
           "structure_model/base.py", "structure_model/sweep.py",
           "structure_model/requirements-tpu.txt")


def tar(path: Path, members: dict[str, Path]) -> None:
    """An uncompressed tar (the windows are already compressed)."""
    with tarfile.open(path, "w", dereference=True) as out:
        for arcname, source in members.items():
            out.add(source, arcname=arcname)


def inputs(args, staging: Path) -> list[Path]:
    staging.mkdir(parents=True, exist_ok=True)
    tar(staging / "code.tar", {f"code/{n}": ROOT / n for n in SHIPPED})
    tar(staging / "base.tar", {"base": args.base})
    tar(staging / "corpus.tar", {"corpus/episodes": args.corpus / "episodes"})
    tar(staging / "windows-2k.tar", {"windows-2k": args.windows})
    if args.windows_4k:
        tar(staging / "windows-4k.tar", {"windows-4k": args.windows_4k})
    else:  # an empty archive; the sweep then skips the 4K run
        tarfile.open(staging / "windows-4k.tar", "w").close()
    return sorted(staging.glob("*.tar"))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--windows", type=Path, required=True)
    parser.add_argument("--windows-4k", type=Path)
    parser.add_argument("--corpus", type=Path, default=Path("data/structure-corpus-v1"))
    parser.add_argument("--target", action="append", metavar="TYPE@ZONE[@on-demand]")
    parser.add_argument("--max-hours", type=float, default=6, help="sweep time limit on the VM")
    parser.add_argument("--wait-hours", type=float, default=12)
    parser.add_argument("--attempts", type=int, default=6, help="VMs started, counting preemptions")
    parser.add_argument("--cleanup", action="store_true",
                        help="only copy the bucket here, delete it and check the project")
    args = parser.parse_args()
    require_project()
    prefix = f"train-{args.run.name}-"
    if args.cleanup:
        clean_up(args.run, prefix, kept=None)
        return

    targets = ([(*t.split("@")[:2], t.split("@")[2] if t.count("@") == 2 else "spot")
                for t in args.target] if args.target else list(TARGETS))
    remote = f"{BUCKET}/jobs/{args.run.name}"
    args.run.mkdir(parents=True, exist_ok=True)
    ensure_bucket()
    for path in inputs(args, args.run / "input"):
        gcloud("storage", "cp", str(path), f"{remote}/input/{path.name}", "--quiet")
    gcloud("storage", "rm", f"{remote}/exit-code", "--quiet", check=False)
    print(f"inputs uploaded to {remote}/input", flush=True)

    stamp = time.strftime("%m%d-%H%M")
    hours_total, cost, attempt = 0.0, 0.0, 0
    live: dict[str, tuple[str, str, str]] = {}
    cancelled: dict[str, str] = {}
    winner, winner_zone, kept, vms = None, "", None, []

    def cancel(keep=None):
        for qr, (zone, _, _) in list(live.items()):
            if qr != keep:
                qr_delete(qr, zone)
                cancelled[qr] = zone
                live.pop(qr)

    # A worker from an earlier session keeps running after Ctrl-C. Removing
    # its lock would let a second worker write the same results.
    holder = (storage_text(f"{remote}/lock") or "").strip()
    if holder and holder in tpu_requests(prefix):
        raise RuntimeError(f"{holder} from an earlier session is still working on {remote}; "
                           f"let it finish or delete it before starting again")

    try:
        while True:
            attempt += 1
            if attempt > args.attempts:
                raise RuntimeError("too many VM attempts; see the log in the bucket")
            gcloud("storage", "rm", f"{remote}/lock", "--quiet", check=False)
            gcloud("storage", "rm", f"{remote}/exit-code", "--quiet", check=False)
            for tpu_type, zone, mode in targets:
                tag = "od-" if mode == "on-demand" else ""
                qr = f"{prefix}{stamp}-{attempt}-{tag}{zone.split('-')[1]}{zone[-1]}"
                metadata = ",".join(f"{k}={v}" for k, v in {
                    "job": remote, "tpu-name": qr, "qr-name": qr, "tpu-zone": zone,
                    "max-hours": args.max_hours}.items())
                try:
                    gcloud("compute", "tpus", "queued-resources", "create", qr, f"--zone={zone}",
                           f"--node-id={qr}", f"--accelerator-type={tpu_type}",
                           f"--runtime-version={RUNTIME[tpu_type.split('-')[0]]}",
                           "--scopes=https://www.googleapis.com/auth/cloud-platform",
                           f"--metadata={metadata}",
                           f"--metadata-from-file=startup-script={HERE / 'vm_train.sh'}",
                           f"--valid-until-duration={int(args.wait_hours * 3600)}s",
                           *(["--spot"] if mode == "spot" else []), "--async")
                    live[qr] = (zone, tpu_type, mode)
                    print(f"queued {qr} ({tpu_type} in {zone}, {mode})", flush=True)
                except RuntimeError as error:
                    print(f"{tpu_type} in {zone} ({mode}): not queued: {str(error)[-200:]}",
                          flush=True)
            if not live:
                raise RuntimeError("no target accepted a queued request")

            winner, last, active_since = None, {}, {}
            while winner is None:
                time.sleep(60)
                for qr, (zone, tpu_type, mode) in list(live.items()):
                    state = qr_state(qr, zone)
                    if state != last.get(qr):
                        print(f"{time.strftime('%H:%M')} {tpu_type} {zone} {mode} {state or 'gone'}",
                              flush=True)
                        last[qr] = state
                    if state == "ACTIVE":
                        winner = lock_winner(remote, qr, live, active_since)
                        if winner:
                            break
                        continue
                    if state not in WAITING and state != "UNKNOWN":
                        live.pop(qr)
                if winner is None and not live:
                    raise RuntimeError("every queued request failed or expired")
            cancel(keep=winner)
            zone, tpu_type, mode = live[winner]
            print(f"{winner} is active ({tpu_type} in {zone}, {mode}); training", flush=True)
            vms.append(winner)
            winner_zone = zone

            started, done_before, lost = time.time(), -1, 0
            while True:
                time.sleep(60)
                for qr, qr_zone in list(cancelled.items()):
                    if qr_state(qr, qr_zone) is None:
                        cancelled.pop(qr)
                    else:
                        qr_delete(qr, qr_zone)
                code = storage_text(f"{remote}/exit-code")
                state = qr_state(winner, zone)
                listing = gcloud("storage", "ls", f"{remote}/runs/*/result.json", check=False)
                done = len(listing.split())
                if done != done_before:
                    print(f"{time.strftime('%H:%M')} {state or 'gone'}: {done} runs finished",
                          flush=True)
                    done_before = done
                if code is not None:
                    break
                lost = lost + 1 if state in (None, "SUSPENDING", "SUSPENDED", "FAILED") else 0
                if lost >= 2:
                    break
            hours = (time.time() - started) / 3600
            hours_total += hours
            cost += hours * int(tpu_type.split("-")[1]) * CHIP_HOUR_ON_DEMAND["v6e"]
            if code is not None and code.strip() != "0":
                live.pop(winner, None)
                kept = winner
                print(f"exit code {code.strip()}; VM {winner} in {zone} is kept for a fix. "
                      f"Rerun on it with: sudo bash /tmp/train-job/run.sh. Delete it with: "
                      f"gcloud compute tpus queued-resources delete {winner} "
                      f"--zone={zone} --force", flush=True)
                break
            if code is not None:
                qr_delete(winner, zone)  # the VM deletes itself; this covers a failed delete
                live.pop(winner, None)
                print(f"{winner} finished the sweep and is deleted", flush=True)
                winner = None
                break
            if qr_state(winner, zone) == "ACTIVE":
                kept = winner
                raise RuntimeError(f"{winner} reads ACTIVE again; not deleting it")
            qr_delete(winner, zone)
            live.pop(winner, None)
            print("the VM was taken back; queueing again", flush=True)
    except KeyboardInterrupt:
        print("interrupted; cancelling waiting requests (a running VM is kept)", flush=True)
        raise
    finally:
        if winner and not kept and qr_state(winner, winner_zone) in ("ACTIVE", "UNKNOWN"):
            kept = winner
        cancel(keep=winner)
        gcloud("storage", "cp", f"{remote}/log.txt", str(args.run / "log.txt"), "--quiet",
               check=False)
        summary = {"vms": vms, "kept": kept, "attempts": attempt,
                   "tpu_hours": round(hours_total, 3),
                   "on_demand_cost_ceiling_usd": round(cost, 2)}
        (args.run / "session.json").write_text(json.dumps(summary, indent=1))
        print(f"TPU time {hours_total:.2f} h; at most ${summary['on_demand_cost_ceiling_usd']} "
              f"at on-demand prices. Results in {args.run}", flush=True)
        clean_up(args.run, prefix, kept)


if __name__ == "__main__":
    main()
