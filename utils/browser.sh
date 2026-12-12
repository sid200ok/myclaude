#!/usr/bin/env bash
# =============================================================================
# utils/browser.sh -- the ONE browser DECISION. Mirrors utils/python.sh.
#
# WHY A RESOLVER AND NOT AN INSTALLER
#   MyClaude is a proxy: Claude Code -> nginx -> LiteLLM -> NVIDIA NIM. Nothing
#   on that path needs a browser. A browser serves Claude Code (MCP) or the test
#   harness, so it is a PROVIDER resolved here, never started by `myclaude start`.
#   This file installs nothing, starts nothing, and prints no secret.
#
# PREFERENCE: obscura first, chromium fallback. Both speak CDP, so the fallback
# is a real substitute, not a circular dependency.
#
# D-158: EVERY setting is read at CALL TIME, and the selftest drives the REAL
#   entry point as a CHILD. MEASURED DEFECT in v1: OBSCURA_HOME was derived ONCE
#   at script start while the selftest set MYCLAUDE_OBSCURA_DIR in a subshell and
#   called the function directly, so the fixture was never consulted. Three
#   checks failed for that one reason, and the FIRST passed VACUOUSLY because
#   vendor/obscura happened to be absent. A child invocation cannot inherit that
#   trap, and one check asserts the resolved path IS the fixture path.
#
# D-159: THE ENTRY POINT MUST NOT FLATTEN THE EXIT CONTRACT. resolve() returns 2
#   for a bad preference, but `p="$(resolve …)" || { …; exit 1; }` catches ANY
#   non-zero, so usage-error 2 became runtime-failure 1 and the documented
#   `2 usage` was unreachable. MEASURED by this file's own selftest, then in a
#   sandbox: the old wrapper exits 1, a wrapper that captures $? exits 2. Every
#   entry point now propagates the child's code. The fallback selftest also
#   plants its OWN chromium fixture instead of relying on the host having one.
#
# MEASURED UPSTREAM FACTS (h4ckf0r0day/obscura):
#   * Rust, Apache-2.0. `git clone` gives SOURCE; a runnable engine needs
#     cargo build (~5 min, V8 from source). Arrival is a PREBUILT archive pinned
#     by tag AND sha256, verified against the published digest.
#   * The archive ships TWO executables, obscura AND obscura-worker, which must
#     stay co-located for `scrape`. The DIRECTORY is the unit; a lone binary is
#     PARTIAL (exit 3), never clean.
#   * Private/internal IPs are BLOCKED by default. MyClaude's edge is loopback
#     since e174d7f, so a loopback target REQUIRES --allow-private-network.
#   * Pre-1.0, experimental: no extensions, no persistent profiles, no headed
#     mode; iframe/a11y/screenshot fidelity gaps. CDP != Chrome parity.
#
# D-159: --port IS HONOURED, MEASURED on this host with a REAL port and the
#   engine's OWN ws:// announcement parsed, then /json/version fetched:
#     obscura  asked 47383 -> announced 47383  cdp YES  Chrome/145.0.0.0
#     chromium asked 46867 -> announced 46867  cdp YES  Chrome/157.0.8103.38
#   The earlier mismatch (asked 47405, announced 46809) was NOT the engine: that
#   probe passed --port 0 / --remote-debugging-port=0, which asks the engine to
#   CHOOSE a port, then probed a different one. A probe that cannot succeed is
#   not a finding. Parsing the announcement remains good practice -- it is how
#   the claim was verified -- but it is no longer an unresolved doubt.
#
# IN-REPO POLICY (owner directive): MYCLAUDE_BROWSER_IN_REPO_ONLY=1 restricts
#   BOTH engines to this repo. MEASURED: the distro chromium here resolves to
#   /usr/bin/snap, so it CANNOT be relocated under vendor/. Honouring the
#   directive for chromium needs a portable tarball pinned by sha256.
#
# EXIT 0 resolved | 1 nothing usable | 2 usage | 3 PARTIAL/UNKNOWN
# =============================================================================
set -uo pipefail

SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
say(){ printf '%s\n' "$*"; }
warn(){ printf '%s\n' "$*" >&2; }

# CALL-TIME accessors. Nothing is captured at script start.
repo(){ printf '%s' "${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "$SELF")/.." && pwd)}}"; }
ob_home(){ printf '%s' "${MYCLAUDE_OBSCURA_DIR:-$(repo)/vendor/obscura}"; }
prefer(){ printf '%s' "${MYCLAUDE_BROWSER:-obscura}"; }
bport(){ printf '%s' "${MYCLAUDE_BROWSER_PORT:-9222}"; }
in_repo_only(){ case "${MYCLAUDE_BROWSER_IN_REPO_ONLY:-0}" in 1|true|yes|on) return 0 ;; *) return 1 ;; esac; }

chromium_candidates(){
  local c r; r="$(repo)"
  for c in "$r/vendor/chromium/chrome" "$r/vendor/chromium/chromium" \
           "$r/vendor/chromium/chrome-linux/chrome"; do
    [ -x "$c" ] && printf '%s\n' "$c"
  done
  in_repo_only && return 0
  for c in chromium chromium-browser google-chrome-stable google-chrome chrome headless_shell; do
    type -P "$c" 2>/dev/null
  done
  for c in "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome; do
    [ -x "$c" ] && printf '%s\n' "$c"
  done
}

obscura_path(){ local d; d="$(ob_home)"; [ -x "$d/obscura" ] || return 1; printf '%s\n' "$d/obscura"; }
obscura_complete(){ local d; d="$(ob_home)"; [ -x "$d/obscura" ] && [ -x "$d/obscura-worker" ]; }
version_of(){ local o; o="$(timeout 10 "$1" --version 2>/dev/null | head -1)" || o=""; printf '%s' "${o:-UNKNOWN}"; }

resolve(){
  local want="$1" ob ch
  ob="$(obscura_path || true)"
  ch="$(chromium_candidates | head -1)"
  case "$want" in
    obscura)  [ -n "$ob" ] && { printf '%s' "$ob"; return 0; }
              [ -n "$ch" ] && { printf '%s' "$ch"; return 0; } ;;
    chromium) [ -n "$ch" ] && { printf '%s' "$ch"; return 0; }
              [ -n "$ob" ] && { printf '%s' "$ob"; return 0; } ;;
    *) warn "browser: MYCLAUDE_BROWSER must be obscura|chromium, got $want"; return 2 ;;
  esac
  return 1
}

engine_of(){
  local p rc=0
  p="$(resolve "$(prefer)")" || rc=$?
  [ "$rc" -eq 2 ] && return 2
  [ -n "$p" ] || { printf 'none'; return 1; }
  case "$p" in */obscura) printf 'obscura' ;; *) printf 'chromium' ;; esac
}

# D-159: propagate the child's exit code. `|| { …; exit 1; }` flattened 2 into 1.
cmd_resolve(){
  local p rc=0
  p="$(resolve "$(prefer)")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 2 ] || warn "browser: no usable engine under the active policy"
    exit "$rc"
  fi
  say "$p"
}
cmd_engine(){
  local e rc=0
  e="$(engine_of)" || rc=$?
  [ "$rc" -eq 2 ] && exit 2
  say "${e:-none}"
  [ "$rc" -eq 0 ] || exit 1
}
cmd_cdp_command(){
  local p e rc=0
  p="$(resolve "$(prefer)")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 2 ] || warn "browser: no usable engine under the active policy"
    exit "$rc"
  fi
  e="$(engine_of)"
  if [ "$e" = obscura ]; then
    printf '%s serve --port %s --allow-private-network\n' "$p" "$(bport)"
  else
    printf '%s --headless=new --no-first-run --no-default-browser-check --remote-debugging-port=%s --user-data-dir=%s\n' \
      "$p" "$(bport)" "${MYCLAUDE_BROWSER_PROFILE:-$(repo)/.browser-profile}"
  fi
}

cmd_doctor(){
  local rc=0 ob ch e
  case "$(prefer)" in obscura|chromium) ;; *) warn "browser: bad MYCLAUDE_BROWSER=$(prefer)"; return 2 ;; esac
  say "== browser doctor (read-only; installs nothing, starts nothing) =="
  say "   repo         : $(repo)"
  say "   preference   : $(prefer)   (MYCLAUDE_BROWSER)"
  say "   in-repo only : $(in_repo_only && echo YES || echo NO)   (MYCLAUDE_BROWSER_IN_REPO_ONLY)"
  say "   obscura home : $(ob_home)"
  if ob="$(obscura_path || true)" && [ -n "$ob" ]; then
    say "   obscura      : PRESENT  version=$(version_of "$ob")"
    if obscura_complete; then
      say "   obscura-worker: PRESENT (scrape usable)"
    else
      say "   obscura-worker: ABSENT -- PARTIAL; 'scrape' will fail."
      say "      Remedy: re-extract the FULL archive into $(ob_home)"
      rc=3
    fi
  else
    say "   obscura      : ABSENT at $(ob_home). A git clone is SOURCE, not an engine."
  fi
  ch="$(chromium_candidates | head -1)"
  if [ -n "$ch" ]; then
    say "   chromium     : PRESENT  $ch  version=$(version_of "$ch")"
    case "$(readlink -f "$ch" 2>/dev/null)" in */snap) say "      NOTE: snap-confined; it CANNOT be relocated into the repo." ;; esac
  else
    say "   chromium     : ABSENT under the active policy"
  fi
  if e="$(engine_of 2>/dev/null)" && [ "$e" != none ]; then
    say "   resolved     : $e -> $(resolve "$(prefer)")"
    say "   cdp command  : $(cmd_cdp_command)"
    say "      --port MEASURED honoured by both engines (asked == announced,"
    say "      /json/version 200). Parse the ws:// announcement to confirm."
  else
    say "   resolved     : NONE -- neither engine is usable under this policy"; rc=1
  fi
  say "   NOTE: Obscura is pre-1.0 and experimental; CDP is not Chrome parity."
  say "BROWSER_DOCTOR=$([ "$rc" = 0 ] && echo PASS || { [ "$rc" = 3 ] && echo UNKNOWN || echo FAIL; })"
  return "$rc"
}

# Every check drives the REAL entry point as a CHILD with env overrides, and
# every fixture is PLANTED -- including the chromium fallback, so the result
# does not depend on what the host happens to have installed.
cmd_selftest(){
  local f=0 T r
  chk(){ if [ "$2" = "$3" ]; then printf '   OK   %-38s %s\n' "$1" "$2";
         else printf '   FAIL %-38s %s (want %s)\n' "$1" "$2" "$3"; f=$((f+1)); fi; }
  say "== browser selftest (child invocations, planted fixtures only) =="
  T="$(TMPDIR=/tmp mktemp -d)"
  mkdir -p "$T/one" "$T/empty" "$T/emptyrepo" "$T/emptyhome" \
           "$T/fbrepo/vendor/chromium" "$T/fbhome"
  printf '#!/bin/sh\necho obscura 0.0.0\n' > "$T/one/obscura"; chmod 755 "$T/one/obscura"
  printf '#!/bin/sh\necho Chromium 0.0.0\n' > "$T/fbrepo/vendor/chromium/chrome"
  chmod 755 "$T/fbrepo/vendor/chromium/chrome"

  r=0; env MYCLAUDE_OBSCURA_DIR="$T/one" bash "$SELF" doctor >/dev/null 2>&1 || r=$?
  chk "lone obscura -> PARTIAL(3)" "$r" "3"

  printf '#!/bin/sh\nexit 0\n' > "$T/one/obscura-worker"; chmod 755 "$T/one/obscura-worker"
  r=0; env MYCLAUDE_OBSCURA_DIR="$T/one" bash "$SELF" doctor >/dev/null 2>&1 || r=$?
  chk "both binaries -> PASS(0)" "$r" "0"

  # ANTI-VACUITY: the resolved path must BE the fixture, not the repo.
  r="$(env MYCLAUDE_OBSCURA_DIR="$T/one" MYCLAUDE_BROWSER=obscura bash "$SELF" resolve 2>/dev/null || true)"
  chk "resolve honours the fixture path" "$r" "$T/one/obscura"

  r="$(env MYCLAUDE_OBSCURA_DIR="$T/one" MYCLAUDE_BROWSER=obscura bash "$SELF" cdp-command 2>/dev/null || true)"
  case "$r" in "$T/one/obscura serve"*"--allow-private-network") chk "loopback gets SSRF exemption" YES YES ;;
               *) chk "loopback gets SSRF exemption" "$r" "fixture serve ... --allow-private-network" ;; esac

  r=0; env MYCLAUDE_OBSCURA_DIR="$T/empty" MYCLAUDE_DIR="$T/emptyrepo" HOME="$T/emptyhome" \
        MYCLAUDE_BROWSER_IN_REPO_ONLY=1 MYCLAUDE_BROWSER=obscura bash "$SELF" resolve >/dev/null 2>&1 || r=$?
  chk "in-repo-only + both absent -> 1" "$r" "1"

  # PLANTED fallback: no dependence on the host having a chromium.
  r="$(env MYCLAUDE_OBSCURA_DIR="$T/empty" MYCLAUDE_DIR="$T/fbrepo" HOME="$T/fbhome" \
        MYCLAUDE_BROWSER_IN_REPO_ONLY=1 MYCLAUDE_BROWSER=obscura bash "$SELF" resolve 2>/dev/null || true)"
  chk "obscura absent -> planted chromium" "$r" "$T/fbrepo/vendor/chromium/chrome"
  r="$(env MYCLAUDE_OBSCURA_DIR="$T/empty" MYCLAUDE_DIR="$T/fbrepo" HOME="$T/fbhome" \
        MYCLAUDE_BROWSER_IN_REPO_ONLY=1 MYCLAUDE_BROWSER=obscura bash "$SELF" engine 2>/dev/null || echo none)"
  chk "fallback engine is chromium" "$r" "chromium"

  # D-159: the exit CONTRACT, on all three entry points.
  for c in resolve engine cdp-command; do
    r=0; env MYCLAUDE_BROWSER=bogus bash "$SELF" "$c" >/dev/null 2>&1 || r=$?
    chk "$c: bad preference -> 2" "$r" "2"
  done
  rm -rf -- "$T"
  say "BROWSER_SELFTEST=$([ "$f" = 0 ] && echo PASS || echo FAIL)"
  return "$([ "$f" = 0 ] && echo 0 || echo 1)"
}

case "${1:-doctor}" in
  resolve)     shift; cmd_resolve "$@" ;;
  engine)      shift; cmd_engine "$@" ;;
  cdp-command) shift; cmd_cdp_command "$@" ;;
  doctor)      shift; cmd_doctor "$@" ;;
  selftest)    shift; cmd_selftest "$@" ;;
  -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
  *) warn "browser: unknown command: $1"; exit 2 ;;
esac
