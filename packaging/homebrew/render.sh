#!/usr/bin/env bash
set -euo pipefail

pilot_only=0
if [[ "${1:-}" == "--pilot-only" ]]; then
  pilot_only=1
  shift
fi

version="${1:?usage: render.sh [--pilot-only] VERSION RELEASE_DIRECTORY TAP_DIRECTORY}"
assets="${2:?missing release directory}"
tap="${3:?missing tap directory}"
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
templates="$(cd "$(dirname "$0")" && pwd)"

render() {
  local asset="$1" template="$2" dest="$3" digest
  digest="$(shasum -a 256 "$assets/$asset" | cut -d ' ' -f 1)"
  mkdir -p "$(dirname "$dest")"
  sed -e "s/@VERSION@/$version/g" -e "s/@SHA256@/$digest/g" "$templates/$template" > "$dest"
}

render Pilot.dmg pilot.rb.in "$tap/Casks/pilot.rb"
if [[ "$pilot_only" -eq 0 ]]; then
  render Drone.zip drone.rb.in "$tap/Formula/drone.rb"
fi
