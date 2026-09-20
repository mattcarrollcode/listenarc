# Ad engine parser × model matrix

**Archived.** The inference, manifest, parser reproduction, scoring and curve
commands depend on a retired `admodel` package or its frozen corpus. They are
disabled at the command-line entry point and fail before writing artifacts.
The implementation is retained to explain the committed historical results.
For current evaluation, see [quality](../../ad-detection-model/quality/README.md)
and [replay tooling](../scripts/replay_ad_engine.py).

This benchmark crosses lexical parsers `none`, `v1`, `v2`, and `v3` with model caches `none`, `v1`, `v2`, `v3`, and `v4`. It decodes all 20 combinations through the production Swift engine under both `engine-v1-passthrough` and `engine-v1`.

Run from `ad-detection-model/`:

```bash
python ../benchmarks/matrix/run_matrix.py report
```

The default command renders `REPORT.md` from the saved results. It does not rerun
inference or qualify the current bundled model. Reproduction of historical
cells requires the original source checkout and datasets, in a separate worktree.

`generated/` contains immutable per-cell lexical, engine, and receipt files and is intentionally gitignored. [`results/matrix.json`](results/matrix.json) and [`REPORT.md`](REPORT.md) are the committed outputs.

The benchmark reads `app/` solely to compile the production decoder and hash the shipped policy. It never writes there.
