#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED="${BLAU_DRONE_DEBUG_DATA:-$APPLE_ROOT/.build/drone-menu}"
DISABLE_SWIFTLINT=1 xcodebuild build -quiet \
  -project "$APPLE_ROOT/made.xcodeproj" -scheme DroneApp -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath "${BLAU_SOURCE_PACKAGES:-${TMPDIR:-/tmp}/blau-source-packages}" \
  -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation
open "$DERIVED/Build/Products/Debug/Drone.app"
