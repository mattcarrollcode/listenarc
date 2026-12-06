# Full chapter-labeling run, December 5–6, 2026

The full Gemma 4 labeling run for the
[episode-structure model](../plans/EPISODE-STRUCTURE-MODEL.md) (§2 step 6),
and everything that went wrong in it. Run data is in the git-ignored
`ad-detection-model/runs/structure/{full,full-retry}/`.

## Outcome

- **Queued**: 992 corpus episodes. 964 were sent to Gemma 4 31B (`examples`
  prompt, eight samples plus a greedy answer). 28 were too long for any TPU
  context (82K–99K prompt tokens) and were never sent.
- **Usable**: 825 records in `runs/structure/full/examples/records.jsonl`:

  | Kind | Count |
  | --- | --- |
  | Voted chapters | 822 |
  | All ads, so no chapters to vote | 2 |
  | Greedy answer only | 1 |

- **Usable voted episodes by role**:

  | Role | Voted | Queued |
  | --- | --- | --- |
  | train | 653 | 793 |
  | selection | 81 | 99 |
  | calibration | 88 | 100 |

- **Not labeled**:
  - 139 episodes answered in prose instead of JSON (below);
  - the 28 too-long episodes;
  - human32, because `prepare` has no loader for it.
- **Quality (collect)**:
  - 88% boundary agreement between samples;
  - 0.574 boundary F1 against the 10 publisher-chaptered episodes (the pilot's `examples` variant had 0.51);
  - 99% of greedy answers valid after one retry.
- **Time share**:

  | Type | Share |
  | --- | --- |
  | content | 85.8% |
  | ad | 7.9% |
  | intro | 2.1% |
  | outro | 1.3% |
  | teaser | 1.2% |
  | promo | 0.9% |
  | housekeeping | 0.6% |

- **Skew**: the unlabeled episodes are the long ones. Labeled episodes have a
  median of 0.78 h (max 3.4 h); the 167 unlabeled have a median of 1.33 h.

## Issue 1: Gemma 4 answers in prose on v6e for prompts over about 31K tokens

**Symptom.** For 139 episodes, every one of the eight samples and every
greedy attempt was prose, not the JSON the prompt asks for, for example "This
episode features astronomer **Chris Lintott**…". Validation rejects them
("the answer is not a JSON object"), so the vote fails.

**Pattern.** The failures depend on the TPU generation and the prompt
length:

| VM (all vLLM 0.17.2, `vllm/vllm-tpu:gemma4`) | Prompt tokens served | Failed |
| --- | --- | --- |
| Pilot, v5p-8, tensor parallel 4, context 73,728 | 900–42.6K | 0 of 177 (12 of them 32.9K–42.6K) |
| Full, v5p-8, TP 4, context 73,728 | 44.7K–68.3K | 1 of 88 |
| Full, v6e-4, TP 4, context 57,344 | 30.1K–45.2K | 137 of 155; every one above 31,130 failed, every one up to 31,046 passed |
| Full, v6e-8, TP 8, context 57,344 | 0.9K–30.5K | 1 of 721 |
| Retry, v6e-8, TP 8, context 73,728 | 31.1K–55.6K | 139 of 139 |

On v6e, every prompt above about 31.1K tokens fails. The count is from our own
tokenizer, and the chat template adds a little, so the server-side edge is
probably 32,768. On v5p, prompts from 32.9K to 68.3K work. Both v6e shapes
fail, and so do both context limits. That points to a Trillium-specific
problem in the serving stack. vLLM logs "Model architectures
['Gemma4ForConditionalGeneration'] not registered in tpu-inference. Falling
back to vLLM-native Pytorch definition", so Gemma 4 runs through the generic
PyTorch path, not a JAX-native one.

**What it cost.** About $5 for the v6e-4's 155 requests and $4 for the retry.
During the run I called it a v5p problem, because those 243 results came
first. Splitting them by VM showed that 88 came from a v5p and 155 from a
v6e-4.

**Not tried yet.**
- Rerun the 139 on v5p-8, which should work if the cause is v6e.
- Find the setting that fixes v6e, such as prefix caching off, a different
  chunked-prefill size, or a context limit of 32,768.
- Report it upstream with a minimal reproduction, for the plan's friction log
  (§7).

**Guard for future runs.** Pick the TPU by prompt length: v6e only for prompts
under 31K tokens, v5p above. Also check the first 10 answers of every run
before letting it continue. The retry would have stopped after 12 answers.

## Issue 2: TPU capacity

- **Spot preemptions:**
  - v5p-8 us-central1-a: active at 10:16, taken back around 11:06 after 88 results;
  - v6e-4 europe-west4-a: 11:18 to 13:17, 155 results;
  - v5p-8 europe-west4-b: taken back within a minute at 13:28;
  - the first retry v6e-8 (us-east1-d): taken back about two minutes after it became active.
- **v5p was unavailable for five hours** (14:11–19:32) in us-east5-a,
  us-central1-a and europe-west4-b, spot and Flex-start alike.
  - Flex-start for v5p is only offered in us-east5-a.
  - Several zones refused v5p-8 or v6e-8 outright: us-east5-b and us-east5-c, us-east1-d, us-south1-a and us-east4-a.
- **v6e-8 spot was easy to get.** Two to four zones started setting it up
  within 4–9 minutes of being requested.
- **v6e-4 is about 5× slower than v5p-8 for this job.** After the weights,
  its KV cache holds 60,672 tokens, so it runs barely more than one 57K
  request at a time (1.06×). A v5p-8 holds 337,152 tokens and a v6e-8
  176,768.
- Queued requests use quota in any state. A request that fails while setting
  up is listed as `FAILED` until it is deleted, but costs nothing.

## Issue 3: session and cleanup bugs (fixed)

| Bug | Effect | Fix |
| --- | --- | --- |
| A delete sent to a request that is still setting up can be dropped | Duplicate TPUs went ACTIVE (us-central1-b at 19:42, twice more in the retry) and had to be deleted by hand. The start lock made them exit, but they billed until then. | `session` resends deletes for cancelled requests every minute until they are gone, and cleanup does the same for any leftover |
| Cleanup raised on `FAILED` request records and deleted strays only in the default zones | Cleanup stopped with the bucket kept; a us-south1-c record was never deleted | Cleanup deletes each leftover in its own zone and waits for it to go |
| `gcloud … --format=value(name)` prints only the base name; my first zone-parsing fix assumed the full path | The retry session's own cleanup crashed (`IndexError`) | Uses `name.basename()` and `name.segment(3)` |
| A dead VM held the start lock | New VMs exited at once as duplicates | A fresh start removes the lock (fixed December 5) |
| v6e-8's context was keyed by TPU family, so it got v6e-4's 57,344 | The one 55.6K retry prompt would not fit | `MAX_MODEL_LEN` is per TPU type; v6e-8 gets 73,728 |

## Issue 4: operations

- **The session runs on the Mac.** When the Claude process that started it
  ended, the session died with it. It now runs under `nohup`. Overnight runs
  also need the Mac awake, so `caffeinate` was tied to the run and the lid
  left open. A VM finishes and deletes itself without the Mac, but cancelling
  duplicates and the bucket cleanup need it.
- **The overnight guard.** `runs/structure/full-retry/guard.sh` deleted
  duplicate TPUs during the run. After the session ended, it deleted every
  request, archived and deleted the bucket and checked the project, with a
  hard stop at 04:00. It caught the crash in the session's own cleanup.
- **Stopping a session is slow.** A `SIGINT` at 23:34 did not stop the retry
  before its VM finished at 00:07. The VM had already done the work, so
  nothing was lost, but the guard was what actually cleaned up.
- **Shell quoting.** `--target` arguments held in a zsh variable were not
  split, so the 14:10 restart failed with a usage error.
- **Deleting TPU requests needs your say-so.** The auto-mode classifier
  blocked deleting leftover requests until you asked for it explicitly.

## Spend

These are spot list prices applied to logged VM time (v5p-8 $3.32/h, v6e-4
$2.54/h, v6e-8 $5.09/h), so they are estimates; billing is the record.

| Work | VM time | Cost |
| --- | --- | --- |
| Pilot (December 4), v5p-8 | 0.51 h | about $2 |
| Full: v5p-8 and v6e-4 before preemption, short-lived VMs | about 3 h | about $9 |
| Full: v6e-8 | 1.48 h | about $7.50 |
| Retry: v6e-8 (all answers unusable) | about 0.8 h | about $4 |
| **Total** | | **about $23** of the plan's $100 |

After the retry, the bucket was copied to `runs/structure/full-retry/bucket`
with its hashes checked, then deleted. Nothing billable is left in
`arboreal-harbor-386204`: no TPU, queued request, VM, disk or bucket.
