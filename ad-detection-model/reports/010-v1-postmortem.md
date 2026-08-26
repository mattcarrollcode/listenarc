# W0 v1 postmortem

The v1 training projection produced **2.3737%** positive tokens (52912 of 2229063). This is above the 2% diagnostic threshold, so this run found no separate line-index projection bug.

The v1 manifest has 29 empty-label episodes. The frozen lexical aggregate is empty for 21; the overlap is 21 episodes. The remaining empty labels are listed in the JSON because they were lexical candidates rejected by the v1 review policy.

| Threshold | Model-only blocks |
|---:|---:|
| 0.50 | 61 |
| 0.90 | 48 |
| 0.99 | 0 |
