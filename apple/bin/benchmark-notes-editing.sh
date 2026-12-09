#!/usr/bin/env bash
# Profiles main-thread Notes edit latency (issue #266). Compiles the Notes
# editor sources with apple/Tools/NotesEditBenchmark/main.swift as an optimized
# command-line tool and prints raw per-keystroke samples, median, and p95 for a
# small note and a long mixed-content note. Not part of CI: timings depend on
# the machine. Set MADE_SOURCE_ROOT to another checkout's apple directory to
# compile its production sources with this runner.
#
# Usage: apple/bin/benchmark-notes-editing.sh [label] [workload] [all|small|long]
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_ROOT="${MADE_SOURCE_ROOT:-$APPLE_ROOT}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/made-clang-module-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

sources=(
  MarkdownStyler EnvSecret ColorChip MarkdownImage MarkdownTableFormatter
  MarkdownImagePreview NoteCaretAnchor
)
if [[ -f "$SOURCE_ROOT/Sources/Pilot/NotesEditorTextView.swift" ]]; then
  sources+=(NotesEditorTextView NotesGutter NotesTextReflow)
else
  sources+=(MultiCursorTextView NoteEditorOverlays)
fi
paths=("$APPLE_ROOT/Tools/NotesEditBenchmark/main.swift")
for source in "${sources[@]}"; do paths+=("$SOURCE_ROOT/Sources/Pilot/$source.swift"); done
if [[ -f "$SOURCE_ROOT/Sources/Shared/LiquidGlassMetrics.swift" ]]; then
  paths+=("$SOURCE_ROOT/Sources/Shared/LiquidGlassMetrics.swift")
fi

flags=(-O -swift-version 6)
if grep -q 'var secretMatches:' "$SOURCE_ROOT/Sources/Pilot/MarkdownStyler.swift"; then
  flags+=(-D NOTES_EDITOR_HAS_STRUCTURE_INDEX)
fi

SWIFT_VERSION="$(xcrun swiftc --version 2>&1)"
HASH="$({
  printf '%s\n' "$SWIFT_VERSION"
  printf '%s\0' "${flags[@]}"
  shasum -a 256 "${paths[@]}"
} | shasum -a 256 | awk '{print $1}')"

if [[ -n "${MADE_BENCHMARK_OUT:-}" ]]; then
  CACHE_DIR="$MADE_BENCHMARK_OUT"
else
  CACHE_DIR="${BLAU_NOTES_BENCHMARK_CACHE:-$APPLE_ROOT/.build/notes-edit-benchmark}"
fi
mkdir -p "$CACHE_DIR"
BIN="$CACHE_DIR/notes-edit-${HASH:0:16}"

printf 'Source root: %s\n' "$SOURCE_ROOT"
if [[ ! -x "$BIN" ]]; then
  TMP_BIN="$CACHE_DIR/.notes-edit-${HASH:0:16}.$$.tmp"
  trap 'rm -f "$TMP_BIN"' EXIT
  xcrun swiftc "${flags[@]}" -o "$TMP_BIN" "${paths[@]}"
  mv -f "$TMP_BIN" "$BIN"
  trap - EXIT
fi
exec "$BIN" "$@"
