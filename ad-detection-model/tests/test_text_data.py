"""Data-boundary, role, label and tokenizer-window regression tests."""

import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

import corpus
from text_ads.data import Catalog
from text_ads.splits import audit, require_role
from text_ads.windows import IGNORE, make_windows, overlap_weights


class SplitTokenizer:
    is_fast = True
    pad_token_id = 0

    def num_special_tokens_to_add(self, pair=False):
        return 2

    def __call__(self, text, **_):
        ids, offsets = [], []
        position = 0
        for piece in text.split(" "):
            begin = position
            if piece:
                middle = begin + max(1, len(piece) // 2)
                ids.append(len(ids) + 10)
                offsets.append((begin, middle))
                if middle < begin + len(piece):
                    ids.append(len(ids) + 10)
                    offsets.append((middle, begin + len(piece)))
            position = begin + len(piece) + 1
        return {"input_ids": ids, "offset_mapping": offsets}

    def build_inputs_with_special_tokens(self, ids):
        return [101, *ids, 102]

    def get_special_tokens_mask(self, ids, already_has_special_tokens=False):
        return [1, *([0] * len(ids)), 1]


class RustTemplateTokenizer(SplitTokenizer):
    """Fast-tokenizer behavior where Python special-token builder is a no-op."""

    def __call__(self, text, **kwargs):
        encoded = super().__call__(text)
        if kwargs.get("add_special_tokens", True):
            encoded["input_ids"] = [101, *encoded["input_ids"], 102]
        return encoded

    def build_inputs_with_special_tokens(self, ids):
        return list(ids)


class DataTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.base = self.root / "text-corpus-v1"
        self.human = self.root / "human32"
        self.rows = []
        self.role_rows = []

    def write(self, base, relative, payload):
        path = base / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(payload), encoding="utf-8")
        return {"path": relative, "sha256": corpus.sha256(path)}

    def episode(self, eid, role, *, flag=False, bad_review=False, text=None):
        pieces = text or [" Héllo,", " can't", " repeat", " repeat", " sponsor", " now!"]
        words = [{"id": f"{eid}:s0:w{i}", "text": piece, "start": i * .4,
                  "end": (i + 1) * .4} for i, piece in enumerate(pieces)]
        transcript = {"episode_id": eid, "status": "complete", "audio_sha256": eid * 64,
                      "duration_seconds": len(words) * .4, "text": "".join(pieces),
                      "segments": [{"words": words}]}
        transcript["transcript_sha256"] = corpus.transcript_identity(transcript)
        tfile = self.write(self.base, f"transcripts/{eid}.json", transcript)
        annotation = {"episode_id": eid, "complete": True,
                      "transcript_sha256": transcript["transcript_sha256"],
                      "transcript_file_sha256": tfile["sha256"],
                      "ads": [{"first_word_id": words[min(1, len(words) - 1)]["id"],
                               "last_word_id": words[min(4, len(words) - 1)]["id"]}]}
        files = {"transcript": tfile}
        for slot in ("primary", "independent"):
            files[f"{slot}_review"] = self.write(self.base, f"provenance/reviews/{eid}-{slot}.json",
                                                 {"episode_id": eid, "complete": True})
        annotation["source_review_sha256"] = {
            slot: files[f"{slot}_review"]["sha256"] for slot in ("primary", "independent")}
        if bad_review:
            annotation["source_review_sha256"]["primary"] = "f" * 64
        files["annotation"] = self.write(self.base, f"annotations/{eid}.json", annotation)
        row = {"episode_id": eid, "show": f"Show {eid}", "episode_guid": f"guid-{eid}",
               "audio_sha256": eid * 64, "transcript_content_sha256": transcript["transcript_sha256"],
               "quality_flags": ["bad ASR"] if flag else [], "files": files,
               "source_metadata": {}}
        self.rows.append(row)
        self.role_rows.append({"episode_id": eid, "split": role, "episode_guid": row["episode_guid"],
                               "audio_sha256": row["audio_sha256"]})

    def seal(self):
        self.write(self.base, "manifest.json", {"kind": "listenarc_text_corpus",
                   "training_sources": ["this_manifest_only"], "records": self.rows})
        role_file = self.base / "provenance/full-1000-v3-roles.jsonl"
        role_file.parent.mkdir(parents=True, exist_ok=True)
        role_file.write_text("".join(json.dumps(row) + "\n" for row in self.role_rows))
        self.write(self.base, "SHA256SUMS.json", {
            p.relative_to(self.base).as_posix(): corpus.sha256(p)
            for p in self.base.rglob("*") if p.is_file() and p.name != "SHA256SUMS.json"})
        benchmark = {"episode_id": "human", "show": "Human Show", "episode_guid": "human-guid",
                     "audio_sha256": "c" * 64, "files": {"transcript": self.write(self.human,
                         "transcripts/human.json", {"segments": [{"words": [{"t": "different"}]}]})}}
        self.write(self.human, "manifest.json", {"kind": "listenarc_human32_benchmark",
                   "training_allowed": False, "calibration_allowed": False, "records": [benchmark]})
        return Catalog(self.root, expected_episodes=len(self.rows), expected_benchmark=1,
                       verify=False)

    def test_labels_offsets_and_frozen_role(self):
        self.episode("a", "train")
        catalog = self.seal()
        ep = catalog.episode("a", role="train")
        self.assertEqual(ep.text, " ".join(w.text for w in ep.words))
        self.assertEqual([ep.text[w.char_start:w.char_end] for w in ep.words],
                         [w.text for w in ep.words])
        self.assertEqual([w.ad for w in ep.words], [0, 1, 1, 1, 1, 0])
        self.assertEqual([w.ad_start for w in ep.words], [0, 1, 0, 0, 0, 0])
        self.assertEqual([w.ad_end for w in ep.words], [0, 0, 0, 0, 1, 0])
        with self.assertRaises(ValueError):
            catalog.episode("human", role="train")
        with self.assertRaises(ValueError):
            catalog.episode("a", role="selection")

    def test_flags_and_historical_mismatch_exclude(self):
        self.episode("a", "train", flag=True)
        self.episode("b", "selection", bad_review=True)
        catalog = self.seal()
        self.assertIn("asr_quality_flag", catalog.eligibility("a")["reasons"])
        self.assertIn("historical_review_hash_mismatch", catalog.eligibility("b")["reasons"])
        for eid, role in (("a", "train"), ("b", "selection")):
            with self.assertRaises(ValueError):
                catalog.episode(eid, role=role)

    def test_windows_cover_every_word_once_and_preserve_context(self):
        self.episode("a", "train", text=[f" word{i}" for i in range(25)])
        episode = self.seal().episode("a", role="train")
        windows = make_windows(episode, SplitTokenizer(), max_length=12, overlap=4)
        self.assertGreater(len(windows), 1)
        self.assertTrue(all(len(w.input_ids) == 12 for w in windows))
        supervised = [wid for w in windows for wid, value in
                      zip(w.global_word_ids, w.supervised_center) if value]
        self.assertEqual(supervised, [word.id for word in episode.words])
        self.assertEqual(sum(v != IGNORE for w in windows for v in w.ad_labels), 25)
        self.assertEqual(sum(v == 1 for w in windows for v in w.ad_start_labels), 1)
        self.assertEqual(sum(v == 1 for w in windows for v in w.ad_end_labels), 1)
        weights = overlap_weights(windows)
        self.assertEqual(set(weights), set(supervised))
        for choices in weights.values():
            self.assertAlmostEqual(sum(weight for _, _, weight in choices), 1.0)

    def test_single_tiny_window_and_bad_overlap(self):
        self.episode("a", "train", text=[" hi", " there"])
        episode = self.seal().episode("a", role="train")
        self.assertEqual(len(make_windows(episode, SplitTokenizer(), max_length=20, overlap=2)), 1)
        with self.assertRaises(ValueError):
            make_windows(episode, SplitTokenizer(), max_length=4, overlap=2)

    def test_fast_tokenizer_backend_special_template(self):
        self.episode("a", "train")
        episode = self.seal().episode("a", role="train")
        windows = make_windows(episode, RustTemplateTokenizer(), max_length=12, overlap=4)
        self.assertEqual(windows[0].input_ids[0], 101)
        self.assertEqual(windows[0].input_ids[-1], 102)
        self.assertEqual(sum(w.supervised_center.count(True) for w in windows), len(episode.words))

    def test_split_audit_uses_benchmark_input_only(self):
        self.episode("a", "train")
        self.episode("b", "selection", text=[" zebra", " ocean", " rust", " kettle", " velvet", " moon"])
        catalog = self.seal()
        result = audit(catalog)
        self.assertEqual(result["eligible_roles"]["train"], ["a"])
        self.assertEqual(result["eligible_roles"]["selection"], ["b"])
        require_role(result, "a", "train")
        with self.assertRaises(ValueError):
            require_role(result, "human", "train")

    def test_cross_role_duplicate_keeps_selection_and_excludes_train(self):
        self.episode("a", "train")
        self.episode("b", "selection")
        result = audit(self.seal())
        self.assertEqual(result["eligible_roles"]["train"], [])
        self.assertEqual(result["eligible_roles"]["selection"], ["b"])
        self.assertIn("text_hash", result["excluded"]["a"])


if __name__ == "__main__":
    unittest.main()
