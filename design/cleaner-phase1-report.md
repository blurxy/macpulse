# MacPulse Clean Phase 1

The signed release build runs as the MacPulse login agent from `~/Applications/MacPulse.app`. Clean exposes the storage inspector, review screens, and activity views. Production file moves and system controls are gated pending the plan's disposable-system qualification. This is a Phase 1 checkpoint.

## Implementation

| Area | Files | Behavior |
| --- | --- | --- |
| Storage inspector | `CleanTypes.swift`, `CleanFiles.swift`, `CleanScanner.swift`, `CleanPolicy.swift` | On-demand and cancellable directory traversal, allocated and logical bytes, hardlink accounting, partial coverage, volume and snapshot evidence, and an unattributed remainder. |
| Review and ownership | `CleanCatalog.swift`, `CleanDeveloperAdapters.swift`, `CleanAppInventory.swift` | Per-category estimates, typed path rules, app ownership evidence, and user-controlled handoffs. Unproven files stay in place. |
| Transactions | `CleanExecutor.swift`, `CleanJournal.swift` | Explicit selections, descriptor-based staging, journal transitions, exclusive restore and recovery. The live write gate is closed in this build. |
| Background items and maintenance | `CleanLaunchControl.swift`, `CleanMaintenance.swift`, `CleanCommand.swift` | App and launch service review, System Settings handoff, bounded command contracts, and before and after measurement fields. The live write gate is closed in this build. |
| App and notification | `CleanSession.swift`, `CleanView.swift`, `CleanArtwork.swift`, `CleanProof.swift`, `LivePanel.swift`, `Monitor.swift`, `main.swift` | Shared state across the popover and larger window, original artwork, Reduce Motion behavior, and **Free space** routing. |
| Read-only tool | `CleanSummary.swift`, `Sources/macpulse-mcp/Server.swift`, `README.md` | Validated, aggregate-only `reclaimable_space` query. The tool reads an atomically published summary. |

The [plan](cleaner-plan.md) and [reference mockup](cleaner-mockup.html) are byte-for-byte copies of the approved source files.

## Tests and installation

`swift test` passed **57 of 57 tests** on Apple Silicon with macOS 27.3 and Swift 6.4.2. New tests cover the path-rule matrix, protected roots, git repositories and tracked files, symlink escapes, changed identities, hardlink and sparse accounting, partial scans, model Keep decisions, staged file recovery, guarded undo, summary input and output, and maintenance command fixtures. The fixture suite uses directories under `.build/clean-fixtures`. macOS handed the first test runner a temporary path through `/var`, which the descriptor guard rejected. The fixture-root correction preserved that guard.

The release bundle built with `scripts/bundle.sh` and an ad-hoc signature, and `scripts/agent.sh restart` returned successfully. The installed executable matches the release executable byte for byte, and launchd reports the user job running from `~/Applications/MacPulse.app/Contents/MacOS/MacPulse`. The package deployment target is macOS 14.4.

## Installed-bundle scan and read-only tool verification

An isolated instance of the installed release ran the normal app scanner against the home Data volume. The first pass visited **373,366 entries**, completed 12 roots, and reported 8 missing roots. The 30-second budget and a permission-denied branch made coverage partial on this run. The published snapshot measured 13,807,529,984 available bytes.

| Category | Visible allocated bytes | Items kept | Estimated reclaimable bytes |
| --- | ---: | ---: | ---: |
| AI models | 24,519,376,896 | 22 | 0 |
| Developer | 12,549,926,912 | 6 | 0 |
| App leftovers | 4,540,891,136 | 4 | 0 |
| System data | 2,938,335,232 | 0 | 0 |
| Total for the scan | **44,548,530,176** | **32** | **0** |

The release build's `reclaimable_space` structured response matched all four category rows, coverage, available bytes, scan timestamp and upper estimate in the app-published summary. It returned `partial`. The tool ran from the worktree and read the same isolated summary.

| Data-volume `df -k` reading | Used blocks | Available blocks | Used file nodes |
| --- | ---: | ---: | ---: |
| Before scan | 435,844,456 | 13,483,936 | 4,917,826 |
| After scan | 435,857,348 | 12,422,120 | 4,918,552 |

Available space decreased by 1,061,816 blocks of 1,024 bytes during the observation window. The independent counts used the accessible catalog roots and pruned packages, protected trees, repositories, symlinks and other volumes.

| Category | Files before | Files after | Directories before | Directories after |
| --- | ---: | ---: | ---: | ---: |
| AI models | 321 | 321 | 160 | 160 |
| Developer | 185,111 | 185,111 | 50,061 | 50,061 |
| App leftovers | 440,194 | 440,195 | 26,646 | 26,646 |
| System data | 365,661 | 365,106 | 10,815 | 10,792 |

The independent before and after counts each encountered 11 unreadable app branches and three unreadable system-data branches. The two stable categories had identical counts. App and system counts and free space varied on the live filesystem. Those probes cannot establish global filesystem immutability. The installed scan journal contained exactly one scan request and one completed scan. The verification's Clean store had no staging directory.

## Closed-panel CPU

Over a 60.00-second window with the installed agent's panel and windows closed, the app averaged **0.53% of one CPU core** from the change in cumulative process CPU time. Its macmon child averaged **0.25%**, with **0.78% combined**. The same launchd process was running at both endpoints. The agent state reported the existing four-second sample cadence.

## Native-size screenshots

The release bundled renderer captured 380 × 590 points at 2× scale using synthetic storage and transaction data. The dark results and light idle screens were inspected at native proportions. The category illustrations, scan orb and circuit hero are visible in both appearances. These captures use static frames for motion states.

| State | Dark | Light |
| --- | --- | --- |
| Idle | [Dark idle](screens/dark-idle.png) | [Light idle](screens/light-idle.png) |
| Scanning | [Dark scanning](screens/dark-scanning.png) | [Light scanning](screens/light-scanning.png) |
| Results | [Dark results](screens/dark-results.png) | [Light results](screens/light-results.png) |
| Review | [Dark review](screens/dark-review.png) | [Light review](screens/light-review.png) |
| Cleaning | [Dark cleaning](screens/dark-cleaning.png) | [Light cleaning](screens/light-cleaning.png) |
| Done | [Dark done](screens/dark-done.png) | [Light done](screens/light-done.png) |
| Error | [Dark error](screens/dark-error.png) | [Light error](screens/light-error.png) |

## Open qualification and coverage

- The approved live verification was read-only. Native Trash and restore, privileged operations, and reversible service transitions still need the plan's disposable-system or fixture-only account qualification. The executing app and the underlying executor both enforce the live write gate.
- The current model adapters retain Ollama, Hugging Face and LM Studio items when the available local evidence leaves download provenance or activity uncertain. Positive vendor provenance and the full live lock and model-group adapters remain open. [Ollama model storage](https://docs.ollama.com/faq) · [Hugging Face cache layouts](https://huggingface.co/docs/hub/en/local-cache) · [LM Studio imports](https://lmstudio.ai/docs/cli/local-models/import)
- The developer inventory keeps unproven pnpm, Homebrew and uv data report-only. Docker currently measures the visible host disk and offers its native control. Detailed local engine inventory and fully qualified download or reference checks remain open.
- The uninstaller verifies identities for installed applications and can report candidate leftovers. Historical identity for confidently moving orphaned app data, and a complete live service-state restore check, remain open.
- The modern Periodic view is read-only. Spotlight query benchmarks, long-running measurement follow-up, and real supported-version maintenance commands require additional qualification.
- The read-only scan ran in an isolated app data directory on the same home volume. The production agent stayed closed for the CPU check. Actual alert-click delivery, keyboard and VoiceOver behavior, and a macOS 14.4 runtime check remain unverified.
