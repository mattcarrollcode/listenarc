#!/usr/bin/env python3
"""Small deterministic tests for the corpus and lexical benchmark helpers."""

import json
import os
import sys
import unittest
import xml.etree.ElementTree as ET


HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from fetch_top100 import chapters_from_item, chapters_from_json, chapters_from_show_notes  # noqa: E402
from lexical_detector import detect  # noqa: E402
from score_chapters import match_chapters  # noqa: E402
from score import load_gt, score_episode  # noqa: E402


class LexicalDetectorTests(unittest.TestCase):
    def test_current_corpus_has_no_content_false_positive(self):
        gtmap = load_gt()
        total_blocks = 0
        for slug, (truth, duration) in gtmap.items():
            with open(os.path.join(ROOT, "data", "transcripts", slug + ".json"), encoding="utf-8") as handle:
                transcript = json.load(handle)
            predictions = detect(transcript["segments"])
            report = score_episode(truth, [(row["startSec"], row["endSec"]) for row in predictions], duration)
            self.assertEqual(report["falseAlarmBlocks"], 0, slug)
            self.assertEqual(report["contentWronglySkippedSec"], 0.0, slug)
            self.assertEqual(report["blocksDetected"], report["gtBlocks"], slug)
            total_blocks += len(predictions)
        self.assertEqual(total_blocks, 13)

    def test_asr_url_normalization_and_edge_candidate(self):
        segments = [
            {"start": 0.0, "end": 4.0, "text": "The offer is ready."},
            {"start": 4.0, "end": 9.0, "text": "Visit example dcom slash offer."},
            {"start": 9.0, "end": 15.0, "text": "Terms and conditions apply."},
            {"start": 15.0, "end": 40.0, "text": "Now back to the show."},
        ]
        predictions = detect(segments)
        self.assertEqual([(row["startSec"], row["endSec"]) for row in predictions], [(0.0, 15.0)])


class ChapterMetadataTests(unittest.TestCase):
    def test_json_chapter_format(self):
        rows = chapters_from_json({"version": "1.2.0", "chapters": [
            {"startTime": 0, "title": "Introduction"},
            {"startTime": "00:01:30.5", "title": "The story"},
        ]}, "podcast:chapters")
        self.assertEqual([row["startSec"] for row in rows], [0.0, 90.5])
        self.assertEqual(rows[1]["source"], "podcast:chapters")

    def test_inline_podlove_chapters(self):
        item = ET.fromstring("""
          <item xmlns:psc="http://podlove.org/simple-chapters/">
            <psc:chapters>
              <psc:chapter start="00:00:00" title="Opening" />
              <psc:chapter start="00:02:00" title="Main topic" />
            </psc:chapters>
          </item>
        """)
        rows, sources = chapters_from_item(item, "https://example.com/feed.xml", False)
        self.assertEqual([row["startSec"] for row in rows], [0.0, 120.0])
        self.assertTrue(any(source["type"] == "psc:chapter" for source in sources))

    def test_show_notes_are_explicitly_non_formal(self):
        rows = chapters_from_show_notes("0:00 Intro\n12:34 Main story")
        self.assertEqual([row["startSec"] for row in rows], [0.0, 754.0])
        self.assertTrue(all(row["source"] == "show-notes" for row in rows))

    def test_chapter_matching_is_one_to_one(self):
        result = match_chapters(
            [{"startSec": 0, "title": "Intro"}, {"startSec": 120, "title": "Topic"}],
            [{"startSec": 4, "title": "Introduction"}, {"startSec": 400, "title": "Extra"}],
            tolerance=15,
            duration=600,
        )
        self.assertEqual(result["matched"], 1)
        self.assertEqual(result["falsePositives"], 1)
        self.assertEqual(result["missed"], 1)


if __name__ == "__main__":
    unittest.main()
