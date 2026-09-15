import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import cleanup_pcm as cleanup


class CleanupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.base = self.root / 'benchmarks/data'
        self.audio = self.base / 'audio/top100/example/episode.mp3'
        self.audio.parent.mkdir(parents=True)
        self.audio.write_bytes(b'original audio')
        self.transcript = self.base / 'transcripts/top100/example.json'
        self.dump(self.transcript, {'slug': 'example', 'segmentCount': 1,
                                   'segments': [{'start': 0, 'end': 1, 'text': 'Keep me', 'words': []}]})
        self.state = self.transcript.with_name('example.state.json')
        self.dump(self.state, {'slug': 'example', 'complete': True, 'segmentsWritten': 1})
        self.dump(self.base / 'top100/manifest.json', {'episodes': [{
            'slug': 'example', 'audio': 'data/audio/top100/example/episode.mp3',
            'transcript': 'data/transcripts/top100/example.json',
            'audioSha256': cleanup.sha256(self.audio)}]})
        self.pcm = self.transcript.parent / '_pcm_cache/example-16k-mono.wav'
        self.pcm.parent.mkdir()
        self.pcm.write_bytes(b'regenerated audio')
        self.archive = self.root / 'benchmarks/backups/test.tar.gz'

    def dump(self, path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data))

    def test_verified_cleanup_preserves_text_and_original_audio(self):
        before = cleanup.sha256(self.transcript)
        cleanup.run(self.root, self.archive, True)
        self.assertFalse(self.pcm.exists())
        self.assertTrue(self.audio.exists())
        self.assertEqual(cleanup.sha256(self.transcript), before)
        report = cleanup.read(self.archive.with_name(self.archive.name + '.manifest.json'))
        self.assertTrue(report['restore_verified'])
        self.assertEqual(len(report['removed']), 1)

    def test_default_only_backs_up(self):
        cleanup.run(self.root, self.archive)
        self.assertTrue(self.pcm.exists())

    def test_incomplete_transcript_blocks_removal(self):
        self.dump(self.state, {'slug': 'example', 'complete': False, 'segmentsWritten': 1})
        with self.assertRaises(ValueError):
            cleanup.run(self.root, self.archive, True)
        self.assertTrue(self.pcm.exists())

    def test_modified_original_audio_blocks_removal(self):
        self.audio.write_bytes(b'different episode')
        with self.assertRaises(ValueError):
            cleanup.run(self.root, self.archive, True)
        self.assertTrue(self.pcm.exists())

    def test_failed_restore_blocks_removal(self):
        with patch.object(cleanup, 'archive_and_verify', side_effect=ValueError('corrupt archive')):
            with self.assertRaises(ValueError):
                cleanup.run(self.root, self.archive, True)
        self.assertTrue(self.pcm.exists())

    def test_changed_source_blocks_verification(self):
        inventory = {str(self.transcript.relative_to(self.root)): {'sha256': cleanup.sha256(self.transcript)}}
        self.transcript.write_text('{}')
        with self.assertRaises(ValueError):
            cleanup.archive_and_verify(self.root, self.root / 'bad.tar.gz', inventory)
        self.assertTrue(self.pcm.exists())


if __name__ == '__main__':
    unittest.main()
