"""Typed, titled chapter labels for the episode-structure model.

Gemma 4 labels every non-ad sentence of the 1,000-episode corpus; corpus ads
stay locked exactly as annotated. The plan is
docs/plans/archive/EPISODE-STRUCTURE-MODEL.md.

``schema``, ``validate`` and ``serve_client`` use the standard library only:
they are copied to the TPU VM, which has no corpus and no project venv.
"""

TAXONOMY_VERSION = "v1"

# Types the labeler may assign. ``ad`` is not among them: ads come only from
# the corpus annotations and are locked in the prompt.
LABEL_TYPES = ("teaser", "intro", "content", "promo", "housekeeping", "outro")
CHAPTER_TYPES = LABEL_TYPES + ("ad",)

DEFAULT_MODEL = "google/gemma-4-31B-it"
