# Codex Plan — Build and Prepare the Run 0 Podcast Ad Dataset

## Objective

Implement **only the data-acquisition and data-preparation pipeline** for Run 0.

Do not train MiniLM yet.

Do not implement Core ML.

Do not implement Swift/iOS code.

Do not implement lexical fusion or sequence decoding.

At the end of this work, the repository should contain a clean, reproducible dataset made from the 36 previously selected YouTube videos, ready for model training.

The pipeline should produce:

```text
YouTube video manifest
        ↓
SponsorBlock annotations
        ↓
timestamped transcripts
        ↓
normalized episode records
        ↓
AD / CONTENT / IGNORE timelines
        ↓
timestamped WordPiece tokens
        ↓
128-token training windows
        ↓
deduplication + sampling
        ↓
fixed Run 0 train/calibration/test/stress-test datasets
```

---

# 1. Deliverables

Codex should implement the following:

```text
config/run_0_videos.yaml

tools/data/
    preflight.py
    fetch_sponsorblock.py
    fetch_transcripts.py
    normalize_transcripts.py
    build_labels.py
    tokenize_transcripts.py
    build_windows.py
    deduplicate_sponsors.py
    sample_dataset.py
    validate_dataset.py

data/
    raw/
    normalized/
    processed/
    reports/

tests/
    data/

Makefile
requirements.txt or pyproject.toml

docs/
    run_0_dataset.md
```

The final command:

```bash
make run0-data
```

should build the entire dataset from the manifest.

---

# 2. Use This Exact Run 0 Partition

Create:

```text
config/run_0_videos.yaml
```

with four partitions.

## TRAIN — 24 videos

### Bad Friends

```yaml
- youtube_id: "xZyAgSLB9T8"
  channel: "Bad Friends"
  partition: train

- youtube_id: "IqmOu809C6w"
  channel: "Bad Friends"
  partition: train

- youtube_id: "QjYIUvBkU-o"
  channel: "Bad Friends"
  partition: train

- youtube_id: "S4syu0eXQpc"
  channel: "Bad Friends"
  partition: train
```

### Huberman Lab

```yaml
- youtube_id: "s_tkMm5U9aY"
  channel: "Huberman Lab"
  partition: train

- youtube_id: "ssP31IenzYA"
  channel: "Huberman Lab"
  partition: train

- youtube_id: "bPd9NnOzx78"
  channel: "Huberman Lab"
  partition: train

- youtube_id: "EIhilBpn8Ow"
  channel: "Huberman Lab"
  partition: train
```

### The Iced Coffee Hour

```yaml
- youtube_id: "9CdfCYUs-Ww"
  channel: "The Iced Coffee Hour"
  partition: train

- youtube_id: "jSSDteA7TOc"
  channel: "The Iced Coffee Hour"
  partition: train

- youtube_id: "Y6VobYIhemo"
  channel: "The Iced Coffee Hour"
  partition: train

- youtube_id: "ferevpvEYjs"
  channel: "The Iced Coffee Hour"
  partition: train
```

### LegalEagle

```yaml
- youtube_id: "_2rokxux5cU"
  channel: "LegalEagle"
  partition: train

- youtube_id: "VzlLbYH4_Vw"
  channel: "LegalEagle"
  partition: train

- youtube_id: "KZZVzt3mwlc"
  channel: "LegalEagle"
  partition: train

- youtube_id: "pdA_FUd7Mkc"
  channel: "LegalEagle"
  partition: train
```

### Modern MBA

```yaml
- youtube_id: "JAmLnjhHEgQ"
  channel: "Modern MBA"
  partition: train

- youtube_id: "AM1HJUC7YNg"
  channel: "Modern MBA"
  partition: train

- youtube_id: "_LFOH9PGvv0"
  channel: "Modern MBA"
  partition: train

- youtube_id: "yXlKVghVQbo"
  channel: "Modern MBA"
  partition: train
```

### Linus Tech Tips

```yaml
- youtube_id: "L0ViytO-560"
  channel: "Linus Tech Tips"
  partition: train

- youtube_id: "sd4v2N7HUyk"
  channel: "Linus Tech Tips"
  partition: train

- youtube_id: "GJdyoJcZsuo"
  channel: "Linus Tech Tips"
  partition: train

- youtube_id: "CjIwXfw8ffU"
  channel: "Linus Tech Tips"
  partition: train
```

---

# 3. Calibration Partition — 4 Waveform Videos

```yaml
- youtube_id: "90uSWCHQaso"
  channel: "Waveform"
  partition: calibration

- youtube_id: "PtCMsXYAPyc"
  channel: "Waveform"
  partition: calibration

- youtube_id: "WVsG3daysEM"
  channel: "Waveform"
  partition: calibration

- youtube_id: "63m_fsOE-eQ"
  channel: "Waveform"
  partition: calibration
```

These must never be mixed into `train`.

---

# 4. Final Test Partition — 4 Lex Fridman Videos

```yaml
- youtube_id: "iKx3gAODybU"
  channel: "Lex Fridman"
  partition: test

- youtube_id: "vif8NQcjVf0"
  channel: "Lex Fridman"
  partition: test

- youtube_id: "H9rF1CSSh-w"
  channel: "Lex Fridman"
  partition: test

- youtube_id: "1SJiTwbSI58"
  channel: "Lex Fridman"
  partition: test
```

These must stay untouched by future training and tuning.

---

# 5. Hard-Negative Partition — 4 Coffeezilla Videos

```yaml
- youtube_id: "VKfQkRbd15k"
  channel: "Coffeezilla"
  partition: hard_negative
  expected_sponsorblock: false

- youtube_id: "04FRAsU0za0"
  channel: "Coffeezilla"
  partition: hard_negative
  expected_sponsorblock: false

- youtube_id: "srr0rRgF2Fw"
  channel: "Coffeezilla"
  partition: hard_negative
  expected_sponsorblock: false

- youtube_id: "hBNWInRS6hM"
  channel: "Coffeezilla"
  partition: hard_negative
  expected_sponsorblock: false
```

If any of these have a valid SponsorBlock `sponsor` segment, reject that video from the hard-negative dataset rather than treating the sponsor as content.

---

# 6. Manifest Schema

Each manifest entry should eventually contain:

```yaml
youtube_id: "IqmOu809C6w"
channel: "Bad Friends"
title: null
partition: train
expected_sponsorblock: true
enabled: true
```

`title` can initially be null.

The preflight step should populate metadata separately rather than rewriting the source manifest.

Do not automatically change partitions.

---

# 7. Step 1 — Implement Preflight

Create:

```text
tools/data/preflight.py
```

Purpose:

Determine whether every manifest video is usable before building the dataset.

For every video check:

```text
video ID valid
timestamped transcript available
English transcript available
transcript contains usable timestamps
SponsorBlock data retrievable
SponsorBlock sponsor segments present when expected
SponsorBlock sponsor segments absent for hard negatives
timestamps are plausible
```

Output:

```text
data/reports/preflight.json
data/reports/preflight.csv
```

Each record should contain:

```json
{
  "youtube_id": "IqmOu809C6w",
  "channel": "Bad Friends",
  "partition": "train",
  "transcript_available": true,
  "transcript_language": "en",
  "transcript_segment_count": 1824,
  "transcript_last_timestamp": 4192.2,
  "sponsor_segment_count": 4,
  "sponsor_duration_seconds": 312.7,
  "accepted": true,
  "rejection_reason": null
}
```

If something fails, report it explicitly.

Do not silently skip videos.

---

# 8. Preflight Acceptance Rules

For normal training/calibration/test videos:

Accept only if:

```text
English transcript exists
AND
transcript has timestamps
AND
>= 1 SponsorBlock "sponsor" segment
AND
SponsorBlock sponsor times fall within transcript coverage
```

Reject if:

```text
no transcript
transcript is unusable
no sponsor annotations
timestamps obviously malformed
sponsor extends substantially past transcript end
```

For hard-negative videos:

Accept only if:

```text
English transcript exists
AND
SponsorBlock contains zero valid sponsor intervals
```

If SponsorBlock contains a sponsor interval:

```text
accepted = false
rejection_reason = "unexpected_sponsor_segment"
```

Do not treat the interval as content.

---

# 9. Step 2 — Fetch SponsorBlock Data

Create:

```text
tools/data/fetch_sponsorblock.py
```

For this small Run 0 dataset, querying SponsorBlock per video is acceptable.

Cache all responses locally.

Store:

```text
data/raw/sponsorblock/<youtube_id>.json
```

Do not refetch an existing response unless:

```bash
--force
```

is supplied.

Normalize only intervals where:

```text
category == "sponsor"
actionType == "skip"
```

Ignore other categories for V1:

```text
selfpromo
interaction
intro
outro
preview
music_offtopic
filler
```

Store normalized sponsor intervals separately:

```text
data/normalized/sponsorblock/<youtube_id>.json
```

Format:

```json
{
  "youtube_id": "abc123",
  "sponsor_ranges": [
    {
      "start": 754.3,
      "end": 837.8
    }
  ]
}
```

Sort by start time.

---

# 10. Sponsor Interval Cleanup

Normalize SponsorBlock intervals.

Implement:

```text
remove invalid intervals
sort intervals
merge overlapping intervals
merge intervals separated by <= 1 second
```

Reject:

```text
start < 0
end <= start
NaN
infinite values
```

Do not arbitrarily discard short sponsor ranges unless clearly malformed.

Log every normalization action.

---

# 11. Step 3 — Fetch Timestamped Transcripts

Create:

```text
tools/data/fetch_transcripts.py
```

Use a timestamp-capable transcript retrieval library.

Prefer:

```text
English manually-created captions
```

when available.

Otherwise allow:

```text
English auto-generated captions
```

Record which source was used.

Cache raw responses:

```text
data/raw/transcripts/<youtube_id>.json
```

Each raw transcript entry should preserve:

```text
text
start
duration
```

Do not download video or audio.

---

# 12. Transcript Retrieval Must Be Reproducible

For every transcript store metadata:

```json
{
  "youtube_id": "...",
  "language": "en",
  "language_code": "en",
  "generated": true,
  "retrieved_at": "...",
  "segments": [...]
}
```

Do not merge text during the raw-data phase.

Keep the original retrieval result.

---

# 13. Step 4 — Normalize Transcripts

Create:

```text
tools/data/normalize_transcripts.py
```

Output:

```text
data/normalized/transcripts/<youtube_id>.json
```

Normalized segment schema:

```json
{
  "start": 123.42,
  "end": 127.81,
  "text": "before we continue today's episode is sponsored by..."
}
```

Compute:

```text
end = start + duration
```

Do light normalization only.

Allowed:

```text
trim whitespace
collapse repeated whitespace
normalize Unicode quotation marks
remove zero-width characters
```

Do not:

```text
rewrite grammar
spell-correct
remove filler words
remove repetitions
replace company names
lowercase everything permanently
```

We want transcription that resembles what the eventual model will see.

---

# 14. Preserve Original Text

Store both:

```json
{
  "text": "...original normalized transcript text...",
  "model_text": "...optional normalized-for-tokenization form..."
}
```

Initially these may be identical.

Do not destroy original casing or punctuation.

---

# 15. Step 5 — Build Episode Records

Create a combined episode representation:

```text
data/normalized/episodes/<youtube_id>.json
```

Schema:

```json
{
  "youtube_id": "IqmOu809C6w",
  "channel": "Bad Friends",
  "partition": "train",
  "transcript_source": "youtube_auto",
  "transcript": [
    {
      "start": 0.1,
      "end": 4.2,
      "text": "..."
    }
  ],
  "sponsor_ranges": [
    {
      "start": 1023.4,
      "end": 1112.9
    }
  ]
}
```

This becomes the canonical source for all later processing.

---

# 16. Step 6 — Generate AD / CONTENT / IGNORE Timeline

Create:

```text
tools/data/build_labels.py
```

Use:

```text
boundary_ignore_seconds = 10
```

as a configurable default.

For every sponsor interval:

```text
[start, end]
```

create:

```text
[start - 10, start) = IGNORE
[start, end]         = AD
(end, end + 10]      = IGNORE
```

All remaining transcript-covered time:

```text
CONTENT
```

Clamp boundaries to:

```text
0
transcript end
```

---

# 17. Merge Label Regions Safely

If two sponsors are close together, IGNORE regions can overlap.

Example:

```text
Sponsor A ends   100 sec
Sponsor B starts 106 sec
```

Do not create:

```text
AD → IGNORE → AD
```

with only a few seconds of uncertain content unless the source actually supports it.

Represent labels internally as intervals and resolve priority:

```text
AD > IGNORE > CONTENT
```

But an `IGNORE` range may never overwrite a known `AD` range.

Final episode timeline should contain non-overlapping intervals.

---

# 18. Save Timeline

Store:

```text
data/processed/timelines/<youtube_id>.json
```

Example:

```json
{
  "youtube_id": "abc123",
  "intervals": [
    {
      "start": 0,
      "end": 744.3,
      "label": "CONTENT"
    },
    {
      "start": 744.3,
      "end": 754.3,
      "label": "IGNORE"
    },
    {
      "start": 754.3,
      "end": 837.8,
      "label": "AD"
    }
  ]
}
```

---

# 19. Timeline Validation

Implement automatic assertions:

```text
intervals sorted
no overlap
no negative times
end > start
full transcript time covered
AD intervals match SponsorBlock source
IGNORE never overwrites AD
```

Fail the pipeline if these invariants are violated.

---

# 20. Step 7 — Load the MiniLM Tokenizer

Even though model training is out of scope, data preparation must use the exact tokenizer intended for training:

```text
sentence-transformers/all-MiniLM-L6-v2
```

Create:

```text
tools/data/tokenize_transcripts.py
```

Use the Hugging Face tokenizer.

Do not train a tokenizer.

Do not modify its vocabulary.

---

# 21. Timestamped Token Representation

For each transcript segment:

1. Tokenize its text without adding `[CLS]` or `[SEP]`.
2. Produce WordPiece token IDs.
3. Associate tokens with the transcript segment's timestamps.

Because YouTube transcripts may only have segment-level timing, do not pretend to have exact word timestamps.

For Run 0, interpolate approximate token times across each transcript segment.

Example:

```text
segment:
100.0 → 105.0
10 WordPiece tokens
```

Assign token centers approximately across that five-second range.

Store explicit metadata indicating that times are interpolated.

---

# 22. Timestamp Interpolation

For a transcript segment:

```text
start = S
end = E
N tokens
```

Assign each token:

```text
token_start = S + ((i / N) * (E - S))
token_end   = S + (((i + 1) / N) * (E - S))
```

for:

```text
i = 0 .. N-1
```

This is approximate but sufficient for Run 0 window labeling.

Do not claim these are real word timestamps.

---

# 23. Timestamped Token Schema

Store:

```text
data/processed/tokens/<youtube_id>.json
```

Example:

```json
{
  "youtube_id": "abc123",
  "tokens": [
    {
      "index": 0,
      "token_id": 2023,
      "token": "this",
      "start": 12.41,
      "end": 12.69
    }
  ]
}
```

This representation is intentionally verbose for Run 0 debugging.

Optimization can come later.

---

# 24. Step 8 — Build 128-Token Windows

Create:

```text
tools/data/build_windows.py
```

Use:

```text
model input size = 128
target tokens = 32
left context = 46
right context = 46
special tokens = 4
```

Layout:

```text
[CLS]

46 left-context tokens

[unused1]

32 TARGET tokens

[unused2]

46 right-context tokens

[SEP]
```

Verify the math:

```text
1 + 46 + 1 + 32 + 1 + 46 + 1 = 128
```

---

# 25. Verify Marker Tokens

At startup confirm:

```text
[unused1]
[unused2]
```

both exist in the tokenizer vocabulary and map to distinct, valid token IDs.

Fail loudly otherwise.

Do not substitute `[UNK]`.

---

# 26. Training Window Stride

For the initial raw window generation use:

```text
target_length = 32 tokens
stride = 16 tokens
```

Slide the 32-token target across the episode.

For targets near the start/end, pad context appropriately using tokenizer padding.

Do not change target size near boundaries.

---

# 27. Assign Window Time Range

The window's label is based only on the **32 target tokens**.

Calculate:

```text
target_start_time
target_end_time
```

from their timestamped token spans.

Do not classify based on the full 128-token context.

---

# 28. Window Labeling Rules

For every 32-token target compute temporal overlap with:

```text
AD
CONTENT
IGNORE
```

Calculate:

```text
ad_overlap_seconds
content_overlap_seconds
ignore_overlap_seconds
target_duration_seconds
```

Label:

### AD

```text
ad_overlap / target_duration >= 0.80
```

### CONTENT

```text
ad_overlap == 0
AND
ignore_overlap == 0
```

### DISCARD

Anything else.

Do not create an `IGNORE` training class.

---

# 29. Save Raw Windows

Before balancing or deduplication, store every usable window:

```text
data/processed/windows/raw/<partition>.jsonl
```

Each row:

```json
{
  "youtube_id": "abc123",
  "channel": "Bad Friends",
  "partition": "train",

  "target_start": 754.8,
  "target_end": 766.2,

  "label": "AD",

  "input_ids": [101, ...],

  "attention_mask": [1, ...],

  "target_text": "...",

  "context_text": "...",

  "ad_overlap_ratio": 0.97
}
```

Retain human-readable text for debugging.

---

# 30. Hard-Negative Videos

For `hard_negative` videos:

Every valid target should be labeled:

```text
CONTENT
```

provided preflight confirmed:

```text
SponsorBlock sponsor count == 0
```

Do not mix hard-negative examples into MiniLM training for Run 0.

Store them separately:

```text
data/processed/windows/hard_negative.jsonl
```

Their purpose is later stress testing.

---

# 31. Step 9 — Deduplicate Sponsor Reads

Create:

```text
tools/data/deduplicate_sponsors.py
```

This operates primarily on TRAIN sponsor segments.

For each SponsorBlock sponsor interval:

1. Extract overlapping transcript text.
2. Normalize it.
3. Calculate text similarity to other sponsor intervals.

Normalization:

```text
lowercase
strip punctuation
collapse whitespace
normalize URLs
normalize standalone numbers
```

Do not modify the actual training text.

Normalization exists only for similarity calculations.

---

# 32. Sponsor Similarity

Use 5-word shingles.

For each pair of sponsor reads within the same channel:

```text
similarity =
intersection(shingles) /
union(shingles)
```

If:

```text
similarity >= 0.80
```

mark them as near-duplicates.

Do not delete anything yet.

Create a duplicate report first.

---

# 33. Duplicate Report

Output:

```text
data/reports/sponsor_duplicates.csv
```

Columns:

```text
channel
video_a
video_b
segment_a_start
segment_b_start
jaccard_similarity
decision
```

Decision:

```text
KEEP
DROP_DUPLICATE
```

Default behavior:

Within a cluster of highly similar sponsor reads, retain at most:

```text
3 distinct source segments
```

Prefer segments from different videos/dates.

---

# 34. Window Deduplication

When a sponsor segment is removed as a duplicate:

Remove `AD` windows whose target is primarily contained inside that duplicate sponsor interval.

Do not remove surrounding legitimate CONTENT windows.

This distinction matters.

---

# 35. Do Not Deduplicate Legitimate Content Aggressively

For Run 0, avoid semantic deduplication of general content.

Only remove exact or trivially identical target strings where clearly caused by transcript duplication.

The main leakage concern is repeated sponsor scripts.

---

# 36. Step 10 — Identify Hard-Negative CONTENT

Inside TRAIN videos, mark legitimate content windows containing commercial-looking language.

Create features only for dataset sampling.

Terms include:

```text
price
cost
buy
bought
product
company
brand
subscribe
discount
deal
free
trial
app
service
website
dot com
percent
dollars
recommend
```

Also detect:

```text
currency
percentages
URLs
numbers adjacent to commercial terms
```

Set:

```json
{
  "hard_negative": true
}
```

when appropriate.

This is not a model label.

It is sampling metadata.

---

# 37. Step 11 — Build the Final Training Sample

Create:

```text
tools/data/sample_dataset.py
```

Only sample from:

```text
partition == train
```

Aim initially for:

```text
~40% AD
~60% CONTENT
```

Because Run 0 is small, keep all deduplicated AD windows unless the count is excessive.

For CONTENT:

Prefer a mixture such as:

```text
~40% hard-negative content
~60% random ordinary content
```

Do not sample adjacent CONTENT windows too densely.

---

# 38. Reduce Correlated CONTENT Windows

Because stride is only 16 tokens, adjacent content windows are highly similar.

When sampling ordinary CONTENT windows, enforce a minimum target separation such as:

```text
>= 64 tokens
```

within an episode unless the example is explicitly selected as a hard negative.

This prevents the training set from containing dozens of almost-identical neighboring negatives.

---

# 39. Preserve Dataset Partitions

Generate final files:

```text
data/final/run0/
    train.jsonl
    calibration.jsonl
    test.jsonl
    hard_negative.jsonl
```

Rules:

### `train.jsonl`

Only:

```text
partition=train
```

### `calibration.jsonl`

Only:

```text
Waveform
```

Do not balance this aggressively.

Prefer preserving its natural distribution for later calibration.

### `test.jsonl`

Only:

```text
Lex Fridman
```

Do not rebalance.

Preserve the natural episode distribution.

### `hard_negative.jsonl`

Only:

```text
Coffeezilla
CONTENT
```

Preserve all reasonable windows or use a deterministic sparse stride.

---

# 40. Preserve Episode-Level Evaluation Data

In addition to flattened windows, create episode-oriented files:

```text
data/final/run0/episodes/
```

For each episode preserve:

```text
full normalized transcript
SponsorBlock ranges
AD/CONTENT/IGNORE timeline
all raw prediction windows
partition
channel
```

Later evaluation must be able to reconstruct complete ad ranges, not just calculate window accuracy.

---

# 41. Generate Dataset Metadata

Create:

```text
data/final/run0/metadata.json
```

Include:

```json
{
  "dataset_version": "run0-v1",
  "base_tokenizer": "sentence-transformers/all-MiniLM-L6-v2",
  "window_tokens": 128,
  "target_tokens": 32,
  "window_stride": 16,
  "ignore_boundary_seconds": 10,
  "ad_overlap_threshold": 0.8,
  "random_seed": 42
}
```

Also record:

```text
git commit
generation timestamp
Python version
dependency versions
```

---

# 42. Generate a Dataset Report

Create:

```text
data/reports/run0_dataset_report.md
```

Automatically populate:

## Video counts

```text
requested
accepted
rejected
```

per partition.

## Transcript statistics

```text
total transcript hours
median episode duration
caption source counts
```

## Sponsor statistics

```text
number of sponsor intervals
total sponsor minutes
median sponsor length
sponsor intervals/channel
```

## Window counts

```text
raw AD
raw CONTENT
discarded boundary windows
deduplicated AD
final sampled AD
final sampled CONTENT
```

## Per-channel counts

Example:

```text
Bad Friends
    4 episodes
    17 sponsor segments
    842 AD windows
    6,132 CONTENT windows
```

## Partition counts

```text
TRAIN
CALIBRATION
TEST
HARD NEGATIVE
```

---

# 43. Include Leakage Checks

`validate_dataset.py` must assert:

```text
no YouTube ID appears in multiple partitions
no train channel is Waveform
no train channel is Lex Fridman
no Coffeezilla video appears outside hard_negative
no duplicate row IDs
```

Also calculate near-duplicate sponsor similarity across:

```text
TRAIN ↔ TEST
TRAIN ↔ CALIBRATION
```

Do not automatically remove cross-partition matches.

Report them prominently because they could produce evaluation leakage.

---

# 44. Dataset Row IDs

Every window should have a deterministic ID.

Example:

```text
<youtube_id>:<target_start_token>:<target_end_token>
```

or a stable hash over:

```text
youtube_id
target token indices
dataset generation version
```

Running the pipeline twice with the same inputs should create identical IDs.

---

# 45. Determinism

Use:

```text
random_seed = 42
```

for all sampling.

Sort inputs before random operations.

The same cached source data + same source code should produce byte-for-byte equivalent dataset rows where practical.

At minimum it must produce the same selected examples and IDs.

---

# 46. Cache Strategy

Never unnecessarily refetch remote source data.

Directory:

```text
data/raw/
```

is an immutable cache by default.

Scripts should behave:

```text
if raw file exists:
    use cache
else:
    fetch
```

Allow:

```bash
--force
```

to refresh intentionally.

Processed data may be recreated freely.

---

# 47. Failure Behavior

Do not hide failures.

For example:

```text
Transcript unavailable for abc123
```

should:

1. appear in logs,
2. appear in `preflight.csv`,
3. mark video rejected,
4. continue processing other videos.

At the end:

```text
if accepted TRAIN videos < 20:
    fail Run 0 build
```

Also fail if:

```text
calibration accepted < 3
test accepted < 3
```

Hard-negative failures may warn rather than abort as long as at least two survive.

---

# 48. Replacement Workflow

Do not automatically choose replacement videos from the internet.

Instead generate:

```text
data/reports/replacements_needed.md
```

Example:

```text
Bad Friends
Rejected:
- QjYIUvBkU-o
Reason:
- transcript unavailable

Need:
- 1 replacement from Bad Friends
```

That allows us to deliberately choose replacement episodes without silently changing the experiment.

---

# 49. Unit Tests

Add tests for:

### SponsorBlock normalization

```text
overlapping intervals merge
invalid intervals rejected
sorting correct
```

### Label generation

```text
AD interval
10-second IGNORE buffers
adjacent sponsors
episode start/end clipping
```

### Token timestamp interpolation

```text
1 token
multiple tokens
zero/short segment durations
```

### Window construction

Verify:

```text
exactly 128 tokens
exactly 32 target tokens
marker positions correct
context padding correct
```

### Label assignment

Test:

```text
100% AD
80% AD
79% AD
CONTENT
IGNORE overlap
```

### Deduplication

Test:

```text
identical sponsor reads
slightly changed sponsor reads
unrelated reads
```

### Partition integrity

Ensure there is no leakage.

---

# 50. Integration Test

Create one tiny mocked episode fixture:

```text
CONTENT
AD
CONTENT
```

with a fake transcript and fake SponsorBlock interval.

Run:

```text
normalize
label
tokenize
window
sample
```

and verify expected outputs.

This test must not require network access.

---

# 51. Suggested Python Dependencies

Keep the pipeline minimal.

Likely dependencies:

```text
youtube-transcript-api
requests or httpx
transformers
tokenizers
PyYAML
pandas
tqdm
pytest
```

Use whichever HTTP client is already standard in the repository.

Do not introduce PyTorch yet unless required merely to load the tokenizer.

The dataset stage should not require GPU support.

---

# 52. Makefile Commands

Implement:

```bash
make run0-preflight
```

Runs:

```text
manifest validation
SponsorBlock checks
transcript checks
```

Then:

```bash
make run0-fetch
```

Runs:

```text
fetch SponsorBlock
fetch transcripts
```

Then:

```bash
make run0-process
```

Runs:

```text
normalize transcripts
normalize sponsor intervals
build timelines
tokenize
build windows
deduplicate
sample
validate
```

Then:

```bash
make run0-report
```

Produces all reports.

Finally:

```bash
make run0-data
```

runs all four stages in the correct order.

---

# 53. CLI Behavior

Every script should support:

```bash
--manifest config/run_0_videos.yaml
```

where appropriate.

Also support:

```bash
--video-id
```

for debugging a single episode.

Example:

```bash
python tools/data/build_windows.py \
  --video-id IqmOu809C6w
```

This will make debugging much easier than rerunning all 36 videos.

---

# 54. Logging

Use structured, readable logs.

For example:

```text
[fetch-transcript] IqmOu809C6w OK segments=1841 source=auto-en

[sponsorblock] IqmOu809C6w OK sponsor_ranges=4 duration=287.4s

[windows] IqmOu809C6w AD=412 CONTENT=5337 DISCARD=86

[dedup] Bad Friends sponsor cluster=7 kept=3 dropped=4
```

Do not dump full transcript content into normal logs.

---

# 55. Do Not Build Training Code Yet

Explicitly do not implement:

```text
train_minilm.py
optimizer configuration
loss functions
Core ML conversion
Swift integration
lexical classifier
fusion model
Viterbi
audio processing
```

The output of this task is the dataset.

---

# 56. Final Dataset Contract

When Codex is done, another process should be able to open:

```text
data/final/run0/train.jsonl
```

and see records shaped roughly like:

```json
{
  "id": "IqmOu809C6w:3520:3552",

  "youtube_id": "IqmOu809C6w",
  "channel": "Bad Friends",

  "partition": "train",

  "label": 1,

  "input_ids": [
    101,
    2023,
    2003
  ],

  "attention_mask": [
    1,
    1,
    1
  ],

  "target_start_token": 3520,
  "target_end_token": 3552,

  "target_start_seconds": 1021.33,
  "target_end_seconds": 1037.48,

  "target_text": "before we continue...",
  "context_text": "...",

  "hard_negative": false,
  "source_label": "sponsorblock",
  "ad_overlap_ratio": 0.97
}
```

The training process should not need to know anything about YouTube or SponsorBlock.

It should simply consume these rows.

---

# 57. Completion Criteria

Consider this implementation complete only when:

- [ ] All 36 manifest entries have been preflighted.
- [ ] Raw SponsorBlock responses are cached.
- [ ] Raw transcripts are cached.
- [ ] Accepted transcripts are normalized.
- [ ] Sponsor intervals are normalized.
- [ ] AD / CONTENT / IGNORE timelines are generated.
- [ ] MiniLM WordPiece tokenization is applied.
- [ ] Approximate token timestamps are generated.
- [ ] 128-token contextual windows are created.
- [ ] Window labels are generated using the 80% AD threshold.
- [ ] Boundary-overlapping examples are discarded.
- [ ] Repeated sponsor reads are deduplicated.
- [ ] Hard-negative CONTENT examples are identified.
- [ ] Train examples are deterministically sampled.
- [ ] Calibration/test distributions remain untouched.
- [ ] Coffeezilla hard-negative data is isolated.
- [ ] Cross-partition leakage checks pass.
- [ ] Dataset report is generated.
- [ ] Unit tests pass.
- [ ] `make run0-data` successfully reproduces the finished dataset from cached raw inputs.

---

# 58. What to Report Back After Codex Runs It

At completion, report only the actual observed dataset statistics, especially:

```text
How many of the 36 videos survived preflight?

TRAIN:
accepted videos
total hours
sponsor segments
AD minutes
raw AD windows
final AD windows
final CONTENT windows

CALIBRATION:
accepted videos
AD windows
CONTENT windows

TEST:
accepted videos
AD windows
CONTENT windows

HARD NEGATIVE:
accepted videos
CONTENT windows

How many sponsor segments were removed as near-duplicates?

Were any likely duplicate sponsor scripts found across TRAIN and TEST?

Which videos need replacements?
```

Do not proceed automatically into training.

The next decision should be based on the quality and size of the dataset that actually comes out of this pipeline.