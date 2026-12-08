# First trained structure model, December 6, 2026

The fine-tuning sweep and evaluation in
[Train the structure model on the 822 labeled episodes](../plans/archive/STRUCTURE-MODEL-FROM-822.md)
(§5), the Core ML export of the winner, and the problems on the way. Run data
is in the git-ignored `ad-detection-model/runs/structure-model/`:
`sweep-1/bucket/jobs/sweep-1/` for the sweep, `eval-1/` for the evaluation.

## Outcome

- **Candidate**: `lr2e-06-t0.3-s1-e2-4k-seed0`. That is T5Gemma 2 270M-270M
  with a pruned 37,888-token vocabulary, fine-tuned for 2 epochs on 4K-token
  windows at learning rate 2e-6, type weight 0.3, start weight 1, title
  weight 1. It has the lowest selection loss of the three seeds.
- **Ads on human32**: better than timing-v1 on every headline number except
  complete breaks (below).
- **Chapters**: content and ads are reliable (time-weighted F1 0.97 and
  0.94 on the held-out episodes); boundaries are fair (F1 0.69 at ±30 s);
  the small types (teaser, housekeeping, promo) are weak.
- **On the iPhone**: run `encode` on the GPU in FP16 and `decode_title`
  anywhere. The Neural Engine and int4 both lose too much accuracy.
- **TPU spent**: about $20 for the sweep, so about $43 of $100 in total.

## Sweep

15 runs on one on-demand v6e-1, 6.2 hours of training in all.

| Run | Selection loss | Type | Start | Title |
| --- | --- | --- | --- | --- |
| **4K, lr 2e-6, 2 epochs, seed 0** | **0.498** | 0.099 | 0.023 | 1.255 |
| 4K, seed 2 | 0.502 | 0.098 | 0.022 | 1.272 |
| 4K, seed 1 | 0.503 | 0.102 | 0.023 | 1.257 |
| 2K, 1 epoch | 0.504 | 0.111 | 0.023 | 1.231 |
| 2K, lr 2e-6 (base of the weight and epoch runs) | 0.513 | 0.106 | 0.022 | 1.286 |
| 2K, loss weights t0.3/s3, t0.3/s0.3, t1/s1, t0.1/s1 | 0.516–0.521 | | | |
| 2K, lr 5e-6 | 0.535 | 0.103 | 0.024 | 1.361 |
| 2K, lr 1e-5 | 0.587 | 0.108 | 0.024 | 1.516 |
| 2K, lr 2e-5 | 0.669 | 0.113 | 0.025 | 1.772 |
| 2K, 4 epochs | 0.692 | 0.136 | 0.028 | 1.761 |
| 2K, lr 5e-5 | 0.842 | 0.125 | 0.032 | 2.281 |
| 2K, lr 1e-4 | 0.993 | 0.137 | 0.039 | 2.723 |
| Untrained (heads random) | 4.17 | 1.90 | 0.72 | 5.19 |

Selection loss is always computed with the default weights, so runs with
other training weights are comparable.

- **Learning rate.** The first grid (2e-5 to 4e-4) was lowered mid-sweep,
  once its first runs showed the lower rates winning. In the final grid every part of the
  loss gets worse as the rate rises, not only the titles. 2e-6 is the edge of
  the grid, so a rate below it may be better still.
- **Epochs.** Four epochs overfit after about 1.6. One epoch beat two on 2K
  windows; two was kept for 4K because the seeds were already queued.
- **Window.** 4K windows beat 2K by more than the spread of the three seeds
  (0.498–0.503).
- **Loss weights** made almost no difference (0.513–0.521).

## Ads on human32

Graded once, with the frozen candidate's decoder chosen on the selection role
and calibrated on the calibration role. Inference runs the float32 PyTorch
mirror.

| Metric | timing-v1 | Structure model |
| --- | --- | --- |
| Ad time recall | 0.905 | **0.912** |
| Ad time precision | 0.965 | **0.974** |
| Content wrongly skipped | 0.27% (188 s) | **0.21% (143 s)** |
| False skips per hour | 0.29 | **0.24** |
| Residual ad time | 9.5% | **8.8%** |
| Start error p95 | 19.3 s | **4.6 s** |
| End error p95 | 12.7 s | **1.6 s** |
| Complete breaks | **7.3%** (11 of 150) | 0% |
| Macro recall per episode | **0.821** | 0.789 |

- **Paid ads** improved: host reads 0.964 to 0.977, produced ads 0.946 to
  0.969. Short ads are unchanged (0.911).
- **Complete breaks are 0.** Nearly every predicted ad ends 0.06 s before
  the label (signed end error 0.06 s early even at p95), and "complete"
  allows no gap. The decoder ends an ad at its last word's end instead of the
  next word's start. Fixing that is a decoder change. It must be chosen on
  the calibration role and graded as a new frozen candidate, because this
  finding came from human32.
- **Macro recall is lower** mostly because of one episode:
  `r076-live-free-with-josh-howerton` has a single 51 s ad, which the model
  missed while skipping 49 s of content instead. Also lower:
  `r046-tony-mantor` (0.99 to 0.87) and `r039-meidastouch` (0.93 to 0.83).
  Better: `r012-pod-save-america` (0.79 to 0.93), `r021-mcstays` (0.88 to
  0.98) and `r027-mrballen` (0.80 to 0.87).

Outputs: `eval-1/ads/` (`metrics.json`, `per-episode.json`, `errors.md`,
`candidate-receipt.json`).

## Chapters

`structure_model.chapters`, reporting only. The start threshold is chosen
on the calibration role by boundary F1 against Gemma 4's votes. The first
grid stopped at 0.7, which won, so it was widened; 0.8 wins (0.718, against
0.704 at 0.7 and 0.712 at 0.9).

| Set | Episodes | Boundary F1 (±30 s) | Precision | Recall | Type F1, macro |
| --- | --- | --- | --- | --- | --- |
| Held out, against their labels | 19 | 0.686 | 0.630 | 0.752 | 0.473 |
| Held out, under 1 h | 16 | 0.745 | | | 0.496 |
| Held out, 1–2 h | 3 | 0.456 | | | 0.436 |
| Publisher episodes, against the publisher's chapters | 9 | 0.544 | 0.422 | 0.765 | |
| Selection (proxy, against Gemma 4) | 78 | 0.747 | 0.744 | 0.750 | 0.601 |
| Selection, under 1 h | 60 | 0.775 | | | 0.580 |
| Selection, 1–2 h | 18 | 0.694 | | | 0.625 |

No held-out or selection episode with chapters is over 2 hours: the long
episodes are among the 167 without chapter labels.

Time-weighted F1 per type:

| Type | Held out | Selection |
| --- | --- | --- |
| Content | 0.97 | 0.98 |
| Ad | 0.94 | 0.94 |
| Intro | 0.66 | 0.69 |
| Outro | 0.40 | 0.56 |
| Promo | 0.34 | 0.28 |
| Teaser | 0.00 | 0.62 |
| Housekeeping | 0.00 | 0.14 |

- **Boundaries.** The model finds three quarters of the chapter starts, and
  its extra starts mostly split long content chapters into topics the labels
  keep together. Boundary F1 falls on episodes over an hour.
- **Small types.** The held-out teasers and housekeeping total 130 s and
  486 s, so one miss is the whole score. On the selection role, teasers are
  found (0.62) and housekeeping mostly is not (0.14).
- **Titles** read well: short, specific, and in the labels' style ("Xi
  Jinping's red carpet", "DoorDash settlement", "Gardening and pickle
  making"). Ad chapters get the sponsor's name ("Whole Foods Market"). All
  are in `eval-1/chapters/chapters.jsonl`; the blind comparison with
  Foundation Models is still to do.

Outputs: `eval-1/chapters/` (`metrics.json`, `chapters.jsonl`).

Two corrections found in review (December 7), after these numbers:
- The boundary references above are the words where the chapter number
  changes, so an unlabeled gap inside a chapter counted as two extra starts.
  `structure_model.chapters` now uses the labeled chapter starts; rerun it
  before comparing a new candidate with this table.
- `structure_model.cache` counted the held-out episodes' tokens when it
  chose the pruned vocabulary, so held-out words kept their own embeddings
  rather than mapping to unknown. No label reached the model, but this
  candidate's held-out scores carry that small advantage. New caches leave
  held-out episodes out of the count.

## Core ML

`structure_model.export_spike` with the winner and a held-out 4K window.
Measured on the Mac; the iPhone 15 Pro Max run is still to do.

| Package | FP16 | int4 (palettized) |
| --- | --- | --- |
| `encode` | 292 MB | 74 MB |
| `decode_title` | 250 MB | 64 MB |

`encode` on one 4K window, against the float32 mirror:

| Weights, compute units | Time | Type argmax agreement | Start decisions agreeing | States error (relative) |
| --- | --- | --- | --- | --- |
| **FP16, CPU and GPU** | 554 ms | **0.998** | **1.000** | **0.3%** |
| FP16, CPU and Neural Engine | 999 ms | 0.960 | 0.996 | 21% |
| FP16, all units | 1,907 ms | 0.570 | 0.985 | 188% |
| int8, CPU and GPU (132 MB) | 729 ms | 0.989 | 0.999 | 3.6% |
| int8, CPU and Neural Engine | 997 ms | 0.976 | 0.999 | 12% |
| int4, CPU and Neural Engine | 1,007 ms | 0.896 | | |

- **Use the GPU in FP16.** The model's residual stream exceeds FP16's range
  (about 101K at its peak). The mirror rescales it by 1/64, which fixes FP16
  on the GPU, but the Neural Engine still drifts in the last six layers.
- **Never use `.all`.** Core ML splits the model across the Neural Engine and
  the GPU, and the result is wrong (type agreement 0.57).
- **int4 is not usable**: type agreement drops to 0.90 on this window, and
  the untrained spike lost about a third of its states. int8 on the GPU is
  the fallback if 292 MB is too large; it costs 1% of type decisions.
- `decode_title` in FP16 matches 96% of the title tokens (int4: 92%) at
  42 ms per step.
- At 554 ms per 4K window on the Mac GPU, an hour of audio (about four
  windows with overlap) takes about 2–3 s.

Outputs: `eval-1/coreml/` (`report.json`, `compute-units.json`, the packages).

## Problems

### vLLM serving of Gemma 4 (the labeling runs, December 4–6)

The labels this model trained on came from Gemma 4 31B on vLLM TPU
(`vllm/vllm-tpu:gemma4`, vLLM 0.17.2). The final serve command was
`vllm serve google/gemma-4-31B-it --tensor-parallel-size N --max-model-len L
--limit-mm-per-prompt '{"image": 0, "audio": 0}' --enable-prefix-caching`.
Getting there took these fixes; details are in the
[labeling-run report](2026-12-05-structure-labeling-run.md).

| Problem | Effect | Fix |
| --- | --- | --- |
| The image's entrypoint needs the `vllm serve` subcommand; the startup script passed only the flags | The server never started, and the client would have waited an hour for it. A TPU VM reads its startup script once, at creation, so every queued request carried the bug, including two that had just won capacity and had to be cancelled | Run `vllm serve <model>`; stop at once if the container dies; give up if the server is not healthy within 60 minutes; copy logs to the bucket every 2 minutes from boot |
| JSON-schema decoding (`response_format: json_schema`, xgrammar backend) | Garbage on v5p: repeated `ttitle` and `"",""` fragments up to the 4,096-token cap, with "Failed to advance FSM" in the server log. About 25 minutes of spot time lost, and stopping the client to test deleted the VM | Schema decoding off. The client asks for plain JSON (it often comes in a code fence, which the parser accepts), validates it and retries once. Answers are capped at 2,048 tokens |
| The startup probe asked for `n=2` at temperature 0 | vLLM refuses ("n must be 1 when using greedy sampling"). The client exited and the VM deleted itself after 11 minutes of startup | The probe asks for one greedy answer; the eight samples use temperature 0.7 |
| The VM deleted itself on any failure | Every fix meant another 11–13 minutes of image pull, download and compilation | The VM stays up on failure with vLLM serving; the labeling step is a separate script that can be fixed and rerun in place |
| One context limit for every TPU | A v6e-4's KV cache holds only 60,672 tokens after the weights | `--max-model-len` per TPU type: v6e-4 57,344, v5p-8 and v6e-8 73,728. Prompts too long for the VM wait in the queue. The first version keyed it by TPU family, so the v6e-8 got 57,344 too |
| Prompts over about 31K tokens on v6e (4 and 8 chips, both context limits) | 139 episodes answered in prose instead of JSON, every sample. v5p served up to 68K fine | Not fixed. Use v6e only for prompts under 31K; check the first 10 answers of every run. Untested candidates: prefix caching off, another chunked-prefill size, `--max-model-len 32768` |

Other things seen in the logs:
- vLLM logs "Model architectures ['Gemma4ForConditionalGeneration'] not
  registered in tpu-inference. Falling back to vLLM-native Pytorch
  definition": Gemma 4 runs through the generic PyTorch path, not a
  JAX-native one. This is the main suspect for the v6e failure.
- Harmless at startup: vLLM raises its KV cache page size on its own, and
  warns that `vllm._C` is missing and that tpu-inference replaces the
  `awq`, `fp8`, `mxfp4` and `compressed-tensors` quantization configs.
- Startup takes 11–13 minutes from VM boot to serving.

### Spot preemption in the sweep

Spot v6e-1 was preempted three times in the first hour of the sweep. Each
time the session marked the VM as kept for a fix, which is right for a
crash but wrong for a preemption. The sweep restarted on on-demand v6e-1
($2.70/h), and finished there with no further interruption. Runs resume
from their `result.json`, so nothing finished was lost.

### Changing the learning-rate grid on a running VM

The first two runs showed the grid was too high, so the sweep was stopped and
restarted with a new grid.
- `pkill -f structure_model.sweep` over SSH matched its own command line and
  killed the SSH session. The fix is the bracket pattern
  `structure_model[.]sweep`.
- Killing the sweep made the session treat the VM as failed and kept, and
  the session exited. The job was restarted by hand with `setsid nohup` and
  a local watcher took over the session's copy-and-cleanup role.
- The partial run directories were removed both on the VM and in the bucket,
  so the resume logic would not skip them.

### Bucket archive and composite uploads

The bucket cleanup refuses to delete anything it cannot verify. Large
uploads (`base.tar`) are composite objects, which carry a CRC32C hash and no
MD5, so verification failed. The archive step now checks CRC32C when there
is no MD5 (`gcloud storage hash --skip-md5`). After the fix the cleanup
copied all 60 objects with matching hashes, deleted the bucket and found
nothing billable left in the project.

## Next

- **The iPhone run**: `encode` FP16 on the GPU, 4K windows, in the
  simulator, then on the iPhone 15 Pro Max when you ask for it.
- **The ad end offset**: choose the end rule on the calibration role,
  freeze a new candidate and grade it once.
- **A lower learning rate** (1e-6, 5e-7) and 1 epoch on 4K windows: about
  $5 on one v6e-1.
- **Titles**: the Gemma 4 blind comparison with Foundation Models (plan §5).
