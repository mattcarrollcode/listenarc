"""A quick-review page for the pilot's review episodes.

    python -m structure_labels.review runs/structure/pilot

Writes ``review.html``, a single local file (it contains corpus transcript
text, so it stays in the git-ignored run directory). Each episode shows one
prompt variant's voted chapters, chosen at random and not named, so your
corrections are a fair yardstick for all three. For each chapter you see the
sentences around its start and can change the type or title, move the start
by a sentence, delete it, or add a chapter. "Save corrections" downloads
``review-corrections.json``; put it in the run directory and rerun collect.

A player streams the episode from the publisher's own enclosure URL (the
transcribed audio was deleted after transcription) at 1x to 8x, highlighting
the sentence being heard in the full transcript. Dynamically inserted ads can
differ from the transcribed file, so the audio may drift after an ad break;
"Sync" then re-aligns it to a sentence you click while you hear it.
"""

import argparse
import json
from pathlib import Path
import random

from structure_labels import LABEL_TYPES
from structure_labels import episodes as E
from structure_labels.prompt import clock
from structure_labels.validate import parse, repair
from structure_labels.vote import combine

SEED = 20261205
RATES = (1, 2, 2.5, 3, 8)

PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Chapter review</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
:root{color-scheme:light dark;--fg:#1d1d1f;--muted:#6e6e73;--line:#d2d2d7;--bg:#fff;--card:#f5f5f7;--accent:#0a66c2;--hl:#fff3b0;--hlfg:#1d1d1f}
@media (prefers-color-scheme:dark){:root{--fg:#f5f5f7;--muted:#a1a1a6;--line:#3a3a3c;--bg:#161617;--card:#1f1f21;--accent:#4c9bff;--hl:#5a4a00;--hlfg:#fff7cc}}
*{box-sizing:border-box}body{margin:0;font:15px/1.45 -apple-system,system-ui,sans-serif;color:var(--fg);background:var(--bg)}
header{position:sticky;top:0;background:var(--bg);border-bottom:1px solid var(--line);padding:10px 20px;display:flex;gap:12px;align-items:center;z-index:3}
header h1{font-size:16px;margin:0;flex:1}button,select,input{font:inherit;color:inherit}
button{border:1px solid var(--line);background:var(--card);border-radius:7px;padding:4px 10px;cursor:pointer}
button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
button.on{background:var(--accent);border-color:var(--accent);color:#fff}
.layout{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:20px;max-width:1500px;margin:0 auto;padding:16px 20px 80px}
@media (max-width:1000px){.layout{grid-template-columns:1fr}}
.ep h2{font-size:18px;margin:4px 0}.muted{color:var(--muted)}
.ch{border:1px solid var(--line);border-radius:10px;padding:10px 12px;margin:10px 0;background:var(--card)}
.ch.ad{opacity:.55}.row{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.row input{flex:1;min-width:200px;padding:4px 8px;border:1px solid var(--line);border-radius:6px;background:var(--bg)}
.row select{padding:3px 6px;border-radius:6px;border:1px solid var(--line);background:var(--bg)}
.ctx{margin:8px 0 0;font-size:13.5px}.ctx div{padding:1px 0}.ctx .start{font-weight:600}
.t{color:var(--muted);font-variant-numeric:tabular-nums;margin-right:6px}
a.jump{color:var(--accent);cursor:pointer;text-decoration:none;font-variant-numeric:tabular-nums}
.nav{display:flex;gap:8px;margin-top:18px;align-items:center}
.side{position:sticky;top:58px;align-self:start;height:calc(100vh - 74px);display:flex;flex-direction:column;border:1px solid var(--line);border-radius:10px;background:var(--card)}
.player{padding:10px 12px;border-bottom:1px solid var(--line);display:flex;flex-direction:column;gap:8px}
.player audio{width:100%}
.rates{display:flex;gap:6px;flex-wrap:wrap;align-items:center}
.note{font-size:12.5px}
.tx{overflow-y:auto;padding:6px 12px 40px;font-size:14px}
.tx .s{padding:2px 4px;border-radius:5px;cursor:pointer}
.tx .s:hover{background:var(--bg)}
.tx .s.ad{opacity:.5}
.tx .s.now{background:var(--hl);color:var(--hlfg)}
.tx .chap{margin:12px 0 4px;font-weight:600;font-size:13px;color:var(--accent)}
body.syncing .tx .s{outline:1px dashed var(--accent)}
</style></head><body>
<header><h1>Chapter review <span class="muted" id="pos"></span></h1>
<button id="prev">Previous</button><button id="next">Next</button>
<button class="primary" id="save">Save corrections</button></header>
<div class="layout"><main id="main"></main>
<aside class="side"><div class="player">
  <audio id="audio" controls preload="none"></audio>
  <div class="rates"><span class="muted">Speed</span><span id="rates"></span>
    <span style="flex:1"></span>
    <button id="follow" class="on" title="Keep the current sentence in view">Follow</button>
    <button id="sync" title="Then click the sentence you are hearing">Sync</button></div>
  <div class="note muted" id="note"></div>
</div><div class="tx" id="tx"></div></aside></div>
<script>
const DATA = __DATA__;
const TYPES = __TYPES__;
const RATES = __RATES__;
const KEY = "chapter-review-" + DATA.run;
const state = JSON.parse(localStorage.getItem(KEY) || "null") || {index: 0, episodes: {}};
state.rate = state.rate || 1;
state.anchors = state.anchors || {};
DATA.episodes.forEach(e => { if (!state.episodes[e.episode_id]) state.episodes[e.episode_id] =
  {accepted: false, chapters: e.chapters.map(c => ({start: c.start, type: c.type, title: c.title}))}; });
const persist = () => localStorage.setItem(KEY, JSON.stringify(state));
const el = (tag, attrs = {}, ...kids) => { const n = document.createElement(tag);
  Object.entries(attrs).forEach(([k, v]) => k.startsWith("on") ? n.addEventListener(k.slice(2), v) : n.setAttribute(k, v));
  kids.flat().forEach(k => n.append(k)); return n; };
const audio = document.getElementById("audio");
const tx = document.getElementById("tx");
let follow = true, syncing = false, current = -1, loaded = null;

// Audio time <-> transcript time. Each anchor pairs an audio time with the
// transcript time heard then; the latest anchor at or before a point applies.
const ep = () => DATA.episodes[state.index];
const anchors = () => (state.anchors[ep().episode_id] || [{a: 0, t: 0}]).slice().sort((x, y) => x.a - y.a);
function toTranscript(a) { let k = {a: 0, t: 0}; for (const x of anchors()) if (x.a <= a) k = x; return a - k.a + k.t; }
function toAudio(t) { let k = {a: 0, t: 0}; for (const x of anchors()) if (x.t <= t) k = x; return t - k.t + k.a; }
function sentenceAt(t) { const s = ep().sentences; let lo = 0, hi = s.length - 1, best = 0;
  while (lo <= hi) { const mid = (lo + hi) >> 1; if (s[mid].s <= t) { best = mid; lo = mid + 1; } else hi = mid - 1; }
  return best; }
function seek(t) { audio.currentTime = Math.max(0, toAudio(t)); if (audio.paused) audio.play().catch(() => {}); }
function nextOpen(e, i, dir) { for (let j = i + dir; j >= 0 && j < e.sentences.length; j += dir) if (!e.sentences[j].ad) return j; return i; }

function setRate(r) { state.rate = r; persist(); audio.playbackRate = r;
  document.querySelectorAll("#rates button").forEach(b => b.classList.toggle("on", Number(b.dataset.r) === r));
  note(); }
function note() { const n = document.getElementById("note"); const k = anchors().length - 1;
  n.textContent = (k ? `Synced at ${k} point${k > 1 ? "s" : ""}. ` : "") +
    "Audio streams from the publisher and may carry different ads than the transcript; if the highlight drifts, press Sync and click the sentence you hear."; }
document.getElementById("rates").append(...RATES.map(r => el("button", {"data-r": r, onclick: () => setRate(r)}, r + "x")));
document.getElementById("follow").onclick = ev => { follow = !follow; ev.target.classList.toggle("on", follow); };
document.getElementById("sync").onclick = ev => { syncing = !syncing; ev.target.classList.toggle("on", syncing);
  document.body.classList.toggle("syncing", syncing); };

function renderTranscript() {
  const e = ep(), s = state.episodes[e.episode_id];
  const starts = new Map(s.chapters.map(c => [c.start, c]));
  const adStart = new Map(e.ads.map(a => [a.first, a]));
  tx.replaceChildren(); current = -1;
  e.sentences.forEach((x, i) => {
    if (starts.has(i)) { const c = starts.get(i); tx.append(el("div", {class: "chap"}, `${x.t} · ${c.type}${c.title ? " · " + c.title : ""}`)); }
    else if (adStart.has(i)) tx.append(el("div", {class: "chap"}, `${x.t} · ad · ${adStart.get(i).sponsor || ""}`));
    tx.append(el("div", {class: "s" + (x.ad ? " ad" : ""), "data-i": i, onclick: () => {
      if (syncing) { const list = (state.anchors[e.episode_id] ||= [{a: 0, t: 0}]);
        list.push({a: audio.currentTime, t: x.s}); persist(); syncing = false;
        document.getElementById("sync").classList.remove("on"); document.body.classList.remove("syncing");
        note(); highlight(true); }
      else seek(x.s); }}, el("span", {class: "t"}, x.t), x.x));
  });
}
function highlight(force) {
  const i = sentenceAt(toTranscript(audio.currentTime));
  if (i === current && !force) return;
  tx.querySelector(".s.now")?.classList.remove("now");
  const n = tx.querySelector(`.s[data-i="${i}"]`); current = i;
  if (n) { n.classList.add("now"); if (follow) n.scrollIntoView({block: "center", behavior: audio.playbackRate > 3 ? "auto" : "smooth"}); }
}
audio.addEventListener("timeupdate", () => highlight(false));
audio.addEventListener("seeked", () => highlight(true));
audio.addEventListener("ratechange", () => { if (audio.playbackRate !== state.rate) audio.playbackRate = state.rate; });
audio.addEventListener("loadedmetadata", () => { audio.playbackRate = state.rate; });

function render() {
  const e = ep(), s = state.episodes[e.episode_id];
  document.getElementById("pos").textContent = `${state.index + 1} of ${DATA.episodes.length}` +
    ` · ${Object.values(state.episodes).filter(x => x.accepted).length} done`;
  if (loaded !== e.episode_id) { audio.src = e.audio || ""; audio.playbackRate = state.rate; loaded = e.episode_id; }
  const main = document.getElementById("main"); main.replaceChildren();
  main.append(el("div", {class: "ep"}, el("h2", {}, e.title), el("div", {class: "muted"}, `${e.show} · ${e.length}`)));
  const items = [...s.chapters.map((c, k) => ({kind: "label", c, k})),
                 ...e.ads.map(a => ({kind: "ad", a}))].sort((x, y) =>
    (x.kind === "ad" ? x.a.first : x.c.start) - (y.kind === "ad" ? y.a.first : y.c.start));
  for (const it of items) {
    if (it.kind === "ad") { const x = e.sentences[it.a.first];
      main.append(el("div", {class: "ch ad"}, el("a", {class: "jump", onclick: () => seek(x.s)}, x.t), ` · ad · ${it.a.sponsor || ""}`)); continue; }
    const c = it.c, k = it.k, sent = e.sentences;
    const type = el("select", {onchange: ev => { c.type = ev.target.value; persist(); renderTranscript(); highlight(true); }},
      TYPES.map(t => { const o = el("option", {value: t}, t); if (t === c.type) o.selected = true; return o; }));
    const title = el("input", {value: c.title, placeholder: "title", oninput: ev => { c.title = ev.target.value; persist(); },
      onchange: () => { renderTranscript(); highlight(true); }});
    const move = d => () => { c.start = nextOpen(e, c.start, d); persist(); render(); };
    const ctx = el("div", {class: "ctx"});
    for (let j = Math.max(0, c.start - 2); j <= Math.min(sent.length - 1, c.start + 2); j++)
      ctx.append(el("div", {class: j === c.start ? "start" : ""}, el("a", {class: "jump t", onclick: () => seek(sent[j].s)}, sent[j].t),
        (sent[j].ad ? "[ad] " : "") + sent[j].x));
    main.append(el("div", {class: "ch"}, el("div", {class: "row"},
      el("a", {class: "jump", title: "play from here", onclick: () => seek(sent[c.start].s)}, "▶ " + sent[c.start].t),
      type, title, el("button", {onclick: move(-1), title: "start one sentence earlier"}, "↑"),
      el("button", {onclick: move(1), title: "start one sentence later"}, "↓"),
      k ? el("button", {onclick: () => { s.chapters.splice(k, 1); persist(); render(); }}, "Delete") : ""), ctx));
  }
  const at = el("input", {placeholder: "mm:ss or h:mm:ss", style: "max-width:140px"});
  main.append(el("div", {class: "nav"}, el("span", {}, "Add a chapter at"), at,
    el("button", {onclick: () => { const p = at.value.split(":").map(Number); const secs = p.reduce((a, b) => a * 60 + b, 0);
      let best = e.sentences.findIndex(x => !x.ad && x.s >= secs); if (best < 0) return;
      s.chapters.push({start: best, type: "content", title: ""}); s.chapters.sort((a, b) => a.start - b.start);
      persist(); render(); }}, "Add"),
    el("button", {title: "add a chapter at the sentence playing now", onclick: () => {
      let i = sentenceAt(toTranscript(audio.currentTime)); if (e.sentences[i].ad) i = nextOpen(e, i, 1);
      if (s.chapters.some(c => c.start === i)) return;
      s.chapters.push({start: i, type: "content", title: ""}); s.chapters.sort((a, b) => a.start - b.start);
      persist(); render(); }}, "Add at playhead"),
    el("span", {style: "flex:1"}),
    el("button", {class: "primary", onclick: () => { s.accepted = true; persist();
      if (state.index < DATA.episodes.length - 1) state.index++; persist(); render(); window.scrollTo(0, 0); }},
      s.accepted ? "Accepted ✓ — next" : "Accept and next")));
  renderTranscript(); note(); highlight(true);
}
document.getElementById("prev").onclick = () => { state.index = Math.max(0, state.index - 1); persist(); render(); window.scrollTo(0, 0); };
document.getElementById("next").onclick = () => { state.index = Math.min(DATA.episodes.length - 1, state.index + 1); persist(); render(); window.scrollTo(0, 0); };
document.getElementById("save").onclick = () => {
  const out = {run: DATA.run, shown: Object.fromEntries(DATA.episodes.map(e => [e.episode_id, e.variant])),
    episodes: state.episodes};
  const a = el("a", {href: URL.createObjectURL(new Blob([JSON.stringify(out, null, 1)], {type: "application/json"})),
    download: "review-corrections.json"}); a.click(); };
document.addEventListener("keydown", ev => { if (ev.target.matches("input, select, textarea")) return;
  if (ev.code === "Space") { ev.preventDefault(); audio.paused ? audio.play() : audio.pause(); } });
setRate(state.rate); render();
</script></body></html>
"""


def audio_urls(data_root: Path) -> dict[str, str]:
    """Each corpus episode's enclosure URL from the collection provenance."""
    out = {}
    for line in (data_root / "text-corpus-v1/provenance/original-episodes.jsonl").read_text().splitlines():
        row = json.loads(line)
        meta = row.get("metadata", {})
        url = meta.get("enclosure_url") or meta.get("enclosure_final_url")
        if url:
            out[row["episode_id"]] = url
    return out


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--data", type=Path, default=Path("data"))
    args = parser.parse_args()
    job = json.loads((args.run / "job.json").read_text())
    metas = {}
    for line in (args.run / "queue.jsonl").read_text().splitlines():
        row = json.loads(line)
        metas[row["request_id"]] = row["meta"]
    results = {}
    for line in (args.run / "results.jsonl").read_text().splitlines():
        res = json.loads(line)
        if "error" not in res:
            results[(res["episode_id"], res["variant"])] = res
    cat = E.catalog(args.data)
    urls = audio_urls(args.data)
    rng = random.Random(SEED)
    episodes = []
    for eid in job["review"]:
        options = [v for v in job["variants"] if (eid, v) in results]
        if not options:
            continue
        variant = rng.choice(options)
        res = results[(eid, variant)]
        meta = metas[res["request_id"]]
        # Same re-check of the raw answers as collect, so both agree.
        samples = [a for a, e in (repair(parse(x["text"]), meta) for x in res["samples"]) if not e]
        greedy = next((a for a, e in (repair(parse(t["text"]), meta)
                                      for t in res["greedy_attempts"]) if not e), None)
        voted = combine(samples, greedy, meta, job["samples"])
        ep = E.load(cat, eid)
        episodes.append({
            "episode_id": eid, "variant": variant, "show": ep.show, "title": ep.title,
            "length": clock(ep.duration), "audio": urls.get(eid),
            "chapters": [{k: c[k] for k in ("start", "type", "title")} for c in voted["chapters"]],
            "ads": [{"first": a.first_sentence, "sponsor": a.sponsor} for a in ep.ads],
            "sentences": [{"t": clock(s.start), "s": round(s.start, 2), "x": s.text,
                           "ad": s.ad is not None} for s in ep.sentences]})
    data = {"run": args.run.name, "episodes": episodes}
    page = (PAGE.replace("__DATA__", json.dumps(data).replace("</", "<\\/"))
            .replace("__TYPES__", json.dumps(list(LABEL_TYPES)))
            .replace("__RATES__", json.dumps(list(RATES))))
    out = args.run / "review.html"
    out.write_text(page)
    print(f"{len(episodes)} episodes ({sum(bool(e['audio']) for e in episodes)} with audio) -> {out.resolve()}")


if __name__ == "__main__":
    main()
