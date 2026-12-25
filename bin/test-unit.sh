#!/usr/bin/env bash
# Run both CI unit-test entry points on a development Mac.
set -euo pipefail
cd "$(dirname "$0")/.."

nice -n 10 bun run test &
workers=$!
.github/scripts/run-in-gui-session.sh apple/bin/test.sh unit &
apple=$!

status=0
wait "$workers" || status=$?
wait "$apple" || status=$?
printf 'Apple and worker unit tests finished in %ss (exit %s).\n' "$SECONDS" "$status"
exit "$status"
