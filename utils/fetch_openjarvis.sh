#!/usr/bin/env bash
# =============================================================================
# utils/fetch_openjarvis.sh -- ONE writer for OpenJarvis ARRIVAL into its OWN
# in-repo venv. Lock-first, digest-verified, idempotent, READY earned.
#
# D-181 WHAT WAS WRONG. v1 recorded wheel_sha256 in the lock and NEVER read it:
#   grep for wheel_sha256 / require-hashes / sha256sum / pip download all
#   returned 0. The header claimed the digest "comes from the lock" while pip
#   installed whatever the index served. That is the recorded-not-enforced
#   defect D-178 fixed for the interpreter, repeated in its sibling. Also:
#   the post-install lock update omitted wheel/wheel_sha256, so a --latest
#   upgrade would leave version=N+1 beside version=N's wheel and digest, and
#   requires_python was TYPED instead of derived.
#
# WHAT IS ENFORCED NOW, AND WHAT IS NOT (stated, not implied):
#   * The TOP-LEVEL wheel is downloaded, its sha256 COMPARED to the lock, and
#     the verified local file is what gets installed. Filename must equal the
#     pinned wheel, which must match the pinned version.
#   * TRANSITIVES are version-constrained by the recorded freeze (79 pins).
#     They are NOT hash-verified. Full --require-hashes would need a digest for
#     every transitive; that is a separate, larger change.
#   * The SKIP path earns READY by IMPORT + version match, not by bytes: an
#     installed tree no longer carries its wheel. Arrival checks bytes; SKIP
#     checks that it still works HERE.
#
# D-185: --check is a REHEARSAL, not a no-op. MEASURED on a fresh temp tree: it
#   CREATES $OJ_HOME/.venv when absent (and venv creation itself installs pip via
#   ensurepip) and DOWNLOADS the pinned wheel into a temp dir that the trap
#   removes. It installs NO project packages. The behaviour is deliberate -- the
#   rehearsal's value IS the digest comparison and the extras resolution, and
#   both need an interpreter. Only the CLAIM was wrong: 'nothing installed' read
#   as 'nothing written'. Same class as D-182's hash scope: state the limit.
#
# D-180 WHY A SEPARATE VENV. The proxy venv is Python 3.14.4 and carries the
#   pinned litellm[proxy]==1.100.0. OpenJarvis requires <3.14,>=3.10, and pip's
#   own list showed 3.14 could only accept 1.0.2 -- a bare resolve would have
#   DOWNGRADED into the proxy runtime. Base and venv python must not realpath
#   into ./venv; VIRTUAL_ENV/PYTHONPATH are unset and PYTHONNOUSERSITE=1.
#
# OWNER DECISION: inference-litellm extra, pointed at MyClaude's own edge,
#   reusing the keys already in .env. No Ollama, no model download, no Rust.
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
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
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

T="$(TMPDIR=/tmp mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
jget(){ RUN "$BASE" -c 'import json,sys
d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2],"")
print(v if isinstance(v,str) else "")' "$1" "$2" 2>/dev/null; }

say "== fetch_openjarvis =="
say "   repo=$REPO base=$BASE ($BV)"
say "   venv=$VENV"
if [ "$LATEST" -eq 1 ]; then
  RUN "$BASE" - "$T/pypi.json" <<'PY' || { err "fetch_openjarvis: cannot read PyPI"; say "FETCH_OPENJARVIS=UNKNOWN"; exit 3; }
import json, sys, urllib.request
with urllib.request.urlopen("https://pypi.org/pypi/openjarvis/json", timeout=30) as r:
    top = json.load(r)
v = top["info"]["version"]
with urllib.request.urlopen("https://pypi.org/pypi/openjarvis/%s/json" % v, timeout=30) as r:
    d = json.load(r)
w = [u for u in d["urls"] if u["packagetype"] == "bdist_wheel"]
if len(w) != 1: raise SystemExit("expected 1 wheel, found %d" % len(w))
i = d["info"]
if "inference-litellm" not in (i.get("provides_extra") or []):
    raise SystemExit("extra inference-litellm not published")
json.dump({"version": v, "extra": "inference-litellm",
           "requires_python": i.get("requires_python") or "",
           "wheel": w[0]["filename"], "wheel_sha256": w[0]["digests"]["sha256"]},
          open(sys.argv[1], "w"))
PY
  VER="$(jget "$T/pypi.json" version)"; EXTRA="$(jget "$T/pypi.json" extra)"
  RP="$(jget "$T/pypi.json" requires_python)"
  WHEEL="$(jget "$T/pypi.json" wheel)"; WSHA="$(jget "$T/pypi.json" wheel_sha256)"
  say "   source=latest version=$VER extra=$EXTRA"
else
  [ -f "$LOCK" ] || {
    err "fetch_openjarvis: REFUSE no tracked lock at $LOCK"
    err "   Remedy: bash utils/fetch_openjarvis.sh --latest  (then COMMIT the lock)"
    say "FETCH_OPENJARVIS=REFUSED"; exit 1; }
  VER="$(jget "$LOCK" version)"; EXTRA="$(jget "$LOCK" extra)"
  RP="$(jget "$LOCK" requires_python)"
  WHEEL="$(jget "$LOCK" wheel)"; WSHA="$(jget "$LOCK" wheel_sha256)"
  say "   source=LOCK version=$VER extra=$EXTRA"
fi
for kv in "version=$VER" "extra=$EXTRA" "requires_python=$RP" "wheel=$WHEEL" "wheel_sha256=$WSHA"; do
  [ -n "${kv#*=}" ] || { err "fetch_openjarvis: REFUSE pin missing ${kv%%=*}"; say "FETCH_OPENJARVIS=REFUSED"; exit 1; }
done
# D-181: the pair must agree, or an upgrade left a lying lock behind.
if [ "$WHEEL" != "openjarvis-${VER}-py3-none-any.whl" ]; then
  err "fetch_openjarvis: REFUSE wheel/version mismatch"
  err "   version=$VER wheel=$WHEEL"
  err "   Remedy: bash utils/fetch_openjarvis.sh --latest  (then COMMIT the lock)"
  say "FETCH_OPENJARVIS=REFUSED"; exit 1
fi
say "   wheel=$WHEEL"
say "   pin sha256=$WSHA"

if [ -x "$VENV/bin/python" ]; then
  VV="$(RUN "$VENV/bin/python" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1)"
  IV="$(RUN "$VENV/bin/python" -c 'import importlib.metadata as m
try: print(m.version("openjarvis"))
except Exception: print("")' 2>/dev/null | tail -1)"
  case "$VV" in 3.10|3.11|3.12|3.13) VOK=1 ;; *) VOK=0 ;; esac
  if [ "$VOK" = 1 ] && [ "$IV" = "$VER" ]; then
    say "   already installed: openjarvis $IV on python $VV -- SKIP"
    say "   config.toml: $([ -f "$OJ_HOME/config.toml" ] && echo PRESENT || echo ABSENT)"
    say "FETCH_OPENJARVIS=READY"; exit 0
  fi
  say "   existing venv does not satisfy the pin (python=${VV:-?} openjarvis=${IV:-none})"
fi

if [ ! -x "$VENV/bin/python" ]; then
  say "   creating venv from the pinned interpreter"
  RUN "$BASE" -m venv "$VENV" || { err "fetch_openjarvis: venv creation failed"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
fi
case "$(readlink -f "$VENV/bin/python")" in
  "$REPO/venv/"*) err "fetch_openjarvis: REFUSE venv python resolves into the PROXY venv"
                  say "FETCH_OPENJARVIS=REFUSED"; exit 1 ;;
esac

CON=""
if [ -f "$LOCK" ] && [ "$LATEST" -eq 0 ]; then
  if RUN "$BASE" -c 'import json,sys
d=json.load(open(sys.argv[1]));r=d.get("resolved") or []
open(sys.argv[2],"w").write("\n".join(r)+("\n" if r else ""))
sys.exit(0 if r else 1)' "$LOCK" "$T/constraints.txt" 2>/dev/null; then
    CON="$T/constraints.txt"; say "   constraints: $(grep -c . "$CON") recorded pins (versions, not hashes)"
  fi
fi

# D-181: DOWNLOAD then COMPARE. The verified local file is what gets installed.
say "   downloading the pinned wheel for digest verification"
RUN timeout 600 "$VENV/bin/python" -m pip download --disable-pip-version-check --no-input \
    --no-deps -d "$T/wheel" "openjarvis==$VER" >"$T/dl.log" 2>&1 || {
  err "fetch_openjarvis: wheel download failed"; tail -12 "$T/dl.log" | sed 's/^/      /' >&2
  say "FETCH_OPENJARVIS=FAILED"; exit 1; }
WP="$T/wheel/$WHEEL"
[ -f "$WP" ] || {
  err "fetch_openjarvis: REFUSE downloaded filename differs from the pin"
  ls -1 "$T/wheel" | sed 's/^/      /' >&2
  say "FETCH_OPENJARVIS=REFUSED"; exit 1; }
GOT="$(sha256sum "$WP" | awk '{print $1}')"
say "   got sha256=$GOT"
[ "$GOT" = "$WSHA" ] || {
  err "fetch_openjarvis: REFUSE digest mismatch pin=$WSHA got=$GOT"
  say "FETCH_OPENJARVIS=FAILED"; exit 1; }
say "   digest MATCHES the pin"

SPEC="openjarvis[$EXTRA]==$VER"
if [ "$CHECK" -eq 1 ]; then
  say "   --check: rehearsal. Creates the venv if absent, downloads the wheel to a"
  say "            temp dir, resolves the extras. Installs NO project packages."
  DR=0; DO="$(RUN timeout 900 "$VENV/bin/python" -m pip install --disable-pip-version-check \
      --no-input --dry-run ${CON:+-c "$CON"} "$SPEC" 2>&1)" || DR=$?
  printf '%s\n' "$DO" | grep -Ei 'Would install|ERROR|conflict' | tail -6 | sed 's/^/      /'
  say "   dry-run rc=$DR"
  [ "$DR" -eq 0 ] || { say "FETCH_OPENJARVIS=FAILED"; exit 1; }
  say "FETCH_OPENJARVIS=WOULD-INSTALL"; exit 0
fi

say "   installing the verified wheel, then the extra (bounded 1800s each)"
IR=0
RUN timeout 1800 "$VENV/bin/python" -m pip install --disable-pip-version-check \
    --no-input ${CON:+-c "$CON"} "$WP" >"$T/pip1.log" 2>&1 || IR=$?
if [ "$IR" -ne 0 ]; then
  err "fetch_openjarvis: wheel install failed rc=$IR"; tail -20 "$T/pip1.log" | sed 's/^/      /' >&2
  say "FETCH_OPENJARVIS=FAILED"; exit 1
fi
RUN timeout 1800 "$VENV/bin/python" -m pip install --disable-pip-version-check \
    --no-input ${CON:+-c "$CON"} "$SPEC" >"$T/pip2.log" 2>&1 || IR=$?
if [ "$IR" -ne 0 ]; then
  err "fetch_openjarvis: extra install failed rc=$IR"; tail -20 "$T/pip2.log" | sed 's/^/      /' >&2
  say "FETCH_OPENJARVIS=FAILED"; exit 1
fi
grep -hE '^Successfully installed' "$T/pip1.log" "$T/pip2.log" | tail -1 | cut -c1-200 | sed 's/^/   /'
VV="$(RUN "$VENV/bin/python" -c 'import sys;print("%d.%d.%d"%sys.version_info[:3])' 2>/dev/null | tail -1)"
IV="$(RUN "$VENV/bin/python" -c 'import importlib.metadata as m;print(m.version("openjarvis"))' 2>/dev/null | tail -1)"
[ "$IV" = "$VER" ] || { err "fetch_openjarvis: REFUSE installed=$IV pin=$VER"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
RUN "$VENV/bin/python" -c 'import openjarvis' 2>/dev/null || {
  err "fetch_openjarvis: REFUSE installed package does not import"; say "FETCH_OPENJARVIS=FAILED"; exit 1; }
RUN "$VENV/bin/python" -m pip freeze > "$T/freeze.txt" 2>/dev/null || : > "$T/freeze.txt"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN "$BASE" - "$LOCK" "$VER" "$EXTRA" "$T/freeze.txt" "$STAMP" "$RP" "$WHEEL" "$WSHA" <<'PY'
import json, os, sys
lock, ver, extra, freeze, stamp, rp, wheel, wsha = sys.argv[1:9]
d = {}
if os.path.isfile(lock):
    try: d = json.load(open(lock))
    except Exception: d = {}
d.update({"package":"openjarvis","version":ver,"extra":extra,
          "requires_python":rp,"wheel":wheel,"wheel_sha256":wsha,
          "venv":"vendor/openjarvis/.venv","base":"vendor/python313",
          "verified_utc":stamp,
          "hash_scope":"top-level wheel digest verified; transitives version-constrained only"})
res=[l.strip() for l in open(freeze) if l.strip() and not l.startswith("#")]
if res: d["resolved"]=res
d.setdefault("policy","lock-first; --latest proposes an upgrade and rewrites this file")
with open(lock,"w",encoding="utf-8") as fh:
    json.dump(d,fh,indent=2,sort_keys=True); fh.write("\n")
os.chmod(lock,0o644)
print("   WROTE openjarvis.lock.json (%d resolved pins) -- COMMIT IT" % len(res))
PY
say "   openjarvis $IV on python $VV"
say "   config.toml: $([ -f "$OJ_HOME/config.toml" ] && echo PRESENT || echo ABSENT)"
say "   tracked under vendor/openjarvis: $(git -C "$REPO" ls-files vendor/openjarvis | grep -c . || true) (want 0)"
say "FETCH_OPENJARVIS=READY"
