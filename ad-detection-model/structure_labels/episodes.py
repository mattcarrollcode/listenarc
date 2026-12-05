"""Corpus episodes as numbered sentences, with corpus ads locked.

A sentence is a transcript segment, split where an annotated ad starts or ends
inside it (189 of the 6,255 corpus ads do), so every sentence is either wholly
an ad or wholly not.
"""

from dataclasses import dataclass
from pathlib import Path

from text_ads.data import Catalog


@dataclass(frozen=True)
class Sentence:
    index: int
    start: float
    end: float
    text: str
    first_word_id: str
    last_word_id: str
    ad: int | None  # index into LabelEpisode.ads, or None


@dataclass(frozen=True)
class Ad:
    index: int
    first_word_id: str
    last_word_id: str
    sponsor: str | None
    first_sentence: int
    last_sentence: int


@dataclass(frozen=True)
class LabelEpisode:
    episode_id: str
    role: str
    show: str
    title: str
    duration: float
    sentences: tuple[Sentence, ...]
    ads: tuple[Ad, ...]


def catalog(data_root: Path) -> Catalog:
    return Catalog(Path(data_root))


def load(cat: Catalog, episode_id: str) -> LabelEpisode:
    """The episode in its frozen role. Raises for excluded episodes."""
    role = cat.roles[episode_id]
    status = cat.eligibility(episode_id)
    if not status["eligible"]:
        raise ValueError(f"{episode_id} excluded: {status['reasons']}")
    transcript, annotation = cat._payload(episode_id)
    row = cat.rows[episode_id]

    words = [(seg_index, w) for seg_index, seg in enumerate(transcript["segments"])
             for w in seg["words"]]
    position = {w["id"]: i for i, (_, w) in enumerate(words)}
    ad_of = [None] * len(words)
    spans = sorted(annotation["ads"], key=lambda a: position[a["first_word_id"]])
    for k, span in enumerate(spans):
        first, last = position[span["first_word_id"]], position[span["last_word_id"]]
        for i in range(first, last + 1):
            ad_of[i] = k

    sentences: list[Sentence] = []
    run: list[int] = []

    def flush():
        if not run:
            return
        ws = [words[i][1] for i in run]
        sentences.append(Sentence(len(sentences), ws[0]["start"], ws[-1]["end"],
                                  # Word texts carry their own spacing.
                                  " ".join(" ".join(w["text"] for w in ws).split()),
                                  ws[0]["id"], ws[-1]["id"], ad_of[run[0]]))
        run.clear()

    for i, (seg_index, _) in enumerate(words):
        if run and (words[run[-1]][0] != seg_index or ad_of[run[-1]] != ad_of[i]):
            flush()
        run.append(i)
    flush()

    first_sentence: dict[int, int] = {}
    last_sentence: dict[int, int] = {}
    for s in sentences:
        if s.ad is not None:
            first_sentence.setdefault(s.ad, s.index)
            last_sentence[s.ad] = s.index
    ads = tuple(Ad(k, span["first_word_id"], span["last_word_id"], span.get("sponsor"),
                   first_sentence[k], last_sentence[k]) for k, span in enumerate(spans))
    return LabelEpisode(episode_id, role, row.get("show") or "", row.get("title") or "",
                        float(transcript["duration_seconds"]), tuple(sentences), ads)


def meta(ep: LabelEpisode) -> dict:
    """What the TPU-side validator needs: times and ad flags, no text."""
    return {"duration": ep.duration,
            "starts": [round(s.start, 2) for s in ep.sentences],
            "ends": [round(s.end, 2) for s in ep.sentences],
            "ad": [s.ad is not None for s in ep.sentences]}
