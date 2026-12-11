#!/usr/bin/env bash
# =============================================================================
# utils/fetch_openjarvis.sh -- ONE writer for OpenJarvis ARRIVAL into its OWN
# in-repo venv. Mirrors utils/fetch_python.sh: lock-first, verified, idempotent,
# READY earned on BOTH paths. Installs nothing outside the repo.
#
# D-180 WHY A SEPARATE VENV. MEASURED: `pip install openjarvis==1.0.4` run from
#   the activated proxy venv failed with "No matching distribution" -- that venv
#   is Python 3.14.4 and OpenJarvis declares Requires-Python <3.14,>=3.10. pip's
#   own list showed the newest version 3.14 CAN accept is 1.0.2, so a bare
#   resolve would have silently DOWNGRADED into the proxy runtime, which carries
#   the pinned litellm[proxy]==1.100.0. Two writers of one interpreter is the
#   D-04/D-05 class. This tool therefore:
#     * builds $OJ_HOME/.venv from vendor/python313 (never from ./venv),
#     * REFUSES if the resolved base interpreter lives under ./venv,
#     * unsets VIRTUAL_ENV/PYTHONPATH and sets PYTHONNOUSERSITE=1 (D-113/D-141:
#       activation does not select an interpreter; PATH and user-site do).
#
# OWNER DECISION: the inference-litellm extra, pointed at MyClaude's OWN edge,
#   reusing the keys already in .env. No Ollama, no model download, no Rust.
#
# LOCK-FIRST: version, extra and the WHEEL SHA256 come from the TRACKED
#   openjarvis.lock.json. After a successful install the resolved freeze is
#   recorded there too, so transitive deps are reproducible; later installs use
#   it as a constraints file. --latest is the explicit upgrade path.
#
# EXIT 0 ready | 1 refused/failed | 2 usage | 3 UNKNOWN
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
OJ_HOME="${OPENJARVIS_HOME:-$REPO/vendor/openjarvis}"
VENV="$OJ_HOME/.venv"
BASE="$REPO/vendor/python313/bin/python3"
LOCK="$REPO/openjarvis.lock.json"
CHECK=0; LATEST=0
say(){ printf '%s\n' "$*"; }
err(){ printf '%s\n' "$*" >&2; }
for a in "$@"; do
  case "$a" in
    --check)  CHECK=1 ;;
    --latest) LATEST=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) err "fetch_openjarvis: unknown arg: $a"; exit 2 ;;
  esac
done
RUN(){ env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$@"; }

git -C "$REPO" check-ignore -q vendor/ 2>/dev/null || {
  err "fetch_openjarvis: REFUSE vendor/ is not gitignored"; exit 1; }
[ -x "$BASE" ] || {
  err "fetch_openjarvis: REFUSE base interpreter absent: $BASE"
  err "   Remedy: bash utils/fetch_python.sh"; say "FETCH_OPENJARVIS=REFUSED"; exit 1; }
case "$(readlink -f "$BASE")" in
  "$REPO/venv/"*) err "fetch_openjarvis: REFUSE base resolves into the PROXY venv"
                  say "FETCH_OPENJARVIS=REFUSED"; exit 1 ;;
esac
BV="$(RUN "$BASE" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1)"
case "$BV" in 3.10|3.11|3.12|3.13) ;; *)
  err "fetch_openjarvis: REFUSE base python $BV is outside <3.14,>=3.10"
  say "FETCH_OPENJARVIS=REFUSED"; exit 1 ;; esac

jget(){ RUN "$BASE" -c 'import json,sys
d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2],"")
print(v if isinstance(v,str) else "")' "$LOCK" "$1" 2>/dev/null; }

say "== fetch_openjarvis =="
say "   repo=$REPO base=$BASE ($BV)"
say "   venv=$VENV"
if [ "$LATEST" -eq 1 ]; then
  VER="$(RUN "$REPO/venv/bin/python" - <<'PY'
import json,urllib.request
with urllib.request.urlopen("https://pypi.org/pypi/openjarvis/json",timeout=30) as r: d=json.load(r)
print(d["info"]["version"])
PY
)" || VER=""
  [ -n "$VER" ] || { err "fetch_openjarvis: cannot read PyPI"; say "FETCH_OPENJARVIS=UNKNOWN"; exit 3; }
  EXTRA="inference-litellm"
  say "   source=latest version=$VER extra=$EXTRA"
else
  [ -f "$LOCK" ] || {
    err "fetch_openjarvis: REFUSE no tracked lock at $LOCK"
    err "   Remedy: bash utils/fetch_openjarvis.sh --latest  (then COMMIT the lock)"
    say "FETCH_OPENJARVIS=REFUSED"; exit 1; }
  VER="$(jget version)"; EXTRA="$(jget extra)"
  say "   source=LOCK version=$VER extra=$EXTRA"
  [ -n "$VER" ] && [ -n "$EXTRA" ] || {
    err "fetch_openjarvis: REFUSE lock missing version/extra"; say "FETCH_OPENJARVIS=REFUSED"; exit 1; }
fi

# EARN READY on the idempotent path: import AND version, not a directory test.
if [ -x "$VENV/bin/python" ]; then
  VV="$(RUN "$VENV/bin/python" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1)"
  IV="$(RUN "$VENV/bin/python" -c 'import importlib.metadata as m
try: print(m.version("openjarvis"))
except Exception: print("")' 2>/dev/null | tail -1)"
  case "$VV" in 3.10|3.11|3.12|3.13) VOK=1 ;; *) VOK=0 ;; esac
  if [ "$VOK" = 1 ] && [ "$IV" = "$VER" ]; then
    say "   already installed: openjarvis $IV on python $VV -- SKIP"
    say "   jarvis script: $([ -x "$VENV/bin/jarvis" ] && echo PRESENT || echo ABSENT)"
    say "FETCH_OPENJARVIS=READY"; exit 0
  fi
  say "   existing venv does not satisfy the pin (python=${VV:-?} openjarvis=${IV:-none})"
fi

T="$(TMPDIR=/tmp mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
if [ ! -x "$VENV/bin/python" ]; then
  say "   creating venv from the pinned interpreter"
  RUN "$BASE" -m venv "$VENV" || { err "fetch_openjarvis: venv creation failed"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
fi
[ -x "$VENV/bin/python" ] || { err "fetch_openjarvis: REFUSE venv python absent"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
case "$(readlink -f "$VENV/bin/python")" in
  "$REPO/venv/"*) err "fetch_openjarvis: REFUSE venv python resolves into the PROXY venv"
                  say "FETCH_OPENJARVIS=REFUSED"; exit 1 ;;
esac

# Constraints from the recorded freeze, when present: reproducible transitives.
CON=""
if [ -f "$LOCK" ] && [ "$LATEST" -eq 0 ]; then
  if RUN "$BASE" -c 'import json,sys
d=json.load(open(sys.argv[1]));r=d.get("resolved") or []
open(sys.argv[2],"w").write("\n".join(r)+("\n" if r else ""))
sys.exit(0 if r else 1)' "$LOCK" "$T/constraints.txt" 2>/dev/null; then
    CON="$T/constraints.txt"; say "   constraints: $(grep -c . "$CON") recorded pins"
  fi
fi
SPEC="openjarvis[$EXTRA]==$VER"
if [ "$CHECK" -eq 1 ]; then
  say "   --check: dry-run resolution (nothing installed)"
  DR=0; DO="$(RUN timeout 900 "$VENV/bin/python" -m pip install --disable-pip-version-check \
      --no-input --dry-run ${CON:+-c "$CON"} "$SPEC" 2>&1)" || DR=$?
  printf '%s\n' "$DO" | grep -Ei 'Would install|ERROR|conflict|Requirement already' | tail -12 | sed 's/^/      /'
  say "   dry-run rc=$DR"
  [ "$DR" -eq 0 ] || { say "FETCH_OPENJARVIS=FAILED"; exit 1; }
  say "FETCH_OPENJARVIS=WOULD-INSTALL"; exit 0
fi

say "   installing $SPEC (bounded 1800s)"
LOG="$T/pip.log"
IR=0
RUN timeout 1800 "$VENV/bin/python" -m pip install --disable-pip-version-check \
    --no-input ${CON:+-c "$CON"} "$SPEC" >"$LOG" 2>&1 || IR=$?
if [ "$IR" -ne 0 ]; then
  err "fetch_openjarvis: pip failed rc=$IR -- its own last lines:"
  tail -20 "$LOG" | sed 's/^/      /' >&2
  say "FETCH_OPENJARVIS=FAILED"; exit 1
fi
grep -E '^Successfully installed' "$LOG" | tail -1 | sed 's/^/   /'
VV="$(RUN "$VENV/bin/python" -c 'import sys;print("%d.%d.%d"%sys.version_info[:3])' 2>/dev/null | tail -1)"
IV="$(RUN "$VENV/bin/python" -c 'import importlib.metadata as m;print(m.version("openjarvis"))' 2>/dev/null | tail -1)"
[ "$IV" = "$VER" ] || { err "fetch_openjarvis: REFUSE installed=$IV pin=$VER"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
RUN "$VENV/bin/python" -c 'import openjarvis' 2>/dev/null || {
  err "fetch_openjarvis: REFUSE installed package does not import"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
RUN "$VENV/bin/python" -m pip freeze > "$T/freeze.txt" 2>/dev/null || : > "$T/freeze.txt"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN "$BASE" - "$LOCK" "$VER" "$EXTRA" "$T/freeze.txt" "$STAMP" "$VENV" <<'PY'
import json, os, sys
lock, ver, extra, freeze, stamp, venv = sys.argv[1:7]
d = {}
if os.path.isfile(lock):
    try: d = json.load(open(lock))
    except Exception: d = {}
d.update({"package":"openjarvis","version":ver,"extra":extra,
          "requires_python":"<3.14,>=3.10","venv":"vendor/openjarvis/.venv",
          "base":"vendor/python313","verified_utc":stamp})
res=[l.strip() for l in open(freeze) if l.strip() and not l.startswith("#")]
if res: d["resolved"]=res
d.setdefault("policy","lock-first; --latest proposes an upgrade and rewrites this file")
with open(lock,"w",encoding="utf-8") as fh:
    json.dump(d,fh,indent=2,sort_keys=True); fh.write("\n")
os.chmod(lock,0o644)
print("   WROTE openjarvis.lock.json (%d resolved pins) -- COMMIT IT" % len(res))
PY
say "   openjarvis $IV on python $VV"
say "   jarvis script: $([ -x "$VENV/bin/jarvis" ] && echo PRESENT || echo ABSENT)"
say "   tracked under vendor/openjarvis: $(git -C "$REPO" ls-files vendor/openjarvis | grep -c . || true) (want 0)"
say "FETCH_OPENJARVIS=READY"
