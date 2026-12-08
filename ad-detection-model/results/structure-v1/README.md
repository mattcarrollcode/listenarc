# structure-v1 results

Receipts of the shipped structure model (candidate
`lr2e-06-t0.3-s1-e2-4k-seed0`, December 6, 2026), copied from the git-ignored
`runs/structure-model/` on December 7 with home paths made repo-relative.
The full story is in the
[first-run report](../../../docs/ad-model/2026-12-06-structure-model-first-run.md).

| Folder | What it is | From |
| --- | --- | --- |
| `human32-swift/` | The human32 ad grade through the app's Swift path, on the bundled Core ML package: the grade of record. | `runs/structure-model/swift-human32/grade/` |
| `human32-python/` | The same candidate graded through the Python path, with its calibration, duration prior and roles. | `runs/structure-model/eval-1/ads/` |
| `chapters/`, `chapters-grid07/` | Chapter boundary and type metrics on the held-out role and against publisher chapters, at the chosen threshold and at 0.7. | `runs/structure-model/eval-1/chapters*/metrics.json` |

Human32 was graded once for this candidate; nothing here was used for
fitting, calibration or selection. Per-episode chapter titles are not
committed: they are model summaries of real episodes.
