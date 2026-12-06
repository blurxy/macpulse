# MacPulse verification on Apple M2 Pro

Measured on 6 December 2026, macOS 27.3 beta (26C5056a), 16 GB RAM, Swift 6.4.2 and macmon 0.12.2. Tests and workloads ran with an ordinary user account. The bundled executable launched the installed macmon as a child. Proof runs used separate temporary support directories.

## Build and tests

`scripts/bundle.sh` ran `swift build -c release` and produced `build/MacPulse.app`. `codesign --verify --strict` passed, and the bundle's `LSUIElement` was `true`. `swift test` completed with these XCTest results. SwiftPM cache, configuration and security paths were directed into the worktree. macmon and the app ran outside the tool sandbox because it blocked the sensor subscription.

```text
Build complete! (5.63 sec)
Test Suite 'All tests' passed
Executed 7 tests, with 0 failures (0 unexpected)
```

## Closed-menu CPU and child shutdown

The release bundle ran for **605.031 seconds** with its dropdown closed, the default four-second macmon interval and 45-second model scan. It used a temporary support directory and the default heat thresholds. Two `ps -o time=` readings measured the app and its continuously running child.

| Process | PID | CPU before | CPU after | CPU seconds | Share of one core |
| --- | ---: | --- | --- | ---: | ---: |
| MacPulse | 10658 | 0:00.27 | 0:02.26 | 1.99 | 0.329% |
| macmon | 10661 | 0:00.10 | 0:00.96 | 0.86 | 0.142% |
| **Combined** | | | | **2.85** | **0.471%** |

Before quitting, `pgrep -P 10658 -x macmon` returned **10661**. After the app handled quit, the same lookup returned no PID, and `pgrep -x macmon` showed that PID had exited. The live model run also verified that its child (PID 9347) disappeared when MacPulse quit.

## Per-process source comparison

Benchmarked macmon 0.12.2 with `serve --host 127.0.0.1 --port <free port> --processes ""`. The full query preserved CPU-only and GPU-only contenders for the rankings. A client fetched `/json` once per interval, and `/metrics` confirmed the six process series. CPU values below are from `ps -o time=`.

| Poll | Wall | macmon CPU before → after | macmon CPU | JSON client CPU |
| --- | ---: | --- | ---: | ---: |
| 2 s | 110.286 s | 0:00.17 → 0:00.77 | 0.60 s (0.54%) | 0.053 s |
| 4 s | 112.154 s | 0:00.15 → 0:00.46 | 0.31 s (0.28%) | 0.035 s |

In a live scrape, the leading GPU process exported 15.48% GPU utilization and accounted for 74.53% of exported GPU watts. The process export has no raw GPU-time counter. The watts ratio also depends on a usable GPU power estimate. Process metrics describe the completed poll. MacPulse keeps its raw per-client GPU deltas and a heat-triggered libproc snapshot so the model share and independently timed crossing window remain available at a 4-second sensor interval. [macmon process export](https://github.com/vladkens/macmon/pull/149) · [GPU power share](https://github.com/vladkens/macmon/pull/150)

## Live model

Started the Python interpreter selected by `python.llm` with `HF_HUB_OFFLINE=1` and `-m mlx_lm server --model mlx-community/Qwen3-1.7B-4bit --host 127.0.0.1 --port <free port>`. The immediate `ps` check found no other model job. Four completion requests returned 256 tokens each on the final pass. The test server was stopped after obtaining the model evidence.

The actual status item dropdown was opened and captured with `screencapture -l`. It showed PID 9758, 899.7 MB resident memory, 34.0% GPU share, and 4 seconds of uptime. The later menu dump recorded the same process under a different activity window. [Live dropdown screenshot](model-menu.png)

```text
mlx-community/Qwen3-1.7B-4bit
  python3.12 (9758)    688.3 MB    GPU share 93.7%    up 12s
```

A separate load-free process mapped a synthetic file inside a Hugging Face cache directory, closed the original descriptor and stayed alive. The live menu showed `example/mapped-probe` for that exact PID.

Loopback integration smoke tests used synthetic server responses tied to the actual probe process IDs. Ollama’s `/api/ps` supplied `loaded-probe:latest` for a runner without a matching manifest. An MLX `/v1/models` response confirmed `example/confirmed` from two mapped model paths when argv had no model.

## Real heat event

Ran `macmon stress cpu -w 8 -d 24` while the cached MLX server was the only LLM workload. On the final build, the default 30 W threshold triggered at **2:07:55 a.m. Eastern** on a **36.0 W** reading. The peak reached **68.7 W** and **91.2 °C CPU**. Over the 2.08-second process window, the CPU stress process (PID 9814) led CPU and energy. The model server led GPU share. The run used the default thresholds and cooldown.

This excerpt preserves the event's timestamps, crossing and peak. The source JSON Lines entry contains the full history array and the five measured leaders in each category when available. The excerpt rounds leader values and shortens process labels outside the proof.

```json
{
  "start": "2026-12-06T07:07:55Z",
  "end": "2026-12-06T07:08:19Z",
  "ended": false,
  "crossings": {
    "powerW": 35.977444,
    "thermal": 0
  },
  "peak": {
    "cpuC": 91.20385,
    "gpuC": 80.751839,
    "powerW": 68.732719,
    "thermal": 0
  },
  "leaders": {
    "windowSeconds": 2.078,
    "cpu": [
      {
        "name": "macmon",
        "pid": 9814,
        "value": 436.17
      },
      {
        "name": "[other process]",
        "pid": 2943,
        "value": 65.75
      }
    ],
    "gpu": [
      {
        "name": "python3.12",
        "pid": 9758,
        "value": 63.53
      },
      {
        "name": "[other process]",
        "pid": 6972,
        "value": 15.16
      }
    ],
    "energy": [
      {
        "name": "macmon",
        "pid": 9814,
        "value": 8.38
      },
      {
        "name": "[other process]",
        "pid": 2943,
        "value": 1.7
      }
    ],
    "energyUnavailable": 4
  },
  "historySampleCount": 2
}
```

The heat submenu showed the first three entries per ranking. The displayed duration was the observed interval before the app quit. The event was ongoing at quit.

```text
Heat log
Dec 6, 2026 at 2:07:55 AM  ·  power 36.0 W
  Peak CPU 91 °C · GPU 81 °C · power 69 W · thermal nominal  ·  23s, ongoing when last sampled
  Peak   CPU 91 °C · GPU 81 °C · power 69 W · thermal nominal
  Duration   23s, ongoing when last sampled
  CPU
  macmon (9814)  ·  436.2%
  [other process] (2943)  ·  65.8%
  python3.12 (9758)  ·  38.8%
  GPU share
  python3.12 (9758)  ·  63.5%
  [other process] (6972)  ·  15.2%
  [other process] (428)  ·  10.7%
  Energy
  macmon (9814)  ·  8.38 W
  [other process] (2943)  ·  1.70 W
  [other process] (67466)  ·  1.14 W
  Energy unknown for 4 processes
```

A separate event during the earlier closed-menu run stored **76 samples** from `2026-12-06T06:57:17Z` to `2026-12-06T07:02:17Z`, a full five minutes of lead-up. After cooldown, the entry marked the event ended and recorded `2026-12-06T07:03:33Z` as its first cool sample.

The initial macmon sample was about **9.2 W**, at **42.7 °C CPU** and **43.9 °C GPU**. The test load crossed 30 W promptly and climbed much higher. These readings support keeping **30 W** as the early load trigger and **90 °C** for a temperature crossing. The OS reported nominal thermal state in these load tests. Serious remains an independent trigger.
