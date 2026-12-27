#!/usr/bin/env bash
set -euo pipefail

# Re-signs embedded command-line helper tools in Pilot.app/Contents/Helpers with
# hardened runtime, zero entitlements, and the same identity/timestamp policy as
# embed-sparkle.sh and assemble-chromium-runtime.sh. Xcode 27 injects
# com.apple.application-identifier onto macOS tool targets even with
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO; re-signing here removes that synthetic
# entitlement so validate-chromium-archive.sh's strict empty-entitlements check
# passes on both ad-hoc Chromium smoke and Developer ID release builds.

fail() {
  printf 'Pilot helper signing error: %s\n' "$*" >&2
  exit 1
}

if [[ "${CODE_SIGNING_ALLOWED:-YES}" == "NO" ]]; then
  exit 0
fi

for tool in codesign file find; do
  command -v "$tool" >/dev/null 2>&1 || fail "missing required tool: $tool"
done

APP="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
[[ -d "$APP/Contents" ]] || fail "invalid app bundle: $APP"

helpers="$APP/Contents/Helpers"
[[ -d "$helpers" ]] || exit 0

identity="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
[[ -n "$identity" ]] || identity=-
timestamp_argument="--timestamp=none"
if [[ "$identity" != "-" &&
      ( "${BLAU_CHROMIUM_CODESIGN_TIMESTAMP:-NO}" == "YES" ||
        "${ACTION:-}" == "install" ) ]]; then
  timestamp_argument="--timestamp"
fi

while IFS= read -r helper; do
  if file "$helper" | grep -q 'Mach-O'; then
    codesign --force --sign "$identity" --options runtime \
      "$timestamp_argument" "$helper"
  fi
done < <(find "$helpers" -maxdepth 1 -type f -print | LC_ALL=C sort)

printf 'Signed embedded helpers in %s\n' "$APP"
