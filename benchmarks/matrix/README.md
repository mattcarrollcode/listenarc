# Ad engine parser × model matrix

This benchmark crosses lexical parsers `none`, `v1`, `v2`, and `v3` with model caches `none`, `v1`, `v2`, `v3`, and `v4`. It decodes all 20 combinations through the production Swift engine under both `engine-v1-passthrough` and `engine-v1`.

Run from `ad-detection-model/`:

```bash
uv run --offline python ../benchmarks/matrix/run_matrix.py all
```

The driver is resumable. Its stages are also individually callable as `w0`, `parsers`, `models`, `run`, `score`, `curves`, and `report`. Set `ADM_DEVICE=cpu|mps|cuda` for checkpoint inference. `--force` rebuilds generated artifacts; `--no-verify-all-models` only infers missing cache episodes and is intended for development, not publication.

`generated/` contains immutable per-cell lexical, engine, and receipt files and is intentionally gitignored. [`results/matrix.json`](results/matrix.json) and [`REPORT.md`](REPORT.md) are the committed outputs.

The benchmark reads `app/` solely to compile the production decoder and hash the shipped policy. It never writes there.
