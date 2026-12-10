# MacPulse

MacPulse is a native Apple Silicon menu bar monitor for local AI workloads. It shows the hottest CPU or GPU temperature, total power, detected models, and memory pressure, and frees disk space with a reviewed cleaner. Click the pill for live process attribution, sensor graphs, and the day's heat events.

![MacPulse live panel on Apple Silicon](proof/v2/panel-live-model.png)

## Why MacPulse

MacPulse identifies supported local models by name and shows which model or process was active when the Mac heated up. The heat log records process activity at a threshold crossing, captures activity near the peak when available, and replays the sensor readings around the event. The published feature lists for Stats, macmon, and iStat Menus cover general system and process monitoring. They don't list model-name attribution paired with threshold-triggered process replay. [Stats](https://github.com/exelban/stats#features) · [macmon](https://github.com/vladkens/macmon#-features) · [iStat Menus](https://bjango.com/mac/istatmenus/)

MacPulse and its macmon sensor child run without sudo. On an M2 Pro they used **0.81% of one CPU core** combined over a 605-second closed-panel run at the default four-second cadence. The verification report includes the open-panel CPU measurement and memory footprints. [Verification report](proof/REPORT-v2.md)

## Build and run

Use an Apple Silicon Mac with macOS 14.4 or later and Swift 6.4 or later. The proof run used macmon 0.12.2.

```sh
brew install macmon
swift test
scripts/bundle.sh
open build/MacPulse.app
```

The script builds a release bundle and signs it with the MacPulse Local Signing identity in your login keychain. **Settings → General → Launch at login** registers the app with macOS. macOS may ask you to allow MacPulse in System Settings → General → Login Items. On releases with menu bar visibility controls, allow MacPulse in System Settings → Menu Bar if the pill is hidden.

For crash recovery, you can opt into the legacy LaunchAgent with `scripts/agent.sh install`. It starts MacPulse at login and restarts it after unsuccessful exits. The Settings login preference applies to agent-managed starts as well. **Quit** exits cleanly. Use `scripts/agent.sh start` after Quit when agent login is enabled, `scripts/agent.sh restart` after rebuilding, and `scripts/agent.sh uninstall` to remove the agent. Launch the bundle with `open` or Finder for a manual start. The agent runs its own copy at `~/Applications/MacPulse.app`, because macOS refuses notification permission to bundles in temporary or unusual locations. If heat or disk notifications never appear, check System Settings → Notifications → MacPulse.

## Use with agents

`scripts/bundle.sh` builds the local stdio MCP executable with the app, and `scripts/agent.sh install` or `restart` installs it to `~/.local/bin/macpulse-mcp`. Restart your agent client afterwards so it launches the new server. To install only the MCP server, run these commands from the MacPulse checkout.

```sh
swift build -c release --product macpulse-mcp
mkdir -p "$HOME/.local/bin"
install -m 755 "$(swift build -c release --show-bin-path)/macpulse-mcp" "$HOME/.local/bin/macpulse-mcp"
```

Register the server in Claude Code.

```sh
claude mcp add --transport stdio --scope user macpulse -- "$HOME/.local/bin/macpulse-mcp"
```

In Codex, add this to `~/.codex/config.toml`. Replace `/absolute/path` with the absolute path to your home directory.

```toml
[mcp_servers.macpulse]
command = "/absolute/path/.local/bin/macpulse-mcp"
```

In the Antigravity CLI, run this command.

```sh
agy mcp add macpulse "$HOME/.local/bin/macpulse-mcp"
```

Other MCP clients can use this JSON configuration.

```json
{
  "mcpServers": {
    "macpulse": {
      "command": "/absolute/path/.local/bin/macpulse-mcp",
      "args": []
    }
  }
}
```

Suggested agent rule

**Before starting a local GPU model or a heavy build, call claim_slot; release when done.**

If claim_slot returns an offload hint and the job is portable, run it on the offload target instead of waiting.

- Low disk warning: the app checks free space on the home volume every minute (the same figure `df` shows) and warns once when it drops below the threshold in Settings → General (default 10 GB, or Off). It warns again only after space recovers by 1 GB and at most once an hour, so restarts don't repeat it. While space is low, the panel shows a status line.
- `mac_status` reports the sample source, its age, temperatures, power, loads, fans, memory pressure and swap, free disk space with its low-disk flag, thermal state, heat event state, models, and current holders. The app publishes readings from its existing sampler about every four seconds at the default cadence. With a slower closed interval it publishes on that cadence. When the app is closed, one `macmon pipe -s 1` sample supplies hardware readings. Model and heat event state are unknown in that mode.
- `why_hot` gives the latest recorded heat event or the event nearest a supplied time. Pass today's local `HH:mm`, a local `YYYY-MM-DD HH:mm:ss`, or ISO 8601 with an explicit UTC offset. Overlapping times match the event's observed interval. Replay and `why_hot` show the slot holders the app observed during the event.
- `claim_slot` takes `kind` (`gpu_model` or `heavy_build`), a short `reason`, and optional `minutes`, `pid`, and display name `agent`. The display name defaults to the client name. There is one holder per kind. A busy response includes the holder's reason and time remaining. Use `slot_status` to check again before retrying. Keep the returned `hold_id` and pass it to `release_slot` when finished. Holds default to 60 minutes and are capped at 240. With the app closed, set `slotMaxMinutes` in `config.json` to change the shared cap (1–1440 minutes). If you supply a live PID, the hold also expires when that process exits.
- `reclaimable_space` reads the aggregate snapshot from the last MacPulse Clean scan. Set `category` to `ai_models`, `developer`, `app_leftovers`, or `system_data` to filter the results. Set `max_age_seconds` to an integer from 30 to 86,400 to change the default 30-minute freshness window. The tool reports coverage, available space at scan time, and the upper estimate for reviewed candidates. When the tool reports `no_scan`, open Clean from the menu bar and choose **Scan**.
- `clean_review` reads the counts from the last Advanced tools review. Set `area` to `security`, `memory`, `browsers`, `diagnostics` or `updates`, and optionally `max_age_seconds` (30 to 86,400). It returns status, coverage, reviewed and flagged counts, and memory pressure where relevant. Cleaning and changes always need a click in the app.
- Clients share the default MacPulse data directory. For an isolated run, pass the same `--data-directory /path/to/scratch` to the app and MCP server. Slot coordination is voluntary. Use short reasons suitable for local logs because the app stores observed reasons in heat history.

### Optional SSH offload target

Add `offload` to `~/Library/Application Support/MacPulse/config.json` or to `config.json` under `--data-directory`. Keep your existing settings alongside it. Omitting `offload` disables the hint and SSH probes.

```json
{
  "offload": {
    "name": "Build box",
    "sshHost": "user@build-box",
    "sshOptions": ["-i", "~/.ssh/id_ed25519", "-o", "IdentitiesOnly=yes"],
    "shell": "posix",
    "probeCommand": "report-load --json",
    "portableKinds": "Audio and ML Python, Node, ffmpeg",
    "notes": "Use the target's scratch directory for inputs and outputs."
  }
}
```

Set `shell` to `posix` or `pwsh`. `sshOptions` is an optional list of individual SSH arguments for the probe. Configure equivalent SSH access for the agent, such as an entry in `~/.ssh/config`. `portableKinds` and `notes` are optional text shown to agents. If you set `probeCommand`, replace `report-load --json` with a command on your target that prints numeric `cpuPercent` and `memFreeGB`, for example `{"cpuPercent":12,"memFreeGB":20}`. Omit the command for a reachability check with `remote_load` set to `null`.

`mac_status` and `check_offload` report the configured target, reachability, probe time, and current load reasons. `claim_slot` includes the hint when the requested slot is busy or when it grants a hold while the Mac is loaded. An existing hold, an active heat event, temperature or power at its configured trigger, memory pressure at warning or higher, or a thermal state of Serious or higher counts as load. A newly granted hold does not count toward its own hint. The probe uses SSH batch mode with a three-second connect timeout and an overall budget of about five seconds. Results are cached for one minute per server process.

MacPulse grants and releases local holds as usual. For a reachable target, the agent can copy portable inputs with SSH or SCP, run the job there, copy the outputs back, and report their locations. Release any local hold if you move the job. Keep Apple-toolchain builds and data that must stay on the Mac local. For a PowerShell target, transfer a `.ps1` script for execution. The hint includes display metadata and numeric metrics. Keep secrets out of the display name and guidance fields.

## Fleet (off by default)

Open **Fleet** from the menu bar pill’s **Live** panel to compare this Mac with paired Pulse machines over Tailscale. Put `fleet.json` in `~/Library/Application Support/MacPulse/` or your `--data-directory`. Use a user-owned regular file with mode `0600`. Add each peer’s `name`, Tailscale stable `node_id`, numeric tailnet `address` with port, and dedicated 64-character hex `outbound_token`. MacPulse checks eligible peers concurrently every 30 seconds. A peer without a working endpoint shows **Not reachable**.

`mac_status` and `check_offload` include the app’s latest `fleet` peers ranked by headroom and workload. Fleet only shares aggregate metrics and slot counts. To let other nodes read this Mac, set `bind` to its own numeric tailnet address and add a separate `inbound_token` to each authorized peer. Omit `bind` or set it to `null` for a reader-only setup. Restart MacPulse after editing the file. [macOS setup and pairing](docs/fleet-macos.md)

## Settings and history

**Clean** opens from the menu bar panel or the disk warning's **Free space** action. A scan maps storage and measures reviewed caches, simulator devices and model downloads. With Full Disk Access the map also covers the Data volume and Trash. **Large files** lists the largest measured files and folders over 500 MB with last opened dates when available. Rows start unticked, and protected locations stay view-only. **Move to Trash** keeps eligible items restorable. Native tool commands and **Empty Trash** have separate confirmations for permanent removal. **Advanced tools** in Clean adds a security review (XProtect status, startup items and signing), memory pressure with the heaviest processes, browser privacy, app update checks, two reversible Finder and Dock settings, and diagnostics.

- **General** sets the menu bar fields, °C or °F, the closed interval (2, 4, or 8 seconds), the login item, and the heat alert style. System sensors refresh about once a second while a panel or window is visible. Process activity refreshes about every two seconds. With every window closed, the app uses the chosen interval, checks for local models on a slower discovery timer, and takes activity snapshots around heat events.
- **Heat triggers** starts at 85°C, 40 W, or macOS reporting Serious. The optional minimum duration applies to temperature and power. A macOS thermal trigger can start an event immediately. The seven-day histograms and approximate event count use recorded minute maxima. Short spikes, timing within a minute, or missing readings can change that estimate.
- **Models** enables or disables discovery for mlx_lm, mlx-whisper, and Ollama. Rename or hide discovered models from the panel and count. GPU share uses observed GPU time over the process sampling window.
- **History** keeps 7, 30, or 90 days of local history, subject to byte caps. The optional summary covers the previous week and is due Monday at 9:00 local time. A running MacPulse can deliver it after wake. Export CSV writes one row per retained heat event with its peaks and top processes.

Settings take effect as you change them and are stored in `~/Library/Application Support/MacPulse/config.json`. Earlier configs retain any thresholds and intervals they specify. Events are stored in `heatlog.jsonl` and its rotation, and minute summaries go into `minutes/` in the same folder. Each recorded minute has peak temperatures, mean and peak watts, memory pressure, and top process names when activity was sampled. The minute store is capped at 24 MiB and the event log defaults to two 2 MB files.

## Reading the data

- The hottest reading is the higher of macmon’s reported CPU and GPU average temperatures. Sensor availability and cadence depend on macmon and the chip. The panel shows whole-system watts when available. The power trigger uses the larger available macmon power reading. The split combines kernel CPU energy counters with each process's estimated share of GPU power. Everything else includes hardware, unavailable process counters, and activity below the displayed ranks.
- Model discovery uses accessible arguments, mapped and open files, and local runtime endpoints. Permissions, unsupported runtimes, or weights loaded only in memory can hide a model. Model memory is resident memory and may include shared pages.
- Replay marks the crossing, peak samples and cooldown when present. A process can exit between readings, and the snapshot nearest the peak may fall back to the crossing sample. The cause sentence is inferred from the recorded process activity.
- Logs and CSVs can contain local process and model names. Review them before sharing. For an isolated run, open the bundle with `open -n build/MacPulse.app --args --data-directory /path/to/scratch`.

## License

MacPulse is source-available and free for noncommercial use under PolyForm Strict 1.0.0. The license prohibits redistribution, modified versions, and commercial use. Get MacPulse only from its GitHub repository. See [LICENSE.md](LICENSE.md).

[Third-party licenses and notices](THIRD_PARTY_NOTICES.md) cover the MCP executable's dependencies.

### Full Disk Access for Clean

`scripts/bundle.sh` creates or reuses the MacPulse Local Signing identity in your login keychain. Keep this certificate and its private key to keep the same signing identity across rebuilds.

If signing stops because the login keychain is locked, unlock it in Keychain Access and run the bundle command again. If macOS requires trust or key access, review the MacPulse Local Signing certificate and its private key in Keychain Access before retrying.

After installing the signed app, open Clean and choose **Open System Settings**, then enable MacPulse in **Privacy & Security → Full Disk Access**. Reopen MacPulse and scan again to measure Trash and the Data volume. Empty Trash applies to your home Trash and requires its own permanent-delete confirmation.
