#!/usr/bin/env bash
# =============================================================================
# utils/fetch_browser.sh -- ONE writer for browser-engine ARRIVAL.
#
# WHY THIS FILE EXISTS
#   The engine on the reference host arrived by an ad-hoc paste, not by a tool
#   in the repo. A fresh clone could not reproduce it and install.sh had no
#   browser step. This is the tracked, repeatable, PINNED writer.
#
# MEASURED UPSTREAM FACTS (h4ckf0r0day/obscura, via gh api):
#   * `git clone` gives SOURCE (Rust); a runnable engine needs cargo build.
#     Upstream ships PREBUILT Linux archives, so arrival is an ARCHIVE pinned
#     by tag AND sha256, checked against the published digest when present.
#   * The archive ships TWO executables, obscura AND obscura-worker, which
#     upstream requires co-located for `scrape`. One without the other is
#     PARTIAL (exit 3), never a silent pass.
#   * IN-REPO ONLY (owner directive): vendor/obscura, gitignored. Nothing goes
#     to /usr/local/bin and NO package manager is invoked.
#
# CHROMIUM IS A DIFFERENT PROBLEM, measured not assumed. On the reference host
#   the distro chromium resolves to /usr/bin/snap: snap-confined, it CANNOT be
#   relocated under vendor/. Honouring the in-repo directive for chromium needs
#   an owner-pinned PORTABLE artifact. This script refuses to guess a URL.
#
# EXIT 0 ready | 1 refused/failed | 2 usage | 3 PARTIAL or NOT OBSERVED
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
say(){ printf '%s\n' "$*"; }
err(){ printf '%s\n' "$*" >&2; }
CHECK=0
TARGET="obscura"
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    obscura|chromium) TARGET="$a" ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) err "fetch_browser: unknown arg: $a"; exit 2 ;;
  esac
done

if [ "$TARGET" = chromium ]; then
  say "== fetch_browser chromium =="
  say "   NOT OBSERVED: no owner-pinned portable chromium artifact."
  say "   MEASURED: the distro chromium here is snap-confined (/usr/bin/snap) and"
  say "   cannot live under vendor/. utils/browser.sh still resolves it from PATH"
  say "   as the FALLBACK engine; the in-repo directive needs a portable tarball."
  say "   Remedy: pin a portable build (url + sha256), then re-run."
  say "FETCH_BROWSER=NOT-OBSERVED"
  exit 3
fi

D="$REPO/vendor/obscura"
# IGNORE FIRST. A 69 MB binary must never be stageable, and utils/vendor.sh
# already refuses an un-ignored checkout. Same contract, applied before writing.
if ! git -C "$REPO" check-ignore -q vendor/obscura/ 2>/dev/null; then
  err "fetch_browser: REFUSE vendor/obscura is not gitignored"
  err "   Remedy: add 'vendor/obscura/' to .gitignore, then re-run."
  exit 1
fi
GH="$(type -P gh 2>/dev/null || true)"
if [ -z "$GH" ]; then
  err "fetch_browser: gh absent -- cannot DERIVE the tag and digest"
  say "FETCH_BROWSER=UNKNOWN"
  exit 3
fi
TAG="$("$GH" api repos/h4ckf0r0day/obscura/releases/latest -q .tag_name 2>/dev/null || true)"
[ -n "$TAG" ] || { err "fetch_browser: cannot read the latest tag"; say "FETCH_BROWSER=UNKNOWN"; exit 3; }
case "$(uname -m)" in
  x86_64)  ASSET="obscura-x86_64-linux.tar.gz" ;;
  aarch64) ASSET="obscura-aarch64-linux.tar.gz" ;;
  *) err "fetch_browser: no upstream Linux asset for $(uname -m)"; exit 1 ;;
esac
DIG="$("$GH" api repos/h4ckf0r0day/obscura/releases/latest \
      -q ".assets[] | select(.name==\"$ASSET\") | .digest // \"\"" 2>/dev/null || true)"
DIG="${DIG#sha256:}"
say "== fetch_browser obscura =="
say "   repo=$REPO"
say "   tag=$TAG asset=$ASSET"
say "   upstream digest=${DIG:-none published}"

# IDEMPOTENCE: same pin, both binaries present -> nothing to do.
if [ -f "$D/PIN.json" ] && [ -x "$D/obscura" ] && [ -x "$D/obscura-worker" ]; then
  PT="$(sed -n 's/.*"tag": *"\([^"]*\)".*/\1/p' "$D/PIN.json" | head -1)"
  PS="$(sed -n 's/.*"sha256": *"\([^"]*\)".*/\1/p' "$D/PIN.json" | head -1)"
  if [ "$PT" = "$TAG" ] && { [ -z "$DIG" ] || [ "$PS" = "$DIG" ]; }; then
    # D-160: earn READY on this path too. A pin records which bytes landed;
    # it does not prove they still execute here.
    SV="$(timeout 20 "$D/obscura" --version 2>&1 | head -1 || true)"
    case "$SV" in
      *obscura*)
        say "   already at $TAG, both binaries present, version: $SV -- SKIP"
        say "FETCH_BROWSER=READY"
        exit 0 ;;
      *)
        err "fetch_browser: pinned bytes do not execute here: ${SV:-no output}"
        err "   Remedy: rm -rf $D then re-run to re-fetch the pinned archive."
        say "FETCH_BROWSER=FAILED"
        exit 1 ;;
    esac
  fi
fi
if [ "$CHECK" -eq 1 ]; then
  say "   --check: would fetch $TAG into $D (nothing written)"
  say "FETCH_BROWSER=WOULD-FETCH"
  exit 0
fi

T="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
URL="https://github.com/h4ckf0r0day/obscura/releases/download/$TAG/$ASSET"
say "   downloading $URL"
if ! curl -fL --max-time 600 -o "$T/$ASSET" "$URL"; then
  err "fetch_browser: download failed"; say "FETCH_BROWSER=FAILED"; exit 1
fi
SHA="$(sha256sum "$T/$ASSET" | awk '{print $1}')"
say "   sha256=$SHA"
if [ -n "$DIG" ]; then
  if [ "$SHA" != "$DIG" ]; then
    err "fetch_browser: REFUSE digest mismatch upstream=$DIG local=$SHA"
    say "FETCH_BROWSER=FAILED"; exit 1
  fi
  say "   digest MATCHES upstream"
else
  say "   upstream publishes no digest; pinning the measured sha256"
fi
timeout 180 tar xzf "$T/$ASSET" -C "$T" || { err "fetch_browser: extract failed"; exit 1; }
OB="$(find "$T" -type f -name obscura -perm -u+x | head -1)"
[ -n "$OB" ] || { err "fetch_browser: REFUSE no obscura executable in the archive"; exit 1; }
mkdir -p "$D"
cp -a "$(dirname "$OB")/." "$D/"
chmod 755 "$D/obscura" 2>/dev/null || true
[ -x "$D/obscura-worker" ] && chmod 755 "$D/obscura-worker" 2>/dev/null || true
{ printf '{\n  "repo": "h4ckf0r0day/obscura",\n  "tag": "%s",\n  "asset": "%s",\n  "sha256": "%s",\n  "dir": "vendor/obscura",\n  "verified_utc": "%s"\n}\n' \
    "$TAG" "$ASSET" "$SHA" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > "$D/PIN.json"
# D-159: a binary that cannot execute here must NOT report READY. The old
# line printed UNKNOWN and carried on, so a wrong-arch or glibc-incompatible
# extract was a false green. The SKIP path above trusts a pin that was verified
# when it landed; this path verifies the bytes it just wrote.
VER="$(timeout 20 "$D/obscura" --version 2>&1 | head -1 || true)"
say "   version: ${VER:-UNKNOWN}"
case "$VER" in
  *obscura*) : ;;
  *) err "fetch_browser: REFUSE the extracted binary does not execute here: ${VER:-no output}"
     say "FETCH_BROWSER=FAILED"; exit 1 ;;
esac
if [ ! -x "$D/obscura-worker" ]; then
  err "fetch_browser: PARTIAL -- obscura-worker absent; 'scrape' will fail."
  say "FETCH_BROWSER=PARTIAL"
  exit 3
fi
say "   both binaries present; tracked files: $(git -C "$REPO" ls-files vendor/obscura | grep -c . || true) (want 0)"
say "FETCH_BROWSER=READY"
