# W7 final report v2

## Verdict

**FAIL — no v2 release was assembled.**

The model is not permitted to ship until the novel-block and safety gates pass. The threshold was not raised to hide false alarms, and fused lexical numbers are not used as evidence of learned recall.

Failed criteria: `w3W4CorpusGateNotRun, w5TrainingNotRun, w6EvaluationNotRun, w7ReleaseNotPermitted`.

## τ curve

| τ | Fused false alarms | Novel-block recall | Fused CPR |
|---:|---:|---:|---:|

## Corpus/training evidence

```json
{
  "corpus": {
    "status": "missing"
  },
  "training": {
    "status": "missing"
  }
}
```

## Labeling status

```json
{
  "labeledSilverEpisodes": 3,
  "remainingSilverEpisodes": 96,
  "silverEpisodes": 99,
  "silverLabelStats": {
    "adFreeEpisodes": 0,
    "adFreeRate": 0.0,
    "announced": {
      "false": 0,
      "true": 15
    },
    "blocks": 15,
    "episodes": 3,
    "foundInPass": {
      "A": 15,
      "B": 0
    },
    "passBFindings": 0
  }
}
```

W6 was not run because the lexical-blind manual corpus has not yet reached the W3/W4 gate. No threshold was selected and no v2 release is eligible.
