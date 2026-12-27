#!/usr/bin/env bash
# Compares AgenticUsageLoader performance across revisions (GitHub issue #267).
# Compiles the loader sources from MADE_SOURCE_ROOT (default: this checkout's
# apple/) with apple/Tools/UsageBenchmark/main.swift using -O -whole-module-optimization
# and measures cold load, unchanged refresh, 1-record append, and cooperative
# cancellation on the 65,536-record four-provider corpus.
#
# Usage:
#   apple/bin/benchmark-agentic-usage-baseline.sh [--typecheck] [label] [iterations] [output.json]
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_ROOT="${MADE_SOURCE_ROOT:-$APPLE_ROOT}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/made-clang-module-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

TYPECHECK=0
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --typecheck)
      TYPECHECK=1
      shift
      ;;
    *)
      ARGS+=("$1")
      shift
      ;;
  esac
done

paths=(
  "$APPLE_ROOT/Tools/UsageBenchmark/main.swift"
  "$SOURCE_ROOT/Sources/Pilot/AgenticUse/AgenticUsageRecord.swift"
  "$SOURCE_ROOT/Sources/Pilot/AgenticUse/AgenticUsageLoader.swift"
)
for optional in AgenticUsagePricing.swift GeminiUsageLog.swift; do
  if [[ -f "$SOURCE_ROOT/Sources/Pilot/AgenticUse/$optional" ]]; then
    paths+=("$SOURCE_ROOT/Sources/Pilot/AgenticUse/$optional")
  fi
done

flags=(-swift-version 6 -parse-as-library)
if grep -q 'var parsedByteCount:' "$SOURCE_ROOT/Sources/Pilot/AgenticUse/AgenticUsageLoader.swift"; then
  flags+=(-D USAGE_LOADER_INCREMENTAL)
fi

if [[ "$TYPECHECK" == 1 ]]; then
  exec xcrun swiftc -typecheck "${flags[@]}" "${paths[@]}"
fi

flags=(-O -whole-module-optimization "${flags[@]}")
SWIFT_VERSION="$(xcrun swiftc --version 2>&1)"
HASH="$({
  printf '%s\n' "$SWIFT_VERSION"
  printf '%s\0' "${flags[@]}"
  shasum -a 256 "${paths[@]}"
} | shasum -a 256 | awk '{print $1}')"

CACHE_DIR="${MADE_BENCHMARK_OUT:-${BLAU_USAGE_BASELINE_CACHE:-$APPLE_ROOT/.build/usage-baseline-benchmark}}"
mkdir -p "$CACHE_DIR"
BIN="$CACHE_DIR/usage-bench-${HASH:0:16}"

if [[ ! -x "$BIN" ]]; then
  TMP_BIN="$CACHE_DIR/.usage-bench-${HASH:0:16}.$$.tmp"
  trap 'rm -f "$TMP_BIN"' EXIT
  xcrun swiftc "${flags[@]}" -o "$TMP_BIN" "${paths[@]}"
  mv -f "$TMP_BIN" "$BIN"
  trap - EXIT
fi

MADE_USAGE_BENCH_SOURCE_ROOT="$SOURCE_ROOT" exec "$BIN" "${ARGS[@]}"
