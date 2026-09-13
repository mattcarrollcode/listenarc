# V5 offline implementation status

2026-09-08. Status: **partial implementation; not a trained or release-qualified replacement model**.

Update: the user subsequently directed training without Luna responses. The new
`v5_pu.py` / `make train-v5` path removes that prerequisite using non-negative
positive/unlabeled risk. The original reviewed trainer remains optional as
`make train-v5-reviewed`. Annotation-budget blockers below describe the prior
reviewed experiment, not a blocker to the active SponsorBlock-only training.

## Implemented and exercised

- Offline cache inventory with immutable input hashes, actual metadata channel IDs, reserved legacy test/calibration/hard-negative episodes, show/script connected-component grouping, explicit exclusions, and separate V5 train/development/calibration assignments.
- SponsorBlock category/action and duration checks, original segment review metadata, explicit unknown masks, boundary masking, source-positive protection, and reduced-weight AI-reviewed supervision. Missing labels are never implicitly negative except in an explicitly selected diagnostic ablation.
- Deterministic 50-episode blind packet preparation; independent A/B Luna schema validation, evidence and coverage checks, provenance-preserving reconciliation, stronger-model adjudication ingestion, immutable outputs, and safe re-binding only for byte-equivalent review tasks. No hidden API calls or credential copying.
- Local-only stock MiniLM control trainer with deterministic seed, bounded steps, masked loss, immutable checkpoint output, and an explicit incomplete-review smoke mode. Full mode refuses missing pilot reviews. A contextual GRU/boundary head with bounded inference and masked boundary loss is implemented/tested as an experimental building block, not yet integrated into a trained/exported contextual model.
- Strict audio-grounded interval/playback metric primitives, including duration recall, block coverage, false content loss, wrong actions, absent-prediction handling, and a clearly labeled independent-trial sample-size planning bound. These are not a cluster-aware certification implementation.
- Make targets and README instructions for inventory, packet preparation, review assembly, training, tests, and honest readiness reporting.

## Actual local data audit

Final artifact: `ad-detection-model/data/generated/v5/inventory-final.json`.

| Assignment | Episodes |
|---|---:|
| Training | 103 |
| Development | 8 |
| Calibration | 12 |
| Preserved legacy holdouts | 65 |
| Excluded for invalid transcript timing | 19 |

The 207 accepted video IDs reconcile to these counts. Display names and empty V4 accepted-manifest duration fields were not used as authoritative grouping/timing values; metadata channel IDs and normalized episode durations are used instead. Excluded transcripts were not silently clipped or repaired. Reserved transcripts with timing issues remain reserved, not promoted to training.

Final manifest identity: `062fe4965b55be8e7c71545c51e8c2ee136a1ea0ef4313ce964a18168efab4a7`.

## Actual annotation/training work

- Two independent `gpt-5.6-luna` reviewers each reviewed exploratory episode `UF63eFJmbrQ` (three packets). These exploratory responses are retained separately and are not counted as pilot training coverage.
- Both reviewers then reviewed pilot episode `fKuIJ_z2Y6A` (two packets), agreeing on content lines 0–174, sponsor lines 175–185, and an uncertain mixed closing line 186. The validator accepted both complete reviews. This is text review, not audio gold.
- Final 50-episode pilot: 985 packets / 1,970 independent reviewer responses. Two packets are dual-reviewed; 983 remain, requiring 1,966 additional responses if neither side has yet run. Packet/context input is approximately 29.17 million characters across both reviewers, excluding output, reasoning, retries and adjudication. Characters are not billed token counts; no dollar cost or pricing assumption is claimed.
- CPU smoke training completed two optimizer steps from the existing stock MiniLM snapshot, on the reviewed pilot episode. Observed training losses: 0.57758 and 0.48372, reproduced in a second run with initialization-file hashes recorded. Latest local checkpoint: `ad-detection-model/models/minilm-v5-smoke-verified`. It is explicitly smoke-only, uncalibrated, and not quality-approved. Loss reduction is not recall/false-positive evidence.
- 24 new V5 tests passed; the broader offline Python suite passed 141 tests with 5 corpus-marked tests deselected. Simulator/device tests were not run because no app code or released model changed.

All SponsorBlock inputs came from the existing cache. **Zero additional SponsorBlock downloads.** No device was accessed, app model replaced, release published, or user diagnostic data uploaded. Generated bulk artifacts/checkpoints remain ignored local files; V1–V4 artifacts and unrelated user changes were preserved.

Early scratch audits/packet sets under `data/generated/v5/` remain as local debugging artifacts. Use only `inventory-final.json` and `review-pilot/` for the current workflow; the README/Make targets select them. A changed recipe must use a new output version rather than overwrite immutable artifacts.

## Remaining work / blockers

1. Approve an execution budget for the remaining 1,966 Luna review responses and possible stronger-model adjudication before scaling beyond the measured small pilot. The current tools do not expose reliable per-agent monetary usage, so no measured cost is fabricated. Existing annotation service use is not the same as downloading more SponsorBlock data.
2. Complete dual reviews, resolve disagreements, then run controlled full-data supervision/architecture/decoder experiments and grouped learning curves. The code supplied so far is not a completed contextual-model training/export pipeline or trained verifier.
3. Supply/arrange independent audio review for calibration and real-world podcast evaluation. Cached SponsorBlock and dual-Luna labels alone cannot certify 95% recall / 0.1% false positives. Until that evidence exists, findings remain provisional; training can still proceed.
4. Implement and run the remaining calibration-tail/cluster-aware confidence analysis, final-policy integration, contextual export, Core ML parity, and approved physical-iPhone resource/background tests only for the chosen candidate. No candidate is eligible for app activation yet.

Run `make v5-status` in `ad-detection-model` to regenerate hash-bound local readiness evidence. It deliberately reports blocked quality approval, not success, while these conditions remain unmet.
