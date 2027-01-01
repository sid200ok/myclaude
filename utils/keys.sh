#!/usr/bin/env bash
# =============================================================================
# utils/keys.sh -- the ONE writer for NVIDIA key COUNT, COLLECTION and VALIDATION.
#
# WHY ONE WRITER
#   The count was a typed constant in four places: install.sh wrote six
#   placeholder slots, myclaude.sh looped 1..6, verify.sh asserted exactly 7
#   credentials, and the scenes emit 2 deployments per key x 6. Four writers of
#   one fact is the drift D-04/D-05 already paid for. This file owns the fact.
#
# USAGE
#   keys.sh [--repo DIR] count
#   keys.sh [--repo DIR] validate
#   keys.sh [--repo DIR] plan    [--keys N]
#   keys.sh [--repo DIR] collect [--keys N] [--key-file PATH]
#
# --repo EXISTS BECAUSE OF A MEASURED P0. install.sh --selftest points
# INSTALL_DIR at a TEMP dir that has no utils/, so `bash "$INSTALL_DIR/utils/
# keys.sh"` returned 127, generate_env_file exited 1, the absent-.env case never
# regenerated, and --selftest FAILED. The caller now resolves this script from
# ITS OWN repo and passes --repo, so the writer operates on the intended tree.
#
# SAFETY, each earned by a measurement in this repo
#   * ARGUMENTS ARE VALIDATED FIRST. The previous version ran has_real_keys
#     before parsing N, so `collect --keys 0` and `--keys 99` both returned 0 --
#     the range check and the capacity gate NEVER RAN. Measured. An explicit N
#     that differs from the live count is now REFUSED, not silently ignored.
#   * K6: a bare `read` under curl|bash consumes the SCRIPT, not the tty, and
#     hangs. Prompting is gated on [ -t 0 ]; automation uses --keys/--key-file
#     or MYCLAUDE_KEY_COUNT/MYCLAUDE_KEY_FILE.
#   * D-106: `shift 2` with one positional left returns 1 and DOES NOT SHIFT, so
#     the loop spins forever (measured rc=124 on ship --add). Every value-taking
#     option requires $# -ge 2 and rejects a value beginning with --.
#   * K3: an .env holding REAL keys is PRESERVED byte-for-byte.
#   * Secrets never enter argv, stdout or shell history: read -rs, printf
#     builtin only, .env created 0600 BEFORE any content, temp+rename, backup
#     OUTSIDE the repo. No value is echoed at any point.
#   * The master key comes from /dev/urandom + od (coreutils). openssl is NOT in
#     install.sh DEPS for any of the five families, and bare python3 on this host
#     prints an MPS-ADMIT banner on stdout (EE1), so neither is used.
#   * Empty arrays are expanded only under a ${#arr[@]} guard: "${arr[@]}" on an
#     empty array errors under set -u on bash < 4.4, which CentOS/RHEL ships.
#
# THE CAPACITY GATE, and why collect can REFUSE
#   global_max_parallel_requests is DERIVED from config_base.yaml (measured 84
#   == 6 x 14). NVIDIA's wall is 16 workers per key. At N=1 the cap allows 84
#   in-flight on one key -- 5.25x over. The scenes also emit deployments that
#   reference NVIDIA_API_KEY_2..6. So until the scenes AND the global cap are
#   N-aware, collect REFUSES N != 6 and prints the arithmetic. A gate that cannot
#   fail is not a gate.
#
# EXIT CODES  0 ok   1 refused/invalid   2 usage   3 UNKNOWN (.env absent)
# =============================================================================
set -uo pipefail

REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ "$#" -ge 2 ] || { printf 'keys: --repo needs a DIR\n' >&2; exit 2; }
      case "$2" in --*) printf 'keys: --repo needs a DIR, got %s\n' "$2" >&2; exit 2 ;; esac
      REPO="$2"; shift 2 ;;
    *) break ;;
  esac
done
ENVF="$REPO/.env"
WALL=16          # NVIDIA per-key worker wall (measured; ResourceExhausted above)
TMPF=""
cleanup() { [ -n "$TMPF" ] && [ -e "$TMPF" ] && rm -f -- "$TMPF" 2>/dev/null; return 0; }
trap cleanup EXIT

say()  { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die()  { printf '%s\n' "$*" >&2; exit 1; }

env_max() {
  [ -f "$ENVF" ] || return 3
  sed -n 's/^NVIDIA_API_KEY_\([0-9][0-9]*\)=.*/\1/p' "$ENVF" | sort -n | tail -1
}
env_count() { [ -f "$ENVF" ] || return 3; grep -cE '^NVIDIA_API_KEY_[0-9]+=' "$ENVF" || true; }

# Contiguity: slots 1,2,4 have count 3 and max 4, so a count-only check would
# call a broken .env sound. Require every slot 1..max to be present.
missing_slots() {
  local m="$1" i miss=""
  for i in $(seq 1 "${m:-0}"); do
    grep -qE "^NVIDIA_API_KEY_${i}=" "$ENVF" || miss="$miss $i"
  done
  printf '%s' "${miss# }"
}

has_real_keys() {
  [ -f "$ENVF" ] || return 1
  grep -E '^NVIDIA_API_KEY_[0-9]+=' "$ENVF" 2>/dev/null \
    | sed -E 's/^[^=]+=//; s/^"//; s/"$//; s/^'"'"'//; s/'"'"'$//' \
    | grep -vE 'placeholder|replace-with|your-key|changeme' \
    | grep -qE '^nvapi-[A-Za-z0-9_-]{20,}$'
}

global_cap() {
  # D-150: the ASSEMBLED config is the cap authority. build_config.sh derives
  # global_max_parallel_requests = N x 14 into config.yaml, while config_base.yaml
  # keeps its typed 84. Reading the base alone made `plan` report 84/1 = 84 and
  # "OVER CAPACITY by 68" at N=1 -- FALSE, because the assembled config said 14.
  # Two writers of one fact is the D-04/D-05 class; prefer the built truth and
  # fall back to the base only in a bare clone, where nothing is assembled yet.
  local f
  for f in "$REPO/config.yaml" "$REPO/config_base.yaml"; do
    [ -f "$f" ] || continue
    sed -n 's/^[[:space:]]*global_max_parallel_requests:[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
      "$f" 2>/dev/null | head -1
    return 0
  done
}
scenes_n_aware() {
  [ -f "$REPO/models/gen_scenes.py" ] || return 1
  grep -qE 'MYCLAUDE_KEY_COUNT|NKEYS' "$REPO/models/gen_scenes.py"
}
cap_n_aware() {
  [ -f "$REPO/build_config.sh" ] || return 1
  grep -qE 'MYCLAUDE_KEY_COUNT|global_max_parallel_requests.*NKEYS' "$REPO/build_config.sh"
}

cmd_count() {
  local m; m="$(env_max)" || { warn "keys: .env absent -- UNKNOWN"; exit 3; }
  [ -n "$m" ] || { warn "keys: no NVIDIA_API_KEY_n slots in .env"; exit 1; }
  local miss; miss="$(missing_slots "$m")"
  [ -z "$miss" ] || die "keys: non-contiguous slots, missing:$miss"
  printf '%s\n' "$m"
}

cmd_validate() {
  local m c miss
  m="$(env_max)" || { warn "keys: .env absent -- UNKNOWN"; exit 3; }
  c="$(env_count)"
  miss="$(missing_slots "$m")"
  say "   slots=$c max=$m contiguous=$([ -z "$miss" ] && echo YES || echo NO)"
  [ -z "$miss" ] || die "keys: missing slots:$miss"
  [ "$c" = "$m" ] || die "keys: $c slot lines but max index $m -- duplicate slots"
  local bad=0 i v
  for i in $(seq 1 "$m"); do
    v="$(sed -n "s/^NVIDIA_API_KEY_${i}=//p" "$ENVF" | head -1 | tr -d '"'"'"'' )"
    case "$v" in
      nvapi-*) [ "${#v}" -ge 26 ] || { warn "keys: slot $i too short"; bad=1; } ;;
      *) warn "keys: slot $i is not nvapi-shaped"; bad=1 ;;
    esac
  done
  [ "$bad" -eq 0 ] || exit 1
  say "   VALIDATE OK ($m keys)"
}

capacity_report() {
  local n="$1" g per
  g="$(global_cap)"; g="${g:-UNKNOWN}"
  say "   keys=$n  global_max_parallel_requests=$g  NVIDIA wall=$WALL/key"
  case "$g" in ''|*[!0-9]*) say "   per-key: UNKNOWN (cap not readable)"; return 0 ;; esac
  per=$(( g / n ))
  say "   per-key in-flight allowed = $g / $n = $per  (wall $WALL)"
  if [ "$per" -gt "$WALL" ]; then
    say "   OVER CAPACITY by $(( per - WALL )) -- ResourceExhausted territory"
  else
    say "   within the wall"
  fi
  say "   scenes N-aware: $(scenes_n_aware && echo YES || echo NO)   cap N-aware: $(cap_n_aware && echo YES || echo NO)"
}

cmd_plan() {
  # D-150: PROJECT the cap, and accept the documented flag. TWO measured
  # defects. (1) The header documents `plan --keys N` but the dispatcher passed
  # $1 straight through, so "--keys" hit the numeric guard and died. (2) The
  # assembled cap belongs to the CURRENT N, not the PROPOSED one: on a 6-key
  # box `plan 1` reported 84/1 = 84 and "OVER CAPACITY by 68", while the
  # assembler MEASURABLY writes 14 at N=1. Reading a cap built for another N is
  # the same wrong-population error in a new place.
  # The per-key CONTRACT is derived from the assembled pair (cap / assembled N)
  # and the projected cap is that contract times the proposed N. Nothing typed.
  local n=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --keys)
        [ "$#" -ge 2 ] || { warn "keys: --keys needs a NUMBER"; exit 2; }
        case "$2" in --*) warn "keys: --keys needs a NUMBER, got $2"; exit 2 ;; esac
        n="$2"; shift 2 ;;
      --*) warn "keys: plan: unknown flag: $1"; exit 2 ;;
      *) n="$1"; shift ;;
    esac
  done
  [ -n "$n" ] || n="$(env_max 2>/dev/null || true)"
  case "$n" in ''|*[!0-9]*) die "keys: plan needs a NUMBER (plan N or plan --keys N)" ;; esac
  [ "$n" -ge 1 ] || die "keys: plan needs N >= 1, got $n"
  say "== keys plan =="
  local g nc per proj
  g="$(global_cap)"; nc="$(env_max 2>/dev/null || true)"
  case "$g" in ''|*[!0-9]*) g="" ;; esac
  case "$nc" in ''|*[!0-9]*) nc="" ;; esac
  say "   proposed keys=$n   NVIDIA wall=$WALL/key"
  if [ -n "$g" ] && [ -n "$nc" ] && [ "$nc" -ge 1 ]; then
    per=$(( g / nc )); proj=$(( per * n ))
    say "   assembled: cap=$g at $nc key(s) -> per-key contract $per"
    say "   projected: cap=$proj at $n key(s) -> $per/key (wall $WALL)"
    if [ "$per" -gt "$WALL" ]; then
      say "   OVER CAPACITY by $(( per - WALL )) -- ResourceExhausted territory"
    else
      say "   within the wall"
    fi
  else
    # A bare clone has no assembled config, and a config.yaml without the cap
    # line yields EMPTY rather than falling through to the base. Both are
    # UNKNOWN, never a fabricated verdict.
    say "   assembled cap or key count UNKNOWN -- per-key contract not derivable"
  fi
  say "   scenes N-aware: $(scenes_n_aware && echo YES || echo NO)   cap N-aware: $(cap_n_aware && echo YES || echo NO)"
  if [ "$n" -ne 6 ] && { ! scenes_n_aware || ! cap_n_aware; }; then
    say "   VERDICT: N=$n would be REFUSED today (scenes/cap still 6-key constants)"
  else
    say "   VERDICT: N=$n is admissible"
  fi
}

cmd_collect() {
  local N="" KEYFILE=""
  # ARGUMENTS FIRST. The previous order let --keys 0 and --keys 99 return 0.
  while [ $# -gt 0 ]; do
    case "$1" in
      --keys)
        [ "$#" -ge 2 ] || { warn "keys: --keys needs a NUMBER"; exit 2; }
        case "$2" in --*) warn "keys: --keys needs a NUMBER, got $2"; exit 2 ;; esac
        N="$2"; shift 2 ;;
      --key-file)
        [ "$#" -ge 2 ] || { warn "keys: --key-file needs a PATH"; exit 2; }
        case "$2" in --*) warn "keys: --key-file needs a PATH, got $2"; exit 2 ;; esac
        KEYFILE="$2"; shift 2 ;;
      *) warn "keys: unknown arg: $1"; exit 2 ;;
    esac
  done
  [ -n "$N" ] || N="${MYCLAUDE_KEY_COUNT:-}"
  [ -n "$KEYFILE" ] || KEYFILE="${MYCLAUDE_KEY_FILE:-}"
  if [ -n "$N" ]; then
    case "$N" in ''|*[!0-9]*) die "keys: count must be a number, got: $N" ;; esac
    [ "$N" -ge 1 ] && [ "$N" -le 16 ] || die "keys: count must be 1..16, got $N"
  fi

  # K3: never overwrite live credentials -- and never silently ignore a
  # requested count that differs from what is already there.
  if has_real_keys; then
    local cur; cur="$(env_max)"
    if [ -n "$N" ] && [ "$N" != "$cur" ]; then
      warn "keys: REFUSE --keys $N: .env already holds $cur REAL key(s)."
      warn "  Live credentials are never rewritten by this tool. Rotate them at"
      warn "  https://build.nvidia.com/ and edit .env yourself, then re-run."
      exit 1
    fi
    say "   .env already holds REAL keys -- PRESERVED, nothing collected."
    cmd_validate; exit 0
  fi

  if [ -z "$N" ]; then
    if [ -t 0 ]; then
      printf 'How many NVIDIA API keys do you have? [1-16, default 6]: '
      IFS= read -r N || N=""
      N="${N:-6}"
    else
      N=6
      say "   non-interactive stdin: defaulting to 6 (use --keys N or MYCLAUDE_KEY_COUNT)"
    fi
    case "$N" in ''|*[!0-9]*) die "keys: count must be a number, got: $N" ;; esac
    [ "$N" -ge 1 ] && [ "$N" -le 16 ] || die "keys: count must be 1..16, got $N"
  fi

  # THE CAPACITY GATE.
  if [ "$N" -ne 6 ] && { ! scenes_n_aware || ! cap_n_aware; }; then
    warn "keys: REFUSE N=$N -- the scenes and global_max_parallel_requests are"
    warn "  still 6-key constants:"
    capacity_report "$N" >&2
    warn "  Remedy: land the N-aware scene + global-cap scaling, then re-run."
    exit 1
  fi

  local -a KEYS=()
  if [ -n "$KEYFILE" ]; then
    [ -f "$KEYFILE" ] || die "keys: --key-file not found: $KEYFILE"
    local line
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%$'\r'}"; [ -n "$line" ] || continue
      KEYS+=("$line")
    done < "$KEYFILE"
    [ "${#KEYS[@]}" -eq "$N" ] || die "keys: --key-file has ${#KEYS[@]} lines, want $N"
    local i v
    for i in $(seq 1 "$N"); do
      v="${KEYS[$((i-1))]}"
      case "$v" in nvapi-*) [ "${#v}" -ge 26 ] || die "keys: key-file line $i too short" ;;
                   *) die "keys: key-file line $i is not nvapi-shaped" ;; esac
    done
  else
    [ -t 0 ] || die "keys: no tty and no --key-file; cannot collect silently"
    local i k tries
    for i in $(seq 1 "$N"); do
      tries=0
      while :; do
        printf '  NVIDIA API key %s/%s (input hidden): ' "$i" "$N"
        IFS= read -rs k || k=""
        printf '\n'
        case "$k" in nvapi-*) [ "${#k}" -ge 26 ] && break ;; esac
        tries=$((tries+1))
        [ "$tries" -lt 3 ] || die "keys: slot $i failed shape check 3 times"
        warn "  expected nvapi-... (>=26 chars). Try again."
      done
      KEYS+=("$k")
    done
  fi

  local S="${MYCLAUDE_STATE_DIR:-$HOME/.local/state/myclaude}"
  if [ -f "$ENVF" ]; then
    mkdir -p "$S"; chmod 700 "$S" 2>/dev/null || true
    cp -a "$ENVF" "$S/env.bak.$(date +%s)"
    chmod 600 "$S"/env.bak.* 2>/dev/null || true
  fi
  # Preserve HTTPS_PORT if the previous .env carried it.
  local hp=""
  [ -f "$ENVF" ] && hp="$(sed -n 's/^HTTPS_PORT=//p' "$ENVF" | head -1 | tr -d '"'"'"'' )"
  # Master key from coreutils only: openssl is not a declared dependency and
  # bare python3 can print a banner on stdout (EE1).
  local mk; mk="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  case "$mk" in *[!0-9a-f]*) die "keys: master key generation failed" ;; esac
  [ "${#mk}" -eq 64 ] || die "keys: master key generation failed (len ${#mk})"

  TMPF="$(mktemp "$REPO/.env.XXXXXX")" || die "keys: mktemp failed"
  chmod 600 "$TMPF"
  {
    printf '# MyClaude environment. Keys are secret; this file is 0600.\n'
      # HR-21 (D-221 supersedes D-01)
      printf '# Ports are STABLE (D-221): edge 18080 / backend 18081 by default.
'
      printf '# Optional overrides: MYCLAUDE_EDGE_PORT / MYCLAUDE_BACKEND_PORT.
'
      printf '# Never put MYCLAUDE_MAX_INFLIGHT/ACQUIRE_TIMEOUT/MAX_HOLD here: D-08.
'
    local i
    for i in $(seq 1 "$N"); do
      printf 'NVIDIA_API_KEY_%s="%s"\n' "$i" "${KEYS[$((i-1))]}"
    done
    printf '\nLITELLM_MASTER_KEY="sk-local-%s"\n' "$mk"
    printf 'LITELLM_USE_CHAT_COMPLETIONS_URL_FOR_ANTHROPIC_MESSAGES="true"\n'
    printf 'IDLE_TIMEOUT="0"\n'
    printf 'HTTPS_PORT=%s\n' "$hp"
  } > "$TMPF"
  mv -f "$TMPF" "$ENVF"; TMPF=""
  chmod 600 "$ENVF"
  unset KEYS
  say "   collected $N key(s) into .env (0600). Values were never echoed."
  cmd_validate
}

case "${1:-help}" in
  count)    shift; cmd_count "$@" ;;
  validate) shift; cmd_validate "$@" ;;
  plan)     shift; cmd_plan "$@" ;;
  collect)  shift; cmd_collect "$@" ;;
  help|-h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
  *) warn "keys: unknown command: $1"; exit 2 ;;
esac
