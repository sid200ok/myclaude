#!/usr/bin/env bash
# tests/env.sh — REAL .env loader. SAFE TO SOURCE **OR** EXECUTE.
#
# WHY IT EXISTS
#   `python3 - <<PY ... os.environ[k]=v PY` mutates a CHILD only. That made
#   $LITELLM_MASTER_KEY empty, every curl sent `x-api-key: `, and LiteLLM returned
#   an opaque HTTP 500. Two rounds of "the proxy 500s" were that one bug.
#
# ROOT CAUSE OF "[YYYY-MM-DD: command not found" (misdiagnosed for six days)
#   An INTERACTIVE shell has `alias python3='/usr/local/bin/mps-admit python3'`.
#   Aliases ARE expanded inside a SOURCED file, so the wrapper ran instead of
#   python and printed its admission banner to STDOUT. $( ) captured banner +
#   exports together, and `eval` then executed the banner as a command. The
#   exports on later lines still applied, so "env loaded" printed and the file
#   looked healthy. Executing the file used a NON-interactive bash (no aliases),
#   which is why the error only ever appeared when sourcing.
#   TWO INDEPENDENT FIXES, both load-bearing:
#     1. Invoke an ABSOLUTE interpreter path. `type -P` is used, NOT
#        `command -v` -- the latter returns the alias DEFINITION, not a path.
#     2. Filter the payload to `^export NAME=` before eval. Never eval raw
#        command-substitution output: whatever the child prints becomes code.
#
#   source tests/env.sh     # LOADER: exports into your shell
#   ./tests/env.sh          # VALIDATOR: prints and exits 0/1 (cannot export)

_mc_sourced=0
[ "${BASH_SOURCE[0]}" != "$0" ] && _mc_sourced=1
_mc_fail=0

_MCDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTENV="$_MCDIR/.env"

# Absolute path only: immune to alias/function/wrapper interception.
_PY="$_MCDIR/venv/bin/python"
if [ ! -x "$_PY" ]; then
    _PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
fi

if [ ! -f "$DOTENV" ]; then
    echo "❌ $DOTENV missing"
    _mc_fail=1
else
    _raw=$("$_PY" - "$DOTENV" <<'PY'
import re, shlex, sys
raw = open(sys.argv[1], "rb").read().decode("utf-8-sig", "replace")
raw = raw.replace("\r\n", "\n").replace("\r", "\n")          # CRLF-proof
for line in raw.splitlines():
    line = line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    k, v = k.strip(), v.strip()
    if len(v) > 1 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
        print(f"export {k}={shlex.quote(v)}")
PY
)
    # STRICT FILTER: only well-formed export statements may reach eval.
    _eval=$(printf '%s\n' "$_raw" | grep -E '^export [A-Za-z_][A-Za-z0-9_]*=' || true)
    _junk=$(printf '%s\n' "$_raw" | grep -cvE '^export [A-Za-z_][A-Za-z0-9_]*=' || true)
    if [ "${_junk:-0}" -gt 0 ]; then
        echo "⚠️  discarded $_junk non-export line(s) from the parser's stdout (wrapper banner?)"
    fi
    if [ -z "$_eval" ]; then
        echo "❌ .env parser emitted 0 usable exports"
        _mc_fail=1
    else
        eval "$_eval"
        _n=0
        for _i in 1 2 3 4 5 6; do
            eval "[ -n \"\${NVIDIA_API_KEY_$_i:-}\" ] && _n=\$((_n+1))"
        done
        NP=$(cat "$_MCDIR/.nginx_port" 2>/dev/null || echo "?")
        LP=$(cat "$_MCDIR/.litellm_port" 2>/dev/null || echo "?")
        echo "✅ env loaded: $_n/6 NVIDIA keys | master ${#LITELLM_MASTER_KEY} chars | litellm=$LP nginx=$NP"
        if [ "$_n" -ne 6 ] || [ -z "${LITELLM_MASTER_KEY:-}" ]; then
            echo "⚠️  INCOMPLETE ENV — do not run probes until fixed"
            _mc_fail=1
        fi
        unset _n _i
    fi
    unset _eval _raw _junk
fi

unset _MCDIR DOTENV _PY _mc_sourced
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return "$_mc_fail"
else
    exit "$_mc_fail"
fi
