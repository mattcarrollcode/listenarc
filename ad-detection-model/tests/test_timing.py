"""Timing features, windows and the timed architecture that the human32 grader loads.

Uses a tiny randomly initialized ModernBERT (no backbone download) and the
cached pinned tokenizer; tests needing the tokenizer skip when it is absent.
"""

from __future__ import annotations

import hashlib
import json
import math
from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np
import torch
from safetensors.torch import save_file
from transformers import ModernBertConfig, ModernBertModel

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads import model as model_module, time_features
from text_ads.data import Episode, Word
from text_ads.model import (TEXT_SCHEMA, TIMED_SCHEMA, ModernBertAdModel, checkpoint_schema,
                            require_full_fine_tuning, window_losses)
from text_ads.windows import fuse_word_logits, make_windows, overlap_weights, pack_windows
from structure_model.data import WindowTokenizer

GOLDEN = Path(__file__).resolve().parent / "fixtures" / "time-features-golden.json"


def tiny_model(*, timing: bool, vocab_size: int = 50368, seed: int = 7) -> ModernBertAdModel:
    torch.manual_seed(seed)
    config = ModernBertConfig(vocab_size=vocab_size, hidden_size=32, intermediate_size=48,
                              num_hidden_layers=3, num_attention_heads=2,
                              global_attn_every_n_layers=3, local_attention=8,
                              max_position_embeddings=256, pad_token_id=50283)
    config._attn_implementation = "sdpa"
    return ModernBertAdModel(ModernBertModel(config), timing=timing)


def cached_tokenizer():
    try:
        return model_module.load_tokenizer()
    except Exception as error:  # not cached on this machine
        raise unittest.SkipTest(f"pinned tokenizer unavailable: {error}")


def episode(episode_id: str, texts: list[str], *, duration: float, ads=(), role="train") -> Episode:
    """Words one second apart; ``ads`` are (first, last) word index spans."""
    labels = [[0, 0, 0] for _ in texts]
    for first, last in ads:
        for index in range(first, last + 1):
            labels[index][0] = 1
        labels[first][1] = labels[last][2] = 1
    words, parts, offset = [], [], 0
    for index, text in enumerate(texts):
        if index:
            parts.append(" ")
            offset += 1
        words.append(Word(f"{episode_id}:{index}", index, text, offset, offset + len(text),
                          float(index), float(index) + 0.9, *labels[index]))
        parts.append(text)
        offset += len(text)
    return Episode(episode_id, role, "".join(parts), tuple(words), duration)


class TimeFeatureTests(unittest.TestCase):
    def test_golden_word_vectors_and_digest(self):
        golden = json.loads(GOLDEN.read_text())
        self.assertEqual((golden["schema"], golden["digest"], golden["count"]),
                         (time_features.SCHEMA, time_features.DIGEST, time_features.COUNT))
        self.assertEqual(hashlib.sha256(golden["spec"].encode()).hexdigest(), golden["digest"])
        for case in golden["word_cases"]:
            with self.subTest(case["name"]):
                self.assertEqual(list(time_features.word_vector(case["start"], case["duration"])),
                                 case["expected"])

    def test_absent_rules(self):
        zeros = (0.0,) * 5
        for start, duration in ((None, 10.0), (1.0, None), (1.0, 0.0), (-1.0, 10.0),
                                (math.nan, 10.0), (1.0, math.inf), (11.5, 10.0)):
            self.assertEqual(time_features.word_vector(start, duration), zeros)
        clamped = time_features.word_vector(10.9, 10.0)
        self.assertEqual(clamped, time_features.word_vector(10.0, 10.0))
        self.assertEqual(clamped[2], 1.0)
        self.assertEqual(clamped[3], 0.0)
        self.assertEqual(clamped[4], 1.0)

    def test_gather_maps_unaligned_tokens_to_zero(self):
        vectors = np.arange(10, dtype=np.float32).reshape(2, 5)
        out = time_features.gather(vectors, np.array([[-1, 0, 1, 1, -1]]))
        self.assertTrue((out[0, 0] == 0).all() and (out[0, 4] == 0).all())
        self.assertTrue((out[0, 2] == out[0, 3]).all())
        self.assertTrue((time_features.gather(vectors, np.array([[0, 1]]), absent=True) == 0).all())
        with self.assertRaises(ValueError):
            time_features.gather(vectors, np.array([[2]]))

    def test_dropout_is_deterministic_and_near_rate(self):
        ids = [f"episode-{i}" for i in range(4000)]
        first = [time_features.dropout_episode(1, 0, eid, rate=0.1) for eid in ids]
        self.assertEqual(first, [time_features.dropout_episode(1, 0, eid, rate=0.1) for eid in ids])
        self.assertAlmostEqual(sum(first) / len(ids), 0.1, delta=0.02)
        self.assertNotEqual(first, [time_features.dropout_episode(1, 1, eid, rate=0.1) for eid in ids])


class WindowFeatureTests(unittest.TestCase):
    def test_overlapping_windows_subwords_and_fusion(self):
        # The structure model's wrapper: transformers 5 dropped the
        # special-token hook that make_windows calls.
        tokenizer = WindowTokenizer(cached_tokenizer())
        texts = ["Sponsorship", "unbelievably", "a", "b", "extraordinarily", "the"] * 8
        ep = episode("e", texts, duration=60.0)
        windows = make_windows(ep, tokenizer, max_length=24, overlap=8)
        self.assertGreater(len(windows), 2)
        packed = pack_windows(ep.episode_id, windows)
        vectors = time_features.episode_vectors(ep)
        features = time_features.gather(vectors, packed.word_index)
        seen = {}
        for w, window in enumerate(windows):
            for t, word_id in enumerate(window.global_word_ids):
                if word_id is None:
                    self.assertTrue((features[w, t] == 0).all())
                    continue
                index = int(word_id.split(":")[1])
                self.assertEqual(packed.word_index[w, t], index)
                np.testing.assert_array_equal(features[w, t], vectors[index])
                seen.setdefault(index, features[w, t])
                np.testing.assert_array_equal(seen[index], features[w, t])
        # Array fusion equals the historical overlap_weights arithmetic.
        logits = np.random.default_rng(3).normal(size=(len(windows), 24, 3)).astype(np.float32)
        fused = fuse_word_logits(packed, logits, len(ep.words))
        weights = overlap_weights(windows)
        for index, word in enumerate(ep.words):
            expected = [sum(float(logits[wi, token, head]) * weight
                            for wi, token, weight in weights[word.id]) for head in range(3)]
            np.testing.assert_allclose(fused[index], expected, rtol=1e-6, atol=1e-6)


class ArchitectureTests(unittest.TestCase):
    def inputs(self, batch=2, length=16):
        generator = torch.Generator().manual_seed(1)
        ids = torch.randint(5, 50000, (batch, length), generator=generator)
        mask = torch.ones_like(ids)
        mask[1, -3:] = 0
        features = torch.rand(batch, length, 5, generator=generator)
        return ids, mask, features

    def test_zero_initialized_timing_equals_text_model(self):
        text = tiny_model(timing=False).eval()
        timed = tiny_model(timing=True).eval()
        missing, unexpected = timed.load_state_dict(text.state_dict(), strict=False)
        self.assertTrue(all(name.startswith("time_mlp.") for name in missing))
        self.assertEqual(unexpected, [])
        ids, mask, features = self.inputs()
        with torch.no_grad():
            for a, b in zip(text(ids, mask), timed(ids, mask, features)):
                torch.testing.assert_close(a, b, rtol=0, atol=1e-6)
        with self.assertRaisesRegex(ValueError, "requires time_features"):
            timed(ids, mask)
        with self.assertRaisesRegex(ValueError, "does not accept"):
            text(ids, mask, features)

    def test_full_parameter_gradients_and_updates(self):
        model = tiny_model(timing=True)
        receipt = require_full_fine_tuning(model)
        self.assertEqual(receipt["total_parameters"], receipt["trainable_parameters"])
        before = {name: value.detach().clone() for name, value in model.named_parameters()}
        optimizer = torch.optim.AdamW(model.parameters(), lr=1e-2)
        ids, mask, features = self.inputs()
        labels = torch.randint(0, 2, (2, 16, 3)).float()
        supervised = mask.bool()
        grads = {}
        for _ in range(2):
            loss = window_losses(model(ids, mask, features), labels, supervised, pos_weight=5).sum()
            loss.backward()
            for name, parameter in model.named_parameters():
                grads[name] = parameter.grad.detach().clone()
                self.assertTrue(torch.isfinite(parameter.grad).all(), name)
            optimizer.step()
            optimizer.zero_grad()
        groups = ("backbone.embeddings.tok_embeddings", "backbone.layers.0.", "backbone.layers.1.",
                  "backbone.layers.2.", "time_mlp.0.", "time_mlp.2.", "ad_head", "start_head", "end_head")
        for group in groups:
            names = [name for name in before if name.startswith(group)]
            self.assertTrue(names, group)
            self.assertTrue(any(grads[name].abs().sum() > 0 for name in names), f"no gradient: {group}")
            self.assertTrue(any(not torch.equal(before[name], value) for name, value in
                                model.named_parameters() if name in names), f"not updated: {group}")
        for parameter in model.parameters():
            parameter.requires_grad_(False)
            break
        with self.assertRaisesRegex(ValueError, "frozen"):
            require_full_fine_tuning(model)

    def test_checkpoint_schema_and_strict_architecture(self):
        with tempfile.TemporaryDirectory() as directory:
            text = tiny_model(timing=False)
            timed = tiny_model(timing=True)
            paths = {}
            for name, value, schema in (("text", text, TEXT_SCHEMA), ("timed", timed, TIMED_SCHEMA),
                                        ("legacy", text, None)):
                paths[name] = Path(directory) / f"{name}.safetensors"
                save_file({k: v.contiguous() for k, v in value.state_dict().items()}, str(paths[name]),
                          metadata={"schema": schema} if schema else None)
            self.assertEqual(checkpoint_schema(paths["timed"]), TIMED_SCHEMA)
            self.assertEqual(checkpoint_schema(paths["text"]), TEXT_SCHEMA)
            self.assertEqual(checkpoint_schema(paths["legacy"]), TEXT_SCHEMA)
            with self.assertRaises(RuntimeError):
                tiny_model(timing=True).load_state_dict(text.state_dict(), strict=True)
            with self.assertRaises(RuntimeError):
                tiny_model(timing=False).load_state_dict(timed.state_dict(), strict=True)

    def test_microbatch_gradients_match_single_window_loop(self):
        ids, mask, features = self.inputs(batch=3)
        mask[2, 5:] = 0
        labels = torch.randint(0, 2, (3, 16, 3)).float()
        supervised = torch.zeros(3, 16, dtype=torch.bool)
        supervised[0, 1:10] = supervised[1, 3:4] = supervised[2, 1:5] = True  # uneven counts
        def gradients(chunks):
            model = tiny_model(timing=True)
            model.time_mlp[2].weight.data.normal_(std=0.1)
            for rows in chunks:
                losses = window_losses(model(ids[rows], mask[rows], features[rows]),
                                       labels[rows], supervised[rows], pos_weight=5)
                (losses.sum() / 16).backward()
            return {name: p.grad.clone() for name, p in model.named_parameters()}
        one = gradients([[0], [1], [2]])
        batched = gradients([[0, 1, 2]])
        for name in one:
            torch.testing.assert_close(one[name], batched[name], rtol=1e-4, atol=1e-6)


if __name__ == "__main__":
    unittest.main()
