#!/usr/bin/env bash
# =============================================================================
# utils/openjarvis.sh -- OpenJarvis provider status. Installs nothing, starts
# nothing, prints no secret. Mirrors utils/browser.sh.
#
# OWNER DECISION: option (c). Point the inference-litellm extra at MyClaude's
# OWN edge and reuse the keys already in .env. No Ollama, no local model
# download, no Rust build, no second credential.
#
# MEASURED FROM UPSTREAM (PyPI JSON), not assumed:
#   requires_python = <3.14,>=3.10   extra = inference-litellm   Apache-2.0
# This host has 3.14 only, so a SEPARATE interpreter is a hard prerequisite.
# The proxy venv must NOT be reused: it carries the pinned litellm 1.100.0
# runtime, and two writers of one interpreter is the D-04/D-05 class.
#
# D-172: THREE VERDICT DEFECTS, each fixed here.
#   (1) PRECEDENCE. rc=3 (edge unknown) OVERWROTE rc=1 (prerequisite missing),
#       so a definite finding was reported as "cannot decide". verify.sh already
#       settles the convention: FAIL outranks UNKNOWN. Two flags now, precedence
#       PREREQ(1) > UNKNOWN(3) > READY(0), with a planted arm forcing BOTH.
#   (2) SCHEMA EXITED 0 while printing SCHEMA-PARTIAL. The success heredoc ended
#       in print(), so an INCOMPLETE result returned the documented ready code.
#       It now returns 3 until a full schema is actually dumped.
#   (3) A SUBSTRING FILTER IS NOT PEP 440. The header used to assert that the
#       newest release is a PRE-RELEASE while the probe that printed it used
#       `not any(c in v for c in ("dev","rc","a","b"))`. That cannot answer the
#       question. `releases` below classifies with packaging.version and reports
#       UNKNOWN when it cannot. Nothing here asserts a class it did not measure.
#
# D-183: the schema IS observed. _HOST_MAP["litellm"]=None and _make_engine
# passes ONLY default_model, so api_base and the key come from the ENV.
# utils/openjarvis_run.sh is the ONE writer of config.toml and the ONE
# place that supplies that env. `schema` still dumps the installed package.
#
# EXIT 0 ready | 1 prerequisite missing | 2 usage | 3 UNKNOWN or partial
# =============================================================================
set -uo pipefail
SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
say(){ printf '%s\n' "$*"; }
warn(){ printf '%s\n' "$*" >&2; }

repo(){ printf '%s' "${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "$SELF")/.." && pwd)}}"; }
oj_home(){ printf '%s' "${OPENJARVIS_HOME:-$(repo)/vendor/openjarvis}"; }

py_candidates(){
  local c h r; h="$(oj_home)"; r="$(repo)"
  for c in "$h/.venv/bin/python" "$r/vendor/python313/bin/python3" \
           "$HOME/.local/share/uv/python"/*/bin/python3; do
    [ -x "$c" ] && printf '%s\n' "$c"
  done
  for v in 3.13 3.12 3.11 3.10; do type -P "python$v" 2>/dev/null; done
}

py_ok(){
  local p="$1" v
  v="$(timeout 10 "$p" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1)" || return 1
  case "$v" in 3.10|3.11|3.12|3.13) printf '%s' "$v"; return 0 ;; *) return 1 ;; esac
}

edge_url(){
  local p; p="$(cat "$(repo)/.nginx_port" 2>/dev/null || true)"
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  printf 'http://127.0.0.1:%s/v1' "$p"
}

key_state(){
  grep -qE '^LITELLM_MASTER_KEY=.+' "$(repo)/.env" 2>/dev/null && echo configured || echo ABSENT
}

cmd_status(){
  local prereq=0 unknown=0 p v url found="" h; h="$(oj_home)"
  say "== openjarvis status (read-only; installs nothing, starts nothing) =="
  say "   repo         : $(repo)"
  say "   OJ home      : $h   (OPENJARVIS_HOME)"
  say "   requires     : Python >=3.10,<3.14 (measured from PyPI metadata)"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if v="$(py_ok "$p")"; then found="$p"; say "   interpreter  : $p  ($v)"; break; fi
  done < <(py_candidates)
  if [ -z "$found" ]; then
    say "   interpreter  : NONE in >=3.10,<3.14 -- HARD PREREQUISITE"
    say "      The proxy venv is 3.14 and must NOT be reused. Options:"
    say "        * an in-repo pinned standalone CPython tarball under vendor/"
    say "        * uv python install 3.13 (lands outside the repo)"
    say "        * a distro python3.13 package"
    prereq=1
  fi
  # D-180: assert the venv, not a filename. A venv built from the PROXY 3.14
  # interpreter would have passed the old script-existence test. The package
  # must IMPORT and report a version, on an interpreter inside <3.14,>=3.10.
  local vp vv iv
  vp="$h/.venv/bin/python"
  if [ -x "$vp" ]; then
    vv="$(env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$vp" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1)"
    iv="$(env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$vp" -c 'import importlib.metadata as m
try: print(m.version("openjarvis"))
except Exception: print("")' 2>/dev/null | tail -1)"
    case "$vv" in
      3.10|3.11|3.12|3.13)
        if [ -n "$iv" ]; then
          say "   openjarvis   : $iv on python $vv at $h/.venv"
        else
          say "   openjarvis   : venv python $vv but package NOT installed"; prereq=1
        fi ;;
      *) say "   openjarvis   : venv python ${vv:-UNKNOWN} is OUTSIDE <3.14,>=3.10"; prereq=1 ;;
    esac
    say "   jarvis script: $([ -x "$h/.venv/bin/jarvis" ] && echo PRESENT || echo ABSENT)"
  else
    say "   openjarvis   : ABSENT (no venv at $h/.venv)"
    say "      Remedy: bash utils/fetch_openjarvis.sh"
    prereq=1
  fi
  # D-181: arrival is not configuration. MEASURED: the package was installed and
  # config.toml was ABSENT, yet the token said READY. A config-less install cannot
  # reach the edge, so this is a DEFINITE missing prerequisite, not an unknown.
  if [ -f "$h/config.toml" ]; then
    say "   config       : PRESENT at $h/config.toml"
  else
    say "   config       : ABSENT at $h/config.toml -- installed is NOT configured"
    say "      The litellm engine wiring must be read from the installed package"
    say "      before any TOML is written. No keys are invented."
    prereq=1
  fi
  if url="$(edge_url)"; then
    say "   model base   : $url   <- MyClaude edge, OpenAI-compatible"
  else
    say "   model base   : UNKNOWN (.nginx_port not published)"; unknown=1
  fi
  say "   api key      : $(key_state)   (LITELLM_MASTER_KEY, value never shown)"
  say "   models       : claude-opus-5-5 / claude-sonnet-5-5 / claude-haiku-5-5"
  say "   upstream     : NVIDIA NIM via the existing .env keys -- no new credential"
  say "   wiring       : config=engine+model; base/key from ENV (measured)"
  say "   configure    : bash utils/openjarvis_run.sh configure"
  say "   prove        : bash utils/openjarvis_run.sh prove   (one live call)"
  # D-172: a DEFINITE finding outranks an UNKNOWN, as in verify.sh.
  if [ "$prereq" -eq 1 ]; then say "OPENJARVIS=PREREQ"; return 1; fi
  if [ "$unknown" -eq 1 ]; then say "OPENJARVIS=UNKNOWN"; return 3; fi
  say "OPENJARVIS=READY"; return 0
}

cmd_releases(){
  local py="$(repo)/venv/bin/python"
  [ -x "$py" ] || py="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
  "$py" - <<'PY'
import json, sys, urllib.request
try:
    from packaging.version import Version
except Exception:
    print("   UNKNOWN: packaging is not importable; PEP 440 class not derivable")
    print("OPENJARVIS=UNKNOWN"); sys.exit(3)
try:
    with urllib.request.urlopen("https://pypi.org/pypi/openjarvis/json", timeout=25) as r:
        d = json.load(r)
except Exception as e:
    print("   UNKNOWN: %s: %s" % (type(e).__name__, str(e)[:110]))
    print("OPENJARVIS=UNKNOWN"); sys.exit(3)
latest = d["info"]["version"]
finals = []
for v, files in d["releases"].items():
    if not files or any(x.get("yanked") for x in files):
        continue
    try:
        pv = Version(v)
    except Exception:
        continue
    if not pv.is_prerelease and not pv.is_devrelease:
        finals.append(pv)
finals.sort()
print("   requires_python : %s" % d["info"].get("requires_python"))
print("   latest          : %s  is_prerelease=%s" % (latest, Version(latest).is_prerelease))
print("   newest FINAL    : %s" % (finals[-1] if finals else "NONE"))
print("   extras          : %s" % [e for e in (d["info"].get("provides_extra") or []) if "litellm" in e])
print("   Pin the version EXPLICITLY; do not rely on a bare resolve.")
print("OPENJARVIS=RELEASES")
PY
}

cmd_schema(){
  local py; py="$(oj_home)/.venv/bin/python"
  if [ ! -x "$py" ]; then
    warn "openjarvis: no venv at $(oj_home)/.venv -- schema is NOT OBSERVED"
    say "OPENJARVIS=UNKNOWN"; return 3
  fi
  # D-172: a PARTIAL dump is not READY. This returns 3 until the package's own
  # config module is read in full; exiting 0 here was a false green.
  "$py" - <<'PY'
import importlib, sys
try:
    m = importlib.import_module("openjarvis")
except Exception as e:
    print("   UNKNOWN: cannot import openjarvis: %s: %s" % (type(e).__name__, str(e)[:120]))
    print("OPENJARVIS=UNKNOWN"); sys.exit(3)
print("   version : %s" % getattr(m, "__version__", "UNKNOWN"))
print("   path    : %s" % getattr(m, "__file__", "UNKNOWN"))
names = [n for n in dir(m) if "config" in n.lower() or "engine" in n.lower()]
print("   config/engine symbols: %s" % (names or "none at top level"))
print("   NEXT: read the package config module; do not invent TOML keys.")
print("OPENJARVIS=SCHEMA-PARTIAL")
sys.exit(3)
PY
}

cmd_selftest(){
  local f=0 T rc tok
  chk(){ if [ "$2" = "$3" ]; then printf '   OK   %-40s %s\n' "$1" "$2";
         else printf '   FAIL %-40s %s (want %s)\n' "$1" "$2" "$3"; f=$((f+1)); fi; }
  say "== openjarvis selftest (planted fixtures, child invocations) =="
  T="$(TMPDIR=/tmp mktemp -d)"
  mkdir -p "$T/emptyrepo" "$T/emptyoj" "$T/repo" "$T/oj/.venv/bin"
  printf '#!/bin/sh\necho 3.14\n' > "$T/p314"; chmod 755 "$T/p314"
  printf '#!/bin/sh\necho 3.13\n' > "$T/p313"; chmod 755 "$T/p313"
  printf '#!/bin/sh\nexit 1\n'    > "$T/pbad"; chmod 755 "$T/pbad"
  py_ok "$T/p314" >/dev/null 2>&1; chk "3.14 is REJECTED" "$?" "1"
  chk "3.13 is ACCEPTED" "$(py_ok "$T/p313" || echo NO)" "3.13"
  py_ok "$T/pbad" >/dev/null 2>&1; chk "non-executing candidate rejected" "$?" "1"
  chk "key state is a word, not a value" "$(key_state | grep -cE '^(configured|ABSENT)$')" "1"

  # D-172 PRECEDENCE: no interpreter AND no published port. The definite
  # finding must win; the old code returned UNKNOWN and hid it.
  rc=0; tok="$(MYCLAUDE_DIR="$T/emptyrepo" OPENJARVIS_HOME="$T/emptyoj" \
               bash "$SELF" status 2>&1 | sed -n 's/^OPENJARVIS=//p')" || rc=$?
  chk "prereq outranks unknown (token)" "$tok" "PREREQ"
  chk "prereq outranks unknown (rc)" "$rc" "1"

  # POSITIVE CONTROL: READY must be reachable, so PREREQ is not a fixed answer.
  printf '#!/bin/sh\necho 3.13\n' > "$T/oj/.venv/bin/python"; chmod 755 "$T/oj/.venv/bin/python"
  printf '#!/bin/sh\nexit 0\n'    > "$T/oj/.venv/bin/jarvis";  chmod 755 "$T/oj/.venv/bin/jarvis"
  printf '45000\n' > "$T/repo/.nginx_port"
  printf 'LITELLM_MASTER_KEY=fixture-not-a-real-key\n' > "$T/repo/.env"
  printf '# fixture config, not a real engine wiring\n' > "$T/oj/config.toml"
  rc=0; tok="$(MYCLAUDE_DIR="$T/repo" OPENJARVIS_HOME="$T/oj" \
               bash "$SELF" status 2>&1 | sed -n 's/^OPENJARVIS=//p')" || rc=$?
  chk "planted full state -> READY" "$tok" "READY"
  chk "planted full state -> rc 0" "$rc" "0"

  # D-181 NEGATIVE CONTROL: the SAME full state minus config must be PREREQ.
  rm -f -- "$T/oj/config.toml"
  rc=0; tok="$(MYCLAUDE_DIR="$T/repo" OPENJARVIS_HOME="$T/oj" \
               bash "$SELF" status 2>&1 | sed -n 's/^OPENJARVIS=//p')" || rc=$?
  chk "installed without config -> PREREQ" "$tok" "PREREQ"
  chk "installed without config -> rc 1" "$rc" "1"

  rc=0; MYCLAUDE_DIR="$T/emptyrepo" OPENJARVIS_HOME="$T/emptyoj" \
        bash "$SELF" schema >/dev/null 2>&1 || rc=$?
  chk "schema without venv -> 3" "$rc" "3"

  # D-173: the SUCCESS path must ALSO return 3, and until now nothing tested it.
  # The earlier probe used an awk anchor with a space before the brace, but this
  # file writes cmd_schema(){ with NO space, so it matched nothing and reported
  # 0 -- and the outer gate never asserted that number. Plant a real importable
  # fixture module and a venv python that puts it on PYTHONPATH, so the import
  # SUCCEEDS and the exit code under test is the code, not the fixture.
  local REALPY; REALPY="$(repo)/venv/bin/python"
  [ -x "$REALPY" ] || REALPY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
  mkdir -p "$T/ojok/.venv/bin" "$T/mod"
  printf '__version__ = "0.0.0-fixture"\n' > "$T/mod/openjarvis.py"
  { printf '#!/bin/sh\n'; printf 'PYTHONPATH="%s" exec "%s" "$@"\n' "$T/mod" "$REALPY"; } \
    > "$T/ojok/.venv/bin/python"
  chmod 755 "$T/ojok/.venv/bin/python"
  rc=0; tok="$(OPENJARVIS_HOME="$T/ojok" bash "$SELF" schema 2>&1 | sed -n 's/^OPENJARVIS=//p')" || rc=$?
  chk "schema import OK -> PARTIAL token" "$tok" "SCHEMA-PARTIAL"
  chk "schema import OK -> rc 3" "$rc" "3"
  rm -rf -- "$T"
  say "OPENJARVIS_SELFTEST=$([ "$f" = 0 ] && echo PASS || echo FAIL)"
  return "$([ "$f" = 0 ] && echo 0 || echo 1)"
}

case "${1:-status}" in
  status)   shift; cmd_status "$@" ;;
  releases) shift; cmd_releases "$@" ;;
  schema)   shift; cmd_schema "$@" ;;
  selftest) shift; cmd_selftest "$@" ;;
  -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
  *) warn "openjarvis: unknown command: $1"; exit 2 ;;
esac
