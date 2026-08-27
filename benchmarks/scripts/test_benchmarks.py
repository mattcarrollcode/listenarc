#!/usr/bin/env python3
"""Small deterministic tests for the corpus and lexical benchmark helpers."""

import json
import os
import sys
import unittest
import xml.etree.ElementTree as ET
from unittest import mock


HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from fetch_top100 import chapters_from_item, chapters_from_json, chapters_from_show_notes  # noqa: E402
from lexical_detector import detect  # noqa: E402
from score_chapters import match_chapters  # noqa: E402
from score import load_gt, score_episode  # noqa: E402
import evaluate_lexical_v3 as lexical_evaluator  # noqa: E402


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

    def test_repeated_bare_urls_do_not_seed_a_block(self):
        segments = [
            {"start": 0.0, "end": 6.0, "text": "The filing lists bricksandminifigs.com."},
            {"start": 6.0, "end": 12.0, "text": "The owner email is at bricksandminifigs.com."},
        ]
        self.assertEqual(detect(segments), [])

    def test_creator_self_promotion_does_not_seed_a_block(self):
        segments = [
            {"start": 0.0, "end": 7.0, "text": "Support our show at patreon.com/example."},
            {"start": 7.0, "end": 14.0, "text": "Sign up today at patreon.com/example."},
        ]
        self.assertEqual(detect(segments), [])

    def test_counterfactual_sponsorship_does_not_seed_a_block(self):
        segments = [
            {"start": 0.0, "end": 9.0, "text": "That would be sponsored by Acme in another world."},
            {"start": 9.0, "end": 18.0, "text": "Visit acme.com to read the example."},
        ]
        self.assertEqual(detect(segments), [])

    def test_go_to_jail_is_not_a_spoken_domain(self):
        segments = [
            {"start": 0.0, "end": 6.0, "text": "You could go to jail for that."},
            {"start": 6.0, "end": 12.0, "text": "Seriously, go to jail."},
        ]
        self.assertEqual(detect(segments), [])

    def test_adjacent_caption_opener_is_joined(self):
        segments = [
            {"start": 0.0, "end": 5.0, "text": "This episode of Good Hang"},
            {"start": 5.0, "end": 10.0, "text": "is presented by Acme."},
        ]
        predictions = detect(segments)
        self.assertEqual([(row["startLine"], row["endLine"]) for row in predictions], [(0, 1)])

    def test_offer_and_strict_address_seed_an_inferred_block(self):
        segments = [
            {"start": 100.0, "end": 106.0, "text": "Use code ARC for 20% off."},
            {"start": 106.0, "end": 112.0, "text": "Visit example.com to get started."},
        ]
        predictions = detect(segments)
        self.assertEqual([(row["startSec"], row["endSec"]) for row in predictions], [(100.0, 112.0)])

    def test_repeated_identical_offer_is_not_independent_evidence(self):
        segments = [
            {"start": 0.0, "end": 6.0, "text": "The article mentions free shipping."},
            {"start": 6.0, "end": 12.0, "text": "It repeats free shipping."},
        ]
        self.assertEqual(detect(segments), [])

    def test_two_generic_offers_are_not_enough_without_commercial_context(self):
        segments = [
            {"start": 0.0, "end": 6.0,
             "text": "The article quotes use code and free shipping."},
            {"start": 6.0, "end": 12.0,
             "text": "Those phrases are examples from the filing."},
        ]
        self.assertEqual(detect(segments), [])

    def test_repeated_commercial_copy_is_not_independent_evidence(self):
        segments = [
            {"start": 0.0, "end": 6.0,
             "text": "They debated home internet in the city council meeting."},
            {"start": 6.0, "end": 12.0,
             "text": "The home internet discussion continued."},
        ]
        self.assertEqual(detect(segments), [])

    def test_distinct_generic_commercial_phrases_do_not_seed_a_block(self):
        segments = [
            {"start": 0.0, "end": 6.0,
             "text": "The dessert was so good, so good, so good."},
            {"start": 6.0, "end": 12.0,
             "text": "She called the plan an incredible policy solution."},
        ]
        self.assertEqual(detect(segments), [])

    def test_sparse_editorial_url_does_not_extend_an_explicit_spot(self):
        segments = [
            {"start": 0.0, "end": 10.0,
             "text": "This episode is sponsored by Acme."},
            {"start": 10.0, "end": 20.0,
             "text": "Now we return to the investigation."},
            {"start": 100.0, "end": 110.0,
             "text": "The court filing appears on example.com."},
        ]
        predictions = detect(segments)
        self.assertEqual([(row["startSec"], row["endSec"]) for row in predictions],
                         [(0.0, 10.0)])


class LexicalEvaluatorTests(unittest.TestCase):
    def test_missing_transcripts_fail_closed(self):
        with mock.patch.object(lexical_evaluator, "_resolve_segments",
                               return_value=None):
            with self.assertRaisesRegex(ValueError, "missing transcripts"):
                lexical_evaluator.evaluate("v4", {"train"})

    def test_unknown_partition_scores_nothing_and_fails(self):
        with self.assertRaisesRegex(ValueError, "scored 0 of 0"):
            lexical_evaluator.evaluate("v3", {"not-a-partition"})

    def test_invalid_label_interval_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "invalid label interval"):
            lexical_evaluator._score_episode(
                "bad", "test", 10.0,
                [{"start": 9.0, "end": 12.0}], [],
                [{"start": 0.0, "end": 10.0, "text": "content"}],
                audio_verified=True, label_origin="manual")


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
