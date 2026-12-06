# MacPulse

MacPulse is an Apple Silicon menu bar monitor. It shows temperatures, power and running local models. When the Mac crosses a heat threshold, it records when the spell started, peak readings and the processes that were active at the crossing.

## Build and run

Use macOS 14.4 or newer, the Swift 5.10 toolchain or newer, and [macmon](https://github.com/vladkens/macmon) 0.12.2. Install macmon with `brew install macmon`.

```sh
swift test
scripts/bundle.sh
scripts/agent.sh install   # once: run under launchd, start at login
```

### Keeping it running

MacPulse runs as a LaunchAgent (`~/Library/LaunchAgents/app.macpulse.monitor.plist`, `KeepAlive` on unsuccessful exit):

- A crash, `SIGKILL` or `SIGTERM` brings it back within about 10 seconds.
- **Quit** from its menu exits cleanly and it stays quit until the next login.
- Opening the app (Finder, `open build/MacPulse.app`, Spotlight) hands off to launchd, so the running copy is always the supervised one.
- `scripts/agent.sh start` starts it after a Quit, `restart` restarts it after a rebuild or a config edit, `uninstall` removes the agent.

Never start `Contents/MacOS/MacPulse` from a shell: that copy is unsupervised and dies with the shell's session. Use `open`, `scripts/agent.sh` or `launchctl kickstart`.

The bundle is ad hoc signed and uses the menu bar without a Dock icon. Click its title for **Local models**, **System** and **Heat log**. Expand an event for the top three processes in each category. **Open log** opens the JSON Lines file.

## Configuration

**Reveal config** selects `~/Library/Application Support/MacPulse/config.json` in Finder. MacPulse creates it on first run. Edit it, then run `scripts/agent.sh restart`. Omitted keys use these defaults.

| Key | Default | Meaning |
| --- | ---: | --- |
| `temperatureC` | 90 | Trigger when either CPU or GPU reaches this temperature. |
| `powerW` | 30 | Trigger when either macmon system power or all power reaches this value. |
| `thermalThreshold` | 2 | macOS state threshold (1 fair, 2 serious, 3 critical). |
| `temperatureHysteresisC` | 5 | Drop below the temperature threshold minus this margin to clear a crossed temperature. |
| `powerHysteresisW` | 4 | Drop below the power threshold minus this margin to clear crossed power. |
| `cooldownSeconds` | 20 | Confirm all triggers remain clear before ending the event. A rebound into the hot range during cooldown keeps the event open. |
| `sampleIntervalMS` | 4000 | macmon interval in milliseconds, from 1000 to 60000. |
| `modelScanSeconds` | 45 | File and model scan interval with the menu closed, from 10 to 600 seconds. Opening the menu forces a scan. |
| `snapshotSeconds` | 2 | Delta window at a heat crossing, from 0.5 to 10 seconds. Also the model update interval while the menu is open. |
| `logBytes` | 2000000 | Maximum bytes per log file, from 500000 to 20000000. Older entries are available in `heatlog.jsonl.1`. |

Starting thresholds leave room above ordinary idle and light interactive readings. A power crossing can capture sustained heavy work before the machine reaches serious thermal pressure. The temperature and thermal triggers also catch heat at lower power. See the measurements in [the proof report](proof/REPORT.md).

The log stores the preceding five minutes of available readings and the top five processes by CPU, observed GPU share and estimated energy rate at each crossing. CPU percentages express fractions of one core, so a multithreaded process can exceed 100%. GPU share is a process’s fraction of observed GPU time over the window. Model memory is resident memory and may include shared pages. Energy uses the kernel’s per-process CPU-energy counters in nanojoules and is shown as unknown when those counters are unavailable or the process belongs to another user.

## Known limits

- Temperature, power, load and pressure have macmon’s sensor coverage and sampling granularity. Short spikes can fall between samples. On this M2 Pro, `sys_power` is available and used in the title and System section, with `all_power` as a fallback. The log uses the larger available power reading for its power trigger and peak.
- Model detection relies on accessible argv, files and mapped regions. Argument matches are heuristic. Models visible only in memory, in another user’s process, or behind an unsupported runtime can be missing. An active GPU process with visible MLX or Metal libraries can appear with an unknown model.
- MacPulse reads Ollama’s loaded model names at `127.0.0.1:11434` when it sees Ollama running. It can assign one reported model to one runner directly. With several runners, it uses blob manifests and prefers a reported name when tags share a blob. For an MLX server whose argv supplies no model, it uses the local `/v1/models` reply to help confirm the model. These requests time out on a background task. The memory column remains the runner’s resident memory.
- A process that exits during a measurement can be absent from a ranking. GPU shares use readable GPU clients still present at the end of the window. macOS can restrict process counters or paths, and the per-process energy estimates need not add up to whole-system watts.
- Model and process labels and PIDs stay on the Mac. The log can include process names. Review it before sharing. For diagnostics, launch the bundled executable with `--dump-menu /path/to/menu.txt` and send that instance `SIGUSR1` to write the current menu text. In that mode, `SIGUSR2` briefly opens the actual menu for a window capture. `--data-directory /path/to/scratch` keeps a diagnostic run’s config and logs together in a separate directory.
