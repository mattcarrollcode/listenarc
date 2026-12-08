# The structure model in the app, and the redesign around it

Status: implemented December 6, 2026, except the iPhone run (step 7) and
TestFlight (step 9), which are the owner's. Follows
[the first trained structure model](../ad-model/2026-12-06-structure-model-first-run.md)
and implements §5 of [One episode-structure model](archive/EPISODE-STRUCTURE-MODEL.md).
Owner time: one iPhone run and the TestFlight check.

ListenArc today finds ads with ModernBERT (292 MB) plus the frozen lexical
rules, and generates chapters with Foundation Models when Apple Intelligence
is available. After this plan one model,
T5Gemma 2 fine-tuned on 822 episodes, does both, and ModernBERT, the lexical
rules and Foundation Models chapters leave the app. Every episode becomes typed,
titled chapters that cover it end to end, and skipping becomes "skip chapters
of these types".

## Where it stands

- **Done in the repository** (commits `27978dc` to `ed29e8a`): the FP16
  multifunction package, the Swift core, the runtime and one preparation
  stage, typed chapters and per-type skipping on the iPhone and Watch, the
  redesign, and the removal of ModernBERT, the lexical rules and Foundation
  Models chapters (tag `archive/modernbert-and-fm-chapters`).
- **Shipping-path grade (step 6).** The app's own `StructureModel.analyze`, run
  on the iOS Simulator (CPU, FP16), on all 32 human32 episodes
  (`StructureHarnessTests`, `structure_model.swift_grade`):
  - It matches the PyTorch grade on six of seven gates and fails complete
    breaks (0%), as decision 1 accepted. Recall 0.912, precision 0.973,
    content loss 0.208% (PyTorch 0.205%, 2 s more in 21 hours), 0.238 false
    skips per hour, residual 8.8%, start p95 4.6 s, end p95 1.6 s.
  - Before human32, 20 dev episodes checked the harness against the PyTorch
    mirror: identical words and windows, 19 of 20 identical ad lists (one ad
    4 s later), 13 of 20 identical chapter lists. Every chapter difference is
    a start probability within 0.016 of the 0.8 threshold; type decisions
    differ on 0.05% of words. Per-word probabilities differ by up to 0.08,
    above step 2's 0.02 aim, which CPU FP16 does not meet.
  - The simulator cannot load the GPU function ("functionName must be nil
    unless ML Program"), so it always runs the CPU path, about 1.6 minutes
    per hour of audio on the Mac. The GPU path is measured only on the iPhone.
- **First TestFlight builds (December 7).**
  - **GPU crash.** Build 207 crashed on an iPhone 18 Pro when Core ML raised
    an Objective-C exception from a GPU prediction. Predictions now catch it
    and fall back to the CPU.
  - **Spacing bug.** On real episodes the model found no ads and cut a
    24-minute episode into 15 chapters, most typed "outro".
    - The cause was a word-spacing difference. The corpus keeps
      SpeechTranscriber's leading space on each word, so the model trained
      on two spaces between words. The app trims each word, so it fed the
      model single-spaced text, and the type probabilities flattened.
    - The human32 grade missed this because its transcripts come from the
      corpus.
    - `ModelTranscript` now restores the space. Analyses recorded before the
      fix (no `+words2` suffix) are redone.
    - On *The Economics of Everyday Things* #94, after the fix: 8 ads found
      instead of 0; the teaser and outro are right.
  - **Chapters are coarser in the app.** `StructureInference.consolidate`
    merges back-to-back outros (and other non-content types). It keeps
    content chapters at least 4 minutes long, or a twelfth of the episode
    if that is longer. On #94 that gives 9 rows instead of 13: 3 ad breaks
    named by their sponsors, a teaser, 4 content chapters and an outro.
  - The next Swift grade should also run on transcripts made by the app's
    own transcriber, not only on corpus transcripts.
- **CloudKit.** No schema change: sync sends every field inside the generic
  `LASyncField` payload, so the new optional fields need no promotion.
- **Still owed:**
  - step 7, the iPhone 15 Pro Max run (time per window, peak memory, one
    background window, heat);
  - SE and Pro Max screenshots (the simulator set has only an iPhone 17) and
    the design canvas, which was not updated;
  - the full Gemma Terms text as `Resources/Licenses/Gemma-Terms.txt`, and a
    custom license agreement in App Store Connect;
  - TestFlight.

## 0. Decisions

| # | Decision | Outcome |
| --- | --- | --- |
| 1 | **The complete-break gate.** The candidate makes no complete ad breaks (0% against the 7% gate), because its ads end 0.06 s early. | **Decided: ship the graded candidate and fix the end rule after 1.0** ([backlog](BACKLOG.md)). 1.0 ships below this one gate, as a documented exception; it meets the other six. |
| 2 | **FP16 or int8** (§1). | **Decided: FP16 for 1.0**; int8 is in the [backlog](BACKLOG.md). |
| 3 | **Non-English episodes.** Foundation Models chapters work in other languages; the structure model is English-only. | **Decided: drop Foundation Models.** Non-English episodes get publisher and embedded chapters only, and no ad detection, as today. |
| 4 | **Skip defaults.** | **Decided: ads are skipped by default.** Every other type is off unless turned on for a show or an episode (§4, §6). |

## 1. The model artifacts (Python, no TPU)

1. **The candidate** is the graded one, `lr2e-06-t0.3-s1-e2-4k-seed0`, with
   its frozen calibration and duration prior (decision 1).
2. **One package with two functions.** A multifunction `.mlpackage`
   (`encode`, `decode_title`) shares the 48 MB embedding table. Export it in
   FP16 (int8 is deferred, decision 2). On one held-out 4K window, against the
   float32 model:

   | | FP16 | int8 |
   | --- | --- | --- |
   | Size, both functions | about 540 MB | about 270 MB |
   | GPU (foreground): time, type agreement, start agreement | 554 ms, 0.998, 1.000 | 729 ms, 0.989, 0.999 |
   | CPU (background): time, type agreement, start agreement | 1,148 ms, 0.992, 0.999 | 1,089 ms, 0.989, 1.000 |

   int8 halves the download and the app's size on disk (it replaces
   ModernBERT's 292 MB, so the app stays about the size it is). The costs:
   about 1% of type decisions, 30% more time on the GPU (weights are
   expanded as it runs), and a second human32 grade, since a compressed
   model is a new candidate. `decode_title` in int8 is not measured yet.
   1.0 ships FP16.
3. **Runtime config**, versioned and checksummed in `manifest.json`:
   - window 4,096 tokens and its overlap;
   - the pruned vocabulary map (37,888 of 262,144 ids, unknown id);
   - type names in order;
   - start threshold 0.8 and the 30 s suppression;
   - title length 24;
   - the ad decoder's calibration and duration prior.
4. **Parity fixtures.** For 20 selection and calibration episodes, write:
   - token ids;
   - time features;
   - per-word type probabilities and start logits;
   - decoded ads and chapters;
   - titles.

   Never use human32 episodes for these.

## 2. Swift core (`AdDetectionCore`, renamed `EpisodeStructureCore`)

Pure Swift, tested against the fixtures. These are the only new tests this
plan needs.

- **`GemmaTokenizer`.** Gemma's SentencePiece BPE with byte fallback, read
  from the bundled `tokenizer.json`, then mapped through the pruned
  vocabulary. Python and Swift ids must match exactly (training spec §9).
- **Windowing.** 4K windows with overlap. The time features are the same five
  as today (`ModernBERTTimeFeatures`); check this against the fixtures, not by
  assumption. Per-word evidence comes from the window where the word is most
  central.
- **Ads.** The model's per-word evidence feeds the semi-Markov decoder
  already in the app (`ModernBERTSemiMarkovDecoder`, renamed). The decoder is
  only an algorithm: it turns per-word scores into ad intervals using a
  duration prior. No part of the ModernBERT model is used. The human32 grade
  ran the Python twin of this decoder on the new model's evidence, with
  calibration and a duration prior fit on the structure corpus. Ad = logit P(ad); ad start = the
  start logit; ad end = the next word's start logit. Then the candidate's
  calibration and duration prior. The Python grade applies no
  `AdBlockCleanup`; keep it only if the Swift-path grade (§8 step 6) is run
  with it, since what ships is what is graded.
- **Chapters.** A start is a word whose start probability is at least 0.8 and
  is the highest within 30 s. A chapter's type is the argmax of its mean type
  probability. Chapters cover the episode end to end.
- **Titles.** Greedy, up to 24 tokens. Each title uses the window where its
  chapter starts most centrally, with cross-attention masked to the chapter.
  There is no KV cache: each step reruns the decoder.
- **No lexical rules.** The human32 grade used the model alone, so the app
  does too. `AdEngine`'s fusion, `AdRules`, `engine-policy.json` and the
  replay parity tests go. If the model cannot load, the stage fails and
  retries like any other, and the episode plays without skipping.

## 3. Runtime

- **`StructureModel`** replaces `CoreMLModernBERTModelAdapter` and
  `ChapterService`.
- **Compute units**, measured on the Mac at 4K:

  | Where | Units | Time per window | Type agreement |
  | --- | --- | --- | --- |
  | Foreground | `.cpuAndGPU` | 554 ms | 0.998 |
  | Background (no GPU there) | `.cpuOnly` | 1,148 ms | 0.992 |
  | Never | `.cpuAndNeuralEngine` | 999 ms | 0.960 |
  | Never | `.all` | 1,907 ms | 0.570 |

  The Neural Engine is out, so the current Neural Engine warm-up,
  `NeuralEngineWarmth` and the "Use Neural Engine" setting go.
- **Checkpoints.**
  - After every window: per-word type probabilities and start logits, about
    100 KB per window. A 30-second background window should finish at least
    one window on the CPU (1.1 s on the Mac).
  - Titles are a second phase, checkpointed per chapter. Until a chapter's
    title is done, it shows its type's name.
- **Install, validate and roll back** as `AdModelStore` does today,
  generalized to `StructureModelStore`. Results bind the model, config and
  tokenizer identity, so a later model never rewrites history.
- **Memory.** 4K attention in the six global layers is the peak. Measure peak
  memory on the iPhone (§8) before choosing 4K over 2K for the background.

## 4. Data, sync and the Watch (all additive)

- **`Chapter`** gains `typeRaw: Int?`. Nil means a legacy or unknown chapter,
  treated as content.
- **`ChapterSource.generated`** now means the structure model. Its
  generator version bump replaces Foundation Models chapters.
- **Publisher and embedded chapters** keep their starts and titles. Each
  takes the type that covers most of its time in the model's prediction.
  **Ads always come from the model**, as `AdSegment`s. Publisher lists often
  leave out inserted ads, and the publisher evaluation showed their times can
  be shifted.
- **Skip settings** (decision 4).
  - Changed December 7: Settings has a toggle per type instead of one "Skip
    ads" switch; a show's choices override the app's and an episode's
    override both. Skips follow the chapter rows (see `docs/app.md`).
  - The global "Skip ads" switch stays, on by default. It is the only global
    one.
  - `Podcast.skipTypesRaw: Int?` holds a show's types as a bit set. Nil means
    ads only, following the global switch; today's `Podcast.skipsAds = false`
    migrates to "no types".
  - `Episode.skipTypesRaw: Int?` overrides its show for one episode; nil
    follows the show. Today's `Episode.skipsAds = false` migrates the same
    way.
  - A type is skipped where the episode (or, without an override, its show)
    includes it. Ads also need the global switch.
- **Backup** (`LibrarySchemaV1`, `PortableModels`) and **sync** carry the new
  fields as optional.
- **CloudKit**: no schema change. Sync carries every field inside the
  `LASyncField` payload, so the new fields do not touch the CloudKit schema.
- **Watch.**
  - `WatchTransfer.Chapter` gains an optional `type`; older watch builds
    ignore it.
  - The phone sends the skip-type set in the application context.
  - `PlaybackSkipPolicy` (`Shared/SkipPolicy.swift`) takes ads plus chapters
    of the enabled types, so the iPhone and Watch still skip by one rule.
- **SwiftData migration** is lightweight (optional fields). Cover it with the
  on-disk persistence test that [app.md](../app.md#schema-and-export-compatibility)
  requires for schema changes.

## 5. Preparation

- **The stages** become Download, Transcribe, Chapters & ads. "Unavailable
  (Apple Intelligence)" goes away, because chapters no longer need it. Every
  iPhone that runs iOS 26 gets them.
- **One stage** produces ads and chapters from one encoder pass. "Find ads
  again" becomes "Find chapters and ads again".
- **On upgrade**, existing results stay until the episode is prepared again.
  Episodes still to play (queue, pinned playlist, prepare-ahead) are
  re-prepared in priority order. Played episodes are not. User annotations
  are separate and survive.
- **Removed**, and reachable through the tag `archive/modernbert-and-fm-chapters`:
  - ModernBERT (292 MB in LFS) and its adapter, tokenizer, artifact,
    qualification and evaluation files;
  - the lexical detector (`AdRules`, the `AdEngine` fusion,
    `engine-policy.json`, `AdEngineReplay` and `ReplayParityTests`), with the
    CLAUDE.md line that freezes it;
  - `ChapterGeneration`, the Foundation Models parts of `ChapterWorker` and
    `ChapterLedger`.

## 6. The redesign

The app's name finally fits the feature: the arc is the shape of an episode.

1. **The timeline shows the structure.** `ArcTimeline` draws the episode as
   segments in three visual groups: content (neutral), "around the show"
   (intro, outro, teaser, promo, housekeeping; muted), and ads (today's
   accent). Chapter starts are ticks. Segments that will be skipped are
   hatched, and the skip hop animation covers every skipped type. Three
   groups rather than seven colors keep it calm; the chapter list carries the
   names.
2. **Chapters become the episode's outline.**
   - Each row has the time, title and duration; types other than content get
     a small badge.
   - Back-to-back ads collapse into one row, "Ad break · Whole Foods,
     Squarespace · 1:40".
   - Rows that will be skipped are dimmed, with a skip glyph.
   - Tap plays from there. The context menu has "Don't skip this one" and
     "Skip <type> in this show".
3. **Now Playing.**
   - The current-chapter row shows the title and type, with previous and next
     chapter buttons.
   - The skip toast names what it skipped: "Skipped intro · Undo".
   - The skipped badge counts time saved, not only ads.
4. **The episode header** says "38 min · 31 min with skips" when something
   would be skipped, instead of "2 ads · 34 min without".
5. **The transcript** gets chapter headers inline (title, type). Skipped
   sections are shaded and collapsible, as ads are today.
6. **Skip choices** (decision 4):
   - Settings keeps the one "Skip ads" switch, on by default.
   - A show's settings get a "Skip" section: ads, promos, intros, outros,
     teasers, housekeeping, each a toggle with one line of explanation. Ads
     start on; the rest start off.
   - The episode's ⋯ gets "Skip in this episode…", the same toggles for that
     episode only, with "Use the show's choices" to clear them.
   - The chapter list's context menu offers "Skip <type> in this show" as a
     shortcut.
7. **Readiness card**: three steps; while titles are pending the card says
   "Chapters ready, titles coming".
8. **Apple Watch**: the player shows the current chapter's title under the
   episode title and skips by the same types. There is no chapter list on the
   Watch.
9. **Unchanged**: Home, playlists, search, CarPlay, widgets. "Mark a missed
    ad" stays the one correction. Type corrections ("this isn't an intro")
    wait for the first feedback.

The design canvas gets the timeline, the chapter list and the skip choices
before code. Screenshots 3 and 5 are recaptured.

## 7. Ramifications

- **App size.** FP16 adds about 250 MB over today (decision 2).
- **Ad quality.** Better than today on human32 except complete breaks, which
  1.0 ships below the gate (decision 1).
- **Devices.** Chapters reach every iOS 26 iPhone, not just those with Apple
  Intelligence. The oldest of them (A13) run the CPU path several times
  slower than the Mac; measured only on the iPhone 15 Pro Max for now.
- **Speed and battery.**
  - The encoder runs about four 4K windows per hour of audio: about 2–3 s
    on the Mac GPU. Compare it with today's ModernBERT on the iPhone in
    step 7.
  - Titles add about 1 s per chapter on the Mac (24 decoder steps of 42 ms),
    at roughly 12 chapters per hour.
- **Language.** English only (decision 3): non-English episodes lose the
  generated chapters they get today.
- **Release qualification.**
  - The training spec requires the shipped Core ML and Swift path to be
    graded on all 32 human32 episodes, plus a device receipt.
  - `ModernBERTQualification` is generalized to the structure model's
    receipts.
  - Each compression variant is a new candidate.
- **Legal (Gemma Terms of Use).**
  - A `NOTICE` file in the app and the repo.
  - The terms in Settings → Acknowledgements.
  - Gemma's use restrictions in a custom license agreement in App Store
    Connect.
  - Modified files marked as modified.
  - Google keeps a right to restrict use remotely. That risk is accepted in
    the structure plan.
- **Exports.** Annotation and diagnostic exports gain the chapter type as an
  additive field; consumers already tolerate additive fields.
- **Positioning.**
  - The App Store listing, site and screenshots lead with transcripts and
    typed chapters, then skipping.
  - The privacy label is unchanged: everything is on device.
- **Docs.**
  - [app.md](../app.md): Ad detection and Chapters are rewritten into one
    section.
  - [training-spec.md](../ad-model/training-spec.md) is superseded by a
    structure-model spec.
  - [AD-MODEL-NEXT.md](archive/AD-MODEL-NEXT.md) moves to the archive.

## 8. Order of work and checks

| Step | Work | Check |
| --- | --- | --- |
| 1 | §1 artifacts: multifunction FP16 package, config, fixtures | Python tests |
| 2 | §2 Swift core | Tokenizer ids exact; per-word logits within 0.02; ads and chapters identical within one word |
| 3 | §3 runtime and store; §5 one stage | Simulator: prepare an episode end to end, foreground and background (`-debugScreen`) |
| 4 | §4 data, skip policy, Watch | Persistence migration test; Watch transfer decodes old and new |
| 5 | §6 redesign, after the canvas | Screenshots on SE and Pro Max sizes in the simulator |
| 6 | Swift-path grade of the shipped package on human32 | The training spec's gates, except complete breaks (decision 1) |
| 7 | **iPhone 15 Pro Max run (you)**: time per window, peak memory, one background window, thermal | Device receipt |
| 8 | Removal, legal, docs, listing | `scripts/verify.sh all` |
| 9 | TestFlight (**you**, 15 minutes) | |

Steps 2, 4 and 5 touch separate files and can run in parallel once step 1's
artifacts exist.
