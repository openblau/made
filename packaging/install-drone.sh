#!/bin/sh
set -eu

# One-step installer and bootstrapper for Pilot's per-user Mac worker (Drone).
#
# Usage:
#   curl -fsSL https://blau.app/made/install-drone.sh | sh
#   curl -fsSL https://blau.app/made/install-drone.sh | sh -s -- --workspace ~/Developer/Drone
#
# Installs `drone`, `droned`, and `tmux` (via Homebrew when available, or via
# SHA-256- and codesign-verified GitHub release archives), then runs `drone setup`
# to configure the per-user LaunchAgent and interactively pair Pilot.

RELEASE_REPO="openblau/made"
HOMEBREW_FORMULA="joeblau/hb/drone"
MIN_MACOS_MAJOR=26

usage() {
  cat <<'EOF'
Usage: install-drone.sh [options]

Options:
  -w, --workspace <dir>      Authorized workspace directory for Drone (default: ~/Developer/Drone)
  -p, --permissions <list>   What a paired Pilot can use (default: terminal,jobs,files,git; also accepts agent)
  -n, --name <label>         Display name advertised in Pilot (default: this Mac's Computer Name)
      --pilot-agents         Prepare Claude, Codex, Kimi, Grok and the Pilot chat adapters (requires Homebrew)
      --install-agent-tools  Install the optional Homebrew agent tools
      --skip-brew-bundle     Skip agent tool installation and checks
      --enroll <token>       Pair this Mini using the token from the Pilot controller
      --no-pair              Skip interactive Pilot pairing after install
  -y, --yes                  Accept defaults without prompting
      --no-brew              Download notarized Drone.zip directly instead of using Homebrew
      --version <version>    Install a specific release version (e.g. 1.0.0 or v1.0.0)
      --release-dir <dir>    Install from a local directory containing Drone.zip and Drone.zip.sha256
  -h, --help                 Show this help message
EOF
}

fail() {
  printf 'install-drone: %s\n' "$1" >&2
  exit 1
}

require_value() {
  if [ "$#" -lt 2 ] || [ -z "$2" ]; then
    printf 'install-drone: missing value for %s\n' "$1" >&2
    usage >&2
    exit 64
  fi
}

check_macos() {
  if [ "$(uname -s)" != "Darwin" ]; then
    fail "Drone requires macOS ${MIN_MACOS_MAJOR} or later."
  fi
  os_version="$(sw_vers -productVersion 2>/dev/null || true)"
  major="${os_version%%.*}"
  case "$major" in
    ''|*[!0-9]*) fail "Could not determine macOS version." ;;
  esac
  if [ "$major" -lt "$MIN_MACOS_MAJOR" ]; then
    fail "Drone requires macOS ${MIN_MACOS_MAJOR} or later (found macOS ${os_version})."
  fi
}

locate_brew() {
  if command -v brew >/dev/null 2>&1; then
    command -v brew
    return 0
  fi
  for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

locate_tmux() {
  for candidate in /opt/homebrew/bin/tmux /usr/local/bin/tmux /usr/bin/tmux; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  if command -v tmux >/dev/null 2>&1; then
    command -v tmux
    return 0
  fi
  return 1
}

validate_version() {
  version_clean="${1#v}"
  if ! printf '%s' "$version_clean" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'; then
    fail "Invalid release version '$1' (expected semantic version like 1.0.0)."
  fi
  printf '%s' "$version_clean"
}

TMP_DIR=""
cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT INT TERM

WORKSPACE=""
PERMISSIONS=""
DRONE_NAME=""
AGENT_TOOLS=""
NO_PAIR=0
ENROLL_TOKEN=""
PILOT_AGENTS=0
ASSUME_YES=0
NO_BREW=0
PINNED_VERSION=""
RELEASE_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -w|--workspace)
      require_value "$@"
      WORKSPACE="$2"
      shift 2
      ;;
    --workspace=*)
      WORKSPACE="${1#--workspace=}"
      [ -n "$WORKSPACE" ] || fail "Empty value for --workspace."
      shift
      ;;
    -p|--permissions)
      require_value "$@"
      PERMISSIONS="$2"
      shift 2
      ;;
    --permissions=*)
      PERMISSIONS="${1#--permissions=}"
      [ -n "$PERMISSIONS" ] || fail "Empty value for --permissions."
      shift
      ;;
    -n|--name)
      require_value "$@"
      DRONE_NAME="$2"
      shift 2
      ;;
    --name=*)
      DRONE_NAME="${1#--name=}"
      [ -n "$DRONE_NAME" ] || fail "Empty value for --name."
      shift
      ;;
    --pilot-agents)
      PILOT_AGENTS=1
      shift
      ;;
    --install-agent-tools|--skip-brew-bundle)
      [ -z "$AGENT_TOOLS" ] || fail "Choose one agent tool option."
      AGENT_TOOLS="$1"
      shift
      ;;
    --enroll)
      require_value "$@"
      ENROLL_TOKEN="$2"
      shift 2
      ;;
    --no-pair)
      NO_PAIR=1
      shift
      ;;
    -y|--yes)
      ASSUME_YES=1
      shift
      ;;
    --no-brew)
      NO_BREW=1
      shift
      ;;
    --version)
      require_value "$@"
      PINNED_VERSION="$(validate_version "$2")"
      shift 2
      ;;
    --version=*)
      PINNED_VERSION="$(validate_version "${1#--version=}")"
      shift
      ;;
    --release-dir)
      require_value "$@"
      RELEASE_DIR="$2"
      shift 2
      ;;
    --release-dir=*)
      RELEASE_DIR="${1#--release-dir=}"
      [ -n "$RELEASE_DIR" ] || fail "Empty value for --release-dir."
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'install-drone: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 64
      ;;
  esac
done

if [ -n "$ENROLL_TOKEN" ] && [ "$NO_PAIR" -eq 1 ]; then fail "Choose --enroll or --no-pair."; fi
check_macos

DRONE_BIN=""
INSTALLED_VIA_BREW=0

if [ -z "$RELEASE_DIR" ] && [ -z "$PINNED_VERSION" ] && [ "$NO_BREW" -eq 0 ]; then
  if BREW_BIN="$(locate_brew)"; then
    printf 'Installing Drone via Homebrew (%s)...\n' "$HOMEBREW_FORMULA"
    if "$BREW_BIN" list --formula "$HOMEBREW_FORMULA" >/dev/null 2>&1; then
      if [ -n "$("$BREW_BIN" outdated --quiet "$HOMEBREW_FORMULA" 2>/dev/null || true)" ]; then
        "$BREW_BIN" upgrade "$HOMEBREW_FORMULA"
      fi
    else
      "$BREW_BIN" install "$HOMEBREW_FORMULA"
    fi
    BREW_PREFIX="$("$BREW_BIN" --prefix)"
    DRONE_BIN="$BREW_PREFIX/bin/drone"
    [ -x "$DRONE_BIN" ] || fail "Homebrew finished but '$DRONE_BIN' was not found."
    INSTALLED_VIA_BREW=1
  fi
fi

if [ -z "$DRONE_BIN" ]; then
  if ! locate_tmux >/dev/null 2>&1; then
    fail "tmux is required before installing Drone without Homebrew. Install tmux (for example via 'brew install tmux') and re-run."
  fi

  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blau-drone-install.XXXXXX")"
  chmod 700 "$TMP_DIR"

  if [ -n "$RELEASE_DIR" ]; then
    [ -f "$RELEASE_DIR/Drone.zip" ] || fail "Missing $RELEASE_DIR/Drone.zip"
    [ -f "$RELEASE_DIR/Drone.zip.sha256" ] || fail "Missing $RELEASE_DIR/Drone.zip.sha256"
    cp "$RELEASE_DIR/Drone.zip" "$TMP_DIR/Drone.zip"
    cp "$RELEASE_DIR/Drone.zip.sha256" "$TMP_DIR/Drone.zip.sha256"
  else
    if [ -n "$PINNED_VERSION" ]; then
      BASE_URL="https://github.com/${RELEASE_REPO}/releases/download/v${PINNED_VERSION}"
    else
      BASE_URL="https://github.com/${RELEASE_REPO}/releases/latest/download"
    fi
    printf 'Downloading notarized Drone release from %s...\n' "$BASE_URL"
    curl -fsSL --proto '=https' --tlsv1.2 -o "$TMP_DIR/Drone.zip" "${BASE_URL}/Drone.zip"
    curl -fsSL --proto '=https' --tlsv1.2 -o "$TMP_DIR/Drone.zip.sha256" "${BASE_URL}/Drone.zip.sha256"
  fi

  printf 'Verifying SHA-256 checksum...\n'
  (cd "$TMP_DIR" && shasum -a 256 -c Drone.zip.sha256 >/dev/null) || fail "Checksum verification failed for Drone.zip."

  EXTRACT_DIR="$TMP_DIR/extracted"
  mkdir -p "$EXTRACT_DIR"
  ditto -x -k "$TMP_DIR/Drone.zip" "$EXTRACT_DIR"

  [ -x "$EXTRACT_DIR/drone" ] || fail "Drone.zip did not contain an executable 'drone' binary."
  [ -x "$EXTRACT_DIR/droned" ] || fail "Drone.zip did not contain an executable 'droned' binary."

  printf 'Verifying code signatures...\n'
  codesign --verify --strict "$EXTRACT_DIR/drone" || fail "Code signature verification failed for drone."
  codesign --verify --strict "$EXTRACT_DIR/droned" || fail "Code signature verification failed for droned."

  DRONE_BIN="$EXTRACT_DIR/drone"
fi

# The Homebrew source snapshot predates opt-in agent tools. Give that
# CLI the same fresh-install defaults while leaving configured workers alone.
if [ "$INSTALLED_VIA_BREW" -eq 1 ]; then
  cli_help="$("$DRONE_BIN" --help)"
  case "$cli_help" in
    *--install-agent-tools*) ;;
    *--skip-brew-bundle*)
      agent_plist="${BLAU_DRONE_ROOT:-$HOME/Library}/LaunchAgents/${BLAU_DRONE_LABEL:-app.blau.drone}.plist"
      if [ ! -f "$agent_plist" ]; then
        if [ -z "$WORKSPACE" ] && [ -z "${BLAU_DRONE_WORKSPACE:-}" ]; then WORKSPACE="$HOME/Developer/Drone"; fi
        if [ -z "$PERMISSIONS" ] && [ -z "${BLAU_DRONE_PERMISSIONS:-}" ]; then PERMISSIONS="terminal,jobs,files,git"; fi
      fi
      if [ "$AGENT_TOOLS" = "--install-agent-tools" ]; then
        AGENT_TOOLS=""
      else
        AGENT_TOOLS="--skip-brew-bundle"
      fi
      ;;
  esac
fi

# Prepare the runtimes once, outside any project's workspace. Agent logins
# remain with their provider, and this step never reads a credential.
if [ "$PILOT_AGENTS" -eq 1 ]; then
  PATH="$HOME/.local/bin:$HOME/.kimi-code/bin:$HOME/.grok/bin:$HOME/.bun/bin:$HOME/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
  export PATH
  command -v brew >/dev/null 2>&1 || fail "--pilot-agents requires Homebrew."
  if ! command -v npm >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    brew install node
  fi
  command -v claude >/dev/null 2>&1 || brew install --cask claude-code
  command -v codex >/dev/null 2>&1 || brew install --cask codex
  command -v kimi >/dev/null 2>&1 || brew install kimi-code
  command -v grok >/dev/null 2>&1 || brew install --cask grok-build
fi

# Build setup arguments safely using the positional parameters.
set -- setup
if [ -n "$ENROLL_TOKEN" ]; then set -- "$@" --enroll "$ENROLL_TOKEN"; fi
if [ "$PILOT_AGENTS" -eq 1 ]; then
  # Current Drone installs its pinned adapters and verifies their archives.
  # Older versions can run the same adapters from the user-local npm prefix.
  if "$DRONE_BIN" --help 2>&1 | grep -q -- '--install-acp-adapters'; then
    set -- "$@" --install-acp-adapters
  else
    npm install --global --prefix "$HOME/.npm-global" --ignore-scripts --no-audit --no-fund \
      @agentclientprotocol/claude-agent-acp@0.101.0 @agentclientprotocol/codex-acp@2.5.0
  fi
fi
if [ -n "$WORKSPACE" ]; then
  set -- "$@" --workspace "$WORKSPACE"
fi
if [ -n "$PERMISSIONS" ]; then
  set -- "$@" --permissions "$PERMISSIONS"
fi
if [ -n "$DRONE_NAME" ]; then
  set -- "$@" --name "$DRONE_NAME"
fi
if [ -n "$AGENT_TOOLS" ]; then
  set -- "$@" "$AGENT_TOOLS"
fi
if [ "$NO_PAIR" -eq 1 ]; then
  set -- "$@" --no-pair
fi
if [ "$ASSUME_YES" -eq 1 ]; then
  set -- "$@" --yes
fi

# When invoked via `curl ... | sh`, reattach /dev/tty if a controlling terminal
# exists so interactive workspace confirmation and live pairing work.
if [ ! -t 0 ] && [ "$ASSUME_YES" -eq 0 ] && ( : </dev/tty ) 2>/dev/null; then
  "$DRONE_BIN" "$@" </dev/tty
else
  "$DRONE_BIN" "$@"
fi

# When installed without Homebrew, expose `drone` on ~/.local/bin pointing to
# the installed release symlink managed by `drone setup`.
if [ "$INSTALLED_VIA_BREW" -eq 0 ]; then
  DRONE_ROOT="${BLAU_DRONE_ROOT:-$HOME/Library/Application Support/app.blau.drone}"
  CURRENT_CLI="$DRONE_ROOT/current/drone"
  LOCAL_BIN="${BLAU_DRONE_BIN_DIR:-$HOME/.local/bin}"
  if [ -x "$CURRENT_CLI" ]; then
    mkdir -p "$LOCAL_BIN"
    ln -sf "$CURRENT_CLI" "$LOCAL_BIN/drone"
    case ":${PATH:-}:" in
      *":${LOCAL_BIN}:"*) ;;
      *)
        printf 'Linked CLI at %s/drone (add %s to your PATH to run drone directly).\n' "$LOCAL_BIN" "$LOCAL_BIN"
        ;;
    esac
  fi
fi


if [ "$PILOT_AGENTS" -eq 1 ]; then
  "$DRONE_BIN" doctor
  printf '%s\n' "In Pilot → Settings → Drones, select Sync Agent Sign-Ins for this Mini."
  printf '%s\n' "For terminal-only sign-in, use kimi login or grok login --device-auth."
fi
