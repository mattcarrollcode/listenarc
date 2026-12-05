"""Turn a session's answers into voted chapters, records and a report.

    python -m structure_labels.collect runs/structure/pilot

Writes, per prompt variant, ``<variant>/records.jsonl`` (the structure-corpus
records) and ``report.json`` comparing the variants: answer validity, sample
agreement, chapters per hour, time per type, and boundary agreement with the
publisher chapters that a few corpus episodes have.
"""

import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import statistics

from structure_labels import episodes as E
from structure_labels.convert import record
from structure_labels.validate import parse, repair
from structure_labels.vote import boundary_f1, combine

PUBLISHER_TOLERANCE = 30.0  # seconds


def _f1(predicted: list[float], truth: list[float], tolerance: float) -> float | None:
    if not truth:
        return None
    if not predicted:
        return 0.0
    hit_p = sum(any(abs(p - t) <= tolerance for t in truth) for p in predicted)
    hit_t = sum(any(abs(t - p) <= tolerance for p in predicted) for t in truth)
    precision, recall = hit_p / len(predicted), hit_t / len(truth)
    return 0.0 if precision + recall == 0 else 2 * precision * recall / (precision + recall)


def _publisher_f1(ep, rec, chapters) -> dict:
    """Boundary F1 against publisher chapter starts, raw and with ad time added.

    The publisher's file may lack dynamically inserted ads, so its times can
    run early by the ad time before each point; the second figure adds it.
    """
    starts = [c["start"] for c in rec["chapters"] if c["chapter_start"] and c["type"] != "ad"][1:]
    truth = [c["start"] for c in chapters][1:]
    ads = [(ep.sentences[a.first_sentence].start, ep.sentences[a.last_sentence].end) for a in ep.ads]

    def shifted(t):
        for begin, end in sorted(ads):
            if begin <= t:
                t += end - begin
        return t

    raw = _f1(starts, truth, PUBLISHER_TOLERANCE)
    moved = _f1(starts, [shifted(t) for t in truth], PUBLISHER_TOLERANCE)
    return {"raw": raw, "ad_shifted": moved, "best": max(x for x in (raw, moved) if x is not None)}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--data", type=Path, default=Path("data"))
    args = parser.parse_args()

    job = json.loads((args.run / "job.json").read_text())
    metas = {}
    for line in (args.run / "queue.jsonl").read_text().splitlines():
        row = json.loads(line)
        metas[row["request_id"]] = row["meta"]
    results = [json.loads(l) for l in (args.run / "results.jsonl").read_text().splitlines() if l]
    # A rerun appends a new line for each request that failed; the last wins.
    results = list({r["request_id"]: r for r in results}.values())
    publisher_path = Path("runs/structure/publisher-chapters.json")
    publisher = json.loads(publisher_path.read_text())["episodes"] if publisher_path.exists() else {}
    cat = E.catalog(args.data)
    corrections_path = args.run / "review-corrections.json"
    corrections = {}
    if corrections_path.exists():
        corrections = {eid: e["chapters"] for eid, e in
                       json.loads(corrections_path.read_text())["episodes"].items() if e.get("accepted")}

    stats = defaultdict(lambda: defaultdict(list))
    receipt = {"source": "gemma4", "model": job["model"], "set": job["set"],
               "queue_sha256": job["queue_sha256"], "samples": job["samples"]}
    out_files = {}
    for res in sorted(results, key=lambda r: r["request_id"]):
        v = res["variant"]
        s = stats[v]
        if "error" in res:
            s["request_failed"].append(1)
            continue
        s["request_failed"].append(0)
        meta = metas[res["request_id"]]
        # Re-check the raw answers, so improvements to ``repair`` apply to
        # results already returned from the TPU.
        samples = [a for a, e in (repair(parse(x["text"]), meta) for x in res["samples"]) if not e]
        greedy = next((a for a, e in (repair(parse(t["text"]), meta)
                                      for t in res["greedy_attempts"]) if not e), None)
        res = {**res, "greedy": greedy}
        voted = combine(samples, greedy, meta, job["samples"])
        s["method_" + voted["method"]].append(1)
        if voted["method"] == "failed":
            continue
        ep = E.load(cat, res["episode_id"])
        rec = record(ep, voted, {**receipt, "variant": v})
        if v not in out_files:
            (args.run / v).mkdir(exist_ok=True)
            out_files[v] = (args.run / v / "records.jsonl").open("w")
        out_files[v].write(json.dumps(rec) + "\n")

        attempts = res["greedy_attempts"]
        s["greedy_first_try_valid"].append(int(not attempts[0]["errors"]))
        s["greedy_valid"].append(int(greedy is not None))
        s["sample_valid"].append(len(samples) / max(1, len(res["samples"])))
        if voted["agreement"] is not None:
            s["agreement"].append(voted["agreement"])
        hours = max(ep.duration, 60) / 3600
        labeled = [c for c in rec["chapters"] if c["chapter_start"] and c["type"] != "ad"]
        s["chapters_per_hour"].append(len(labeled) / hours)
        s["seconds"].append(res.get("seconds", 0))
        for c in rec["chapters"]:
            s["type_seconds_" + c["type"]].append(c["end"] - c["start"])
        s["suspected_ad_sentences"].append(len(voted.get("suspected_ads", [])))
        gold = corrections.get(res["episode_id"])
        if gold:
            # Your corrections: boundaries within one sentence, and the share of
            # non-ad time whose type matches.
            mine = [c["start"] for c in voted["chapters"]]
            s["review_boundary_f1"].append(boundary_f1(set(mine[1:]), {c["start"] for c in gold[1:]}))
            def types(chapters):
                out, cs = {}, sorted(chapters, key=lambda c: c["start"])
                for k, c in enumerate(cs):
                    end = cs[k + 1]["start"] if k + 1 < len(cs) else len(meta["ad"])
                    out.update({i: c["type"] for i in range(c["start"], end)})
                return out
            a, b = types(voted["chapters"]), types(gold)
            w = {i: meta["ends"][i] - meta["starts"][i] for i in a if not meta["ad"][i]}
            s["review_type_agreement"].append(
                sum(w[i] for i in w if a.get(i) == b.get(i)) / max(1e-9, sum(w.values())))
        if res["episode_id"] in publisher:
            f1 = _publisher_f1(ep, rec, publisher[res["episode_id"]]["chapters"])
            s["publisher_f1"].append(f1["best"])
    for f in out_files.values():
        f.close()

    report = {}
    for v, s in sorted(stats.items()):
        total_type = sum(sum(x) for k, x in s.items() if k.startswith("type_seconds_"))
        row = {k: round(statistics.mean(x), 3) for k, x in s.items()
               if x and not k.startswith(("type_seconds_", "method_"))}
        row["requests"] = len(s["request_failed"])
        row["methods"] = {k[7:]: len(x) for k, x in s.items() if k.startswith("method_")}
        row["time_share"] = {k[13:]: round(sum(x) / total_type, 3) for k, x in s.items()
                             if k.startswith("type_seconds_") and total_type}
        report[v] = row
    (args.run / "report.json").write_text(json.dumps(report, indent=1))
    for v, row in report.items():
        print(f"{v}: greedy valid {row.get('greedy_valid')}, samples valid {row.get('sample_valid')}, "
              f"agreement {row.get('agreement')}, chapters/hour {row.get('chapters_per_hour')}, "
              f"publisher F1 {row.get('publisher_f1')}, review boundary F1 "
              f"{row.get('review_boundary_f1')}, review type agreement {row.get('review_type_agreement')}")
    print(f"report -> {args.run / 'report.json'}")


if __name__ == "__main__":
    main()
