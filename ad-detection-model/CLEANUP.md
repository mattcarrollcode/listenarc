# September 24 text-model cleanup

## Preserved and verified

- 1,000 final transcript/annotation pairs, 399 shows, exact original bytes.
- 1,000 primary + 1,000 independent reviews, final adjudications, normalized ASR
  transcripts, original raw ASR evidence, jobs and audio-deletion receipts.
- Frozen collection roles and labeling protocol as provenance, not active recipes.
- All 32 user-authored reviews and original matching benchmark transcripts; original
  recovery manifest and its 65 inventoried files, manual-review ZIP and hashes.
- All 32 matching original benchmark audio files locally, outside fitting inputs.
- Text-only restorable archives, checksums and a new standard-library validator.

Validated the working packages and a fresh archive extraction. Both have zero
integrity errors and exactly 1,000 corpus /32 benchmark episodes. Original reviews
and transcript bytes were verified before retiring source directories. Archive
restore succeeds without optional benchmark audio. Validator regression tests
cover corruption, leakage, word spans, provenance and benchmark isolation.

## Retired

The previous collectors, browser workers, SponsorBlock pipeline, NextGen/quality/
ModernBERT-POC training implementations, configs, old tests, auxiliary datasets,
old checkpoints/releases, intermediate archives and reports were removed from the
active training workspace. Obsolete ad-model plans (including archived versions)
were removed; unrelated app plans were retained. Tracked generated `app/build`
output was removed and is now ignored. ASR, chapters, playback, deployment and
generic app regression infrastructure are retained.

Old app model bundles are removed and old installed-model selection is disabled.
This is not a replacement trained model: the app retains lexical fallback. Shared
Swift interfaces/regression code remain where needed for existing app compilation;
they are not authorized training recipes or a route to reactivate old weights.

Recoverable local quarantine:

- `/private/tmp/listenarc-retired-training-20260924/` (165 explicitly selected paths;
  inventory in `MOVED-PATHS.json`).
- `/private/tmp/listenarc-retired-app-20260924/` (app/benchmark retirements).

Temporary quarantine is not a durable backup; tracked history also remains in
commit `b3fc3d4`. The new text corpus backups are present in the worktree, not yet
committed or uploaded. No public release was made.

## Issues intentionally exposed, not overwritten

Seven language-quality flags,29 finals without historical transcript/review hash
bindings, one mismatched primary-review binding. The latter is episode
`feed-a8a8ffd5d1c5dcabd7cf-6aa04ff901d3ec15984f9c11`: final expects
`7c69316790c8a89e69dbd568f7cd88330d563f183c036035e50a159f9cf6c40b`;
preserved primary is
`f77717d2406e3a044f78ef2c8716c9c4e43d37fcf17be59bacce96fe45c9c753`.
The validator emits 116 missing-binding warnings (four for each of 29 finals), not
116 affected episodes. These are provenance limitations, not file-copy corruption.
Old `training_accepted:false` and `gold:false` metadata remain untouched. New
eligibility is governed by the plan; no second-reviewer gate is required.

Human32 is historically exposed and remains benchmark-only. Only the 1,000-record
manifest may supply fitting/selection/calibration data. No SponsorBlock, legacy
examples, extra downloads or new annotations are permitted by the new plan.

Next: [implement the new training plan](../plans/AD-DETECTION-MODERNBERT-TRAINING.md).
No training or benchmark scores are claimed by this cleanup.

## Verification

- Full corpus and clean archive restoration: zero integrity errors.
- New validator: 17 tests passed.
- Release/premerge script tests: 41 passed.
- Targeted hosted iOS simulator tests after model retirement: 60 passed, zero
  failures; app compilation succeeded. Log:
  `/private/tmp/listenarc-retired-app-tests-final.log`.
- Shell syntax/resource validation and `git diff --check` passed.
- Native storage/transfer tests: 45 passed; shared feed/playback/Watch tests:
  26 passed, after running outside the sandbox.

This is targeted cleanup verification, not a complete device qualification or
trained-model benchmark. The broad fast run hit sandbox Core Data notification
registration errors in unrelated native storage tests; both native harnesses
subsequently passed outside that sandbox. The interrupted broad run itself is
not claimed as a complete pass.
