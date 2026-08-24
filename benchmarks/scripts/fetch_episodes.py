#!/usr/bin/env python3
"""Fetch the latest episode of each benchmark podcast. Idempotent: skips existing files."""
import json, os, subprocess, sys, urllib.request, xml.etree.ElementTree as ET
from email.utils import parsedate_to_datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AUDIO = os.path.join(ROOT, "data", "audio")

FEEDS = [
    ("indicator",   "The Indicator from Planet Money",   "https://feeds.npr.org/510325/podcast.xml"),
    ("everyday-things", "The Economics of Everyday Things", "https://feeds.simplecast.com/ob9OSBIN"),
    ("p1-matt-tommy","P1 with Matt and Tommy",            "https://feeds.acast.com/public/shows/63e24225436c36001119fc66"),
    ("waveform",    "Waveform: The MKBHD Podcast",        "https://feeds.megaphone.fm/STU4418364045"),
]
UA = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) podcast-benchmark/1.0"}
ITUNES = "{http://www.itunes.com/dtds/podcast-1.0.dtd}"

def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=60).read()

def ffprobe(path):
    out = subprocess.run(["ffprobe","-v","quiet","-print_format","json","-show_format","-show_streams",path],
                         capture_output=True, text=True).stdout
    d = json.loads(out)
    a = next((s for s in d["streams"] if s["codec_type"]=="audio"), {})
    return {
        "duration_sec": round(float(d["format"]["duration"]), 2),
        "format_name": d["format"].get("format_name"),
        "overall_bitrate_bps": int(d["format"].get("bit_rate", 0) or 0),
        "codec": a.get("codec_name"), "codec_profile": a.get("profile"),
        "sample_rate_hz": int(a.get("sample_rate", 0) or 0),
        "channels": a.get("channels"),
        "stream_bitrate_bps": int(a.get("bit_rate", 0) or 0),
    }

def main():
    results = []
    for slug, show, feed_url in FEEDS:
        sys.stderr.write(f"[{slug}] feed...\n")
        root = ET.fromstring(get(feed_url))
        chan = root.find("channel")
        items = chan.findall("item")
        def pub(it):
            t = it.findtext("pubDate")
            try: return parsedate_to_datetime(t)
            except Exception: return None
        dated = [(pub(i), i) for i in items]
        dated = [d for d in dated if d[0]]
        dated.sort(key=lambda x: x[0], reverse=True)
        # RSS order is authoritative for "latest"; cross-check with pubDate
        latest = dated[0][1] if dated else items[0]
        enc = latest.find("enclosure")
        url = enc.get("url")
        title = (latest.findtext("title") or "").strip()
        pubdate = latest.findtext("pubDate")
        ep_dur = latest.findtext(ITUNES+"duration")
        guid = latest.findtext("guid")
        ext = ".mp3" if ".mp3" in url.lower().split("?")[0] else os.path.splitext(url.split("?")[0])[1] or ".mp3"
        d = os.path.join(AUDIO, slug); os.makedirs(d, exist_ok=True)
        path = os.path.join(d, "episode"+ext)
        if not os.path.exists(path) or os.path.getsize(path) == 0:
            sys.stderr.write(f"[{slug}] downloading {url[:90]}...\n")
            tmp = path+".part"
            with open(tmp,"wb") as f:
                r = urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=300)
                while True:
                    b = r.read(1<<20)
                    if not b: break
                    f.write(b)
            os.rename(tmp, path)
        meta = {"slug":slug,"show":show,"feed_url":feed_url,"episode_title":title,
                "pub_date":pubdate,"guid":guid,"enclosure_url":url,
                "itunes_duration":ep_dur,"file":os.path.relpath(path, ROOT),
                "file_size_bytes":os.path.getsize(path), **ffprobe(path)}
        with open(os.path.join(d,"meta.json"),"w") as f: json.dump(meta,f,indent=2)
        results.append(meta)
        sys.stderr.write(f"[{slug}] {meta['duration_sec']}s {meta['file_size_bytes']/1e6:.1f}MB {meta['codec']}\n")
    with open(os.path.join(ROOT,"data","episodes.json"),"w") as f: json.dump(results,f,indent=2)
    print(json.dumps(results, indent=2))

main()
