#!/usr/bin/env bash
# One storage drill under the production-scenario load (supafirehose + the drill writer).
#
#   scripts/storage.sh disk-stall 1      # the primary's data filesystem frozen (STALL_HOLD, default 120 s)
#   scripts/storage.sh disk-slow 1       # the primary's data volume throttled (SLOW_IOPS, SLOW_BPS, SLOW_HOLD)
#   scripts/storage.sh node-isolate 1    # the primary's node cut off from the network (ISOLATE_HOLD, default 720 s)
#
# Takes the same environment as ../production-scenario/scripts/scenario.sh (CONNS, WRITE_FOR,
# FAULT_AT, TAG). WRITE_FOR defaults to 6m here, and to 22m for node-isolate so the writer
# outlasts the hold and the recovery after it. Runs land in results/storm-<drill>-c<conns>-<n>/.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
drill="${1:?drill}"
n="${2:?run number}"
if [ "$drill" = node-isolate ]; then export WRITE_FOR="${WRITE_FOR:-22m}"; fi
export SCENARIO_RESULTS="$here/results"
exec "$here/../production-scenario/scripts/scenario.sh" storm "$n" "$drill"
