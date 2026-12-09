# Clean review for orphaned Hub files and worktree builds

## What Clean offers

- **AI models.** Clean checks the default Hub cache for snapshot links across repositories. It matches each link's final file, including links through a repository's blob store into the shared sharded store. A regular 40- or 64-character hash file in a private store, or a 64-character hash file in the matching shared shard, can qualify after 24 hours. Same-directory `.lock` and `.refs` files can move only in the payload's reviewed group. An incomplete download, recent or open companion file, held model slot, or incomplete Hub walk keeps the affected files in place. An unreadable snapshot blocks the orphan rule for the entire Hub.
- **Developer.** Clean reviews `.build` and `build` directly inside Git worktrees under `~/.t3/worktrees/*/*`. It checks the Git root, worktree status, tracked paths, open files, and the working directories of active Swift and Xcode builds. It uses the build directory's modification time for the 24-hour cutoff. Build folders containing nested repositories stay in Keep unless every repository passes the package checks below.
- Both rules use the existing unchecked review rows, revalidate before moving, and use the existing Trash and Restore workflow. The storage summaries expose allocated bytes by rule under each category. `reclaimable_space` accepts the existing category filter. `clean_review` accepts `area: "storage"` and reads the same summary. Both report aggregate data without filenames or paths.

## Verification

A MacPulse heavy-build slot covered the serial build and test runs. The slot was released and its absence verified. Build caches, fixtures, captures, and tool logs were kept in the checkout's ignored `.build` directory.

```text
swift build
Build complete! (7.69 sec)

swift test
Test Suite 'All tests' passed
Executed 88 tests, with 1 test skipped and 0 failures (0 unexpected) in 22.504 (22.514) seconds
```

The skipped opt-in native Trash test writes to the real home Trash. An in-checkout fixture exercised the two new rules through move and transaction restore, covering one build folder and a blob with two sidecars. The tests also covered private and shared orphans, a cross-repository snapshot link, recent files, open files, an unreadable snapshot directory, a held model slot, a newly added reference, a dirty worktree, an active build process, tracked build files, and a nested repository. [Build log](../.build/clean-fixtures/swift-build.log) · [Test log](../.build/clean-fixtures/swift-test.log)

The app's `--render-clean-v2` mode used `--fixture-home` to scan generated files and a linked Git worktree in isolation. Both 760 × 1180 category captures were inspected. The AI models row showed **No downloaded model uses this file.** The Developer row showed **Older build output from a clean Git worktree.** Both checkboxes were empty and each panel showed **0 selected**. The fixture files were still present after rendering. [Both categories](../.build/clean-fixtures/render/screens/dark-storage-review.png) · [AI models](../.build/clean-fixtures/render/screens/dark-ai_models.png) · [Developer](../.build/clean-fixtures/render/screens/dark-developer.png)

The built MCP server read the isolated publication over standard input and output. `reclaimable_space` with the AI models filter reported 3,145,728 bytes for the orphan rule. `clean_review` with the storage area reported that amount and 5,242,880 bytes for the worktree rule. Both responses were fresh. [Estimate](../.build/clean-fixtures/render/estimate.json) · [Storage review](../.build/clean-fixtures/render/review.json)

## SwiftPM-managed checkouts

The worktree build rule accepts a clean checkout directly under SwiftPM's `checkouts` or Xcode's `SourcePackages/checkouts` when its directory name matches a dependency's `subpath` in the adjacent `workspace-state.json`. Clean checks the checkout root and asks Git for status, including untracked files and submodule changes. An entry under the corresponding `repositories` directory must be a bare mirror and have readable workspace state. Clean uses Git's bare-repository query for mirrors and accepts hashed directory names. It repeats the package checks before moving a reviewed build.

The rule reads the workspace state as a regular JSON file of at most 1 MiB with an `object.dependencies` array. It uses the stored checkout path as the name and reads Xcode's state next to its package directories. An unsupported repository path, missing or malformed state, absent dependency, local changes, Git error, or timeout keeps the whole build. The existing nested Git protections still apply to the other Clean rules.

A heavy-build slot covered verification and was released. The first run inherited the system temporary directory for pre-existing tests. The passing run directed temporary files into the checkout. The new Clean tests used the package's `#filePath` fixture helper in both runs. They covered SwiftPM and Xcode layouts, unknown and dirty checkouts, missing and corrupt state, a non-bare repository in `repositories`, an unrelated nested repository, and Git failure and timeout. A fixture moved and restored a qualified build, and a second move attempt refused a checkout edited after review.

```text
swift build
Build complete! (3.38 sec)

swift test
Test Suite 'All tests' passed
Executed 94 tests, with 1 test skipped and 0 failures (0 unexpected) in 28.488 (28.498) seconds
```

The skipped test is the opt-in native Trash test. [Build log](../.build/clean-fixtures/swiftpm-build.log) · [Test log](../.build/clean-fixtures/swiftpm-test.log)

The 760 × 1180 Developer render was inspected at its native dimensions. It showed the fixture build with a checkout and a bare mirror as **Safe**, with **0 selected**. Its isolated storage summary reported 5,468,160 allocated candidate bytes. [Developer screenshot](../.build/clean-fixtures/swiftpm-render/screens/dark-developer.png)

A read-only scan of the real worktrees completed with 0 qualifying builds and 0 allocated bytes. [Aggregate scan output](../.build/clean-fixtures/read-only-worktree-count.log)
