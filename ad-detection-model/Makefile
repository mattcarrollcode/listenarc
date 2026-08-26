SHELL := /bin/zsh
ROOT := $(abspath .)
UV := UV_CACHE_DIR=$(ROOT)/.uv-cache uv
PY := $(UV) run --offline python

.PHONY: sync corpus label-calibrate label train eval export bench release \
	w0-v2 label-status-v2 label-codex-v2 label-codex-assemble-v2 novelty-v2 \
	tranche1-v2 splits-v2 corpus-v2 \
	calibration-v2 consistency-v2 train-v2 eval-v2 final-report-v2 release-v2 test clean

sync:
	$(UV) sync

corpus:
	$(PY) -m admodel.corpus import-benchmarks --project-root $(ROOT)

label-calibrate:
	$(PY) -m admodel.offline_labeler calibrate --project-root $(ROOT)

label:
	$(PY) -m admodel.offline_labeler label --project-root $(ROOT)

train:
	$(PY) -m admodel.train_pipeline --project-root $(ROOT) --device "$${ADM_DEVICE:-mps}"

eval:
	$(PY) -m admodel.evaluate --project-root $(ROOT) --checkpoint "$${ADM_CHECKPOINT:-models/selected}" --config "$${ADM_CONFIG:-configs/minilm.yaml}" --device "$${ADM_DEVICE:-mps}"

export:
	@if [[ -n "$${ADM_CHECKPOINT:-}" ]]; then \
		$(PY) export/export_coreml.py --project-root $(ROOT) --model "$${ADM_MODEL:-minilm}" --checkpoint "$${ADM_CHECKPOINT}" --output "$${ADM_OUTPUT:-models/$${ADM_MODEL:-minilm}/AdClassifier.mlpackage}"; \
	else \
		$(PY) export/export_coreml.py --project-root $(ROOT) --spike; \
	fi

bench:
	swift run --package-path coreml-bench coreml-bench "$${ADM_ARTIFACT:?Set ADM_ARTIFACT to the .mlpackage}" "$${ADM_PRETOKENIZED:?Set ADM_PRETOKENIZED to pretokenized JSON}" "$${ADM_WINDOW_TOKENS:?Set ADM_WINDOW_TOKENS}" "$${ADM_STRIDE:?Set ADM_STRIDE}"

release:
	@if [[ -n "$${ADM_CHECKPOINT:-}" ]]; then \
		$(PY) -m admodel.release --project-root $(ROOT) --artifact "$${ADM_ARTIFACT:?Set ADM_ARTIFACT to the selected .mlpackage}" --checkpoint "$${ADM_CHECKPOINT}"; \
	else \
		$(PY) -m admodel.release --project-root $(ROOT) --artifact "$${ADM_ARTIFACT:?Set ADM_ARTIFACT to the selected .mlpackage}"; \
	fi

w0-v2:
	$(PY) -m admodel.postmortem_v2 --project-root $(ROOT) --device "$${ADM_DEVICE:-cpu}"

label-status-v2:
	$(PY) -m admodel.label_cli --project-root $(ROOT) status

# Parallel lexical-blind labeling. Each episode is exported to its own directory
# under ADM_WORKROOT holding only the transcript, then labeled by a codex agent
# with a read-only sandbox, so the detector output is unreachable by construction.
label-codex-v2:
	$(PY) -m admodel.codex_labeler --project-root $(ROOT) \
		--workroot "$${ADM_WORKROOT:?Set ADM_WORKROOT to a scratch directory}" \
		--output-dir "$${ADM_RESULTS:?Set ADM_RESULTS to a results directory}" \
		--model "$${ADM_LABEL_MODEL:-gpt-5.6-luna}" \
		--effort "$${ADM_LABEL_EFFORT:-high}" \
		--parallel "$${ADM_LABEL_PARALLEL:-10}" $${ADM_LABEL_ARGS:-}

label-codex-assemble-v2:
	$(PY) -m admodel.codex_labeler --project-root $(ROOT) --assemble \
		--output-dir "$${ADM_RESULTS:?Set ADM_RESULTS to a results directory}"

novelty-v2:
	$(PY) -m admodel.novelty --project-root $(ROOT)

tranche1-v2:
	$(PY) -m admodel.corpus_reports_v2 tranche1 --project-root $(ROOT)

splits-v2:
	$(PY) -m admodel.splits --project-root $(ROOT)

calibration-v2:
	$(PY) -m admodel.calibration_v2 --project-root $(ROOT)

consistency-v2:
	$(PY) -m admodel.consistency_v2 --project-root $(ROOT) --relabels "$${ADM_RELABELS:?Set ADM_RELABELS to a second lexical-blind labels manifest}"

corpus-v2:
	$(PY) -m admodel.corpus_reports_v2 corpus --project-root $(ROOT)

train-v2:
	$(PY) -m admodel.train_v2 --project-root $(ROOT) --device "$${ADM_DEVICE:-mps}"

eval-v2:
	$(PY) -m admodel.evaluate_v2 --project-root $(ROOT) --checkpoint "$${ADM_CHECKPOINT:?Set ADM_CHECKPOINT to a v2 checkpoint}" --device "$${ADM_DEVICE:-mps}"

final-report-v2:
	$(PY) -m admodel.final_report_v2 --project-root $(ROOT)

release-v2:
	$(PY) -m admodel.release_v2 --project-root $(ROOT) --artifact "$${ADM_ARTIFACT:?Set ADM_ARTIFACT to a v2 .mlpackage}" --checkpoint "$${ADM_CHECKPOINT:?Set ADM_CHECKPOINT to a v2 checkpoint}"

test:
	$(PY) -m pytest

clean:
	rm -rf .pytest_cache .venv
