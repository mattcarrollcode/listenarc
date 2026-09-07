import importlib.util
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location("read_logs", Path(__file__).with_name("read_logs.py"))
logs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(logs)


class ReaderTests(unittest.TestCase):
    def archive(self, files, alter=None):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "fixture.zip"
        manifest = {"schema": 1, "eventCount": 1, "trainingCount": 0,
                    "files": {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}}
        if alter: alter(manifest)
        with zipfile.ZipFile(path, "w") as archive:
            for name, data in files.items(): archive.writestr(name, data)
            archive.writestr("manifest.json", json.dumps(manifest))
        return path

    def test_valid_and_open_operation(self):
        event = {"schema": 1, "event": "stage.transcribe", "operation": "attempt", "outcome": "started"}
        manifest, events, _, warnings = logs.load(self.archive({"events/a.jsonl": json.dumps(event).encode()}))
        result = logs.summary(manifest, events, warnings)
        self.assertEqual(len(result["open_operations_not_proven_crashes"]), 1)

    def test_hash_mismatch(self):
        path = self.archive({"README.txt": b"test"}, lambda m: m["files"].update({"README.txt": "bad"}))
        with self.assertRaises(logs.InvalidArchive): logs.load(path)

    def test_directory_validation_and_symlink_rejection(self):
        path = self.archive({"README.txt": b"fixture"})
        root = path.parent / "directory"
        root.mkdir()
        with zipfile.ZipFile(path) as archive:
            for name in archive.namelist():
                (root / name).write_bytes(archive.read(name))
        self.assertEqual(logs.load(root)[1], [])
        (root / "link").symlink_to(path)
        with self.assertRaises(logs.InvalidArchive): logs.load(root)

    def test_resume_regression_and_duplicate_gpu_error(self):
        base = dict(launch="launch", episode="episode", operation="speech", fields={})
        events = [dict(base, event="speech.audio_open", fields={"resume_seconds": "758.34"}),
                  dict(base, event="speech.progress", fields={"audio_seconds": "2.82"})]
        error = {"domain": "CoreML", "description": "BackgroundExecutionNotPermitted"}
        events += [dict(base, event=name, error=error, outcome="failed") for name in ("Pipeline.error", "detection.inference")]
        result = logs.summary({}, events, [])
        self.assertEqual(len(result["resume_time_regressions"]), 1)
        self.assertEqual(len(result["gpu_denials"]), 1)
        self.assertEqual(result["open_operations_not_proven_crashes"], [])

    def test_traversal(self):
        with self.assertRaises(logs.InvalidArchive): logs.load(self.archive({"../escape": b"bad"}))

    def test_symlink(self):
        path = self.archive({})
        with zipfile.ZipFile(path, "a") as archive:
            info = zipfile.ZipInfo("link"); info.external_attr = 0o120777 << 16
            archive.writestr(info, "/etc/passwd")
        with self.assertRaises(logs.InvalidArchive): logs.load(path)

    def test_deep_and_nonfinite_json(self):
        for data in [b'{"v":NaN}', b'[' * 30 + b'0' + b']' * 30]:
            with self.assertRaises(logs.InvalidArchive): logs.decode(data)

    def row(self, **changes):
        return dict(schema=1, id="a", episode="e", subject="s", action="create", review="missed_ad",
                    start=1, end=2, duration=3, timestamp="2026-09-04T00:00:00Z", sequence=1,
                    contextMissing=False, truncated=False, transcriptRevision="t", transcript=[{"start": 0, "end": 3, "text": "fixture"}], **changes)

    def test_labels_and_reversal(self):
        first = self.row()
        self.assertEqual(len(logs.effective_labels([first])["labels"]), 1)
        second = dict(first, id="b", action="revert", review="untouched", sequence=2)
        self.assertEqual(logs.effective_labels([first, second])["labels"], [])

    def test_legacy_and_missing_context_quarantined(self):
        for change in [{"action": "legacy_snapshot"}, {"contextMissing": True}, {"review": "untouched"}, {"end": 4}]:
            result = logs.effective_labels([dict(self.row(), **change)])
            self.assertEqual(len(result["quarantine"]), 1)

    def test_ambiguous_order(self):
        self.assertEqual(len(logs.effective_labels([self.row(), dict(self.row(), id="b")])["quarantine"]), 1)

    def test_duplicate_ids_never_produce_training_labels(self):
        result = logs.effective_labels([self.row(), self.row()])
        self.assertEqual(result["labels"], [])
        self.assertEqual(len(result["quarantine"]), 2)

    def test_deduplicated_context_join(self):
        row = dict(self.row(), transcript=[], contextReference="context.json")
        payload = {"transcript": self.row()["transcript"], "predictions": []}
        path = self.archive({"training/context/action.json": json.dumps(row).encode(),
                             "training/payload/context.json": json.dumps(payload).encode()})
        _, _, records, _ = logs.load(path)
        self.assertEqual(len(logs.effective_labels(records)["labels"]), 1)

    def test_synthetic_background_chain(self):
        data = (Path(__file__).parent / "fixtures/background_handoff.jsonl").read_bytes()
        path = self.archive({"events/fixture.jsonl": data}, lambda m: m.update(eventCount=12))
        manifest, events, _, warnings = logs.load(path)
        result = logs.summary(manifest, events, warnings)
        self.assertEqual(result["scheduler_launches"][0]["seconds_since_last_observed_acceptance"], 2)
        self.assertEqual(len(result["failures"]), 2)
        self.assertFalse(any(event["event"].startswith("detection.") for event in events))


if __name__ == "__main__": unittest.main()
