"""Output schema and deterministic checks for one labeler answer.

Standard library only: this runs on the TPU VM between a first answer and its
one retry, as well as on the Mac when results are collected.
"""

import json
import re

from structure_labels import LABEL_TYPES

TITLE_MAX = 60
CONTENT_MIN_SECONDS = 45.0
OTHER_MIN_SECONDS = 5.0
MAX_CHAPTERS_PER_HOUR = 25.0

SCHEMA = {
    "type": "object",
    "additionalProperties": False,
    "required": ["chapters", "suspected_ads"],
    "properties": {
        "chapters": {
            "type": "array",
            "minItems": 1,
            "items": {
                "type": "object",
                "additionalProperties": False,
                "required": ["start", "type", "title"],
                "properties": {
                    "start": {"type": "integer", "minimum": 0},
                    "type": {"type": "string", "enum": list(LABEL_TYPES)},
                    "title": {"type": "string", "maxLength": TITLE_MAX},
                },
            },
        },
        "suspected_ads": {"type": "array", "items": {"type": "integer", "minimum": 0}},
    },
}


def parse(text: str) -> dict | None:
    """The JSON object in an answer, tolerating a code fence around it."""
    text = text.strip()
    fenced = re.search(r"```(?:json)?\s*(\{.*\})\s*```", text, re.S)
    if fenced:
        text = fenced.group(1)
    elif not text.startswith("{"):
        first, last = text.find("{"), text.rfind("}")
        if first < 0 or last <= first:
            return None
        text = text[first:last + 1]
    try:
        value = json.loads(text)
    except json.JSONDecodeError:
        return None
    return value if isinstance(value, dict) else None


def _lengths(chapters: list[dict], meta: dict) -> list[float]:
    starts, ends, is_ad = meta["starts"], meta["ends"], meta["ad"]
    n = len(starts)
    out = []
    for k, c in enumerate(chapters):
        nxt = chapters[k + 1]["start"] if k + 1 < len(chapters) else n
        end_time = starts[nxt] if nxt < n else max(float(meta["duration"]), ends[-1])
        ad = sum(max(0.0, ends[i] - starts[i]) for i in range(c["start"], nxt) if is_ad[i])
        out.append(end_time - starts[c["start"]] - ad)
    return out


def _place_starts(answer: dict | None, meta: dict) -> dict | None:
    """Drop starts past the episode and move starts off locked ads.

    A start on a locked ad moves to the first sentence after that ad block
    (the model often labels a block it thinks is a promo); if that sentence
    already starts a chapter, or there is none, the start is dropped.
    """
    if not isinstance(answer, dict) or not isinstance(answer.get("chapters"), list):
        return answer
    is_ad, n = meta["ad"], len(meta["ad"])
    taken = {c.get("start") for c in answer["chapters"] if isinstance(c, dict)
             and isinstance(c.get("start"), int) and 0 <= c["start"] < n and not is_ad[c["start"]]}
    kept = []
    for c in answer["chapters"]:
        if not isinstance(c, dict) or not isinstance(c.get("start"), int):
            kept.append(c)
            continue
        start = c["start"]
        if not 0 <= start < n:
            continue
        if is_ad[start]:
            nxt = next((i for i in range(start, n) if not is_ad[i]), None)
            if nxt is None or nxt in taken:
                continue
            taken.add(nxt)
            c = {**c, "start": nxt}
        kept.append(c)
    return {**answer, "chapters": kept}


def repair(answer: dict | None, meta: dict) -> tuple[dict | None, list[str]]:
    """Fix placement and length breaks; leave every other break alone.

    Starts past the episode are dropped and starts on locked ads move off
    them (``_place_starts``). Then a too-short chapter joins the chapter
    before it; a too-short first chapter takes the next chapter's type and
    title. Too many chapters are reduced the same way, shortest first.
    """
    normalized, errors = check(_place_starts(answer, meta), meta)
    if normalized is None or not errors or any(
            "long; the minimum" not in e and "too many" not in e for e in errors):
        return normalized, errors
    chapters = [dict(c) for c in normalized["chapters"]]
    hours = max(float(meta["duration"]), 1.0) / 3600
    limit = max(1, int(MAX_CHAPTERS_PER_HOUR * hours + 0.999))
    while len(chapters) > 1:
        lengths = _lengths(chapters, meta)
        short = [k for k, c in enumerate(chapters) if lengths[k] < (
            CONTENT_MIN_SECONDS if c["type"] == "content" else OTHER_MIN_SECONDS)]
        if not short and len(chapters) <= limit:
            break
        k = short[0] if short else min(range(len(chapters)), key=lambda i: lengths[i])
        if k == 0:
            nxt = chapters.pop(1)
            chapters[0].update(type=nxt["type"], title=nxt["title"])
        else:
            chapters.pop(k)
    return check({"chapters": chapters, "suspected_ads": normalized["suspected_ads"]}, meta)


def check(answer: dict | None, meta: dict) -> tuple[dict | None, list[str]]:
    """Normalize an answer and list every rule it breaks.

    A chapter runs from its start sentence to the next chapter's start and may
    continue across locked ads; ad time does not count toward its length.
    """
    if answer is None:
        return None, ["the answer is not a JSON object"]
    starts, ends, is_ad = meta["starts"], meta["ends"], meta["ad"]
    n = len(starts)
    errors: list[str] = []
    raw = answer.get("chapters")
    if not isinstance(raw, list) or not raw:
        return None, ["`chapters` must be a non-empty list"]

    chapters = []
    seen = set()
    for c in raw:
        if not isinstance(c, dict):
            errors.append("every chapter must be an object")
            continue
        start, kind, title = c.get("start"), c.get("type"), c.get("title")
        if not isinstance(start, int) or not 0 <= start < n:
            errors.append(f"chapter start {start!r} is not a sentence number")
            continue
        if is_ad[start]:
            errors.append(f"chapter starts on s{start}, which is a locked ad")
            continue
        if start in seen:
            errors.append(f"two chapters start on s{start}")
            continue
        if kind not in LABEL_TYPES:
            errors.append(f"s{start}: type {kind!r} is not one of {', '.join(LABEL_TYPES)}")
            continue
        title = (title or "").strip() if isinstance(title, str) else ""
        if len(title) > TITLE_MAX:
            errors.append(f"s{start}: title is longer than {TITLE_MAX} characters")
            title = title[:TITLE_MAX].rstrip()
        if kind == "content" and not title:
            errors.append(f"s{start}: a content chapter needs a title")
        seen.add(start)
        chapters.append({"start": start, "type": kind, "title": title})
    chapters.sort(key=lambda c: c["start"])

    first_open = next((i for i in range(n) if not is_ad[i]), None)
    if first_open is None:
        return {"chapters": [], "suspected_ads": []}, []
    if not chapters:
        return None, errors or ["no usable chapters"]
    if chapters[0]["start"] != first_open:
        errors.append(f"the first chapter must start at s{first_open}, the first sentence "
                      "that is not a locked ad")

    duration = float(meta["duration"])
    for c, length in zip(chapters, _lengths(chapters, meta)):
        minimum = CONTENT_MIN_SECONDS if c["type"] == "content" else OTHER_MIN_SECONDS
        if length < minimum:
            errors.append(f"s{c['start']}: {c['type']} chapter is {length:.0f} s long; "
                          f"the minimum is {minimum:.0f} s")

    hours = max(duration, 1.0) / 3600
    limit = max(1, int(MAX_CHAPTERS_PER_HOUR * hours + 0.999))
    if len(chapters) > limit:
        errors.append(f"{len(chapters)} chapters is too many for this episode; "
                      f"use at most {limit}")

    suspected = answer.get("suspected_ads") or []
    suspected = sorted({s for s in suspected if isinstance(s, int) and 0 <= s < n and not is_ad[s]})
    return {"chapters": chapters, "suspected_ads": suspected}, errors
