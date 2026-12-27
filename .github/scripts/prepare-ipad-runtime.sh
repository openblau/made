#!/usr/bin/env bash
# Some minis have only the iPhone Duo variant of iOS 27.2. Ask for the
# standard Apple silicon build explicitly, since both report version 27.2.
set -euo pipefail

ipad_support() {
  xcrun simctl list runtimes available --json | jq '
    any(.runtimes[]; .isAvailable and .platform == "iOS" and
      any(.supportedDeviceTypes[]?; .productFamily == "iPad"))
  '
}

# Both runners on a mini share CoreSimulator. Check under the lock so a
# concurrent job can reuse the runtime as soon as installation finishes.
mkdir -p "$HOME/Library/Caches/blau-ci"
exec 9>"$HOME/Library/Caches/blau-ci/ipad-runtime.lock"
/usr/bin/lockf 9
supported="$(ipad_support)"
if [[ "$supported" == false ]]; then
  xcodebuild -downloadPlatform iOS -buildVersion 24B8117 -architectureVariant arm64
  supported="$(ipad_support)"
fi
if [[ "$supported" != true ]]; then
  echo "::error::No iPad-capable iOS runtime on $(hostname -s) after checking for build 24B8117." >&2
  xcrun simctl list runtimes >&2
  exit 1
fi
