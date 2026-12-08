# Ad model data and grading rules (ModernBERT era)

Status: superseded for the model, still in force for its rules. ModernBERT
(timing-v1) left the app in December 2026, replaced by the structure model:
[its training plan](../plans/archive/STRUCTURE-MODEL-FROM-822.md), [first-run
report](2026-12-06-structure-model-first-run.md) and [app
integration](../plans/STRUCTURE-MODEL-APP.md). The app code is under the git tag
`archive/modernbert-and-fm-chapters`, the training code under
`archive/modernbert-training`. What still governs every ad model:

- the data boundary (§1) and role isolation (§4);
- the human32 grade (§8): graded once per frozen candidate, predictions
  written before labels are read, never used for fitting, calibration or
  selection;
- the release gates in §8, which the structure model meets except complete
  breaks (a documented 1.0 exception; the fix is in the
  [backlog](../plans/BACKLOG.md));
- a Swift shipping-path grade of the bundled package, not only the Python one.

The rest of this document records how ModernBERT was trained. Written
September 24, 2026.

Implementation progress: the preserved corpus and human32 inventories validate;
the new `text_ads` package has role isolation, word-window supervision, the
three-head ModernBERT, resumable campaign training, calibration, semi-Markov
decoding, immutable benchmark grading, Core ML export and Swift app integration.
The campaign finalizer exports and grades the selected run without app activation;
the opt-in Swift harness and shipping-path grader can then process the same 32
transcripts through Core ML while preserving prediction-before-label order.
The tiny fit/export/Core ML parity is an unqualified integration test. The
predeclared full campaign is running under `ad-detection-model/runs/full-v1/`;
no full checkpoint, human32 score, iPhone device receipt or public release is
claimed here. The strict coverage requirements remain: existing human32 reviews
have no creative IDs, explicit DAI flags or multi-ad-break groupings, so release
qualification is blocked even if the eventual numeric ad-span metrics pass.

## 1. Non-negotiable data boundary

Use `ad-detection-model/data/text-corpus-v1/manifest.json` as the sole source of
task-specific training/development data: exactly 1,000 Apple SpeechAnalyzer /
SpeechTranscriber transcripts and their 1,000 final adjudicated ad annotations,
covering 399 shows. Primary/independent reviews and ASR receipts are provenance,
not extra examples or alternative labels. Do not scan directories to find inputs.
Never use SponsorBlock, old datasets, synthetic examples, old model predictions,
publisher transcripts, benchmark labels, or newly acquired episodes. Pretraining
of the unmodified public ModernBERT backbone is allowed; no previous fine-tuned
ListenArc checkpoint, old optimizer state, learned prior, or calibration is allowed.

`data/human32/manifest.json` is the final benchmark: your 32 manually reviewed
episodes, not 32 individual ad spans. Authoritative targets are the preserved
manual `annotation` files, not the machine labels embedded in `source_record`.
Never load human32 labels in training, selection, calibration, hard-negative mining,
prompting, or decoder tuning. The original `gold:false` metadata records an old
policy: it does not impose a second-reviewer requirement. Do not edit originals.
This is a historically exposed fixed regression benchmark, not a pristine unseen
test set. Disclose that limitation in every result.

Keep the original 1,000 pairs even if some are unsuitable for fitting. Seven
transcripts have documented language/ASR corruption; exclude those from all
supervised fitting and development scoring by default. A garbled transcript with
zero annotated ads is not a verified negative. This leaves at most 993 eligible
pairs before any further validation exclusions. Do not replace exclusions with
outside data or silently claim 1,000 usable examples.

Historical provenance issues: 29 final annotations lack transcript/review hash
bindings, and one final references a primary-review hash different from the
preserved primary file. All final word spans currently resolve. Current snapshot
hashes do not prove historical annotation provenance or provider-resolved model
identity. Record these explicitly; quarantine the mismatched-review episode from
fitting unless the referenced historical revision is recovered and verified from
the preserved history. The 29 unbound finals may be used only after validating their
word alignment, complete coverage and snapshot identity, with the limitation
retained in the run manifest. Do not invent receipts or rewrite `training_accepted`.
That old field belongs to a retired promotion workflow, not the new acceptance
contract. New eligibility decisions live in a separate derived audit file.

## 2. Preservation and reproducibility first

1. Restore the documented corpus backups if needed; run `python3
   ad-detection-model/corpus.py`. Require exact counts, valid hashes, resolvable and
   ordered word spans, and no benchmark overlap. Verify `SHA256SUMS.json` inventories
   and keep separate file SHA-256 and normalized transcript identity hashes.
2. Inputs are immutable. Store all derived windows, splits, predictions and outputs
   under an ignored `ad-detection-model/runs/<run-id>/`, never in `data/`.
3. Emit an eligibility report for every episode, including exclusions and reason.
   Check finite/ordered timestamps, duration, nonempty text, duplicate word IDs,
   annotation completeness, invalid ranges and ASR coverage. A missing annotation
   is an error, never an all-content episode. Timing gaps are not labeled content.
4. Preserve collection metadata for auditing, but never use show identity, sponsor
   names, feed URLs, split names or reviewer rationales as input features. Only the
   transcript text is a model input; timestamps project outputs onto the episode.
5. Record repository commit, manifests and inventories SHA-256, pretrained revision,
   tokenizer files, full config, dependency lock, OS/device, seeds, exclusions and
   checkpoint hashes. Resume only when all relevant identities match.

## 3. Implement a small new training package

Create `ad-detection-model/text_ads/` with narrowly scoped modules: `data.py`,
`splits.py`, `windows.py`, `model.py`, `train.py`, `predict.py`, `decode.py`,
`calibrate.py`, `evaluate.py`, `export_coreml.py`, and CLI entry point. Use the
stdlib corpus validator as the input boundary; do not resurrect retired modules.
Add a fresh pinned environment after testing compatible Python, PyTorch,
Transformers, tokenizer and coremltools versions. Keep dependency versions and
downloaded pretrained revision pinned in a lock/receipt, not floating `main`.
Start from `answerdotai/ModernBERT-base`; verify the selected immutable upstream
revision and license before downloading weights.

ModernBERT supports token classification and long context. Use its real tokenizer,
not the app's old BERT WordPiece vocabulary. Official references:
[Transformers ModernBERT](https://huggingface.co/docs/transformers/main/model_doc/modernbert)
and [implementation](https://github.com/huggingface/transformers/blob/main/src/transformers/models/modernbert/modeling_modernbert.py).
Use those APIs as verified against the pinned version, not a copied old recipe.

Before full training, implement a tiny end-to-end test using examples drawn ONLY
from the training role: load -> tokenize -> one optimizer step -> checkpoint ->
predict -> word times -> Core ML export -> Swift parity. An untrained random head
can test conversion, never label quality. Verify Core ML feasibility now, before
an expensive training run. Static input shape and standard/eager attention are
the first export path; Flash Attention must not be a hidden inference dependency.
Do not silently replace ModernBERT with another architecture if conversion fails.

## 4. Freeze development roles without touching the benchmark

The preserved `provenance/full-1000-v3-roles.jsonl` contains the existing
800 training / 100 selection / 100 calibration membership, show-disjoint. Reuse
that membership after independently checking it, joining current manifest metadata
rather than stale collection-time placeholders. Apply eligibility exclusions
within roles, report resulting sizes and do not refill from human32.

Audit duplicate episode identities, normalized text hashes and near-duplicate full
transcripts across roles and human32 inputs. Use GUID, enclosure/feed identities,
audio hashes and transcript hashes as available. Compare benchmark *inputs* only
for leakage detection, never benchmark labels. If duplicates bridge development
roles, retain one in its existing role and exclude conflicting copies; record the
decision. Do not reshuffle until results look favorable. Shared sponsor wording
is common: additionally report cross-role repeated-creative overlap, without
adding creative-memory features or relabeling from benchmark text.

The training process receives only a training manifest; selector only selection;
calibrator only calibration. Benchmark evaluation is a separate command requiring
a frozen candidate receipt. Tests must fail if a benchmark ID/path/hash is offered
to any fitting API. No cross-validation against human32.

## 5. Supervision and model

Construct stable global word IDs and exact character offsets from the normalized
transcript words. An annotation covers `first_word_id` through `last_word_id`
inclusive. Project to binary ad/content and separate start/end targets. Unlabeled
words are content only for complete, eligible transcripts. Exclude empty/invalid
words and untranscribed gaps from loss. Preserve whitespace/Unicode and test
punctuation, contractions, ASR repetitions and split subwords.

Use ModernBERT-base with three lightweight token heads: adness, ad-start, ad-end.
Aggregate subwords consistently (initial implementation: first subword per word;
ignore others in loss). Do not claim host-read/produced classification: those
distinctions cannot reliably be learned from text-only ad-span supervision.
Sponsor names can remain audit metadata; entity training is out of scope unless
the existing final labels contain demonstrably consistent aligned targets.

Start with 2,048-token windows, 512-token overlap. Assign each word to exactly one
window's supervised center, retaining surrounding context. At inference aggregate
overlap logits deterministically with center-weighted averaging and global IDs.
Always cover beginnings, tails, tiny episodes and spans exceeding a window.
Score each word (and optionally display sentence/2–5-second summaries); never
attach a single label to arbitrary 30–60-second chunks. No audio features,
acoustic classifier, retrieval service, network calls or per-show learned model.

Use weighted binary cross-entropy, start/end heads with a small fixed auxiliary
weight (initial 0.25 each). Compute capped positive weights from training only.
Sample complete episodes/windows so ad-free material is represented; boundary
oversampling may use only training annotations and must not duplicate validation.
Track per-head loss, class balance, token coverage and gradient finiteness.

## 6. Training and bounded selection

First prove a tiny training subset can overfit and that shuffled-label control
does not reproduce real-label performance. Then fine-tune the entire backbone.
Initial recipe: AdamW, learning rates 1e-5 and 2e-5, weight decay 0.01, 5% warmup,
gradient clipping 1.0, effective batch 16 windows, maximum 5 epochs, validation
each epoch, early stopping patience 2. Adjust microbatch/gradient accumulation to
hardware without changing effective batch. Mixed precision only if finite-loss
and parity tests pass. Seed 20260924; repeat the winning configuration with two
additional fixed seeds (20260925, 20260926) and report variance. These are starting
settings, not claims of an optimal model.

Rank candidates on selection episodes using content-loss-constrained ad-time
recall, then complete-ad coverage and boundary errors. Predeclare all tried configs
and compute budget. If nothing meets the safety constraint, report that result;
do not choose an all-content predictor as success or loosen thresholds silently.
Checkpoint optimizer, scheduler, RNG and data positions atomically. Stop on NaN,
coverage mismatch, identity mismatch or validation pipeline failure.

## 7. Decoder and calibration

Keep decoding small, explicit and identical in Python and Swift. First establish
an auditable hysteresis baseline; then implement a duration-aware two-state
semi-Markov decoder over word/sentence evidence. Score candidate ad intervals with
adness, start/end scores and duration priors learned ONLY on training episodes.
Include all-content and episode-edge paths. Cap candidate computation and test
long ads, short ads, adjacent sponsors, silence, and real editorial gaps. Never
merge every nearby ad mechanically: measure whether the gap is commercial.

Choose decoder configuration on selection. Use calibration only for temperature,
operating threshold and the predeclared bounded decoder parameter grid; never
alter model weights there. Freeze the chosen configuration before human32.
Boundary projection uses observed word start/end times with conservative clipping;
do not guess ad timing inside untranscribed audio. Report ASR timing uncertainty.
A boundary-focused second pass can reuse the SAME trained model and transcript
around candidate edges. Add it only if selection demonstrates improvement; no
new data, separately trained legacy refiner or test-driven extension.

## 8. Freeze and grade all 32 manual episodes

Write a candidate receipt with checkpoint/tokenizer/export hashes, eligibility,
role membership, calibration, decoder, inference code version and thresholds.
Generate predictions from all 32 preserved benchmark transcripts before loading
manual labels. Never re-download audio or re-transcribe benchmark episodes: DAI
would invalidate the manual times. Original audio is provenance only, not a model
feature. Do not score machine-generated source-record labels by mistake.

Use interval union/intersection in seconds, not token accuracy. Report micro totals
and macro per-episode/show metrics, each episode's duration and each annotated ad:
ad-time recall/precision, wrongly skipped content seconds and fraction, residual ad
seconds, complete individual-ad rate, complete-break rate, false skip events/hour,
start/end signed and absolute errors (median, p90, p95), fragmented ads, and missed
ads. Preserve the strict existing completion definition: an ad is complete only
when its entire annotated interval is covered (numerical epsilon only); a break
is complete only when every constituent annotated ad is complete. Report 95%-covered
ads as a separate diagnostic, never as the release completion metric. Use explicit
manual `break_id`; never merge unrelated breaks by guessing. For boundaries, use
one-to-one overlap matching and separately count missed/unmatched events so they
cannot disappear from the metrics. Report episode-level bootstrap 95% intervals
and bootstrap seed, including the limitations of only 32 episodes.

Release targets (`TARGETS` in `text_ads/evaluate.py`). They were set on
September 30, 2026 just below the shipped timing-v1 model's human32 grade, so a
new model must do at least as well as the one users have. The earlier targets
(recall >= 0.95, content loss <= 0.0005, complete breaks >= 0.90, false skips
<= 0.05/hour, residual ads <= 0.05, boundary p95 <= 2 s) remain the long-term aim.

| Metric | Required | timing-v1 |
| --- | --- | --- |
| Ad-time recall | >= 0.90 | 0.905 |
| Content-loss fraction | <= 0.003 | 0.0027 |
| Complete-break rate | >= 0.07 | 0.073 |
| False skip events/hour | <= 0.30 | 0.286 |
| Residual ad fraction | <= 0.10 | 0.095 |
| Absolute start error p95 | <= 20 seconds | 19.3 |
| Absolute end error p95 | <= 13 seconds | 12.7 |

Coverage requirements are reported but do not gate, because they describe the
reviews rather than the model: each explicit paid-host-read, paid-produced and
dynamically-inserted slice requires
at least 5 creatives across 3 episodes and recall >=0.90; short ads (<=15 seconds)
require at least 3 creatives and recall >=0.90; at least 3 ad-free episodes with
false-positive episode rate <=0.05; at least 3 multi-creative breaks with complete
break rate >=0.90; at least 10 benchmark shows absent from fitting data. Report
other manual categories separately. Missing categories, creative IDs or break
groupings are coverage blockers, not inferred acoustic labels or automatic passes.
Do not request new annotations to run the benchmark: score all available truth,
report the precise missing coverage, and distinguish evaluation completion from
release qualification. No two-person gold gate is reinstated.

Store predictions, machine-readable metrics, per-ad comparisons and a readable
error report. Do not modify weights/decoder after inspecting this benchmark and
present another score as an untouched final test. Any subsequent development
must be explicitly described as benchmark-exposed.

## 9. Core ML and eventual app integration

Export the frozen text model as an ML Program with explicit input shapes, integer
token IDs/masks and documented three-head outputs. Package the real tokenizer,
special-token IDs, offsets policy, context/overlap, normalization, calibration and
decoder with versioned checksums. Start with FP16; compression is a new candidate
requiring repeat parity/quality evaluation. Official conversion references:
[input/output types](https://apple.github.io/coremltools/docs-guides/source/model-input-and-output-types.html),
[ML Programs](https://apple.github.io/coremltools/docs-guides/source/convert-to-ml-program.html),
[flexible shapes](https://apple.github.io/coremltools/docs-guides/source/flexible-inputs.html).

Use fixed-shape padding first. Test logits against PyTorch on development fixtures
(max absolute error target 0.02, mean 0.005), then require identical decoded spans
within one word and <=0.5-second disagreement. Investigate failures rather than
relaxing tolerances automatically. Python and Swift token IDs must match exactly.
Run the final Core ML/Swift path on all 32 for the actual shipped-path benchmark,
not only PyTorch predictions. Benchmark model load, peak memory, tokens/sec,
whole-episode runtime, cancellation/resume, background execution and thermal
behavior on an actual supported iPhone; simulator results are not device evidence.

The cleanup removes obsolete bundled models and disables old imported model
selection; it does not supply a new trained model. Playback and Apple ASR remain.
The existing lexical fallback is not ModernBERT and must not be reported as such.
Future integration should replace retired model-selection branches with one
versioned ModernBERT path, deterministic full-transcript inference and atomic
artifact installation. Reject incompatible artifacts, preserve user library data,
and visibly report unavailable-model errors/fallback. No cloud inference. Use the
existing build/release mechanism; do not introduce a second deployment system.
Training and benchmark success do not themselves authorize a public release.

## 10. Implementation order and completion evidence

1. Validator, restore rehearsal, eligibility/split receipts and leakage tests.
2. Window/label mapping and deterministic prediction tests; tiny fit/export/Swift
   tokenizer feasibility check before committing full compute.
3. Full training and development-only selection/calibration, then candidate freeze.
4. Independent human32 grading with unchanged coverage/safety reporting.
5. Frozen Core ML parity, all 32 shipping-path grading and real-iPhone performance.
6. App integration with explicit model identity, normal verification and deployment
   readiness report; publish only when authorized and genuinely qualified.

Parallelize disjoint implementation (data/tests, model/training, Swift/export,
evaluator) after interfaces freeze; do not run independent labelers or acquire data.
Required regression tests include hash corruption, leakage, missing labels,
Unicode/subword alignment, window seams/tails, invalid timing, no-ad/all-ad cases,
multiple sponsors, editorial gaps, duration limits, deterministic resume, decoder
parity, unavailable model and benchmark label isolation. No test may require a
retired package or silently substitute synthetic training examples.

Deliver source/lockfiles, immutable run manifests, eligibility/split audit,
checkpoints and histories, candidate receipt, calibration, human32 predictions and
reports, tokenizer/Core ML package, conversion parity and device receipts. A run
that cannot export, fails safety/coverage, or lacks device evidence is an explicit
incomplete/failed result, not a shipped success. Do not fabricate metrics or call
this cleanup itself a trained model.
