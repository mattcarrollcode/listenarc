# Lexical detector v3

This document describes the canonical model-free detector in
[`scripts/lexical_detector.py`](scripts/lexical_detector.py). It is the
reference implementation for the current lexical-v3 experiments. It consumes
ordered transcript segments and emits auditable ad candidates; it does not
load a learned model, publisher chapters, or SponsorBlock at detection time.

The metric snapshots named below live in `/private/tmp` and are deliberately
not benchmark source files. They are useful provenance for the candidate run,
but they are not a checked-in release result. Re-run the evaluator after
changing the detector and record the resulting artifact alongside the change.

## Design

### Normalize first

`normalize()` lowercases speech-recognition text, canonicalizes curly quotes
and backticks, expands `&`, and handles common ASR spellings such as
`forward slash`, `dotcom`, and `dcom`. Whitespace is collapsed before any
pattern is evaluated. This is intentionally small normalization: the detector
does not attempt entity recognition or fuzzy brand-name matching.

### Typed evidence

The parser keeps evidence classes separate so a phrase can be audited without
pretending that every URL is an ad.

- **Explicit openers** are sponsor speech acts such as “this message comes
  from”, “this episode is sponsored by”, “today's sponsors”, “a quick word
  from our sponsors”, and “this episode is presented by”. They are the
  strongest seed evidence.
- **Weak openers** include generic “sponsored by”, “brought to you by”, “paid
  by”, and `<brand> presents`. They need nearby commercial evidence. Reporting,
  hypothetical, and ordinary conversational uses are handled by vetoes and
  exclusions.
- **Offer CTAs** include promo codes, percentage discounts, free trials or
  shipping, registration/sign-up language, terms and restrictions, QR-code
  instructions, and similar purchase language.
- **Action CTAs** require an action verb plus a strict domain/TLD boundary
  (`visit example.com`, `go to example.org`, or an equivalent spoken domain),
  or an explicit “click the link below” instruction.
- **Commercial copy** covers phrase-level product claims that can corroborate
  an inserted read. A single brand name, “app”, “bank”, “business”, or bare
  URL is not commercial evidence.
- **URLs** are retained in the output for auditability and can extend an
  already-armed candidate, but a bare URL can neither seed nor qualify a
  candidate. Repeated bare URLs therefore do not create independent evidence
  or a candidate boundary.
- **Optional metadata** can provide `sponsorTerms`; metadata is never required
  for the parser to operate.

Each segment gets a score and evidence trace (`openers`, `ctas`,
`actionCtas`, `urls`, `commercial`, and `metadata`). The score is diagnostic;
candidate acceptance is based on typed evidence and the safety rules below.

### Candidate assembly

1. Explicit opener lines seed candidates directly. Weak opener lines and
   openerless offer/commercial clusters seed only when an independent hard
   signal is nearby. URLs are not seed or qualification evidence; once another
   signal has armed a candidate, they can extend its evidence window. The first
   and last episode windows also get conservative edge seeds for clipped
   pre-roll and post-roll spots.
2. A seed grows in both directions to nearby hard evidence, bounded by the
   configured line lookahead. Bare URL/action boundary hints can extend only
   from an anchored line, within 45 seconds, and cannot chain through one
   another. This preserves a host read without following later editorial URLs.
3. Candidate spans whose line indexes are at most the merge gap apart are
   merged. Distinct offer, action, and commercial phrases are deduplicated when
   deciding whether a cluster is strong; repeated copies of one phrase do not
   create independent evidence. Common conversational phrases such as “home
   internet” are weak corroboration rather than standalone qualification.
4. A surviving candidate must be at least the minimum duration. There is no
   sub-second edge exception, and an interval is never accepted merely because
   one transcript row is long.
5. The output preserves line bounds and rounded times plus up to 24 matched
   phrases. `category` is `lexical` and `confidence` is the legacy lexical
   value used by the benchmark fixtures; these fields are not calibrated model
   probabilities.

The current source defaults are:

| Constant | Current value | Purpose |
|---|---:|---|
| `LOOKAHEAD` | 16 lines | Maximum search distance while growing a seed |
| `MERGE_GAP` | 3 line indexes | Join adjacent candidate spans |
| `MIN_SEC` | 8.0 seconds | Absolute minimum emitted duration |
| early edge window | 60 seconds | Look for pre-roll evidence |
| pre-roll boundary | 10 seconds | Allow a genuine early candidate to begin at line 0 |
| late edge window | 120 seconds | Look for post-roll evidence |
| nearby corroboration radius | 60 seconds (90 seconds for the tail) | Require independent nearby evidence |

The edge logic is a position heuristic, not a duration waiver. The explicit
numeric values above are source defaults for this Python detector; they should
be changed only with a fresh evaluator run and a recorded comparison.

### Safety rules

Safety checks run before a line can contribute evidence:

- Counterfactual and conditional sponsorship (“would be sponsored by”, “if …
  sponsored by”) and explicit non-sponsorship are vetoed. This means those
  matches do not count as lexical openers even when the words themselves look
  like an opener.
- “Sponsored tweet/post/content”, team sponsorship, and ordinary “paid by
  consumers/customers/taxpayers” contexts are vetoed.
- Creator self-promotion (Patreon, fan clubs, channel members, creator merch,
  tours, tickets, and support/fund language) suppresses the ordinary
  commercial evidence. It is not a paid third-party spot.
- Spoken-domain normalization is deliberately strict. For example, “go to
  jail” must not become the synthetic domain `j.ai`.
- An explicit opener may span two adjacent caption rows; the joined phrase is
  attributed to the candidate without widening the candidate beyond its
  evidence rows.

These are precision safeguards, not post-hoc labels. The detector's emitted
`evidence` list is the first place to look when auditing a false alarm.

## Evaluation semantics

[`scripts/evaluate_lexical_v3.py`](scripts/evaluate_lexical_v3.py) resolves
transcripts and labels from the read-only `ad-detection-model` corpus, with
the local benchmark transcript fallback. It reports interval seconds, not
transcript-row counts:

- `precisionSec = true-positive seconds / predicted seconds`;
- `recallSec = true-positive seconds / labelled ad seconds`;
- `contentPreservationRate = 1 - false-positive seconds / non-ad seconds`;
- a predicted block is a false-alarm block when less than 50% of that block
  overlaps labelled ad time;
- a gold block is counted as detected when at least 50% of that gold block is
  covered.

Intervals are unioned before these calculations, so overlapping predictions do
not inflate the denominator. A `n/a` precision or recall means there was no
predicted or labelled ad duration for that partition; it is not zero quality.

## v2 baseline versus final lexical-v3

The first artifact is the v2 baseline snapshot
(`/private/tmp/lexical-v2-v3-v4.json`); the second is the checked-in
[`data/analysis/lexical_v3_corpora.json`](data/analysis/lexical_v3_corpora.json).
Values below are copied from their `summary`/`partitions` records and rounded
to six decimal places for readability. `P` is precision seconds, `R` is recall
seconds, `CPR` is content-preservation rate, and `FA` is false-alarm blocks
with the number of affected episodes in parentheses. The v2 columns are kept
as the fixed comparison point.

| Corpus / partition | v2 P | v2 R | v2 CPR | v2 FA | lexical-v3 P | lexical-v3 R | lexical-v3 CPR | lexical-v3 FA |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| v3 summary (244 episodes) | 0.825793 | 0.276789 | 0.996507 | 64 (49) | 0.974535 | 0.163751 | 0.999744 | 2 (2) |
| v3 calibration (12) | 0.730131 | 0.072447 | 0.998010 | 2 (2) | 0.890707 | 0.282842 | 0.997421 | 0 (0) |
| v3 dev (18) | 0.887786 | 0.303059 | 0.995898 | 5 (4) | 0.996033 | 0.189924 | 0.999919 | 0 (0) |
| v3 test (45) | 0.652112 | 0.274772 | 0.993976 | 26 (16) | 0.997848 | 0.190101 | 0.999983 | 0 (0) |
| v3 hard-negative (12) | 0.000000 | n/a | 0.997558 | 2 (2) | n/a | n/a | 1.000000 | 0 (0) |
| v3 train (157) | 0.887738 | 0.279453 | 0.997720 | 29 (25) | 0.966219 | 0.145318 | 0.999672 | 2 (2) |
| v4 train-only (66) | 0.825039 | 0.206837 | 0.998705 | 24 (15) | 0.957408 | 0.197436 | 0.999741 | 2 (2) |

Lexical-v3's full v3 summary has 78 detected gold blocks out of 550 and
202 predictions, versus 134/550 and 392 predictions for the baseline. Its
precision and CPR improve substantially over v2 while recall is lower: v3 `P`
0.825793 → 0.974535, `R` 0.276789 → 0.163751, and `CPR` 0.996507 → 0.999744.
On v3 test, false alarms fall from 26 to 0 while the 14 detected gold blocks
remain 14. On v4 train-only, blocks rise 27 → 29, precision rises 0.825039 →
0.957408, and false alarms fall 24 → 2, with recall 0.206837 → 0.197436.
The two v3-train false alarms are in `bpWG1fWeG1c` and
`r005-the-truth-about-natalie-1750724132`. The two v4 false alarms are in
`1EfmhBlFJyQ` and `PtCMsXYAPyc`. Inspect the checked-in report's
`falseAlarms` records for exact intervals and evidence phrases.

On the separate four-episode leave-one-episode-out gold check, lexical-v3
removed 0.9437 of labelled ad seconds, found all 13/13 gold blocks, and
produced 0 false-alarm blocks. This is held-out only for the numeric parameter
selection: the regex vocabulary was authored while inspecting all four gold
episodes, so it is not a fully independent vocabulary evaluation.

The exact 99-episode Swift engine replay was also run with freshly generated
lexical-v3 inputs (rather than the repository's cached lexical-v2 JSON). Against
the same top-100 labels, false-alarm blocks fell from 18 to 1 and wrongly
skipped content from 1,150.1 to 157.8 seconds; precision rose from 0.8990 to
0.9717 and CPR from 0.9968 to 0.9996. Recall fell from 0.3606 to 0.1908, the
intentional cost of the precision-first gates. The four curated episodes still
found 13/13 blocks with zero wrongly skipped content.

## Exact acceptance gates

The engine plan's W7 gate is intentionally precise:

1. **Content preservation must be at least 0.9959**, the lexical-only floor
   (`CPR >= 0.9959`).
2. **All 13 hand-labelled gold blocks must survive** on the four regression
   episodes.
3. **Precision may not go down** relative to the comparator. Recall may rise or
   fall; improving recall by eating content is a failure.
4. **A rule that kills a labelled true ad is wrong.** Fix the rule rather than
   adding an episode-specific exception.

There is no separate arbitrary “precision ≥ X” number in the plan: the exact
numeric content gate is CPR 0.9959, while precision is a non-regression gate.
For the final snapshot, v3 dev CPR is 0.999919, v3 test CPR is
0.999983, and the all-partition v3 CPR is 0.999744; its corresponding
precision values are above the v2 snapshot. The v3 train partition remains
the main residual source of false alarms (2 blocks), and the all-partition
CPR must be read with the recall and gold-fixture checks above.

The frozen v3 hard-negative partition is a useful operational gate for this
lexical experiment: lexical-v3 emitted 0 blocks on all 12 episodes, while the
v2 snapshot emitted 2 blocks. **Zero errors on 12 hard negatives is not a
statistical near-zero false-positive guarantee.** The exact one-sided 95%
upper bound for the episode error rate is about 22.1%. All 12 hard negatives
are audio-unverified, as are 41 of the 45 v3 test episodes, so absent
SponsorBlock ranges are not manually certified clean negatives. Keep the
corpus-level CPR/precision and per-rule audit in the release decision.

## Provenance and caveats

- The report records full requested/scored/skipped coverage plus SHA-256 hashes
  for the evaluator, detector, and input manifests. Missing transcripts or
  labels fail the run instead of silently becoming ad-free truth.
- The v3 evaluator corpus has fixed `train`, `dev`, `calibration`, `test`, and
  `hard_negative` partitions. The snapshot covers 244 episodes and 550
  labelled blocks. Partition metrics are not independent estimates when
  episodes, shows, or transcript styles are related.
- v4 is **train-only** in the current manifest: all 66 episodes are in the
  `train` partition, with 146 labelled blocks. There is no v4 dev/test or
  hard-negative holdout in these artifacts, so v4 numbers are diagnostic and
  must not be called held-out generalization.
- v4 is **SponsorBlock-unverified**. Its annotations were imported from
  SponsorBlock, but the v4 report marks audio verification as unavailable; the
  benchmark does not independently verify every boundary against audio. A
  strong v4 number can therefore reflect annotation or transcript limitations.
- The v3/v4 model corpus is read-only benchmark input. The lexical evaluator
  does not train a model or alter manifests, labels, transcripts, or reports.
  The two `/private/tmp` JSON files are run artifacts, not a replacement for a
  frozen checked-in test fixture.
- The four local golden transcripts are a separate, hand-labelled regression
  fixture. The `goldentest` Swift executable validates the lexical-v3 port
  against its versioned Python output fixture.

## Reproduce the evaluator and tests

From the repository root:

```bash
cd benchmarks

# Current v3 and v4 partition report (reads the model corpus; no model training)
python3 scripts/evaluate_lexical_v3.py --corpus both

# Focused hard-negative census
python3 scripts/evaluate_lexical_v3.py \
  --corpus v3 --partitions hard_negative

# Optional JSON report for review or comparison
python3 scripts/evaluate_lexical_v3.py --corpus both \
  --out /private/tmp/lexical-v3-current.json

# Feed freshly generated v3 candidates through the exact Swift engine replay.
python3 scripts/lexical_detector.py --manifest data/top100/manifest.json \
  --out /private/tmp/top100-lexical-v3.json
python3 scripts/lexical_detector.py \
  --out /private/tmp/gold-lexical-v3.json
python3 scripts/run_ad_engine_w7.py \
  --top100-lexical /private/tmp/top100-lexical-v3.json \
  --gold-lexical /private/tmp/gold-lexical-v3.json \
  --output /private/tmp/ad-engine-lexical-v3.json

# Deterministic Python parser and metadata regression tests
python3 scripts/test_benchmarks.py

# Swift lexical-v3 golden parity fixture
swift build --package-path goldentest -c release
goldentest/.build/release/goldentest "$(pwd)/golden"
```

The evaluator discovers episode paths under `../ad-detection-model` and falls
back to `benchmarks/data` when available. If a transcript or label is missing,
the run fails closed. Before
accepting a detector change, inspect both the printed partition report and the
JSON `falseAlarms`/`perEpisode` traces, then run the four-gold Swift fixture
and the Python regression suite. Do not describe v4 train-only output or a
12-episode zero-error hard-negative result as an independent production FPR.
