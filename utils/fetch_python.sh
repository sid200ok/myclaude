#!/usr/bin/env bash
# =============================================================================
# utils/fetch_python.sh -- ONE writer for a PORTABLE CPython arrival.
# Mirrors utils/fetch_browser.sh: derive, verify, extract in-repo, be idempotent.
#
# WHY THIS EXISTS
#   OpenJarvis publishes Requires-Python <3.14,>=3.10. The reference host runs
#   3.14 only, and the proxy venv MUST NOT be reused: it carries the pinned
#   litellm 1.100.0 runtime. Two writers of one interpreter is the D-04/D-05
#   class. So a SEPARATE, in-repo interpreter is a hard prerequisite.
#
# MEASURED UPSTREAM (astral-sh/python-build-standalone):
#   * Releases publish install_only tarballs and a sha256 DIGEST on every asset.
#   * install_only carries the fastest build config and omits it from the name.
#   * Baseline x86_64-unknown-linux-gnu is the PORTABLE target; the v2/v3/v4
#     variants require newer CPU instructions and crash on older machines.
#   * Linux glibc floor is 2.17; pip is pre-installed; built against libedit
#     (not readline) and with _gdbm disabled, to avoid a GPL dependency.
#   * Free-threaded archives carry 'freethreaded' in the name and are excluded.
#
# D-174: bin/python3 IS A SYMLINK. MEASURED: the digest matched and tar exited 0,
#   then `find -type f -path '*/bin/python3'` returned NOTHING and the fetcher
#   refused a correct archive -- -type f EXCLUDES symlinks, and these archives
#   ship bin/python3 -> python3.13. Discovery now accepts files AND symlinks,
#   requires exactly one candidate, and PRINTS the candidates on refusal so the
#   diagnosis is never discarded. cp -a preserves the link; -x follows it.
#
# IN-REPO ONLY (owner directive): vendor/python313, gitignored. No apt, no uv,
# no rustup, nothing in /usr/local/bin, nothing outside the repo.
#
# THE TAG, ASSET AND DIGEST ARE DERIVED AT RUN TIME via gh. Nothing is typed.
#
# EXIT 0 ready | 1 refused/failed | 2 usage | 3 UNKNOWN
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
UPSTREAM="astral-sh/python-build-standalone"
SERIES="${MYCLAUDE_PY_SERIES:-3.13}"
D="$REPO/vendor/python313"
CHECK=0
say(){ printf '%s\n' "$*"; }
err(){ printf '%s\n' "$*" >&2; }
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) err "fetch_python: unknown arg: $a"; exit 2 ;;
  esac
done

# D-176: the accepted series is bounded by the RESOLVER, not by the package
# metadata alone. utils/openjarvis.sh resolves vendor/python313/bin/python3 and
# nothing else, and this script's target directory is that same path -- so a
# 3.12 fetch would land in a directory named for 3.13 and still be found under
# a lie. Upstream also stopped publishing 3.10 (EOL). Widening this requires
# widening the resolver in the SAME change: one contract, not two writers.
case "$SERIES" in 3.13) ;; *)
  err "fetch_python: REFUSE series $SERIES"
  err "   OpenJarvis needs >=3.10,<3.14, but utils/openjarvis.sh resolves"
  err "   vendor/python313 only, and upstream no longer publishes 3.10."
  err "   Update that resolver in the same change before widening this."; exit 2 ;; esac

if ! git -C "$REPO" check-ignore -q vendor/ 2>/dev/null; then
  err "fetch_python: REFUSE vendor/ is not gitignored"
  err "   A large interpreter must never be stageable. Add vendor/ to .gitignore."
  exit 1
fi
GH="$(type -P gh 2>/dev/null || true)"
[ -n "$GH" ] || { err "fetch_python: gh absent -- cannot DERIVE tag and digest"; say "FETCH_PYTHON=UNKNOWN"; exit 3; }
TAG="$("$GH" api "repos/$UPSTREAM/releases/latest" -q .tag_name 2>/dev/null || true)"
[ -n "$TAG" ] || { err "fetch_python: cannot read the latest tag"; say "FETCH_PYTHON=UNKNOWN"; exit 3; }

case "$(uname -m)" in
  x86_64)  TRIPLE="x86_64-unknown-linux-gnu" ;;
  aarch64) TRIPLE="aarch64-unknown-linux-gnu" ;;
  *) err "fetch_python: no upstream Linux target for $(uname -m)"; exit 1 ;;
esac
SUFFIX="-${TRIPLE}-install_only.tar.gz"

ROWS="$("$GH" api "repos/$UPSTREAM/releases/latest" \
  -q ".assets[] | select((.name|startswith(\"cpython-${SERIES}.\")) and (.name|endswith(\"${SUFFIX}\")) and ((.name|contains(\"freethreaded\"))|not)) | \"\(.name) \(.digest // \"\")\"" 2>/dev/null || true)"
N="$(printf '%s\n' "$ROWS" | grep -c . || true)"
say "== fetch_python =="
say "   repo=$REPO"
say "   upstream=$UPSTREAM tag=$TAG series=$SERIES target=$TRIPLE"
say "   matching assets=$N"
if [ "$N" != 1 ]; then
  err "fetch_python: REFUSE expected exactly 1 asset, found $N"
  printf '%s\n' "$ROWS" | sed 's/^/      /'
  say "FETCH_PYTHON=REFUSED"; exit 1
fi
ASSET="$(printf '%s' "$ROWS" | awk '{print $1}')"
DIG="$(printf '%s' "$ROWS" | awk '{print $2}')"; DIG="${DIG#sha256:}"
say "   asset=$ASSET"
say "   upstream digest=${DIG:-none published}"

if [ -x "$D/bin/python3" ] && [ -f "$D/PIN.json" ]; then
  PT="$(sed -n 's/.*"tag": *"\([^"]*\)".*/\1/p' "$D/PIN.json" | head -1)"
  PV="$(timeout 20 "$D/bin/python3" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1 || true)"
  if [ "$PT" = "$TAG" ] && [ "$PV" = "$SERIES" ]; then
    # D-176: earn READY on the SKIP path too. utils/fetch_browser.sh learned
    # this in D-160: a pin records WHICH bytes landed, not that they still work
    # HERE. The fresh-extract path already requires a usable pip; this path
    # checked only tag and version, so a tree with a broken pip reported READY.
    # MEASURED with a planted interpreter whose -m pip exits 1: rc 0, READY.
    SP="$(timeout 60 "$D/bin/python3" -m pip --version 2>&1 | head -1 || true)"
    case "$SP" in
      pip*)
        say "   already at $TAG, python $PV executes, $SP -- SKIP"
        say "FETCH_PYTHON=READY"; exit 0 ;;
      *)
        err "fetch_python: REFUSE pinned tree has an unusable pip: ${SP:-no output}"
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
  [ "$SHA" = "$DIG" ] || { err "fetch_python: REFUSE digest mismatch upstream=$DIG local=$SHA"; say "FETCH_PYTHON=FAILED"; exit 1; }
  say "   digest MATCHES upstream"
else
  say "   upstream publishes no digest; pinning the measured sha256"
fi
timeout 300 tar xzf "$T/$ASSET" -C "$T" || { err "fetch_python: extract failed"; say "FETCH_PYTHON=FAILED"; exit 1; }

# D-174: accept FILES AND SYMLINKS. The top-level directory name is DERIVED.
CAND="$(find "$T" \( -type f -o -type l \) -path '*/bin/python3' 2>/dev/null || true)"
CN="$(printf '%s\n' "$CAND" | grep -c . || true)"
say "   bin/python3 candidates=$CN"
if [ "$CN" != 1 ]; then
  err "fetch_python: REFUSE expected exactly 1 bin/python3, found $CN"
  err "   candidates and nearby members (evidence, not a bare conclusion):"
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
  *) err "fetch_python: REFUSE the extracted interpreter does not execute here: ${VER:-no output}"
     say "FETCH_PYTHON=FAILED"; exit 1 ;;
esac
PIP="$(timeout 60 "$D/bin/python3" -m pip --version 2>&1 | head -1 || true)"
case "$PIP" in pip*) : ;; *) err "fetch_python: REFUSE pip unusable: ${PIP:-no output}"; say "FETCH_PYTHON=FAILED"; exit 1 ;; esac
{ printf '{\n  "repo": "%s",\n  "tag": "%s",\n  "asset": "%s",\n  "sha256": "%s",\n  "series": "%s",\n  "version": "%s",\n  "dir": "vendor/python313",\n  "verified_utc": "%s"\n}\n' \
    "$UPSTREAM" "$TAG" "$ASSET" "$SHA" "$SERIES" "$VER" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > "$D/PIN.json"
say "   interpreter: $D/bin/python3  ($VER)"
say "   pip: $PIP"
say "   tracked files under vendor/python313: $(git -C "$REPO" ls-files vendor/python313 | grep -c . || true) (want 0)"
say "FETCH_PYTHON=READY"
