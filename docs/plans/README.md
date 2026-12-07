# Plans

Only work that is still to be done lives here. Finished, superseded and
historical plans are in [archive/](archive/); durable reference material (how
things work today) is in the rest of [docs/](../README.md).

| Plan | Purpose |
| --- | --- |
| [One episode screen](EPISODE-SCREEN.md) | Merge Now Playing and the episode page into one screen; the mini player on every screen except the playing episode's. |
| [Listening model and playback fixes](LISTENING-MODEL.md) | The Up Next replay and locked-playback crash, then a ground-up redesign: everything playable is a list (hand-built or rule-built), two default lists (Up Next, New), three tabs (Listen, Shows, Search). |
| [Public beta: a full launch rehearsal](APP-STORE-LAUNCH.md) | Everything the App Store release needs, done before the TestFlight public link opens; then submission. |
| [Ad model: what's next](AD-MODEL-NEXT.md) | On-device measurement, FP16/Neural Engine timings, remaining Phase 4 checks for the shipped timed ModernBERT model. |
| [One episode-structure model](EPISODE-STRUCTURE-MODEL.md) | Proposed: Gemma 4 on vLLM TPU adds typed, titled chapters to the existing 1,000 episodes; one T5Gemma 2 model trained in JAX replaces the ad model and Foundation Models chapters in 1.0. Under $100 of TPU and one hour of owner time. |
| [The structure model in the app](STRUCTURE-MODEL-APP.md) | Proposed: the trained T5Gemma 2 model replaces ModernBERT and Foundation Models chapters; skip by chapter type; the timeline, chapter list, settings and Watch redesigned around typed chapters. |
| [Library sync: remaining qualification](SYNC-REMAINING.md) | CloudKit schema promotion, two-phone and scale testing (launch blockers, see the launch plan §3). |
| [Backlog](BACKLOG.md) | Open feature requests and bugs. |

Recently finished (in the archive): [background preparation](archive/BACKGROUND-PREPARATION-NEXT.md) (its overnight-charging check moved to the launch plan §4), the timing-aware ModernBERT Pod campaign
([phases 1–4](archive/AD-DETECTION-MODERNBERT-POD-1-LOCAL.md)), the
[performance audits](archive/PERFORMANCE-AUDIT.md),
[live library sync](archive/LIVE-SYNC-IMPLEMENTATION.md), and the
[repository cleanup](archive/REPO-CLEANUP.md).
