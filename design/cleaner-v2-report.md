# MacPulse Clean v2

## Implementation

- Clean checks whether it can list the home Trash before offering Full Disk Access. The card opens the macOS setting directly. With access, the storage map walks the local Data volume and measures the home Trash. Data volume traversal is read-only and bounded, with remaining work available through Continue.
- Empty Trash has its own permanent-delete confirmation. The executor checks the private Trash directory and stays inside its descriptor tree. It preserves symbolic link targets, rejects other volumes and records completed removals in Activity.
- App caches require matching closed apps and an open-file check. Playwright and Camoufox caches have separate checks for automation processes. Xcode DerivedData and eligible cache folders move through the existing Trash and Restore workflow.
- Homebrew, uv, npm, pnpm and pip use their native cache commands. Clean checks the configured cache path, active processes, workload slots and open files before running a command. Simulator devices are read from Xcode, and only shutdown devices qualify. Runtime rows remain inventory in Clean. The unavailable-device command checks the exact set again before running.
- Hugging Face resolves snapshot links to per-repo blobs and then to the cache-wide shared store when present. It counts a blob once per model, labels shared-store bytes and measures the shared store once in the storage map. Private whole repos keep the existing Trash path. For a shared-store repo, Clean offers the updated Hugging Face command when it can verify the references, the idle state and the installed command version. The shared bytes used by other repos stay outside the reclaim estimate. [Hugging Face cache layout](https://huggingface.co/docs/hub/en/local-cache)
- Large files lists up to 20 nonoverlapping files and folders over 500 MB of allocated storage. Spotlight supplies last opened dates where available. Items start unticked. Protected roots, app and tool stores, hidden paths and Git checkouts remain view-only. The review shows the contents of Movies and Downloads while keeping those folders available for navigation.
- The headline sums live-eligible rules. Trash has a separate measurement because moving an item there usually leaves its disk blocks occupied. Native cache-prune estimates use measured cache allocation as an upper bound.

## Local signing

The bundle build uses one exact MacPulse Local Signing identity from the login keychain and pins its certificate fingerprint in the bundle's designated requirement. The import and key access checks have interactive prompts disabled. The bundle identifier and designated requirement are stable across rebuilds with the same certificate. [Apple code signing technical note](https://developer.apple.com/library/archive/technotes/tn2206/_index.html)

The first import failed PKCS#12 password verification. A generated nonempty password fixed the import, and a subsequent build reused the certificate. The installed bundle passed strict signature verification, reports authority **MacPulse Local Signing**, and runs from `~/Applications/MacPulse.app` after `scripts/agent.sh restart`. No keychain approval or admin action was required.

## Verification

The full Swift suite passed **79 of 79 tests** with native Trash qualification enabled. That integration test used generated items and checked put-back and recovery. The new tests cover shared cache reference accounting, home review boundaries, the package manager and simulator command contracts with injected runners, and permanent deletion confined to a fixture Trash. The production scan and screenshot run are read-only for user content.

## Installed read-only scan

The first installed pass at 5:02 a.m. Eastern measured **26.43 GB** in its storage map and showed **1.019 GB potentially reclaimable**. Numbers use decimal gigabytes. Coverage was partial because of permissions and the time budget. The app reported 68.55 GB available during the pass.

| Rule | Potentially reclaimable GB |
| --- | ---: |
| Closed app caches | 0.974819 |
| Homebrew cleanup | 0.044442 |
| Xcode DerivedData | 0.000086 |
| Browser automation caches | 0 |
| Simulator devices and unavailable simulator devices | 0 |
| uv, npm, pnpm and pip | 0 |
| Hugging Face and other model caches | 0 |
| Large files | 0 |
| Other existing rules | 0 |
| **Total** | **1.019347** |

The scan measured **19.41 GB** in the shared Hugging Face store and attributed shared bytes to 12 model rows. No compatible Hugging Face command was available on the scanned tool paths, so shared-store removal stayed unavailable. Large files found four rows during the bounded pass, with none eligible for moving. The measured reclaimable space is an estimate, and this run left user data in place.

Full Disk Access was off for the installed bundle. The home Trash size and live Data volume coverage require that grant through System Settings. Permanent Trash removal was verified against the fixture only. The onboarding card appears once per app session until acted on or dismissed. Disk Access in the results remains available afterward.

## Visuals and idle cost

The screenshots show the installed SwiftUI views at the standard popover size in both appearances. Large files uses generated examples to show an unchecked movie and a view-only document.

| View | Dark | Light |
| --- | --- | --- |
| Full Disk Access | [Dark](screens/v2/dark-disk-access.png) | [Light](screens/v2/light-disk-access.png) |
| Live scan results | [Dark](screens/v2/dark-results.png) | [Light](screens/v2/light-results.png) |
| Large files | [Dark](screens/v2/dark-large-files.png) | [Light](screens/v2/light-large-files.png) |

With the scan finished and the Clean panel closed, ten samples of the installed process read 0.0–0.1% CPU. It used 0.08 CPU seconds over the approximately 18 seconds between the first and last samples, about 0.44% of a core.

## Full-disk coverage

Clean reads batches of directory metadata on a utility-priority task. The home and Data volume inventories share one tally of linked files. The Data walk skips the home tree already measured. The walk skips other volumes, symbolic link targets, evicted files, and protected trees and packages. Trash uses a separate read-only pass so its own allocated size includes its contents. Category cards use the detailed locations. The storage map shows the wider folder totals and the unique mapped allocation.

The scanning screen shows mapped bytes and the area being read. Cancel or closing the last Clean surface pauses work. Continue resumes from the current directory offsets while MacPulse is open. The completed walk reports unreadable areas in the storage map and reviews the cleanup rules before showing the reclaimable estimate.

The full Swift suite ran **82 tests**, with **81 passes**, zero failures, and one skip. The skipped opt-in integration test would write generated items to the real home Trash. The fixture tests verified Trash allocation, hard links, sparse files, package boundaries, and scan continuation. The isolated monitor averaged **0.36% of one CPU core** over **60.4 seconds** with Clean closed. The peak of 31 samples was **0.4%**.

The existing LaunchAgent bundle still verifies with authority **MacPulse Local Signing**. Signing the revised bundle required fresh approval for the login keychain, so the update stopped before installation. The live home Trash size and the installed Full Disk Access scan remain unverified.

The standalone release scanner traversed the mounted Data volume with normal user permissions. It finished in **75.4 seconds**, checked **3,111,370 entries**, and mapped **260,656,685,056 bytes (260.66 GB)**. `df` reported **396.89 GB used** at the start. The walk finished with permission restrictions and reported them without a time-budget reason. Protected and unreadable trees and filesystem allocations contribute to the difference.

The read-only results capture completed the accessible-home walk in **101.3 seconds** and mapped **204,676,440,064 bytes (204.68 GB)** across **3,184,434 visited entries**. `clean-v2-readonly.json` reported `complete` with a permission restriction. The headline showed **1.02 GB potentially reclaimable**. Its unrounded value matches the sum below.

| Cleanup rule | Reclaimable bytes |
| --- | ---: |
| Closed app caches | 974,819,328 |
| Homebrew cleanup | 44,441,600 |
| Browser automation caches | 0 |
| Xcode DerivedData | 86,016 |
| **Total** | **1,019,346,944** |

The capture shows the prompt to grant Full Disk Access for Trash. [Dark results](screens/v2-full/dark-results.png) · [Light results](screens/v2-full/light-results.png)
