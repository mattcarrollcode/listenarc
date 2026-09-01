SHELL := /bin/zsh
ROOT := $(abspath .)
UV := UV_CACHE_DIR=$(ROOT)/.uv-cache uv
PY := $(UV) run --offline python

.PHONY: sync corpus label-calibrate label train eval export bench release \
	w0-v2 label-status-v2 label-codex-v2 label-codex-assemble-v2 novelty-v2 \
	tranche1-v2 splits-v2 corpus-v2 \
	calibration-v2 consistency-v2 train-v2 eval-v2 final-report-v2 release-v2 \
	v3-corpus v3-corpus-validate v3-manifest v3-engine-prepare v3-b0 \
	train-v3 calibrate-v3 eval-v3 final-report-v3 release-v3 \
	train-v4 export-v4 parity-v4 bench-v4 eval-v4-shared release-v4 validate-release-v4 \
	benchmark-sponsorblock-models matrix test clean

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

# V3 is intentionally ordered: freeze data -> measure B0 -> train -> fit
# calibration on calibration only -> one-shot final.  The production decoder
# is read from ../app but every generated bridge artifact remains in this tree.
v3-corpus:
	$(PY) -m admodel.v3_corpus build --project-root $(ROOT) --offline

v3-corpus-validate:
	$(PY) -m admodel.v3_corpus validate --project-root $(ROOT) --offline

v3-manifest:
	$(PY) -m admodel.v3_manifest --project-root $(ROOT)
	$(PY) -m admodel.v3_evaluate verify-manifest --manifest $(ROOT)/data/manifests/splits-v3.json

v3-engine-prepare:
	$(PY) -m admodel.v3_engine_bridge prepare --project-root $(ROOT) --partitions test,hard_negative

v3-b0:
	$(PY) -m admodel.v3_engine_bridge all --project-root $(ROOT) \
		--checkpoint models/minilm-aug-v2 --model-version v2 \
		--device "$${ADM_DEVICE:-mps}" --partitions test,hard_negative
	$(PY) -m admodel.v3_evaluate b0 \
		--manifest data/manifests/splits-v3.json \
		--predictions data/generated/v3/v2-prediction-artifact.json \
		--gold data/manifests/v3-gold.json \
		--policy-sha256 "$$(shasum -a 256 ../app/ListenArc/Resources/AdModel/engine-policy.json | awk '{print $$1}')" \
		--output reports/017-b0-v3.json --receipt data/manifests/v3-b0-receipt.json \
		--curve-thresholds 0.50,0.60,0.70,0.80,0.88,0.92,0.96,0.98,0.99

train-v3:
	$(PY) -m admodel.v3_train --project-root $(ROOT) --config configs/minilm-v3.yaml \
		--device "$${ADM_DEVICE:-mps}" --output "$${ADM_CHECKPOINT:-models/minilm-v3}"

calibrate-v3:
	$(PY) -m admodel.v3_engine_bridge infer --project-root $(ROOT) \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v3}" --model-version v3-raw \
		--device "$${ADM_DEVICE:-mps}" --partitions calibration
	$(PY) -m admodel.v3_engine_bridge calibration-rows --project-root $(ROOT) \
		--model-version v3-raw --partitions calibration
	$(PY) -m admodel.v3_calibration \
		--rows data/generated/v3/v3-raw-calibration-rows.json \
		--output models/minilm-v3/calibration.json

eval-v3:
	$(PY) -m admodel.v3_engine_bridge all --project-root $(ROOT) \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v3}" --model-version v3 \
		--calibration "$${ADM_CALIBRATION:-models/minilm-v3/calibration.json}" \
		--device "$${ADM_DEVICE:-mps}" --partitions test,hard_negative
	$(PY) -m admodel.v3_evaluate final \
		--manifest data/manifests/splits-v3.json \
		--predictions data/generated/v3/v3-prediction-artifact.json \
		--gold data/manifests/v3-gold.json --b0 reports/017-b0-v3.json \
		--policy-sha256 "$$(shasum -a 256 ../app/ListenArc/Resources/AdModel/engine-policy.json | awk '{print $$1}')" \
		--calibration-sha256 "$$(shasum -a 256 "$${ADM_CALIBRATION:-models/minilm-v3/calibration.json}" | awk '{print $$1}')" \
		--output reports/018-final-eval-v3.json --receipt data/manifests/v3-final-receipt.json \
		--curve-thresholds 0.50,0.60,0.70,0.80,0.88,0.92,0.96,0.98,0.99 \
		--latency-seconds "$${ADM_LATENCY_SECONDS:?Set ADM_LATENCY_SECONDS to the measured 60-minute latency}" \
		--bundle-bytes "$${ADM_BUNDLE_BYTES:?Set ADM_BUNDLE_BYTES to the measured release bundle size}"

final-report-v3:
	$(PY) -m admodel.v3_final_report --project-root $(ROOT)

release-v3:
	$(PY) -m admodel.v3_release --project-root $(ROOT) \
		--artifact "$${ADM_ARTIFACT:?Set ADM_ARTIFACT to the v3 .mlpackage}" \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v3}" \
		--calibration "$${ADM_CALIBRATION:-models/minilm-v3/calibration.json}" \
		--calibration-ece "$${ADM_CALIBRATION_ECE:?Set ADM_CALIBRATION_ECE to untouched-test ECE}" \
		--parity "$${ADM_PARITY:?Set ADM_PARITY to the measured parity report}" \
		--benchmark "$${ADM_BENCHMARK:?Set ADM_BENCHMARK to the measured device benchmark}" \
		--sample "$${ADM_SAMPLE:?Set ADM_SAMPLE to the calibrated line-probability sample}" \
		--evaluation reports/018-final-eval-v3.json --output releases/adclassifier-v3

# V4 is clean-room training on every unique URL in the manually curated list.
# Parity and benchmark establish runtime readiness; they are not held-out
# quality evidence because the user intentionally assigned every video to train.
train-v4:
	$(PY) -m admodel.v4_train --project-root $(ROOT) --config configs/minilm-v4.yaml \
		--device "$${ADM_DEVICE:-mps}" --output "$${ADM_CHECKPOINT:-models/minilm-v4}"

export-v4:
	$(PY) export/export_coreml.py --project-root $(ROOT) --model minilm \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v4}" \
		--output "$${ADM_ARTIFACT:-models/minilm-v4/AdClassifier.mlpackage}"

parity-v4:
	$(PY) -m admodel.v4_runtime parity --project-root $(ROOT) \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v4}" \
		--artifact "$${ADM_ARTIFACT:-models/minilm-v4/AdClassifier.mlpackage}"

bench-v4:
	$(PY) -m admodel.v4_runtime benchmark --project-root $(ROOT) \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v4}" \
		--artifact "$${ADM_ARTIFACT:-models/minilm-v4/AdClassifier.mlpackage}"

eval-v4-shared:
	$(PY) -m admodel.v3_engine_bridge all --project-root $(ROOT) \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v4}" --model-version v4 \
		--device "$${ADM_DEVICE:-mps}" --partitions test,hard_negative
	$(PY) -m admodel.v4_evaluate --project-root $(ROOT) \
		--latency-seconds "$${ADM_LATENCY_SECONDS:?Set the measured V4 60-minute latency}" \
		--bundle-bytes "$${ADM_BUNDLE_BYTES:?Set the measured V4 artifact size}"

release-v4:
	$(PY) -m admodel.v4_runtime release --project-root $(ROOT) \
		--checkpoint "$${ADM_CHECKPOINT:-models/minilm-v4}" \
		--artifact "$${ADM_ARTIFACT:-models/minilm-v4/AdClassifier.mlpackage}" \
		--output "$${ADM_RELEASE:-releases/adclassifier-v4}"

validate-release-v4:
	$(PY) -m admodel.v4_runtime validate-release --project-root $(ROOT) \
		--output "$${ADM_RELEASE:-releases/adclassifier-v4}"

benchmark-sponsorblock-models:
	$(PY) -m admodel.sponsorblock_benchmark --project-root $(ROOT)

matrix:
	PYTHONDONTWRITEBYTECODE=1 $(PY) ../benchmarks/matrix/run_matrix.py all --device "$${ADM_DEVICE:-mps}"
	PYTHONDONTWRITEBYTECODE=1 $(PY) -m pytest ../benchmarks/matrix/test_matrix.py

test:
	$(PY) -m pytest

clean:
	rm -rf .pytest_cache .venv
