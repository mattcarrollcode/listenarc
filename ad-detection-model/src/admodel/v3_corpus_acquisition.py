from __future__ import annotations

import argparse
import csv
import hashlib
import html
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict, deque
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Protocol, Sequence

from .v3_corpus_common import (
    CacheRecord, DEFAULT_COVERAGE_TOLERANCE_SECONDS, ImmutableCacheError,
    PreflightResult, ReferenceRead, SPONSOR_SIMILARITY_THRESHOLD, V3Error,
    VideoCandidate, _atomic_write, _read_json, _safe_key, _write_json,
    canonical_json_bytes, sha256_bytes, sha256_file, utc_now,
)
from .v3_corpus_normalization import _number, normalized_name
from .v3_corpus_validation import preflight_candidate

class RawProvider(Protocol):
    """Minimal network surface used by :func:`fetch_candidates`."""

    def metadata(self, youtube_id: str) -> Mapping[str, Any]: ...

    def sponsorblock(self, youtube_id: str) -> bytes: ...

    def captions(self, youtube_id: str, metadata: Mapping[str, Any]) -> tuple[Mapping[str, Any], bytes]: ...


class ImmutableRawCache:
    """Per-kind immutable cache with explicit active response pointers.

    The first fetch is stored at ``<kind>/<id>.json`` to match the dataset
    plan.  A ``--force`` refresh is stored as
    ``<id>.refresh-<sha256>.json``; no body is overwritten.  ``index.json``
    records the active hash, while processing can pin an exact hash from the
    preflight manifest.
    """

    def __init__(self, root: str | os.PathLike[str]) -> None:
        self.root = Path(root)

    def _directory(self, kind: str) -> Path:
        path = self.root / _safe_key(kind)
        path.mkdir(parents=True, exist_ok=True)
        return path

    def _index_path(self, kind: str) -> Path:
        return self._directory(kind) / "index.json"

    def _load_index(self, kind: str) -> dict[str, Any]:
        path = self._index_path(kind)
        if not path.exists():
            return {}
        value = _read_json(path)
        return dict(value) if isinstance(value, Mapping) else {}

    def _save_index(self, kind: str, index: Mapping[str, Any]) -> None:
        # Index metadata is mutable by design; response bodies remain immutable.
        _write_json(self._index_path(kind), dict(index), overwrite=True)

    def _path_for_hash(self, kind: str, key: str, digest: str, *, primary: bool = False) -> Path:
        directory = self._directory(kind)
        safe = _safe_key(key)
        if primary:
            return directory / f"{safe}.json"
        return directory / f"{safe}.refresh-{digest}.json"

    def _metadata_path(self, body_path: Path) -> Path:
        return body_path.with_name(body_path.name + ".meta.json")

    def read(self, kind: str, key: str, digest: str | None = None) -> tuple[bytes, CacheRecord] | None:
        index = self._load_index(kind)
        key_index = index.get(str(key), {}) if isinstance(index.get(str(key), {}), Mapping) else {}
        selected = str(digest or key_index.get("active_sha256", ""))
        path: Path | None = None
        if selected:
            candidate = self._path_for_hash(kind, key, selected, primary=False)
            if candidate.exists() and sha256_file(candidate) == selected:
                path = candidate
            primary = self._path_for_hash(kind, key, selected, primary=True)
            if path is None and primary.exists() and sha256_file(primary) == selected:
                path = primary
        if path is None and digest is None:
            primary = self._path_for_hash(kind, key, "", primary=True)
            if primary.exists():
                actual = sha256_file(primary)
                path = primary
                selected = actual
        if path is None:
            return None
        meta_path = self._metadata_path(path)
        raw_meta = _read_json(meta_path) if meta_path.exists() else {}
        meta = dict(raw_meta) if isinstance(raw_meta, Mapping) else {}
        record = CacheRecord(
            kind=kind,
            key=str(key),
            sha256=selected,
            path=str(path),
            retrieved_at=str(meta.get("retrieved_at", "")),
            source=str(meta.get("source", "cache")),
            content_type=str(meta.get("content_type", "application/json")),
            active=selected == str(key_index.get("active_sha256", selected)),
        )
        return path.read_bytes(), record

    def put(
        self,
        kind: str,
        key: str,
        body: bytes,
        *,
        source: str,
        content_type: str = "application/json",
        retrieved_at: str | None = None,
        force: bool = False,
    ) -> CacheRecord:
        digest = sha256_bytes(body)
        existing = self.read(kind, key)
        if existing is not None and existing[1].sha256 == digest:
            return existing[1]
        if existing is not None and not force:
            # Normal fetches must be cache hits.  This is deliberately loud so
            # a caller cannot accidentally process unpinned changed data.
            raise ImmutableCacheError(
                f"raw cache already contains a different response for {kind}/{key}; "
                "use force=True to append a refresh"
            )
        primary = self._path_for_hash(kind, key, digest, primary=existing is None)
        if primary.exists() and sha256_file(primary) != digest:
            raise ImmutableCacheError(f"cache path collision for {primary}")
        _atomic_write(primary, body, overwrite=False)
        metadata = {
            "kind": kind,
            "key": str(key),
            "sha256": digest,
            "retrieved_at": retrieved_at or utc_now(),
            "source": source,
            "content_type": content_type,
        }
        metadata_path = self._metadata_path(primary)
        if not metadata_path.exists():
            _atomic_write(metadata_path, canonical_json_bytes(metadata) + b"\n", overwrite=False)
        else:
            # A repeated forced refresh may hash to a response version already
            # present in the cache.  Keep the first provenance record for that
            # immutable body instead of failing merely because retrieval time
            # differs.
            existing_metadata = _read_json(metadata_path)
            if isinstance(existing_metadata, Mapping) and str(existing_metadata.get("sha256", "")) != digest:
                raise ImmutableCacheError(f"cache metadata/body hash mismatch for {primary}")
        index = self._load_index(kind)
        index[str(key)] = {
            "active_sha256": digest,
            "path": str(primary),
            "updated_at": metadata["retrieved_at"],
        }
        self._save_index(kind, index)
        return CacheRecord(
            kind=kind,
            key=str(key),
            sha256=digest,
            path=str(primary),
            retrieved_at=str(metadata["retrieved_at"]),
            source=source,
            content_type=content_type,
            active=True,
        )

    def put_json(self, kind: str, key: str, value: Any, **kwargs: Any) -> CacheRecord:
        return self.put(kind, key, canonical_json_bytes(value), content_type="application/json", **kwargs)


def _track_candidates(metadata: Mapping[str, Any]) -> list[dict[str, Any]]:
    tracks: list[dict[str, Any]] = []
    for generated, key in ((False, "subtitles"), (True, "automatic_captions")):
        values = metadata.get(key, {})
        if not isinstance(values, Mapping):
            continue
        for language_code, entries in values.items():
            code = str(language_code)
            if code.casefold().split("-")[0] != "en":
                continue
            if not isinstance(entries, list):
                continue
            for entry in entries:
                if not isinstance(entry, Mapping) or not entry.get("url"):
                    continue
                ext = str(entry.get("ext", ""))
                ext_rank = {"json3": 0, "srv3": 1, "vtt": 2, "ttml": 3}.get(ext, 9)
                tracks.append({
                    "language_code": code,
                    "language": str(entry.get("name", code)),
                    "generated": generated,
                    "ext": ext,
                    "url": str(entry["url"]),
                    "rank": (generated, 0 if code.casefold() == "en" else 1, ext_rank, code, str(entry.get("url"))),
                })
    return sorted(tracks, key=lambda row: row["rank"])


def select_english_caption_track(metadata: Mapping[str, Any]) -> dict[str, Any]:
    candidates = _track_candidates(metadata)
    if not candidates:
        raise V3Error("no English manual or auto caption track")
    selected = dict(candidates[0])
    selected.pop("rank", None)
    return selected


def _http_get(
    url: str,
    *,
    timeout: float = 30.0,
    user_agent: str = "ad-detection-model/v3",
    max_attempts: int = 3,
    not_found_empty: bool = False,
) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": user_agent, "Accept": "*/*"})
    for attempt in range(max(1, max_attempts)):
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:  # noqa: S310 - URL is provider-selected.
                return response.read()
        except urllib.error.HTTPError as exc:
            if exc.code == 404 and not_found_empty:
                return b"[]"
            retryable = exc.code == 429 or 500 <= exc.code < 600
            if not retryable or attempt + 1 >= max_attempts:
                raise V3Error(f"GET {url} failed with HTTP {exc.code}") from exc
            retry_after = exc.headers.get("Retry-After")
            try:
                delay = float(retry_after) if retry_after else 2.0 ** attempt
            except (TypeError, ValueError):
                delay = 2.0 ** attempt
            time.sleep(min(60.0, max(0.0, delay)))
        except urllib.error.URLError as exc:
            if attempt + 1 >= max_attempts:
                raise V3Error(f"GET {url} failed: {exc.reason}") from exc
            time.sleep(min(60.0, 2.0 ** attempt))
    raise V3Error(f"GET {url} failed")  # pragma: no cover - loop always returns/raises.


class YTDlpProvider:
    """Network provider using yt-dlp metadata/caption extraction only.

    ``skip_download=True`` and the absence of an output template/format are
    intentional safeguards: this provider never asks yt-dlp for audio/video.
    """

    def __init__(self, *, timeout: float = 30.0, user_agent: str = "ad-detection-model/v3") -> None:
        self.timeout = timeout
        self.user_agent = user_agent

    @staticmethod
    def video_url(youtube_id: str) -> str:
        return f"https://www.youtube.com/watch?v={urllib.parse.quote(youtube_id)}"

    def metadata(self, youtube_id: str) -> Mapping[str, Any]:
        try:
            import yt_dlp  # type: ignore
        except ImportError:
            # ``yt-dlp`` is commonly installed as a standalone executable on
            # macOS rather than in this project's virtualenv.  The fallback
            # preserves the same metadata-only contract and never selects or
            # writes a media format.
            command = [
                "yt-dlp", "--dump-single-json", "--skip-download",
                "--no-playlist", "--no-warnings", "--ignore-no-formats-error",
                "--socket-timeout", str(self.timeout), self.video_url(youtube_id),
            ]
            try:
                completed = subprocess.run(
                    command, capture_output=True, text=True,
                    timeout=max(60.0, self.timeout * 3.0), check=False,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                raise V3Error(f"yt-dlp metadata failed for {youtube_id}: {exc}") from exc
            if completed.returncode != 0:
                detail = (completed.stderr or completed.stdout).strip()[-1000:]
                raise V3Error(f"yt-dlp metadata failed for {youtube_id}: {detail}")
            try:
                info = json.loads(completed.stdout)
            except json.JSONDecodeError as exc:
                raise V3Error(f"yt-dlp metadata for {youtube_id} is invalid JSON") from exc
        else:
            options = {
                "skip_download": True,
                "noplaylist": True,
                "quiet": True,
                "no_warnings": True,
                "ignore_no_formats_error": True,
                "socket_timeout": self.timeout,
                "http_headers": {"User-Agent": self.user_agent},
            }
            try:
                with yt_dlp.YoutubeDL(options) as downloader:
                    info = downloader.extract_info(self.video_url(youtube_id), download=False)
            except Exception as exc:  # yt-dlp exposes version-specific exception classes.
                raise V3Error(f"yt-dlp metadata failed for {youtube_id}: {exc}") from exc
        if not isinstance(info, Mapping):
            raise V3Error(f"yt-dlp metadata for {youtube_id} is not an object")
        return dict(info)

    def sponsorblock(self, youtube_id: str) -> bytes:
        query = urllib.parse.urlencode({"videoID": youtube_id, "category": "sponsor"})
        return _http_get(
            f"https://sponsor.ajay.app/api/skipSegments?{query}",
            timeout=self.timeout,
            user_agent=self.user_agent,
            # SponsorBlock documents 404 as "no segments".  That is a valid
            # zero-label response for deliberate hard negatives, not a network
            # failure and never evidence that an expected-positive is usable.
            not_found_empty=True,
        )

    def captions(self, youtube_id: str, metadata: Mapping[str, Any]) -> tuple[Mapping[str, Any], bytes]:
        track = select_english_caption_track(metadata)
        return track, _http_get(str(track["url"]), timeout=self.timeout, user_agent=self.user_agent)


def fetch_candidates(
    candidates: Sequence[VideoCandidate],
    *,
    cache: ImmutableRawCache,
    provider: RawProvider,
    force: bool = False,
    sleep_seconds: float = 0.0,
    reference_names: Sequence[str] = (),
    reference_reads: Sequence[ReferenceRead] = (),
    test_reference_names: Sequence[str] = (),
    coverage_tolerance: float = DEFAULT_COVERAGE_TOLERANCE_SECONDS,
    similarity_threshold: float = SPONSOR_SIMILARITY_THRESHOLD,
) -> list[PreflightResult]:
    """Fetch metadata, SponsorBlock and captions without fetching media."""
    import time

    results: list[PreflightResult] = []
    for candidate in sorted(candidates, key=lambda row: row.youtube_id):
        result = PreflightResult(candidate=candidate)
        if not candidate.enabled:
            result.reject("disabled")
            results.append(result)
            continue
        if "waveform" in normalized_name(candidate.channel).split():
            result.reject("waveform_excluded")
            results.append(result)
            continue
        fetched_at = utc_now()
        try:
            metadata_cached = cache.read("metadata", candidate.youtube_id)
            if metadata_cached is None or force:
                metadata_value = provider.metadata(candidate.youtube_id)
                metadata_record = cache.put_json("metadata", candidate.youtube_id, metadata_value, source="yt-dlp", retrieved_at=fetched_at, force=force)
                metadata_value = dict(metadata_value)
            else:
                metadata_bytes, metadata_record = metadata_cached
                metadata_value = _read_json_bytes(metadata_bytes)
            sponsor_cached = cache.read("sponsorblock", candidate.youtube_id)
            if sponsor_cached is None or force:
                sponsor_bytes = provider.sponsorblock(candidate.youtube_id)
                sponsor_record = cache.put("sponsorblock", candidate.youtube_id, sponsor_bytes, source="sponsorblock_api", retrieved_at=fetched_at, force=force)
            else:
                sponsor_bytes, sponsor_record = sponsor_cached
            caption_cached = cache.read("captions", candidate.youtube_id)
            if caption_cached is None or force:
                track, caption_bytes = provider.captions(candidate.youtube_id, metadata_value)
                caption_record = cache.put("captions", candidate.youtube_id, caption_bytes, source="yt-dlp", content_type=f"text/{track.get('ext', 'plain')}", retrieved_at=fetched_at, force=force)
                cache.put_json("caption-meta", candidate.youtube_id, dict(track), source="yt-dlp", retrieved_at=fetched_at, force=force)
                caption_payload = caption_bytes
                transcript_language = str(track.get("language_code", ""))
                transcript_generated = bool(track.get("generated", False))
            else:
                caption_bytes, caption_record = caption_cached
                caption_payload = caption_bytes
                track_cached = cache.read("caption-meta", candidate.youtube_id)
                track = _read_json_bytes(track_cached[0]) if track_cached else {}
                if not isinstance(track, Mapping):
                    track = {}
                transcript_language = str(track.get("language_code", "")) or None
                transcript_generated = bool(track.get("generated")) if track else None
            # Keep selected-track metadata in the status result, not in raw
            # caption bytes; processing only depends on bytes plus this label.
            result = preflight_candidate(
                candidate,
                transcript_payload=caption_payload,
                sponsor_payload=sponsor_bytes,
                transcript_raw_sha256=caption_record.sha256,
                sponsorblock_raw_sha256=sponsor_record.sha256,
                metadata_raw_sha256=metadata_record.sha256,
                transcript_language=transcript_language,
                transcript_generated=transcript_generated,
                retrieved_at=fetched_at,
                reference_names=reference_names,
                reference_reads=reference_reads,
                test_reference_names=test_reference_names,
                coverage_tolerance=coverage_tolerance,
                similarity_threshold=similarity_threshold,
            )
            result.metadata_title = str(metadata_value.get("title")) if metadata_value.get("title") is not None else None
            result.metadata_channel = str(metadata_value.get("channel", metadata_value.get("uploader", ""))) or None
            if metadata_value.get("duration") is not None:
                try:
                    result.metadata_duration_seconds = _number(metadata_value.get("duration"), f"{candidate.youtube_id}.duration")
                except V3Error:
                    result.warnings.append("invalid_video_duration")
        except Exception as exc:
            result.reject("fetch_failed")
            result.warnings.append(str(exc))
        results.append(result)
        if sleep_seconds > 0:
            time.sleep(sleep_seconds)
    return results


def _read_json_bytes(body: bytes) -> Any:
    try:
        return json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise V3Error(f"cached metadata is not JSON: {exc}") from exc
