# MacPulse MCP verification

Verified on an Apple M2 Pro with 16 GB of RAM, macOS 27.3 (26C5056a), Swift 6.4.2, and macmon 0.12.2. The work started at the v2 merge commit `b97e756`.

## Build and tests

- `swift build -c release` passed. `scripts/bundle.sh` built and signed the release app. `codesign --verify --strict build/MacPulse.app` passed.
- `swift test` passed **24 XCTest cases** with zero failures. The six new cases cover independent slot kinds, busy and release behavior, cap and timeout boundaries, PID exit and reuse, event matching and local time parsing, and state freshness and write cadence. The contention case submits claims to two separate stdio server processes and verifies one holder and one busy result.
- Both SwiftPM commands used `--cache-path "$PWD/.build/package-cache" --manifest-cache local`. The official MCP Swift SDK is pinned at `0.12.1`. The resolved dependency graph requires Swift 6.4. [SDK release](https://github.com/modelcontextprotocol/swift-sdk/releases/tag/0.12.1) · [Package.resolved](../Package.resolved) · [Third-party licenses and notices](../THIRD_PARTY_NOTICES.md)

## Stdio and turn-taking

A scripted JSON-RPC client launched two release `macpulse-mcp` processes with separate stdio pipes and the same temporary data directory. The app ran from the signed bundle via `open -n "$PWD/build/MacPulse.app" --args --data-directory "$scratch"`. The live proof used a scratch-only 1 W power trigger to record an event from real sensor readings. Model discovery was disabled for this capture. The tool results below show the relevant fields with sensor values rounded and opaque hold IDs abbreviated.

| Request | Observed result |
| --- | --- |
| `initialize` from both clients | `protocolVersion: "2025-11-25"`, `serverInfo: {name: "macpulse", version: "1.0.0"}`, tools capability |
| `notifications/initialized`, then `tools/list` | `mac_status`, `why_hot`, `claim_slot`, `release_slot`, `slot_status` |
| A as Codex claims `gpu_model` for “sample GPU reservation” | `held`, `hold:9d8d7656…`, 180 s. A also held `heavy_build` for “swift build.” |
| `mac_status` while the isolated app runs | `source: app`, `fresh: true`, age 0.21 s, 91.83°C / 197.29°F, 50.42 W, CPU 91.36%, GPU 5.70%, fans 1,357 and 1,446 RPM, pressure 56%, swap used 8,882,290,688 bytes, thermal nominal, heat event ongoing, models `[]`, two holders |
| B as Claude Code claims `gpu_model` | `busy`, holder Codex, reason “sample GPU reservation,” 176 s remaining |
| A releases, then B claims `gpu_model` again | `released`, then `held` with `hold:3fd93182…`. B released that hold. |
| A claims with the PID of a new `sleep 30` process, then B calls `slot_status` | The PID-bound hold and the independent build hold were both visible. |
| The proof client kills and reaps its own `sleep` child, then B claims | B immediately received `held` with reason “after PID exit,” without a release call for A's PID-bound hold. |
| `why_hot` and `why_hot(time: "2026-12-06 20:39:08")` | Both matched 01:39:08 UTC, observed duration 2 s, peak 93.44°C and 51.50 W. The near-peak cause was “python3.12 used 1 CPU cores.” The CPU leaders included two `python3.12` processes at 103.68% and 95.09%. Recorded holds included Codex’s GPU reservation and “swift build.” |
| `mac_status` after quitting the isolated app | `source: macmon_one_sample`, `fresh: true`, 92.39°C / 198.30°F, 48.45 W. Heat event state and models were `null`. Both clients exited cleanly when their input pipes closed. |

## Captures

The app’s proof command captured its actual views at native 2× backing scale. The live panel shows **Codex · swift build · 3 min left**. Replay shows the build and the GPU reservation observed earlier in the event, after the reservation was released.

- [Live panel, 760 × 1322 px](mcp/agents-panel.png)
- [Heat replay, 1470 × 1196 px](mcp/agents-replay.png)

## Closed-panel CPU

A fresh isolated run used the default four-second sampler. Before and after the 605.021-second interval, the app reported `interval 4000` and `popover 0`, with no windows listed. The same macmon child ran throughout. The state file's publication timestamp advanced by 604.007 seconds. The scratch heat log contained an event during the closed-panel run. The proof script generated no workload during that interval.

| Process | PID | `ps -o time=` before | `ps -o time=` after | CPU delta | One-core share |
| --- | ---: | ---: | ---: | ---: | ---: |
| MacPulse | 55691 | 0:00.72 | 0:04.12 | 3.40 s | 0.562% |
| macmon | 55704 | 0:00.13 | 0:01.34 | 1.21 s | 0.200% |
| Combined | | | | 4.61 s | **0.762%** |

The combined result was below the 1% budget and 0.048 percentage points below the [v2 measurement of 0.81%](REPORT-v2.md). After each proof run, `pgrep -x MacPulse` returned only the preexisting instance (PID 30704), and the isolated macmon child had exited. The temporary data directories were removed.

## Implementation choices

- `agent-state.json` is written atomically from the app’s existing samples. The app publishes a heartbeat roughly every four seconds at the default sampling cadence and publishes thermal, sensor availability, and heat-event transitions promptly. A slower configured sampler publishes on its own cadence. The reported sample age uses the sensor timestamp. When the app's data-directory lock is free, MCP takes a single macmon sample. In that mode model and heat-event state are unknown.
- The two slot types are independent. Each claim or release holds a separate lock inode with `flock` while replacing the slot file atomically. Each reader sees a whole snapshot and filters timed-out holds and PID identities that have changed. The PID check uses the macOS process start time at microsecond precision and rejects exited processes. An omitted PID gives a timeout-only hold. The default is 60 minutes, with a shared `slotMaxMinutes` cap of 240 that can be changed in config.
- Replay records the first observation of each holder during an event, capped at the latest 128 observations per event. A hold that starts and ends between app samples may go unobserved. `why_hot` uses the nearest event interval and prefers the later start on a tie. It shares the replay cause calculation.
- The proof used temporary data directories, a synthetic reservation reason and an isolated app bundle. No GPU model was run. Registration and live app rollout belong to the follow-up pass. The [README](../README.md#use-with-agents) provides the registration commands.
