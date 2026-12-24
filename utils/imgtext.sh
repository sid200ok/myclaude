#!/usr/bin/env bash
# ONE interpreter decision for imgtext: the OCR venv, never the proxy venv.
# The proxy venv is 3.14 with pinned litellm; OCR lives in its own 3.13 tree.
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
PY="${MYCLAUDE_OCR_HOME:-$REPO/vendor/ocr}/.venv/bin/python"
[ -x "$PY" ] || { printf 'imgtext: REFUSE OCR venv absent: %s\n' "$PY" >&2
                  printf '   Remedy: bash %s/utils/fetch_ocr.sh\n' "$REPO" >&2; exit 1; }
case "$(readlink -f "$PY")" in
  "$REPO/venv/"*) printf 'imgtext: REFUSE resolves into the PROXY venv\n' >&2; exit 1 ;;
esac
exec env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$PY" "$REPO/utils/imgtext.py" "$@"
