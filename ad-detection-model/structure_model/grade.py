"""Grade a trained structure model on human32's ads, the way timing-v1 was.

    python -m structure_model.grade freeze RUN --base BASE --out OUT
    python -m structure_model.grade evaluate OUT

``RUN`` is a sweep run directory (``params.npz``, ``vocab.json``,
``result.json``). ``freeze`` makes every prediction before any manual review
is opened: the decoder is chosen on the selection role and calibrated on the
calibration role (text-corpus-v1 ad labels, held-out episodes excluded), the
duration prior is fit on the training role, and the 32 human32 predictions
and a candidate receipt are written. ``evaluate`` then grades the receipt
with ``text_ads.evaluate`` and nothing else. Human32 is graded once per frozen
candidate and is never used to choose anything.

The ad evidence per word: ``ad`` is the logit of P(ad); ``ad_start`` is the
logit of a chapter starting at the word; ``ad_end`` is that of one starting
at the next word. Inference runs the PyTorch mirror of the model (MPS when
available), which matches the JAX model to 1e-5.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict
import json
from pathlib import Path

import numpy as np

from structure_model import data as D
from structure_model import model as M
from structure_model import prune as P
from structure_model import t5gemma2 as T
from text_ads import time_features
from text_ads.windows import make_windows

TOKENIZER = "google/t5gemma-2-270m-270m"
ROOT = Path("data")
CORPUS = Path("data/structure-corpus-v1")
# text-corpus-v1's frozen split; the structure corpus uses the same roles.
SPLIT = Path("runs/timing-v1-final/8fb4de3cc7a443eaa9bdc9d880936416-timed-seed-20260926-lr-2e-05-epoch-5/"
             "split-audit.json")
CLIP = 20.0
PACKAGE = Path(__file__).resolve().parents[1]
CODE_FILES = tuple(PACKAGE / name for name in (
    "structure_model/grade.py", "structure_model/torch_mirror.py", "structure_model/t5gemma2.py",
    "structure_model/model.py", "structure_model/data.py", "structure_model/prune.py",
    "text_ads/windows.py", "text_ads/time_features.py", "text_ads/decode.py",
    "text_ads/calibrate.py", "text_ads/grade.py", "text_ads/evaluate.py"))


def logit(p):
    p = np.clip(p, 1e-9, 1 - 1e-9)
    return np.clip(np.log(p) - np.log1p(-p), -CLIP, CLIP)


class Predictor:
    """Per-word chapter-type and start probabilities from a trained run."""

    def __init__(self, run: Path, base: Path, device: str = "auto"):
        import torch
        from transformers import AutoTokenizer
        from structure_model.torch_mirror import Mirror
        cfg = T.Config.from_dict(json.loads((base / "config.json").read_text()))
        self.vocab = vocab = P.load(run / "vocab.json")
        self.table = P.lookup(vocab, vocab["unk"])
        self.tokenizer = D.WindowTokenizer(AutoTokenizer.from_pretrained(TOKENIZER))
        windows = Path(json.loads((run / "result.json").read_text())["args"]["windows"]).name
        self.length = 4096 if "4k" in windows else 2048
        self.overlap = self.length // 4
        if device == "auto":
            device = "mps" if torch.backends.mps.is_available() else "cpu"
        self.device, self.torch = device, torch
        self.mirror = Mirror(M.load_params(run / "params.npz"), cfg.encoder, cfg.decoder,
                             self.length, D.TITLE_TOKENS).eval().to(device)

    def windows(self, episode):
        """Per window: its word index per token, encoder states, type
        probabilities and start probabilities."""
        torch = self.torch
        vectors = time_features.episode_vectors(episode)
        for window in make_windows(episode, self.tokenizer, max_length=self.length,
                                   overlap=self.overlap):
            index = np.array(window.word_indices, np.int32)
            ids = self.table[np.array(window.input_ids, np.int64)]
            feed = (torch.tensor(ids[None], device=self.device),
                    torch.tensor(np.array(window.attention_mask, np.int32)[None], device=self.device),
                    torch.tensor(time_features.gather(vectors, index)[None], dtype=torch.float32,
                                 device=self.device))
            with torch.no_grad():
                states, type_logits, start_logits = self.mirror.encode(*feed)
            yield (window, index, states,
                   torch.softmax(type_logits[0].float(), -1).cpu().numpy(),
                   torch.sigmoid(start_logits[0].float()).cpu().numpy())

    def words(self, episode, windows=None) -> tuple[np.ndarray, np.ndarray]:
        """``[words, types]`` type probabilities and ``[words]`` start probabilities."""
        n = len(episode.words)
        types, starts = np.full((n, len(D.TYPES)), np.nan), np.full(n, np.nan)
        for window, index, _, probs, start in windows or self.windows(episode):
            for position in np.flatnonzero(np.array(window.supervised_center, bool) & (index >= 0)):
                types[index[position]], starts[index[position]] = probs[position], start[position]
        if np.isnan(starts).any():
            raise ValueError(f"{episode.episode_id}: words without a prediction")
        return types, starts

    def dense(self, episode) -> dict:
        """The ``text_ads.grade`` evidence format."""
        types, starts = self.words(episode)
        following = np.append(starts[1:], 0.5)
        ad, ad_start, ad_end = logit(types[:, D.AD]), logit(starts), logit(following)
        return {"episode_id": episode.episode_id, "words": [
            {"id": w.id, "start": w.start, "end": w.end, "adness_logit": float(ad[i]),
             "start_logit": float(ad_start[i]), "end_logit": float(ad_end[i])}
            for i, w in enumerate(episode.words)]}


def file_sha256(path) -> str:
    from text_ads.calibrate import file_sha256 as sha
    return sha(path)


def freeze(run: Path, base: Path, out: Path, device: str) -> Path:
    from text_ads import grade as G
    from text_ads.calibrate import freeze_candidate
    from text_ads.decode import DecodeConfig, semi_markov
    from huggingface_hub import hf_hub_download
    run, base, out = run.resolve(), base.resolve(), out.resolve()
    if out.exists():
        raise FileExistsError(f"grade output already exists: {out}")
    root = ROOT.resolve()
    corpus_manifest = root / "text-corpus-v1" / "manifest.json"
    benchmark_manifest = root / "human32" / "manifest.json"
    split = json.loads(SPLIT.read_text())
    if (split["corpus_manifest_sha256"] != file_sha256(corpus_manifest)
            or split["benchmark_manifest_sha256"] != file_sha256(benchmark_manifest)):
        raise ValueError("split audit does not match the manifests")
    # Only episodes the structure model trained on, or was selected and
    # calibrated with; held-out episodes take no part.
    used = {role: [] for role in ("train", "selection", "calibration")}
    for doc in D.corpus_docs(CORPUS):
        if not doc["held_out"]:
            used[doc["role"]].append(doc["episode_id"])
    eligible = {role: sorted(set(ids) & set(used[role]))
                for role, ids in split["eligible_roles"].items()}
    rows = json.loads(benchmark_manifest.read_text())["records"]
    predictor = Predictor(run, base, device)
    window = {"max_length": predictor.length, "overlap": predictor.overlap}
    frozen = {"rows": rows, "corpus_manifest": corpus_manifest,
              "benchmark_manifest": benchmark_manifest, "checkpoint": run / "params.npz",
              "eligible_roles": eligible, "window": window}
    prior = G._duration_prior(root, frozen)
    out.mkdir(parents=True)
    G._write_once(out / "roles.json", {"roles": split["frozen_roles"], "eligible_roles": eligible})
    G._write_once(out / "duration-prior.json", {
        "kind": "train-only-duration-prior", "prior": asdict(prior),
        "training_ids": eligible["train"], "corpus_manifest_sha256": file_sha256(corpus_manifest)})
    calibration = G._development_calibration(root, frozen, prior, None, None, None,
                                             predict=predictor.dense)
    G._write_once(out / "calibration.json", calibration)
    decoder = DecodeConfig(**calibration["selected"]["config"])
    G._write_once(out / "export-status.json", {
        "kind": "structure-export-status", "status": "not_exported",
        "evaluation_path": "PyTorch mirror", "checkpoint_sha256": file_sha256(run / "params.npz")})
    predictions = []
    for row in sorted(rows, key=lambda r: r["episode_id"]):
        episode = G.benchmark_episode(row, root / "human32")
        evidence = G._dense_words(episode, predictor.dense(episode))
        spans = semi_markov(evidence, prior, decoder)
        predictions.append({"episode_id": episode.episode_id,
                            "transcript_sha256": row["files"]["transcript"]["sha256"],
                            "spans": [{"start": s.start, "end": s.end} for s in spans]})
        print(f"{episode.episode_id}: {len(spans)} ad spans", flush=True)
    G._write_once(out / "predictions.json", predictions)
    receipt = freeze_candidate(
        checkpoint=run / "params.npz", tokenizer=Path(hf_hub_download(TOKENIZER, "tokenizer.json")),
        export=out / "export-status.json", corpus_manifest=corpus_manifest,
        benchmark_manifest=benchmark_manifest, role_receipt=out / "roles.json",
        calibration_receipt=out / "calibration.json", decoder_config=decoder,
        code_files=CODE_FILES, predictions=out / "predictions.json",
        prediction_ids=[p["episode_id"] for p in predictions])
    receipt["inputs"].update({name: {"path": str(path), "sha256": file_sha256(path)} for name, path in {
        "split_audit": SPLIT.resolve(), "duration_prior": out / "duration-prior.json",
        "base_config": base / "config.json", "vocab": run / "vocab.json",
        "training_result": run / "result.json"}.items()})
    receipt["inference"] = {"path": "PyTorch mirror", "device": predictor.device, **window,
                            "manual_reviews_opened_before_freeze": False}
    G._write_once(out / "candidate-receipt.json", receipt)
    return out / "candidate-receipt.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    f = sub.add_parser("freeze")
    f.add_argument("run", type=Path)
    f.add_argument("--base", type=Path, required=True)
    f.add_argument("--out", type=Path, required=True)
    f.add_argument("--device", default="auto")
    e = sub.add_parser("evaluate")
    e.add_argument("out", type=Path)
    args = parser.parse_args()
    if args.command == "freeze":
        print(freeze(args.run, args.base, args.out, args.device))
    else:
        from text_ads.grade import grade
        metrics = grade(args.out / "candidate-receipt.json", root=ROOT, out=args.out)
        print(json.dumps(metrics["micro"], indent=1))


if __name__ == "__main__":
    main()
