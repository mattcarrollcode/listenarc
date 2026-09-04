"""Compatibility CLI façade for split V3 corpus tooling."""
from .v3_corpus_acquisition import CacheRecord, ImmutableCacheError, ImmutableRawCache, RawProvider, YTDlpProvider, fetch_candidates, select_english_caption_track
from .v3_corpus_cli import command_main, discover, main
from .v3_corpus_common import DEFAULT_COVERAGE_TOLERANCE_SECONDS, DEFAULT_IGNORE_SECONDS, DEFAULT_MIN_ACCEPTED, SPONSOR_MERGE_GAP_SECONDS, SPONSOR_SIMILARITY_THRESHOLD, VALID_PARTITIONS, V3_VERSION, YOUTUBE_ID_RE, CollisionCheck, PreflightResult, ReferenceRead, SponsorInterval, TimelineInterval, TranscriptSegment, V3Error, VideoCandidate, canonical_json_bytes, config_hash, load_candidates, load_config, load_yaml_or_json, manifest_hash, resolve_path, sha256_bytes, sha256_file, utc_now, validate_candidates
from .v3_corpus_manifest import DedupResult, SponsorReadRef, build_episode_artifacts, collect_sponsor_reads, deduplicate_sponsor_reads, freeze_json_manifest, read_preflight_report, validate_dataset, write_accepted_manifest, write_dataset_report, write_dedup_report, write_preflight_report
from .v3_corpus_normalization import build_timeline, interval_text, names_collide, normalize_similarity_text, normalize_sponsor_ranges, normalize_transcript_segments, normalize_transcript_text, normalized_name, parse_caption_timestamp, parse_transcript_payload, sponsor_similarity, transcript_coverage, validate_timeline, word_shingles
from .v3_corpus_validation import build_reference_index, check_candidate_collisions, collision_checks, preflight_candidate, reference_test_names

if __name__ == "__main__":
    raise SystemExit(main())
