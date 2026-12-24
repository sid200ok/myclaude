#!/usr/bin/env bash
# =============================================================================
# utils/fetch_ocr.sh -- ONE writer for the LOCAL vision fallback's OWN venv.
# Lock-first, digest-verified, idempotent, READY earned by a ROUND TRIP.
#
# WHY LOCAL. The provider's vision path is measurably down: both vision models
# return the same content-safety 503 DIRECT from NVIDIA. A fallback that calls
# the same provider is not a fallback. rapidocr BUNDLES its three ONNX models
# inside the wheel (measured), so reading an image needs no network at run time.
#
# MEASURED, not assumed:
#   * rapidocr 3.10.1 publishes provides_extra=['rtl'] ONLY. There is no 'onnx'
#     extra, so the backend is named explicitly: onnxruntime.
#   * opencv-python-headless ships cp37-abi3 wheels. A 'cp313' FILENAME filter
#     finds NONE while pip resolves cleanly on 3.13. The resolver is the
#     authority; a substring is not a compatibility test.
#   * READY is a ROUND TRIP: render a fresh unguessable number, require OCR to
#     read it back EXACTLY. An installed tree that cannot read is not ready.
#
# WHY A SEPARATE VENV. The proxy venv is 3.14 with pinned litellm[proxy]==1.100.0.
# Installing OCR there would mutate the serving runtime. Base and venv python
# must not realpath into ./venv; VIRTUAL_ENV/PYTHONPATH unset, PYTHONNOUSERSITE=1.
#
# EXIT 0 ready | 1 refused/failed | 2 usage | 3 UNKNOWN
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
OCR_HOME="${MYCLAUDE_OCR_HOME:-$REPO/vendor/ocr}"
VENV="$OCR_HOME/.venv"; BASE="$REPO/vendor/python313/bin/python3"; LOCK="$REPO/ocr.lock.json"
CHECK=0; LATEST=0
say(){ printf '%s\n' "$*"; }
err(){ printf '%s\n' "$*" >&2; }
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    --latest) err "fetch_ocr: REFUSE --latest is not implemented."
              err "   MEASURED: it left VER at the pinned value and only SKIPPED the"
              err "   recorded constraints -- the same version with less verification."
              err "   Remedy: re-derive ocr.lock.json from a measured PyPI resolve,"
              err "   commit it, then re-run WITHOUT --latest."
              exit 2 ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) err "fetch_ocr: unknown arg: $a"; exit 2 ;;
  esac
done
RUN(){ env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$@"; }
git -C "$REPO" check-ignore -q vendor/ 2>/dev/null || { err "fetch_ocr: REFUSE vendor/ not gitignored"; exit 1; }
[ -x "$BASE" ] || { err "fetch_ocr: REFUSE base absent: $BASE"; err "   Remedy: bash utils/fetch_python.sh"; say "FETCH_OCR=REFUSED"; exit 1; }
case "$(readlink -f "$BASE")" in "$REPO/venv/"*) err "fetch_ocr: REFUSE base resolves into the PROXY venv"; say "FETCH_OCR=REFUSED"; exit 1 ;; esac
T="$(TMPDIR=/tmp mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
jget(){ RUN "$BASE" -c 'import json,sys
d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2],"")
print(v if isinstance(v,str) else "")' "$1" "$2" 2>/dev/null; }
[ -f "$LOCK" ] || { err "fetch_ocr: REFUSE no tracked lock at $LOCK"; say "FETCH_OCR=REFUSED"; exit 1; }
VER="$(jget "$LOCK" version)"; ORT="$(jget "$LOCK" onnxruntime)"; WSHA="$(jget "$LOCK" wheel_sha256)"
for kv in "version=$VER" "onnxruntime=$ORT" "wheel_sha256=$WSHA"; do
  [ -n "${kv#*=}" ] || { err "fetch_ocr: REFUSE pin missing ${kv%%=*}"; say "FETCH_OCR=REFUSED"; exit 1; }
done
say "== fetch_ocr =="; say "   venv=$VENV"; say "   rapidocr=$VER onnxruntime=$ORT"
prove(){
  RUN "$VENV/bin/python" - <<'PY'
import contextlib, os, random, sys, tempfile
from PIL import Image, ImageDraw, ImageFont
from rapidocr import RapidOCR
n = random.randint(100000, 999999)
f = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", 64)
im = Image.new("RGB", (520, 140), "white")
ImageDraw.Draw(im).text((24, 34), str(n), font=f, fill="black")
p = os.path.join(tempfile.mkdtemp(dir="/tmp"), "p.png"); im.save(p)
with contextlib.redirect_stdout(sys.stderr):
    r = RapidOCR()(p)
d = "".join(c for c in "".join(getattr(r, "txts", None) or []) if c.isdigit())
print("   round-trip: wrote %d read %s" % (n, d or "(none)"))
sys.exit(0 if d == str(n) else 1)
PY
}
if [ -x "$VENV/bin/python" ]; then
  IV="$(RUN "$VENV/bin/python" -c 'import importlib.metadata as m
try: print(m.version("rapidocr"))
except Exception: print("")' 2>/dev/null | tail -1)"
  if [ "$IV" = "$VER" ] && prove; then say "   installed and READS -- SKIP"; say "FETCH_OCR=READY"; exit 0; fi
  say "   existing venv does not satisfy the pin or cannot read (rapidocr=${IV:-none})"
fi
[ -x "$VENV/bin/python" ] || { say "   creating venv from the pinned interpreter"
  RUN "$BASE" -m venv "$VENV" || { err "fetch_ocr: venv creation failed"; say "FETCH_OCR=FAILED"; exit 1; }; }
case "$(readlink -f "$VENV/bin/python")" in "$REPO/venv/"*) err "fetch_ocr: REFUSE venv resolves into the PROXY venv"; say "FETCH_OCR=REFUSED"; exit 1 ;; esac
say "   downloading the pinned wheel for digest verification"
RUN timeout 600 "$VENV/bin/python" -m pip download --disable-pip-version-check --no-input \
    --no-deps -d "$T/w" "rapidocr==$VER" >"$T/dl.log" 2>&1 || { err "fetch_ocr: download failed"; tail -12 "$T/dl.log" >&2; say "FETCH_OCR=FAILED"; exit 1; }
WP="$(ls -1 "$T/w"/rapidocr-*.whl 2>/dev/null | head -1)"
[ -n "$WP" ] || { err "fetch_ocr: REFUSE no wheel"; say "FETCH_OCR=REFUSED"; exit 1; }
GOT="$(sha256sum "$WP" | awk '{print $1}')"
[ "$GOT" = "$WSHA" ] || { err "fetch_ocr: REFUSE digest mismatch pin=$WSHA got=$GOT"; say "FETCH_OCR=FAILED"; exit 1; }
say "   digest MATCHES the pin"
CON=""; if [ "$LATEST" -eq 0 ]; then
  RUN "$BASE" -c 'import json,sys
d=json.load(open(sys.argv[1]));r=d.get("resolved") or []
open(sys.argv[2],"w").write("\n".join(r)+("\n" if r else ""))
sys.exit(0 if r else 1)' "$LOCK" "$T/c.txt" 2>/dev/null && CON="$T/c.txt"
fi
if [ "$CHECK" -eq 1 ]; then
  say "   --check: rehearsal. Creates the venv if absent; installs NOTHING."
  DR=0; DO="$(RUN timeout 900 "$VENV/bin/python" -m pip install --disable-pip-version-check \
      --no-input --dry-run ${CON:+-c "$CON"} "$WP" "onnxruntime==$ORT" 2>&1)" || DR=$?
  printf '%s\n' "$DO" | grep -Ei 'Would install|ERROR|conflict' | tail -4 | sed 's/^/      /'
  [ "$DR" -eq 0 ] || { say "FETCH_OCR=FAILED"; exit 1; }
  say "FETCH_OCR=WOULD-INSTALL"; exit 0
fi
say "   installing the verified wheel + backend (bounded 1800s)"
RUN timeout 1800 "$VENV/bin/python" -m pip install --disable-pip-version-check --no-input \
    ${CON:+-c "$CON"} "$WP" "onnxruntime==$ORT" >"$T/pip.log" 2>&1 || { err "fetch_ocr: install failed"; tail -20 "$T/pip.log" >&2; say "FETCH_OCR=FAILED"; exit 1; }
grep -E '^Successfully installed' "$T/pip.log" | tail -1 | cut -c1-200 | sed 's/^/   /'
prove || { err "fetch_ocr: REFUSE installed but cannot READ"; say "FETCH_OCR=FAILED"; exit 1; }
say "   tracked under vendor/ocr: $(git -C "$REPO" ls-files vendor/ocr | grep -c . || true) (want 0)"
say "FETCH_OCR=READY"
