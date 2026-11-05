#!/usr/bin/env bash
# =============================================================================
# utils/mem_gate.sh -- run a command only when the box can afford it.  v1.0
# Date: 2026-10-30
#
# WHY: this host has an MPS-ADMIT shell hook that QUEUEs or BLOCKs commands
# above ~85% memory. When it blocks, the command never executes and $? is the
# WRAPPER's code, not the program's. That is precisely how
# `tests/guard_forensics.py` reported rc=2 with zero output while guard.log
# demonstrably exists. A test harness that cannot distinguish "failed" from
# "never ran" is worse than no harness, because it manufactures phantom bugs.
#
# RULES
#  1. Decide BEFORE the exec, and re-check after N waits, then REFUSE (exit 97).
#     Exit 97 is deliberately outside every program's normal range so a caller
#     can never confuse it with a real failure code.
#  2. Measure with MemAvailable from /proc/meminfo, NOT MemFree: cache is
#     reclaimable, and a box with 200 MB free + 4 GB cache is healthy.
#  3. Never kill anything. This gate only declines to add load.
#  4. Passthrough exec, so signals, exit codes and tty/job control are the
#     child's, not ours.
# =============================================================================
set -euo pipefail

THRESH_PCT="${MEM_GATE_PCT:-85}"     # refuse above this utilisation
MAX_WAIT_S="${MEM_GATE_WAIT:-120}"   # total patience before refusing
POLL_S="${MEM_GATE_POLL:-5}"

usage() {
  cat <<'USAGE'
Usage: utils/mem_gate.sh [--pct N] [--wait N] [--poll N] -- COMMAND [ARGS...]
       utils/mem_gate.sh --status
  --pct N    refuse if utilisation >= N%   (default 85)
  --wait N   total seconds to wait         (default 120)
  --poll N   seconds between checks        (default 5)
  --status   print the measurement and exit 0/1 (usable in an if)
Exit 97 = refused (memory pressure). Any other non-zero = the child's code.
USAGE
}

# MemAvailable-based utilisation. awk, not bc: no dependency, exact integer math.
mem_pct() {
  awk '
    /^MemTotal:/     { t = $2 }
    /^MemAvailable:/ { a = $2 }
    END {
      if (t <= 0) { print "0 0 0"; exit }
      printf "%d %d %d\n", int((t - a) * 100 / t), int(t/1024), int(a/1024)
    }' /proc/meminfo
}

STATUS_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --pct)  shift; THRESH_PCT="${1:?--pct needs an integer}"; shift ;;
    --wait) shift; MAX_WAIT_S="${1:?--wait needs an integer}"; shift ;;
    --poll) shift; POLL_S="${1:?--poll needs an integer}"; shift ;;
    --status) STATUS_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) break ;;
  esac
done

read -r PCT TOT AVAIL <<<"$(mem_pct)"

if [ "$STATUS_ONLY" -eq 1 ]; then
  printf 'mem: %s%% used (avail %s MiB of %s MiB), threshold %s%%\n' \
    "$PCT" "$AVAIL" "$TOT" "$THRESH_PCT"
  [ "$PCT" -lt "$THRESH_PCT" ] && exit 0 || exit 1
fi

if [ $# -eq 0 ]; then usage >&2; exit 2; fi

WAITED=0
while [ "$PCT" -ge "$THRESH_PCT" ]; do
  if [ "$WAITED" -ge "$MAX_WAIT_S" ]; then
    printf '🛑 mem-gate REFUSED after %ss: %s%% >= %s%% (avail %s MiB).\n' \
      "$WAITED" "$PCT" "$THRESH_PCT" "$AVAIL" >&2
    printf '   Nothing was executed. Free memory or raise --pct knowingly.\n' >&2
    printf '   Exit 97 distinguishes "refused" from "the command failed".\n' >&2
    exit 97
  fi
  printf '⏳ mem-gate: %s%% >= %s%% (avail %s MiB) -- waiting %ss (%s/%ss)\n' \
    "$PCT" "$THRESH_PCT" "$AVAIL" "$POLL_S" "$WAITED" "$MAX_WAIT_S" >&2
  sleep "$POLL_S"
  WAITED=$(( WAITED + POLL_S ))
  read -r PCT TOT AVAIL <<<"$(mem_pct)"
done

printf '▶ mem-gate: %s%% < %s%% (avail %s MiB) -- exec: %s\n' \
  "$PCT" "$THRESH_PCT" "$AVAIL" "$*" >&2
# exec, not a subshell: the child inherits the tty, signals and the exit status.
exec "$@"
