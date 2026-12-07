"""Grade the app's Swift/Core ML structure-model path, the shipping path.

    python -m structure_model.swift_grade inputs {dev,human32} DIR
    (run app/Tests/StructureHarnessTests with DIR)
    python -m structure_model.swift_grade compare DIR
    python -m structure_model.swift_grade freeze DIR --source RECEIPT --parity DEV/parity.json --out OUT
    python -m structure_model.swift_grade evaluate OUT

``inputs dev`` takes the 20 dev parity episodes that ``structure_model.fixtures``
wrote with the PyTorch mirror's probabilities, chapters and ads; ``compare``
checks the Swift outputs against them. Run it first: it proves the harness
before human32 is touched.

``inputs human32`` writes only each human32 transcript and duration (no
review, label or source record is opened). ``freeze`` binds the 32 Swift
predictions to the frozen PyTorch candidate (``RECEIPT``, from
``structure_model.grade``), whose decoder, calibration and duration prior the
app's ``structure-config.json`` carries, and writes a new candidate receipt
before any label is read. ``evaluate`` grades it once with ``text_ads.grade``.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

import numpy as np

ROOT = Path("data")
PARITY = Path("runs/structure-model/parity")
PACKAGE = Path(__file__).resolve().parents[1]
APP_MODEL = PACKAGE.parent / "app/ListenArc/Resources/StructureModel"
CODE_FILES = tuple(PACKAGE / name for name in (
    "structure_model/swift_grade.py", "text_ads/grade.py", "text_ads/evaluate.py"))
SWIFT_FILES = tuple(PACKAGE.parent / name for name in (
    "app/Tests/StructureHarnessTests.swift",
    "app/ListenArc/Sources/StructureModel/StructureModel.swift",
    "app/ListenArc/Sources/StructureModel/ModelTranscript.swift",
    "app/Packages/AdDetectionCore/Sources/AdDetectionCore/StructureInference.swift",
    "app/Packages/AdDetectionCore/Sources/AdDetectionCore/GemmaTokenizer.swift",
    "app/Packages/AdDetectionCore/Sources/AdDetectionCore/TimeFeatures.swift",
    "app/Packages/AdDetectionCore/Sources/AdDetectionCore/ModelInput.swift"))


INFERENCE_PATH = "Swift/CoreML structure model"


def verify_swift(receipt_path: Path) -> None:
    """The Swift episode receipts and bundled model are unchanged since freeze."""
    receipt = json.loads(receipt_path.read_text())
    inference = receipt.get("inference", {})
    if inference.get("path") != INFERENCE_PATH or len(inference.get("swift_episodes", {})) != 32:
        raise ValueError("not a frozen structure-model Swift candidate")
    for eid, entry in inference["swift_episodes"].items():
        if sha256(Path(entry["path"])) != entry["sha256"]:
            raise ValueError(f"{eid}: Swift output changed after freeze")
    for name in ("model_manifest", "model_config", "predictions", "source_candidate_receipt"):
        entry = receipt["inputs"][name]
        if sha256(Path(entry["path"])) != entry["sha256"]:
            raise ValueError(f"{name} changed after freeze")
    check_bundle(Path(receipt["inputs"]["model_manifest"]["path"]).parent)


def check_bundle(directory: Path) -> None:
    """Every bundled resource is the one the manifest names."""
    from text_ads.package import swift_resource_sha256
    for name, entry in json.loads((directory / "manifest.json").read_text())["files"].items():
        if swift_resource_sha256(directory / entry["path"]) != entry["sha256"]:
            raise ValueError(f"bundled {name} does not match the manifest")


def sha256(path: Path) -> str:
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def write_once(path: Path, value) -> None:
    with path.open("x") as stream:
        json.dump(value, stream, indent=1, sort_keys=True)


def dev_inputs(out: Path) -> int:
    count = 0
    for path in sorted(PARITY.glob("*.json")):
        record = json.loads(path.read_text())
        segments: dict[int, list] = {}
        for word in record["words"]:
            index = int(word["id"].rsplit(":", 2)[1][1:])
            segments.setdefault(index, []).append({"t": word["text"], "s": word["start"], "e": word["end"]})
        rows = [{"start": words[0]["s"], "end": words[-1]["e"], "text": "".join(w["t"] for w in words),
                 "words": words} for _, words in sorted(segments.items())]
        write_once(out / f"{record['episode_id']}.json",
                   {"episode_id": record["episode_id"], "duration": record["duration"], "segments": rows})
        count += 1
    return count


def human32_input(base: Path, row: dict) -> dict:
    binding = row["files"]["transcript"]
    path = (base / binding["path"]).resolve()
    if base / "transcripts" not in path.parents or sha256(path) != binding["sha256"]:
        raise ValueError(f"{row['episode_id']}: transcript does not match the manifest")
    transcript = json.loads(path.read_text())
    segments = [{"start": s["start"], "end": s["end"], "text": s["text"],
                 "words": [{k: w[k] for k in ("t", "s", "e", "c") if k in w} for w in s["words"]]}
                for s in transcript["segments"]]
    return {"episode_id": row["episode_id"], "duration": row["duration_seconds"],
            "transcript_sha256": binding["sha256"], "segments": segments}


def human32_inputs(out: Path) -> int:
    base = ROOT.resolve() / "human32"
    rows = json.loads((base / "manifest.json").read_text())["records"]
    for row in rows:
        write_once(out / f"{row['episode_id']}.json", human32_input(base, row))
    return len(rows)


def outputs(directory: Path) -> dict[str, dict]:
    found = {}
    for path in sorted((directory / "inputs").glob("*.json")):
        swift = directory / "swift" / path.name
        if not swift.exists():
            raise FileNotFoundError(f"no Swift output for {path.stem}")
        result = json.loads(swift.read_text())
        if result.get("schema") != "listenarc-structure-harness-v1" or result["input_sha256"] != sha256(path):
            raise ValueError(f"{path.stem}: Swift output is not bound to this input")
        found[result["episode_id"]] = result
    return found


def compare(directory: Path) -> dict:
    """Swift against the PyTorch mirror on the dev parity episodes."""
    report = []
    results = outputs(directory)
    identities = {(r["model_identity"], r["runtime"]) for r in results.values()}
    if len(identities) != 1:
        raise ValueError(f"mixed model or runtime: {identities}")
    (identity, runtime), = identities
    for eid, swift in results.items():
        python = json.loads((PARITY / f"{eid}.json").read_text())
        n = len(python["words"])
        if swift["words"] != n:
            raise ValueError(f"{eid}: {swift['words']} Swift words, {n} Python words")
        types = np.abs(np.array(swift["type_probabilities"]) - np.array(python["type_probabilities"]))
        starts = np.abs(np.array(swift["start_probabilities"]) - np.array(python["start_probabilities"]))
        argmax = (np.argmax(swift["type_probabilities"], 1) != np.argmax(python["type_probabilities"], 1))
        times = np.array([w["start"] for w in python["words"]])
        ends = np.array([w["end"] for w in python["words"]])

        def word(t, edges):
            return int(np.argmin(np.abs(edges - t)))

        py_ads, sw_ads = python["ads"], swift["ads"]
        ads_match = len(py_ads) == len(sw_ads) and all(
            abs(word(a["start"], times) - word(b["start"], times)) <= 1
            and abs(word(a["end"], ends) - word(b["end"], ends)) <= 1 for a, b in zip(py_ads, sw_ads))
        py_ch = [(c["first"], c["type"]) for c in python["chapters"]]
        sw_ch = [(c["first"], c["type"]) for c in swift["chapters"]]
        chapters_match = len(py_ch) == len(sw_ch) and all(
            abs(a[0] - b[0]) <= 1 and a[1] == b[1] for a, b in zip(py_ch, sw_ch))
        report.append({"episode_id": eid, "words": n, "seconds": round(swift["seconds"], 1),
                       "type_max_abs": float(types.max()), "start_max_abs": float(starts.max()),
                       "type_argmax_changed": int(argmax.sum()),
                       "chapters": [len(py_ch), len(sw_ch)], "chapters_match": chapters_match,
                       "ads": [len(py_ads), len(sw_ads)], "ads_match": ads_match})
    summary = {"episodes": len(report), "model_identity": identity, "runtime": runtime,
               "type_max_abs": max(r["type_max_abs"] for r in report),
               "start_max_abs": max(r["start_max_abs"] for r in report),
               "within_0_02": all(max(r["type_max_abs"], r["start_max_abs"]) <= 0.02 for r in report),
               "chapters_match": sum(r["chapters_match"] for r in report),
               "ads_match": sum(r["ads_match"] for r in report),
               "words": sum(r["words"] for r in report),
               "seconds": round(sum(r["seconds"] for r in report), 1)}
    write_once(directory / "parity.json", {"summary": summary, "episodes": report})
    return summary


def freeze(directory: Path, source: Path, parity: Path, out: Path) -> Path:
    from text_ads.evaluate import verify_frozen_artifacts
    directory, source, parity, out = directory.resolve(), source.resolve(), parity.resolve(), out.resolve()
    benchmark = ROOT.resolve() / "human32"
    if out.exists():
        raise FileExistsError(f"grade output already exists: {out}")
    receipt = json.loads(source.read_text())
    verify_frozen_artifacts(receipt)
    rows = json.loads((benchmark / "manifest.json").read_text())["records"]
    ids = {row["episode_id"] for row in rows}
    if len(ids) != 32 or set(receipt.get("prediction_ids", [])) != ids:
        raise ValueError("the source candidate does not cover human32")
    results = outputs(directory)
    if set(results) != ids:
        raise ValueError("Swift outputs do not cover human32 exactly")
    identities = {(r["model_version"], r["model_identity"], r["runtime"]) for r in results.values()}
    if len(identities) != 1:
        raise ValueError(f"mixed model or runtime: {identities}")
    manifest_bytes = (APP_MODEL / "manifest.json").read_bytes()
    manifest = json.loads(manifest_bytes)
    (version, identity, runtime), = identities
    # The app names a model by its artifact ID plus the manifest digest
    # (StructureModelStore); match both, and the manifest must come from
    # the candidate being frozen.
    if (version != manifest["artifactID"]
            or identity != f"{version}-{hashlib.sha256(manifest_bytes).hexdigest()[:12]}"):
        raise ValueError("Swift outputs come from a different model than the bundled one")
    if manifest["provenance"]["candidate_receipt_sha256"] != sha256(source):
        raise ValueError("the bundled model was not packaged from this candidate")
    check_bundle(APP_MODEL)
    proof = json.loads(parity.read_text())["summary"]
    if not proof["within_0_02"] or (proof.get("model_identity"), proof.get("runtime")) != (identity, runtime):
        raise ValueError("no passing dev parity run for this model and runtime")
    by_row = {row["episode_id"]: row for row in rows}
    predictions = []
    for eid in sorted(ids):
        transcript = by_row[eid]["files"]["transcript"]["sha256"]
        given = json.loads((directory / "inputs" / f"{eid}.json").read_text())
        # Rebuild rather than trust the copied hash: the Swift output is
        # bound to this file, so this file must be the transcript.
        if given != human32_input(benchmark, by_row[eid]):
            raise ValueError(f"{eid}: input built from another transcript")
        predictions.append({"episode_id": eid, "transcript_sha256": transcript,
                            "spans": [{"start": s["start"], "end": s["end"]} for s in results[eid]["ads"]]})
    out.mkdir(parents=True)
    write_once(out / "predictions.json", predictions)
    swift = {eid: {"path": str(directory / "swift" / f"{eid}.json"),
                   "sha256": sha256(directory / "swift" / f"{eid}.json")} for eid in sorted(ids)}
    frozen = json.loads(json.dumps(receipt))
    frozen["inputs"]["predictions"] = {"path": str(out / "predictions.json"),
                                       "sha256": sha256(out / "predictions.json")}
    frozen["inputs"]["source_candidate_receipt"] = {"path": str(source), "sha256": sha256(source)}
    frozen["inputs"]["swift_parity"] = {"path": str(parity), "sha256": sha256(parity)}
    frozen["inputs"]["model_manifest"] = {"path": str(APP_MODEL / "manifest.json"),
                                          "sha256": sha256(APP_MODEL / "manifest.json")}
    frozen["inputs"]["model_config"] = {"path": str(APP_MODEL / "structure-config.json"),
                                        "sha256": sha256(APP_MODEL / "structure-config.json")}
    frozen["code"] = {str(path): sha256(path) for path in CODE_FILES + SWIFT_FILES}
    # Not "Swift/CoreML": text_ads.evaluate reserves that for the ModernBERT
    # harness's receipts. verify_swift() checks this path's own receipts.
    frozen["inference"] = {"path": INFERENCE_PATH, "runtime": runtime, "model_version": version,
                           "model_identity": identity, "swift_episodes": swift,
                           "seconds": round(sum(r["seconds"] for r in results.values()), 1),
                           "manual_reviews_opened_before_freeze": False}
    verify_frozen_artifacts(frozen)
    write_once(out / "candidate-receipt.json", frozen)
    return out / "candidate-receipt.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    i = sub.add_parser("inputs")
    i.add_argument("set", choices=("dev", "human32"))
    i.add_argument("directory", type=Path)
    c = sub.add_parser("compare")
    c.add_argument("directory", type=Path)
    f = sub.add_parser("freeze")
    f.add_argument("directory", type=Path)
    f.add_argument("--source", type=Path, required=True)
    f.add_argument("--parity", type=Path, required=True, help="parity.json from compare on the dev set")
    f.add_argument("--out", type=Path, required=True)
    e = sub.add_parser("evaluate")
    e.add_argument("out", type=Path)
    args = parser.parse_args()
    if args.command == "inputs":
        (args.directory / "inputs").mkdir(parents=True, exist_ok=False)
        make = dev_inputs if args.set == "dev" else human32_inputs
        print(f"{make(args.directory / 'inputs')} inputs")
    elif args.command == "compare":
        print(json.dumps(compare(args.directory), indent=1))
    elif args.command == "freeze":
        print(freeze(args.directory, args.source, args.parity, args.out))
    else:
        from text_ads.grade import grade
        verify_swift(args.out / "candidate-receipt.json")
        metrics = grade(args.out / "candidate-receipt.json", root=ROOT, out=args.out)
        print(json.dumps({"micro": metrics["micro"], "gates": metrics["gates"]}, indent=1))


if __name__ == "__main__":
    main()
