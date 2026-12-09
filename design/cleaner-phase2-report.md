# MacPulse Clean Phase 2 implementation report

## Status

Phase 2 is a partial integration checkpoint on `t3/macpulse-clean-phase2`. The package and app compile. The full test run is currently red. The branch builds against the common base while Phase 1 is in a separate worktree.

## Implementation

| Area | Implementation and boundary |
| --- | --- |
| Security Review | Separates installed XProtect and Remediator versions, receipt evidence, artifact fingerprints and local timestamps. Reports app, embedded login item, launch agent and launch daemon signing, selected entitlements and quarantine metadata. An explicit distribution check can query macOS policy for an approved local app. The UI presents evidence and sends the person to Software Update or Login Items for system controls. |
| Memory | Uses the existing monitor's fresh sample for pressure and swap, or a local pressure reading when the monitor sample is unavailable. Ranks processes by sampled physical footprint, with resident memory marked where used. The graceful quit and pause/resume contracts check owner, process start and exclusions and run through the executor. The local backend supports graceful quit when a host supplies the executor. Registered pause and resume are exercised with fake processes. |
| Browser privacy | Chrome and Firefox report profile coverage and aggregate cache/history sizes. Safari reports coverage unavailable. The write contract matches browser, profile, data, preview and current session consent, obtains an offline lock, rechecks state under that lock and requires a history recovery reference. The current macOS/browser combination has no qualified write adapter here. The UI provides browser privacy help. |
| Finder and Dock | Typed Boolean values preserve the distinction between absent and explicitly off. Writes and restore use the same executor, record the prior value and refuse to overwrite an intervening change. Local `CFPreferences` writes require a qualified macOS major supplied by the host. The tested round trips used a fake preference store. |
| App updates | Approved HTTPS Sparkle feed reader validates redirect origin, channel, numeric build and OS constraints. App Store Updates opens through the original updater. The app screen links to the store and describes vendor and Homebrew routes. |
| Storage and diagnostics | Adds descriptor-based scoped read-only storage measurement, duplicate grouping with streamed hashes and byte comparison, similar-image review with Vision, explicit provider metadata, a Downloads inventory, package receipt and extension counts, universal-binary slice and language counts, battery and disk facts, snapshots, volume verification adapter, and local listener/network counters. Some are core adapters awaiting UI wiring. |
| Agent interface | `clean_review` reads a private app-published file under `Clean/` and returns only counts, pressure, freshness and coverage. The server rejects supplied paths and malformed arguments. Existing tools remain available. |
| Screens | The advanced screen and six panels use the 380-point MacPulse popover width, light/dark palettes, a sticky header and footer, gradient cards, circuit drawings, and a ring animated only during a review when Reduce Motion permits. |

## Files and shared edit

- `Sources/MacPulseCore/Clean/Phase2/` contains 13 new implementation files. Their responsibilities are split among action contracts, browser privacy, typed diagnostics, discovery, duplicate search, summary publication, preferences, process review and control, provider metadata, scoped storage, security review, and update feeds.
- `Sources/MacPulse/Clean/Phase2/CleanAdvancedSession.swift` and `CleanAdvancedViews.swift` contain the host session and screens.
- `Tests/MacPulseCoreTests/CleanPhase2/CleanPhase2Tests.swift` contains 13 new fixture tests.
- The one shared-file edit is `Sources/macpulse-mcp/Server.swift`. It adds one definition, one dispatch case and the aggregate response and argument validation. Keep those additions alongside Phase 1's separate `reclaimable_space` dispatch. The package manifest, monitor, configuration and Phase 1 source files have zero edits in this commit.

## Phase 1 integration

1. Retain one `CleanAdvancedSession` for the same app data directory used by the Clean tab and optional Clean window. Present `CleanAdvancedViews(session:close:)` from the Clean checklist. The host owns navigation, sizing and window sharing.
2. Conform the Phase 1 serialized mutation actor to `CleanPhase2Executor`. Hold the same advisory lock while the supplied synchronous operation runs, require qualified action paths, honor cancellation before mutation and run the operation off the main actor.
3. Adapt the durable Phase 1 journal to `CleanPhase2Journal`. Flush the intent and recovery information before allowing changes, append verified or pending outcomes, and reconcile interrupted intentions before retry. `CleanPhase2Mutation` and `CleanPhase2Undo` carry typed requests and opaque backup references. Phase 1 owns versioned allowlist enforcement, staging, Trash, restore and durable activity.
4. Supply `CleanSecurityInventory` from the Phase 1 app/persistence graph when available. Local inventory is available as a bounded fallback with partial coverage.
5. Give the session the existing private `Clean/` directory for summary publication. Publication replaces one aggregate file atomically. The server consumes it without running a diagnostic, instantiating a browser or consulting the journal.

## Verification

The full `swift test` run compiled the app and package and ran **47 tests: 44 passed and 3 failed**. All 34 existing tests passed. Ten of the 13 additions passed, including cross-user and system process refusals, reused process identity, workload-slot protection, pause/resume recovery, consent, open-browser, offline lock, managed and uncertain sync refusals, browser relaunch, preference round-trips and guarded restore, update origin, and diagnostic argument checks. The three failing fixtures exercise duplicate scanning, summary file handling and XProtect fixture metadata. Foundation returned a temporary directory under macOS's `/var` alias even with a worktree-specific temporary directory supplied to the process. The descriptor path rejects that alias. The direct test runner reproduced the failures. The OS selected temporary fixture storage outside the worktree despite the worktree-specific setting. Build products and saved evidence are inside the worktree. The pending correction is to resolve the fixture root through the physical POSIX path while retaining production symlink rejection. The two authorized source fix rounds addressed compiler errors and were exhausted when these fixture errors surfaced.

The built stdio server passed a separate smoke test for the read-only and idempotent tool annotations, empty results, stale results with partial coverage, and rejection of a path, an unsupported area and an invalid maximum age. It operated on a private fixture directory.

## Live read-only run and rendering

The read-only verification on macOS build `26C5056a` observed XProtect **5377** with an available artifact fingerprint and local evidence dated **November 13, 2026 UTC**, and Remediator **171** with evidence dated **November 2, 2026 UTC**. Both receipt versions were unavailable. These observations describe installed evidence.

The security inventory listed **1,055 records** with partial coverage. It included 63 apps, 12 embedded login items, 34 user agents, 16 shared agents, 13 shared daemons, 491 system agents and 426 system daemons. The signing results were 781 Apple signed, 96 developer signed, three ad-hoc, four unsigned and 171 unavailable. Five records had a quarantine attribute. The live check left all items untouched.

The memory review observed elevated pressure, **2,018,574,336 swap bytes** and 20 ranked processes, all with physical footprint data in this sample. The browser metadata check found six Chrome profiles and partial totals of **22,884,352 cache bytes** and **131,760,128 history database bytes**. Firefox and Safari had unavailable size coverage. No history contents were read.

Fourteen fixture screenshots are saved in [design/screens/phase2](screens/phase2/), covering every screen in both modes at 380 × 590 points. The offscreen SwiftUI hosting window rendered the scroll content, rich gradients, circuit drawings, ring glow and sticky controls. The dark overview and light Security Review were visually checked against the mockup. Fixture values and labels appear in the images.

## Remaining work and assumptions

- Browser cache and history writes require version-qualified real offline locks, browser-specific SQLite pruning and independent preservation checks, private staged backup, and restore through the Phase 1 journal. The current branch tests the transaction boundary via doubles. No live browser session was closed or changed.
- The process controller has no live independent leaf registration or signal backend. Pause and Resume are fixture-tested, and only graceful quit is implemented locally. Post-quit refresh reads pressure and swap. Measured settling and per-row CPU/slot attribution need to be integrated with the host sampler.
- Preference mutations need OS qualification and the fixture usability release gate before activation. Finder/Dock restart controls are pending.
- Security coverage does not yet include newer active-rule storage, event-log evidence, or managed and last-observed-activity status from Phase 1. Distribution assessment is explicit and was not run on real apps as part of this verification.
- Connect approved Sparkle feeds to the UI, expose a Homebrew outdated review, and wire the storage, duplicate, image, provider, Downloads and bundle diagnostics into the host. User-selected sorting and optional Trash rules need their own Phase 1 policy and provenance tests.
- The broader inventory still needs the lightweight disk benchmark, ACL view, read-only idle reminders, favorites, activity/export, Trash hints, screen cleaning, keep-awake, network measurement and remaining OS handoffs. None of the existing app's schedule, alerts or system controls were changed by this branch.
- Live release, installed bundle behavior, VoiceOver and closed-panel performance gates remain pending. No app was installed, no LaunchAgent was restarted, and no admin prompt, push or merge was performed.
