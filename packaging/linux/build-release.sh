#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
destination=${1:?usage: build-release.sh OUTPUT_DIRECTORY}
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) arch=x86_64 ;;
  Linux/aarch64|Linux/arm64) arch=arm64 ;;
  *) printf '%s\n' 'Build the release on an x86-64 or ARM64 Linux worker.' >&2; exit 64 ;;
esac
mkdir -p "$destination"
destination=$(CDPATH= cd -- "$destination" && pwd)
cd "$root"
swift build --force-resolved-versions -c release --product droned
swift build --force-resolved-versions -c release --product drone
bin=$(swift build -c release --show-bin-path)
staging=$(mktemp -d "$destination/.drone-build.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
install -m 0755 "$bin/drone" "$bin/droned" "$staging/"
install -m 0644 packaging/systemd/blau-drone.service packaging/systemd/blau-drone.socket "$staging/"
archive=Drone-linux-$arch.tar.gz
(cd "$staging" && tar -czf "$archive" drone droned blau-drone.service blau-drone.socket && sha256sum "$archive" > "$archive.sha256")
mv "$staging/$archive" "$staging/$archive.sha256" "$destination/"
