# Apple CI build-product reuse

Issue [#282](https://github.com/openblau/made/issues/282) removes duplicate
application-host compilation between `apple/bin/build-ci.sh` and hosted tests
in `apple/bin/test.sh` (and preserves per-runner product reuse across sharded
Apple CI lanes in `.github/workflows/ci.yml`).

## Supported Xcode 27 evidence (2026-12-27)

The normal CI lane remains quiet. `apple/bin/benchmark-ci.sh` collects
non-quiet `SwiftCompile` and `CompileC` counts and wall times on the supported
Xcode 27 toolchain:

- **Reuse mode (default):** `build-ci.sh` and hosted tests share
  per-platform DerivedData (`derived-data/macos-debug` and
  `derived-data/ios-simulator-debug`).
- **Disjoint baseline mode (`--disjoint`):** `build-ci.sh` compiles into
  `derived-data-build/` and hosted tests compile into `derived-data-test/`,
  reproducing the original `#282` disjoint-DerivedData behavior on the exact
  same revision with zero scheme/target confounds.
- **`--build-only`:** isolates the 4 application builds (`Pilot`, `DroneTools`,
  `Walkie`, `Copilot`) and 4 hosted test builds (`PilotTests`, `SharedTests`,
  `CopilotTests`, `DroneTests`) cleanly from runtime test flakes, while
  follow-up `test-without-building` invocations confirm zero compilation during
  test execution.

### Paired Xcode 27.2 results on identical revision (`2d147af0`)

Measured on `Mac15,8` (Apple M3 Max, arm64, macOS 27.2.1 `26B131`, **Xcode 27.2
`27B52`**) with clean DerivedData per run and the identical pre-warmed
`BLAU_SOURCE_PACKAGES` clone cache. Raw TSV and environment artifacts are
retained in:

- Reuse: [reuse/environment.txt](apple-ci-build-reuse/reuse/environment.txt),
  [reuse/steps.tsv](apple-ci-build-reuse/reuse/steps.tsv),
  [reuse/commands.tsv](apple-ci-build-reuse/reuse/commands.tsv),
  [reuse/totals.tsv](apple-ci-build-reuse/reuse/totals.tsv)
- Disjoint baseline:
  [disjoint/environment.txt](apple-ci-build-reuse/disjoint/environment.txt),
  [disjoint/steps.tsv](apple-ci-build-reuse/disjoint/steps.tsv),
  [disjoint/commands.tsv](apple-ci-build-reuse/disjoint/commands.tsv),
  [disjoint/totals.tsv](apple-ci-build-reuse/disjoint/totals.tsv)

| Whole-lane build + test-build metric (Xcode 27.2 `27B52`) | Disjoint Baseline | Reuse (Shared) | Delta |
| --- | ---: | ---: | ---: |
| App build `SwiftCompile` / `CompileC` / total (`build-ci.sh`) | 2,387 / 34 / **2,421** | 2,387 / 34 / **2,421** | 0 |
| Hosted test build `SwiftCompile` / `CompileC` / total (`build-for-testing`) | 2,587 / 34 / **2,621** | 396 / 0 / **396** | **−2,225 (−84.9%)** |
| Combined compile units (`SwiftCompile` + `CompileC`) | **5,042** | **2,817** | **−2,225 (−44.1%)** |
| `test-without-building` compile units (`DroneTests`, `SharedTests`, `CopilotTests`) | — | **0** (3/3 passed) | 0 |
| App build script wall seconds (`steps.tsv`) | 631 s | 284 s | —\* |
| Test-build script wall seconds (`steps.tsv`) | 684 s | 229 s | —\* |
| Combined build + test-build wall seconds | 1,315 s | 513 s | —\* |

\*Compile unit counts (`SwiftCompile` + `CompileC`) are 100% deterministic for
the toolchain and revision. Wall seconds above were measured on an active
developer host (not a dedicated idle GitHub-hosted `xcode-27` VM), so wall-time
differences reflect both eliminated compilation and host-load variation; do not
treat local wall times as controlled GitHub-hosted runner timings.

| Like-for-like compile units (`build` + `build-for-testing`) | Disjoint Baseline | Reuse (Shared) | Duplicate Units Eliminated |
| --- | ---: | ---: | ---: |
| **Pilot + PilotTests** (macOS host) | 1,730 + 1,912 = **3,642** | 1,730 + 183 = **1,913** | **−1,729 (−47.5%)** |
| **Walkie + SharedTests** (iOS Simulator host + Watch/Widget) | 290 + 378 = **668** | 290 + 88 = **378** | **−290 (−43.4%)** |
| **Copilot + CopilotTests** (iPadOS Simulator host + Widget) | 206 + 216 = **422** | 206 + 10 = **216** | **−206 (−48.8%)** |
| **DroneTools + DroneTests** (macOS CLI/daemon + unit tests) | 195 + 115 = **310** | 195 + 115 = **310** | 0 *(independent targets)* |

### Verified reuse invariants

- **Zero host recompilation:** Every application host (`Pilot`, `Walkie` with
  embedded `Wingman Watch App` and `WalkieWidgets`, and `Copilot` with embedded
  `CopilotWidgets`) compiled **once** in `build-ci.sh` and **zero times**
  during hosted test compilation.
- **Zero compilation during `test-without-building`:** Executing `DroneTests`
  (`88 s`), `test.sh shared` (`SharedTests` on auto-selected standard iOS 27.2
  `iPhone 18 Pro`, `88 s`), and `test.sh plotter` (`CopilotTests` on `iPad mini
  (A20 Pro)`, `54 s`) against the reuse DerivedData compiled `0` units and
  exited `0`.
- **No stale `test-without-building`:** `apple/bin/test.sh` removes prior
  `*.xctestrun` descriptions before `build-for-testing` and runs with `set -e`,
  verified by `apple/bin/test-apple-ci-scripts.sh`.
- **Chromium & signing isolation:** `apple/bin/lib/xcodebuild-ci.sh` pins
  `-configuration Debug`, `CODE_SIGNING_ALLOWED=NO`, frozen SwiftPM lockfile
  resolution, and separate DerivedData from `apple-chromium-smoke` and release
  workflows.
- **Current CI matrix architecture:** Since `#466`, `.github/workflows/ci.yml`
  runs parallel `apple-check` lanes on the self-hosted Blau Mac mini cluster
  (with per-runner `BLAU_DERIVED_DATA` and shared `BLAU_PILOT_DERIVED_DATA`
  across Pilot shards) and runs `unit-plotter` on GitHub-hosted `xcode-27`
  (`Xcode_27.2.app`) using serial `apple/bin/test.sh plotter`.

## Reproduce

Run from a clean checkout on Xcode 27 with a pre-warmed `BLAU_SOURCE_PACKAGES`:

```bash
# Same-revision apples-to-apples compile-unit & build-time comparison:
apple/bin/benchmark-ci.sh --build-only /tmp/apple-ci-reuse
apple/bin/benchmark-ci.sh --disjoint --build-only /tmp/apple-ci-disjoint

# Full build + serial hosted-test lane (including runtime test execution):
apple/bin/benchmark-ci.sh /tmp/apple-ci-full-reuse
apple/bin/benchmark-ci.sh --disjoint /tmp/apple-ci-full-disjoint
```

To run the historical two-revision protocol (`958130b8` immediately before
`#335` vs `2a857f30` `#335`) on dedicated GitHub-hosted `xcode-27` jobs with a
shared immutable SwiftPM cache (`apple-ci-282-xcode27-shared-packages-v1`):

```bash
set -euo pipefail
tooling="$GITHUB_WORKSPACE"
target="$RUNNER_TEMP/target"
evidence="$RUNNER_TEMP/apple-ci-$TARGET_REVISION"
git -C "$tooling" worktree add --detach "$target" "$TARGET_REVISION"
cd "$target"
export BLAU_SOURCE_PACKAGES="$tooling/apple/.ci-source-packages"
"$tooling/apple/bin/benchmark-ci.sh" "$evidence"
awk -F '\t' 'NR > 1 && $3 != 0 { exit 1 }' "$evidence/steps.tsv"
cat "$evidence/environment.txt" "$evidence/steps.tsv" "$evidence/totals.tsv"
```

## Historical clean-run compile counts and local wall time (Xcode 26)

These paired measurements used Xcode 26.6 (17F113) on arm64, with DerivedData
removed and SwiftPM clones cached. Compile units are the `SwiftCompile` and
`CompileC` tasks in non-quiet build logs. The heavily loaded local host (load
average 46–330) was not a GitHub-hosted runner.

| macOS Pilot build + hosted tests | Before | After |
| --- | ---: | ---: |
| Build-step compile units | 1,445 | 1,445 |
| Test-step compile units | 1,521 | 76 |
| Total compile units | **2,966** | **1,521** |
| Run 1 wall time (build / test / total) | 82 s / 241 s / 323 s | 87 s / 51 s / 138 s |
| Run 2 wall time (build / test / total) | 56 s / 119 s / 175 s | 55 s / 45 s / 100 s |

## Historical GitHub-hosted Xcode 26 runner wall time

The following complete Apple build/test jobs ran on GitHub's `macos-26-arm64`
image with Xcode 26.6 (17F113), clean DerivedData, and cached SwiftPM packages.

| Step | [Before](https://github.com/openblau/made/actions/runs/36928564836/job/110591922182) | [After](https://github.com/openblau/made/actions/runs/36931491398/job/110601649267) |
| --- | ---: | ---: |
| Compile every application | 12 m 9 s | 11 m 20 s |
| Run unit tests | 11 m 6 s | 6 m 49 s |
| Total | **23 m 15 s** | **18 m 9 s** |
