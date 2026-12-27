# Notes editing benchmark

This report records the before/after performance and native acceptance evidence
for [#266](https://github.com/openblau/made/issues/266). The standalone harness
compiles both the current incremental editor sources and the pre-incremental
audit baseline (`4f9997cdd7ac2a5747a59891017ada29c9fc1e13`) with the exact same
fixture, workload driver, and `swiftc -O -swift-version 6` toolchain.

## Method

- **Current source:** `main` (`2d147af0733fb4fd62c4f199504ca964d54494a9` +
  #263 harness additions).
- **Pre-incremental baseline:** `4f9997cdd7ac2a5747a59891017ada29c9fc1e13`, the
  committed `#263`/`#266` audit baseline before incremental styling and gated
  reflows landed. (An earlier draft of this report cited a non-existent squashed
  SHA `86e05c6c`; `4f9997c` is the real ancestor on `main`.)
- **Harness:** `apple/Tools/NotesEditBenchmark/main.swift`, built by
  `apple/bin/benchmark-notes-editing.sh` (`swiftc -O -swift-version 6`,
  typechecked on every `apple/bin/build-ci.sh` run via `--typecheck`).
- **Metrics:** Both wall-clock time (`ContinuousClock`) and main-thread CPU time
  (`clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)`) are measured per keystroke.
  Thread CPU time excludes time spent descheduled so results stay comparable on
  active developer hosts; in our runs, median wall and thread CPU matched within
  0.03 ms across nearly every current-branch workload.
- **Fixtures & modes:**
  - **Small note:** 1 mixed-content section (438 UTF-16 units).
  - **Long note:** 120 mixed-content sections (54,791 UTF-16 units) containing
    headings, prose, emphasis, inline code, links, bare URLs, `.env` secrets,
    color chips, nested tasks, tables, fenced code, and image markup.
  - **Off-screen `edit` and `edit+layout`:** synchronous `insertText` through
    the real `MarkdownStyler` text-storage delegate, `EnvMaskController`,
    overlays, and automatic task/table reflows (`edit+layout` additionally
    forces full text-container layout). Includes the `fence delim` fallback
    case (typing ```` ``` ```` re-pairs every fence below it) and `section1
    prose` (worst-case secret offset shift above all 120 secrets).
  - **Windowed AppKit (`--windowed`):** hosts `MultiCursorTextView` inside a
    visible `NSWindow`, scrolling to the edit site and calling
    `window.layoutIfNeeded()` + `window.displayIfNeeded()` on every keystroke,
    plus IME marked-text composition (`setMarkedText` + commit), `undo()` +
    display, and multi-cursor split-into-lines (`⇧⌘L`).

## Reproduce

```sh
git worktree add --detach /tmp/made-notes-baseline \
  4f9997cdd7ac2a5747a59891017ada29c9fc1e13

# Current: all small/long workloads plus visible-window interactive profile.
MADE_BENCHMARK_OUT=/tmp/made-notes-current-build \
  apple/bin/benchmark-notes-editing.sh current all all --windowed

# Pre-incremental baseline: same runner and fixture, 4f9997c sources.
MADE_SOURCE_ROOT=/tmp/made-notes-baseline/apple \
MADE_BENCHMARK_OUT=/tmp/made-notes-baseline-build \
  apple/bin/benchmark-notes-editing.sh baseline-4f9997c all all --windowed
```

Run focused correctness independently of timing collection:

```sh
export BLAU_DERIVED_DATA=/tmp/made-notes-derived
source apple/bin/lib/xcodebuild-ci.sh
python3 apple/bin/check-cockpit-ui-boundary.py
ci_xcodebuild test "$MACOS_DERIVED_DATA" \
  -scheme PilotTests \
  -destination "$MACOS_DESTINATION" \
  -only-testing:PilotTests/MarkdownStylerIncrementalTests \
  -only-testing:PilotTests/NotesEditingSmokeTests \
  -only-testing:PilotTests/NoteDisplayTitleTests \
  -only-testing:PilotTests/NotesTableReflowCaretTests \
  -only-testing:PilotTests/NativeNotesTests \
  -only-testing:PilotTests/NotesSecurityBoundaryTests \
  -only-testing:PilotTests/MarkdownTableFormatterTests \
  -only-testing:PilotTests/MarkdownImageTests
```

## Results (2026-12-27)

Collected on `Mac15,8` (Apple M3 Max, 16 cores, 128 GiB RAM, macOS 27.2.1
`26B131`, Xcode 27.2 `27B52`, Swift 6.4.2) in two alternating runs
(`current-1` → `baseline-1` → `current-2` → `baseline-2`) after pre-compiling
both binaries. Raw logs and host metadata are retained in
[notes-editing/environment.txt](notes-editing/environment.txt),
[current-run-1.log](notes-editing/current-run-1.log),
[baseline-4f9997c-run-1.log](notes-editing/baseline-4f9997c-run-1.log),
[current-run-2.log](notes-editing/current-run-2.log), and
[baseline-4f9997c-run-2.log](notes-editing/baseline-4f9997c-run-2.log).

### Long mixed-content note (120 sections, 54,791 UTF-16 units)

Values show **Run 1 / Run 2** main-thread CPU medians (and Run 1 / Run 2 wall
medians for Current). Speed-up compares mean of Run 1 & Run 2 thread CPU
medians.

| Workload | Baseline `4f9997c` CPU (ms) | Current CPU (ms) | Current Wall (ms) | Speed-up (CPU) |
| --- | ---: | ---: | ---: | ---: |
| `styler only` prose | 42.78 / 65.96 | **0.269 / 0.243** | 0.268 / 0.243 | **~212×** |
| `edit` prose | 533.76 / 664.29 | **0.616 / 0.681** | 0.616 / 0.682 | **~924×** |
| `edit` table cell | 533.69 / 1,080.27 | **0.698 / 0.708** | 0.697 / 0.707 | **~1,148×** |
| `edit` task text | 530.94 / 729.55 | **0.674 / 1.002** | 0.673 / 1.000 | **~752×** |
| `edit` fenced code | 582.54 / 583.15 | **0.549 / 0.567** | 0.549 / 0.566 | **~1,045×** |
| `edit` section1 prose (above 120 secrets) | 551.66 / 593.74 | **0.674 / 0.571** | 0.673 / 0.570 | **~920×** |
| `edit` task toggle (live reorder) | 646.22 / 593.53 | **1.420 / 1.203** | 1.418 / 1.202 | **~473×** |
| `edit` fence delim *(full-pass fallback)* | 647.44 / 583.00 | **14.628 / 12.167** | 14.658 / 12.192 | **~46×** |
| `edit+layout` prose | 646.17 / 637.48 | **0.952 / 0.504** | 0.951 / 0.504 | **~882×** |
| `edit+layout` table cell | 1,058.61 / 575.88 | **0.732 / 0.598** | 0.732 / 0.605 | **~1,229×** |
| `edit+layout` task text | 902.92 / 716.54 | **0.550 / 0.524** | 0.550 / 0.525 | **~1,508×** |
| `edit+layout` fenced code | 965.27 / 700.84 | **0.521 / 0.520** | 0.520 / 0.519 | **~1,600×** |
| `edit+layout` section1 prose | 566.21 / 592.47 | **0.534 / 0.442** | 0.533 / 0.441 | **~1,187×** |
| `edit+layout` task toggle | 628.25 / 591.70 | **1.404 / 0.982** | 1.409 / 0.981 | **~511×** |
| `edit+layout` fence delim *(fallback)* | 799.53 / 745.26 | **1.425 / 0.922** | 1.421 / 0.920 | **~658×** *(p95 67.8 ms)* |
| `caret move` (16 hops across note) | 8.457 / 6.368 | **0.094 / 0.080** | 0.093 / 0.080 | **~85×** |
| `initial style` (cold open, n=5) | 1,895.74 / 1,351.42 | **62.702 / 52.316** | 62.804 / 54.595 | **~28×** |

### Windowed AppKit interactive profile (120 sections, visible `NSWindow`)

Includes `window.layoutIfNeeded()` and `window.displayIfNeeded()` on every
interaction:

| Interactive workload | Baseline `4f9997c` CPU (ms) | Current CPU (ms) | Current Wall (ms) | Speed-up (CPU) |
| --- | ---: | ---: | ---: | ---: |
| `windowed` prose | 677.71 / 538.07 | **0.787 / 1.387** | 0.786 / 1.386 | **~559×** |
| `windowed` table cell | 603.98 / 629.96 | **0.953 / 0.948** | 0.952 / 0.948 | **~649×** |
| `windowed` task text | 567.58 / 692.68 | **0.924 / 1.092** | 0.923 / 1.091 | **~625×** |
| `windowed` fence delim *(fallback)* | 737.49 / 825.77 | **2.222 / 2.576** | 2.221 / 2.572 | **~326×** *(p95 34.1 ms)* |
| `windowed` IME compose + commit | 1,220.75 / 759.45 | **1.537 / 1.954** | 1.545 / 1.954 | **~567×** |
| `windowed` undo + display | 1,059.69 / 573.58 | **0.755 / 0.894** | 0.759 / 0.894 | **~990×** |
| `windowed` multi-cursor (`⇧⌘L`) | 0.057 / 0.043 | **0.047 / 0.056** | 0.047 / 0.056 | **~1.0×** |

### Small mixed-content note (1 section, 438 UTF-16 units)

| Workload | Baseline `4f9997c` CPU (ms) | Current CPU (ms) | Speed-up (CPU) |
| --- | ---: | ---: | ---: |
| `styler only` prose | 0.450 / 0.562 | **0.045 / 0.036** | **~12.5×** |
| `edit` prose | 3.227 / 2.966 | **0.274 / 0.217** | **~12.6×** |
| `edit` table cell | 2.413 / 2.224 | **0.277 / 0.231** | **~9.1×** |
| `edit` task text | 2.619 / 1.957 | **0.265 / 0.219** | **~9.5×** |
| `edit` fenced code | 3.540 / 2.785 | **0.264 / 0.212** | **~13.3×** |
| `edit` fence delim | 3.546 / 3.387 | **0.779 / 0.561** | **~5.2×** |
| `edit` task toggle | 3.377 / 2.660 | **0.615 / 0.522** | **~5.3×** |
| `edit+layout` prose | 2.624 / 2.378 | **0.289 / 0.216** | **~9.9×** |
| `initial style` | 5.931 / 5.552 | **1.041 / 0.918** | **~5.9×** |

### Fallback cases and correctness

- **Full-pass fallback:** Typing the third backtick of a new ```` ``` ````
  delimiter in section 60 re-pairs every subsequent fence in the 120-section
  note, exceeding `MarkdownStyler.fullPassFraction` (50%) and triggering a
  single full styling pass (`25.4 ms` CPU in `edit`, `67.8 ms` CPU in
  `edit+layout`, `34.1 ms` CPU in `windowed`). Even this worst-case fallback is
  an order of magnitude faster than `4f9997c` (`647–800 ms`) thanks to the
  literal fence scanner, 128-bit `ASCIIMask` regex prefilter, coordinate-mapped
  `EnvMaskController`, and viewport-scoped overlays.
- **First-keystroke layout settle:** In off-screen `edit` mode, the first
  keystroke after `Editor` setup in a 120-section note includes one initial
  non-contiguous layout pass (`5–15 ms`), after which steady-state keystrokes
  run in `0.55–0.70 ms`.
- **Correctness:** All 8 focused Notes suites in `PilotTests` passed — **70
  tests (95 runs including parameterized cases), 0 failures, 0 skips**:
  `MarkdownStylerIncrementalTests` (10 tests / 27 runs, including 400-step
  randomized equivalence against full pass), `NotesEditingSmokeTests` (23 tests
  / 28 runs, covering undo/redo, multi-cursor `⇧⌘L`, IME marked-text defer &
  commit, selection preservation, secret masking, and emphasis concealment),
  `NoteDisplayTitleTests` (5), `NotesTableReflowCaretTests` (4),
  `NativeNotesTests` (9 / 12 runs), `NotesSecurityBoundaryTests` (4),
  `MarkdownTableFormatterTests` (6), and `MarkdownImageTests` (9).

## Scope limits

- The host was an active developer Mac (1-minute load average 11.8–20.6 on 16
  cores); thread CPU time is therefore reported alongside wall time as the
  load-invariant primary comparison.
- `--windowed` exercises real AppKit `NSWindow` layout, `displayIfNeeded()`,
  `setMarkedText`, `insertText`, `undo()`, and `performKeyEquivalent` (`⇧⌘L`),
  but does not substitute for physical hardware input-method testing (e.g.,
  live Japanese/Chinese IME candidate-window sessions in a launched Pilot
  window) or GPU/WindowServer compositor frame delivery measurements.
