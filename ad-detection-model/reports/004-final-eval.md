# W7 final gold evaluation

| Run | CPR | Ad removal | Block misses | Blocks | False alarms | Boundary p50 start/end |
|---|---:|---:|---:|---:|---:|---:|
| fused | 1.0000 | 1.0000 | 0 | 13/13 | 0 | 0.0000 / 0.0000 |
| lexical | 1.0000 | 1.0000 | 0 | 13/13 | 0 | 0.0000 / 0.0000 |
| model | 1.0000 | 0.0000 | 13 | 0/13 | 0 | — / — |

Frozen dev threshold: `0.99`.

```json
[
  {
    "threshold": 0.5,
    "falseAlarmBlocks": 34,
    "blockMisses": 1
  },
  {
    "threshold": 0.51,
    "falseAlarmBlocks": 34,
    "blockMisses": 1
  },
  {
    "threshold": 0.52,
    "falseAlarmBlocks": 32,
    "blockMisses": 1
  },
  {
    "threshold": 0.53,
    "falseAlarmBlocks": 32,
    "blockMisses": 1
  },
  {
    "threshold": 0.54,
    "falseAlarmBlocks": 32,
    "blockMisses": 1
  },
  {
    "threshold": 0.55,
    "falseAlarmBlocks": 31,
    "blockMisses": 1
  },
  {
    "threshold": 0.56,
    "falseAlarmBlocks": 31,
    "blockMisses": 1
  },
  {
    "threshold": 0.57,
    "falseAlarmBlocks": 31,
    "blockMisses": 1
  },
  {
    "threshold": 0.58,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.59,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.6,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.61,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.62,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.63,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.64,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.65,
    "falseAlarmBlocks": 30,
    "blockMisses": 1
  },
  {
    "threshold": 0.66,
    "falseAlarmBlocks": 29,
    "blockMisses": 1
  },
  {
    "threshold": 0.67,
    "falseAlarmBlocks": 28,
    "blockMisses": 1
  },
  {
    "threshold": 0.68,
    "falseAlarmBlocks": 28,
    "blockMisses": 1
  },
  {
    "threshold": 0.69,
    "falseAlarmBlocks": 28,
    "blockMisses": 1
  },
  {
    "threshold": 0.7,
    "falseAlarmBlocks": 27,
    "blockMisses": 1
  },
  {
    "threshold": 0.71,
    "falseAlarmBlocks": 27,
    "blockMisses": 1
  },
  {
    "threshold": 0.72,
    "falseAlarmBlocks": 27,
    "blockMisses": 1
  },
  {
    "threshold": 0.73,
    "falseAlarmBlocks": 26,
    "blockMisses": 1
  },
  {
    "threshold": 0.74,
    "falseAlarmBlocks": 25,
    "blockMisses": 1
  },
  {
    "threshold": 0.75,
    "falseAlarmBlocks": 25,
    "blockMisses": 1
  },
  {
    "threshold": 0.76,
    "falseAlarmBlocks": 24,
    "blockMisses": 1
  },
  {
    "threshold": 0.77,
    "falseAlarmBlocks": 23,
    "blockMisses": 1
  },
  {
    "threshold": 0.78,
    "falseAlarmBlocks": 23,
    "blockMisses": 1
  },
  {
    "threshold": 0.79,
    "falseAlarmBlocks": 23,
    "blockMisses": 1
  },
  {
    "threshold": 0.8,
    "falseAlarmBlocks": 23,
    "blockMisses": 1
  },
  {
    "threshold": 0.81,
    "falseAlarmBlocks": 22,
    "blockMisses": 1
  },
  {
    "threshold": 0.82,
    "falseAlarmBlocks": 22,
    "blockMisses": 1
  },
  {
    "threshold": 0.83,
    "falseAlarmBlocks": 20,
    "blockMisses": 1
  },
  {
    "threshold": 0.84,
    "falseAlarmBlocks": 20,
    "blockMisses": 1
  },
  {
    "threshold": 0.85,
    "falseAlarmBlocks": 20,
    "blockMisses": 1
  },
  {
    "threshold": 0.86,
    "falseAlarmBlocks": 20,
    "blockMisses": 1
  },
  {
    "threshold": 0.87,
    "falseAlarmBlocks": 19,
    "blockMisses": 1
  },
  {
    "threshold": 0.88,
    "falseAlarmBlocks": 19,
    "blockMisses": 1
  },
  {
    "threshold": 0.89,
    "falseAlarmBlocks": 18,
    "blockMisses": 1
  },
  {
    "threshold": 0.9,
    "falseAlarmBlocks": 17,
    "blockMisses": 1
  },
  {
    "threshold": 0.91,
    "falseAlarmBlocks": 16,
    "blockMisses": 1
  },
  {
    "threshold": 0.92,
    "falseAlarmBlocks": 16,
    "blockMisses": 1
  },
  {
    "threshold": 0.93,
    "falseAlarmBlocks": 15,
    "blockMisses": 1
  },
  {
    "threshold": 0.94,
    "falseAlarmBlocks": 13,
    "blockMisses": 1
  },
  {
    "threshold": 0.95,
    "falseAlarmBlocks": 10,
    "blockMisses": 1
  },
  {
    "threshold": 0.96,
    "falseAlarmBlocks": 9,
    "blockMisses": 1
  },
  {
    "threshold": 0.97,
    "falseAlarmBlocks": 5,
    "blockMisses": 1
  },
  {
    "threshold": 0.98,
    "falseAlarmBlocks": 4,
    "blockMisses": 1
  },
  {
    "threshold": 0.99,
    "falseAlarmBlocks": 3,
    "blockMisses": 1
  }
]
```
