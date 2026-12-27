#!/usr/bin/env bash
# Profiles main-thread Notes edit latency (issue #266). Compiles the Notes
# editor sources with apple/Tools/NotesEditBenchmark/main.swift as an optimized
# command-line tool and prints raw per-keystroke samples, wall/CPU median, and
# p95 for a small note and a long mixed-content note. Not part of CI runtime:
# timings depend on the machine, while --typecheck is run from build-ci.sh so
# the harness never drifts. Set MADE_SOURCE_ROOT to another checkout's apple
# directory (e.g. pre-incremental baseline 4f9997c) to compile its production
# sources with this runner.
#
# Usage: apple/bin/benchmark-notes-editing.sh [--typecheck] [label] [workload] [all|small|long] [--windowed]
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

if [[ -n "${MADE_BENCHMARK_OUT:-}" ]]; then
  CACHE_DIR="$MADE_BENCHMARK_OUT"
else
  CACHE_DIR="${BLAU_NOTES_BENCHMARK_CACHE:-$APPLE_ROOT/.build/notes-edit-benchmark}"
fi
mkdir -p "$CACHE_DIR"

sources=(
  MarkdownStyler EnvSecret ColorChip MarkdownImage MarkdownTableFormatter
)
for optional in MarkdownImagePreview NoteCaretAnchor; do
  if [[ -f "$SOURCE_ROOT/Sources/Pilot/$optional.swift" ]]; then
    sources+=("$optional")
  fi
done

paths=("$APPLE_ROOT/Tools/NotesEditBenchmark/main.swift")
for source in "${sources[@]}"; do
  paths+=("$SOURCE_ROOT/Sources/Pilot/$source.swift")
done

if [[ -f "$SOURCE_ROOT/Sources/Pilot/NotesEditorTextView.swift" ]]; then
  paths+=(
    "$SOURCE_ROOT/Sources/Pilot/NotesEditorTextView.swift"
    "$SOURCE_ROOT/Sources/Pilot/NotesGutter.swift"
    "$SOURCE_ROOT/Sources/Pilot/NotesTextReflow.swift"
  )
elif [[ -f "$SOURCE_ROOT/Sources/Pilot/MultiCursorTextView.swift" ]]; then
  paths+=(
    "$SOURCE_ROOT/Sources/Pilot/MultiCursorTextView.swift"
    "$SOURCE_ROOT/Sources/Pilot/NoteEditorOverlays.swift"
  )
elif [[ -f "$SOURCE_ROOT/Sources/Pilot/NotesView.swift" ]]; then
  # Pre-extraction baseline (e.g. 4f9997c): MultiCursorTextView and its pure
  # AppKit helpers live in the tail of NotesView.swift starting at GutterButton.
  notes_view="$SOURCE_ROOT/Sources/Pilot/NotesView.swift"
  tail_hash="$(shasum -a 256 "$notes_view" | awk '{print substr($1, 1, 16)}')"
  extracted="$CACHE_DIR/NotesViewAppKitSlice-${tail_hash}.swift"
  if [[ ! -f "$extracted" ]]; then
    tmp_extracted="$CACHE_DIR/.NotesViewAppKitSlice-${tail_hash}.$$.tmp"
    {
      printf 'import AppKit\nimport Foundation\nimport ImageIO\n\n'
      awk '
        /^private final class GutterButton:/ { emitting = 1 }
        emitting && /^private struct [A-Za-z0-9_]+: View/ { exit }
        emitting { print }
      ' "$notes_view"
    } > "$tmp_extracted"
    mv -f "$tmp_extracted" "$extracted"
  fi
  paths+=("$extracted")
fi

if [[ -f "$SOURCE_ROOT/Sources/Shared/LiquidGlassMetrics.swift" ]]; then
  paths+=("$SOURCE_ROOT/Sources/Shared/LiquidGlassMetrics.swift")
fi

flags=(-swift-version 6)
if grep -q 'var secretMatches:' "$SOURCE_ROOT/Sources/Pilot/MarkdownStyler.swift"; then
  flags+=(-D NOTES_EDITOR_HAS_STRUCTURE_INDEX)
fi
if grep -q 'func applyAutomaticReflows(' "${paths[@]:1}"; then
  flags+=(-D NOTES_EDITOR_HAS_AUTO_REFLOWS)
fi

if [[ "$TYPECHECK" == 1 ]]; then
  exec xcrun swiftc -typecheck "${flags[@]}" "${paths[@]}"
fi

flags=(-O "${flags[@]}")
SWIFT_VERSION="$(xcrun swiftc --version 2>&1)"
HASH="$({
  printf '%s\n' "$SWIFT_VERSION"
  printf '%s\0' "${flags[@]}"
  shasum -a 256 "${paths[@]}"
} | shasum -a 256 | awk '{print $1}')"

BIN="$CACHE_DIR/notes-edit-${HASH:0:16}"

printf 'Source root: %s\n' "$SOURCE_ROOT"
if [[ ! -x "$BIN" ]]; then
  TMP_BIN="$CACHE_DIR/.notes-edit-${HASH:0:16}.$$.tmp"
  trap 'rm -f "$TMP_BIN"' EXIT
  xcrun swiftc "${flags[@]}" -o "$TMP_BIN" "${paths[@]}"
  mv -f "$TMP_BIN" "$BIN"
  trap - EXIT
fi
exec "$BIN" "${ARGS[@]}"
