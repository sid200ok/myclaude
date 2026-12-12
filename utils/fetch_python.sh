#!/usr/bin/env bash
# =============================================================================
# utils/fetch_python.sh -- ONE writer for a PORTABLE CPython arrival.
# LOCK-FIRST: tag, asset and sha256 come from the TRACKED python.lock.json.
#
# D-178 WHY LOCK-FIRST. v2 resolved releases/latest on EVERY run and recorded
#   the pin AFTER the fact into vendor/python313/PIN.json -- which vendor/
#   ignores. MEASURED: upstream moved 20261208 -> 20261210 inside one session,
#   the tree silently re-downloaded 63 MB and pip changed 26.3 -> 26.3.1, and a
#   fresh clone had NO pin at all. The repo's other arrivals (github-mcp.lock,
#   extras.lock, vendor.lock) are TRACKED: two contracts, two durabilities.
#   Now the pin is TRACKED and enforced by default. --latest is the explicit
#   upgrade path; it rewrites python.lock.json, which must then be COMMITTED.
#
# MEASURED UPSTREAM (astral-sh/python-build-standalone):
#   * install_only tarballs publish a sha256 DIGEST on every asset.
#   * bin/python3 IS A SYMLINK to python3.13 (D-174): find -type f cannot see it.
#   * baseline x86_64-unknown-linux-gnu is PORTABLE; v2/v3/v4 need newer CPU
#     instructions and crash on older machines.
#   * glibc floor 2.17; pip pre-installed; libedit not readline, _gdbm disabled.
#   * 3.10 is EOL and no longer published (measured: 0 matching assets).
#
# D-176 READY IS EARNED ON BOTH PATHS: the SKIP path requires a usable pip, not
#   just a matching tag. A pin records WHICH bytes landed, not that they work.
#
# THE PROXY venv IS 3.14 AND MUST NOT BE REUSED. OpenJarvis needs <3.14 and that
#   venv carries the pinned litellm 1.100.0 runtime. Activating it does not
#   satisfy this prerequisite; vendor/python313 does.
#
# IN-REPO ONLY: vendor/python313, gitignored. No apt, no uv, no rustup, nothing
#   in /usr/local/bin. With a lock present, gh is NOT required.
#
# EXIT 0 ready | 1 refused/failed | 2 usage | 3 UNKNOWN
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
UPSTREAM="astral-sh/python-build-standalone"
LOCK="$REPO/python.lock.json"
SERIES="${MYCLAUDE_PY_SERIES:-3.13}"
D="$REPO/vendor/python313"
CHECK=0; LATEST=0
say(){ printf '%s\n' "$*"; }
err(){ printf '%s\n' "$*" >&2; }
for a in "$@"; do
  case "$a" in
    --check)  CHECK=1 ;;
    --latest) LATEST=1 ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) err "fetch_python: unknown arg: $a"; exit 2 ;;
  esac
done

# D-176: bounded by the RESOLVER. utils/openjarvis.sh reads vendor/python313 only.
case "$SERIES" in 3.13) ;; *)
  err "fetch_python: REFUSE series $SERIES"
  err "   OpenJarvis needs >=3.10,<3.14, but utils/openjarvis.sh resolves"
  err "   vendor/python313 only, and upstream no longer publishes 3.10."
  err "   Widen that resolver in the SAME change before widening this."; exit 2 ;; esac

if ! git -C "$REPO" check-ignore -q vendor/ 2>/dev/null; then
  err "fetch_python: REFUSE vendor/ is not gitignored"
  err "   A large interpreter must never be stageable. Add vendor/ to .gitignore."
  exit 1
fi
case "$(uname -m)" in
  x86_64)  TRIPLE="x86_64-unknown-linux-gnu" ;;
  aarch64) TRIPLE="aarch64-unknown-linux-gnu" ;;
  *) err "fetch_python: no upstream Linux target for $(uname -m)"; exit 1 ;;
esac
SUFFIX="-${TRIPLE}-install_only.tar.gz"
jget(){ sed -n 's/.*"'"$2"'": *"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -1; }

say "== fetch_python =="
say "   repo=$REPO target=$TRIPLE series=$SERIES"
if [ "$LATEST" -eq 1 ]; then
  GH="$(type -P gh 2>/dev/null || true)"
  [ -n "$GH" ] || { err "fetch_python: --latest needs gh to DERIVE the pin"; say "FETCH_PYTHON=UNKNOWN"; exit 3; }
  TAG="$("$GH" api "repos/$UPSTREAM/releases/latest" -q .tag_name 2>/dev/null || true)"
  [ -n "$TAG" ] || { err "fetch_python: cannot read the latest tag"; say "FETCH_PYTHON=UNKNOWN"; exit 3; }
  ROWS="$("$GH" api "repos/$UPSTREAM/releases/latest" \
    -q ".assets[] | select((.name|startswith(\"cpython-${SERIES}.\")) and (.name|endswith(\"${SUFFIX}\")) and ((.name|contains(\"freethreaded\"))|not)) | \"\(.name) \(.digest // \"\")\"" 2>/dev/null || true)"
  N="$(printf '%s\n' "$ROWS" | grep -c . || true)"
  say "   source=latest tag=$TAG matching assets=$N"
  if [ "$N" != 1 ]; then
    err "fetch_python: REFUSE expected exactly 1 asset, found $N"
    printf '%s\n' "$ROWS" | sed 's/^/      /'
    say "FETCH_PYTHON=REFUSED"; exit 1
  fi
  ASSET="$(printf '%s' "$ROWS" | awk '{print $1}')"
  DIG="$(printf '%s' "$ROWS" | awk '{print $2}')"; DIG="${DIG#sha256:}"
else
  if [ ! -f "$LOCK" ]; then
    err "fetch_python: REFUSE no tracked lock at $LOCK"
    err "   An unpinned fetch is what silently changed the interpreter before."
    err "   Remedy: bash utils/fetch_python.sh --latest   (then COMMIT python.lock.json)"
    say "FETCH_PYTHON=REFUSED"; exit 1
  fi
  TAG="$(jget "$LOCK" tag)"; ASSET="$(jget "$LOCK" asset)"
  DIG="$(jget "$LOCK" sha256)"; LS="$(jget "$LOCK" series)"
  say "   source=LOCK tag=$TAG series=$LS"
  if [ -z "$TAG" ] || [ -z "$ASSET" ] || [ -z "$DIG" ]; then
    err "fetch_python: REFUSE lock is missing tag/asset/sha256"; say "FETCH_PYTHON=REFUSED"; exit 1
  fi
  if [ "$LS" != "$SERIES" ]; then
    err "fetch_python: REFUSE lock series=$LS but this resolver serves $SERIES"
    say "FETCH_PYTHON=REFUSED"; exit 1
  fi
  case "$ASSET" in
    *"$SUFFIX") : ;;
    *) err "fetch_python: REFUSE lock asset is for another target: $ASSET"
       err "   this host needs *$SUFFIX"
       err "   Remedy: bash utils/fetch_python.sh --latest on THIS arch, then commit."
       say "FETCH_PYTHON=REFUSED"; exit 1 ;;
  esac
fi
say "   asset=$ASSET"
say "   pin sha256=${DIG:-none}"

if [ -x "$D/bin/python3" ] && [ -f "$D/PIN.json" ]; then
  PT="$(jget "$D/PIN.json" tag)"
  PV="$(timeout 20 "$D/bin/python3" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1 || true)"
  if [ "$PT" = "$TAG" ] && [ "$PV" = "$SERIES" ]; then
    # D-176: earn READY here too. MEASURED: a planted interpreter whose -m pip
    # exits 1 previously reported rc 0 / READY on this path.
    SP="$(timeout 60 "$D/bin/python3" -m pip --version 2>&1 | head -1 || true)"
    case "$SP" in
      pip*) say "   already at $TAG, python $PV executes, $SP -- SKIP"
            say "FETCH_PYTHON=READY"; exit 0 ;;
      *) err "fetch_python: REFUSE pinned tree has an unusable pip: ${SP:-no output}"
         err "   Remedy: rm -rf $D then re-run to re-fetch the pinned archive."
         say "FETCH_PYTHON=FAILED"; exit 1 ;;
    esac
  fi
fi
if [ "$CHECK" -eq 1 ]; then
  say "   --check: would fetch $TAG into $D (nothing written)"
  say "FETCH_PYTHON=WOULD-FETCH"; exit 0
fi

T="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
URL="https://github.com/$UPSTREAM/releases/download/$TAG/$ASSET"
say "   downloading $URL"
curl -fL --max-time 900 -o "$T/$ASSET" "$URL" || { err "fetch_python: download failed"; say "FETCH_PYTHON=FAILED"; exit 1; }
SHA="$(sha256sum "$T/$ASSET" | awk '{print $1}')"
say "   sha256=$SHA"
if [ -n "$DIG" ]; then
  [ "$SHA" = "$DIG" ] || { err "fetch_python: REFUSE digest mismatch pin=$DIG local=$SHA"; say "FETCH_PYTHON=FAILED"; exit 1; }
  say "   digest MATCHES the pin"
else
  err "fetch_python: REFUSE no digest to verify against"; say "FETCH_PYTHON=FAILED"; exit 1
fi
timeout 300 tar xzf "$T/$ASSET" -C "$T" || { err "fetch_python: extract failed"; say "FETCH_PYTHON=FAILED"; exit 1; }

# D-174: accept FILES AND SYMLINKS; derive the top-level directory.
CAND="$(find "$T" \( -type f -o -type l \) -path '*/bin/python3' 2>/dev/null || true)"
CN="$(printf '%s\n' "$CAND" | grep -c . || true)"
say "   bin/python3 candidates=$CN"
if [ "$CN" != 1 ]; then
  err "fetch_python: REFUSE expected exactly 1 bin/python3, found $CN"
  find "$T" \( -type f -o -type l \) -path '*/bin/python3*' 2>/dev/null \
    | sed "s|$T|<extract>|" | sed 's/^/      /' >&2
  say "FETCH_PYTHON=REFUSED"; exit 1
fi
PB="$(printf '%s' "$CAND")"
say "   symlink=$( [ -L "$PB" ] && echo YES || echo NO )  target=$(basename "$(readlink -f "$PB")")"
ROOT="$(dirname "$(dirname "$PB")")"
mkdir -p "$D"; cp -a "$ROOT/." "$D/"
[ -x "$D/bin/python3" ] || { err "fetch_python: REFUSE copied interpreter is not executable"; say "FETCH_PYTHON=FAILED"; exit 1; }
VER="$(timeout 20 "$D/bin/python3" -c 'import sys;print("%d.%d.%d"%sys.version_info[:3])' 2>/dev/null | tail -1 || true)"
case "$VER" in
  "$SERIES".*) : ;;
  *) err "fetch_python: REFUSE extracted interpreter does not execute here: ${VER:-no output}"
     say "FETCH_PYTHON=FAILED"; exit 1 ;;
esac
PIP="$(timeout 60 "$D/bin/python3" -m pip --version 2>&1 | head -1 || true)"
case "$PIP" in pip*) : ;; *) err "fetch_python: REFUSE pip unusable: ${PIP:-no output}"; say "FETCH_PYTHON=FAILED"; exit 1 ;; esac
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
{ printf '{\n  "repo": "%s",\n  "tag": "%s",\n  "asset": "%s",\n  "sha256": "%s",\n  "series": "%s",\n  "version": "%s",\n  "dir": "vendor/python313",\n  "verified_utc": "%s"\n}\n' \
    "$UPSTREAM" "$TAG" "$ASSET" "$SHA" "$SERIES" "$VER" "$STAMP"; } > "$D/PIN.json"
if [ "$LATEST" -eq 1 ]; then
  { printf '{\n  "asset": "%s",\n  "dir": "vendor/python313",\n  "policy": "lock-first; --latest proposes an upgrade and rewrites this file",\n  "repo": "%s",\n  "series": "%s",\n  "sha256": "%s",\n  "tag": "%s",\n  "verified_utc": "%s",\n  "version": "%s"\n}\n' \
      "$ASSET" "$UPSTREAM" "$SERIES" "$SHA" "$TAG" "$STAMP" "$VER"; } > "$LOCK"
  chmod 644 "$LOCK"
  say "   WROTE tracked python.lock.json -- COMMIT IT to make this reproducible"
fi
say "   interpreter: $D/bin/python3  ($VER)"
say "   pip: $PIP"
say "   tracked under vendor/python313: $(git -C "$REPO" ls-files vendor/python313 | grep -c . || true) (want 0)"
say "FETCH_PYTHON=READY"
