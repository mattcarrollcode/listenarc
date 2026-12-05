"""Voted labels to a structure-corpus record covering every word.

Chapters are contiguous word spans in order. A labeled chapter that continues
across an ad break is written as several spans sharing its ``chapter``
number; only its first span is a chapter start. Each corpus ad is its own
chapter, titled with its sponsor.
"""

from structure_labels import TAXONOMY_VERSION
from structure_labels.episodes import LabelEpisode


def record(ep: LabelEpisode, voted: dict, receipt: dict) -> dict:
    starts = {c["start"]: c for c in voted["chapters"]}
    spans = []
    chapter = -1
    current = None  # the labeled chapter non-ad sentences belong to
    for s in ep.sentences:
        if s.ad is not None:
            ad = ep.ads[s.ad]
            if s.index == ad.first_sentence:
                chapter += 1
                spans.append({"chapter": chapter, "type": "ad", "title": ad.sponsor or "",
                              "first_word_id": s.first_word_id, "last_word_id": s.last_word_id,
                              "start": s.start, "end": s.end, "source": "corpus",
                              "chapter_start": True, "votes": 1.0})
            else:
                spans[-1].update(last_word_id=s.last_word_id, end=s.end)
            continue
        label = starts.get(s.index)
        if label is not None:
            chapter += 1
            current = {"chapter": chapter, "type": label["type"], "title": label["title"],
                       "votes": label.get("votes", 1.0)}
        if current is None:
            raise ValueError(f"{ep.episode_id}: s{s.index} precedes the first labeled chapter")
        last = spans[-1] if spans else None
        if last is not None and last["chapter"] == current["chapter"] and last["type"] != "ad":
            last.update(last_word_id=s.last_word_id, end=s.end)
        else:
            spans.append({**current, "first_word_id": s.first_word_id,
                          "last_word_id": s.last_word_id, "start": s.start, "end": s.end,
                          "source": receipt.get("source", "gemma4"),
                          "chapter_start": label is not None})
    for span in spans:
        span["start"], span["end"] = round(span["start"], 2), round(span["end"], 2)
    return {"episode_id": ep.episode_id, "role": ep.role, "taxonomy": TAXONOMY_VERSION,
            "method": voted.get("method"), "agreement": voted.get("agreement"),
            "suspected_ads": [ep.sentences[i].first_word_id for i in voted.get("suspected_ads", [])],
            "labeler": receipt, "chapters": spans}
