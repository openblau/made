#!/usr/bin/env bash
set -euo pipefail

# Re-signs embedded command-line helper tools inside Pilot.app with hardened
# runtime, Pilot's signing identity/timestamp policy, and zero entitlements.
# Xcode 27 injects com.apple.application-identifier into tool targets even when
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO, which violates validate-chromium-archive.sh.

fail() {
  printf 'Pilot helper signing error: %s\n' "$*" >&2
  exit 1
}

if [[ "${CODE_SIGNING_ALLOWED:-YES}" == "NO" ]]; then
  exit 0
fi

command -v codesign >/dev/null 2>&1 || fail "missing required tool: codesign"

APP="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
helper="$APP/Contents/Helpers/pilot-route"
[[ -x "$helper" ]] || fail "embedded helper not found: $helper"

identity="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
[[ -n "$identity" ]] || identity="-"

signing=(--force --options runtime --sign "$identity")
if [[ "$identity" != "-" &&
      ( "${BLAU_CHROMIUM_CODESIGN_TIMESTAMP:-NO}" == "YES" ||
        "${ACTION:-}" == "install" ) ]]; then
  signing+=(--timestamp)
else
  signing+=(--timestamp=none)
fi

codesign "${signing[@]}" "$helper"
