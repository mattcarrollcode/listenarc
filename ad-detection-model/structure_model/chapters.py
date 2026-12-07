"""Chapter evaluation for a trained structure model (reporting only).

    python -m structure_model.chapters RUN --base BASE --out OUT

- **Decoding**: a chapter starts at a word whose start probability is at
  least the threshold and the highest within 30 s; its type is the argmax of
  the mean type probability over its words. The threshold is picked from a
  fixed grid on the calibration role (boundary F1 against Gemma 4's votes).
- **Held out** (the 10 reviewed pilot and 9 publisher episodes, never
  trained on): per-type F1, time-weighted, and boundary F1 at +-30 s against
  their labels; the publisher episodes also against the publisher's own
  chapter starts (whose times can be shifted by dynamically inserted ads).
- **Proxy**: the same on the selection role, against Gemma 4's votes.
- Every metric is also split by episode duration (under 1 h, 1-2 h, over 2 h).
- **Titles**: a greedy title for every predicted chapter of the held-out and
  selection episodes, in ``chapters.jsonl``, for reading and judging.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np

from structure_model import data as D
from structure_model.grade import CORPUS, Predictor

TOLERANCE = 30.0
THRESHOLDS = (0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95)
PUBLISHER = Path("runs/structure/publisher-chapters.json")


def bucket(seconds: float) -> str:
    return "under 1 h" if seconds < 3600 else "1-2 h" if seconds <= 7200 else "over 2 h"


def decode_starts(times: np.ndarray, starts: np.ndarray, threshold: float) -> list[int]:
    """Word indices of chapter starts (the first word always starts one)."""
    chosen = [0]
    for i in np.argsort(-starts):
        if starts[i] < threshold:
            break
        if all(abs(times[i] - times[j]) > TOLERANCE for j in chosen):
            chosen.append(int(i))
    return sorted(chosen)


def chapters(times, types, starts, threshold) -> list[dict]:
    bounds = decode_starts(times, starts, threshold) + [len(times)]
    return [{"first": a, "last": b - 1, "start": float(times[a]),
             "type": D.TYPES[int(np.argmax(types[a:b].mean(0)))]}
            for a, b in zip(bounds, bounds[1:])]


def match(predicted: list[float], reference: list[float]) -> int:
    """One-to-one matches within the tolerance, closest pairs first."""
    pairs = sorted((abs(p - r), i, j) for i, p in enumerate(predicted)
                   for j, r in enumerate(reference) if abs(p - r) <= TOLERANCE)
    used_p, used_r, hits = set(), set(), 0
    for _, i, j in pairs:
        if i not in used_p and j not in used_r:
            used_p.add(i), used_r.add(j)
            hits += 1
    return hits


def f1(tp, fp, fn):
    return 2 * tp / (2 * tp + fp + fn) if tp + fp + fn else None


class Tally:
    def __init__(self):
        self.boundary = [0, 0, 0]  # hits, predicted, reference
        self.time = {t: [0.0, 0.0, 0.0] for t in D.TYPES}  # tp, fp, fn seconds
        self.episodes = 0

    def add(self, predicted_starts, reference_starts, predicted_type, reference_type, seconds):
        # The episode's own start is not a boundary.
        p = [t for t in predicted_starts if t > predicted_starts[0]] if predicted_starts else []
        r = reference_starts[1:]
        hits = match(p, r)
        self.boundary = [self.boundary[0] + hits, self.boundary[1] + len(p), self.boundary[2] + len(r)]
        known = reference_type >= 0
        for k, name in enumerate(D.TYPES):
            pt, rt = (predicted_type == k) & known, (reference_type == k) & known
            self.time[name][0] += float(seconds[pt & rt].sum())
            self.time[name][1] += float(seconds[pt & ~rt].sum())
            self.time[name][2] += float(seconds[~pt & rt].sum())
        self.episodes += 1

    def result(self) -> dict:
        hits, n_pred, n_ref = self.boundary
        per_type = {t: f1(*v) for t, v in self.time.items()}
        present = [v for t, v in per_type.items() if v is not None and self.time[t][0] + self.time[t][2] > 0]
        return {"episodes": self.episodes,
                "boundary_f1": f1(hits, n_pred - hits, n_ref - hits),
                "boundary_precision": hits / n_pred if n_pred else None,
                "boundary_recall": hits / n_ref if n_ref else None,
                "type_f1": per_type,
                "type_f1_macro": sum(present) / len(present) if present else None,
                "reference_seconds": {t: v[0] + v[2] for t, v in self.time.items()}}


def title(predictor: Predictor, episode, chapter: dict, windows: list) -> str:
    """Greedy title from the window where the chapter starts most centrally."""
    torch = predictor.torch
    best = None
    for window, index, states, _, _ in windows:
        positions = np.flatnonzero(index == chapter["first"])
        if len(positions):
            centrality = min(positions[0], len(index) - positions[0])
            if best is None or centrality > best[0]:
                best = (centrality, index, states)
    _, index, states = best
    span = ((index >= chapter["first"]) & (index <= chapter["last"])).astype(np.int32)
    tok = predictor.tokenizer
    table, kept = predictor.table, predictor.vocab["kept"]
    ids = [tok.bos_token_id] + tok(f"{chapter['type']}:", add_special_tokens=False)["input_ids"]
    prefix = len(ids)
    pruned = [int(table[i]) for i in ids]
    span_t = torch.tensor(span[None], device=predictor.device)
    while len(pruned) < D.TITLE_TOKENS:
        padded = pruned + [int(table[tok.pad_token_id])] * (D.TITLE_TOKENS - len(pruned))
        with torch.no_grad():
            logits = predictor.mirror.decode_title(
                torch.tensor([padded], device=predictor.device), states, span_t)
        nxt = int(logits[0, len(pruned) - 1].argmax())
        if kept[nxt] == tok.eos_token_id:
            break
        pruned.append(nxt)
    return tok.decode([kept[i] for i in pruned[prefix:]], skip_special_tokens=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--device", default="auto")
    parser.add_argument("--no-titles", action="store_true")
    args = parser.parse_args()
    from text_ads.data import Catalog
    args.out.mkdir(parents=True, exist_ok=True)
    predictor = Predictor(args.run, args.base, args.device)
    catalog = Catalog(Path("data"))
    publisher = json.loads(PUBLISHER.read_text())["episodes"]
    docs = [d for d in D.corpus_docs(CORPUS) if d["status"] == "chapters"]
    sets = {"held_out": [d for d in docs if d["held_out"]],
            "selection": [d for d in docs if not d["held_out"] and d["role"] == "selection"],
            "calibration": [d for d in docs if not d["held_out"] and d["role"] == "calibration"]}

    def evaluate(doc):
        episode = catalog.episode(doc["episode_id"], role=doc["role"])
        labels = D.load_labels(doc, [w.id for w in episode.words])
        times = np.array([w.start for w in episode.words])
        ends = np.append(times[1:], episode.words[-1].end)
        windows = list(predictor.windows(episode))
        types, starts = predictor.words(episode, windows)
        reference = reference_starts(doc, episode, times)
        return episode, labels, times, np.maximum(ends - times, 0), windows, types, starts, reference

    # Pick the start threshold on the calibration role.
    calibration = [light(predictor, catalog, d) for d in sets["calibration"]]
    scores = {}
    for threshold in THRESHOLDS:
        tally = Tally()
        for times, seconds, types, starts, reference, reference_type in calibration:
            got = chapters(times, types, starts, threshold)
            tally.add([c["start"] for c in got], reference, expand(got, len(times)),
                      reference_type, seconds)
        scores[threshold] = tally.result()["boundary_f1"] or 0.0
    threshold = max(THRESHOLDS, key=lambda t: (scores[t], -t))
    print(f"start threshold {threshold} (calibration boundary F1 {scores[threshold]:.3f})", flush=True)

    metrics = {"threshold": threshold, "calibration_boundary_f1": scores, "tolerance_seconds": TOLERANCE}
    lines = []
    for name in ("held_out", "selection"):
        tallies = {"all": Tally()}
        publisher_tally = {"all": Tally()}
        for doc in sets[name]:
            episode, labels, times, seconds, windows, types, starts, reference = evaluate(doc)
            got = chapters(times, types, starts, threshold)
            predicted_type = expand(got, len(times))
            reference_type = labels.type.astype(np.int64)
            for key in ("all", bucket(doc["duration"])):
                tallies.setdefault(key, Tally()).add([c["start"] for c in got], reference,
                                                     predicted_type, reference_type, seconds)
            if doc["episode_id"] in publisher:
                pub = [c["start"] for c in publisher[doc["episode_id"]]["chapters"]]
                for key in ("all", bucket(doc["duration"])):
                    publisher_tally.setdefault(key, Tally()).add(
                        [c["start"] for c in got], pub, predicted_type,
                        np.full(len(times), -1), seconds)
            if not args.no_titles:
                for c in got:
                    c["title"] = title(predictor, episode, c, windows)
            spans = [s for s in doc["chapters"] if s.get("chapter_start")]
            lines.append({"set": name, "episode_id": doc["episode_id"], "held_out": doc["held_out"],
                          "duration": doc["duration"],
                          "predicted": [{k: c[k] for k in ("start", "type", "title") if k in c}
                                        for c in got],
                          "reference": [{"start": s["start"], "type": s["type"], "title": s["title"]}
                                        for s in spans]})
            print(f"{name} {doc['episode_id']}: {len(got)} chapters", flush=True)
        metrics[name] = {k: t.result() for k, t in tallies.items()}
        if publisher_tally["all"].episodes:
            metrics[name + "_vs_publisher"] = {
                k: {m: t.result()[m] for m in ("episodes", "boundary_f1", "boundary_precision",
                                               "boundary_recall")}
                for k, t in publisher_tally.items()}
    (args.out / "metrics.json").write_text(json.dumps(metrics, indent=1))
    (args.out / "chapters.jsonl").write_text("".join(json.dumps(l) + "\n" for l in lines))
    print(json.dumps({k: metrics[k]["all"] if isinstance(metrics.get(k), dict) and "all" in metrics[k]
                      else metrics[k] for k in metrics}, indent=1)[:3000])


def expand(got: list[dict], n: int) -> np.ndarray:
    out = np.empty(n, np.int64)
    for c in got:
        out[c["first"]:c["last"] + 1] = D.TYPES.index(c["type"])
    return out


def reference_starts(doc, episode, times) -> list[float]:
    """The labeled chapter starts, led by the episode's own start (Tally drops
    it). Chapter-number changes would also count unlabeled gaps as starts."""
    position = {w.id: i for i, w in enumerate(episode.words)}
    firsts = {position[s["first_word_id"]] for s in doc["chapters"] if s.get("chapter_start")}
    return [float(times[i]) for i in sorted(firsts | {0})]


def light(predictor, catalog, doc):
    """What threshold picking needs, without titles."""
    episode = catalog.episode(doc["episode_id"], role=doc["role"])
    labels = D.load_labels(doc, [w.id for w in episode.words])
    times = np.array([w.start for w in episode.words])
    ends = np.append(times[1:], episode.words[-1].end)
    types, starts = predictor.words(episode)
    reference = reference_starts(doc, episode, times)
    return times, np.maximum(ends - times, 0), types, starts, reference, labels.type.astype(np.int64)


if __name__ == "__main__":
    main()
