# Plans

Only work that is still to be done lives here. Finished, superseded and
historical plans are in [archive/](archive/); durable reference material (how
things work today) is in the rest of [docs/](../README.md).

| Plan | Purpose |
| --- | --- |
| [One episode screen](EPISODE-SCREEN.md) | Merge Now Playing and the episode page into one screen; the mini player on every screen except the playing episode's. |
| [Public beta: a full launch rehearsal](APP-STORE-LAUNCH.md) | Everything the App Store release needs, done before the TestFlight public link opens; then submission. |
| [The structure model in the app](STRUCTURE-MODEL-APP.md) | Implemented December 6: one T5Gemma 2 model finds typed, titled chapters and ads; skip by chapter type; graded on human32 through the Swift path. Left: the iPhone run, Gemma legal text, TestFlight. |
| [Library sync: remaining qualification](SYNC-REMAINING.md) | CloudKit schema promotion, two-phone and scale testing (launch blockers, see the launch plan §3). |
| [Publishing as open source](OPEN-SOURCE.md) | Active: what changes before the repository and website go public. History kept but rewritten into a new repository (transcripts, build products, device IDs and LFS removed); Apache-2.0 code beside the Gemma Terms for the model; the model fetched from a release; labels and human32 annotations published without transcripts; configurable team and bundle IDs; contributor docs. |
| [Backlog](BACKLOG.md) | Open feature requests and bugs. |

Recently finished (in the archive): the
[episode-structure model](archive/EPISODE-STRUCTURE-MODEL.md) with its
[training on the 822 labeled episodes](archive/STRUCTURE-MODEL-FROM-822.md)
and the [RunPod comparison](archive/STRUCTURE-MODEL-RUNPOD.md), the
[listening model](archive/LISTENING-MODEL.md) (its last device checks moved
to the episode screen plan), [background preparation](archive/BACKGROUND-PREPARATION-NEXT.md),
the [performance audits](archive/PERFORMANCE-AUDIT.md),
[live library sync](archive/LIVE-SYNC-IMPLEMENTATION.md), and the
[cleanup after the structure model](archive/CLEANUP.md).
