# V3 corpus report

- Dataset version: `v3-corpus-1`
- Requested: **198**
- Accepted: **141**
- Rejected: **57**
- Accepted by partition: `{"calibration": 12, "hard_negative": 12, "test": 41, "train": 76}`
- Frozen test: **45 episodes / 89 blocks** after adding the four audio-verified podcast episodes

## Rejections

- `fetch_failed`: 1
- `missing_sponsor_segment`: 56

## Composition and provenance

- Channels: 21
- Sponsor intervals: 217
- Sponsor-labelled seconds: 21,175.4
- Caption sources: `{"youtube_auto": 89, "youtube_manual": 52}`
- Label origin: SponsorBlock `sponsor` intervals with `actionType=skip`; hard negatives have zero intervals.
- Acquisition downloaded metadata, transcripts, and SponsorBlock responses only; no audio or video.

Accepted channel counts: Coffeezilla 12; Veritasium 12; Wendover Productions
12; Practical Engineering 11; Trash Taste 11; FearAnd 10; Johnny Harris 10;
The Basement Yard 10; Philip DeFranco 8; Gamers Nexus 5; The Yard 5; Bad
Friends 4; Good Mythical Morning 4; Huberman Lab 4; LegalEagle 4; Lex Fridman
4; Linus Tech Tips 4; Modern MBA 4; The Iced Coffee Hour 4; Colin and Samir
2; H3 Podcast 1.

## Frozen-split collision audit

- Waveform candidates accepted: 0
- Candidate-to-dev/test checks recorded: 3,102
- Accepted name collisions: 0
- Accepted sponsor-read similarities at or above 0.80: 0
- A test name/read collision is fatal during preflight. Missing labels,
  transcripts, or stale collision input do not count as a clean check.

## Acquisition diagnoses

Every candidate records its diagnosis before acquisition. The expansion phases
were:

- Curated seed: read-style diversity, long host reads, programmatic spots, and
  commercial-sounding hard negatives.
- Floor expansion: narrative, technical, science, and creator-business reads.
- Replacement tranche: 89 accepted videos was below the 100-video floor.
- Calibration: unseen entertainment and fast programmatic-news house styles.
- Hard-negative expansion: commercial claims inside investigative content.
- Held-out expansion: independent podcast labels.
- Power tranche: the first frozen expansion produced only 35 held-out blocks;
  25 accepted podcast episodes were added to test only to reach the registered
  75-block target. The final frozen count is 89.

The exact diagnosis string for every accepted row is retained in
`data/manifests/v3-accepted.json`; rejected candidates remain in
`data/manifests/v3-candidates.yaml` and the immutable preflight cache.

## Sponsor-read deduplication

- Compared same-channel train pairs: 779
- Kept reads: 125
- Dropped duplicate reads: 0
- Method: normalized-token Jaccard similarity, threshold 0.80, retaining at
  most three examples per connected duplicate cluster.

## Reproducibility

Raw response bytes are locally cached immutably and pinned by SHA-256 in the
accepted/preflight manifests. Rebuilds do not fetch behind the operator's back;
`--force` writes a new response beside the old one. The checked-in accepted
manifest hash is `0122ebb0e2c1613fe12be5d9594c1dcf5e1201b041466701d86acd9caa97819c`.
The final split is frozen separately at
`31a7dba01b613a2209bd296531aac92b07bc79d3018a9f3190e8ff79c759b8f7`.
