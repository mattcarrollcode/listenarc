#!/usr/bin/env python3
"""Verify that transcript timestamps line up with the actual audio.

For every ground-truth ad boundary we cut a short clip out of the ORIGINAL mp3 at
the timestamp the transcript claims, transcribe that clip independently, and
compare the words we get back with the words the full-episode transcript has at
that same time. If timestamps had drifted, the clip would contain different words.

This is an objective check that does not depend on anyone listening.
"""
import json, os, subprocess, sys, tempfile, re, difflib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "transcribe", ".build", "release", "transcribe")
GT = json.load(open(os.path.join(ROOT, "ground_truth", "ads.json")))
WORK = tempfile.mkdtemp(prefix="verify-")
CLIP = 8.0

def norm(t):
    return re.sub(r"[^a-z0-9 ]", "", t.lower()).split()

def transcribe_clip(mp3, start, dur, tag):
    clip = os.path.join(WORK, f"{tag}.mp3")
    subprocess.run(["/opt/homebrew/bin/ffmpeg","-nostdin","-v","error","-y",
                    "-ss",str(start),"-t",str(dur),"-i",mp3,"-c","copy",clip], check=True)
    out = os.path.join(WORK, tag+"-out")
    r = subprocess.run([BIN,"--audio",clip,"--slug",tag,"--out",out,"--force"],
                       capture_output=True, text=True)
    j = os.path.join(out, tag+".json")
    if not os.path.exists(j):
        return None
    d = json.load(open(j))
    return " ".join(s["text"] for s in d["segments"]).strip()

def words_at(segs, t0, t1):
    out = []
    for s in segs:
        for w in s["words"]:
            if w["s"] >= t0 - 0.15 and w["s"] < t1:
                out.append(w["t"].strip())
    return " ".join(out).strip()

rows = []
for ep in GT["episodes"]:
    slug = ep["slug"]
    mp3 = os.path.join(ROOT, "data", "audio", slug, "episode.mp3")
    tr = json.load(open(os.path.join(ROOT, "data", "transcripts", slug + ".json")))
    segs = tr["segments"]
    for i, ad in enumerate(ep["ads"]):
        for edge, t in (("start", ad["startSec"]), ("end", ad["endSec"])):
            # For an end boundary look at the CLIP ENDING there, so we test the
            # last words of the ad rather than the first words of the content.
            t0 = t if edge == "start" else max(0, t - CLIP)
            if t0 + CLIP > ep["audioDurationSec"]:
                t0 = max(0, ep["audioDurationSec"] - CLIP)
            tag = f"{slug}-{i}-{edge}"
            got = transcribe_clip(mp3, t0, CLIP, tag)
            exp = words_at(segs, t0, t0 + CLIP)
            if got is None:
                rows.append((slug, i, edge, t0, 0.0, "CLIP FAILED", "")); continue
            a, b = norm(exp), norm(got)
            ratio = difflib.SequenceMatcher(None, a, b).ratio() if (a or b) else 1.0
            rows.append((slug, i, edge, t0, ratio, " ".join(a[:14]), " ".join(b[:14])))
            print(f"{slug:16} ad{i} {edge:5} t={t0:8.1f} similarity={ratio:.2f}")
            if ratio < 0.75:
                print(f"    full-episode: {' '.join(a[:20])}")
                print(f"    clip        : {' '.join(b[:20])}")
            sys.stdout.flush()

good = [r for r in rows if r[4] >= 0.75]
print(f"\n{len(good)}/{len(rows)} boundaries matched (similarity >= 0.75)")
print(f"mean similarity = {sum(r[4] for r in rows)/len(rows):.3f}")
json.dump([{"slug":r[0],"ad":r[1],"edge":r[2],"clipStart":r[3],"similarity":r[4],
            "fullEpisode":r[5],"clip":r[6]} for r in rows],
          open(os.path.join(ROOT,"ground_truth","boundary_verification.json"),"w"), indent=2)
