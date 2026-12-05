"""Labeling prompts.

The instructions come first and are identical for every episode of a variant,
so the server's prefix cache reuses them; the episode follows.
"""

from __future__ import annotations

import json
from typing import TYPE_CHECKING

from structure_labels.validate import TITLE_MAX

if TYPE_CHECKING:  # the TPU VM imports this module without the corpus code
    from structure_labels.episodes import LabelEpisode

VARIANTS = ("terse", "examples", "topics")

DEFINITIONS = """\
Chapter types:
- teaser: a cold open or preview clip played before the show's intro.
- intro: theme music, welcome, hosts and guests introduced, what this episode is about.
- content: the substance of the episode. One chapter per topic a listener would want to jump to.
- promo: promotion of the show itself or of another show or product that is not marked as a locked ad.
- housekeeping: announcements, requests for support (Patreon, ratings, reviews, newsletters), corrections, tour dates.
- outro: sign-off, credits, preview of the next episode, theme music out."""

RULES = f"""\
Rules:
- Lines marked [AD: ...] are paid ads that are already labeled. Never start a chapter on an [AD] line and do not label them; a chapter may continue across an ad break.
- The first chapter starts at the first sentence that is not an [AD] line. Every other sentence belongs to the chapter that started most recently.
- Give each chapter the number of the sentence where it starts, its type and a title.
- Titles: content chapters always get one, 2 to 6 words, in sentence case, naming the topic (for example "Why rents keep rising"), not a quote and not a summary sentence. Other types may have a short title (for example the promoted show's name) or an empty string. At most {TITLE_MAX} characters.
- A content chapter lasts at least 45 seconds; other types at least 5 seconds.
- List in suspected_ads the numbers of any sentences that are not [AD] lines but sound like paid ads. Leave it empty if there are none.
- Answer with JSON only: {{"chapters": [{{"start": <sentence number>, "type": "<type>", "title": "<title>"}}], "suspected_ads": [<sentence numbers>]}}"""

TOPICS = """\
Deciding where content chapters start:
- A new content chapter starts where the conversation moves to a different subject that a listener might want to skip to or come back to.
- Do not split on small tangents, jokes or a change of speaker within the same subject.
- Most content chapters run 3 to 15 minutes; a one-hour conversation usually has 5 to 10.
- Start the chapter at the sentence that introduces the new subject, not at the first sentence that discusses it in detail."""

EXAMPLES = """\
Example (shortened):
s0 [00:00] Previously on the show we heard from the mayor.
s1 [00:09] Welcome to City Desk, I'm your host, and today we're talking about housing and the transit vote.
s2 [00:15] [AD: Acme Mattress] This episode is brought to you by Acme Mattress.
s3 [00:42] So let's start with rents. They went up again this month.
s4 [06:10] Before we go on, if you like the show, please leave us a review.
s5 [06:25] Okay, the transit vote. The council meets on Tuesday.
s6 [14:02] That's it for today. City Desk is produced by our small team. See you next week.
Answer:
{"chapters": [{"start": 0, "type": "teaser", "title": ""}, {"start": 1, "type": "intro", "title": ""}, {"start": 3, "type": "content", "title": "Why rents keep rising"}, {"start": 4, "type": "housekeeping", "title": ""}, {"start": 5, "type": "content", "title": "The transit vote"}, {"start": 6, "type": "outro", "title": ""}], "suspected_ads": []}"""

HEADER = """\
You are labeling the structure of a podcast episode so a player can show chapters.
Split every sentence of the transcript that is not a locked ad into chapters, give each chapter a type and a title, and answer with JSON."""


def instructions(variant: str) -> str:
    if variant not in VARIANTS:
        raise ValueError(f"unknown prompt variant {variant!r}")
    parts = [HEADER, DEFINITIONS, RULES]
    if variant == "topics":
        parts.append(TOPICS)
    if variant in ("examples", "topics"):
        parts.append(EXAMPLES)
    return "\n\n".join(parts)


def clock(seconds: float) -> str:
    s = int(seconds)
    h, m, s = s // 3600, s % 3600 // 60, s % 60
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m:02d}:{s:02d}"


def transcript(ep: LabelEpisode) -> str:
    lines = []
    for s in ep.sentences:
        tag = ""
        if s.ad is not None:
            sponsor = ep.ads[s.ad].sponsor or "sponsor"
            tag = f"[AD: {sponsor}] "
        lines.append(f"s{s.index} [{clock(s.start)}] {tag}{s.text}")
    return "\n".join(lines)


def render(ep: LabelEpisode, variant: str) -> str:
    head = f"Show: {ep.show}\nEpisode: {ep.title}\nLength: {clock(ep.duration)}"
    return f"{instructions(variant)}\n\n{head}\n\nTranscript:\n{transcript(ep)}"


def retry(prompt: str, previous: str, errors: list[str]) -> str:
    listed = "\n".join(f"- {e}" for e in errors[:20])
    return (f"{prompt}\n\nYour previous answer was:\n{previous.strip()}\n\n"
            f"It broke these rules:\n{listed}\n\nAnswer again with corrected JSON only.")


def example_answer() -> dict:
    return json.loads(EXAMPLES.split("Answer:\n", 1)[1])
