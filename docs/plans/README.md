# Plans

Only work that is still to be done lives here. Finished, superseded and
historical plans are in [archive/](archive/); durable reference material (how
things work today) is in the rest of [docs/](../README.md).

| Plan | Purpose |
| --- | --- |
| [One episode screen](EPISODE-SCREEN.md) | Merge Now Playing and the episode page into one screen; the mini player on every screen except the playing episode's. |
| [Listening model and playback fixes](LISTENING-MODEL.md) | The Up Next replay and locked-playback crash, then a ground-up redesign: everything playable is a list (hand-built or rule-built), two default lists (Up Next, New), three tabs (Listen, Shows, Search). |
| [Public beta: a full launch rehearsal](APP-STORE-LAUNCH.md) | Everything the App Store release needs, done before the TestFlight public link opens; then submission. |
| [One episode-structure model](EPISODE-STRUCTURE-MODEL.md) | Labeling and training done: 822 episodes labeled with Gemma 4 on TPU, one T5Gemma 2 model trained in JAX. Its app part is the next row. |
| [The structure model in the app](STRUCTURE-MODEL-APP.md) | Implemented: one T5Gemma 2 model finds typed, titled chapters and ads; skip by chapter type; graded on human32 through the Swift path. Left: the iPhone run, Gemma legal text, TestFlight. |
| [The structure model on RunPod](STRUCTURE-MODEL-RUNPOD.md) | Proposed: two GPU pods side by side against the TPU runs: rerun the winning training run, and label the 200 unlabeled episodes (168 for training, human32 for chapter grading only) with Gemma 4 on vLLM. |
| [Library sync: remaining qualification](SYNC-REMAINING.md) | CloudKit schema promotion, two-phone and scale testing (launch blockers, see the launch plan §3). |
| [Publishing as open source](OPEN-SOURCE.md) | Active: what changes before the repository and website go public. History kept but rewritten into a new repository (transcripts, build products, device IDs and LFS removed); Apache-2.0 code beside the Gemma Terms for the model; the model fetched from a release; labels and human32 annotations published without transcripts; configurable team and bundle IDs; contributor docs and CI. |
| [Backlog](BACKLOG.md) | Open feature requests and bugs. |

Recently finished (in the archive): [background preparation](archive/BACKGROUND-PREPARATION-NEXT.md) (its overnight-charging check moved to the launch plan §4), the timing-aware ModernBERT Pod campaign
([phases 1–4](archive/AD-DETECTION-MODERNBERT-POD-1-LOCAL.md)), the
[performance audits](archive/PERFORMANCE-AUDIT.md),
[live library sync](archive/LIVE-SYNC-IMPLEMENTATION.md), and the
[repository cleanup](archive/REPO-CLEANUP.md).
