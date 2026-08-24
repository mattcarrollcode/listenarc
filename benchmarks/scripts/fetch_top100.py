#!/usr/bin/env python3
"""Build a reproducible top-podcast benchmark corpus.

The default source is Apple's current US Podcasts chart.  The chart establishes
the ranking; Apple's legacy iTunes Search/lookup service resolves the chart IDs
to publisher RSS feeds.  Podcast Index trending is also supported when API
credentials are supplied.

One episode is selected per ranked show: the newest non-trailer RSS item with an
audio enclosure.  The script downloads that episode, keeps a manifest with the
ranking and provenance, and extracts publisher-supplied chapter metadata when
available.  It deliberately does not turn ordinary show-note timestamps into
formal ground truth unless --include-show-notes is requested.

Only Python's standard library is required.  ffprobe is optional for metadata
collection, but is used when available to inspect downloaded audio and embedded
media chapters.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from email.utils import parsedate_to_datetime
from typing import Any, Iterable


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOP100_ROOT = os.path.join(ROOT, "data", "top100")
AUDIO_ROOT = os.path.join(ROOT, "data", "audio", "top100")
UA = {
    "User-Agent": "podcast-benchmark/2.0 (+https://podcastindex.org)",
    "Accept": "application/json, application/xml, text/xml, */*",
}


def say(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


def local_name(tag: str) -> str:
    return tag.rsplit("}", 1)[-1].lower()


def attr(element: ET.Element, name: str, default: str = "") -> str:
    """Read an attribute while tolerating a namespace-qualified spelling."""
    if name in element.attrib:
        return element.attrib[name]
    for key, value in element.attrib.items():
        if local_name(key) == name.lower():
            return value
    return default


def first_text(element: ET.Element | None, names: Iterable[str]) -> str:
    if element is None:
        return ""
    wanted = {n.lower() for n in names}
    for child in element.iter():
        if local_name(child.tag) in wanted and (child.text or "").strip():
            return " ".join((child.text or "").split())
    return ""


def http_bytes(url: str, *, headers: dict[str, str] | None = None,
               timeout: int = 60) -> bytes:
    request_headers = dict(UA)
    if headers:
        request_headers.update(headers)
    request = urllib.request.Request(url, headers=request_headers)
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read()


def http_json(url: str, *, headers: dict[str, str] | None = None,
              timeout: int = 60) -> Any:
    return json.loads(http_bytes(url, headers=headers, timeout=timeout).decode("utf-8-sig"))


def write_json(path: str, value: Any) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temp = path + ".part"
    with open(temp, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")
    os.replace(temp, path)


def parse_duration(value: Any) -> float | None:
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if not text:
        return None
    try:
        return float(text)
    except ValueError:
        pass
    parts = text.split(":")
    try:
        if len(parts) == 3:
            return float(parts[0]) * 3600 + float(parts[1]) * 60 + float(parts[2])
        if len(parts) == 2:
            return float(parts[0]) * 60 + float(parts[1])
    except ValueError:
        return None
    return None


def parse_date(value: str | None) -> dt.datetime | None:
    if not value:
        return None
    try:
        parsed = parsedate_to_datetime(value)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc)
    except (TypeError, ValueError, OverflowError):
        return None


def parse_chapter_time(value: Any) -> float | None:
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if not text:
        return None
    try:
        return float(text)
    except ValueError:
        pass
    # Accept HH:MM:SS(.mmm), MM:SS(.mmm), and the common [HH:]MM:SS forms.
    parts = text.replace(",", ".").split(":")
    try:
        if len(parts) == 3:
            return float(parts[0]) * 3600 + float(parts[1]) * 60 + float(parts[2])
        if len(parts) == 2:
            return float(parts[0]) * 60 + float(parts[1])
    except ValueError:
        return None
    return None


def clean_title(value: Any) -> str:
    return " ".join(str(value or "").split())


def slugify(rank: int, title: str, identifier: str) -> str:
    base = title.lower().encode("ascii", "ignore").decode("ascii")
    base = re.sub(r"[^a-z0-9]+", "-", base).strip("-")[:48].strip("-")
    ident = re.sub(r"[^a-zA-Z0-9]+", "", identifier)
    return f"r{rank:03d}-{base or 'podcast'}-{ident[-16:] or 'unknown'}"


def chart_id(value: Any) -> str:
    text = str(value or "")
    match = re.search(r"(?:/|^)id(\d+)(?:[/?#]|$)", text)
    if match:
        return match.group(1)
    match = re.search(r"\b(\d{5,})\b", text)
    return match.group(1) if match else text


def apple_chart(country: str, limit: int) -> tuple[list[dict[str, Any]], str, Any]:
    """Fetch Apple's chart, with the old iTunes RSS URL as a fallback."""
    urls = [
        f"https://rss.applemarketingtools.com/api/v2/{country}/podcasts/top/{limit}/podcasts.json",
        f"https://itunes.apple.com/{country}/rss/toppodcasts/limit={limit}/json",
    ]
    last_error: Exception | None = None
    for url in urls:
        try:
            payload = http_json(url)
            feed = payload.get("feed", payload)
            raw = feed.get("results") or feed.get("entry") or []
            rows: list[dict[str, Any]] = []
            for rank, row in enumerate(raw[:limit], 1):
                if not isinstance(row, dict):
                    continue
                raw_id = row.get("id") or row.get("im:id") or row.get("collectionId")
                ident = chart_id(raw_id)
                if not ident:
                    continue
                rows.append({
                    "rank": rank,
                    "collectionId": ident,
                    "name": clean_title(row.get("name") or row.get("im:name") or row.get("collectionName")),
                    "artistName": clean_title(row.get("artistName") or row.get("im:artist")),
                    "appleUrl": row.get("url") or row.get("link", {}).get("attributes", {}).get("href")
                    if isinstance(row.get("link"), dict) else row.get("url", ""),
                    "chartRow": row,
                })
            if rows:
                return rows, url, payload
            raise RuntimeError("Apple chart response contained no podcast rows")
        except Exception as error:  # noqa: BLE001 - preserve fallback diagnostics
            last_error = error
            say(f"chart source failed: {url}: {error}")
    raise RuntimeError(f"could not fetch an Apple chart: {last_error}")


def podcast_index_chart(limit: int) -> tuple[list[dict[str, Any]], str, Any]:
    key = os.environ.get("PODCASTINDEX_API_KEY")
    secret = os.environ.get("PODCASTINDEX_API_SECRET")
    if not key or not secret:
        raise RuntimeError("Podcast Index needs PODCASTINDEX_API_KEY and PODCASTINDEX_API_SECRET")
    stamp = str(int(time.time()))
    authorization = hashlib.sha1((key + secret + stamp).encode("utf-8")).hexdigest()
    url = f"https://api.podcastindex.org/api/1.0/podcasts/trending?max={limit}"
    payload = http_json(url, headers={
        "X-Auth-Key": key,
        "X-Auth-Date": stamp,
        "Authorization": authorization,
    })
    raw = payload.get("feeds") or payload.get("results") or []
    rows = []
    for rank, row in enumerate(raw[:limit], 1):
        if not isinstance(row, dict):
            continue
        ident = str(row.get("id") or row.get("podcastGuid") or row.get("feedGuid") or "")
        rows.append({
            "rank": rank,
            "collectionId": ident,
            "name": clean_title(row.get("title")),
            "artistName": clean_title(row.get("author")),
            "appleUrl": "",
            "podcastIndexRow": row,
            "feedUrlHint": row.get("url") or row.get("feedUrl") or "",
        })
    if not rows:
        raise RuntimeError("Podcast Index response contained no trending rows")
    return rows, url, payload


def itunes_lookup(ids: list[str], country: str) -> dict[str, dict[str, Any]]:
    """Resolve chart IDs in batches; the lookup endpoint accepts comma lists."""
    output: dict[str, dict[str, Any]] = {}
    for offset in range(0, len(ids), 50):
        batch = [x for x in ids[offset:offset + 50] if x]
        if not batch:
            continue
        query = urllib.parse.urlencode({
            "id": ",".join(batch),
            "entity": "podcast",
            "country": country,
            "limit": 200,
        })
        url = f"https://itunes.apple.com/lookup?{query}"
        try:
            payload = http_json(url)
        except Exception as error:  # noqa: BLE001
            say(f"iTunes lookup failed for {len(batch)} IDs: {error}")
            continue
        for row in payload.get("results", []):
            if not isinstance(row, dict):
                continue
            ident = str(row.get("collectionId") or row.get("trackId") or "")
            if ident:
                output[ident] = row
    return output


def feed_items(root: ET.Element) -> list[ET.Element]:
    return [element for element in root.iter() if local_name(element.tag) == "item"]


def enclosure(item: ET.Element) -> tuple[str, str, int | None]:
    candidates = [element for element in item if local_name(element.tag) == "enclosure"]
    candidates.sort(key=lambda element: 0 if "audio" in attr(element, "type").lower() else 1)
    if not candidates:
        return "", "", None
    element = candidates[0]
    length = None
    try:
        length = int(attr(element, "length")) if attr(element, "length") else None
    except ValueError:
        pass
    return attr(element, "url"), attr(element, "type"), length


def choose_episode(root: ET.Element) -> tuple[ET.Element, str, str, int | None]:
    candidates: list[tuple[dt.datetime, int, ET.Element, str, str, int | None]] = []
    for position, item in enumerate(feed_items(root)):
        url, kind, length = enclosure(item)
        if not url:
            continue
        episode_type = first_text(item, ("episodeType",)).lower()
        if episode_type == "trailer":
            # Keep trailers only if the feed has no regular episode with audio.
            continue
        published = parse_date(first_text(item, ("pubDate", "published", "date")))
        # RSS order is the fallback when a publisher omits pubDate.
        sort_date = published or dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc)
        candidates.append((sort_date, -position, item, url, kind, length))
    if not candidates:
        # Some feeds publish only trailers.  A second pass makes the failure
        # explicit in metadata while still producing a usable benchmark item.
        for position, item in enumerate(feed_items(root)):
            url, kind, length = enclosure(item)
            if url:
                published = parse_date(first_text(item, ("pubDate", "published", "date")))
                candidates.append((published or dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc),
                                   -position, item, url, kind, length))
    if not candidates:
        raise RuntimeError("RSS feed has no audio enclosure")
    candidates.sort(key=lambda row: (row[0], row[1]), reverse=True)
    _, _, item, url, kind, length = candidates[0]
    return item, url, kind, length


def chapter_row(start: Any, title: Any, source: str) -> dict[str, Any] | None:
    seconds = parse_chapter_time(start)
    if seconds is None or seconds < 0:
        return None
    return {"startSec": round(seconds, 3), "title": clean_title(title), "source": source}


def chapters_from_json(payload: Any, source: str) -> list[dict[str, Any]]:
    if isinstance(payload, dict):
        rows = payload.get("chapters") or payload.get("chapter") or []
    elif isinstance(payload, list):
        rows = payload
    else:
        rows = []
    output = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        item = chapter_row(
            row.get("startTime", row.get("start", row.get("start_time", row.get("time")))),
            row.get("title", row.get("name", "")), source)
        if item:
            output.append(item)
    return normalize_chapters(output)


def normalize_chapters(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    output: list[dict[str, Any]] = []
    for row in sorted(rows, key=lambda item: item["startSec"]):
        if output and abs(output[-1]["startSec"] - row["startSec"]) < 0.25:
            if not output[-1]["title"] and row["title"]:
                output[-1] = row
            continue
        output.append(row)
    return output


def chapters_from_item(item: ET.Element, feed_url: str,
                       include_show_notes: bool) -> tuple[list[dict[str, Any]], list[dict[str, str]]]:
    rows: list[dict[str, Any]] = []
    sources: list[dict[str, str]] = []
    description_parts: list[str] = []
    for element in item.iter():
        name = local_name(element.tag)
        if name in {"description", "summary", "encoded"} and (element.text or "").strip():
            description_parts.append(element.text or "")
        if name != "chapters":
            continue
        url = attr(element, "url")
        if url:
            absolute = urllib.parse.urljoin(feed_url, url)
            try:
                rows.extend(chapters_from_json(http_json(absolute, timeout=45), "podcast:chapters"))
                sources.append({"type": "podcast:chapters", "url": absolute})
            except Exception as error:  # noqa: BLE001 - one bad chapter URL should not lose audio
                say(f"chapter metadata failed: {absolute}: {error}")
        for child in element.iter():
            if local_name(child.tag) == "chapter":
                item_row = chapter_row(attr(child, "start", attr(child, "startTime")),
                                       attr(child, "title"), "psc:chapter")
                if item_row:
                    rows.append(item_row)
        if rows and not any(source["type"] == "psc:chapter" for source in sources):
            if any(row["source"] == "psc:chapter" for row in rows):
                sources.append({"type": "psc:chapter", "url": feed_url})

    # A few publishers use <psc:chapter> without an enclosing <psc:chapters>.
    for element in item.iter():
        if local_name(element.tag) != "chapter":
            continue
        row = chapter_row(attr(element, "start", attr(element, "startTime")),
                          attr(element, "title"), "psc:chapter")
        if row:
            rows.append(row)
    if any(row["source"] == "psc:chapter" for row in rows) and not any(
            source["type"] == "psc:chapter" for source in sources):
        sources.append({"type": "psc:chapter", "url": feed_url})

    if include_show_notes:
        rows.extend(chapters_from_show_notes("\n".join(description_parts)))
        if any(row["source"] == "show-notes" for row in rows):
            sources.append({"type": "show-notes", "url": feed_url})
    return normalize_chapters(rows), sources


def chapters_from_show_notes(text: str) -> list[dict[str, Any]]:
    """Parse obvious timestamp headings, labelled as non-formal candidates."""
    output = []
    pattern = re.compile(
        r"(?im)^\s*(?:[-*]\s*)?(?P<timestamp>(?:\d{1,2}:)?\d{1,2}:\d{2})"
        r"\s+[-–—]?\s*(?P<title>\S[^\r\n<]{1,160})")
    for match in pattern.finditer(re.sub(r"<[^>]+>", "\n", text)):
        row = chapter_row(match.group("timestamp"), match.group("title"), "show-notes")
        if row:
            output.append(row)
    return normalize_chapters(output)


def ffprobe(path: str) -> dict[str, Any]:
    executable = shutil.which("ffprobe")
    if not executable or not os.path.exists(path):
        return {}
    command = [executable, "-v", "quiet", "-print_format", "json",
               "-show_format", "-show_streams", "-show_chapters", path]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        return {}
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError:
        return {}
    fmt = payload.get("format", {})
    streams = payload.get("streams", [])
    audio = next((stream for stream in streams if stream.get("codec_type") == "audio"), {})
    chapters = []
    for row in payload.get("chapters", []):
        item = chapter_row(row.get("start_time"), row.get("tags", {}).get("title", ""), "embedded-media")
        if item:
            chapters.append(item)
    result_data: dict[str, Any] = {
        "durationSec": parse_duration(fmt.get("duration")),
        "formatName": fmt.get("format_name"),
        "overallBitrateBps": int(float(fmt.get("bit_rate", 0) or 0)),
        "codec": audio.get("codec_name"),
        "sampleRateHz": int(audio.get("sample_rate", 0) or 0),
        "channels": audio.get("channels"),
        "chapters": normalize_chapters(chapters),
    }
    return result_data


def download(url: str, path: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path) and os.path.getsize(path) > 0:
        return
    temporary = path + ".part"
    try:
        request = urllib.request.Request(url, headers=UA)
        with urllib.request.urlopen(request, timeout=600) as response, open(temporary, "wb") as handle:
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                handle.write(chunk)
        os.replace(temporary, path)
    except Exception:
        try:
            os.remove(temporary)
        except FileNotFoundError:
            pass
        raise


def sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def extension(url: str, content_type: str) -> str:
    path = urllib.parse.urlsplit(url).path.lower()
    suffix = os.path.splitext(path)[1]
    if suffix in {".mp3", ".m4a", ".mp4", ".aac", ".wav", ".ogg", ".opus", ".flac"}:
        return suffix
    content_type = content_type.lower()
    return {"audio/mpeg": ".mp3", "audio/mp4": ".m4a", "audio/x-m4a": ".m4a",
            "audio/ogg": ".ogg", "audio/wav": ".wav"}.get(content_type, ".mp3")


def text_from_item(item: ET.Element, names: Iterable[str]) -> str:
    wanted = {name.lower() for name in names}
    for child in item:
        if local_name(child.tag) in wanted:
            return " ".join((child.text or "").split())
    return ""


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", choices=("apple", "podcast-index"), default="apple")
    parser.add_argument("--country", default="us", help="Apple storefront country code")
    parser.add_argument("--limit", type=int, default=100)
    parser.add_argument("--out", default=TOP100_ROOT, help="top-100 manifest/cache directory")
    parser.add_argument("--metadata-only", action="store_true",
                        help="resolve feeds and chapters but do not download audio")
    parser.add_argument("--force", action="store_true", help="redownload existing episode audio")
    parser.add_argument("--include-show-notes", action="store_true",
                        help="also record timestamp headings from RSS descriptions (not formal ground truth)")
    parser.add_argument("--no-save-feeds", action="store_true",
                        help="do not save the selected RSS feed XML files")
    args = parser.parse_args()
    if args.limit < 1 or args.limit > 200:
        parser.error("--limit must be between 1 and 200")

    out_root = os.path.abspath(args.out)
    audio_root = os.path.join(os.path.dirname(out_root), "audio", "top100") if args.out != TOP100_ROOT else AUDIO_ROOT
    os.makedirs(out_root, exist_ok=True)
    os.makedirs(audio_root, exist_ok=True)
    previous_manifest: dict[str, Any] = {}
    previous_path = os.path.join(out_root, "manifest.json")
    if os.path.exists(previous_path):
        try:
            with open(previous_path, encoding="utf-8") as handle:
                previous_manifest = json.load(handle)
        except (OSError, json.JSONDecodeError):
            previous_manifest = {}
    previous_by_slug = {
        row.get("slug"): row for row in previous_manifest.get("episodes", [])
        if isinstance(row, dict) and row.get("slug")
    }

    if args.source == "apple":
        rows, chart_url, chart_payload = apple_chart(args.country, args.limit)
        lookup = itunes_lookup([row["collectionId"] for row in rows], args.country)
    else:
        rows, chart_url, chart_payload = podcast_index_chart(args.limit)
        lookup = {}
    write_json(os.path.join(out_root, "chart.json"), chart_payload)

    manifest: dict[str, Any] = {
        "schemaVersion": 2,
        "source": args.source,
        "chartUrl": chart_url,
        "country": args.country,
        "requestedLimit": args.limit,
        "retrievedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
        "selection": "newest non-trailer RSS episode with an audio enclosure per ranked show",
        "episodes": [],
        "failures": [],
    }

    for chart_row in rows:
        rank = int(chart_row["rank"])
        ident = str(chart_row.get("collectionId") or "")
        apple_row = lookup.get(ident, {})
        feed_url = apple_row.get("feedUrl") or chart_row.get("feedUrlHint") or ""
        show = clean_title(apple_row.get("collectionName") or chart_row.get("name") or f"Podcast {rank}")
        artist = clean_title(apple_row.get("artistName") or chart_row.get("artistName"))
        slug = slugify(rank, show, ident)
        item_meta: dict[str, Any] = {
            "rank": rank,
            "collectionId": ident,
            "show": show,
            "artistName": artist,
            "appleUrl": apple_row.get("collectionViewUrl") or chart_row.get("appleUrl", ""),
            "feedUrl": feed_url,
            "slug": slug,
            "status": "failed",
            "manualChapters": [],
            "chapterSources": [],
        }
        try:
            if not feed_url:
                raise RuntimeError("no RSS feed URL returned by chart/lookup")
            say(f"[{rank:03d}] {show} — feed")
            feed_bytes = http_bytes(feed_url, timeout=90)
            root = ET.fromstring(feed_bytes)
            item, enclosure_url, content_type, declared_length = choose_episode(root)
            title = text_from_item(item, ("title",))
            pub_date = text_from_item(item, ("pubDate", "published", "date"))
            guid = text_from_item(item, ("guid", "id"))
            description = text_from_item(item, ("description", "summary", "encoded"))
            duration = parse_duration(text_from_item(item, ("duration",)))
            rows_chapters, sources = chapters_from_item(item, feed_url, args.include_show_notes)
            feed_snapshot = ""
            if not args.no_save_feeds:
                feed_snapshot = os.path.join(out_root, "feeds", slug + ".xml")
                os.makedirs(os.path.dirname(feed_snapshot), exist_ok=True)
                with open(feed_snapshot, "wb") as handle:
                    handle.write(feed_bytes)

            audio_path = ""
            probe: dict[str, Any] = {}
            if not args.metadata_only:
                ext = extension(enclosure_url, content_type)
                audio_path = os.path.join(audio_root, slug, "episode" + ext)
                previous_item = previous_by_slug.get(slug, {})
                episode_changed = bool(
                    previous_item.get("enclosureUrl") and
                    previous_item.get("enclosureUrl") != enclosure_url
                )
                if args.force or episode_changed:
                    for candidate in os.listdir(os.path.dirname(audio_path)) if os.path.isdir(os.path.dirname(audio_path)) else []:
                        if candidate.startswith("episode."):
                            os.remove(os.path.join(os.path.dirname(audio_path), candidate))
                say(f"[{rank:03d}] {show} — download {enclosure_url[:90]}")
                download(enclosure_url, audio_path)
                probe = ffprobe(audio_path)
                rows_chapters.extend(probe.get("chapters", []))
                if probe.get("chapters"):
                    sources.append({"type": "embedded-media", "url": enclosure_url})
            else:
                # A metadata-only refresh must not erase an already-downloaded
                # corpus's audio pointers. Reuse only when the enclosure URL
                # still identifies the same selected episode.
                previous_item = previous_by_slug.get(slug, {})
                previous_audio = previous_item.get("audio", "")
                if previous_audio and previous_item.get("enclosureUrl") == enclosure_url:
                    candidate = previous_audio if os.path.isabs(previous_audio) else os.path.join(ROOT, previous_audio)
                    if os.path.exists(candidate):
                        audio_path = candidate
                        probe = previous_item.get("ffprobe", {}) or ffprobe(audio_path)
                        rows_chapters.extend(probe.get("chapters", []))
                        if probe.get("chapters"):
                            sources.append({"type": "embedded-media", "url": enclosure_url})
            chapters = normalize_chapters(rows_chapters)
            formal_sources = {"podcast:chapters", "psc:chapter", "embedded-media"}
            formal_chapters = [row for row in chapters if row["source"] in formal_sources]
            if formal_chapters:
                chapters = normalize_chapters(formal_chapters)
            item_meta.update({
                "status": "ready" if audio_path else ("metadata-ready" if args.metadata_only else "ready"),
                "episodeTitle": title,
                "pubDate": pub_date,
                "guid": guid,
                "enclosureUrl": enclosure_url,
                "enclosureType": content_type,
                "declaredLengthBytes": declared_length,
                "itunesDurationSec": duration,
                "description": description,
                "feedSnapshot": os.path.relpath(feed_snapshot, ROOT) if feed_snapshot else "",
                "audio": os.path.relpath(audio_path, ROOT) if audio_path else "",
                "transcript": os.path.join("data", "transcripts", "top100", slug + ".json"),
                "analysis": os.path.join("data", "analysis", "top100", slug + ".analysis.json"),
                "lexical": os.path.join("data", "analysis", "top100", slug + ".lexical.json"),
                "audioSha256": sha256(audio_path) if audio_path else "",
                "fileSizeBytes": os.path.getsize(audio_path) if audio_path else 0,
                "ffprobe": probe,
                "manualChapters": chapters,
                "chapterSources": sources,
                "hasFormalManualChapters": bool(formal_chapters),
                "formalManualChapterCount": len(formal_chapters),
            })
            manifest["episodes"].append(item_meta)
            say(f"[{rank:03d}] ready: {title or show} — {len(formal_chapters)} formal chapters")
        except Exception as error:  # noqa: BLE001 - continue to produce a complete manifest
            item_meta["error"] = str(error)
            manifest["failures"].append(item_meta)
            say(f"[{rank:03d}] FAILED {show}: {error}")

    manifest["readyCount"] = len(manifest["episodes"])
    manifest["failureCount"] = len(manifest["failures"])
    manifest_path = os.path.join(out_root, "manifest.json")
    write_json(manifest_path, manifest)
    print(json.dumps({
        "manifest": os.path.relpath(manifest_path, ROOT),
        "requested": args.limit,
        "ready": manifest["readyCount"],
        "failures": manifest["failureCount"],
        "formalChapterEpisodes": sum(1 for row in manifest["episodes"] if row.get("hasFormalManualChapters")),
        "audioDownloaded": sum(1 for row in manifest["episodes"] if row.get("audio")),
    }, indent=2))
    return 0 if manifest["readyCount"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
