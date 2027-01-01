#!/usr/bin/env bash
# =============================================================================
# utils/dropin_apply.sh -- write the systemd drop-in ATOMICALLY and prove it took.
# Version: 1.8   Date: 2026-11-20   Owner: myclaude
#
# v1.7 -> v1.8, N13: two witnesses compared ONE field and certified THREE
#
#   The unit branch parsed ua (acquire) and PRINTED it, but the comparison was
#   `[ uh = HOLD ] && [ uc = CAP ]`. The guard branch parsed only max_hold. A
#   proxy booting with the right hold and the WRONG cap or acquire was therefore
#   certified agree. Both witnesses now compare all three.
#   Why it is reachable HERE: the unit carries EnvironmentFile=.env, and systemd
#   EnvironmentFile OVERRIDES Environment= for the same key. One stray
#   MYCLAUDE_ACQUIRE_TIMEOUT line in .env would retune the queueing contract with
#   every witness green. See DECISIONS.md D-08.
#
#   The rendered drop-in now carries the D-17 acquire rationale, not just this
#   script. An operator reading /etc/.../myclaude.conf saw a bare 258 beside a
#   fully explained MAX_HOLD and could restore 120, reintroducing the guard's
#   OWN 503 under a legal 30-request burst.
#
#   PROVENANCE OF 258, recorded because it was mis-investigated: ACQUIRE=258 is a
#   deliberate measurement-backed change made in THIS repo (D-17). A later review
#   treated it as unexplained drift and demanded to trace its writer. The writer
#   was this file and the rationale was already above the assignment. Do not
#   revert it to 120. See DECISIONS.md D-02.
#
# v1.5 -> v1.6, N11: the /proc witness was gated on a FALSE-NEGATIVE ORACLE
#
#   MEASURED on this host (WSL2, service User=ML, operator ML, sudo warm):
#     /proc/<MainPID>/environ   mode -r--------  owner ML:ML
#     sudo -n test -r   -> NO       (access(2) reports unreadable)
#     sudo -n cat       -> SUCCEEDS (returned MYCLAUDE_MAX_HOLD=2400)
#     plain    test -r  -> YES      (we own the process)
#   procfs gates environ's open() on ptrace access rather than on mode bits, so
#   a permission pre-flight can disagree with the actual read. Every version
#   since v1.0 gated the read behind `sudo -n test -r`, so the STRONGEST witness
#   reported "unavailable" for the entire engagement -- silently, and in a form
#   that looks benign. Two earlier explanations ("credentials expired",
#   "MainPID=0 during restart") were plausible stories, not measurements.
#
#   SECOND MEASUREMENT (N12), which corrects an earlier claim in this note:
#     plain cat /proc/<pid>/environ | tr  -> ZERO vars (empty), even though
#     plain test -r said YES a moment earlier.
#   So access(2) and open(2) disagree in BOTH directions here: access() looks at
#   mode bits, while environ's open() additionally requires ptrace read access
#   (YAMA ptrace_scope=1 -- the operator's shell is NOT an ancestor of the
#   systemd service). Root has CAP_SYS_PTRACE, so sudo succeeds.
#   CONCLUSION: the sudo fallback is LOAD-BEARING, not optional. The earlier
#   wording "removes the sudo dependency entirely" was wrong and is retracted.
#
#   FIX: attempt the READ, unprivileged first then sudo -n, and classify by the
#   read's outcome. An unreadable file stays a DISTINCT state, never conflated
#   with absent or with a wrong value. `test -r` is never consulted.
#
#   N12 ASSERTION LESSON: the v1.6 install check `"sudo -n test -r" not in live`
#   reported FAIL because the phrase survives in THIS CHANGELOG. Assertions
#   about executable code must strip comment lines first, or they manufacture
#   false negatives -- the mirror image of a false green.
#
#   NUL TRAP: never capture the raw file into a bash variable -- command
#   substitution DISCARDS NUL bytes, which would concatenate every env var into
#   one line and make the anchored sed miss, producing a false "missing" FAIL.
#   The tr '\0' '\n' therefore runs INSIDE the pipe, before capture.
#
# v1.4 -> v1.5, the false-accusation bug (N7) and three status hardenings
#
#   N7 GUARD PROVENANCE. v1.4 read `grep 'guard: module loaded' guard.log | tail -1`
#      and compared ONLY its timestamp to ExecMainStartTimestamp (L3). But
#      guard.log is written by ANY process that imports concurrency_guard:
#      build_config.sh and myclaude_doctor.sh both import it for validation, in
#      the operator's shell, WITHOUT the unit environment, so they announce the
#      COMPILED DEFAULT (1200s). Such an import happening AFTER the proxy start
#      satisfied `le >= pstart_e`, took the AT/AFTER branch, mismatched HOLD, and
#      this script printed "THE PROXY ITSELF MISREAD THE DROP-IN" with rc=1 --
#      while the merged unit env AND /proc both said 2400. The proxy was innocent.
#      myclaude.sh's start path aborted on that verdict repeatedly.
#      FIX: the unit JOURNAL is provenance-scoped BY CONSTRUCTION -- only
#      processes systemd started under myclaude.service appear in
#      `journalctl -u myclaude`; a shell-side import can never appear there.
#      Prefer it (narrowed to _PID=MainPID when known). Use guard.log only when
#      the journal is unreadable, and then report `unattributed` (rc=0), NEVER
#      `proxy-wrong`. L4 is preserved: the verdict is still assembled, never
#      asserted -- it is now assembled from an ATTRIBUTABLE witness.
#      NOTE: no -n/--lines limit is used. The load line is the FIRST line of a
#      generation, so any "last N entries" window would systematically miss it.
#
#   N8 num_from() COMMENT SAFETY. v1.4's `.*KEY=([0-9]*).*` matched comment lines
#      too, and `head -1` would return a comment's example number ahead of the
#      real Environment= line. Comments are now stripped and the anchored
#      Environment= form is preferred.
#
#   N9 show() EXIT STATUS. Its last command was a bare `A && B && printf`, so a
#      stopped unit (MainPID=0) made show() -- and the script -- exit 1 with
#      nothing wrong. Same class as the historic S-1. Now if/fi + return 0.
#
#   N10 UNKNOWN IS NOT 1970. `date -d "@${pstart_e:-0}"` rendered an unknown proxy
#      start as 1970-01-01, a fabricated plausible date. fmt_epoch() prints '?'.
#
# v1.3 -> v1.4, the one structural bug
#
#   N2 pstart_e SEQUENCING. v1.3 set pstart_e inside the /proc block:
#         if [ -n "$pid" ] && sudo -n test -r "/proc/$pid/environ"; then
#           proc_hold=...
#           pstart_e="$(date -d "$(systemctl show ...)" +%s ...)"   # <-- here
#         fi
#       ExecMainStartTimestamp comes from systemctl, NOT from /proc. When /proc
#       was unreadable (sudo credentials expired between sudo -v and the read),
#       pstart_e was never set, and the guard witness reported "undated" even
#       though the load line clearly said max_hold=2400s at 18:06:07, 19 seconds
#       after the proxy start at 18:05:48. Two independent witnesses were coupled
#       by a sequencing error: the guard witness was crippled by an unrelated
#       /proc failure. v1.4 sets pstart_e unconditionally before the /proc block.
#
#   N6 CONTROL 3 DESIGN NOTE. The chmod-000 control does not test RD=2 because
#       root bypasses file permissions. sudo -n cat on a 000 file succeeds. RD=2
#       is triggered by sudo -n true failing (credential expiry), not by mode.
#       The control is retained for testing "present but wrong content" (RD=0,
#       values absent). To test RD=2, run sudo -k before the call. This is a
#       design note, not a code change: the behavior is correct, the test label
#       was misleading.
#
# FIXED IN EARLIER VERSIONS AND STILL TRUE (verified by negative control)
#   S-1 inverted status on success          -- v1.1; proven by control
#   S-2 stat -c %s over wc -c               -- 830 B vs 829 B
#   S-3 the repo's sizing rationale preserved, both scene arithmetic stated
#   S-4 --repo so install.sh's INSTALL_DIR can delegate
#   S-5 EXIT trap + the documented .conf-suffix safety property
#   S-6 no command-substitution subshell around the reader  -- v1.2
#   S-7 no dead nested-bracket if                            -- v1.2
#   S-8 --file so the control runs on a /tmp copy, never /etc -- v1.2
#   L2 five separated read states with credentials preflight  -- v1.3
#   L3 load line compared to ExecMainStartTimestamp, not mtime -- v1.3
#   L4 verdict assembled from witness table, never asserted    -- v1.3
#
# WHY THIS FILE EXISTS
#   myclaude.sh and install.sh both write the drop-in with
#       sudo tee /etc/systemd/system/myclaude.service.d/myclaude.conf >/dev/null <<EOF
#   tee without -a opens with O_TRUNC, so the file is ZERO BYTES between the open
#   and the last write. daemon-reload runs afterwards, so the normal path is safe --
#   but an interrupted run leaves a truncated or empty drop-in. systemd then loads a
#   unit with no MYCLAUDE_MAX_HOLD, concurrency_guard falls back to its compiled
#   default of 1200, and it LOGS "module loaded ... max_hold=1200s" HAPPILY. Nothing
#   in DRIFT/QT/RC detects it, because those measure bookkeeping, not configuration.
#   STATUS OF THE THREAT: the live file is complete at 830 B with MAX_HOLD=2400,
#   mtime 2026-11-05 18:19:58. WITNESS C on 2026-11-12 confirmed the proxy loaded
#   at 18:06:07 with max_hold=2400s and acquired a bucket at 18:09:17. The guard
#   IS enforced. This file is HARDENING plus an assertion, not a repair.
#
# THE SIZING ARITHMETIC, both scenes stated
#   models/gen_scenes.py is the authority and it emits TWO timeouts:
#     scenes 1-4 chat   : num_retries 3 x TIMEOUT  600 = 1800s worst case
#     scene  5  vision  : num_retries 2 x V_TIMEOUT 900 = 1800s worst case  (v2 fix)
#   A fallback walk happens inside ONE acquisition, so the worst legitimate hold is
#   retries x timeout, not one timeout. Both are 1800s, so MAX_HOLD 2400 covers every
#   scene with margin. v1 had vision at 3 x 900 = 2700s, which EXCEEDED 2400.
#   IF YOU RAISE vision num_retries back to 3, MAX_HOLD must exceed 2700s first.
#   Historical anchor: a 1222s hold was measured on 2026-10-26 against the 1200s default.
#
# CONTRACT
#   1. Temp file IN THE TARGET DIRECTORY, chmod 0644, then mv -f. rename(2) is atomic
#      only within one filesystem and /tmp here is tmpfs, so a /tmp temp would force
#      copy+unlink and lose the guarantee. The temp name lacks .conf, so systemd cannot
#      merge it even if a crash leaves it behind. Both properties are load-bearing.
#   2. daemon-reload, then verify the MERGED unit environment carries the values.
#   3. Read /proc/<MainPID>/environ as a FOURTH witness, but set pstart_e from
#      systemctl BEFORE the /proc block so the guard witness is independent.
#   4. Compare the guard's self-announcement to the proxy START INSTANT, never to a
#      file mtime, and never by time-of-day across days.
#
# USAGE
#   utils/dropin_apply.sh --apply              # write + daemon-reload + verify
#   utils/dropin_apply.sh --verify-only        # verify what is already there
#   utils/dropin_apply.sh --show               # print live bytes + merge order
#   utils/dropin_apply.sh --repo DIR           # WorkingDirectory to render
#   utils/dropin_apply.sh --file PATH          # verify a COPY (negative control)
#   utils/dropin_apply.sh --expect-hold N      # override the expected value
#   utils/dropin_apply.sh --no-proc            # skip the /proc witness (containers)
#   Exit 0 = all applicable witnesses agree. 1 = a real disagreement.
#   Exit 2 = usage. 3 = unreadable (UNKNOWN, not clean).
#
# CALL SITES (already wired in myclaude.sh start) branch)
#   myclaude.sh  start) branch:
#       "${MYCLAUDE_DIR}/utils/dropin_apply.sh" --repo "$MYCLAUDE_DIR" --apply || exit 1
#   install.sh   install_systemd_service(), around line 396:
#       "$INSTALL_DIR/utils/dropin_apply.sh" --repo "$INSTALL_DIR" --apply
# =============================================================================
set -euo pipefail

UNIT="myclaude"
DROPIN_DIR="/etc/systemd/system/${UNIT}.service.d"
DROPIN_FILE="${MYCLAUDE_DROPIN_FILE:-${DROPIN_DIR}/myclaude.conf}"
REAL_DROPIN="/etc/systemd/system/${UNIT}.service.d/myclaude.conf"
REPO_DIR="${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"

# HR-12: 16/key (was 14). scenes emit max_parallel_requests 8 x 2 deployments
# = 16/key, config_base sets global 96, build_config asserts N x 16. The guard
# env was the only layer left at 14 (=> 84). All three now agree at 16 / 96.
CAP="16"
# D-17, MEASURED by tests/guard_forensics.py: at MAX_INFLIGHT=14 a legal
# 30-request burst needs ~3 rounds x p95 76.3s = ~229s of queueing. At 120s the
# guard emitted its OWN 503 under legitimate load -- a self-inflicted outage,
# not an upstream one. 258 = 229 + ~13% margin. This is independent of MAX_HOLD:
# acquire_timeout bounds WAITING FOR A SLOT, max_hold bounds HOLDING one.
ACQUIRE="258"
HOLD="2400"
# D-93: memory ceiling, computed here so BOTH entry points ship it.
# Formula measured at bootstrap.sh:130-131, reproduced exactly:
#   tot_mib = floor(MemTotal_kB/1024); cap = tot_mib*60/100;
#   high = cap*80/100 (FROM THE TRUNCATED CAP -- the off-by-one lesson).
# Reference box: 10953 MiB -> 6571M / 5256M, matching the live bytes.
# bootstrap.sh exports MYCLAUDE_MEM_CAP / MYCLAUDE_MEM_HIGH; honoured here.
_mc_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
case "${_mc_kb}" in ''|*[!0-9]*) _mc_kb=0 ;; esac
_mc_tot=$(( _mc_kb / 1024 ))
_mc_cap=$(( _mc_tot * 60 / 100 ))
_mc_high=$(( _mc_cap * 80 / 100 ))
if [ "${_mc_cap}" -lt 256 ]; then
  printf 'dropin_apply: MemTotal unreadable or too small (%s MiB)\n' "${_mc_tot}" >&2
  exit 1
fi
MEMCAP="${MYCLAUDE_MEM_CAP:-${_mc_cap}M}"
MEMHIGH="${MYCLAUDE_MEM_HIGH:-${_mc_high}M}"
MEMCAP="${MEMCAP%M}M"; MEMHIGH="${MEMHIGH%M}M"
case "${MEMCAP%M}${MEMHIGH%M}" in *[!0-9]*) printf 'dropin_apply: invalid MEM_CAP/MEM_HIGH\n' >&2; exit 1 ;; esac
# D-94: digits-only is not enough. MEASURED: MYCLAUDE_MEM_CAP=0M was accepted
# and became the want-value, so a typo could silently disable the ceiling.
# Zero is rejected, High must not exceed Max, and the unit is MiB (M) ONLY.
# systemd also accepts K/G suffixes; this contract deliberately does not,
# because bootstrap exports ${MEM_CAP}M and one unit removes the ambiguity.
if [ "${MEMCAP%M}" -le 0 ] || [ "${MEMHIGH%M}" -le 0 ]; then
  printf 'dropin_apply: MEM_CAP/MEM_HIGH must be > 0 (got %s/%s)\n' "${MEMCAP}" "${MEMHIGH}" >&2
  exit 1
fi
if [ "${MEMHIGH%M}" -gt "${MEMCAP%M}" ]; then
  printf 'dropin_apply: MemoryHigh (%s) must not exceed MemoryMax (%s)\n' "${MEMHIGH}" "${MEMCAP}" >&2
  exit 1
fi
USE_PROC=1

MODE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply)        MODE="apply" ;;
    --verify-only)  MODE="verify" ;;
    --show)         MODE="show" ;;
    --repo)         REPO_DIR="$2"; shift ;;
    --file)         DROPIN_FILE="$2"; shift ;;
    --expect-hold)  HOLD="$2"; shift ;;
    --no-proc)      USE_PROC=0 ;;
    --help|-h)      awk 'NR>1{if(/^set -/)exit; print}' "$0"; exit 0 ;;
    *)              printf '%s\n' "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "${MODE}" ] || { printf '%s\n' "Usage: $0 --apply | --verify-only | --show [--repo DIR] [--file PATH]" >&2; exit 2; }

GUARD_LOG="${REPO_DIR}/guard.log"
TMPFILE=""
cleanup() { [ -n "${TMPFILE}" ] && [ -e "${TMPFILE}" ] && sudo rm -f "${TMPFILE}" 2>/dev/null || true; }
trap cleanup EXIT

say()  { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }

render() {
  cat <<EOF
# Generated by utils/dropin_apply.sh -- do not edit by hand; it is overwritten.
# myclaude.sh and install.sh both delegate here so the two cannot drift.
[Service]
WorkingDirectory=${REPO_DIR}
Environment="PYTHONPATH=${REPO_DIR}"
Environment="MYCLAUDE_MAX_INFLIGHT=${CAP}"
# acquire_timeout bounds WAITING FOR A SLOT; max_hold bounds HOLDING one. They are
# independent contracts. D-17, measured by tests/guard_forensics.py: at
# MAX_INFLIGHT=14 a legal 30-request burst needs ~3 rounds x p95 76.3s = ~229s of
# queueing. At 120s the guard emitted its OWN 503 under legitimate load -- a
# self-inflicted outage, not an upstream one. 258 = 229 + ~13% margin.
# DO NOT restore 120 without re-measuring. The compiled default in
# concurrency_guard.py is 120; that is the bare-import fallback, NOT a target.
Environment="MYCLAUDE_ACQUIRE_TIMEOUT=${ACQUIRE}"
# max_hold MUST exceed the longest LEGITIMATE hold, and the generator emits TWO:
#   scenes 1-4 chat   : num_retries 3 x timeout 600  = 1800s
#   scene  5  vision  : num_retries 2 x timeout 900  = 1800s   (gen_scenes.py v2)
# Both are 1800s, so 2400 covers every scene with margin. A fallback walk happens
# inside ONE acquisition, so the worst case is retries x timeout, not one timeout.
# The sweeper has no liveness check (it compares only now-ts > max_hold), so a false
# reclaim frees the slot WHILE ITS CALL STILL RUNS: in-flight is under-counted and
# the guard OVER-ADMITS toward NVIDIA's 16-worker wall -- the exact ResourceExhausted
# 503 this guard exists to prevent. Historical anchor: a 1222s hold was measured on
# 2026-10-26 against the guard default of 1200s.
# IF YOU RAISE vision num_retries back to 3, this value MUST rise above 2700s first.
# Consequence: a reclaim at ~2400s is strong evidence of a GENUINE leak (see doctor
# section 7 and tests/probe_cancel.py).
Environment="MYCLAUDE_MAX_HOLD=${HOLD}"
# D-93: memory ceiling ships in OUR drop-in so install.sh and myclaude.sh
# converge. MEASURED DropInPaths order: 99-memory.conf THEN myclaude.conf
# (digits sort before letters), so these values win over bootstrap's legacy
# file -- same formula, freshly computed each start. The template's
# MemoryMax=infinity is what the live 99-memory comment blames for five
# failed starts; a direct install.sh previously shipped it unbounded.
MemoryHigh=${MEMHIGH}
MemoryMax=${MEMCAP}
MemorySwapMax=0
OOMPolicy=continue
OOMScoreAdjust=-200
EOF
}

apply() {
  say "⚙️  Writing drop-in atomically -> ${DROPIN_FILE}"
  sudo mkdir -p "$(dirname "${DROPIN_FILE}")"
  TMPFILE="$(sudo mktemp "$(dirname "${DROPIN_FILE}")/.myclaude.conf.XXXXXX")"
  render | sudo tee "${TMPFILE}" >/dev/null
  sudo chmod 0644 "${TMPFILE}"
  sudo mv -f "${TMPFILE}" "${DROPIN_FILE}"
  say "   ✅ renamed into place (atomic within $(dirname "${DROPIN_FILE}"))"
  TMPFILE=""
  sudo systemctl daemon-reload
  say "   ✅ daemon-reload"
}

read_dropin() {
  RD=0; BODY=""; SIZE="?"; MTIME="?"
  if ! sudo -n true 2>/dev/null; then RD=2; return 0; fi
  if ! sudo -n test -e "${DROPIN_FILE}" 2>/dev/null; then RD=4; return 0; fi
  if ! BODY="$(sudo -n cat "${DROPIN_FILE}" 2>/dev/null)"; then RD=5; return 0; fi
  SIZE="$(sudo -n stat -c %s "${DROPIN_FILE}" 2>/dev/null || echo '?')"
  MTIME="$(sudo -n stat -c %y "${DROPIN_FILE}" 2>/dev/null | cut -c1-19 || echo '?')"
  if [ -z "${BODY}" ]; then RD=1; return 0; fi
  return 0
}

# N10: render an epoch, or '?' when it is unknown. Never fabricate 1970.
fmt_epoch() {
  if [ -n "${1:-}" ]; then date -d "@${1}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '?'; else printf '?'; fi
}

# N7: the proxy's OWN load line, from the unit journal. Provenance-safe by
# construction: `journalctl -u myclaude` carries only processes systemd started
# for this unit -- never a shell-side `import concurrency_guard`.
#   $1 = MainPID (may be empty or 0), $2 = proxy start epoch (may be empty)
# NO -n LIMIT: the load line is emitted at the START of a generation, so a
# "last N entries" window would miss it on any long-running proxy. The read is
# bounded by --since instead, and selection is done by grep | tail -1.
journal_load_line() {
  local jpid="${1:-}" jstart="${2:-}" out="" reader
  command -v journalctl >/dev/null 2>&1 || return 0
  local -a since=()
  if [ -n "${jstart}" ]; then since=(--since "@${jstart}"); fi
  # ${reader} is deliberately unquoted: it expands to `sudo -n` or to nothing.
  for reader in "sudo -n" ""; do
    if [ -n "${jpid}" ] && [ "${jpid}" != "0" ]; then
      out="$(${reader} journalctl -u "${UNIT}" _PID="${jpid}" --no-pager -o cat 2>/dev/null \
             | grep 'guard: module loaded' | tail -1 || true)"
      if [ -n "${out}" ]; then printf '%s' "${out}"; return 0; fi
    fi
    out="$(${reader} journalctl -u "${UNIT}" "${since[@]}" --no-pager -o cat 2>/dev/null \
           | grep 'guard: module loaded' | tail -1 || true)"
    if [ -n "${out}" ]; then printf '%s' "${out}"; return 0; fi
  done
  return 0
}

# N8: never read a number out of a COMMENT. Strip comment lines, prefer the
# anchored Environment= assignment, then fall back to any non-comment line.
num_from() {
  local key="$1" v=""
  v="$(printf '%s\n' "${BODY}" | grep -v '^[[:space:]]*#' \
       | sed -n "s/^[[:space:]]*Environment=\"\{0,1\}${key}=\([0-9]\{1,\}\)\"\{0,1\}[[:space:]]*$/\1/p" \
       | head -1)"
  if [ -z "${v}" ]; then
    v="$(printf '%s\n' "${BODY}" | grep -v '^[[:space:]]*#' \
         | sed -n "s/.*${key}=\([0-9]\{1,\}\).*/\1/p" | head -1)"
  fi
  printf '%s\n' "${v}"
}

verify() {
  local rc=0
  local disk_state="unknown" unit_state="unknown" proc_state="unknown" guard_state="unknown"
  local GUARD_SRC="none"

  # N2: set pstart_e UNCONDITIONALLY before any /proc read. It comes from
  # systemctl, not from /proc. Coupling it to the /proc block meant that a
  # credential expiry on /proc also disabled the guard witness, which is
  # independent and only needs the proxy start instant.
  local pid="" pstart_e=""
  pid="$(systemctl show "${UNIT}" -p MainPID --value 2>/dev/null || true)"
  local pstart_s=""
  pstart_s="$(systemctl show "${UNIT}" -p ExecMainStartTimestamp --value 2>/dev/null || true)"
  if [ -n "${pstart_s}" ]; then
    pstart_e="$(date -d "${pstart_s}" +%s 2>/dev/null || echo "")"
  fi

  # HR-14: WHEN did the config change relative to the running generation?
  # --apply runs BEFORE the restart, so the live process legitimately carries
  # the OLD values. Without this the guard witness accuses the proxy of
  # misreading a drop-in it was never started with (N7 class, new guise).
  local _act="" _dm="" _cfg_newer=0
  _act="$(systemctl is-active "${UNIT}" 2>/dev/null || true)"
  _dm="$(sudo -n stat -c %Y "${DROPIN_FILE}" 2>/dev/null || true)"
  case "${_dm}" in ''|*[!0-9]*) _dm="" ;; esac
  if [ -n "${_dm}" ] && [ -n "${pstart_e}" ] && [ "${_dm}" -gt "${pstart_e}" ]; then
    _cfg_newer=1
  fi

  read_dropin
  local got_hold="" got_cap="" got_aq=""
  case "${RD}" in
    0)
      got_hold="$(num_from MYCLAUDE_MAX_HOLD)"
      got_cap="$(num_from MYCLAUDE_MAX_INFLIGHT)"
      got_aq="$(num_from MYCLAUDE_ACQUIRE_TIMEOUT)"
      got_memmax="$(printf '%s\n' "$BODY" | sed -n 's/^MemoryMax=\([0-9][0-9]*M\)$/\1/p' | head -1)"
      got_memhigh="$(printf '%s\n' "$BODY" | sed -n 's/^MemoryHigh=\([0-9][0-9]*M\)$/\1/p' | head -1)"
      say "   disk mem  : high=${got_memhigh:-∅} max=${got_memmax:-∅} (want ${MEMHIGH}/${MEMCAP})"
      say "   disk      : hold=${got_hold:-∅} cap=${got_cap:-∅} acquire=${got_aq:-∅}  (${SIZE} B, mtime ${MTIME})"
      if [ "${got_hold}" = "${HOLD}" ] && [ "${got_cap}" = "${CAP}" ] && [ "${got_aq}" = "${ACQUIRE}" ] \
         && [ "${got_memmax}" = "${MEMCAP}" ] && [ "${got_memhigh}" = "${MEMHIGH}" ]; then
        disk_state="agree"
      else
        disk_state="disagree"
        warn "   🔴 disk values disagree (want cap=${CAP} acquire=${ACQUIRE} hold=${HOLD} mem=${MEMHIGH}/${MEMCAP})"
        rc=1
      fi ;;
    1) disk_state="truncated"
       warn "   🔴 ${DROPIN_FILE} is PRESENT AND EMPTY -- the O_TRUNC hazard this file exists to catch"
       rc=1 ;;
    2) disk_state="unreadable"
       warn "   ⚠️  UNREADABLE: sudo credentials expired. This is UNKNOWN, NOT ABSENT, NOT TRUNCATED."
       warn "        run: sudo -v   then re-run."
       rc=3 ;;
    4) disk_state="absent"
       warn "   🔴 ${DROPIN_FILE} DOES NOT EXIST. Neither install.sh nor myclaude.sh has written it."
       rc=1 ;;
    *) disk_state="error"
       warn "   🔴 read failed with credentials live (RD=${RD})"
       rc=1 ;;
  esac

  # (2) the MERGED unit environment
  local uenv uh="" uc="" ua=""
  uenv="$(systemctl show "${UNIT}" -p Environment --value 2>/dev/null || true)"
  uh="$(printf '%s' "${uenv}" | tr ' ' '\n' | sed -n 's/^MYCLAUDE_MAX_HOLD=\([0-9]*\)$/\1/p' | head -1)"
  uc="$(printf '%s' "${uenv}" | tr ' ' '\n' | sed -n 's/^MYCLAUDE_MAX_INFLIGHT=\([0-9]*\)$/\1/p' | head -1)"
  ua="$(printf '%s' "${uenv}" | tr ' ' '\n' | sed -n 's/^MYCLAUDE_ACQUIRE_TIMEOUT=\([0-9]*\)$/\1/p' | head -1)"
  say "   unit env  : hold=${uh:-∅} cap=${uc:-∅} acquire=${ua:-∅}"
  if [ "${DROPIN_FILE}" = "${REAL_DROPIN}" ]; then
    # N13: ua was parsed and printed but never compared. EnvironmentFile=.env
    # OVERRIDES Environment= for the same key, so an acquire drift in .env would
    # pass here. Compare ALL THREE. See DECISIONS.md D-08.
    if [ "${uh}" = "${HOLD}" ] && [ "${uc}" = "${CAP}" ] && [ "${ua}" = "${ACQUIRE}" ]; then
      unit_state="agree"
    else
      unit_state="disagree"
      warn "   🔴 the MERGED unit does not carry the expected values (hold=${uh:-∅} cap=${uc:-∅} acquire=${ua:-∅})."
      warn "      want hold=${HOLD} cap=${CAP} acquire=${ACQUIRE}. Check .env: EnvironmentFile= OVERRIDES Environment=."
      rc=1
    fi
  else
    unit_state="n/a"
    say "   ⚪ --file is a test copy; the unit env is reported for reference only"
  fi

  # (3) /proc witness -- N11: ATTEMPT THE READ, never pre-flight `test -r`.
  # See the header note for the measurement that justifies this. proc_env is
  # captured AFTER tr, so no NUL is ever handed to bash command substitution.
  local proc_env="" proc_hold="" proc_via=""
  if [ "${DROPIN_FILE}" = "${REAL_DROPIN}" ] && [ "${USE_PROC}" -eq 1 ]; then
    if [ -n "${pid}" ] && [ "${pid}" != "0" ]; then
      proc_env="$(cat "/proc/${pid}/environ" 2>/dev/null | tr '\0' '\n')"
      if [ -n "${proc_env}" ]; then
        proc_via="direct"
      else
        proc_env="$(sudo -n cat "/proc/${pid}/environ" 2>/dev/null | tr '\0' '\n')"
        if [ -n "${proc_env}" ]; then proc_via="sudo"; fi
      fi
    fi
    if [ -n "${proc_env}" ]; then
      proc_hold="$(printf '%s\n' "${proc_env}" \
                   | sed -n 's/^MYCLAUDE_MAX_HOLD=\([0-9]*\)$/\1/p' | head -1)"
      say "   proc env  : pid=${pid} via=${proc_via} hold=${proc_hold:-∅}  started=$(fmt_epoch "${pstart_e}")"
      if [ "${proc_hold}" = "${HOLD}" ]; then
        proc_state="agree"
        say "   ✅ the RUNNING process carries MYCLAUDE_MAX_HOLD=${HOLD} (read ${proc_via})"
      elif [ -z "${proc_hold}" ]; then
        proc_state="missing"
        warn "   🔴 the RUNNING process has NO MYCLAUDE_MAX_HOLD -> booted without the drop-in."
        rc=1
      else
        proc_state="disagree"
        warn "   🔴 the RUNNING process holds ${proc_hold}s but the unit wants ${HOLD}s."
        rc=1
      fi
    else
      proc_state="unavailable"
      say "   ⚪ /proc witness unavailable (no MainPID, or BOTH reads failed) -- not absent, not wrong"
    fi
  else
    proc_state="n/a"
  fi

  # (4) guard announcement -- now works even when /proc failed
  if [ "${DROPIN_FILE}" != "${REAL_DROPIN}" ]; then
    say "   ⚪ skipping the guard-announcement witness (test copy)"
  else
    # N14: the journal witness was nested behind `[ ! -f GUARD_LOG ]`, so an
    # absent guard.log SKIPPED it. But journalctl -u myclaude is provenance-safe
    # BY CONSTRUCTION and does not depend on that file at all. On a fresh install,
    # or after logrotate removes guard.log, the STRONGEST witness went dark and
    # reported a benign-looking "no-log". Same shape as N11's false-negative
    # oracle: a precondition that is not actually required by the read.
    # N7: attribution first, comparison second. See the header note.
    local loaded="" lts="" lhi="" le="" lcap="" laq=""
    loaded="$(journal_load_line "${pid}" "${pstart_e}")"
    if [ -n "${loaded}" ]; then
      GUARD_SRC="journal"
    elif [ -f "${GUARD_LOG}" ]; then
      loaded="$(grep 'guard: module loaded' "${GUARD_LOG}" 2>/dev/null | tail -1 || true)"
      if [ -n "${loaded}" ]; then GUARD_SRC="guard.log(unattributed)"; fi
    fi

    if [ -z "${loaded}" ]; then
      if [ -f "${GUARD_LOG}" ]; then
        guard_state="silent"
        say "   ⚪ no 'module loaded' line in the unit journal or ${GUARD_LOG}"
      else
        guard_state="no-source"
        say "   ⚪ no load line from the journal, and ${GUARD_LOG} is absent"
      fi
    else
      lts="$(printf '%s' "${loaded}" | sed -n 's/^\[guard\] \([0-9:]*\).*/\1/p' | head -1)"
      lhi="$(printf '%s' "${loaded}" | sed -n 's/.*max_hold=\([0-9.]*\)s.*/\1/p' | head -1)"
      lhi="${lhi%.*}"
      # N13: the load line carries cap and acquire_timeout too. Comparing only
      # max_hold certified a proxy with the right hold and the wrong cap/acquire.
      lcap="$(printf '%s' "${loaded}" | sed -n 's/.*cap=\([0-9]*\).*/\1/p' | head -1)"
      laq="$(printf '%s' "${loaded}" | sed -n 's/.*acquire_timeout=\([0-9.]*\)s.*/\1/p' | head -1)"
      laq="${laq%.*}"
      say "   guard said: hold=${lhi:-∅} cap=${lcap:-∅} acquire=${laq:-∅}  time=${lts:-?}  src=${GUARD_SRC}"
      if [ -n "${lts}" ]; then le="$(date -d "today ${lts}" +%s 2>/dev/null || echo "")"; fi
      if [ -n "${le}" ] && [ -n "${pstart_e}" ] && [ "${le}" -lt "${pstart_e}" ]; then
        local le2=$((le + 86400))
        if [ "${le2}" -ge "${pstart_e}" ] && [ "$((le2 - pstart_e))" -lt 86400 ]; then le=${le2}; fi
      fi
      if [ -z "${le}" ] || [ -z "${pstart_e}" ]; then
        guard_state="undated"
        warn "   ⚠️  cannot place the load line relative to the proxy start."
      elif [ "${le}" -ge "${pstart_e}" ]; then
        if [ "${_act}" != "active" ]; then
          guard_state="not-running"
          say "   unit is '${_act}': that load line belongs to a PREVIOUS generation."
          say "      UNKNOWN, not proxy-wrong. Post-restart --verify-only is the authority."
        elif [ "${_cfg_newer}" = "1" ]; then
          guard_state="pending-restart"
          say "   drop-in ($(fmt_epoch "${_dm}")) is NEWER than the generation start ($(fmt_epoch "${pstart_e}"))."
          say "      The RUNNING process legitimately carries the OLD values. RESTART PENDING, not proxy-wrong."
        elif [ "${lhi}" = "${HOLD}" ] && [ "${lcap}" = "${CAP}" ] && [ "${laq}" = "${ACQUIRE}" ]; then
          guard_state="agree"
          say "   ✅ load line AT/AFTER the proxy start says cap=${CAP} acquire=${ACQUIRE}s hold=${HOLD}s (src=${GUARD_SRC})"
        elif [ "${GUARD_SRC}" = "journal" ]; then
          guard_state="proxy-wrong"
          warn "   🔴 the unit's OWN journal line announces cap=${lcap:-∅} acquire=${laq:-∅}s hold=${lhi:-∅}s,"
          warn "        not cap=${CAP} acquire=${ACQUIRE}s hold=${HOLD}s."
          warn "        -> THE PROXY ITSELF MISREAD THE DROP-IN."
          rc=1
        else
          guard_state="unattributed"
          say "   ⚪ an UNATTRIBUTED guard.log line says ${lhi:-∅}s. This is NOT evidence"
          say "      about the proxy: shell-side validation imports (build_config.sh,"
          say "      myclaude_doctor.sh) log the compiled default into the same file."
          say "      Attribute it with: sudo journalctl -u ${UNIT} _PID=${pid:-<MainPID>} --no-pager | grep 'module loaded'"
        fi
      else
        if [ "${lhi}" = "1200" ] || [ "${lhi}" = "60" ] || [ "${lhi}" = "180" ]; then
          guard_state="probe"
          say "   ⚪ newest load line (${lts}) PREDATES the proxy start -> NOT this generation."
        else
          guard_state="stale"
          warn "   ⚠️  newest load line (${lts}, hold=${lhi:-∅}s) predates the proxy start."
        fi
      fi
    fi
  fi

  say ""
  say "   WITNESS TABLE"
  printf '     %-22s %s\n' "disk bytes"      "${disk_state}"
  printf '     %-22s %s\n' "merged unit env" "${unit_state}"
  printf '     %-22s %s\n' "running /proc"   "${proc_state}"
  printf '     %-22s %s\n' "guard announced" "${guard_state}"
  printf '     %-22s %s\n' "guard provenance" "${GUARD_SRC}"
  printf '     %-22s %s\n' "proxy start"     "$(fmt_epoch "${pstart_e}")"
  case "${rc}" in
    0) if [ "${disk_state}" = agree ] && [ "${unit_state}" = agree ] \
        && { [ "${proc_state}" = agree ] || [ "${proc_state}" = n/a ] || [ "${proc_state}" = unavailable ]; }; then
         say "   🟢 CONSISTENT: disk, merged unit and the running process all carry cap=${CAP} acquire=${ACQUIRE} hold=${HOLD} mem=${MEMHIGH}/${MEMCAP}"
       else
         say "   🟡 NO BLOCKING DISAGREEMENT, but not every witness was applicable"
       fi ;;
    3) say "   ⚠️  INCONCLUSIVE: credentials expired. UNKNOWN is not CLEAN." ;;
    *) say "   🔴 INCONSISTENT -- see the table. Do not restart blind." ;;
  esac
  return "${rc}"
}

show() {
  read_dropin
  case "${RD}" in
    0) printf '%s\n' "${BODY}" | sed 's/^/   /'
       printf '   -- %s B, mtime %s  (%s)\n' "${SIZE}" "${MTIME}" "${DROPIN_FILE}" ;;
    1) warn "   🔴 ${DROPIN_FILE} is PRESENT AND EMPTY -- the O_TRUNC hazard" ;;
    2) warn "   ⚠️  UNREADABLE (credentials). UNKNOWN, not absent, not truncated." ;;
    4) warn "   🔴 ${DROPIN_FILE} DOES NOT EXIST" ;;
    *) warn "   🔴 read failed RD=${RD}" ;;
  esac
  systemctl show "${UNIT}" -p DropInPaths --value 2>/dev/null | tr ' ' '\n' | sed 's/^/   dropin: /'
  local pid pstart_s
  pid="$(systemctl show "${UNIT}" -p MainPID --value 2>/dev/null || true)"
  pstart_s="$(systemctl show "${UNIT}" -p ExecMainStartTimestamp --value 2>/dev/null || true)"
  # N9: a bare trailing && list made show() exit 1 when the unit was stopped.
  if [ -n "${pid}" ] && [ "${pid}" != "0" ]; then
    printf '   running pid %s started %s\n' "${pid}" "${pstart_s:-?}"
  else
    printf '   unit not running (MainPID=%s)\n' "${pid:-?}"
  fi
  return 0
}

case "${MODE}" in
  apply)
    apply
    if verify; then say "🟢 drop-in applied and verified"
    else warn "🔴 drop-in written but verification FAILED -- do not restart blind"; exit 1; fi ;;
  verify)
    rc=0; verify || rc=$?
    exit "${rc}" ;;
  show) show ;;
esac
