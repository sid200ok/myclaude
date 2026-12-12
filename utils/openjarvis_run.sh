#!/usr/bin/env bash
# =============================================================================
# utils/openjarvis_run.sh -- ONE writer for OpenJarvis CONFIGURATION, and the
# ONE place that wires MyClaude's edge into it. Installs nothing, starts no
# daemon, prints no secret.
#
# MEASURED WIRING (openjarvis/engine/_discovery.py, read on this host):
#   _HOST_MAP["litellm"] = None
#   if key == "litellm":
#       return cls(default_model=config.intelligence.default_model or None)
#   => api_base is NOT passed from config. The engine keeps _api_base=None and
#      litellm reads OPENAI_API_BASE / OPENAI_BASE_URL from the ENVIRONMENT
#      (measured: 8 and 7 files under llms/openai reference those names).
#   => config.toml carries the ENGINE CHOICE and the DEFAULT MODEL only. The
#      base URL and key are supplied HERE at run time, from the published edge
#      port and the master key already in .env. No new credential is created.
#
# MEASURED: Message.role is an ENUM. messages_to_dicts reads m.role.value, so
#   Message(role="user") raises AttributeError. Role is resolved at run time.
#
# MEASURED: SSRF protection does NOT guard the engine path -- 0 engine files
#   mention ssrf and litellm.py imports no security module. It guards tools and
#   connectors, so a loopback base URL needs NO security relaxation.
#
# MEASURED: the proxy venv is 3.14 and carries litellm[proxy]==1.100.0. This
#   tool only ever uses vendor/openjarvis/.venv (3.13), with VIRTUAL_ENV and
#   PYTHONPATH unset and PYTHONNOUSERSITE=1.
#
# EXIT 0 ok | 1 refused/failed | 2 usage | 3 UNKNOWN
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
OJ_HOME="${OPENJARVIS_HOME:-$REPO/vendor/openjarvis}"
PY="$OJ_HOME/.venv/bin/python"
MODEL="${MYCLAUDE_OJ_MODEL:-openai/claude-opus-5-5}"
say(){ printf '%s\n' "$*"; }
err(){ printf '%s\n' "$*" >&2; }
RUN(){ env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$@"; }

preflight(){
  [ -x "$PY" ] || { err "openjarvis_run: REFUSE no venv python at $PY"
                    err "   Remedy: bash utils/fetch_openjarvis.sh"; return 1; }
  local v
  v="$(RUN "$PY" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null | tail -1)"
  case "$v" in 3.10|3.11|3.12|3.13) ;; *)
    err "openjarvis_run: REFUSE venv python ${v:-UNKNOWN} is outside <3.14,>=3.10"; return 1 ;; esac
  RUN "$PY" -c 'import openjarvis' 2>/dev/null || {
    err "openjarvis_run: REFUSE openjarvis does not import in that venv"; return 1; }
  return 0
}

cmd_configure(){
  preflight || { say "OPENJARVIS_RUN=REFUSED"; return 1; }
  say "== openjarvis configure =="
  say "   home  : $OJ_HOME"
  say "   model : $MODEL"
  RUN "$PY" - "$OJ_HOME" "$MODEL" <<'PY'
import importlib, os, shutil, sys, tempfile
home, model = sys.argv[1], sys.argv[2]
C = importlib.import_module("openjarvis.core.config")
TEXT = (
    "# Written by utils/openjarvis_run.sh. NO secrets live in this file.\n"
    "# MEASURED: _make_engine passes only default_model for the litellm engine,\n"
    "# so api_base and the key come from the ENVIRONMENT at run time.\n"
    '[engine]\ndefault = "litellm"\n\n'
    '[intelligence]\ndefault_model = "%s"\n' % model
)
# Verify in a TEMP home BEFORE touching the real one: a loader that ignores
# these keys must be reported, not silently written.
T = tempfile.mkdtemp(dir="/tmp")
try:
    open(os.path.join(T, "config.toml"), "w", encoding="utf-8").write(TEXT)
    os.environ["OPENJARVIS_HOME"] = T
    cfg = C.load_config()
    got_engine = cfg.engine.default
    got_model = cfg.intelligence.default_model
    print("   round-trip engine.default   : %r" % got_engine)
    print("   round-trip default_model    : %r" % got_model)
    if got_engine != "litellm" or got_model != model:
        print("   REFUSE the loader did not honour the written keys")
        print("OPENJARVIS_RUN=REFUSED"); sys.exit(1)
    os.makedirs(home, exist_ok=True)
    dst = os.path.join(home, "config.toml")
    fd, tmp = tempfile.mkstemp(dir=home, prefix=".cfg.", suffix=".tmp")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(TEXT)
    os.chmod(tmp, 0o644)
    os.replace(tmp, dst)
    print("   WROTE %s (mode 644, no secrets)" % dst)
    print("OPENJARVIS_RUN=CONFIGURED")
finally:
    shutil.rmtree(T, ignore_errors=True)
PY
}

cmd_prove(){
  preflight || { say "OPENJARVIS_RUN=REFUSED"; return 1; }
  [ -f "$OJ_HOME/config.toml" ] || {
    err "openjarvis_run: REFUSE no config.toml -- run: bash utils/openjarvis_run.sh configure"
    say "OPENJARVIS_RUN=REFUSED"; return 1; }
  say "== openjarvis prove (one bounded call through your edge) =="
  RUN "$PY" - "$REPO" "$OJ_HOME" "$MODEL" <<'PY'
import importlib, os, re, sys
R, home, model = sys.argv[1], sys.argv[2], sys.argv[3]
key = ""
for line in open(os.path.join(R, ".env"), encoding="utf-8"):
    m = re.match(r'^LITELLM_MASTER_KEY=(.+)$', line.strip())
    if m:
        key = m.group(1).strip().strip('"').strip("'"); break
try:
    port = open(os.path.join(R, ".nginx_port")).read().strip()
except OSError:
    port = ""
if not key or not port.isdigit():
    print("   UNKNOWN: master key or published edge port not readable")
    print("OPENJARVIS_RUN=UNKNOWN"); sys.exit(3)
base = "http://127.0.0.1:%s/v1" % port
os.environ["OPENJARVIS_HOME"] = home
os.environ["OPENAI_API_KEY"] = key          # never printed, never in argv
os.environ["OPENAI_API_BASE"] = base
os.environ["OPENAI_BASE_URL"] = base
print("   base   : %s" % base)
print("   model  : %s" % model)
C = importlib.import_module("openjarvis.core.config")
E = importlib.import_module("openjarvis.engine")
L = importlib.import_module("openjarvis.engine.litellm")
Role = getattr(L, "Role", None)
if Role is None:
    for mod in ("openjarvis.core.types", "openjarvis.engine.base", "openjarvis.engine"):
        try: m = importlib.import_module(mod)
        except Exception: continue
        if hasattr(m, "Role"): Role = m.Role; break
if Role is None:
    print("   UNKNOWN: Role enum not found"); print("OPENJARVIS_RUN=UNKNOWN"); sys.exit(3)
cfg = C.load_config()
got = E.get_engine(cfg, engine_key="litellm")
if got is None:
    print("   REFUSE get_engine returned None"); print("OPENJARVIS_RUN=REFUSED"); sys.exit(1)
k, eng = got
print("   engine : %s  _api_base=%r (None = env path)" % (k, getattr(eng, "_api_base", None)))
msg = L.Message(role=Role.USER, content="Reply with the single word: pong")
try:
    out = eng.generate([msg], model=model, max_tokens=64, temperature=0.0)
except Exception as e:
    print("   CALL FAILED %s: %s" % (type(e).__name__, str(e)[:260]))
    print("OPENJARVIS_RUN=FAILED"); sys.exit(1)
txt = str(out.get("content") or out.get("text") or "")
print("   answer length : %d" % len(txt))
if not txt.strip():
    print("   REFUSE empty answer"); print("OPENJARVIS_RUN=FAILED"); sys.exit(1)
print("OPENJARVIS_RUN=PROVEN")
PY
}

cmd_run(){
  preflight || { say "OPENJARVIS_RUN=REFUSED"; return 1; }
  [ -f "$OJ_HOME/config.toml" ] || {
    err "openjarvis_run: REFUSE no config.toml -- run configure first"
    say "OPENJARVIS_RUN=REFUSED"; return 1; }
  local key port
  key="$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$REPO/.env" | head -1 | tr -d '"'"'"'')"
  port="$(cat "$REPO/.nginx_port" 2>/dev/null || true)"
  case "$port" in ''|*[!0-9]*) err "openjarvis_run: edge port not published"; return 3 ;; esac
  [ -n "$key" ] || { err "openjarvis_run: master key not readable"; return 3; }
  [ "$#" -gt 0 ] || { err "openjarvis_run: run needs a command"; return 2; }
  # D-183: no function-prefix assignments. `VAR=x shellfunc` has shell-dependent
  # persistence, and RUN is itself env. One explicit env puts these on the CHILD
  # only, so the master key cannot linger in this process's environment.
  env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 \
      OPENJARVIS_HOME="$OJ_HOME" \
      OPENAI_API_KEY="$key" \
      OPENAI_API_BASE="http://127.0.0.1:$port/v1" \
      OPENAI_BASE_URL="http://127.0.0.1:$port/v1" \
      PATH="$OJ_HOME/.venv/bin:$PATH" \
      "$@"
}

cmd_selftest(){
  preflight || { say "OPENJARVIS_RUN=REFUSED"; return 1; }
  say "== openjarvis_run selftest (planted fixtures, no network) =="
  local pyrc=0
  RUN "$PY" - "$MODEL" <<'PY' || pyrc=$?
import importlib, os, shutil, sys, tempfile
model = sys.argv[1]; fails = 0
def chk(name, got, want):
    global fails
    ok = got == want
    if not ok: fails += 1
    print("   %-4s %-38s %s%s" % ("OK" if ok else "FAIL", name, got,
                                 "" if ok else " (want %s)" % want))
C = importlib.import_module("openjarvis.core.config")
L = importlib.import_module("openjarvis.engine.litellm")
E = importlib.import_module("openjarvis.engine")
T = tempfile.mkdtemp(dir="/tmp")
try:
    open(os.path.join(T, "config.toml"), "w").write(
        '[engine]\ndefault = "litellm"\n\n[intelligence]\ndefault_model = "%s"\n' % model)
    os.environ["OPENJARVIS_HOME"] = T
    cfg = C.load_config()
    chk("config round-trip engine", cfg.engine.default, "litellm")
    chk("config round-trip model", cfg.intelligence.default_model, model)
    Role = getattr(L, "Role", None)
    if Role is None:
        for mod in ("openjarvis.core.types", "openjarvis.engine.base", "openjarvis.engine"):
            try: m = importlib.import_module(mod)
            except Exception: continue
            if hasattr(m, "Role"): Role = m.Role; break
    chk("Role enum resolved", Role is not None, True)
    d = L.messages_to_dicts([L.Message(role=Role.USER, content="x")])
    chk("enum role serialises", d[0]["role"], "user")
    # NEGATIVE CONTROL: the exact mistake that broke the first live attempt.
    try:
        L.messages_to_dicts([L.Message(role="user", content="x")])
        chk("str role is REJECTED", "accepted", "AttributeError")
    except AttributeError:
        chk("str role is REJECTED", "AttributeError", "AttributeError")
    got = E.get_engine(cfg, engine_key="litellm")
    chk("engine key", got[0] if got else None, "litellm")
    chk("api_base stays None (env path)", getattr(got[1], "_api_base", "x"), None)
    txt = open(os.path.join(T, "config.toml")).read()
    import re
    chk("config carries no credential",
        bool(re.search(r'(nvapi-|sk-)[A-Za-z0-9_-]{10,}', txt)), False)
finally:
    shutil.rmtree(T, ignore_errors=True)
print("OPENJARVIS_RUN_SELFTEST=%s" % ("PASS" if fails == 0 else "FAIL"))
sys.exit(0 if fails == 0 else 1)
PY
  # D-183: the run wrapper had NO test. Three arms, all as CHILDREN, none
  # printing a secret: usage, exit-code propagation, and env presence.
  local rrc=0 out
  bash "$SELF" run >/dev/null 2>&1 || rrc=$?
  if [ "$rrc" = 2 ]; then printf '   OK   %-38s %s\n' "run without a command -> 2" "$rrc"
  else printf '   FAIL %-38s %s (want 2)\n' "run without a command" "$rrc"; pyrc=1; fi
  rrc=0; bash "$SELF" run sh -c 'exit 7' >/dev/null 2>&1 || rrc=$?
  if [ "$rrc" = 7 ]; then printf '   OK   %-38s %s\n' "run propagates child rc" "$rrc"
  else printf '   FAIL %-38s %s (want 7)\n' "run propagates child rc" "$rrc"; pyrc=1; fi
  out="$(bash "$SELF" run sh -c 'test -n "$OPENAI_API_BASE" && test -n "$OPENAI_API_KEY" && echo SET' 2>/dev/null || true)"
  if [ "$out" = SET ]; then printf '   OK   %-38s %s\n' "run supplies base+key (no value)" "$out"
  else printf '   FAIL %-38s %s (want SET)\n' "run supplies base+key" "${out:-EMPTY}"; pyrc=1; fi
  return "$pyrc"
}

case "${1:-configure}" in
  configure) shift; cmd_configure "$@" ;;
  prove)     shift; cmd_prove "$@" ;;
  run)       shift; cmd_run "$@" ;;
  selftest)  shift; cmd_selftest "$@" ;;
  -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
  *) err "openjarvis_run: unknown command: $1"; exit 2 ;;
esac
