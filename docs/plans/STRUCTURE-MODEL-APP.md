# The structure model in the app, and the redesign around it

Status: proposed, December 6, 2026. Follows
[the first trained structure model](../ad-model/2026-12-06-structure-model-first-run.md)
and implements §5 of [One episode-structure model](EPISODE-STRUCTURE-MODEL.md).
Owner time: the decisions in §0, one iPhone run, and the TestFlight check.

ListenArc today finds ads with ModernBERT (292 MB) plus the frozen lexical
rules, and generates chapters with Foundation Models when Apple Intelligence
is available. After this plan one model,
T5Gemma 2 fine-tuned on 822 episodes, does both. Every episode becomes typed,
titled chapters that cover it end to end, and skipping becomes "skip chapters
of these types".

## 0. Decisions for you

| # | Decision | Recommendation |
| --- | --- | --- |
| 1 | **The complete-break gate.** The candidate fails one release gate: 0% complete breaks against the required 7%, because its ads end 0.06 s early. Ship only after a fix, or reset the gate? | Fix the end rule on the calibration role, freeze a new candidate, and grade it once through the Swift path (§1). The training spec requires that grade to be labeled benchmark-exposed. |
| 2 | **Model size.** FP16 `encode` plus `decode_title` is 542 MB, against today's 292 MB. | Grade an int8 candidate (about 260 MB, the same as today) through the Swift path. Ship FP16 only if int8 misses a gate. |
| 3 | **Non-English episodes.** Foundation Models chapters work in other languages today; the structure model is English-only. | Drop Foundation Models. Non-English episodes get publisher and embedded chapters only, and no ad detection, as today. The alternative keeps both chapter paths alive. |
| 4 | **Skip defaults.** The structure plan says new installs start with every type off and existing installs keep ads on. | Ask in the welcome screen with ads ticked; existing installs keep ads on and nothing else. |

## 1. The model artifacts (Python, no TPU)

1. **End rule.** End an ad at the next word's start instead of its last
   word's end, chosen on the calibration role. Freeze candidate 2 with
   `structure_model.grade freeze`.
2. **One package with two functions.** A multifunction `.mlpackage`
   (`encode`, `decode_title`) shares the 48 MB embedding table. Export it in
   FP16 and int8 (linear symmetric). The measured int8 `encode` on the Mac
   GPU agrees on 98.9% of type decisions and 99.9% of start decisions.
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
- **Ads.** The evidence feeds the existing semi-Markov decoder
  (`ModernBERTSemiMarkovDecoder`, renamed). Ad = logit P(ad); ad start = the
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
- **The lexical detector** stays frozen and stays the fallback when the model
  is missing or fails. The graded path is the model's decoder alone, so the
  shipping path does not fuse the two. `engine-policy.json` goes.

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
- **Skip settings.**
  - `skipTypes` is a bit set. Existing installs migrate `skipAds = true` to
    `{ad}`.
  - Each show gets a per-type override (default, on or off) beside today's
    `Podcast.skipsAds`, which becomes the ad override.
  - `Episode.skipsAds` becomes "Don't skip in this episode".
- **Backup** (`LibrarySchemaV1`, `PortableModels`) and **sync** carry the new
  fields as optional.
- **CloudKit**: add the fields to the development schema **before** the
  production schema is promoted, which is a launch blocker in
  [SYNC-REMAINING.md](SYNC-REMAINING.md). Adding them after promotion costs a
  second promotion.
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
  - `ChapterGeneration`, the Foundation Models parts of `ChapterWorker` and
    `ChapterLedger`;
  - `engine-policy.json`.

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
6. **Settings → Playback → Skip**:
   - ads (sponsor reads and produced ads), promos, intros, outros, teasers,
     housekeeping, each with one line of explanation;
   - a show's settings get the same list with default, on and off;
   - the episode's ⋯ gets "Don't skip in this episode".
7. **Welcome** gets a page: "ListenArc splits every episode into chapters.
   What should it skip?", with the types as toggles (decision 4).
8. **Readiness card**: three steps; while titles are pending the card says
   "Chapters ready, titles coming".
9. **Apple Watch**: the player shows the current chapter's title under the
   episode title and skips by the same types. There is no chapter list on the
   Watch.
10. **Unchanged**: Home, playlists, search, CarPlay, widgets. "Mark a missed
    ad" stays the one correction. Type corrections ("this isn't an intro")
    wait for the first feedback.

The design canvas gets the timeline, the chapter list, the skip settings and
the welcome page before code. Screenshots 3 and 5 are recaptured.

## 7. Ramifications

- **App size.** About the same as today with int8 (decision 2). FP16 adds
  about 250 MB.
- **Devices.** Chapters reach every iOS 26 iPhone, not just those with Apple
  Intelligence. The oldest of them (A13) run the CPU path several times
  slower than the Mac; measured only on the iPhone 15 Pro Max for now.
- **Speed and battery.**
  - The encoder runs about four 4K windows per hour of audio: about 2–3 s
    on the Mac GPU. Compare it with today's ModernBERT on the iPhone in
    step 7.
  - Titles add about 1 s per chapter on the Mac (24 decoder steps of 42 ms),
    at roughly 12 chapters per hour.
- **Language.** English only (decision 3).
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
- **Sync timing.** The new fields must land before CloudKit production
  promotion (§4).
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
  - [AD-MODEL-NEXT.md](AD-MODEL-NEXT.md) moves to the archive.

## 8. Order of work and checks

| Step | Work | Check |
| --- | --- | --- |
| 1 | §1 artifacts: end rule, candidate 2, multifunction FP16 and int8, config, fixtures | Python tests; parity fixtures written |
| 2 | §2 Swift core | Tokenizer ids exact; per-word logits within 0.02; ads and chapters identical within one word |
| 3 | §3 runtime and store; §5 one stage | Simulator: prepare an episode end to end, foreground and background (`-debugScreen`) |
| 4 | §4 data, skip policy, Watch | Persistence migration test; Watch transfer decodes old and new |
| 5 | §6 redesign, after the canvas | Screenshots on SE and Pro Max sizes in the simulator |
| 6 | Swift-path grade of the chosen candidate on human32 | Gates in the training spec, decision 1 |
| 7 | **iPhone 15 Pro Max run (you)**: time per window, peak memory, one background window, thermal | Device receipt |
| 8 | Removal, legal, docs, listing | `scripts/verify.sh all` |
| 9 | TestFlight (**you**, 15 minutes) | |

Steps 2, 4 and 5 touch separate files and can run in parallel once step 1's
artifacts exist.
