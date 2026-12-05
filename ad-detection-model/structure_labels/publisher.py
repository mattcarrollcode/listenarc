"""Publisher chapters for corpus episodes, from the shows' live RSS feeds.

Only a few corpus episodes have them (13 from 6 shows on December 4, 2026).
They are a free, human-written check on boundaries and titles, never a
training target. Their times follow the publisher's file, which can differ
from the transcribed download by dynamically inserted ads, so comparisons
use a tolerance.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import urllib.request
import xml.etree.ElementTree as ET

USER_AGENT = "ListenArc structure labeling (podcast feed reader)"
PODCAST_NS = "https://podcastindex.org/namespace/1.0"
PSC_NS = "http://podlove.org/simple-chapters"


def _get(url: str, timeout: int = 30) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read()


def _seconds(value: str) -> float:
    parts = [float(p) for p in value.strip().split(":")]
    total = 0.0
    for p in parts:
        total = total * 60 + p
    return total


def _chapters(item: ET.Element) -> tuple[str, list[dict]] | None:
    link = item.find(f"{{{PODCAST_NS}}}chapters")
    if link is not None and link.get("url"):
        data = json.loads(_get(link.get("url")))
        rows = [c for c in data.get("chapters", []) if c.get("toc", True) is not False]
        return "podcast:chapters", [{"start": float(c["startTime"]), "title": c.get("title", "")}
                                    for c in rows if "startTime" in c]
    psc = item.find(f"{{{PSC_NS}}}chapters")
    if psc is not None:
        return "psc:chapters", [{"start": _seconds(c.get("start", "0")), "title": c.get("title", "")}
                                for c in psc.findall(f"{{{PSC_NS}}}chapter")]
    return None


def fetch(data_root: Path) -> dict:
    corpus_ids = {r["episode_id"] for r in
                  json.loads((data_root / "text-corpus-v1/manifest.json").read_text())["records"]}
    by_feed: dict[str, dict[str, str]] = {}
    for line in (data_root / "text-corpus-v1/provenance/original-episodes.jsonl").read_text().splitlines():
        row = json.loads(line)
        url = row.get("metadata", {}).get("canonical_feed_url")
        if url and row["episode_id"] in corpus_ids:
            by_feed.setdefault(url, {})[row["episode_guid"]] = row["episode_id"]

    def one(url):
        found = {}
        try:
            root = ET.fromstring(_get(url))
        except Exception as error:  # a dead or malformed feed is just skipped
            return found, f"{url}: {error}"
        for item in root.iter("item"):
            guid = (item.findtext("guid") or "").strip()
            if guid in by_feed[url]:
                try:
                    got = _chapters(item)
                except Exception as error:
                    return found, f"{url} {guid}: {error}"
                if got and got[1]:
                    found[by_feed[url][guid]] = {"format": got[0], "feed": url, "chapters": got[1]}
        return found, None

    out, errors = {}, []
    with ThreadPoolExecutor(16) as pool:
        for found, error in pool.map(one, by_feed):
            out.update(found)
            if error:
                errors.append(error)
    return {"episodes": out, "feeds_checked": len(by_feed), "errors": errors}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("data"))
    parser.add_argument("--out", type=Path, default=Path("runs/structure/publisher-chapters.json"))
    args = parser.parse_args()
    result = fetch(args.data)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=1, sort_keys=True))
    print(f"{len(result['episodes'])} episodes with publisher chapters from "
          f"{result['feeds_checked']} feeds ({len(result['errors'])} feed errors) -> {args.out}")


if __name__ == "__main__":
    main()
