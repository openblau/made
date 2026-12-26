#!/usr/bin/env bash
set -euo pipefail

APPLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$APPLE_ROOT/made.xcodeproj"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/drone-launchd-smoke.XXXXXX")"
DERIVED_DATA="$BUILD_DIR/DerivedData"
PRODUCTS="$DERIVED_DATA/Build/Products/Debug"
ROOT="$BUILD_DIR/worker"
LABEL="app.blau.drone.smoke.$$"
DOMAIN="gui/$(id -u)"
SECRET="pairing-material-that-must-never-be-printed"
MANUAL_ROOT="$(mktemp -d /tmp/drone-stop.XXXXXX)"
manual_pid=""

cleanup() {
  if [[ -n "$manual_pid" ]]; then
    kill -KILL "$manual_pid" >/dev/null 2>&1 || true
    wait "$manual_pid" 2>/dev/null || true
  fi
  rm -rf "$MANUAL_ROOT"
  /bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

DISABLE_SWIFTLINT=1 xcodebuild build -quiet \
  -project "$PROJECT" \
  -scheme DroneTools \
  -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$DERIVED_DATA" \
  -clonedSourcePackagesDirPath "${BLAU_SOURCE_PACKAGES:-${TMPDIR:-/tmp}/blau-source-packages}" \
  -onlyUsePackageVersionsFromResolvedFile \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  ENABLE_HARDENED_RUNTIME=NO

app="$PRODUCTS/Drone.app"
[[ "$(plutil -extract LSUIElement raw "$app/Contents/Info.plist")" == true ]]
[[ "$(plutil -extract CFBundleIconName raw "$app/Contents/Info.plist")" == Drone ]]
codesign --verify --deep --strict "$app"
for tool in drone droned; do
  cmp "$PRODUCTS/$tool" "$app/Contents/Helpers/$tool"
done

# Direct shutdown must complete without launchd's eventual SIGKILL fallback.
/usr/bin/env -u BLAU_DRONE_WORKSPACE -u BLAU_DRONE_PERMISSIONS \
  BLAU_DRONE_ROOT="$MANUAL_ROOT" "$PRODUCTS/droned" &
manual_pid=$!
for _ in {1..100}; do
  [[ -S "$MANUAL_ROOT/run/control.sock" ]] && break
  sleep 0.02
done
[[ -S "$MANUAL_ROOT/run/control.sock" ]]
kill -TERM "$manual_pid"
for _ in {1..100}; do
  if ! kill -0 "$manual_pid" 2>/dev/null; then break; fi
  sleep 0.02
done
if kill -0 "$manual_pid" 2>/dev/null; then
  echo "droned did not exit after graceful SIGTERM" >&2
  exit 1
fi
wait "$manual_pid"
manual_pid=""
[[ ! -e "$MANUAL_ROOT/run/control.sock" ]]

export BLAU_DRONE_ROOT="$ROOT"
export BLAU_DRONE_LABEL="$LABEL"
export BLAU_DRONE_LOG_LIMIT=1024
DRONE="$PRODUCTS/drone"

status_output() {
  "$DRONE" status 2>/dev/null || true
}

wait_for_state() {
  local expected="$1"
  local output=""
  for _ in {1..150}; do
    output="$(status_output)"
    if [[ "$output" == *"state=$expected"* ]]; then
      printf '%s\n' "$output"
      return 0
    fi
    sleep 0.1
  done
  printf 'Timed out waiting for state=%s; last status:\n%s\n' "$expected" "$output" >&2
  return 1
}

worker_pid() {
  status_output | awk -F= '$1 == "pid" { print $2 }'
}

[[ "$("$DRONE" --version)" == *"protocol 1; execution opt-in"* ]]
"$DRONE" install
wait_for_state disabled >/dev/null
first_pid="$(worker_pid)"
[[ -n "$first_pid" ]]
kill -0 "$first_pid"
kill -PIPE "$first_pid"
wait_for_state disabled >/dev/null
[[ "$(worker_pid)" == "$first_pid" ]]
"$DRONE" upgrade --graceful >/dev/null
wait_for_state disabled >/dev/null
[[ "$(worker_pid)" != "$first_pid" ]]

mkdir -p "$ROOT/state/pairings"
printf '%s' "$SECRET" > "$ROOT/state/pairings/test-peer"
chmod 600 "$ROOT/state/pairings/test-peer"
paired_status="$(wait_for_state disabled)"
[[ "$paired_status" != *"$SECRET"* ]]
[[ "$paired_status" != *"test-peer"* ]]
# These fixtures install the worker with execution disabled, without running
# the optional Homebrew agent bootstrap. Check the worker itself here.
"$DRONE" doctor --skip-brew-check

"$DRONE" install
wait_for_state disabled >/dev/null
"$DRONE" install
wait_for_state disabled >/dev/null
[[ "$(< "$ROOT/state/pairings/test-peer")" == "$SECRET" ]]
[[ "$(stat -f %Lp "$ROOT/state/pairings/test-peer")" == 600 ]]

reinstall_pid="$(worker_pid)"
"$DRONE" restart
for _ in {1..150}; do
  restarted_pid="$(worker_pid)"
  [[ -n "$restarted_pid" && "$restarted_pid" != "$reinstall_pid" ]] && break
  sleep 0.1
done
[[ -n "$restarted_pid" && "$restarted_pid" != "$reinstall_pid" ]]

kill -KILL "$restarted_pid"
recovered_pid=""
for _ in {1..200}; do
  candidate="$(worker_pid)"
  if [[ -n "$candidate" && "$candidate" != "$restarted_pid" ]]; then
    recovered_pid="$candidate"
    break
  fi
  sleep 0.1
done
[[ -n "$recovered_pid" ]]
kill -0 "$recovered_pid"
wait_for_state disabled >/dev/null

"$DRONE" stop
wait_for_state stopped >/dev/null
if kill -0 "$recovered_pid" 2>/dev/null; then
  echo "droned remained after stop" >&2
  exit 1
fi
[[ ! -e "$ROOT/run/control.sock" ]]

"$DRONE" start
wait_for_state disabled >/dev/null
running_pid="$(worker_pid)"
"$DRONE" doctor --skip-brew-check
log_bytes=0
for log_file in "$ROOT"/logs/*; do
  [[ -f "$log_file" ]] || continue
  size="$(stat -f %z "$log_file")"
  (( log_bytes += size ))
done
(( log_bytes <= 2048 ))

"$DRONE" uninstall
wait_for_state stopped >/dev/null
if kill -0 "$running_pid" 2>/dev/null; then
  echo "droned remained after uninstall" >&2
  exit 1
fi
[[ ! -e "$ROOT/LaunchAgents/$LABEL.plist" ]]
[[ ! -e "$ROOT/current" ]]
[[ ! -e "$ROOT/releases" ]]
[[ "$(< "$ROOT/state/pairings/test-peer")" == "$SECRET" ]]
[[ -f "$ROOT/logs/droned.log" || -f "$ROOT/logs/droned.log.1" ]]
if /bin/launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  echo "launchd job remained after uninstall" >&2
  exit 1
fi

# Verify CLI flags on `drone install` persist environment settings in the LaunchAgent plist
# without enabling LAN execution or touching the host Keychain in CI.
"$DRONE" install --permissions terminal,jobs >/dev/null
wait_for_state disabled >/dev/null
grep -Fq "terminal,jobs" "$ROOT/LaunchAgents/$LABEL.plist"
"$DRONE" doctor --skip-brew-check
"$DRONE" uninstall >/dev/null
wait_for_state stopped >/dev/null

# Verify `drone install` rejects non-existent workspaces and invalid flags fail closed (exit 64).
if "$DRONE" install --workspace "$BUILD_DIR/missing-workspace" >/dev/null 2>&1; then
  echo "drone install accepted a missing workspace directory" >&2
  exit 1
fi
set +e
"$DRONE" setup --unknown-flag >/dev/null 2>&1
bad_flag_status=$?
set -e
[[ "$bad_flag_status" -eq 64 ]]

# Verify install-drone.sh checksum verification, codesign enforcement, flag forwarding,
# and ~/.local/bin symlink creation using a signed local release archive.
WORKSPACE="$BUILD_DIR/authorized-workspace"
mkdir -p "$WORKSPACE"
RELEASE_DIR="$BUILD_DIR/local-release"
LOCAL_BIN="$BUILD_DIR/local-bin"
PKG_SRC="$BUILD_DIR/pkg-src"
STUB_ARGS="$BUILD_DIR/stub-args.txt"
mkdir -p "$RELEASE_DIR" "$LOCAL_BIN" "$PKG_SRC" "$ROOT/current"
cat > "$BUILD_DIR/stub.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    const char *out = getenv("DRONE_STUB_ARGS");
    if (out) {
        FILE *f = fopen(out, "w");
        if (!f) return 1;
        for (int i = 1; i < argc; i++) fprintf(f, "%s\n", argv[i]);
        fclose(f);
    }
    return 0;
}
EOF
xcrun clang -o "$PKG_SRC/drone" "$BUILD_DIR/stub.c"
cp "$PKG_SRC/drone" "$PKG_SRC/droned"
cp "$PKG_SRC/drone" "$ROOT/current/drone"
chmod 755 "$PKG_SRC/drone" "$PKG_SRC/droned" "$ROOT/current/drone"
codesign --force --sign - "$PKG_SRC/drone" "$PKG_SRC/droned" "$ROOT/current/drone" >/dev/null 2>&1
ditto -c -k "$PKG_SRC" "$RELEASE_DIR/Drone.zip"
(cd "$RELEASE_DIR" && shasum -a 256 Drone.zip > Drone.zip.sha256)

BAD_RELEASE_DIR="$BUILD_DIR/bad-release"
mkdir -p "$BAD_RELEASE_DIR"
cp "$RELEASE_DIR/Drone.zip" "$BAD_RELEASE_DIR/Drone.zip"
printf '0000000000000000000000000000000000000000000000000000000000000000  Drone.zip\n' > "$BAD_RELEASE_DIR/Drone.zip.sha256"
if BLAU_DRONE_BIN_DIR="$LOCAL_BIN" /bin/sh "$APPLE_ROOT/../packaging/install-drone.sh" \
    --release-dir "$BAD_RELEASE_DIR" --workspace "$WORKSPACE" --permissions all --no-pair --yes >/dev/null 2>&1; then
  echo "install-drone.sh accepted a tampered Drone.zip checksum" >&2
  exit 1
fi

UNSIGNED_DIR="$BUILD_DIR/unsigned-release"
UNSIGNED_SRC="$BUILD_DIR/unsigned-src"
mkdir -p "$UNSIGNED_DIR" "$UNSIGNED_SRC"
cp "$PKG_SRC/drone" "$UNSIGNED_SRC/drone"
cp "$PKG_SRC/droned" "$UNSIGNED_SRC/droned"
codesign --remove-signature "$UNSIGNED_SRC/droned" >/dev/null 2>&1
ditto -c -k "$UNSIGNED_SRC" "$UNSIGNED_DIR/Drone.zip"
(cd "$UNSIGNED_DIR" && shasum -a 256 Drone.zip > Drone.zip.sha256)
if BLAU_DRONE_BIN_DIR="$LOCAL_BIN" /bin/sh "$APPLE_ROOT/../packaging/install-drone.sh" \
    --release-dir "$UNSIGNED_DIR" --workspace "$WORKSPACE" --permissions all --no-pair --yes >/dev/null 2>&1; then
  echo "install-drone.sh accepted an unsigned droned binary" >&2
  exit 1
fi

DRONE_STUB_ARGS="$STUB_ARGS" BLAU_DRONE_BIN_DIR="$LOCAL_BIN" /bin/sh "$APPLE_ROOT/../packaging/install-drone.sh" \
  --release-dir "$RELEASE_DIR" --workspace "$WORKSPACE" --permissions all --no-pair --yes >/dev/null
[[ "$(< "$STUB_ARGS")" == "$(printf 'setup\n--workspace\n%s\n--permissions\nall\n--no-pair\n--yes' "$WORKSPACE")" ]]
[[ -L "$LOCAL_BIN/drone" && -x "$LOCAL_BIN/drone" ]]

printf 'Drone launchd smoke test passed: repeated install, lifecycle, crash recovery, state preservation, CLI setup flags, install-drone.sh, and log bounds.\n'
