#!/usr/bin/env bash
# =============================================================================
# utils/python.sh -- ONE interpreter resolver. Sourced, never executed.
#
# WHY THIS FILE EXISTS (measured on the host, 2026-12-01)
#   `bash build_config.sh` from a shell with the venv NOT activated died with
#   FileNotFoundError on
#     /home/ML/.local/lib/python3.14/site-packages/litellm/model_prices_...json
#   -- a USER-SITE shadow install, not the repo venv. After
#   `source venv/bin/activate` the same command succeeded. The interpreter was
#   being chosen by PATH ordering, not by decision.
#
#   MEASURED SEMANTICS (scratch venv):
#     venv python        -> site.ENABLE_USER_SITE=False  (ignores ~/.local)
#     system python      -> site.ENABLE_USER_SITE=True   (uses ~/.local)
#     PYTHONNOUSERSITE=1 -> False on system python too
#     VIRTUAL_ENV alone does NOT change `type -P python3`; only PATH does.
#   That last line is why myclaude.sh's old `[ -z "$VIRTUAL_ENV" ]` guard was
#   the wrong predicate: a FOREIGN venv suppressed activation while PATH still
#   pointed at the foreign interpreter.
#
# CONTRACT
#   . "$dir/utils/python.sh"
#   mc_python_resolve || exit 1
#   [ "$MC_PY_SOURCE" = venv ] || mc_python_require litellm || exit 1
#
#   Sets MC_PY (absolute) and MC_PY_SOURCE (override|venv|path), exports
#   MYCLAUDE_PY and PYTHONNOUSERSITE=1, and prepends dirname(MC_PY) to PATH so
#   every existing bare `python3` call site resolves to the SAME interpreter.
#
#   The repo venv is pinned and trusted, so it is NOT module-probed (litellm's
#   import costs seconds and the builder imports it anyway). A FALLBACK
#   interpreter is not trusted, so the caller must probe it.
#
#   SILENT ON SUCCESS. All diagnostics go to stderr: myclaude.sh captures
#   python STDOUT to parse .env, so a banner here would corrupt it (EE1/EE6).
# =============================================================================

mc_py_repo() { (cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd); }

# Absolute executable path, banner-filtered: a wrapper on this host prints an
# ADMIT line on stdout, so accept only a line that IS an absolute path.
mc_py_probe() {
  local c="$1" p
  [ -n "$c" ] || return 1
  [ -x "$c" ] || return 1
  p="$("$c" -c 'import sys;print(sys.executable)' 2>/dev/null | grep -E '^/' | tail -1)"
  [ -n "$p" ] || return 1
  printf '%s\n' "$p"
}

mc_python_resolve() {
  local repo cand picked="" src=""
  repo="$(mc_py_repo)"
  if [ -n "${MYCLAUDE_PYTHON:-}" ]; then
    # An explicit override is a DECISION: if it is unusable, REFUSE. Never
    # silently fall back -- that is how a damaged shadow gets used.
    picked="$(mc_py_probe "${MYCLAUDE_PYTHON}")" || {
      printf 'myclaude: MYCLAUDE_PYTHON=%s is not a usable python\n' "${MYCLAUDE_PYTHON}" >&2
      return 1; }
    src=override
  elif picked="$(mc_py_probe "$repo/venv/bin/python")"; then
    src=venv
  else
    for cand in "$(type -P python3 2>/dev/null || true)" /usr/bin/python3; do
      [ -n "$cand" ] || continue
      if picked="$(mc_py_probe "$cand")"; then src=path; break; fi
    done
  fi
  if [ -z "$picked" ]; then
    printf 'myclaude: no usable python (tried MYCLAUDE_PYTHON, %s/venv/bin/python, python3)\n' "$repo" >&2
    printf '   remedy: python3 -m venv "%s/venv" && "%s/venv/bin/pip" install -r "%s/requirements.lock.txt"\n' "$repo" "$repo" "$repo" >&2
    return 1
  fi
  MC_PY="$picked"; MC_PY_SOURCE="$src"
  export MYCLAUDE_PY="$MC_PY"
  # Kill the ~/.local shadow for EVERY interpreter, including a system fallback.
  export PYTHONNOUSERSITE=1
  PATH="$(dirname -- "$MC_PY"):$PATH"; export PATH
  [ "$src" = venv ] && export VIRTUAL_ENV="$repo/venv"
  return 0
}

# Validate the modules a caller actually needs. Refuse with a named remedy
# rather than let a half-installed package raise a raw traceback later.
mc_python_require() {
  local err
  [ -n "${MC_PY:-}" ] || { printf 'myclaude: mc_python_resolve was not called\n' >&2; return 1; }
  err="$("$MC_PY" -c 'import importlib,sys
for m in sys.argv[1:]: importlib.import_module(m)' "$@" 2>&1)" && return 0
  printf 'myclaude: %s cannot import: %s\n' "$MC_PY" "$*" >&2
  printf '%s\n' "$err" | tail -3 | sed 's/^/   /' >&2
  printf '   remedy: use the repo venv, or MYCLAUDE_PYTHON=/path/to/python\n' >&2
  return 1
}
