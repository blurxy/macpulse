# MacPulse Clean Phase 1

The signed release build runs as the MacPulse login agent from `~/Applications/MacPulse.app`. Clean exposes the storage inspector, review screens, and activity views. The live qualification below covers Trash and Restore for rotated app logs and Hugging Face Hub downloads.

## Implementation

| Area | Files | Behavior |
| --- | --- | --- |
| Storage inspector | `CleanTypes.swift`, `CleanFiles.swift`, `CleanScanner.swift`, `CleanPolicy.swift` | On-demand and cancellable directory traversal, allocated and logical bytes, hardlink accounting, partial coverage, volume and snapshot evidence, and an unattributed remainder. |
| Review and ownership | `CleanCatalog.swift`, `CleanDeveloperAdapters.swift`, `CleanAppInventory.swift` | Per-category estimates, typed path rules, app ownership evidence, and user-controlled handoffs. Unproven files stay in place. |
| Transactions | `CleanExecutor.swift`, `CleanJournal.swift` | Explicit selections, descriptor-based staging, durable Trash receipts and exclusive restore. The live allowlist covers the two natively qualified rule families. |
| Background items and maintenance | `CleanLaunchControl.swift`, `CleanMaintenance.swift`, `CleanCommand.swift` | App and launch service review, System Settings handoff, bounded command contracts, and before and after measurement fields. The live write gate is closed in this build. |
| App and notification | `CleanSession.swift`, `CleanView.swift`, `CleanArtwork.swift`, `CleanProof.swift`, `LivePanel.swift`, `Monitor.swift`, `main.swift` | Shared state across the popover and larger window, original artwork, Reduce Motion behavior, and **Free space** routing. |
| Read-only tool | `CleanSummary.swift`, `Sources/macpulse-mcp/Server.swift`, `README.md` | Validated, aggregate-only `reclaimable_space` query. The tool reads an atomically published summary. |

The [plan](cleaner-plan.md) and [reference mockup](cleaner-mockup.html) are byte-for-byte copies of the approved source files.

## Tests and installation

`swift test` passed **57 of 57 tests** on Apple Silicon with macOS 27.3 and Swift 6.4.2. New tests cover the path-rule matrix, protected roots, git repositories and tracked files, symlink escapes, changed identities, hardlink and sparse accounting, partial scans, model Keep decisions, staged file recovery, guarded undo, summary input and output, and maintenance command fixtures. The fixture suite uses directories under `.build/clean-fixtures`. macOS handed the first test runner a temporary path through `/var`, which the descriptor guard rejected. The fixture-root correction preserved that guard.

The release bundle built with `scripts/bundle.sh` and an ad-hoc signature, and `scripts/agent.sh restart` returned successfully. The installed executable matches the release executable byte for byte, and launchd reports the user job running from `~/Applications/MacPulse.app/Contents/MacOS/MacPulse`. The build corresponds to source commit `48927a5`. The package deployment target is macOS 14.4.

## Installed-bundle scan and read-only tool verification

An isolated instance of the installed release ran the normal app scanner against the home Data volume. The first pass visited **373,366 entries**, completed 12 roots, and reported 8 missing roots. The 30-second budget and a permission-denied branch made coverage partial on this run. The published snapshot measured 13,807,529,984 available bytes.

| Category | Visible allocated bytes | Items kept | Estimated reclaimable bytes |
| --- | ---: | ---: | ---: |
| AI models | 24,519,376,896 | 22 | 0 |
| Developer | 12,549,926,912 | 6 | 0 |
| App leftovers | 4,540,891,136 | 4 | 0 |
| System data | 2,938,335,232 | 0 | 0 |
| Total for the scan | **44,548,530,176** | **32** | **0** |

### Why the scan found zero eligible bytes

The visible allocations above are reportable. The reclaim estimate counts only rows whose removal rules pass. The live write gate independently disables Trash and restore. The installed scan saved category sizes and counts. A separate read-only diagnostic pass reproduced the same Keep counts and exposed the rule decisions below. Process activity and partial sizes in that later pass reflect its own observation window.

- **AI models.** All 22 Keep rows came from Hugging Face Hub, including Hub downloads used by MLX. The runtime probe could not establish that the relevant inference and training processes were idle, so `hugging_face_repo.v1` kept every row. The cache layout alone also leaves public download provenance unverified. The default Ollama and LM Studio model roots were absent in the diagnostic pass, so neither produced a candidate.
- **Developer.** Six Keep rows covered simulator logs, Xcode build output, Homebrew downloads, simulator runtime volumes, npm downloads, and pip downloads. The `simulator_rotated_log.v1` rule needed a verified shutdown device and idle Xcode. The `xcode_build.v1` rule needed a clear build and application state. The `homebrew_obsolete_download.v1` rule needed proof that current formulae and casks did not reference the archives. Xcode owns runtime removal, so the simulator volumes were inventory only. The `npm_download.v1` and `pip_download.v1` rules needed a verified default cache and quiet writers or build processes. The uv and simulator device-data walks were partial and stayed in the map.
- **App leftovers.** Four Keep rows covered user-installed apps, app preferences, saved app state, and the visible installed-app allocation. The general scan collects these sizes. A foreground uninstall review must bind each proposed bundle or leftover to a specific app with the matching signature, bundle identifier and ownership evidence. The broad app-support walk was partial and stayed in the map.
- **System data.** This category produced no candidate rows. The cache walk was partial in the diagnostic pass. The logged sizes describe visible allocation. The only generic cleanup rules are `sparkle_download.v1` for completed, aged updates owned by a verified closed app and `app_rotated_log.v1` for rotated logs at least 30 days old from a verified closed app. The completed log scan produced no row that passed the latter rule.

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

## Production cleanup qualification checklist

Use disposable Apple Silicon accounts or test systems with generated files. Cover the oldest supported macOS release and the newest release targeted for production. Keep `CleanRelease.liveActionsQualified` off in the installed preview while the checks are open.

| Check | How to run it | What a pass proves |
| --- | --- | --- |
| Complete the allowlist and protection matrix | Run `swift test --filter CleanPolicyTests` and extend the fixtures with real layouts for each supported adapter version. For every table row test one valid item and protected descendants, tracked and modified files, worktrees and submodules, case and Unicode aliases, symlink escapes, mount crossings, hardlinks, placeholders, and a file or parent swapped after review. Include unfamiliar layouts, active writers, and unavailable evidence. | Only positively identified, user-owned, same-volume items can reach staging. Every denied or uncertain variant stays in place. |
| Verify native Trash and undo | Start with `swift test --filter CleanExecutorTests`. In the disposable qualification run use the real `CleanTrash.system(home:)` adapter with generated items and a private support directory. Confirm in Finder that the staged item reached Trash with the returned name. Restore it, then compare its content hash and file identity with the original. Repeat with a destination conflict, a missing or replaced parent, an item removed from Trash, and a cross-volume source. | The actual macOS Trash operation respects the selected volume, returns a usable recovery location, and restores exclusively without overwriting a new file. |
| Verify crash recovery and operation exclusion | Inject interruption before staging, after staging, after the native Trash move but before its receipt, and after restoring but before its final record. Restart from the same journal after each interruption. Also run two competing executors and inject durable journal write failure and a failed move within a reviewed group. Compare the source, staging and Trash identities after each restart. | The journal can identify completed and pending work, an uncertain move is never replayed, and partial groups can recover without losing their files or inventing byte counts. |
| Prove model download provenance and quiescence | Add positive and negative fixture cases alongside `CleanScanTests`. For Ollama, verify a known download against vendor evidence, inspect loopback `GET /api/ps`, and repeat after every server and runner exits. Include an imported or created model, a partial download, and two manifests sharing a blob. For Hugging Face, verify a public download, validate every ref and snapshot link, hold the supported cache locks, and repeat with an active writer, shared blobs and a link outside the repository. For LM Studio, compare a verified download with a same-layout `lms import --copy` and cover split or modified weights, a running server, and missing provenance. Repeat with a MacPulse GPU hold. | Reviewed, inactive downloads can be distinguished from imports, fine-tunes, shared files and active workloads. Each eligible group starts unchecked and preserves every remaining reference. |
| Qualify developer stores | Use throwaway project and tool caches with version-matched read-only configuration probes. Test Xcode project metadata and idle build state, a shutdown simulator with an aged rotated log, npm and Yarn default layouts, complete pip entries, pnpm installed references, Homebrew download references, and uv lock contention. For Docker, test a local Desktop socket and a remote or overridden context, then compare the allocation report with the vendor UI. | Each catalog entry needs matching ownership, layout and inactivity evidence. Referenced dependencies, simulator data and Docker-managed storage remain under their owners' controls. |
| Verify uninstall ownership and background state | On a disposable account, install sample third-party bundles with similar identifiers, signed helpers, shared group containers, a receipt-managed install and a legacy user agent. Check the uninstall report, independently verify the bundle identities and receipts, and test the matched components in Trash and restore. For a qualified legacy agent, compare `launchctl print` and `launchctl print-disabled` before disabling, after disabling, and after a separately confirmed restore. Inject an unload failure and a failed rollback. | Exact ownership rules keep lookalikes, shared or managed data and privileged files safe. Verified user agent changes preserve and recover the captured service state. |
| Qualify maintenance actions | Run `swift test --filter CleanMaintenanceTests`, then verify the fixed commands individually in the disposable account. Compare three same-host DNS lookups before and after the single prompt, test Spotlight with indexing enabled and a fixture query through rebuild completion, and compare user-domain LaunchServices handler count, order and timing. Check the legacy Periodic job definitions and log evidence on a supported system, and the read-only review on a modern system. Exercise cancellation, denial, a held build slot and an unqualified OS version. | Runtime command gates fail closed. The measured before and after values and the completed, denied or pending status describe the observed result. |
| Verify the installed experience and scan isolation | On both test releases install the ad-hoc bundle using `scripts/bundle.sh` and `scripts/agent.sh restart`. Use an actual low-disk notification to open Clean, dismiss another alert to verify it is inert, and test the normal popover and larger window. Check keyboard focus, VoiceOver and Reduce Motion. On a quiescent fixture volume compare pre-scan and post-scan file counts, hashes and `df`, then match the published summary to `reclaimable_space` and check idle CPU with all Clean surfaces closed. | The normal app paths preserve consent and accessibility, scanning leaves fixture data unchanged, the tool reflects the app's summary, and Clean preserves the monitor's idle behavior. |

## Live cleanup enabled

### Qualification result · 9 December 2026

**Live Trash and Restore are enabled for rotated app logs and Hugging Face Hub downloads.** The allowlist contains `app_rotated_log.v1` and `hugging_face_repo.v1`, the two families exercised by the native suite on Apple Silicon, macOS 27.3 (26C5056a), and Swift 6.4.2.

macOS denied the earlier read-only directory open of `~/.Trash` with `EPERM` (errno 1). The executor now opens Trash and each path component with `O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` and checks private ownership and the device. It flushes the original identity before moving and flushes the exact path returned by Foundation before looking up that name with `fstatat`. Verification uses the device, inode, birth time and remaining top-level identity checks. Recovery uses the same lookup on a saved receipt. If the app stopped before the receipt was recorded, Activity shows **Find it in Trash (Put Back)** and keeps the move unresolved until the original item is seen again. Restore uses `renameatx_np` with `RENAME_EXCL` and the search descriptor.

`MACPULSE_QUALIFY_TRASH=1 swift test --filter CleanNativeTrashTests` passed 1 of 1 in 20.68 seconds. The standard `swift test` passed 73 tests and skipped the opt-in native case. After enabling the two rules, `MACPULSE_QUALIFY_TRASH=1 swift test` passed **74 of 74 tests** in 36.17 seconds. The native run used generated files under `.build/clean-fixtures` and `~/Library/Caches/MacPulseCleanQualification/`. The pre-existing empty qualification cache folder was set to owner-only mode before the native run. The tests verified returned Trash paths, matching content hashes and inode identities, occupied destinations, replaced parents, missing Trash items, interruptions including one before the returned path reached the journal, and exclusion of competing executors. Generated Trash items were restored or removed using their exact returned names and original device and inode. Each test and release build used a MacPulse heavy-build reservation.

### Scope and decisions

- Hub download evidence consists of validated local refs, snapshots and private blobs. If a cached tree listing exists, the snapshot must match it. Partial downloads, unresolved links, shared blob layouts, open files, download locks and GPU holds are held. The scan makes no network request to establish Hub provenance and does not infer public repository visibility. [Hugging Face cache layout](https://huggingface.co/docs/hub/en/local-cache) · [Cached tree format](https://github.com/huggingface/huggingface_hub/blob/main/src/huggingface_hub/_tree_cache.py)
- Ollama checks the local process list and loopback running-model endpoint. LM Studio checks the app and server processes. Both remain held when the model's origin cannot be distinguished from an import or local creation. Developer paths have closed-file checks alongside their existing tool and build gates. Homebrew and uv still require reference and lock evidence for eligible removal.
- The popover and larger window share Advanced tools and one session. Phase 2 uses the Clean executor and durable journal. Preference Undo and interrupted-intent reconciliation passed with a fixture preference store. Browser writes require a version-qualified offline adapter and exact consent. Live Finder and Dock writes, process control, and browser cleanup remain gated by their separate release checks.


### Installed live scan

`scripts/agent.sh restart` installed the signed release. Its executable matched the release build byte for byte, and launchd ran it from `~/Applications/MacPulse.app`. A separate invocation of that installed binary ran the normal read-only scan with a scratch journal. The scan visited **511,073 entries** and reported partial coverage due to its time budget and protected paths. The journal contains one scan request and one completion, with no staging directory.

The results showed **5.6 GB potentially reclaimable** (5,604,765,696 allocated bytes) across five review rows. Three Hub downloads totaling **5.09 GB** had live selection controls. The two developer rows contributed about 515 MB to the estimate and required review without live selection. The published summary matched the aggregate, category bytes, coverage and review counts returned by `reclaimable_space`. A later scan in the running LaunchAgent published **5.09 GB** across the same three Hub downloads. Its developer review rows contributed zero to that estimate.

The offscreen release capture shows the results and, alongside them, the normal review with one eligible row selected. The runtime Trash preflight passed and the same selection guard used by the view reported that **Move to Trash** was enabled. The action was never invoked during this scan. [Results and enabled Move to Trash](screens/final/live-enabled-dark.png)

A second invocation of the installed binary used separate data for the idle measurement while the LaunchAgent was handling foreground scans. The popover and windows were closed at both endpoints, and the sampling interval was four seconds. Across 60.06 seconds, MacPulse used **0.42%** of one core, its sensor process used **0.22%**, and the combined average was **0.63%**. The proof processes exited after measurement.

### Earlier preview scan

The ad-hoc bundle was restarted through LaunchAgent and verified byte-for-byte at ~/Applications/MacPulse.app. An isolated instance of that installed bundle ran the normal Clean scan against the home Data volume and returned false from the native Trash access check. The app displayed **5.09 GB potentially reclaimable** across three idle Hub downloads. The estimate is an upper bound on allocated bytes. That build had its live Trash gate closed.

| Category | Visible allocated bytes | Items to review | Held rows | Potentially reclaimable bytes |
| --- | ---: | ---: | ---: | ---: |
| AI models | 24,519,376,896 | 3 | 19 | 5,089,804,288 |
| Developer | 15,086,608,384 | 0 | 7 | 0 |
| App leftovers | 9,562,251,264 | 0 | 4 | 0 |
| System data | 4,036,190,208 | 0 | 0 | 0 |

- **AI models.** 19 × This cache has shared, modified, partial or unverified contents.
- **Developer.** 1 × Current installed formula or cask references could not be ruled out. 1 × Device data and runtime images are managed by Xcode. 1 × Only the visible allocation could be measured. 1 × Project or build-output ownership could not be verified. 1 × Simulator shutdown and Xcode idle state could not be verified. 1 × The configured default cache or build activity could not be verified. 1 × The configured default cache or writer quiescence could not be verified.
- **App leftovers.** 1 × Only the visible allocation could be measured. 3 × This measured location has no automatic removal rule.

The scan visited 514,601 entries. Time budget and permission coverage were partial. The read-only MCP output from `reclaimable_space` matched all category bytes and counts, and `clean_review` matched the Advanced tools Memory review's 20 processes and partial coverage. The Clean journal contained one scan request and one completed scan. No staging directory was created.

| Accessible paths sampled | Files before → after | Directories before → after | Unreadable branches before → after |
| --- | ---: | ---: | ---: |
| AI models | 321 → 321 | 159 → 159 | 0 → 0 |
| Developer | 148,257 → 148,257 | 15,883 → 15,883 | 0 → 0 |
| App leftovers (user app data) | 441,310 → 441,310 | 27,469 → 27,469 | 15 → 15 |
| System data (user caches and logs) | 367,577 → 367,578 | 12,721 → 12,721 | 13 → 13 |

The home volume reported 431,859,876 used and 19,565,008 available 1,024-byte blocks before the scan. It reported 431,863,140 used and 19,561,744 available blocks afterward. These are live filesystem totals. Read-only scanner access, the unchanged counts where observed, and the scan-only journal provide evidence about the scan itself.

### Shared appearance and closed-panel cost

Live, Clean results, Clean review and Advanced tools use the same waveform header, footer, blue-green accent, ten-point cards and type scale. History, Settings and the menu-bar pill use the same tokens where their controls overlap. The follow-up visual pass removed disabled selection controls, shortened the model labels while preserving their full paths in each disclosure, aligned the Advanced cards and matched the Continue link to the shared accent. Comparison renders use the installed app's actual views and live readings at 380 × 590 points, with 2× image density. The larger Clean window uses the same Advanced entry and retained session through the shared Clean view.

- [Dark comparison](screens/unified/dark-comparison.png) · [Light comparison](screens/unified/light-comparison.png)
- [Dark results](screens/final/dark-results.png) · [Light results](screens/final/light-results.png)
- [Dark review](screens/final/dark-review.png) · [Light review](screens/final/light-review.png)
- [Dark Advanced tools](screens/final/dark-advanced.png) · [Light Advanced tools](screens/final/light-advanced.png)

The installed monitor used an average of **0.67% of one CPU core** over 60.03 seconds after the screenshot process exited and with the monitor's Clean surfaces closed. The launchd process was unchanged at both measurement endpoints.
