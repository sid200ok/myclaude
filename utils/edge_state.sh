#!/usr/bin/env bash
# =============================================================================
# utils/edge_state.sh -- authoritative edge/backend coordinates, by MEASUREMENT.
# Version: 1.3   Date: 2026-11-23   Owner: myclaude
#
# WHY THIS FILE EXISTS
#   On 2026-11-19 nginx was bound to one port while nginx -T advertised another,
#   and .litellm_port named a port that answered 000. Three sources disagreed and
#   every one looked authoritative:
#     * nginx -t passed        -- a FRESH process with FRESH shared zones cannot
#                                 see a zone-key conflict with the RUNNING master
#     * systemctl reload -> 0  -- the signal was sent; the master rejects the
#                                 config ASYNCHRONOUSLY and logs [emerg]
#     * .litellm_port          -- published from a readiness claim belonging to
#                                 an EARLIER port generation
#   The journal named the cause:
#     limit_req "api_key_limit" uses the "$myclaude_client_key" key while
#     previously it used the "$http_authorization" key
#   A limit_req_zone shared-memory key CANNOT be re-keyed by SIGHUP. Only a
#   restart (new master, new zones) applies it. myclaude.sh NG1 now chooses the
#   apply mode from the collateral and verifies the bound socket.
#
# v1.0 -> v1.1, five defects found by its own first run
#   E7  emerg counted over the last 400 journal LINES, so a fixed conflict kept
#       reporting 2 forever. A red number that never clears is a red number that
#       gets ignored. Now bounded by nginx ActiveEnterTimestamp, with the
#       historical count reported separately so nothing is hidden.
#   E8  backend listeners identified by grep -Ei 'litellm|python', which matches
#       ANY python process on the box. It reported a foreign listener (54414) as
#       "litellm bound" while doctor's singleton check passed. Now matched by
#       pid=<MainPID>, from systemctl; foreign listeners get their own field.
#   E9  probe() did `curl -w %{http_code} ... || printf 000`. curl already prints
#       000 AND exits non-zero, so the fallback appended a second one -> 000000.
#       The verdict was unaffected; the printed value was wrong. Now captured
#       and normalised, never appended.
#   E10 `grep -oE 'listen [0-9]+'` cannot match `listen [::]:PORT`, so an
#       IPv6-only site would look like it had no disk intent at all. Now the
#       port is extracted from the whole directive.
#   E16 the verdict said GREEN while ports were UNPINNED and guard caps had
#       drifted. This tool checks COORDINATES, not caps. The scope is now stated
#       in the verdict and pins are surfaced as an advisory field.
#
# THE FOUR SOURCES, and what each can and cannot prove
#   1. disk intent   : nginx -T listen directives        (what the NEXT apply wants)
#   2. kernel truth  : ss -ltnp sockets + owning pid     (what is bound NOW)
#   3. behaviour     : curl /health on each candidate    (what actually answers)
#   4. declared state: .nginx_port / .litellm_port       (what clients are told)
#   Agreement of 1+2+3 is the ONLY definition of a healthy edge. A state file
#   that disagrees with them is a stale coordinate, not an authority.
#
# SCOPE, stated so GREEN is never over-read
#   IN  : edge port, backend port, disk/kernel/behaviour/state agreement,
#         nginx emerg since the current master started, port-pin presence.
#   OUT : guard caps (see utils/dropin_apply.sh), model health (see
#         myclaude_doctor.sh), vision routing (tests/probe_vision_routing.py).
#
# USAGE
#   utils/edge_state.sh            human report
#   utils/edge_state.sh --json     machine report
#   utils/edge_state.sh --quiet    verdict line only
#   Exit 0 = coordinates consistent and answering
#   Exit 1 = a real divergence
#   Exit 3 = UNKNOWN: a required source could not be read (never reported clean)
#
# SAFETY
#   Read-only. No writes, no systemctl mutations, no nginx -s, no repairs.
#   Execute it; do not source it. No secret is read or printed.
# =============================================================================
set -uo pipefail

REPO_DIR="${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
MODE=human
for a in "$@"; do
  case "$a" in
    --json)  MODE=json ;;
    --quiet) MODE=quiet ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) printf '%s\n' "unknown arg: $a" >&2; exit 2 ;;
  esac
done
say() { [ "$MODE" = human ] && printf '%s\n' "$*"; return 0; }

# --- preflight: a missing tool or expired credential is UNKNOWN, never clean ---
SUDO_OK=0; sudo -n true 2>/dev/null && SUDO_OK=1
HAVE_SS=0;   command -v ss   >/dev/null 2>&1 && HAVE_SS=1
HAVE_CURL=0; command -v curl >/dev/null 2>&1 && HAVE_CURL=1
UNKNOWN=""
[ "$HAVE_SS" -eq 1 ]   || UNKNOWN="${UNKNOWN} ss-absent"
[ "$HAVE_CURL" -eq 1 ] || UNKNOWN="${UNKNOWN} curl-absent"
[ "$SUDO_OK" -eq 1 ]   || UNKNOWN="${UNKNOWN} sudo-expired(pid-attribution+nginx-T+journal)"

# --- unit facts (no elevation needed) -----------------------------------------
MAINPID="$(systemctl show myclaude -p MainPID --value 2>/dev/null || true)"
UNIT_PORT="$(systemctl show myclaude -p ExecStart --no-pager 2>/dev/null \
  | grep -oE -- '--port[= ][0-9]+' | grep -oE '[0-9]+' | head -1 || true)"
NG_START_S="$(systemctl show nginx -p ActiveEnterTimestamp --value 2>/dev/null || true)"
NG_START_E=""
[ -n "$NG_START_S" ] && NG_START_E="$(date -d "$NG_START_S" +%s 2>/dev/null || true)"

# D-85: ActiveEnterTimestamp is the MASTER's birth and does NOT move on reload.
# MEASURED 2026-11-28: master born Nov 24, newest worker born Nov 28 00:36:18,
# so the "since master started" window spanned FOUR DAYS and every port
# generation in them. 10 emerg named the OLD port 45041; ZERO named the live
# one, yet rc=1 while every coordinate agreed. That is a FALSE RED.
# The question is "did nginx fail to apply the CURRENT config", so the window
# starts at the LAST APPLY = the newest worker's start.
# SOURCE, corrected by measurement: /proc/<pid> mtime was proposed and REFUTED
# -- ps said 00:36:18 while /proc mtime said 00:43:19 for the SAME pid, 421s
# apart. So use ps -o lstart=, which is measured to agree, and FALL BACK to the
# master start when ps or date cannot provide it. GNU-dependent; the fallback
# degrades to the old behaviour rather than inventing a timestamp.
NG_MASTER_PID="$(systemctl show nginx -p MainPID --value 2>/dev/null || true)"
NG_HZ="$(getconf CLK_TCK 2>/dev/null || echo 100)"
NG_BT="$(awk '/^btime /{print $2}' /proc/stat 2>/dev/null || true)"
case "$NG_HZ" in ''|*[!0-9]*) NG_HZ=100 ;; esac
case "$NG_BT" in ''|*[!0-9]*) NG_BT="" ;; esac
NG_RELOAD_E="$NG_START_E"
if [ -n "$NG_MASTER_PID" ] && [ "$NG_MASTER_PID" != "0" ]; then
  for _w in $(pgrep -P "$NG_MASTER_PID" 2>/dev/null || true); do
    # D-86: MEASURED 2026-11-28 -- /proc/<pid>/stat field 22 (starttime in
    # ticks) + /proc/stat btime, divided by CLK_TCK, gave delta 0 against
    # ps -o lstart= on BOTH nginx workers. Pure file reads and integer
    # arithmetic, so this works on busybox too; ps and date -d are GNU.
    # The portable source was measured in the same turn I chose the GNU one.
    _we=""
    if [ -n "${NG_BT:-}" ] && [ -n "${NG_HZ:-}" ]; then
      _t="$(sed 's/.*) //' "/proc/$_w/stat" 2>/dev/null | awk '{print $20}')"
      case "$_t" in ''|*[!0-9]*) _t="" ;; esac
      [ -n "$_t" ] && _we=$(( NG_BT + _t / NG_HZ ))
    fi
    if [ -z "$_we" ]; then
      _ws="$(ps -o lstart= -p "$_w" 2>/dev/null | sed 's/^ *//')"
      [ -n "$_ws" ] || continue
      _we="$(date -d "$_ws" +%s 2>/dev/null || true)"
    fi
    case "$_we" in ''|*[!0-9]*) continue ;; esac
    if [ -z "$NG_RELOAD_E" ] || [ "$_we" -gt "$NG_RELOAD_E" ]; then NG_RELOAD_E="$_we"; fi
  done
fi

# --- source 1: disk intent (E10: IPv6-safe port extraction) -------------------
DISK_PORTS=""
if [ "$SUDO_OK" -eq 1 ]; then
  DISK_PORTS="$(sudo -n nginx -T 2>/dev/null \
    | grep -oE '^[[:space:]]*listen[[:space:]]+[^;]+' \
    | grep -oE '[0-9]{2,5}' | sort -un | tr '\n' ' ')"
fi
DISK_PORTS="${DISK_PORTS% }"

# --- source 2: kernel truth (E8: owner by pid, not by process name) -----------
SS_OUT=""
if [ "$HAVE_SS" -eq 1 ]; then
  if [ "$SUDO_OK" -eq 1 ]; then
    SS_OUT="$(sudo -n ss -ltnp 2>/dev/null | tail -n +2)"
  else
    SS_OUT="$(ss -ltn 2>/dev/null | tail -n +2)"
  fi
fi
ports_of() { awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' '; }
NGINX_BOUND="$(printf '%s\n' "$SS_OUT" | grep -i nginx | ports_of)"; NGINX_BOUND="${NGINX_BOUND% }"
BACK_BOUND=""; FOREIGN=""
if [ -n "$MAINPID" ] && [ "$MAINPID" != "0" ] && [ "$SUDO_OK" -eq 1 ]; then
  BACK_BOUND="$(printf '%s\n' "$SS_OUT" | grep -F "pid=${MAINPID}," | ports_of)"; BACK_BOUND="${BACK_BOUND% }"
  FOREIGN="$(printf '%s\n' "$SS_OUT" | grep -Ei 'python|litellm|uvicorn' \
    | grep -vF "pid=${MAINPID}," | ports_of)"; FOREIGN="${FOREIGN% }"
fi

# --- source 3: behaviour (E9: capture, never append) --------------------------
probe() {
  local p="${1:-}" path="${2:-/}" c=""
  if [ "$HAVE_CURL" -ne 1 ] || [ -z "$p" ]; then printf '000'; return 0; fi
  c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
        "http://127.0.0.1:${p}${path}" 2>/dev/null || true)"
  case "$c" in ''|*[!0-9]*) c=000 ;; esac
  printf '%s' "$c"
}

# --- source 4: declared state + pins ------------------------------------------
DECL_NGINX="$(cat "$REPO_DIR/.nginx_port" 2>/dev/null || true)"
DECL_LITELLM="$(cat "$REPO_DIR/.litellm_port" 2>/dev/null || true)"
strip() { printf '%s' "${1:-}" | tr -d '"'"'"' \r'; }
PIN_L="$(strip "$(sed -n 's/^MYCLAUDE_LITELLM_PORT=//p' "$REPO_DIR/.env" 2>/dev/null | head -1)")"
PIN_N="$(strip "$(sed -n 's/^MYCLAUDE_NGINX_PORT=//p' "$REPO_DIR/.env" 2>/dev/null | head -1)")"
# OWNER DIRECTIVE (DECISIONS.md D-01): DYNAMIC PORTS ONLY. A pin in .env is a
# POLICY VIOLATION, not a convenience. v1.1 rewarded it with "present-and-current",
# a green word for a forbidden state. The claude() wrapper re-reads .nginx_port on
# every invocation, so a moving edge self-heals -- pins are unnecessary AND banned.
PINS="dynamic-only"
if [ -n "$PIN_L" ] || [ -n "$PIN_N" ]; then
  PINS="PINNED-violates-directive"
fi

# --- E7: emerg bounded by the CURRENT nginx master, history kept separately ---
EMERG_SINCE=""; EMERG_HIST=""; EMERG_LAST=""
if [ "$SUDO_OK" -eq 1 ]; then
  if [ -n "$NG_START_E" ]; then
    SINCE="$(date -d "@${NG_RELOAD_E:-$NG_START_E}" '+%Y-%m-%d %H:%M:%S')"
    J="$(sudo -n journalctl -u nginx --no-pager --since "$SINCE" 2>/dev/null || true)"
  else
    J="$(sudo -n journalctl -u nginx --no-pager -n 400 2>/dev/null || true)"
  fi
  EMERG_SINCE="$(printf '%s\n' "$J" | grep -c emerg || true)"
  EMERG_LAST="$(printf '%s\n' "$J" | grep emerg | tail -1 || true)"
  JA="$(sudo -n journalctl -u nginx --no-pager -n 400 2>/dev/null || true)"
  EMERG_HIST="$(printf '%s\n' "$JA" | grep -c emerg || true)"
fi

# --- verdict ------------------------------------------------------------------
RC=0; EDGE_OK=0; BACK_OK=0; EDGE_NOTE=""; BACK_NOTE=""
AUTH_EDGE=""
for p in $NGINX_BOUND; do
  if [ "$(probe "$p" /health)" = "200" ]; then AUTH_EDGE="$p"; break; fi
done
if [ -n "$AUTH_EDGE" ]; then EDGE_OK=1
else RC=1; EDGE_NOTE="no nginx-bound port answers /health"; fi

DISK_MATCH="n/a"
if [ -n "$DISK_PORTS" ] && [ -n "$AUTH_EDGE" ]; then
  case " $DISK_PORTS " in
    *" $AUTH_EDGE "*) DISK_MATCH="yes" ;;
    *) DISK_MATCH="no"; RC=1
       EDGE_NOTE="${EDGE_NOTE}; disk wants [$DISK_PORTS] but nginx is bound to [$NGINX_BOUND] -- a reload was REJECTED (zone-key change needs a RESTART)" ;;
  esac
fi

DECL_EDGE_MATCH="n/a"
if [ -n "$DECL_NGINX" ] && [ -n "$AUTH_EDGE" ]; then
  if [ "$DECL_NGINX" = "$AUTH_EDGE" ]; then DECL_EDGE_MATCH="yes"
  else DECL_EDGE_MATCH="no"; RC=1; EDGE_NOTE="${EDGE_NOTE}; .nginx_port=$DECL_NGINX is STALE"; fi
elif [ -z "$DECL_NGINX" ]; then DECL_EDGE_MATCH="absent"; RC=1
  EDGE_NOTE="${EDGE_NOTE}; .nginx_port ABSENT"; fi

BACK_CAND="${UNIT_PORT:-$DECL_LITELLM}"
if [ -n "$BACK_CAND" ]; then
  BC="$(probe "$BACK_CAND" /health/liveliness)"
  if [ "$BC" = "200" ]; then BACK_OK=1
  else RC=1; BACK_NOTE="backend $BACK_CAND /health/liveliness -> $BC"; fi
else
  RC=1; BACK_NOTE="no backend port known (unit ExecStart and .litellm_port both empty)"
fi
BACK_OWNER="n/a"
if [ -n "$BACK_CAND" ] && [ -n "$BACK_BOUND" ]; then
  case " $BACK_BOUND " in
    *" $BACK_CAND "*) BACK_OWNER="mainpid" ;;
    *) BACK_OWNER="not-mainpid"; RC=1
       BACK_NOTE="${BACK_NOTE}; port $BACK_CAND is not owned by MainPID $MAINPID (bound: [$BACK_BOUND])" ;;
  esac
fi
DECL_BACK_MATCH="n/a"
if [ -n "$DECL_LITELLM" ] && [ -n "$BACK_CAND" ]; then
  if [ "$DECL_LITELLM" = "$BACK_CAND" ]; then DECL_BACK_MATCH="yes"
  else DECL_BACK_MATCH="no"; RC=1; BACK_NOTE="${BACK_NOTE}; .litellm_port=$DECL_LITELLM != unit port $BACK_CAND"; fi
elif [ -z "$DECL_LITELLM" ]; then
  DECL_BACK_MATCH="absent"; RC=1; BACK_NOTE="${BACK_NOTE}; .litellm_port ABSENT"
fi

# A live emerg since this master started is a real failure, not history.
if [ -n "$EMERG_SINCE" ] && [ "$EMERG_SINCE" -gt 0 ] 2>/dev/null; then
  RC=1
  _sep=""; [ -n "$EDGE_NOTE" ] && _sep="; "
  EDGE_NOTE="${EDGE_NOTE}${_sep}$EMERG_SINCE emerg since the LAST APPLY ($(date -d "@${NG_RELOAD_E:-$NG_START_E}" '+%F %T' 2>/dev/null || echo '?'))"
fi
if [ "$PINS" != "dynamic-only" ]; then
  RC=1
  EDGE_NOTE="${EDGE_NOTE}; .env PINS ports -- owner directive is DYNAMIC ONLY. Remove MYCLAUDE_*_PORT from .env (DECISIONS.md D-01)"
fi
# D-18: UNKNOWN outranks a RED that was DERIVED from the unreadable source.
# The old guard only upgraded GREEN -> UNKNOWN. With sudo expired, ss -ltnp
# cannot attribute owning pids and nginx -T cannot be read, so NGINX_BOUND is
# empty BY CONSTRUCTION -> AUTH_EDGE empty -> RC=1 guaranteed. UNKNOWN could
# never fire, and the 1) branch then prescribed `systemctl restart nginx`.
# MEASURED 2026-11-23: edge=NONE rc=1 while the installer selftest's own
# `ss -tuln` confirmed 45041 and 45855 LISTENING in the same session. The RED
# was an artifact of blindness, not a divergence. D-04 corollary / D-15 rule 5.
if [ -n "$UNKNOWN" ]; then
  if [ "$RC" -ne 0 ]; then
    EDGE_NOTE="${EDGE_NOTE}; RED DOWNGRADED to UNKNOWN -- it was derived while [$UNKNOWN], so it is not evidence of a divergence"
  fi
  RC=3
fi

if [ "$MODE" = json ]; then
  printf '{"edge":{"auth":"%s","bound":"%s","disk":"%s","declared":"%s","disk_match":"%s","declared_match":"%s","ok":%s},"backend":{"port":"%s","mainpid":"%s","bound":"%s","owner":"%s","foreign_listeners":"%s","declared":"%s","declared_match":"%s","ok":%s},"nginx":{"started":"%s","emerg_since_start":"%s","emerg_last400":"%s"},"port_pins":"%s","unknown":"%s","rc":%s}\n' \
    "$AUTH_EDGE" "$NGINX_BOUND" "$DISK_PORTS" "$DECL_NGINX" "$DISK_MATCH" "$DECL_EDGE_MATCH" "$EDGE_OK" \
    "$BACK_CAND" "$MAINPID" "$BACK_BOUND" "$BACK_OWNER" "$FOREIGN" "$DECL_LITELLM" "$DECL_BACK_MATCH" "$BACK_OK" \
    "$NG_START_S" "${EMERG_SINCE:-}" "${EMERG_HIST:-}" "$PINS" "$UNKNOWN" "$RC"
elif [ "$MODE" = quiet ]; then
  printf 'edge=%s backend=%s pins=%s rc=%s\n' "${AUTH_EDGE:-NONE}" "${BACK_CAND:-NONE}" "$PINS" "$RC"
else
  say "== EDGE STATE v1.3 (coordinates only; measured, never inferred) =="
  printf '  %-28s %s\n' "nginx bound (kernel)"    "${NGINX_BOUND:-UNKNOWN}"
  printf '  %-28s %s\n' "nginx disk intent"       "${DISK_PORTS:-UNKNOWN}"
  printf '  %-28s %s\n' "authoritative edge"      "${AUTH_EDGE:-NONE}"
  printf '  %-28s %s\n' ".nginx_port declared"    "${DECL_NGINX:-ABSENT}"
  printf '  %-28s %s\n' "disk == bound"           "$DISK_MATCH"
  printf '  %-28s %s\n' "declared == auth edge"   "$DECL_EDGE_MATCH"
  printf '  %-28s %s\n' "unit ExecStart --port"   "${UNIT_PORT:-UNKNOWN}"
  printf '  %-28s %s\n' "myclaude MainPID"        "${MAINPID:-UNKNOWN}"
  printf '  %-28s %s\n' "bound by MainPID"        "${BACK_BOUND:-UNKNOWN}"
  printf '  %-28s %s\n' "backend port owner"      "$BACK_OWNER"
  printf '  %-28s %s\n' "foreign python listeners" "${FOREIGN:-none}"
  printf '  %-28s %s\n' ".litellm_port declared"  "${DECL_LITELLM:-ABSENT}"
  printf '  %-28s %s\n' "declared == unit port"   "$DECL_BACK_MATCH"
  printf '  %-28s %s\n' "nginx master started"    "${NG_START_S:-UNKNOWN}"
  printf '  %-28s %s\n' "last apply (newest worker)" \
    "$(date -d "@${NG_RELOAD_E:-$NG_START_E}" '+%F %T' 2>/dev/null || echo UNKNOWN)"
  printf '  %-28s %s\n' "emerg since LAST APPLY" "${EMERG_SINCE:-UNKNOWN}"
  printf '  %-28s %s\n' "emerg in last 400 lines" "${EMERG_HIST:-UNKNOWN} (history, not a verdict)"
  printf '  %-28s %s\n' "port policy (.env)"      "$PINS"
  [ -n "$EMERG_LAST" ] && printf '  last emerg: %s\n' "$EMERG_LAST"
  [ -n "$UNKNOWN" ]    && printf '  UNKNOWN sources: %s\n' "$UNKNOWN"
  [ -n "$EDGE_NOTE" ]  && printf '  EDGE: %s\n' "$EDGE_NOTE"
  [ -n "$BACK_NOTE" ]  && printf '  BACKEND: %s\n' "$BACK_NOTE"
  case "$RC" in
    0) printf '%s\n' "  GREEN: edge and backend coordinates agree across disk, kernel, behaviour and state."
       printf '%s\n' "         Scope: coordinates only. Guard caps -> utils/dropin_apply.sh --verify-only"
       printf '%s\n' "         Ports are DYNAMIC by directive; the next start allocates fresh ones." ;;
    1) printf '%s\n' "  RED: see the EDGE/BACKEND note above -- it names the failing check."
       printf '%s\n' "        disk != bound  -> RESTART (a reload cannot re-key a zone):"
       printf '%s\n' "        sudo nginx -t && sudo systemctl restart nginx" ;;
    3) printf '%s\n' "  UNKNOWN: a source could not be read. Run sudo -v and re-run. UNKNOWN is not CLEAN." ;;
  esac
fi
exit "$RC"
