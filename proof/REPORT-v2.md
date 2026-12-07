# MacPulse v2 verification

Verification ran on an Apple M2 Pro, 16 GB, macOS 27.3 beta (26C5056a), Swift 6.4.2, macmon 0.12.2. The bundle ran as arm64. Launches used `open -n build/MacPulse.app --args --data-directory <temporary directory>` from the worktree. After verification, the isolated MacPulse and macmon child exited and the temporary data directories were removed.

## Builds and tests

| Stage | Build evidence | Test evidence |
| --- | --- | --- |
| 1 · Live dashboard and settings, commit `4cca6d1` | Release bundle built and signed | 12 XCTest cases passed |
| 2 · History and replay | Release bundle built, `codesign --verify --strict` passed | 18 XCTest cases passed |

SwiftPM caches were directed into the worktree. The desktop session was needed for Launch Services, WindowServer captures and sensor access. The release retry reused the compiled binary after the Swift toolchain returned a transient `other(28)` during the bundle script's build-path query.

Tests cover Fahrenheit conversion, model-runtime classification, power allocation, cause wording, duration and gap handling, prior config files, minute aggregation and duplicate-minute merging, retention and byte caps, legacy event decoding, estimated trigger counts, weekly time boundaries, and CSV escaping.

## CPU and footprint

Each row uses two `ps -o time=` readings from the same process and wall time from a monotonic clock. All windows stayed closed in the first run. The live panel stayed open in the two open runs. The host had other active work. The CPU columns count only the isolated MacPulse and its macmon child.

| State | Wall time | Process and PID | CPU before | CPU after | CPU delta | One-core share |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| Closed | 605.045 s | MacPulse (74099) | 0:01.78 | 0:05.37 | 3.59 s | 0.593% |
| Closed | 605.045 s | macmon (74106) | 0:00.63 | 0:01.95 | 1.32 s | 0.218% |
| Open, first pass | 125.178 s | MacPulse (74099) | 0:06.13 | 0:11.15 | 5.02 s | 4.010% |
| Open, first pass | 125.178 s | macmon (92829) | 0:00.16 | 0:01.08 | 0.92 s | 0.735% |
| Open, fitted panel | 125.014 s | MacPulse (4156) | 0:00.97 | 0:06.11 | 5.14 s | 4.112% |
| Open, fitted panel | 125.014 s | macmon (4614) | 0:00.15 | 0:01.07 | 0.92 s | 0.736% |

**Combined CPU was 0.81% closed and 4.85% open with the fitted panel.** The first open run measured 4.75%. The closed sampler used 4 seconds. The open sampler used 1 second, with process deltas every 2 seconds. The panel fitting pass kept the closed sampling path and repeated the changed open path.

| `footprint <pid>` | Before opening | While open | 30 seconds after closing |
| --- | ---: | ---: | ---: |
| First pass | 16 MB | 35 MB | 30 MB |
| Fitted panel | 14 MB | 34 MB | 29 MB |

The fitted panel released 5 MB within 30 seconds. The process still held 15 MB above its pre-panel footprint. The diagnostic state confirmed the popover closed and the sampler returned to four seconds. A snapshot of the minute store during the first run held 10 distinct observed minutes in 1,084 bytes.

## Live model and heat

The ordinary-user MLX server loaded the cached `mlx-community/Qwen3-1.7B-4bit` weights with `HF_HUB_OFFLINE=1`. It bound to loopback and was the only detected model job. Checks before the CPU stress run and during capture found no competing model process. The live panel displayed the model name, runtime, resident memory and measured GPU share.

Background power had already crossed the default 40 W trigger. The scratch run used a **55 W trigger** to separate the controlled event from that activity. Recent ambient minute peaks reached 48.9 W. The 85°C and Serious triggers remained configured. Each run used an 8-worker, 28-second `macmon stress cpu` workload while the test model served local requests.

| Run | UTC event start | Timing of crossing | Crossing | Peak power | Peak CPU / GPU | Model GPU share near peak | Generated tokens |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| Stress crossing shown in replay | 2026-12-07T01:07:35Z | 1.54 s after stress started | 57.9 W | 67.8 W | 82.4°C / 73.6°C | 99.9% | 2,048 |
| Fitted panel captures | 2026-12-07T01:14:29Z | 9.31 s before stress started | 58.1 W | 58.7 W | 82.8°C / 71.5°C | 84.6% | 3,072 |

Both events ended and saved their peak snapshots. The first event ended at `2026-12-07T01:08:05Z`. Its replay contains 17 recorded points before timestamp deduplication and shows the model in the derived cause and in the process list. The repeat event began during model generation, then overlapped the CPU stress run. The panel and replay attributed GPU activity to the model, while a separate Python process led recorded CPU activity near the peak on the first run.

## Captures

| Surface | Proof |
| --- | --- |
| Menu bar pill | [Normal](v2/pill-normal.png) · [Hot](v2/pill-hot.png) |
| Panel | [Light](v2/panel-light.png) · [Dark](v2/panel-dark.png) · [Live model](v2/panel-live-model.png) · [Hot with model](v2/panel-hot.png) |
| Settings | [General](v2/settings-general.png) · [Heat triggers](v2/settings-triggers.png) · [Models](v2/settings-models.png) · [History](v2/settings-history.png) |
| Heat replay | [Event and process snapshot](v2/heat-replay.png) |
| Weekly calendar | [Calendar and hot hours](v2/weekly-calendar.png) |

The shell's `screencapture -l` returned `could not create image from window`. The bounded `-R` capture also failed. The fallback captured this test instance's AppKit views at their actual backing scale, before closing the windows. The transparent normal pill is composited onto a neutral dark backing to preserve contrast. The data and UI are from the running app.

The run matched the order and structure of the [panel reference](../design/fable-0.png), [settings and replay reference](../design/fable-1.png), and [weekly calendar reference](../design/fable-2.png). The native materials and controls use macOS colors. The day strip uses neutral track for missing data, and replay draws recorded moments only. The weekly calendar lists real process and event durations beside the hour grid. MacPulse uses the native macOS notification banner and supplies the heat reading, the leading process attribution, and the action that opens replay.

The isolated run recorded notification authorization as `notDetermined` and had no banner to capture. To enable banners, choose **Notification + red icon** under **MacPulse Settings → General → When it gets hot**, then click **Allow** in the macOS permission prompt. macOS also exposes the setting under **System Settings → Notifications → MacPulse** once registered.

## Implementation choices

- The active-window cadence is **1 second** for macmon and **2 seconds** for process deltas. The closed cadence was **4 seconds**. macmon's CLI fixes the interval at launch, so MacPulse replaces its child when visibility changes. Model discovery with all windows closed runs on a separate 45-second timer. Closed activity snapshots run when needed for heat attribution.
- The power pill tracks two minutes of whole-system power. The trigger uses the greater of the available system and aggregate power readings. The watt split combines CPU energy counters with measured GPU watts allocated by observed GPU-time shares. The cause and split are estimates.
- New configurations use **85°C, 40 W, Serious, and 0 seconds** minimum duration. The macOS thermal trigger can fire immediately. Recorded event charts keep the thresholds from the start of the event. Celsius remains the stored unit, and the display and CSV follow the selected unit.
- The minute store writes one compact record per observed UTC minute using bounded daily files. The mean is over available samples. Process names are available when a visible window or a heat snapshot collected them. The trigger preview uses per-minute maxima, gaps, and consecutive observed buckets. It estimates the number of events at minute resolution.
- Replay shows the nearest recorded process snapshot within five seconds of the peak sample when available. The crossing snapshot is a labeled fallback. The timeline keeps the short lead-up and samples through the event. The weekly grid allocates observed hot time by local hour.
- Weekly delivery is due Monday at 9:00 local time. Schedule calculation and week boundaries were tested with a controlled date. A live calendar-week wait was outside the proof run.
- The new README license wording follows the provided instructions. The license file is byte-identical to `main` at `c0a466b`.
