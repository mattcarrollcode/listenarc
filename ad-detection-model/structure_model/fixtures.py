"""Parity fixtures for the app's Swift structure-model path.

    python -m structure_model.fixtures RUN --base BASE --package PACKAGE \
        --swift-out FIXTURE.json --harness-out DIR [--episodes 20]

Episodes come from the selection and calibration roles of
``structure-corpus-v1`` (never human32, never held out). Everything is
computed by the PyTorch mirror and the Python decoders the grade used.

- ``--swift-out``: a small fixture for ``AdDetectionCore``'s tests. Tokenizer
  cases (ids and Unicode-scalar offsets) and, for a one-window and a
  two-window episode (the shortest and the fourth shortest),
  each word's owner window and position, its type and start probabilities,
  and the decoded chapters and ad intervals.
- ``--harness-out``: one JSON per episode (words, duration, chapters with
  titles, ad intervals and per-word probabilities) for the app's opt-in
  Core ML harness.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np

from structure_model import chapters as C
from structure_model import data as D
from structure_model.grade import CORPUS, ROOT, Predictor, logit

TOKENIZER_CASES = [
    "Hello world, it's  ünïcode 🎙️ test.", "a", "  leading and trailing  ",
    "Line one\nline two\t\ttabbed", "<b>bold</b> and <unused3> tokens", "naïve café — “quotes” ½ 😀",
    "Don't stop: 3.14, $20, 50% off!", "ＦＵＬＬＷＩＤＴＨ ｔｅｘｔ", "ąčęėįšųūž 中文 日本語 한국어",
]


def decode_ads(words, types, starts, prior, decoder):
    from text_ads.decode import Word, semi_markov
    following = np.append(starts[1:], 0.5)
    ad, ad_start, ad_end = logit(types[:, D.AD]), logit(starts), logit(following)
    dense = [Word(id=w.id, start=w.start, end=w.end, ad=float(ad[i]), ad_start=float(ad_start[i]),
                       ad_end=float(ad_end[i])) for i, w in enumerate(words)]
    return [{"start": s.start, "end": s.end} for s in semi_markov(dense, prior, decoder)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--package", type=Path, required=True)
    parser.add_argument("--swift-out", type=Path, required=True)
    parser.add_argument("--harness-out", type=Path, required=True)
    parser.add_argument("--episodes", type=int, default=20)
    args = parser.parse_args()
    from text_ads.data import Catalog
    from text_ads.decode import DecodeConfig, DurationPrior
    config = json.loads((args.package / "structure-config.json").read_text())
    threshold = config["chapters"]["start_threshold"]
    ads = config["ads"]
    decoder = DecodeConfig(**{k: v for k, v in ads["decoder"].items() if k != "mode"})
    prior = DurationPrior(**ads["duration_prior"])
    predictor = Predictor(args.run, args.base)
    if predictor.length != config["window"]["length"]:
        raise ValueError("package and run disagree on the window length")
    catalog = Catalog(ROOT)
    docs = [d for d in D.corpus_docs(CORPUS)
            if not d["held_out"] and d["role"] in ("selection", "calibration") and d["status"] != "ads_only"]
    episodes = []
    for doc in docs:
        episode = catalog.episode(doc["episode_id"], role=doc["role"])
        episodes.append((episode.words[-1].end, doc, episode))
    episodes.sort(key=lambda e: (e[0], e[1]["episode_id"]))
    step = max(1, len(episodes) // args.episodes)
    chosen = episodes[::step][:args.episodes]
    tok = predictor.tokenizer
    cases = []
    for text in TOKENIZER_CASES + [e.text[:4000] for _, _, e in chosen[:6]]:
        encoded = tok(text, add_special_tokens=False, return_offsets_mapping=True)
        cases.append({"text": text, "ids": encoded["input_ids"], "offsets": [list(o) for o in encoded["offset_mapping"]]})
    swift_episodes = []
    args.harness_out.mkdir(parents=True, exist_ok=True)
    for rank, (_, doc, episode) in enumerate(chosen):
        windows = list(predictor.windows(episode))
        types, starts = predictor.words(episode, windows)
        times = np.array([w.start for w in episode.words])
        found = C.chapters(times, types, starts, threshold)
        for chapter in found:
            chapter["title"] = C.title(predictor, episode, chapter, windows)
        spans = decode_ads(episode.words, types, starts, prior, decoder)
        words = [{"text": w.text, "start": w.start, "end": w.end, "id": w.id} for w in episode.words]
        record = {"episode_id": episode.episode_id, "duration": episode.duration_seconds, "words": words,
                  "type_probabilities": np.round(types, 6).tolist(),
                  "start_probabilities": np.round(starts, 6).tolist(),
                  "chapters": [{"first": c["first"], "type": c["type"], "title": c["title"]} for c in found],
                  "ads": spans}
        (args.harness_out / f"{episode.episode_id}.json").write_text(json.dumps(record))
        print(f"{episode.episode_id}: {len(words)} words, {len(found)} chapters, {len(spans)} ads", flush=True)
        if rank in (0, 3):
            owner = []
            for index, (window, word_index, _, _, _) in enumerate(windows):
                supervised = np.flatnonzero(np.array(window.supervised_center, bool) & (word_index >= 0))
                owner += [(int(word_index[p]), index, int(p)) for p in supervised]
            owner.sort()
            swift_episodes.append({
                **record, "text": episode.text,
                "char_spans": [[w.char_start, w.char_end] for w in episode.words],
                "token_ids": tok(episode.text, add_special_tokens=False)["input_ids"],
                "window_starts": [w.token_start for w, *_ in windows],
                "owner": [[o[1], o[2]] for o in owner],
                "chapters": [{"first": c["first"], "type": c["type"]} for c in found]})
    args.swift_out.parent.mkdir(parents=True, exist_ok=True)
    args.swift_out.write_text(json.dumps({"tokenizer": cases, "episodes": swift_episodes,
                                          "threshold": threshold}, ensure_ascii=False))


if __name__ == "__main__":
    main()
