# W7 final report v2

## Verdict

**FAIL — no v2 release was assembled.**

The model is not permitted to ship until the novel-block and safety gates pass. The threshold was not raised to hide false alarms, and fused lexical numbers are not used as evidence of learned recall.

Failed criteria: `fusedCprDev, goldCpr, zeroFusedFalseAlarmsDev`.

## Which failures are the model's

Scored with the model fully disabled, the lexical detector alone already produces **5 false-alarm blocks** on the dev set and a content-preservation rate of **0.9959**.

Because fusion is a union that can never shrink a lexical block, both `zeroFusedFalseAlarmsDev` (requires 0) and `fusedCprDev` (requires >= 0.999) are **unreachable at any threshold**, with or without a model.

At the reported threshold the fused system has **5** false-alarm blocks, so the count attributable to the model is **0**.

## τ curve

| τ | Fused false alarms | Novel-block recall | Fused CPR |
|---:|---:|---:|---:|
| 0.5 | 19 | 0.8793103448275862 | 0.9752 |
| 0.51 | 19 | 0.8793103448275862 | 0.9752 |
| 0.52 | 19 | 0.8793103448275862 | 0.9755 |
| 0.53 | 19 | 0.8793103448275862 | 0.9757 |
| 0.54 | 19 | 0.8793103448275862 | 0.9759 |
| 0.55 | 18 | 0.8793103448275862 | 0.9767 |
| 0.56 | 18 | 0.8793103448275862 | 0.9767 |
| 0.57 | 18 | 0.8793103448275862 | 0.9767 |
| 0.58 | 16 | 0.8793103448275862 | 0.9773 |
| 0.59 | 16 | 0.8793103448275862 | 0.9775 |
| 0.6 | 16 | 0.8793103448275862 | 0.9775 |
| 0.61 | 15 | 0.8793103448275862 | 0.9786 |
| 0.62 | 15 | 0.8793103448275862 | 0.9797 |
| 0.63 | 15 | 0.8793103448275862 | 0.9797 |
| 0.64 | 15 | 0.8793103448275862 | 0.9798 |
| 0.65 | 15 | 0.8793103448275862 | 0.9808 |
| 0.66 | 14 | 0.8793103448275862 | 0.9811 |
| 0.67 | 14 | 0.8793103448275862 | 0.9815 |
| 0.68 | 15 | 0.8793103448275862 | 0.9818 |
| 0.69 | 15 | 0.8793103448275862 | 0.982 |
| 0.7 | 15 | 0.8793103448275862 | 0.9824 |
| 0.71 | 16 | 0.8793103448275862 | 0.9834 |
| 0.72 | 16 | 0.8793103448275862 | 0.9848 |
| 0.73 | 14 | 0.8793103448275862 | 0.9854 |
| 0.74 | 15 | 0.8620689655172413 | 0.986 |
| 0.75 | 12 | 0.8448275862068966 | 0.9867 |
| 0.76 | 11 | 0.8448275862068966 | 0.987 |
| 0.77 | 10 | 0.8275862068965517 | 0.9875 |
| 0.78 | 9 | 0.8275862068965517 | 0.9876 |
| 0.79 | 9 | 0.8275862068965517 | 0.9878 |
| 0.8 | 9 | 0.8275862068965517 | 0.9879 |
| 0.81 | 8 | 0.8275862068965517 | 0.9883 |
| 0.82 | 8 | 0.8275862068965517 | 0.9886 |
| 0.83 | 9 | 0.8103448275862069 | 0.9888 |
| 0.84 | 8 | 0.8103448275862069 | 0.9893 |
| 0.85 | 8 | 0.8103448275862069 | 0.9893 |
| 0.86 | 8 | 0.8103448275862069 | 0.9895 |
| 0.87 | 8 | 0.7758620689655172 | 0.9903 |
| 0.88 | 7 | 0.7413793103448276 | 0.9907 |
| 0.89 | 7 | 0.7241379310344828 | 0.991 |
| 0.9 | 7 | 0.7241379310344828 | 0.9918 |
| 0.91 | 7 | 0.7068965517241379 | 0.9933 |
| 0.92 | 7 | 0.6896551724137931 | 0.9934 |
| 0.93 | 6 | 0.6724137931034483 | 0.9937 |
| 0.94 | 6 | 0.6724137931034483 | 0.9942 |
| 0.95 | 6 | 0.6551724137931034 | 0.9944 |
| 0.96 | 5 | 0.6206896551724138 | 0.9947 |
| 0.97 | 5 | 0.603448275862069 | 0.9949 |
| 0.98 | 5 | 0.5344827586206896 | 0.9953 |
| 0.99 | 5 | 0.3275862068965517 | 0.9959 |

## Corpus/training evidence

```json
{
  "corpus": {
    "consistency": {
      "bar": 0.85,
      "episodes": [
        {
          "f1": 1.0,
          "leftBlocks": 4,
          "matches": [
            {
              "iou": 1.0,
              "leftIndex": 0,
              "rightIndex": 0
            },
            {
              "iou": 1.0,
              "leftIndex": 1,
              "rightIndex": 1
            },
            {
              "iou": 1.0,
              "leftIndex": 2,
              "rightIndex": 2
            },
            {
              "iou": 1.0,
              "leftIndex": 3,
              "rightIndex": 3
            }
          ],
          "precision": 1.0,
          "recall": 1.0,
          "rightBlocks": 4,
          "slug": "r010-morbid-1379959217"
        },
        {
          "f1": 0.9333333333333333,
          "leftBlocks": 7,
          "matches": [
            {
              "iou": 1.0,
              "leftIndex": 0,
              "rightIndex": 0
            },
            {
              "iou": 1.0,
              "leftIndex": 1,
              "rightIndex": 1
            },
            {
              "iou": 1.0,
              "leftIndex": 2,
              "rightIndex": 3
            },
            {
              "iou": 1.0,
              "leftIndex": 3,
              "rightIndex": 4
            },
            {
              "iou": 1.0,
              "leftIndex": 4,
              "rightIndex": 5
            },
            {
              "iou": 1.0,
              "leftIndex": 5,
              "rightIndex": 6
            },
            {
              "iou": 1.0,
              "leftIndex": 6,
              "rightIndex": 7
            }
          ],
          "precision": 1.0,
          "recall": 0.875,
          "rightBlocks": 8,
          "slug": "r034-the-shawn-ryan-show-1492492083"
        },
        {
          "f1": 0.7692307692307692,
          "leftBlocks": 6,
          "matches": [
            {
              "iou": 1.0,
              "leftIndex": 0,
              "rightIndex": 0
            },
            {
              "iou": 0.531529,
              "leftIndex": 1,
              "rightIndex": 1
            },
            {
              "iou": 1.0,
              "leftIndex": 2,
              "rightIndex": 2
            },
            {
              "iou": 1.0,
              "leftIndex": 3,
              "rightIndex": 3
            },
            {
              "iou": 1.0,
              "leftIndex": 5,
              "rightIndex": 6
            }
          ],
          "precision": 0.8333333333333334,
          "recall": 0.7142857142857143,
          "rightBlocks": 7,
          "slug": "r062-fantasy-footballers-fantasy-football-podcast-917453719"
        },
        {
          "f1": 1.0,
          "leftBlocks": 4,
          "matches": [
            {
              "iou": 1.0,
              "leftIndex": 0,
              "rightIndex": 0
            },
            {
              "iou": 1.0,
              "leftIndex": 1,
              "rightIndex": 1
            },
            {
              "iou": 1.0,
              "leftIndex": 2,
              "rightIndex": 2
            },
            {
              "iou": 0.942185,
              "leftIndex": 3,
              "rightIndex": 3
            }
          ],
          "precision": 1.0,
          "recall": 1.0,
          "rightBlocks": 4,
          "slug": "r074-morning-wire-1576594336"
        },
        {
          "f1": 0.888888888888889,
          "leftBlocks": 4,
          "matches": [
            {
              "iou": 1.0,
              "leftIndex": 0,
              "rightIndex": 0
            },
            {
              "iou": 1.0,
              "leftIndex": 1,
              "rightIndex": 1
            },
            {
              "iou": 1.0,
              "leftIndex": 2,
              "rightIndex": 2
            },
            {
              "iou": 0.686117,
              "leftIndex": 3,
              "rightIndex": 3
            }
          ],
          "precision": 1.0,
          "recall": 0.8,
          "rightBlocks": 5,
          "slug": "r092-double-coverage-podcast-1837044678"
        }
      ],
      "f1": 0.9056603773584904,
      "firstLabels": "ad-detection-model/data/manifests/labels-v2.json",
      "pass": true,
      "precision": 0.96,
      "recall": 0.8571428571428571,
      "relabelLabels": "ad-detection-model/data/manifests/labels-v2-relabel.json",
      "sampleCount": 5,
      "sampleSlugs": [
        "r010-morbid-1379959217",
        "r034-the-shawn-ryan-show-1492492083",
        "r062-fantasy-footballers-fantasy-football-podcast-917453719",
        "r074-morning-wire-1576594336",
        "r092-double-coverage-podcast-1837044678"
      ],
      "schemaVersion": 2,
      "seed": 42
    },
    "gate": {
      "adFreeEpisodes": 9,
      "adFreeRate": 0.09090909090909091,
      "blocks": 320,
      "boundaryDisagreementBlocks": 86,
      "checks": {
        "adFreeRate": true,
        "episodeCount": true,
        "novelPerEpisode": true,
        "novelShare": true,
        "unannouncedShare": true
      },
      "episodes": 99,
      "novelBlocks": 215,
      "novelPerEpisode": 2.1717171717171717,
      "novelShare": 0.671875,
      "pass": true,
      "passBBlocks": 20,
      "strictNovelBlocks": 129,
      "strictNovelShare": 0.403125,
      "thresholds": {
        "adFreeRate": 0.1,
        "episodes": 30,
        "novelPerEpisode": 0.5,
        "novelShare": 0.3,
        "unannouncedShare": 0.05
      },
      "unannouncedBlocks": 30,
      "unannouncedShare": 0.09375
    },
    "labelStats": {
      "adFreeEpisodes": 9,
      "adFreeRate": 0.09090909090909091,
      "announced": {
        "false": 30,
        "true": 290
      },
      "blocks": 320,
      "episodes": 99,
      "foundInPass": {
        "A": 300,
        "B": 20
      },
      "passBFindings": 20
    },
    "labelsCover99Silver": true,
    "noveltyCovers99Silver": true,
    "pass": true,
    "schemaVersion": 2,
    "splits": {
      "devShows": 18,
      "testEpisodes": 4,
      "trainShows": 81
    },
    "stage": "W4 corpus-v2"
  },
  "training": {
    "device": "mps",
    "pass": true,
    "recipe": {
      "base": "microsoft/MiniLM-L12-H384-uncased",
      "batch": "16 x accumulation 2",
      "epochs": 3,
      "learningRate": 3e-05,
      "precision": "fp32",
      "seed": 42,
      "strideTokens": 256,
      "weightedCrossEntropy": "inverse-frequency class weights capped at 5.0",
      "windowTokens": 512
    },
    "runs": {
      "minilm-aug-v2": {
        "checkpoint": "ad-detection-model/models/minilm-aug-v2",
        "devAdTokenF1": 0.8403005238757083,
        "novelBlockShare": 0.6382113821138211,
        "payload": {
          "classWeights": [
            0.5334218127654563,
            5.0
          ],
          "config": {
            "augment": true,
            "base": "microsoft/MiniLM-L12-H384-uncased",
            "classWeightCap": 5.0,
            "epochs": 3,
            "fp32": true,
            "gradientAccumulation": 2,
            "labelsManifest": "data/manifests/labels-v2.json",
            "learningRate": 3e-05,
            "name": "minilm-aug-v2",
            "noveltyManifest": "data/manifests/novelty-v2.json",
            "perDeviceBatch": 16,
            "seed": 42,
            "splitsManifest": "data/manifests/splits-v2.json",
            "strideTokens": 256,
            "v2": true,
            "warmupRatio": 0.06,
            "weightDecay": 0.01,
            "windowTokens": 512
          },
          "dataContract": "v2",
          "devWindows": 1061,
          "distillation": {
            "alpha": 0.5,
            "enabled": false,
            "temperature": 2.0
          },
          "labelsManifest": "ad-detection-model/data/manifests/labels-v2.json",
          "metrics": {
            "best_epoch": 1.0,
            "eval_loss": 0.15590748542558347,
            "eval_token_f1_ad": 0.8403005238757083,
            "global_steps": 423.0,
            "optimizer": "adafactor",
            "runtimeBatchSize": 16.0,
            "runtimeGradientAccumulation": 2.0,
            "train_loss": 0.08469750518410125
          },
          "splitsManifest": "ad-detection-model/data/manifests/splits-v2.json",
          "trainWindows": 4495,
          "trainingDataStats": {
            "negativeTokens": 2088621,
            "novelBlockShare": 0.6382113821138211,
            "positiveTokenRate": 0.06265550445375527,
            "positiveTokens": 139611,
            "tokens": 2228232,
            "trainingNovelBlocks": 157,
            "trainingPositiveBlocks": 246,
            "windows": 4495
          }
        },
        "positiveTokenRate": 0.06265550445375527,
        "status": "complete"
      },
      "minilm-v2": {
        "checkpoint": "ad-detection-model/models/minilm-v2",
        "devAdTokenF1": 0.8315546137545752,
        "novelBlockShare": 0.6382113821138211,
        "payload": {
          "classWeights": [
            0.5334233275294176,
            5.0
          ],
          "config": {
            "augment": false,
            "base": "microsoft/MiniLM-L12-H384-uncased",
            "classWeightCap": 5.0,
            "epochs": 3,
            "fp32": true,
            "gradientAccumulation": 2,
            "labelsManifest": "data/manifests/labels-v2.json",
            "learningRate": 3e-05,
            "name": "minilm-v2",
            "noveltyManifest": "data/manifests/novelty-v2.json",
            "perDeviceBatch": 16,
            "seed": 42,
            "splitsManifest": "data/manifests/splits-v2.json",
            "strideTokens": 256,
            "v2": true,
            "warmupRatio": 0.06,
            "weightDecay": 0.01,
            "windowTokens": 512
          },
          "dataContract": "v2",
          "devWindows": 1061,
          "distillation": {
            "alpha": 0.5,
            "enabled": false,
            "temperature": 2.0
          },
          "labelsManifest": "ad-detection-model/data/manifests/labels-v2.json",
          "metrics": {
            "best_epoch": 2.0,
            "eval_loss": 0.16918652338573514,
            "eval_token_f1_ad": 0.8315546137545752,
            "global_steps": 423.0,
            "optimizer": "adafactor",
            "runtimeBatchSize": 16.0,
            "runtimeGradientAccumulation": 2.0,
            "train_loss": 0.0841008439323211
          },
          "splitsManifest": "ad-detection-model/data/manifests/splits-v2.json",
          "trainWindows": 4498,
          "trainingDataStats": {
            "negativeTokens": 2089394,
            "novelBlockShare": 0.6382113821138211,
            "positiveTokenRate": 0.06265816623397365,
            "positiveTokens": 139669,
            "tokens": 2229063,
            "trainingNovelBlocks": 157,
            "trainingPositiveBlocks": 246,
            "windows": 4498
          }
        },
        "positiveTokenRate": 0.06265816623397365,
        "status": "complete"
      }
    },
    "schemaVersion": 2,
    "stage": "W5 training-v2"
  }
}
```

## Labeling status

```json
{
  "labeledSilverEpisodes": 99,
  "remainingSilverEpisodes": 0,
  "silverEpisodes": 99,
  "silverLabelStats": {
    "adFreeEpisodes": 9,
    "adFreeRate": 0.09090909090909091,
    "announced": {
      "false": 30,
      "true": 290
    },
    "blocks": 320,
    "episodes": 99,
    "foundInPass": {
      "A": 300,
      "B": 20
    },
    "passBFindings": 20
  }
}
```
