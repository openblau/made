# Agentic usage loader benchmark

This report records the reproducible multi-provider benchmark and before/after
comparison evidence for [#267](https://github.com/openblau/made/issues/267).
The `AgenticUsagePerformanceTests` suite in `PilotTests` is opt-in (every test
skips unless `MADE_USAGE_BENCHMARK_OUTPUT` is set), and
`apple/bin/benchmark-agentic-usage-baseline.sh` compares the current
incremental loader directly against the pre-incremental `4f9997c` audit
baseline on the identical four-provider corpus.

## Corpus and workloads

Each workload creates a deterministic synthetic corpus of **16,384 records per
provider** for Claude, Codex, Grok, and Kimi: **65,536 records** across four
JSONL files (12.87 MB in `AgenticUsagePerformanceTests`; 16.22 MB in the
`4f9997c` baseline comparison, which uses Codex's cumulative `turn_context` +
`token_count` format supported by both revisions). Files contain only local
fixture data and never touch the network.

- **Cold load:** a fresh in-memory loader parses all four files on every
  measured iteration, asserting exact record count and parsed byte count.
- **Unchanged refresh:** an unmeasured initial load precedes repeated
  refreshes; every iteration must return all 65,536 records with `changed ==
  false` and `parsedByteCount == 0`.
- **Small append:** an unmeasured initial load precedes one-record Kimi appends
  (147 bytes each, file writing excluded from timing); every current-branch
  iteration must parse exactly `147` bytes and retain the exact cumulative
  record count.
- **Cancellation:** each iteration starts a fresh load, waits for the scan to
  begin (`scanned == 0`), cancels the task, measures elapsed wall and process
  CPU time until `CancellationError` returns, and verifies a follow-up recovery
  load returns all 65,536 records.

## Reproduce

Hosted XCTest suite (3 fresh runs, 5 iterations each):

```sh
MADE_USAGE_BENCHMARK_ITERATIONS=5 \
  apple/bin/benchmark-agentic-usage.sh /tmp/made-usage-benchmark-run-1
```

Direct before/after comparison against pre-incremental baseline `4f9997c`:

```sh
git worktree add --detach /tmp/made-usage-baseline \
  4f9997cdd7ac2a5747a59891017ada29c9fc1e13

apple/bin/benchmark-agentic-usage-baseline.sh current 5 /tmp/usage-current.json
MADE_SOURCE_ROOT=/tmp/made-usage-baseline/apple \
  apple/bin/benchmark-agentic-usage-baseline.sh baseline-4f9997c 5 /tmp/usage-baseline.json
```

## Results (2026-12-27)

Recorded on `Mac15,8` (Apple M3 Max, 16 cores, 128 GiB RAM, macOS 27.2.1
`26B131`, Xcode 27.2 `27B52`, Swift 6.4.2). Both wall-clock time and multi-core
process CPU time (`getrusage(RUSAGE_SELF)`) are retained in the raw JSON
artifacts under `docs/benchmarks/agentic-usage/`.

### Hosted `AgenticUsagePerformanceTests` — three fresh runs

Three independent runs of `apple/bin/benchmark-agentic-usage.sh` (`Debug` with
`-O -whole-module-optimization`, parallel testing disabled, 5 iterations per
workload, 65,536 records / 12,866,152 bytes). Raw JSON artifacts:
[run-1](agentic-usage/run-1/environment.json),
[run-2](agentic-usage/run-2/environment.json), and
[run-3](agentic-usage/run-3/environment.json).

| Workload | Run 1 Wall / CPU med (ms) | Run 2 Wall / CPU med (ms) | Run 3 Wall / CPU med (ms) | p95 Wall across runs (ms) | Observation |
| --- | ---: | ---: | ---: | ---: | --- |
| **Cold load** | **24.10** / 42.58 | **24.57** / 43.44 | **23.33** / 40.99 | 24.10–25.02 | 12,866,152 B parsed; 65,536 records |
| **Unchanged refresh** | **0.099** / 0.290 | **0.155** / 0.519 | **0.131** / 0.443 | 0.167–0.255 | `changed = false`; **0 B** parsed |
| **Small append** (1 record) | **0.270** / 0.479 | **0.431** / 0.788 | **0.274** / 0.488 | 5.730–6.491\* | **147 B** parsed; 65,537–65,541 records |
| **Cancellation** | **0.183** / 0.947 | **0.145** / 0.951 | **0.212** / 0.856 | 0.315–0.470 | `didCancel = true` (15/15); full recovery |

\*Iteration 1 of `small-append` lazily builds the in-memory `dedupBest` index
once (~5.7–6.5 ms), after which subsequent appends complete in **0.27–0.43 ms**
wall (`0.48–0.79 ms` CPU) via O(Δ log N) delta merge without copying the 65,536-
record array.

### Before/after comparison: `4f9997c` vs current (standalone `-O -wmo`)

Two alternating runs (`current-1` → `baseline-1` → `current-2` → `baseline-2`,
5 iterations per workload, 65,536 records / 16,215,470 bytes including
cumulative Codex `token_count` state). Raw JSON artifacts:
[baseline-comparison-environment.txt](agentic-usage/baseline-comparison-environment.txt),
[standalone-current-run-1.json](agentic-usage/standalone-current-run-1.json),
[standalone-baseline-4f9997c-run-1.json](agentic-usage/standalone-baseline-4f9997c-run-1.json),
[standalone-current-run-2.json](agentic-usage/standalone-current-run-2.json),
[standalone-baseline-4f9997c-run-2.json](agentic-usage/standalone-baseline-4f9997c-run-2.json).

| Workload | Baseline `4f9997c` Wall (R1/R2) | Current Wall (R1/R2) | Baseline CPU (R1/R2) | Current CPU (R1/R2) | Bytes Parsed (Before → After) | Speed-up (Wall / CPU) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Cold load** | 259.19 / 245.07 ms | **28.04 / 34.10 ms** | 674.96 / 651.01 ms | **52.02 / 62.11 ms** | 16,215,470 B → 16,215,470 B | **~8.1× / ~11.6×** |
| **Unchanged refresh** | 11.39 / 15.16 ms | **0.145 / 0.169 ms** | 11.38 / 15.14 ms | **0.470 / 0.437 ms** | 0 B → 0 B | **~85× / ~29×** |
| **Small 1-record append** | 90.17 / 84.96 ms | **0.446 / 0.599 ms** | 89.53 / 84.91 ms | **0.803 / 0.969 ms** | 2,408,595 B → **147 B** | **~168× / ~98×** |
| **Cooperative cancellation** | 228.10 / 261.15 ms | **0.162 / 0.123 ms** | 648.43 / 740.70 ms | **0.461 / 0.335 ms** | cancelled 10/10 (both) | **~1,717× / ~1,745×** |

Key takeaways:
- **Append I/O reduction:** Appending 1 Kimi record now reads and parses **147
  bytes** instead of re-reading and re-parsing the entire **2,408,595-byte**
  file (**16,385× fewer bytes**), and skips full-corpus merge/re-sort.
- **Cooperative cancellation:** `4f9997c` had no cancellation checkpoints inside
  per-file scanning/decoding, so cancelling an active scan still burned
  `648–741 ms` of CPU (`228–261 ms` wall) finishing in-flight files. Current
  checkpoints abort in **`0.12–0.21 ms` wall (`0.34–0.95 ms` CPU)** and leave
  the cache intact for full recovery.
- **Retained bounds:** The bounded streaming design from #295 (16 MiB
  `maxLineBytes`, 256 MiB / 5,000,000-record persisted cache caps, regular-file
  `lstat` checks) is preserved intact.

## Correctness

All 7 focused Agentic Usage suites in `PilotTests` passed — **75 tests (75
runs), 0 failures, 0 skips**: `AgenticUsageCacheTests` (6),
`AgenticUsageIncrementalTests` (6, including cross-file equal-`outputTokens`
dedup tie parity), `AgenticUsageCancellationTests` (7, including delta-merge
cancellation recovery and sort/snapshot cancellation),
`AgenticUsageProviderTests` (31), `AgenticUseChartSelectionTests` (1),
`CursorUsageHistoryTests` (12), and `GeminiUsageTests` (12).

## Scope limits

- Measurements reflect loader-cold in-memory runs on cached local SSD files,
  not cold OS buffer-cache I/O.
- The Mac host had active background desktop/VM load during collection (see
  `load_before`/`load_after` in each `environment.json`), so both wall-clock
  and process CPU times are reported together.
