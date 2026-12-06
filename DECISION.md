# Decision: a small native menu bar app on top of macmon

Date: 2026-12-06. Machine tested: Apple M2 Pro, 16 GB, macOS 27.3 (26C5056a).

## Choice

Build **MacPulse**, a small Swift menu bar app (Swift Package, AppKit status item), that:

1. Runs `macmon pipe` as a child process for all system-wide readings: CPU and GPU load, CPU/GPU
   temperatures, fan RPM, CPU/GPU/ANE/system power, memory, memory pressure, swap.
2. Adds only what no published tool does:
   - **Local model list**: finds model processes and names the model from argv, open files or mapped
     files, with resident memory, GPU share and uptime.
   - **Thermal state** from `ProcessInfo.thermalState`.
   - **Heat log**: when a threshold is crossed, records the top processes by CPU, GPU and energy at
     that moment, plus the last minutes of system readings, and shows recent events in the dropdown.

macmon does the hard, chip-specific sensor work (IOReport, SMC, IOHID). MacPulse stays a thin layer.

## Options compared

| Option | Verdict | Why |
|---|---|---|
| Fork or extend Stats (exelban/stats) | Rejected | MIT and very active, but about 2 MB of Swift across many modules. A fork means carrying that whole app to add two features, and rebasing it on every upstream release. Sensor bugs on new chips land there too (open: M6 CPU temp n/a #3785, CPU power 0.00 W #3621, DC-in/system power 0 W on macOS 27.0 #3759). |
| SwiftBar plugin over macmon JSON | Rejected | A plugin is a script re-run on a timer: it cannot hold the rolling history the heat log needs without extra state files, and it spawns processes every tick. Two apps (SwiftBar plus plugin) where one is asked for. |
| asitop (tlkh/asitop) | Rejected | Needs `sudo powermetrics`. Last push April 2024; 67 open issues. |
| mactop (context-labs/mactop) | Not needed | MIT, terminal UI. Offers nothing macmon lacks for this use. |
| ModelHub | Different scope | Discovers, downloads and manages cached models from the menu bar. [ModelHub project](https://github.com/conscious-engines/modelhub) |
| **Native app + macmon** | **Chosen** | Least new code: macmon already gives every system-wide reading sudo-free, including fans and memory pressure. MacPulse adds only model naming, per-process sampling at a heat event, and the log. |

## Evidence (checked on this Mac, 2026-12-06)

- **Licences** (GitHub API, `license.spdx_id`): Stats MIT, macmon MIT, SwiftBar MIT, asitop MIT, mactop MIT.
- **Maintenance** (last push): Stats 2026-12-05, macmon 2026-11-30, SwiftBar 2026-11-08, mactop
  2025-12-21, asitop 2024-04-18.
- **macmon 0.12.2 works here without sudo.** `macmon pipe --soc-info` returned CPU 49.1 °C, GPU 46.8 °C,
  two fans with max RPM (5349, 5777), system power 14.8 W, GPU usage, memory pressure level and
  percent, swap used and total. Its one open sensor bug is M4 temperatures (#12), not this chip.
- **macmon's cost is low.** `macmon pipe -i 2000` used 0.37 s of CPU in 60 s (about 0.6 % of one core)
  with 15 MB resident. A 3–5 s interval while idle leaves room for MacPulse inside the 1 % budget.
- **Per-process GPU time is readable without sudo.** IORegistry `AGXDeviceUserClient` entries carry
  `IOUserClientCreator = "pid N, name"` and `AppUsage` with `accumulatedGPUTime`. macmon's own process
  view uses this to split GPU power by process.
- **Per-process energy is readable without sudo** for the user's own processes
  (`proc_pid_rusage` energy fields; `top -stats power` shows it unprivileged). Other users' processes
  are not readable without root; MacPulse shows them as unknown.
- **Model naming.** A typical mlx_lm server is started as `python -m <module> --model <hf-id> ...`, so
  argv carries the model. Speech-to-text (mlx-whisper) often runs inside a larger Python process with
  no model in argv, so MacPulse also checks open and mapped files under the Hugging Face cache
  (`models--<org>--<name>`) and, for Ollama, maps blob paths back through its manifests.

## Per-process source

On this Mac, `macmon serve --processes ""` used 0.54% of a core at a 2-second interval and 0.28% at a 4-second interval. Its process export gives percentage and power from completed sampling windows. MacPulse keeps libproc and per-client IORegistry deltas so it can calculate GPU share even in windows without a usable GPU watt reading and take a heat-triggered snapshot over a different interval from the system poll. [macmon process export](https://github.com/vladkens/macmon/pull/149) · [GPU power share](https://github.com/vladkens/macmon/pull/150)

## Correction to the brief's premise

The brief said Stats 3.1.2, SwiftBar 2.1.1 and macmon 0.12.2 were already installed. On 2026-12-06
none was present (no app bundle in /Applications, Spotlight or Homebrew; `macmon` not on PATH).
macmon 0.12.2 was installed with Homebrew for this work. MacPulse requires it and says so in the
menu when it is missing.

## Budgets and limits

- Idle CPU of MacPulse plus its macmon child under 1 % of one core, measured over at least 10 minutes
  with the dropdown closed.
- No constant per-process polling. The model list re-reads argv only for new processes and re-scans
  files on a slow timer. Full per-process sampling (a short delta window) runs only at a heat event or
  while the dropdown is open.
- Sudo-free throughout.
