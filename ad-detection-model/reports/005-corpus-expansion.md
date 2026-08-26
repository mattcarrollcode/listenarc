# W5 corpus expansion

**Status:** not run.

The implemented bookkeeping and deterministic drift-check tooling is in
`src/admodel/corpus_expand.py`. The read-only benchmark checkout currently
contains the 99-episode top100 corpus (108.4 silver hours), but not the
additional rank-100–250, genre-chart, or back-catalog fetch set required to
reach the approximately 400-episode / 450-hour target. No external corpus was
downloaded or written into `benchmarks/`, and no unmeasured labels or spend are
claimed.
