"""CPU-only unit checks: no backbone loading, corpus access or training runs."""

from contextlib import redirect_stderr
import io
import json
from pathlib import Path
import random
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import torch
from safetensors.torch import load_file

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads import campaign, selection, train


class DeviceTests(unittest.TestCase):
    def test_auto_priority_and_explicit_devices(self):
        for cuda, mps, expected in ((True, True, "cuda"), (False, True, "mps"),
                                    (False, False, "cpu")):
            with self.subTest(expected=expected), patch.object(torch.cuda, "is_available", return_value=cuda), \
                    patch.object(torch.backends.mps, "is_available", return_value=mps):
                self.assertEqual(train._device(), expected)
                self.assertEqual(train._device("cpu"), "cpu")
                self.assertEqual(train._device(expected), expected)
                for unavailable, available in (("cuda", cuda), ("mps", mps)):
                    if not available:
                        with self.assertRaises(ValueError):
                            train._device(unavailable)
        with self.assertRaises(ValueError):
            train._device("typo")

    def test_precision_validation_and_autocast(self):
        for device in ("cpu", "mps", "cuda"):
            train._validate_precision(device, "fp32")
        for device in ("cpu", "mps"):
            with self.assertRaises(ValueError):
                train._validate_precision(device, "bf16")
        with patch.object(torch.cuda, "is_bf16_supported", return_value=False):
            with self.assertRaises(ValueError):
                train._validate_precision("cuda", "bf16")
        with patch.object(torch.cuda, "is_bf16_supported", return_value=True):
            train._validate_precision("cuda", "bf16")
        with patch.object(torch, "autocast") as autocast:
            with train._autocast("cpu", "fp32"):
                pass
            autocast.assert_not_called()
            train._autocast("cuda", "bf16")
            autocast.assert_called_once_with(device_type="cuda", dtype=torch.bfloat16)

    def test_cuda_rng_roundtrip(self):
        rng = [torch.tensor([1, 2], dtype=torch.uint8)]
        with patch.object(torch.cuda, "get_rng_state_all", return_value=rng):
            state = train._rng_state("cuda")
        expected_python, expected_torch = random.random(), torch.rand(2)
        with patch.object(torch.cuda, "device_count", return_value=1), \
                patch.object(torch.cuda, "set_rng_state_all") as restore:
            train._restore_rng(state, "cuda")
            restore.assert_called_once_with(rng)
        self.assertEqual(random.random(), expected_python)
        self.assertTrue(torch.equal(torch.rand(2), expected_torch))
        with patch.object(torch.cuda, "device_count", return_value=2):
            with self.assertRaisesRegex(ValueError, "device count"):
                train._restore_rng(state, "cuda")

    def test_partial_accumulation_matches_actual_mean_before_clipping(self):
        for count in (3, 16):
            model = torch.nn.Linear(1, 1, bias=False)
            model.weight.data.zero_()
            # Synthetic gradients only: do not run a training loop or model forward.
            model.weight.grad = torch.tensor([[0.2 * count / 16]])
            optimizer = torch.optim.SGD(model.parameters(), lr=1)
            scheduler = Mock()
            train._optimizer_step(model, optimizer, scheduler,
                                  accumulated=count, effective_batch=16)
            self.assertAlmostEqual(model.weight.item(), -0.2, places=6)
            self.assertIsNone(model.weight.grad)
            scheduler.step.assert_called_once()

    def test_optimizer_resume_keeps_noncapturable_step_on_cpu(self):
        for capturable, fused, target in ((False, False, "cpu"), (True, False, "cuda"),
                                        (False, True, "cuda")):
            parameter = object()
            step, moment = Mock(spec=torch.Tensor), Mock(spec=torch.Tensor)
            optimizer = SimpleNamespace(
                param_groups=[{"params": [parameter], "capturable": capturable, "fused": fused}],
                state={parameter: {"step": step, "exp_avg": moment}})
            train._optimizer_to_device(optimizer, "cuda")
            step.to.assert_called_once_with(target)
            moment.to.assert_called_once_with("cuda")

    def test_nonfinite_gradient_cannot_update_parameters(self):
        model = torch.nn.Linear(1, 1, bias=False)
        before = model.weight.detach().clone()
        model.weight.grad = torch.full_like(model.weight, float("nan"))
        optimizer = torch.optim.SGD(model.parameters(), lr=1)
        scheduler = Mock()
        with self.assertRaisesRegex(RuntimeError, "non-finite"):
            train._optimizer_step(model, optimizer, scheduler, accumulated=16, effective_batch=16)
        self.assertTrue(torch.equal(model.weight, before))
        scheduler.step.assert_not_called()

    def test_nonfinite_selection_loss_fails(self):
        import numpy as np
        from text_ads.windows import PackedWindows
        packed = PackedWindows("selection-only", np.ones((1, 4), np.int32), np.ones((1, 4), np.int8),
                               np.zeros((1, 4), np.int32), np.ones((1, 4), bool),
                               np.ones((1, 4), bool), np.zeros((1, 4, 3), np.int8))
        cache = Mock()
        cache.get.return_value = (packed, np.zeros((1, 5), np.float32))
        model = Mock(timing=False, return_value=tuple(torch.full((1, 4), float("nan")) for _ in range(3)))
        split = {"eligible_roles": {"selection": ["selection-only"]}}
        with patch.object(selection, "require_role"), patch.object(selection, "_progress"):
            with self.assertRaisesRegex(FloatingPointError, "selection loss"):
                selection._selection_evaluation(model, Mock(), split, cache, device="cpu", pos_weight=1)
        cache.get.assert_called_once_with("selection-only")


class CheckpointTests(unittest.TestCase):
    def state(self, generation):
        return dict.fromkeys(("config", "inputs_sha256", "model", "optimizer", "scheduler",
                              "history", "best_loss", "best_epoch", "best_model", "next_epoch",
                              "python_rng", "torch_rng"), generation)

    def test_rotation_corruption_fallback_and_recovery(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "training-state.pt"
            train._atomic_torch(path, self.state(1))
            train._atomic_torch(path, self.state(2))
            self.assertEqual(train._load_checkpoint(path), (self.state(2), False))
            path.write_bytes(b"truncated")
            warning = io.StringIO()
            with redirect_stderr(warning):
                state, fallback = train._load_checkpoint(path)
            self.assertEqual(state, self.state(1))
            self.assertTrue(fallback)
            self.assertIn("WARNING", warning.getvalue())
            train._atomic_torch(path, self.state(3), preserve_previous=fallback)
            self.assertEqual(torch.load(path.with_suffix(".previous.pt"), weights_only=False), self.state(1))
            self.assertEqual(train._load_checkpoint(path), (self.state(3), False))

    def test_failed_replace_leaves_latest_readable(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "training-state.pt"
            train._atomic_torch(path, self.state(1))
            with patch.object(train.os, "replace", side_effect=OSError("volume disconnected")):
                with self.assertRaises(OSError):
                    train._atomic_torch(path, self.state(2))
            self.assertEqual(train._load_checkpoint(path), (self.state(1), False))

    def test_both_unreadable_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(RuntimeError, "No readable training checkpoint"):
                train._load_checkpoint(Path(directory) / "training-state.pt")

    def test_fallback_restores_exact_older_best_weights(self):
        with tempfile.TemporaryDirectory() as directory:
            run = Path(directory)
            path = run / "training-state.pt"
            older = train._save_best_model(run, {"weight": torch.tensor([1.0])}, 1)
            state = self.state(1)
            state.update(best_epoch=1, best_model=older)
            train._atomic_torch(path, state)
            newer = train._save_best_model(run, {"weight": torch.tensor([2.0])}, 2)
            state.update(best_epoch=2, best_model=newer)
            train._atomic_torch(path, state)
            self.assertEqual(load_file(str(run / "best-model.safetensors"))["weight"].item(), 2)
            path.write_bytes(b"corrupt latest")
            with redirect_stderr(io.StringIO()):
                restored, fallback = train._load_checkpoint(path)
            self.assertTrue(fallback)
            train._restore_best_model(run, restored["best_model"], restored["best_epoch"])
            self.assertEqual(train._digest(run / "best-model.safetensors"), older["sha256"])
            self.assertEqual(load_file(str(run / "best-model.safetensors"))["weight"].item(), 1)
            # Replaying epoch 2 must preserve its original immutable weights.
            replay = train._save_best_model(run, {"weight": torch.tensor([3.0])}, 2)
            self.assertNotEqual(replay["file"], newer["file"])
            self.assertEqual(train._digest(run / newer["file"]), newer["sha256"])

    def test_best_model_corruption_fails_without_replacing_canonical(self):
        with tempfile.TemporaryDirectory() as directory:
            run = Path(directory)
            ref = train._save_best_model(run, {"weight": torch.tensor([1.0])}, 1)
            before = (run / "best-model.safetensors").read_bytes()
            for replacement in (dict(ref, file="../escape"), dict(ref, epoch=2)):
                with self.assertRaisesRegex(ValueError, "binding"):
                    train._restore_best_model(run, replacement, 1)
            (run / ref["file"]).write_bytes(b"corrupted")
            with self.assertRaisesRegex(ValueError, "missing or corrupted"):
                train._restore_best_model(run, ref, 1)
            self.assertEqual((run / "best-model.safetensors").read_bytes(), before)
            (run / ref["file"]).unlink()
            with self.assertRaisesRegex(ValueError, "missing or corrupted"):
                train._restore_best_model(run, ref, 1)

    def test_preselection_resume_archives_uncommitted_canonical(self):
        with tempfile.TemporaryDirectory() as directory:
            run = Path(directory)
            ref = train._save_best_model(run, {"weight": torch.tensor([1.0])}, 1)
            train._restore_best_model(run, None, 0)
            self.assertFalse((run / "best-model.safetensors").exists())
            self.assertEqual(len(list(run.glob("best-uncommitted-*.safetensors"))), 1)
            self.assertTrue((run / ref["file"]).exists())

    def test_dependency_identity_ignores_wheel_tag_but_rejects_upgrades(self):
        catalog = SimpleNamespace(manifest_sha256="m", inventory_sha256="i", benchmark_manifest_sha256="b")
        versions = {"torch": "2.8.0+cu128", "transformers": "4.56.2", "tokenizers": "0.22.2",
                    "safetensors": "0.8.0", "numpy": "2.2.6", "huggingface-hub": "0.34.0"}
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(train, "cached_backbone_path", return_value=Path("cached")), \
                patch.object(train, "_digest", side_effect=lambda path: path.name), \
                patch.object(train.metadata, "version", side_effect=versions.__getitem__):
            def receipt():
                return train._package_receipt(catalog, {"eligible_roles": {}, "excluded": []}, object())
            path = Path(directory) / "inputs.json"
            original = receipt()
            train._write_new_json(path, original)
            versions["torch"] = "2.8.0+cpu"
            self.assertEqual(receipt(), original)
            train._write_new_json(path, receipt())
            for package in ("torch", "transformers", "tokenizers"):
                old = versions[package]
                versions[package] = "99.0.0"
                with self.assertRaisesRegex(ValueError, "immutable run receipt differs"):
                    train._write_new_json(path, receipt())
                versions[package] = old

    def test_inputs_are_portable_and_hash_corpus_source(self):
        catalog = SimpleNamespace(manifest_sha256="m", inventory_sha256="i", benchmark_manifest_sha256="b")
        with patch.object(train, "cached_backbone_path", return_value=Path("cached")), \
                patch.object(train, "_digest", side_effect=lambda path: path.name):
            receipt = train._package_receipt(catalog, {"eligible_roles": {"train": ["a"]}, "excluded": []}, object())
        self.assertEqual(receipt["source_sha256"]["corpus.py"], "corpus.py")
        for key in ("python", "platform", "torch", "device", "git_commit"):
            self.assertNotIn(key, receipt)

    def test_cpu_optimizer_scheduler_rng_resume_matches_uninterrupted(self):
        """One scalar with synthetic RNG gradients, no forward/corpus/backbone."""
        def setup():
            model = torch.nn.Linear(1, 1, bias=False)
            model.weight.data.fill_(0.5)
            optimizer = torch.optim.AdamW(model.parameters(), lr=0.01)
            scheduler = torch.optim.lr_scheduler.StepLR(optimizer, step_size=1, gamma=0.9)
            return model, optimizer, scheduler

        def step(model, optimizer, scheduler):
            model.weight.grad = torch.rand_like(model.weight) * random.random()
            train._optimizer_step(model, optimizer, scheduler, accumulated=16, effective_batch=16)

        with tempfile.TemporaryDirectory() as directory:
            model, optimizer, scheduler = setup()
            random.seed(42)
            torch.manual_seed(42)
            step(model, optimizer, scheduler)
            state = self.state(1)
            state.update(model=model.state_dict(), optimizer=optimizer.state_dict(),
                         scheduler=scheduler.state_dict(), **train._rng_state("cpu"))
            path = Path(directory) / "training-state.pt"
            train._atomic_torch(path, state)
            step(model, optimizer, scheduler)
            expected_rng = torch.rand(2), random.random()

            restored_model, restored_optimizer, restored_scheduler = setup()
            saved, fallback = train._load_checkpoint(path)
            self.assertFalse(fallback)
            restored_model.load_state_dict(saved["model"])
            restored_optimizer.load_state_dict(saved["optimizer"])
            restored_scheduler.load_state_dict(saved["scheduler"])
            train._optimizer_to_device(restored_optimizer, "cpu")
            train._restore_rng(saved, "cpu")
            step(restored_model, restored_optimizer, restored_scheduler)
            self.assertTrue(torch.equal(model.weight, restored_model.weight))
            self.assertEqual(scheduler.state_dict(), restored_scheduler.state_dict())
            for key, value in optimizer.state[model.weight].items():
                self.assertTrue(torch.equal(value, restored_optimizer.state[restored_model.weight][key]))
            self.assertTrue(torch.equal(torch.rand(2), expected_rng[0]))
            self.assertEqual(random.random(), expected_rng[1])


class CampaignCudaTests(unittest.TestCase):
    def test_command_preserves_recipe_and_passes_policy_and_backup_resume(self):
        with tempfile.TemporaryDirectory() as directory:
            parent = Path(directory)
            run = parent / "abc-timed-seed-1-lr-1e-05"
            run.mkdir()
            (run / "training-state.previous.pt").touch()
            with patch.object(campaign.subprocess, "run") as launch, patch.object(campaign, "_rank"):
                self.assertEqual(campaign._run(parent, "timed", 1, 1e-5, run_id="abc", device="cuda",
                                               precision="bf16", microbatch=4), run)
            command = launch.call_args.args[0]
            for flag, value in (("--device", "cuda"), ("--precision", "bf16"),
                                ("--max-length", "2048"), ("--overlap", "512"), ("--batch", "16"),
                                ("--architecture", "timed"), ("--microbatch", "4"),
                                ("--checkpoint-every-windows", "2048")):
                self.assertEqual(command[command.index(flag) + 1], value)
            self.assertIn("--resume", command)

    def test_campaign_ids_are_fresh_and_persistent_and_policy_is_immutable(self):
        gate = {"passed": True, "reasons": []}
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(campaign, "_rank", return_value=(True, 1, 1, 0, 0)), \
                patch.object(campaign, "_gpu_name", return_value="NVIDIA A40"), \
                patch.object(campaign, "gate", return_value=gate), \
                patch.object(campaign, "_run", side_effect=lambda parent, arch, seed, rate, **kw:
                             parent / campaign._name(kw["run_id"], arch, seed, rate)) as run:
            parents = [Path(directory) / name for name in ("first", "second")]
            ids = []
            for parent in parents:
                first = campaign.campaign(parent, stage="A", device="cuda", precision="bf16")
                self.assertEqual(Path(first["selected_run"]).name, first["selected_run"])
                self.assertIn("-timed-", first["selected_run"])
                self.assertEqual([entry["architecture"] for entry in first["runs"]], ["timed", "text"])
                self.assertEqual(campaign.campaign(parent, stage="A", device="cuda", precision="bf16"), first)
                receipt = json.loads((parent / "predeclared-recipe.json").read_text())
                ids.append(receipt["run_id"])
                self.assertEqual((receipt["device_policy"], receipt["precision"], receipt["gpu"]),
                                 ("cuda", "bf16", "NVIDIA A40"))
                with self.assertRaisesRegex(ValueError, "recipe changed"):
                    campaign.campaign(parent, stage="A", device="cuda", precision="fp32")
            self.assertNotEqual(*ids)
            self.assertEqual(run.call_args.kwargs["precision"], "bf16")
            final = campaign.campaign(parents[0], stage="B", device="cuda", precision="bf16")
            self.assertEqual(final["stage"], "B")
            self.assertEqual([entry["architecture"] for entry in final["runs"]],
                             ["timed", "text", "timed", "timed", "timed"])
            with patch.object(campaign, "_gpu_name", return_value="NVIDIA L40"):
                with self.assertRaisesRegex(ValueError, "GPU changed"):
                    campaign.campaign(parents[0], stage="B", device="cuda", precision="bf16")

    def test_stage_b_requires_passed_gate(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(campaign, "_rank", return_value=(False, 1, 1, 0, 0)), \
                patch.object(campaign, "_gpu_name", return_value="cpu"), \
                patch.object(campaign, "gate", return_value={"passed": False, "reasons": ["x"]}), \
                patch.object(campaign, "_run", side_effect=lambda parent, arch, seed, rate, **kw:
                             parent / campaign._name(kw["run_id"], arch, seed, rate)) as run:
            parent = Path(directory)
            self.assertFalse(campaign.campaign(parent, stage="A", device="cpu")["gate"]["passed"])
            with self.assertRaisesRegex(ValueError, "Stage B is not allowed"):
                campaign.campaign(parent, stage="B", device="cpu")
            self.assertEqual(run.call_count, 4)  # two Stage A runs, twice; no Stage B run
            result = campaign.campaign(parent, stage="B", device="cpu", override_gate="user decision")
            self.assertEqual(result["gate_override"]["reason"], "user decision")
            self.assertEqual(result["gate_override"]["gate_reasons"], ["x"])
            self.assertFalse(result["gate"]["passed"])
            self.assertEqual(len(result["runs"]), 5)
            with self.assertRaisesRegex(ValueError, "different gate override"):
                campaign.campaign(parent, stage="B", device="cpu", override_gate="another reason")

    def test_gate_uses_safety_and_edge_check_not_text_comparison(self):
        def run(directory, name, *, safe, content, recall, edge):
            path = Path(directory) / name
            path.mkdir()
            (path / "training-result.json").write_text(json.dumps({"best_epoch": 1, "history": [{
                "epoch": 1, "selection_safety_met": safe, "selection_loss": 0.5,
                "selection_metrics": {"content_loss_fraction": content, "ad_time_recall": recall,
                                      "complete_ad_rate": 0.5,
                                      "ad_free_edge_false_fraction": edge}}]}))
            return path
        with tempfile.TemporaryDirectory() as directory:
            text = run(directory, "text", safe=True, content=0.0001, recall=0.9, edge=0.0)
            worse = run(directory, "worse", safe=True, content=0.0002, recall=0.8, edge=0.0)
            decision = campaign.gate(worse, text)
            self.assertTrue(decision["passed"])
            self.assertTrue(decision["timed_worse_than_text"])
            edge = run(directory, "edge", safe=True, content=0.0001, recall=0.95, edge=0.01)
            self.assertEqual(campaign.gate(edge, text)["reasons"],
                             ["baseline_ad_free_edge_false_skips_above_limit"])
            unsafe = run(directory, "unsafe", safe=False, content=0.01, recall=0.99, edge=None)
            decision = campaign.gate(unsafe, text)
            self.assertEqual(decision["reasons"], ["baseline_content_loss_above_limit"])
            self.assertFalse(decision["edge_check"]["evaluated"])


if __name__ == "__main__":
    unittest.main()
