#!/usr/bin/env bash
set -euo pipefail

# Build, Developer ID sign, validate, optionally notarize/staple, package,
# generate a signed Sparkle appcast, and render the Homebrew Cask for Pilot.
#
# Examples:
#   # Local Developer ID signed release artifacts (no Apple notarization):
#   apple/bin/release-pilot.sh --version 1.0.0
#
#   # Full notarized release using a stored notarytool keychain profile:
#   apple/bin/release-pilot.sh --version 1.0.0 --notarize --notary-profile made-notary
#
#   # Full notarized release using an App Store Connect API key:
#   APP_STORE_CONNECT_KEY_PATH=~/Keys/AuthKey_XXXX.p8 \
#   APP_STORE_CONNECT_KEY_ID=XXXX \
#   APP_STORE_CONNECT_ISSUER_ID=00000000-0000-0000-0000-000000000000 \
#   apple/bin/release-pilot.sh --version 1.0.0 --notarize

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$APPLE_ROOT/.." && pwd)"

VERSION=""
BUILD_NUMBER=""
SIGNING_IDENTITY="${MACOS_SIGNING_IDENTITY:-}"
TEAM_ID="${APPLE_TEAM_ID:-}"
OUTPUT_DIR=""
DERIVED_DATA=""
SOURCE_PACKAGES=""
RELEASE_REPO="openblau/made"
SPARKLE_ACCOUNT="${SPARKLE_KEYCHAIN_ACCOUNT:-blau}"
NOTARIZE=0
NOTARY_PROFILE="${NOTARYTOOL_PROFILE:-}"
SKIP_APPCAST=0
INSTALL_APP=0
RENDER_TAP=""

fail() {
  printf 'Pilot release error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
Usage: apple/bin/release-pilot.sh --version <MAJOR.MINOR.PATCH> [options]

Options:
  --version <X.Y.Z>          Semantic version (required; e.g. 1.0.0)
  --build-number <N[.M]>     CFBundleVersion / Sparkle version (default: UTC YYYYMMDD.HHMM)
  --identity <name>          Developer ID Application signing identity
                             (default: MACOS_SIGNING_IDENTITY or sole identity in keychain)
  --team-id <TEAMID>         Apple Developer Team ID (default: APPLE_TEAM_ID or from identity)
  --output <dir>             Output directory (default: apple/.build/release/v<version>)
  --derived-data <dir>       Xcode DerivedData path (default: <output>/derived-data)
  --source-packages <dir>    SwiftPM SourcePackages cache directory
  --repo <owner/repo>        GitHub repository for Sparkle download URLs (default: openblau/made)
  --sparkle-account <name>   Keychain account for Sparkle Ed25519 key (default: blau)
                             Ignored when SPARKLE_PRIVATE_KEY env var is set
  --skip-appcast             Skip generating/signing appcast.xml
  --notarize                 Notarize and staple Pilot.app and Pilot.dmg with xcrun notarytool
  --notary-profile <name>    notarytool keychain profile (from `xcrun notarytool store-credentials`)
  --render-tap <dir>         Also render Casks/pilot.rb into an existing tap checkout
  --install                  Install the signed Pilot.app into /Applications/Pilot.app
  -h, --help                 Show this help
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || usage
      VERSION="${2#v}"
      shift 2
      ;;
    --build-number)
      [[ $# -ge 2 ]] || usage
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --identity)
      [[ $# -ge 2 ]] || usage
      SIGNING_IDENTITY="$2"
      shift 2
      ;;
    --team-id)
      [[ $# -ge 2 ]] || usage
      TEAM_ID="$2"
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || usage
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --derived-data)
      [[ $# -ge 2 ]] || usage
      DERIVED_DATA="$2"
      shift 2
      ;;
    --source-packages)
      [[ $# -ge 2 ]] || usage
      SOURCE_PACKAGES="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 ]] || usage
      RELEASE_REPO="$2"
      shift 2
      ;;
    --sparkle-account)
      [[ $# -ge 2 ]] || usage
      SPARKLE_ACCOUNT="$2"
      shift 2
      ;;
    --skip-appcast)
      SKIP_APPCAST=1
      shift
      ;;
    --notarize)
      NOTARIZE=1
      shift
      ;;
    --notary-profile)
      [[ $# -ge 2 ]] || usage
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --render-tap)
      [[ $# -ge 2 ]] || usage
      RENDER_TAP="$2"
      shift 2
      ;;
    --install)
      INSTALL_APP=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage
      ;;
  esac
done

[[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
  fail "--version must be MAJOR.MINOR.PATCH (got '${VERSION:-}')"

if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(date -u +%Y%m%d.%H%M)"
fi
[[ "$BUILD_NUMBER" =~ ^[0-9]{1,9}(\.[0-9]{1,9}){0,3}$ ]] ||
  fail "--build-number must be dotted numeric components (got '$BUILD_NUMBER')"

for tool in codesign ditto plutil security shasum spctl xcodebuild xcrun; do
  command -v "$tool" >/dev/null 2>&1 || fail "missing required tool: $tool"
done

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version 2>/dev/null | grep -Eq '^Xcode 27\.'; then
  for candidate in /Applications/Xcode-27*.app/Contents/Developer; do
    [[ -d "$candidate" ]] || continue
    DEVELOPER_DIR="$candidate"
    export DEVELOPER_DIR
    printf 'Using %s\n' "$DEVELOPER_DIR"
    break
  done
fi
xcodebuild -version | grep -Eq '^Xcode 27\.' ||
  fail "the pinned Chromium runtime requires Xcode 27.x"

if [[ -z "$SIGNING_IDENTITY" ]]; then
  matches=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && matches+=("$line")
  done < <(security find-identity -v -p codesigning |
    sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p')
  if [[ "${#matches[@]}" -eq 1 ]]; then
    SIGNING_IDENTITY="${matches[0]}"
  elif [[ "${#matches[@]}" -eq 0 ]]; then
    fail "no valid 'Developer ID Application' signing identity found in keychain"
  else
    fail "multiple 'Developer ID Application' identities found; pass --identity explicitly"
  fi
fi

if [[ -z "$TEAM_ID" ]]; then
  if [[ "$SIGNING_IDENTITY" =~ \(([A-Z0-9]{10})\)$ ]]; then
    TEAM_ID="${BASH_REMATCH[1]}"
  else
    fail "could not derive Apple Team ID from '$SIGNING_IDENTITY'; pass --team-id"
  fi
fi

notary_args=()
if [[ "$NOTARIZE" -eq 1 ]]; then
  if [[ -n "$NOTARY_PROFILE" ]]; then
    notary_args=(--keychain-profile "$NOTARY_PROFILE")
  elif [[ -n "${APP_STORE_CONNECT_KEY_PATH:-}" &&
          -n "${APP_STORE_CONNECT_KEY_ID:-}" &&
          -n "${APP_STORE_CONNECT_ISSUER_ID:-}" ]]; then
    [[ -f "$APP_STORE_CONNECT_KEY_PATH" ]] ||
      fail "App Store Connect key file not found: $APP_STORE_CONNECT_KEY_PATH"
    notary_args=(
      --key "$APP_STORE_CONNECT_KEY_PATH"
      --key-id "$APP_STORE_CONNECT_KEY_ID"
      --issuer "$APP_STORE_CONNECT_ISSUER_ID"
    )
  else
    fail "--notarize requires --notary-profile <name> (from xcrun notarytool store-credentials) or APP_STORE_CONNECT_KEY_PATH/KEY_ID/ISSUER_ID"
  fi
fi

OUTPUT_DIR="${OUTPUT_DIR:-$APPLE_ROOT/.build/release/v$VERSION}"
DERIVED_DATA="${DERIVED_DATA:-$OUTPUT_DIR/derived-data}"
if [[ -z "$SOURCE_PACKAGES" ]]; then
  if [[ -d "$APPLE_ROOT/.build/cockpit/SourcePackages" ]]; then
    SOURCE_PACKAGES="$APPLE_ROOT/.build/cockpit/SourcePackages"
  else
    SOURCE_PACKAGES="$OUTPUT_DIR/SourcePackages"
  fi
fi

RELEASE_TAG="v$VERSION"
DIST_DIR="$OUTPUT_DIR/dist"
ARCHIVE_PATH="$OUTPUT_DIR/Pilot.xcarchive"
EXPORT_DIR="$OUTPUT_DIR/export"
EXPORT_OPTIONS="$OUTPUT_DIR/DeveloperIDExportOptions.plist"
ZIP_ASSET="made-${VERSION}-macOS.zip"
DMG_ASSET="Pilot.dmg"

printf 'Preparing Pilot %s (build %s)\n' "$VERSION" "$BUILD_NUMBER"
printf '  Signing identity: %s\n' "$SIGNING_IDENTITY"
printf '  Team ID:          %s\n' "$TEAM_ID"
printf '  Output directory: %s\n' "$OUTPUT_DIR"

if ! "$APPLE_ROOT/bin/verify-installed-chromiumkit.sh"; then
  "$APPLE_ROOT/bin/update-chromiumkit-artifact.sh"
fi
"$APPLE_ROOT/bin/install-xcodegen.sh" generate \
  --use-cache --spec "$APPLE_ROOT/project.yml" --project "$APPLE_ROOT"

mkdir -p "$OUTPUT_DIR"
rm -rf "$ARCHIVE_PATH" "$EXPORT_DIR" "$DIST_DIR"
mkdir -p "$DIST_DIR"

printf 'Archiving universal Pilot (Chromium configuration)...\n'
DISABLE_SWIFTLINT=1 BLAU_CHROMIUM_CODESIGN_TIMESTAMP=YES \
xcodebuild archive \
  -project "$APPLE_ROOT/made.xcodeproj" \
  -scheme Pilot \
  -configuration Chromium \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$DERIVED_DATA" \
  -clonedSourcePackagesDirPath "$SOURCE_PACKAGES" \
  -onlyUsePackageVersionsFromResolvedFile \
  -skipPackagePluginValidation \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

printf 'Exporting Developer ID signed Pilot.app...\n'
rm -f "$EXPORT_OPTIONS"
plutil -create xml1 "$EXPORT_OPTIONS"
plutil -insert method -string developer-id "$EXPORT_OPTIONS"
plutil -insert destination -string export "$EXPORT_OPTIONS"
plutil -insert signingStyle -string manual "$EXPORT_OPTIONS"
plutil -insert signingCertificate -string "$SIGNING_IDENTITY" "$EXPORT_OPTIONS"
plutil -insert teamID -string "$TEAM_ID" "$EXPORT_OPTIONS"

xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_OPTIONS"

APP_PATH="$EXPORT_DIR/Pilot.app"
[[ -d "$APP_PATH" ]] || fail "exported Pilot.app not found at $APP_PATH"
[[ "$(plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist")" == "$VERSION" ]] ||
  fail "CFBundleShortVersionString does not match $VERSION"
[[ "$(plutil -extract CFBundleVersion raw "$APP_PATH/Contents/Info.plist")" == "$BUILD_NUMBER" ]] ||
  fail "CFBundleVersion does not match $BUILD_NUMBER"

"$APPLE_ROOT/bin/validate-chromium-archive.sh" "$APP_PATH"

if [[ "$NOTARIZE" -eq 1 ]]; then
  printf 'Notarizing and stapling Pilot.app...\n'
  submission="$OUTPUT_DIR/Pilot-notarization.zip"
  rm -f "$submission"
  ditto -c -k --keepParent "$APP_PATH" "$submission"
  xcrun notarytool submit "$submission" "${notary_args[@]}" --wait --timeout 45m
  xcrun stapler staple "$APP_PATH"
  "$APPLE_ROOT/bin/validate-chromium-archive.sh" --require-notarization "$APP_PATH"
  rm -f "$submission"
fi

printf 'Packaging Sparkle update archive (%s)...\n' "$ZIP_ASSET"
ditto -c -k --keepParent "$APP_PATH" "$DIST_DIR/$ZIP_ASSET"
(
  cd "$DIST_DIR"
  shasum -a 256 "$ZIP_ASSET" > "$ZIP_ASSET.sha256"
  shasum -a 256 -c "$ZIP_ASSET.sha256"
)

if [[ "$SKIP_APPCAST" -eq 0 ]]; then
  generate_appcast="$(find "$SOURCE_PACKAGES/artifacts" \
    -type f -path '*/Sparkle/bin/generate_appcast' \
    -perm -111 -print -quit 2>/dev/null || true)"
  [[ -n "$generate_appcast" ]] ||
    fail "Sparkle generate_appcast tool not found under $SOURCE_PACKAGES/artifacts"
  sign_update="${generate_appcast%/*}/sign_update"
  [[ -x "$sign_update" ]] || fail "Sparkle sign_update tool not found beside generate_appcast"

  printf 'Generating and signing Sparkle appcast.xml...\n'
  if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
    printf '%s' "$SPARKLE_PRIVATE_KEY" |
      "$generate_appcast" \
        --ed-key-file - \
        --download-url-prefix "https://github.com/$RELEASE_REPO/releases/download/$RELEASE_TAG/" \
        --link 'https://blau.app/made' \
        --maximum-deltas 0 \
        -o "$DIST_DIR/appcast.xml" \
        "$DIST_DIR"
    printf '%s' "$SPARKLE_PRIVATE_KEY" |
      "$sign_update" --ed-key-file - --verify "$DIST_DIR/appcast.xml"
  else
    "$generate_appcast" \
      --account "$SPARKLE_ACCOUNT" \
      --download-url-prefix "https://github.com/$RELEASE_REPO/releases/download/$RELEASE_TAG/" \
      --link 'https://blau.app/made' \
      --maximum-deltas 0 \
      -o "$DIST_DIR/appcast.xml" \
      "$DIST_DIR"
    "$sign_update" --account "$SPARKLE_ACCOUNT" --verify "$DIST_DIR/appcast.xml"
  fi
  grep -Fq 'sparkle:edSignature=' "$DIST_DIR/appcast.xml" ||
    fail "generated appcast.xml is missing sparkle:edSignature"
  grep -Fq "releases/download/$RELEASE_TAG/$ZIP_ASSET" "$DIST_DIR/appcast.xml" ||
    fail "generated appcast.xml does not point at $ZIP_ASSET"
fi

printf 'Packaging and signing %s...\n' "$DMG_ASSET"
"$APPLE_ROOT/bin/package-macos-dmg.sh" "$APP_PATH" "$DIST_DIR/$DMG_ASSET"
codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$DIST_DIR/$DMG_ASSET"
codesign --verify --strict "$DIST_DIR/$DMG_ASSET"

if [[ "$NOTARIZE" -eq 1 ]]; then
  printf 'Notarizing and stapling %s...\n' "$DMG_ASSET"
  xcrun notarytool submit "$DIST_DIR/$DMG_ASSET" "${notary_args[@]}" --wait --timeout 45m
  xcrun stapler staple "$DIST_DIR/$DMG_ASSET"
  xcrun stapler validate "$DIST_DIR/$DMG_ASSET"
  spctl --assess --type open --context context:primary-signature "$DIST_DIR/$DMG_ASSET"
fi

(
  cd "$DIST_DIR"
  shasum -a 256 "$DMG_ASSET" > "$DMG_ASSET.sha256"
  shasum -a 256 -c "$DMG_ASSET.sha256"
)

printf 'Rendering Homebrew Cask...\n'
"$REPO_ROOT/packaging/homebrew/render.sh" --pilot-only "$VERSION" "$DIST_DIR" "$OUTPUT_DIR/homebrew"
ruby -c "$OUTPUT_DIR/homebrew/Casks/pilot.rb" >/dev/null
if command -v brew >/dev/null 2>&1; then
  # Copy outside dot-prefixed paths (such as apple/.build) so brew style's
  # Casks/*.rb RuboCop rules match cleanly.
  style_tmp="$(mktemp -d "${TMPDIR:-/tmp}/pilot-cask-style.XXXXXX")"
  mkdir -p "$style_tmp/Casks"
  cp "$OUTPUT_DIR/homebrew/Casks/pilot.rb" "$style_tmp/Casks/pilot.rb"
  brew style "$style_tmp/Casks/pilot.rb" >/dev/null
  rm -rf "$style_tmp"
fi
if [[ -n "$RENDER_TAP" ]]; then
  "$REPO_ROOT/packaging/homebrew/render.sh" --pilot-only "$VERSION" "$DIST_DIR" "$RENDER_TAP"
  ruby -c "$RENDER_TAP/Casks/pilot.rb" >/dev/null
  printf 'Rendered Casks/pilot.rb into %s\n' "$RENDER_TAP"
fi

if [[ "$INSTALL_APP" -eq 1 ]]; then
  printf 'Installing signed Pilot.app to /Applications/Pilot.app...\n'
  staging="/Applications/.Pilot.app.installing.$$"
  previous="/Applications/.Pilot.app.previous.$$"
  trap 'rm -rf "$staging" "$previous"' EXIT
  ditto "$APP_PATH" "$staging"
  touch "$staging" "$staging/Contents"
  [[ -e /Applications/Pilot.app ]] && mv /Applications/Pilot.app "$previous"
  mv "$staging" /Applications/Pilot.app
  rm -rf "$previous"
  codesign --verify --strict /Applications/Pilot.app
fi

printf '\nRelease artifacts ready in %s:\n' "$DIST_DIR"
ls -lh "$DIST_DIR"
printf '\nRendered Homebrew Cask: %s\n' "$OUTPUT_DIR/homebrew/Casks/pilot.rb"
if [[ "$NOTARIZE" -eq 0 ]]; then
  printf 'Note: run with --notarize to submit to Apple Notary and staple before public distribution.\n'
fi
