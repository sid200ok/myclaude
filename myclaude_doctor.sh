#!/bin/bash
# myclaude_doctor.sh — full-stack health check. v4.4
# Run after ANY config change. Read-only except /tmp scratch files.
#
# v4.1 vs v4: §3 asserted the OPPOSITE of this LiteLLM's boot contract.
#   v4 flagged any non-class callback as LOOSE -> the CORRECT instance
#   registration (proxy_handler_instance) was reported ❌, and a bare class
#   (which the proxy refuses to boot with) was reported ✅. Inverted:
#   bare class = ❌ "loader rejects", loose function = ❌ "BUG A shape",
#   CustomLogger instance with 6 hooks = ✅. §1's grep string tracks the new
#   build_config.sh success wording. Everything else (timeouts, worker audit,
#   drift counter, guard_grep hardening) is unchanged from v4.
# v4.4 vs v4.2: four changes, one of them a revert of a regression v4.2 introduced.
#   (v4.3 was never installed -- its patcher died at compile time on a bash
#   expansion inside a Python f-string -- so myclaude_doctor.sh has been v4.2
#   throughout, confirmed by schema lock 25759 bytes / aebbc6e445e80c35.)
#   (a) SUDO AUTO-REFRESH as a function, called at the top and again before the
#       section 7 journal probe.  TTY-only, opt-out via -n or
#       MYCLAUDE_DOCTOR_NO_SUDO=1.  Sections 4 and 7 both need root; when the cache
#       expired they emitted WARNs describing the operator's shell instead of the
#       stack (measured: cold PASS=32 WARN=2 FAIL=1 vs warm PASS=34 WARN=0 FAIL=0 on
#       the same file), and the journal one silenced every litellm-authored counter.
#       The FAIL in that cold run was NOT credential-related -- it was section 6's
#       300s probe timeout, cleared on retry.  Two call sites because sections 5 and 6
#       are each bounded at 300s and a full run can outlive a short timestamp_timeout.
#       No TTY means no prompt: a prompting sudo under cron would HANG the health
#       check, worse than the WARN it replaces.
#   (b) F-1 REVERT.  v4.2 treated $DRIFT as a subset of $FL, subtracted them, and
#       softened the drift message to call it possibly-benign.  Reading
#       concurrency_guard.py shows the two are DISJOINT (different emitter functions;
#       lines matching both = 0 live, 0 rotated) and that a drift line means the guard
#       acquired NO SLOT -- the cap was not applied and the call went to NVIDIA
#       uncapped.  v4.1's "guard INERT" was correct.  Subtraction deleted, every
#       signal on its own line, severity restored.
#   (c) F-28.  Section 3's hook probe listed six of the guard's eight REQUIRED_HOOKS
#       and tested membership on the instance, which the CustomLogger base class also
#       satisfies for both sync log_*_event names -- tautological.  It now reads the
#       guard's own MRO-walking introspection instead.  Verified by execution: 8/8
#       owned by ConcurrencyGuard, MISS=none.
#   (d) F-33/F-34/F-41.  Reading v4.2 showed the real defect was not the label:
#       $DRIFT, $RC and $RXH are gated and $FL is echoed with no gate at all, so
#       doctor blocks launch on the condition that has never fired and prints without
#       consequence the one that fires constantly.  $FL is now split four ways with
#       the residue printed.  NO gate added yet: every $FL value ever recorded here is
#       code=None (472/472 rotated, 110/110 live), so gating it would fire on client
#       aborts -- your own Ctrl-C.  BUT the code=None set is not homogeneous: 7 of
#       the 110 sit on a 600/1200/1800 ladder matching timeout:600 x num_retries:3,
#       and the longest in-flight call of any kind is 1801.8s = 94% of the C8
#       threshold.  A gate on the LONG tail is warranted; it is deferred to the
#       journal read that names the exception, and to settling whether num_retries
#       counts total attempts (ceiling 1800s) or retries-plus-initial (ceiling
#       2400s, which would collide exactly with MAX_HOLD=2400).
#   NOT a doctor defect, but recorded because doctor CAUSES it and accounts for it
# D-190: F-IDs here are DOCTOR's own catalogue, NOT guard_forensics.py's.
#   (BASE_LINES): F-20 / F-20b.  Section 1's build_config.sh --check and section 3's
#   import each append a 'module loaded' line carrying the MODULE DEFAULT max_hold=1200.
#   Those lines START A NEW GENERATION in tests/guard_forensics.py's segmentation, and
#   the server keeps emitting traffic afterwards.  Measured 2026-11-03: 5 such lines
#   (one pre-server, two per doctor run) against exactly ONE server line at 2400, and
#   165 of the 313 slow-OK samples sit AFTER the last poison line -- so gens[-1] holds
#   half the server's traffic under a foreign max_hold, halving C8's margin and
#   discarding 47% of its sample count.  Fix in forensics, not here: identify the
#   server generation (max_hold=2400 + unit-env cross-check) and pool EVERY traffic
#   line from its start to EOF.
set -uo pipefail
cd "$(dirname "$0")"
source venv/bin/activate 2>/dev/null || true
PASS=0; WARN=0; FAIL=0
ok()   { echo "  ✅ $1"; PASS=$((PASS+1)); }
warn() { echo "  ⚠️  $1"; WARN=$((WARN+1)); }
bad()  { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
# D-199: a skip is expected behaviour, not a finding. Counting it as WARN made
# a clean --fast run report WARN=3 entirely from its own skip notices.
note() { echo "   --  $1"; }
# Session baseline, captured at the VERY TOP -- before §1's build_config.sh --check
# imports the guard (every import appends a "module loaded" line), §3 imports again,
# and §5/§6 put ~20 live calls through. Measured 2026-10-26: capturing this at §7
# reported "grew 0 lines" for a run that had already generated 20+ calls, because §7
# itself is read-only. The baseline must precede ALL of the run's traffic.
BASE_LINES=$(wc -l < guard.log 2>/dev/null || echo 0)


# >>> SUDO-REFRESH-BEGIN (Q2b extracts and executes these lines verbatim) >>>
# Section 4's nginx config test and section 7's journal read both need root. When
# the sudo credential cache expires they degrade to an honest WARN -- but "honest
# WARN" meant every run after ~15 idle minutes printed two WARNs describing the
# OPERATOR'S SHELL STATE rather than the stack, and needed a manual password
# refresh plus a re-run. Measured 2026-11-02 on this box, same file, same stack:
#   cold cache  PASS=32  WARN=2  FAIL=1
#   warm cache  PASS=34  WARN=0  FAIL=0
# The two WARNs were pure credential noise. The FAIL was NOT: it was section 6's
# 300s probe timeout, which cleared on retry (all 16 cells passed, slowest 34.2s).
# Kept distinct on purpose -- conflating them is how a transient upstream stall
# gets blamed on the operator's shell, and vice versa.
#
# And one of the two WARNs was the expensive one: with the journal unreadable,
# every litellm-authored counter went dark. That is how 110 live 'guard: failure'
# lines stayed undiagnosed across runs -- including a cluster at 1801.5-1801.8s
# that looks like a retry ladder (timeout 600s x attempts) terminating with no
# response object at all. The exception type that names it lives in the journal,
# not in guard.log (a failure line carries no correlation id), and the read that
# would fetch it was cancelled at a password prompt.
#
# So refresh the cache once, here, before any section needs root. Four rules keep
# this from becoming worse than the problem it solves:
#   * 'sudo -n true' FIRST. A warm cache costs nothing and prints nothing, so the
#     common case stays silent -- and the second call site cannot double-prompt.
#   * Prompt ONLY when stdin is a TTY -- '[ -t 0 ]', deliberately not '[ -t 1 ]':
#     './myclaude_doctor.sh | tee log' has a piped stdout and a real terminal on
#     stdin, and that run should still be able to ask. Under cron, CI or a bare
#     pipe there is nobody to type, and a prompting sudo would HANG the health
#     check -- strictly worse than the WARN it replaces. No TTY: return silently
#     and let sections 4/7 emit their existing honest WARNs.
#   * A refused or mistyped password is NOT fatal. doctor has no 'set -e', and
#     sections 4/7 already separate "credentials expired" from "config broken" and
#     from "no events" -- the whole reason those branches exist. So a failed
#     refresh degrades to exactly the pre-v4.4 behaviour, never to a false PASS.
#   * It is a FUNCTION, called at two points, because sections 5 and 6 are each
#     bounded at 300s: a full run can outlive a short timestamp_timeout, and a
#     single top-of-run refresh would then leave section 7 blind anyway.
# Opt out (CI): -n / --no-prompt / --no-sudo, or MYCLAUDE_DOCTOR_NO_SUDO=1.
DOCTOR_NO_SUDO=0
# D-199: MEASURED real worst case 2880s (48 min) = 300+300+1200 + 180x6 keys.
# The earlier 3480s counted a COMMENT containing "timeout 600s". The arg loop
# had no --fast branch, so the flag was silently ignored and the full gate ran.
DOCTOR_FAST=0
DR_T0=$(date +%s)
for _ds_arg in "$@"; do
  case "$_ds_arg" in
    -n|--no-prompt|--no-sudo) DOCTOR_NO_SUDO=1 ;;
    --fast|--quick) DOCTOR_FAST=1; DOCTOR_NO_SUDO=1 ;;  # D-199: --fast needs no root
  esac
done
if [ "${MYCLAUDE_DOCTOR_NO_SUDO:-0}" = "1" ]; then DOCTOR_NO_SUDO=1; fi

sudo_refresh() {  # $1 = 'initial' for the first call (prints the preamble once)
  [ "$DOCTOR_NO_SUDO" -eq 0 ] || return 0
  command -v sudo >/dev/null 2>&1 || return 0
  if sudo -n true 2>/dev/null; then
    return 0                        # warm: silent, no cost
  fi
  # D-199: sudo writes its prompt to STDERR. Under DO="$( ... 2>&1 )" stderr is
  # a pipe while stdin is still the tty, so the old stdin-only test prompted
  # INVISIBLY and the run appeared to hang. Both streams must be interactive.
  # `./doctor | tee log` keeps stderr on the terminal and still prompts.
  { [ -t 0 ] && [ -t 2 ]; } || return 0
  if [ "${1:-}" = "initial" ]; then
    echo "sudo credentials are needed by section 4 (nginx config test) and section 7 (journal)."
    echo "  [sudo] refreshing now; you may be asked for your password once per sudo timeout."
  else
    echo "  [sudo] cache expired mid-run (the live probes can outlive the sudo timeout);"
    echo "         refreshing again so section 7 can read the journal."
  fi
  if sudo -v; then
    echo "  [sudo] refreshed -- sections 4 and 7 will report real results, not WARNs."
  else
    echo "  [sudo] NOT refreshed (refused, or no attempt left)."
    echo "         section 4 will report nginx -t UNVERIFIED and section 7 will report"
    echo "         the journal UNREADABLE. Both are honest WARNs, never silent PASSes."
  fi
  return 0
}
sudo_refresh initial
# <<< SUDO-REFRESH-END <<<


echo "═══════════ 1. CONFIG VALIDATION (read-only) ═══════════"
if ./build_config.sh --check >/tmp/bc.log 2>&1; then
  ok "config.yaml valid ($(grep -o '[0-9]* deployments' /tmp/bc.log | head -1))"
  grep -q "callbacks are CustomLogger INSTANCES" /tmp/bc.log \
    && ok "assertion 6 (instance-registration tripwire) active" \
    || warn "assertion-6 wording absent — build_config.sh predates v3.1"
else
  bad "config.yaml INVALID"; sed 's/^/     /' /tmp/bc.log | tail -20
fi

RETIRE_OUT=$(python3 - <<'PY'
import sys, yaml
RETIRED = {
    "nvidia/nemotron-3-super-120b-a12b","nvidia/nemotron-3.5-super-120b-a12b",
    "nvidia/nemotron-4-340b-instruct","nvidia/nemotron-nano-3-30b-a3b",
    "nvidia/llama-3.1-nemotron-ultra-253b-v1","microsoft/phi-3-vision-128k-instruct",
    "meta/llama-3.2-90b-vision-instruct","meta/llama-3.2-11b-vision-instruct",
}
try:
    cfg = yaml.safe_load(open("config.yaml", encoding="utf-8"))
except Exception as e:
    print(f"PARSE_ERROR {e}"); sys.exit(2)
hits = []
for m in (cfg or {}).get("model_list") or []:
    mid = str((m.get("litellm_params") or {}).get("model","")).replace("nvidia_nim/","")
    if mid in RETIRED:
        hits.append(f"{m.get('model_name')} -> {mid}")
print("\n".join(hits))
PY
)
if [ -z "$RETIRE_OUT" ]; then
  ok "no retired-model deployments in config.yaml (YAML-checked, comments ignored)"
else
  bad "retired models present in live deployments:"; echo "$RETIRE_OUT" | sed 's/^/     ❌ /'
fi

grep -q '20240620' models/*.yaml 2>/dev/null && bad "stale vision alias 20240620 present" \
                                              || ok "vision alias unified"
if [ -d gateway ] || [ -f backend_router.py ]; then
  warn "dead gateway code present again — attic it (crashes on import, pins retired models)"
else
  ok "no dead gateway/backend_router code on the live path"
fi

echo "═══════════ 2. ENV FILE ═══════════"
if [ ! -f .env ]; then
  bad ".env missing"
else
  if grep -q $'\r' .env 2>/dev/null; then
    bad ".env has CRLF line endings — bash 'source' silently drops EVERY var. Fix: sed -i 's/\\r\$//' .env"
  else
    ok ".env is LF-clean"
  fi
  PERM=$(stat -c '%a' .env 2>/dev/null)
  [ "$PERM" = "600" ] && ok ".env perms 600" || warn ".env perms $PERM — chmod 600 .env"
  # D-148: the key count is DERIVED, never typed. This section hardcoded six
  # while utils/verify.sh already derives N (D-132) -- two writers of one fact,
  # and doctor is the LAUNCH GATE: a legitimate 1-key install was failed here
  # with "only 1/6 keys parsed". MEASURED: a typed range(1,7) reports 5 missing
  # on a 1-key .env; a derived count reports 0. utils/keys.sh owns the count
  # and asserts CONTIGUITY, so doctor asks it instead of typing a number.
  # An unusable count is a FAIL, never a "?" inside an ok call (D-147).
  NEXP=$(bash utils/keys.sh count 2>/dev/null || true)
  ENVCHK=$(python3 - "$NEXP" <<'PYENV'
import json, sys
raw = open(".env","rb").read().decode("utf-8-sig","replace").replace("\r\n","\n").replace("\r","\n")
env={}
for line in raw.splitlines():
    line=line.strip()
    if line and not line.startswith("#") and "=" in line:
        k,v=line.split("=",1); env[k.strip()]=v.strip().strip('"').strip("'")
try:
    n=int(sys.argv[1])
except (ValueError, IndexError):
    n=0
missing=[f"NVIDIA_API_KEY_{i}" for i in range(1,n+1) if not env.get(f"NVIDIA_API_KEY_{i}")]
if not env.get("LITELLM_MASTER_KEY"): missing.append("LITELLM_MASTER_KEY")
print(json.dumps({"missing":missing,
                  "n_keys":sum(1 for k in env if k.startswith("NVIDIA_API_KEY_")),
                  "n_expected":n,
                  "master_len":len(env.get("LITELLM_MASTER_KEY",""))}))
PYENV
)
  MISS=$(echo "$ENVCHK" | python3 -c "import json,sys;print(','.join(json.load(sys.stdin)['missing']))")
  NK=$(echo "$ENVCHK"   | python3 -c "import json,sys;print(json.load(sys.stdin)['n_keys'])")
  NE=$(echo "$ENVCHK"   | python3 -c "import json,sys;print(json.load(sys.stdin)['n_expected'])")
  ML=$(echo "$ENVCHK"   | python3 -c "import json,sys;print(json.load(sys.stdin)['master_len'])")
  case "$NE" in
    ''|*[!0-9]*|0)
      bad "NVIDIA key count not usable from .env (absent, non-contiguous, or keys.sh failed) -- cannot assert a key surface" ;;
    *)
      [ -z "$MISS" ] && ok "all $NE NVIDIA keys + master present (master ${ML} chars)" || bad "env missing: $MISS"
      [ "$NK" = "$NE" ] && ok "$NE API keys parsed (derived, contiguous)" || bad "parsed $NK keys, expected $NE (derived)"
      ;;
  esac
fi
[ -f tests/env.sh ] && ok "tests/env.sh present (source before manual curls)" \
                    || warn "tests/env.sh missing — manual \$LITELLM_MASTER_KEY sends an empty key"

echo "═══════════ 3. DEPS / MODULES / CALLBACK SHAPE ═══════════"
python3 -c "import psutil,PIL,yaml,litellm" 2>/dev/null \
  && ok "deps import (psutil/Pillow/pyyaml/litellm)" \
  || bad "missing dep: pip install psutil Pillow pyyaml 'litellm[proxy]'"

# ONE stable token line. Semantics now match the installed loader:
#   BAD=bare-class(...)  -> proxy crash-loops at boot (ValueError)
#   BAD=loose-fn(...)    -> BUG A: non-stream 400/500
#   INST=ConcurrencyGuard + MISS=none + BASE=CustomLogger -> ✅
# D-148: a doctor import is NOT a proxy generation. MEASURED: this import
# appended 'module loaded ... acquire=120s max_hold=1200s' naming the REPO
# guard.log, which starts a false generation for guard_forensics and is why
# ACQUIRE=258 has no clean p95. build_config.sh already does this (D-118).
# stderr still emits every line, so the 2-handler assertion still holds.
SHAPE=$(MYCLAUDE_GUARD_LOG=/dev/null python3 - <<'PY'
import importlib, sys
try:
    import concurrency_guard as g
except Exception as e:
    print(f"IMPORT_FAIL {e}"); sys.exit(0)
import yaml
cfg = yaml.safe_load(open("config.yaml", encoding="utf-8")) or {}
cb = ((cfg.get("litellm_settings") or {}).get("callbacks")) or []
bad=[]
for dot in cb:
    m,_,a = str(dot).rpartition(".")
    if m != "concurrency_guard": continue
    try: obj = getattr(importlib.import_module(m), a)
    except Exception: bad.append(f"{dot}?unresolvable"); continue
    if isinstance(obj, type):
        bad.append(f"{dot}=bare-class(loader-rejects)"); continue
    if callable(obj) and not hasattr(obj, "async_post_call_success_hook"):
        bad.append(f"{dot}=loose-fn(BUG-A)"); continue
    try:
        from litellm.integrations.custom_logger import CustomLogger
        if not isinstance(obj, CustomLogger):
            bad.append(f"{dot}={type(obj).__name__}!CustomLogger")
    except ImportError:
        pass
inst = getattr(g,'proxy_handler_instance',None)
# F-28: the old probe hardcoded six async hook names and tested each for membership
# on the instance object.  Two defects: (a) six of the guard's eight REQUIRED_HOOKS,
# so a guard missing log_success_event / log_failure_event -- the NON-ASYNC release
# paths -- still printed MISS=none; (b) membership on the instance is satisfied by
# anything the CustomLogger BASE class defines, and it defines both sync log_*_event
# names, so those two were tautological even if ConcurrencyGuard never overrode them.
# That is the failure the guard's own comment warns about ("a guard rail that cannot
# fail is decoration"), which is why it ships hook_provenance(): it walks the MRO
# __dict__s, so a base-class definition reports the base's name and is caught here.
# Read the guard's declared surface instead of a list that has already drifted 6-vs-8.
need = list(getattr(g, 'REQUIRED_HOOKS', ()) or ())
have_prov = hasattr(g, 'hook_provenance')
prov = g.hook_provenance() if (inst is not None and have_prov) else {}
if not have_prov:
    miss = ['hook_provenance-absent(guard-predates-MRO-walk)']
elif not need:
    miss = ['REQUIRED_HOOKS-absent(guard-predates-declared-surface)']
else:
    miss = [n for n in need if prov.get(n, 'MISSING') != 'ConcurrencyGuard']
kind = 'ABSENT' if inst is None else type(inst).__name__
print(f"OK N={len(need)} H={len(g.logger.handlers)} "
      f"BASE={'CustomLogger' if getattr(g,'HAS_CUSTOM_LOGGER',False) else 'shim'} "
      f"INST={kind} BAD={','.join(bad) or 'none'} MISS={','.join(miss) or 'none'}")
PY
)
NREQ=$(printf '%s' "$SHAPE" | sed -n 's/.*N=\([0-9]*\).*/\1/p')
case "$SHAPE" in
  IMPORT_FAIL*) bad "concurrency_guard not importable: ${SHAPE#IMPORT_FAIL } (PYTHONPATH drop-in?)" ;;
  OK*)
    [[ "$SHAPE" == *"H=2"* ]]               && ok "guard logger has 2 handlers (guard.log written)" \
                                             || bad "guard handlers != 2 -> guard.log never written"
    [[ "$SHAPE" == *"BASE=CustomLogger"* ]] && ok "guard subclasses litellm CustomLogger" \
                                             || bad "guard on shim base — litellm not importable at guard import time"
    [[ "$SHAPE" == *"INST=ConcurrencyGuard"* ]] && ok "module-level proxy_handler_instance present" \
                                             || bad "proxy_handler_instance ABSENT — this LiteLLM rejects bare classes at boot"
    if [[ "$SHAPE" == *"BAD=none"* ]]; then ok "all concurrency_guard callbacks are CustomLogger INSTANCES (loader-accepted shape)"
    else BADD=$(printf '%s' "$SHAPE" | sed -n 's/.*BAD=\([^ ]*\).*/\1/p')
         bad "rejected callback shape(s): $BADD — bare class = boot ValueError crash-loop; loose fn = non-stream 400/500. config_base.yaml must use \"concurrency_guard.proxy_handler_instance\""
    fi
    if [[ "$SHAPE" == *"MISS=none"* ]]; then
      if [ -n "$NREQ" ]; then
        ok "guard instance exposes the full surface: all $NREQ REQUIRED_HOOKS owned by ConcurrencyGuard, not inherited"
      else
        bad "hook count NOT DERIVED from the SHAPE probe -- cannot claim a full surface (probe drifted?)"
      fi
    else MISS=$(printf '%s' "$SHAPE" | sed -n 's/.*MISS=\([^ ]*\).*/\1/p')
         bad "guard hook surface incomplete (owner != ConcurrencyGuard): $MISS"
    fi
    ;;
  *) bad "guard shape probe returned unexpected output: $SHAPE" ;;
esac

echo "═══════════ 4. SERVICES + CONFIG DRIFT + WORKER COUNT ═══════════"
systemctl is-active --quiet myclaude && ok "myclaude.service active" || bad "myclaude.service inactive"
systemctl is-active --quiet nginx    && ok "nginx.service active"    || bad "nginx inactive"
# nginx -t needs root only to open the error log; the sudo credential cache can
# expire mid-session. The old form tried `sudo -n nginx -t || nginx -t` and sent
# both to /dev/null -- but bare `nginx -t` as non-root ALSO fails (error log /
# pid permissions), so an AUTH expiry was indistinguishable from a BROKEN CONFIG
# and false-FAILed a provably healthy stack (manual nginx -t passed, nginx was
# serving, all 16 section-6 cells returned HTTP 200 through it). Separate the two
# failure modes, and never discard nginx's own output.
if sudo -n nginx -t >/tmp/mc_nginx_t.log 2>&1; then
  ok "nginx config syntax valid"
elif grep -qiE "a password is required|a terminal is required|no askpass|sudo:" /tmp/mc_nginx_t.log; then
    # D-201: no-sudo mode does not warn about privilege it never asked for.
    # MEASURED: --fast gave WARN=2 before `sudo -v` and WARN=1 after. The
    # journal note removed one ambient dependency; this sudo -n call was the
    # other. A structural mode must return the same verdict either way.
    if [ "$DOCTOR_NO_SUDO" = 1 ]; then
      note "nginx -t not run (no-sudo mode) -- syntax not measured"
    else
  warn "nginx -t NOT verified this pass: sudo credentials expired (run 'sudo -v', then re-run doctor)"
    fi
else
  bad "nginx -t FAILED:"; sed 's/^/     /' /tmp/mc_nginx_t.log | tail -6
fi
LP=$(cat .litellm_port 2>/dev/null); NP=$(cat .nginx_port 2>/dev/null)
[ -n "$LP" ] && ok "litellm port=$LP" || bad ".litellm_port missing"
[ -n "$NP" ] && ok "nginx port=$NP"   || bad ".nginx_port missing (claude cannot connect)"
(sudo -n systemctl show myclaude -p Environment 2>/dev/null || systemctl show myclaude -p Environment 2>/dev/null) \
  | grep -q "PYTHONPATH" && ok "systemd drop-in PYTHONPATH present" \
                         || warn "no PYTHONPATH in unit env — run ./myclaude.sh start once"

# Guard state is process-local => more workers => real cap = 16 x N => 16-wall returns.
# UNIT-PORT INTEGRITY. Two distinct failure modes, two checks, deliberately
# separated -- conflating them is what made the previous version of this block
# false-FAIL a healthy sed-managed system.
#
#  (1) UNMANAGED UNITS. Any unit that myclaude.sh never rewrites -- the user
#      manager, /etc/systemd/user, vendor dirs -- pointing at OUR config.yaml
#      with a literal --port. This is exactly what litellm-myclaude.service did
#      (Aug 9, Restart=always, RestartSec=5, Linger=yes): a second full proxy on
#      the same config, doubling the guard cap past NVIDIA's 16-worker wall,
#      invisible for five sessions because the old section 4 inspected only the
#      SYSTEM unit. Hard FAIL: nothing regenerates those files, so a literal
#      port there is a static port.
#      The masked unit is a symlink to /dev/null, so [ -f ] is false for it and
#      this loop skips it by construction -- the mask and the check agree.
#
#  (2) MANAGED-UNIT DRIFT. The system unit's EFFECTIVE port versus .litellm_port.
#      Read from `systemctl show -p ExecStart`, which reports argv AFTER systemd
#      substitution, so this single check is correct under BOTH architectures:
#      the sed form (unit carries a literal number rewritten each start) and the
#      drop-in form (unit carries ${MYCLAUDE_LITELLM_PORT}). It catches the real
#      failure -- sed anchors silently failing to match after a hand-edit or a
#      re-render -- which is the only reason the sed architecture is watchable
#      at all. With this check in place, converting the unit to the variable
#      form buys nothing that is not already monitored.
PINNED=""
for U in "$HOME/.config/systemd/user/"*.service \
         /etc/systemd/user/*.service /usr/lib/systemd/user/*.service; do
  [ -f "$U" ] || continue
  grep -q "myclaude/config.yaml" "$U" 2>/dev/null || continue
  if grep -qE -- '--port[= ][0-9]+' "$U" 2>/dev/null; then
    PINNED="$PINNED $U"
  fi
done
if [ -n "$PINNED" ]; then
  bad "unmanaged unit(s) pin our config.yaml to a literal port:$PINNED"
  echo "     -> fix per unit: systemctl --user disable --now <name>; rm the file; then mask it."
else
  ok "no unmanaged (user/vendor) unit pins our config.yaml to a literal port"
fi
EFF=$(systemctl show myclaude -p ExecStart --no-pager 2>/dev/null \
      | grep -oE -- '--port[= ][0-9]+' | grep -oE '[0-9]+' | head -1)
SAVED_LP=$(cat .litellm_port 2>/dev/null || echo "")
if [ -z "$EFF" ]; then
  warn "could not read the unit's effective --port (unit not loaded?)"
elif [ -z "$SAVED_LP" ]; then
  warn ".litellm_port missing -- run 'myclaude' once"
elif [ "$EFF" = "$SAVED_LP" ]; then
  ok "unit port $EFF == .litellm_port (dynamic allocation is reaching the unit)"
else
  bad "unit port $EFF != .litellm_port $SAVED_LP -- myclaude.sh sed anchors failed"
  echo "     -> fix: myclaude stop && myclaude   (rebuilds the unit's port from get_free_port)"
fi

# (3) UNIT-ENV PORT DRIFT (X26).  myclaude.sh maintains THREE port sources: the
#     ExecStart --port (sed-rewritten each start), .litellm_port (the state file
#     'claude' reads), AND Environment="PORT=..." (a SECOND sed in myclaude.sh).
#     Checks (1)/(2) above cover the first two.  This covers the third, which
#     nothing else reads: if the second sed silently fails to match (a hand-edit, a
#     re-render, an anchor drift), $PORT in the unit env goes stale while --port
#     stays current, and anything reading $PORT from the unit env gets a dead port.
#     Measured 2026-11-01: all three agreed at 56846, so this is a regression guard,
#     not a live defect.  SEPARATE block on purpose -- the header above warns that
#     conflating the failure modes false-FAILed a healthy sed-managed system once.
UNIT_PORT=$(systemctl show myclaude -p Environment --value 2>/dev/null \
            | tr ' ' '\n' | sed -n 's/^PORT=//p' | head -1)
if [ -z "$UNIT_PORT" ]; then
  warn "no PORT= in the unit env (EnvironmentFile-only install? myclaude.sh's second sed never ran)"
elif [ -z "$EFF" ]; then
  : # effective --port already reported missing above; do not double-report
elif [ "$UNIT_PORT" = "$EFF" ]; then
  ok "unit env PORT=$UNIT_PORT == effective --port $EFF (myclaude.sh's second sed landed)"
else
  bad "unit env PORT=$UNIT_PORT != effective --port $EFF -- myclaude.sh's Environment=\"PORT=\" sed failed; anything reading \$PORT from the unit gets a stale port"
  echo "     -> fix: myclaude stop && myclaude   (re-renders both sed anchors)"
fi

NW=$(grep -oE -- '--num[_-]workers[= ][0-9]+' /etc/systemd/system/myclaude.service 2>/dev/null | grep -oE '[0-9]+$' | head -1)
NW=${NW:-1}
# HR-15: pgrep -c PRINTS 0 and EXITS 1 on no match, so `|| echo 0` appended a
# SECOND zero -> "0\n0" -> `[: 0 0: integer expected` and a FALSE FAIL whenever
# the proxy is down (MEASURED 04:55). Keep pgrep's own count; sanitise to one int.
LWC=$(pgrep -fc 'litellm --config' 2>/dev/null || true)
case "$LWC" in ''|*[!0-9]*) LWC=0 ;; esac
if [ "${NW:-1}" -le 1 ] && [ "${LWC:-0}" -le 1 ]; then
  ok "single LiteLLM process (guard state is process-local; cap really is 16/key)"
else
  bad "num_workers=$NW, litellm procs=$LWC -> effective cap is 16 x N; remove --num_workers / kill orphans"
fi

CUR=$(sha256sum config.yaml 2>/dev/null | awk '{print $1}')
SAVED=$(cat .config_sha 2>/dev/null || echo "")
if [ -z "$SAVED" ]; then warn "no .config_sha — run ./myclaude.sh start to stamp it"
elif [ "$CUR" = "$SAVED" ]; then ok "config.yaml matches the exact bytes LiteLLM booted with (${CUR:0:12})"
else warn "config.yaml CHANGED since last start (${SAVED:0:8} → ${CUR:0:8}) — ./myclaude.sh restart"
fi

if [ "$DOCTOR_FAST" = 0 ]; then
echo "═══════════ 5. LIVE ENDPOINTS (ladder probe, HARD-BOUNDED) ═══════════"
if [ ! -f tests/probe_live_endpoints.py ]; then
  bad "tests/probe_live_endpoints.py missing"
else
  timeout 300 python3 tests/probe_live_endpoints.py --key 1 >/tmp/ple.log 2>&1
  case $? in
    0)   ok "every model in config.yaml answers a live POST in >=1 shape"; grep -E '^ *✅' /tmp/ple.log | sed 's/^/     /' | head -6 ;;
    124) bad "probe exceeded 300s and was KILLED — NVIDIA stalling; re-run --key 2" ;;
    *)   bad "dead/unreachable endpoints:"; grep '❌' /tmp/ple.log | sed 's/^/     /' | head -12 ;;
  esac
fi

echo "═══════════ 6. ANTHROPIC PATH (/v1/messages — what Claude Code speaks) ═══════════"
if [ ! -f tests/diag_paths.py ]; then
  bad "tests/diag_paths.py missing — /v1/messages has NEVER been verified"
else
  timeout 300 python3 tests/diag_paths.py >/tmp/dp.log 2>&1
  case $? in
    0) ok "/v1/messages + /v1/chat/completions healthy (stream AND non-stream)"
       grep -E '^ *(✅|❌) (msgs|chat)/' /tmp/dp.log | sed 's/^/     /' ;;
    124) bad "probe exceeded 300s and was KILLED — full bodies:"
         sed -n '/FULL RESPONSE BODY/,/└/p' /tmp/dp.log | head -30 | sed 's/^/     /' ;;
    *)   bad "path NOT fully confirmed — full bodies:"
         sed -n '/FULL RESPONSE BODY/,/└/p' /tmp/dp.log | head -40 | sed 's/^/     /'
         grep -E '^ *(✅|❌) (msgs|chat)/' /tmp/dp.log | sed 's/^/     /'
         grep -q 'async_post_call_success_hook' /tmp/dp.log \
           && echo "     🎯 ATTR ERROR STILL PRESENT — the RUNNING process is not on the instance registration" ;;
  esac
fi

# D-199: the outage probe MUST precede its consumer. It sat at 10b while 6b
# read VISION_OUTAGE ~260 lines earlier, so the flag was always 0 at the point
# of use and a provider outage was reported as a routing regression.
echo "═══════════ 5b. VISION: UPSTREAM OUTAGE vs OUR ROUTING ═══════════"
# MEASURED: BOTH vision models return the SAME 'content safety screening is
# temporarily unavailable' DIRECT from NVIDIA, bypassing MyClaude. Reporting
# that as 'an image reached a text-only deployment' names the wrong cause and
# blocks launch on something the operator cannot fix. Probe the provider first.
VISION_OUTAGE=0
VO=$(python3 - <<'PYVO'
import json,re,urllib.request,urllib.error
key=""
for l in open(".env",encoding="utf-8"):
    m=re.match(r'^NVIDIA_API_KEY_1=(.+)$',l.strip())
    if m: key=m.group(1).strip().strip('"').strip("'"); break
if not key:
    print("UNKNOWN no-key"); raise SystemExit(0)
png="iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
ok=down=n=0
for m in ("nvidia/nemotron-3-nano-omni-30b-a3b-reasoning","nvidia/nemotron-3.5-super-vl-120b-a12b"):
    b={"model":m,"max_tokens":32,"messages":[{"role":"user","content":[
      {"type":"text","text":"colour?"},
      {"type":"image_url","image_url":{"url":"data:image/png;base64,"+png}}]}]}
    r=urllib.request.Request("https://integrate.api.nvidia.com/v1/chat/completions",
      data=json.dumps(b).encode(),headers={"Authorization":"Bearer "+key,"Content-Type":"application/json"})
    n+=1
    try:
        with urllib.request.urlopen(r,timeout=150) as x: x.read(); ok+=1
    except urllib.error.HTTPError as e:
        if "safety screening" in e.read().decode(): down+=1
    except Exception: pass
print("OK %d/%d" % (ok,n) if ok else ("OUTAGE %d/%d" % (down,n) if down==n else "PARTIAL %d/%d" % (ok,n)))
PYVO
)
case "$VO" in
  OK*)      ok "upstream vision answering (${VO#OK }) -- any edge failure below is OURS" ;;
  OUTAGE*)  VISION_OUTAGE=1
            warn "UPSTREAM VISION OUTAGE (${VO#OUTAGE } safety-503 direct from NVIDIA) -- not a MyClaude defect"
            echo "     -> §6b and §11 failures below are CONSISTENT with this outage."
            echo "        Nothing in config_base.yaml can fix a provider-side 503." ;;
  PARTIAL*) bad "upstream vision PARTIAL (${VO#PARTIAL }) -- routing must reach the working one" ;;
  *)        warn "upstream vision probe inconclusive: $VO" ;;
esac

echo "═══════════ 6b. VISION ROUTING DETERMINISM (unguessable-number gate) ═══════════"
# Why this is a GATE and not a probe: the Claude-Code aliases span a pool that is
# half text-only (6 ultra + 6 super-vl per alias). An image landing on a text-only
# deployment gets a NON-RETRYABLE 400. The vision-first fallback chain makes that
# deterministic, and this proves it with a FRESH RANDOM 6-DIGIT NUMBER rendered
# per call -- a colour question can pass on a guess, a number cannot.
if [ ! -f tests/probe_vision_routing.py ]; then
  warn "tests/probe_vision_routing.py missing — vision routing UNVERIFIED"
else
  timeout 1200 ./venv/bin/python tests/probe_vision_routing.py --trials 4 \
    --aliases claude-sonnet-5 claude-haiku-5 claude-3-5-sonnet-20241022-vision \
    >/tmp/vr.log 2>&1
  case $? in
    0)   ok "vision routing deterministic on every probed alias (4 trials each)"
         grep -E 'required|GATE:' /tmp/vr.log | sed 's/^/     /' ;;
    124) if [ "${VISION_OUTAGE:-0}" = 1 ]; then
           warn "vision gate timed out during the provider outage above"
         else
           bad "vision gate exceeded 1200s and was KILLED — upstream stalling"
         fi
         tail -12 /tmp/vr.log | sed 's/^/     /' ;;
    *)   if [ "${VISION_OUTAGE:-0}" = 1 ]; then
           warn "vision gate failed CONSISTENT with the provider outage above (not a routing verdict)"
         else
           bad "VISION ROUTING REGRESSED — an image reached a text-only deployment"
         fi
         tail -20 /tmp/vr.log | sed 's/^/     /' ;;
  esac
fi

else
  note "sections 5. 6. 5b. 6b. skipped (--fast)"
fi

echo "═══════════ 7. GUARD VISIBILITY (guard.log / litellm.log / journal) ═══════════"
# PER-SOURCE AUTHORITY -- forced by measurement on 2026-10-26, not by taste.
# The guard's logger has TWO handlers by design:
#   FileHandler           -> guard.log     (durable, complete)
#   StreamHandler(stderr) -> journald      (partial, rolling copy)
# So every GUARD-authored event exists in BOTH sources, but the journal only holds
# the last N lines. Counting guard.log + journal together DOUBLE-COUNTS recent
# events and UNDER-counts old ones: the doctor printed guard-failures=268 while
# guard.log holds 251 and the journal 19 -- the same 19 events, twice. Rule:
#   guard-authored patterns  -> count guard.log ONLY (fallback litellm.log)
#   litellm-authored patterns -> count the journal ONLY
#   never sum the SAME pattern across sources.
# Existence checks MAY union (a line missing from one sink is not a missing
# event), but every NUMBER comes from exactly one named source.
gl_count() {  # guard-authored event count. guard.log is the authority when present.
    local pat="$1" f=guard.log
    [ -f "$f" ] || f=litellm.log
    [ -f "$f" ] || { echo 0; return; }
    grep -aciE -e "$pat" "$f" </dev/null 2>/dev/null || true
}
gl_lines() {  # the matching lines themselves, FILE ORDER (= chronological), no sort.
    local pat="$1" f=guard.log
    [ -f "$f" ] || f=litellm.log
    [ -f "$f" ] || return 0
    grep -ahiE -e "$pat" "$f" </dev/null 2>/dev/null || true
}
# D-202: the DISPLAY side of the same union guard_grep uses. MEASURED: after
# rotation the live log held 0 load lines, so the WIRED row printed its verdict
# with NO evidence line, beside a stderr line naming log=/dev/null max_hold=1200
# -- this DOCTOR's own import. The caller filters that out; counts are untouched.
gl_lines_all() {
  # HR-16: CHRONOLOGICAL order. guard.log.N is OLDER than guard.log.1, and
  # guard.log is the newest of all. The old body printed guard.log FIRST and
  # then the archives ascending, so `tail -1` returned the OLDEST rotated line
  # (MEASURED 04:55: a 10:02:46 cap=14 line presented as the newest witness).
  local pat="$1" _g
  for _g in $(ls -1 guard.log.[0-9]* 2>/dev/null | sort -t. -k3 -rn); do
    [ -f "$_g" ] || continue
    case "$_g" in
      *.gz) zcat -- "$_g" 2>/dev/null | grep -ahiE -e "$pat" ;;
      *)    grep -ahiE -e "$pat" "$_g" </dev/null 2>/dev/null ;;
    esac
  done
  gl_lines "$pat"
}
# D-203: identity, not path. MEASURED: the displayed line carried the COMPILED
# DEFAULTS 120/1200 while the unit announces 258/2400, and it named the repo
# guard.log -- a BARE IMPORT, not the proxy. Filtering log=/dev/null removed one
# foreign class and left this one. Select by AGREEMENT with the running unit,
# the same four-witness rule dropin_apply.sh uses. Both fallbacks say so.
proxy_load_line() {
    local _ue _uc _ua _uh _all _m
    _ue="$(systemctl show myclaude -p Environment --value 2>/dev/null | tr ' ' '\n')"
    _uc="$(printf '%s\n' "$_ue" | sed -n 's/^MYCLAUDE_MAX_INFLIGHT=//p' | head -1)"
    _ua="$(printf '%s\n' "$_ue" | sed -n 's/^MYCLAUDE_ACQUIRE_TIMEOUT=//p' | head -1)"
    _uh="$(printf '%s\n' "$_ue" | sed -n 's/^MYCLAUDE_MAX_HOLD=//p' | head -1)"
    _all="$(gl_lines_all "guard: module loaded" | grep -av 'log=/dev/null')"
    [ -n "$_all" ] || return 0
    if [ -n "$_uc" ] && [ -n "$_ua" ] && [ -n "$_uh" ]; then
      _m="$(printf '%s\n' "$_all" | grep -aF "cap=$_uc acquire_timeout=${_ua}s max_hold=${_uh}s" | tail -1)"
      if [ -n "$_m" ]; then
        # D-232: caps agreement is NOT generation identity. v2.8 and v2.9 share
        # cap=16 acq=258 hold=2400, AND `sort -u` puts a line starting with '\'
        # (0x5C) AFTER one starting with '[' (0x5B) -- so escaped NUL padding
        # glued to an OLD record sorted LAST and was displayed as "the" witness.
        # Keep only real records, scope to the RUNNING _VERSION, and LABEL a
        # fallback so a previous generation can never masquerade as current.
        local _rv _scoped _cur
        _rv="$(sed -n 's/^_VERSION = "\(.*\)"$/\1/p' concurrency_guard.py 2>/dev/null | head -1)"
        _scoped="$(printf '%s\n' "$_m" | grep -a '^\[guard\] ')"
        [ -n "$_scoped" ] || _scoped="$_m"
        if [ -n "$_rv" ]; then
          _cur="$(printf '%s\n' "$_scoped" | grep -aF "ver=$_rv" | tail -1)"
          if [ -n "$_cur" ]; then printf '%s\n' "$_cur"; return 0; fi
          printf '%s   [PREVIOUS generation -- running ver=%s absent from this log]\n' \
            "$(printf '%s\n' "$_scoped" | tail -1)" "$_rv"
          return 0
        fi
        printf '%s\n' "$_scoped"; return 0
      fi
      printf '%s   [DISAGREES with unit env cap=%s acq=%s hold=%s]\n' \
        "$(printf '%s\n' "$_all" | tail -1)" "$_uc" "$_ua" "$_uh"
      return 0
    fi
    printf '%s   [unit env UNREADABLE -- caps unverified]\n' "$(printf '%s\n' "$_all" | tail -1)"
}
# Journal readability must be DETECTED, not assumed. sudo -n never prompts -- it
# fails fast, its error goes to stderr, and '2>/dev/null' would turn "not allowed
# to look" into a silent zero. That is the exact trap the nginx check had, and the
# KB flagged it for journalctl inside $( ): an expired cache must never masquerade
# as "no events".
# F-35: re-touch the cache here. Sections 5 and 6 are each bounded at 300s, so a
# full run can outlive a short sudo timestamp_timeout and leave this probe blind even
# though the top-of-run refresh succeeded. Silent when warm (see the refresh helper).
sudo_refresh
JLINES=$(sudo -n journalctl -u myclaude --no-pager -n 2000 </dev/null 2>/dev/null | wc -l)
if [ "${JLINES:-0}" -gt 0 ]; then JOK=1; else JOK=0; fi
jc_count() {  # litellm-authored event count, journal only. Unreadable -> empty string.
    local pat="$1"
    [ "$JOK" -eq 1 ] || { echo ""; return; }
    sudo -n journalctl -u myclaude --no-pager -n 2000 </dev/null 2>/dev/null \
      | grep -aciE -e "$pat" || true
}
guard_grep() {  # EXISTENCE union across sinks. Never use its output as a count.
    local pat="$1"
    { [ -f guard.log ]   && grep -ahiE -e "$pat" guard.log   </dev/null 2>/dev/null
      [ -f litellm.log ] && grep -ahiE -e "$pat" litellm.log </dev/null 2>/dev/null
      # D-201: EXISTENCE may union the archives; COUNTS may not. 'module loaded'
      # is emitted ONCE per process, so after rotation it lives only in guard.log.N.
      # MEASURED: live=0, guard.log.1=5, litellm.log absent, journal window scrolled
      # past it -- and this union declared a demonstrably live guard DEAD. gl_count
      # is deliberately untouched: every NUMBER still comes from one named source.
      for _rg in guard.log.[0-9]*; do
        [ -f "$_rg" ] || continue
        case "$_rg" in
          *.gz) zcat -- "$_rg" 2>/dev/null | grep -ahiE -e "$pat" ;;
          *)    grep -ahiE -e "$pat" "$_rg" </dev/null 2>/dev/null ;;
        esac
      done
      if [ "$JOK" -eq 1 ]; then sudo -n journalctl -u myclaude --no-pager -n 2000 </dev/null 2>/dev/null | grep -aiE -e "$pat"; fi
      true; } | sort -u
}

[ -f guard.log ] && ok "guard.log exists ($(wc -l < guard.log) lines)" \
                 || bad "guard.log absent -> guard module was NEVER imported by the proxy process"
WIRED=$(guard_grep "guard: module loaded")
[ -n "$WIRED" ] && { ok "guard WIRED in the proxy process"
      # DISPLAY must be CHRONOLOGICAL. sort -u makes '23:13:02' the maximum of a
      # text sort, so §7 had been printing an Oct-25 23:13 line as "the latest"
      # while the newest was Oct-26 07:29 -- measured against ground truth this
      # session. Tail the FILE, then filter; never sort-then-tail a timestamp.
      proxy_load_line | sed 's/^/     /'; } \
               || bad "no 'module loaded' — callbacks dead. Check PYTHONPATH drop-in + journal"
SINGLE=$(guard_grep "proxy_handler_instance")
[ -n "$SINGLE" ] && ok "singleton instance referenced in logs" \
                 || ok "guard silent on the singleton path (correct: it names the instance only when misconfigured)"
ENGAGED=$(guard_grep "guard: (new bucket|new key=|sweeper started)")
[ -n "$ENGAGED" ] && { ok "guard ENGAGED (buckets/sweeper logged)"
      gl_lines "guard: (new bucket|new key=|sweeper started)" | tail -8 | sed 's/^/     /'; } \
                || warn "guard wired but no bucket lines yet — normal before traffic; run tests/probe_proxy.py"

DRIFT=$(gl_count "got non-dict data")
[ "$DRIFT" -eq 0 ] && ok "no signature-drift errors (guard is genuinely acquiring slots)" \
                   || bad "$DRIFT signature-drift line(s) — LiteLLM hook dispatch shape changed; concurrency_guard._drift() fired: the hook received a non-dict data argument, so the guard ACQUIRED NO SLOT and the per-bucket cap is NOT APPLIED for those calls -- they proceed UNCAPPED toward NVIDIA's 16-worker wall. Not cosmetic, not telemetry. (v4.1 called this "guard INERT" and was right; v4.2 weakened the wording after reading the log instead of the emitter -- reverted here, F-21 resolved by reading concurrency_guard.py.)"
QT=$(gl_count "guard: queue timeout")
RC=$(gl_count "SWEeper reclaiming")
PCF=$(gl_count "post_call_failure released")
FL=$(gl_count "guard: failure")
# 'cooldown' is litellm-authored: guard.log holds ZERO matches for the word
# (measured). But the router also emits a STATE DUMP, 'Cooldown Deployments=...',
# which is not an event: all 40 journal matches on 2026-10-26 were one dump from a
# single PID at a single instant (Oct 25 07:57:51). Subtract the dump lines and
# report both numbers, so a state echo can never again be read as 40 cooldowns.
COOL_ALL=$(jc_count "cooldown")
COOL_DUMP=$(jc_count "Cooldown Deployments=")
if [ "$JOK" -eq 0 ]; then
  COOL="?"
elif [ -z "$COOL_ALL" ]; then
  COOL=0
else
  COOL=$((COOL_ALL - ${COOL_DUMP:-0}))
fi
# ResourceExhausted is guard-authored (its own 503 path); 'Worker local total' is
# litellm-authored. DIFFERENT signatures from DIFFERENT sources -- adding those is
# safe; adding the same signature across sources is what produced 268.
RXH_G=$(gl_count "ResourceExhausted")
RXH_J=$(jc_count "Worker local total"); RXH_J=${RXH_J:-0}
RXH=$((RXH_G + RXH_J))
echo "     queue-timeouts: $QT | sweeper-reclaims: $RC | post-call-failure-releases: $PCF"
# F-1 CORRECTED (v4.4), plus F-33/F-34.  The v4.2 patch of this block assumed
# $DRIFT was a SUBSET of $FL and subtracted the two.  Reading concurrency_guard.py --
# the EMITTER, which had not been read in 26 turns of parsing its output -- shows the
# two patterns are DISJOINT, from different functions:
#   $DRIFT <- _drift()                   'guard: <hook> got non-dict data'
#            => the guard ACQUIRED NO SLOT; the per-bucket cap is NOT APPLIED and the
#               request proceeds UNCAPPED toward NVIDIA's 16-worker wall.  A LiteLLM
#               hook-signature problem, and correctly a hard FAIL.  Measured: 0 on
#               this box, ever (live and rotated alike).
#   $FL    <- async_log_failure_event()  'guard: failure code=<c> latency=<d>s'
#            => the guard did its job (it released the slot through the emitter
#               layer) and the call itself failed.
# Subtracting disjoint populations is meaningless, and v4.2's clamp-at-zero would
# have HIDDEN drift events whenever $DRIFT > $FL.  So: one signal per line, never
# combined, and the residue PRINTED rather than absorbed.
#
# F-33, found by reading v4.2 rather than patching it: $DRIFT, $RC and $RXH are each
# GATED, and $FL is echoed with no gate at all.  So doctor blocks launch on the
# condition that has never fired and prints without consequence the one that fires
# constantly -- which is why 472 real request failures were reported for weeks and
# nothing acted on them.  The label was never the whole defect.
#
# F-34, and the reason no gate is added here: every $FL value recorded on this box is
# code=None -- 472/472 rotated, 110/110 live -- so not one failure has carried an
# upstream status.  code=None with a body rendering as 'None' means response_obj was
# None: litellm invoked the emitter with no response object at all.
#
# F-41, and the reason the split below is not enough.  The code=None population is
# NOT homogeneous.  Measured 2026-11-03 over 110 live failures: median 2.5s, but 7
# exceed 500s and they sit on a 600/1200/1800 ladder (1 / 2 / 4 observations), which
# matches the config's own timeout: 600 x num_retries: 3 far better than random
# client aborts would.  Four of them land at 1801.5-1801.8s -- too tight to be
# coincidence.  So 'no-response termination' covers BOTH a Ctrl-C and a 30-minute
# retry exhaustion, and they are not the same event.  The longest in-flight call of
# ANY kind on this box is 1801.8s = 94% of 0.8 x MAX_HOLD(2400) = 1920s, which is
# the number tests/guard_forensics.py calls C8 -- but C8 sizes itself from slow-OK
# only (p99 723.6s, margin 2.65x) and never looks at failure latencies, so it cannot
# see the tail that matters.  That is F-41, fixed in forensics, not here.
#
# Gate decision: still none.  Gating $FL > 0 would fire on your own Ctrl-C, and a
# red light you learn to ignore is how a real leak ships (F-3).  What IS warranted
# is a gate on the LONG tail specifically -- a failure above, say, 0.5 x max_hold is
# either a retry exhaustion or a stuck slot, and neither is benign.  That needs the
# journal to name the exception first, and it needs the retry semantics settled
# (3 total attempts -> ceiling 1800s, 600s of headroom; 3 retries + 1 initial ->
# ceiling 2400s, which COLLIDES with MAX_HOLD exactly).  Deferred, deliberately,
# with the arithmetic written down so the deferral is visible rather than forgotten.
FL_NONE=$(gl_count "guard: failure code=None")
FL_CODE=$(gl_count "guard: failure code=[0-9]")
FL_LONG=$(gl_count "guard: failure code=None latency=1[0-9][0-9][0-9]")
FL_REST=$((FL - FL_NONE - FL_CODE))
echo "     signature-drift (guard INERT, cap NOT applied): $DRIFT"
echo "     guard-failures  (requests that failed)         : $FL"
echo "        no-response terminations (code=None)        : $FL_NONE"
echo "        carried an upstream status (code=<digits>)  : $FL_CODE"
echo "        unclassified -- a third emission form       : $FL_REST"
echo "        of the code=None set, 4-digit latencies     : $FL_LONG  (F-41 tail)"
echo "     ResourceExhausted (16-wall reached a client)   : $RXH"
echo "     (queue-timeouts / sweeper-reclaims / post-call-failure-releases: line above)"
echo "     NOTE: no gate on guard-failures. See F-33/F-34/F-41 above; a nonzero"
echo "           'unclassified' means the two patterns do not cover every form."
if [ "$JOK" -eq 0 ]; then
  # D-201: no-sudo mode is a note, not a warning. JOK comes from sudo -n,
  # which is AMBIENT cache state -- a warm cache gave WARN=0 and a cold one
  # would give WARN=1 for the identical --fast command. A structural-only
  # mode must return the same verdict regardless of privilege it never asked for.
  if [ "$DOCTOR_NO_SUDO" = 1 ]; then
    note "journal not read (no-sudo mode) -- litellm-authored counters not measured"
  else
  warn "journal unreadable this pass (sudo -n refused) — litellm-authored counters (cooldown events, 'Worker local total') UNVERIFIED. Run 'sudo -v' and re-run."
  fi
else
  echo "     cooldown-events: $COOL (state-dump lines excluded: ${COOL_DUMP:-0})"
fi
if [ "$RC" -gt 0 ]; then
  warn "sweeper reclaimed $RC slot(s) — EITHER a leaked slot (a release path missed this shape) OR a false reclaim of a still-live call (max_hold below call duration); the log alone cannot distinguish"
  echo "     discriminate: tests/probe_cancel.py reproduces abort shapes; slow-OK asymmetry — a COMPLETED call logs 'slow OK … cid=', a LEAKED one logs no terminal line"
  echo "     known this file: 12:22:30 = parameter artifact (max_hold=60 < 65.1s control); 07:21:10 = unreproduced single anomaly, NOT the post-first-chunk abort (probe_cancel rc=0: that shape releases cleanly)"
  gl_lines "SWEeper reclaiming" | tail -3 | sed 's/^/     /'
fi
[ "$RXH" -gt 0 ] && bad "$RXH ResourceExhausted reached a client — cap NOT enforced"
NOW_LINES=$(wc -l < guard.log 2>/dev/null || echo 0)
echo "     (guard.log grew $((NOW_LINES - ${BASE_LINES:-0})) lines during this run; totals above are cumulative since the file's start)"

echo "═══════════ 8. CLIENT PICKER COVERAGE ═══════════"
COV=$(python3 - <<'PYCOV'
import glob, gzip, re, yaml
seen=set()
for p in ["guard.log"]+sorted(glob.glob("guard.log.[0-9]*")):
    op=gzip.open if p.endswith(".gz") else open
    try:
        with op(p,"rt",encoding="utf-8",errors="replace") as fh:
            for l in fh:
                m=re.search(r'(?:new bucket|provisional)=alias:([^\s]+)',l)
                if m: seen.add(m.group(1))
    except OSError: pass
c=yaml.safe_load(open("config.yaml",encoding="utf-8"))
g={m["model_name"] for m in c.get("model_list") or []}
rs=c.get("router_settings") or {}
a=rs.get("model_group_alias") or {}
src={k for e in (rs.get("fallbacks") or []) if isinstance(e,dict) for k in e}
unres=sorted(n for n in seen if n not in g and n not in a and n!="unknown")
nofb=sorted(k for k in a if k not in src)
print("N=%d UNRES=%s NOFB=%s" % (len(seen), ",".join(unres), ",".join(nofb)))
PYCOV
)
U8=${COV#*UNRES=}; U8=${U8%% *}
F8=${COV##*NOFB=}
if [ -z "$U8" ] && [ -z "$F8" ]; then
  ok "every client picker resolves AND has a fallback source (${COV%% *})"
else
  [ -z "$U8" ] || bad "client name(s) the config cannot resolve: $U8"
  [ -z "$F8" ] || bad "picker(s) with NO fallback source: $F8"
  echo "     -> a 400 Invalid model name is NON-RETRYABLE. Add to config_base.yaml"
  echo "        model_group_alias AND fallbacks, then: myclaude restart"
fi

if [ "$DOCTOR_FAST" = 0 ]; then
echo "═══════════ 9. EVERY KEY, NOT JUST KEY 1 ═══════════"
NK9=$(bash utils/keys.sh count 2>/dev/null || echo 0)
case "$NK9" in ''|*[!0-9]*|0) bad "cannot derive key count" ;;
  *) KF=0
    for i in $(seq 1 "$NK9"); do
      timeout 180 python3 tests/probe_live_endpoints.py --key "$i" >/tmp/ple.$i.log 2>&1
      rc=$?
      if [ "$rc" -eq 0 ]; then ok "key $i authenticates"
      else KF=$((KF+1)); bad "key $i FAILED rc=$rc"; fi
    done
    [ "$KF" -eq 0 ] && ok "all $NK9 keys verified individually" \
                    || bad "$KF of $NK9 keys unusable" ;;
esac

else
  note "sections 9. skipped (--fast)"
fi

if [ "$DOCTOR_FAST" = 0 ]; then
echo "═══════════ 10. /v1/models (the 400 tells users to call it) ═══════════"
NP10=$(cat .nginx_port 2>/dev/null || echo "")
MK10=$(sed -n 's/^LITELLM_MASTER_KEY=//p' .env 2>/dev/null | head -1 | tr -d '\042\047')
if [ -z "$NP10" ] || [ -z "$MK10" ]; then
  warn "/v1/models unverified: edge port or master key unavailable"
else
  MC10=$(curl -s -o /tmp/vm10.json -w '%{http_code}' --max-time 20 \
    -H "x-api-key: $MK10" "http://127.0.0.1:$NP10/v1/models" 2>/dev/null || echo 000)
  if [ "$MC10" = "200" ]; then ok "/v1/models 200 through the edge"
  else bad "/v1/models HTTP $MC10 -- the 400 remediation path is broken"; fi
fi


else
  note "section 10. skipped (--fast)"
fi

if [ "$DOCTOR_FAST" = 0 ]; then
echo "═══════════ 11. IMAGE ON THE ALIAS THE CLIENT SENDS ═══════════"
# §6b probes scene groups. The CLIENT sends an ALIAS, and the fallback chain is
# keyed on that alias. MEASURED: image on claude-opus-5-5 returned 400 with
# reasoning_budget rejected on every hop, and the vision group was never reached.
if [ -z "$NP10" ] || [ -z "$MK10" ]; then
  warn "image-on-alias unverified: edge coordinates unavailable"
else
  IA=$(python3 - "$NP10" "$MK10" <<'PYIA'
import json,sys,urllib.request,urllib.error
np,mk=sys.argv[1],sys.argv[2]
png="iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
b={"model":"claude-opus-5-5","max_tokens":64,"messages":[{"role":"user","content":[
  {"type":"text","text":"what colour?"},
  {"type":"image","source":{"type":"base64","media_type":"image/png","data":png}}]}]}
r=urllib.request.Request("http://127.0.0.1:%s/v1/messages"%np,data=json.dumps(b).encode(),
  headers={"x-api-key":mk,"anthropic-version":"2023-06-01","content-type":"application/json"})
try:
    with urllib.request.urlopen(r,timeout=180) as x: print("HTTP %d" % x.status)
except urllib.error.HTTPError as e:
    t=e.read().decode()
    print("HTTP %d rb=%d mm=%d" % (e.code,t.count("reasoning_budget"),t.count("multimodal")))
except Exception as e:
    print("HTTP 000 %s" % type(e).__name__)
PYIA
)
  case "$IA" in
    "HTTP 200") ok "image on claude-opus-5-5 answered 200 through the edge" ;;
    *) if [ "${VISION_OUTAGE:-0}" = 1 ]; then
         warn "image on the client alias failed during the provider outage: $IA"
       else
         bad "image on the client alias FAILED: $IA"
       fi
       # D-200: attribute only what was observed. MEASURED: the token was
       # "HTTP 000 TimeoutError" -- no rb field at all -- while these lines
       # asserted rb>0 and blamed the clamp. A cause with no evidence is a guess.
       if printf '%s' "$IA" | grep -qE 'rb=[1-9]'; then
         echo "     -> rb>0: reasoning_budget was rejected on a fallback hop;"
         echo "        the clamp injects it and drop_params does not strip it there."
       else
         echo "     -> no rb evidence in this response; cause NOT attributed."
         echo "        HTTP 000 means the request never completed (timeout/transport)."
       fi ;;
  esac
fi

else
  note "sections 11. skipped (--fast)"
fi

echo "═══════════ SUMMARY ═══════════"
# HR-10b: HARD GATE on guard FAIL-OPEN, SCOPED TO THE CURRENT GENERATION.
# The guard swallows its own exceptions ("non-fatal, request proceeds"), so an
# AttributeError/NameError inside a hook disables the cap while every other
# check stays green (MEASURED: _acquire_slot then _resolve_bucket, hours, 131
# lines, nothing gated it). v1 of this gate used gl_count, which counts the
# WHOLE file, so the REPAIRED history kept it red forever -- a gate that can
# never go green is as useless as one that can never fail (this repo's F-3).
GEN_ACT=$(systemctl is-active myclaude 2>/dev/null || true)
GEN_TS=$(systemctl show myclaude -p ExecMainStartTimestamp --value 2>/dev/null || true)
GENLOG=""; GSRC="none"; PCERR=""; DHERR=""
if [ "$GEN_ACT" != "active" ]; then
  note "guard fail-open gate NOT evaluated (myclaude.service is '$GEN_ACT')"
elif [ "${JOK:-0}" = 1 ] && [ -n "$GEN_TS" ]; then
  GENLOG=$(sudo -n journalctl -u myclaude --since "$GEN_TS" --no-pager -o cat </dev/null 2>/dev/null || true)
  GSRC="journal since $GEN_TS"
elif [ -f guard.log ]; then
  GENLOG=$(awk '/guard: module loaded/{b=""} {b=b $0 "\n"} END{printf "%s", b}' guard.log 2>/dev/null || true)
  GSRC="guard.log since last load line"
fi
if [ "$GSRC" != "none" ]; then
  PCERR=$(printf '%s' "$GENLOG" | grep -ac "pre_call error" || true)
  DHERR=$(printf '%s' "$GENLOG" | grep -ac "deployment hook error" || true)
  case "$PCERR$DHERR" in ''|*[!0-9]*) PCERR=""; DHERR="" ;; esac
fi
if [ "$GSRC" = "none" ]; then
  :
elif [ -z "$PCERR" ] || [ -z "$DHERR" ]; then
  warn "guard fail-open UNVERIFIED this pass (no attributable generation log)"
elif [ "$PCERR" -eq 0 ] && [ "$DHERR" -eq 0 ]; then
  ok "guard ENFORCING this generation: 0 pre_call / deployment-hook errors ($GSRC)"
else
  bad "GUARD FAIL-OPEN this generation: $PCERR pre_call / $DHERR deployment-hook error(s) -- cap NOT applied ($GSRC)"
  printf '%s\n' "$GENLOG" | grep -aE "pre_call error|deployment hook error" | tail -3 | sed 's/^/     /'
fi
echo "     (cumulative in guard.log incl. repaired history: $(gl_count 'pre_call error') pre_call error lines)"
# HR-11: the three cap layers must agree (guard env x keys == global ceiling).
UCAP=$(systemctl show myclaude -p Environment --value 2>/dev/null | tr ' ' '\012' \
       | sed -n 's/^MYCLAUDE_MAX_INFLIGHT=//p' | head -1)
GCAP=$(sed -n 's/^[[:space:]]*global_max_parallel_requests:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' config.yaml 2>/dev/null | head -1)
NKD=$(bash utils/keys.sh count 2>/dev/null || echo 0)
case "$NKD" in ''|*[!0-9]*) NKD=0 ;; esac
if [ -z "$UCAP" ] || [ -z "$GCAP" ] || [ "$NKD" -lt 1 ]; then
  warn "cap alignment UNVERIFIED (guard=${UCAP:-?} keys=${NKD} global=${GCAP:-?}) -- UNKNOWN, not clean"
elif [ "$GCAP" -eq $((UCAP * NKD)) ]; then
  ok "cap layers aligned: guard ${UCAP}/key x ${NKD} keys = global ${GCAP}"
else
  bad "cap layers MISALIGNED: guard=${UCAP}/key x ${NKD} keys = $((UCAP * NKD)) but global=${GCAP}"
fi
# D-232: a raw NUL makes grep treat guard.log as BINARY and suppress the very
# lines the witness needs. The ORIGIN is NOT established (append-mode writes do
# not create holes; a seeked writer does), so report the COUNT, never a cause.
_NULN=$(python3 -c "print(open('guard.log','rb').read().count(bytes([0])))" 2>/dev/null || echo 0)
case "$_NULN" in ''|*[!0-9]*) _NULN=0 ;; esac
if [ "$_NULN" -eq 0 ]; then
  ok "guard.log is clean text (0 raw NUL bytes)"
else
  bad "guard.log carries $_NULN raw NUL byte(s) -- grep goes binary and the witness goes dark"
fi
echo "  PASS=$PASS  WARN=$WARN  FAIL=$FAIL"
echo "  elapsed=$(( $(date +%s) - DR_T0 ))s  fast=$DOCTOR_FAST"
if [ "$FAIL" -eq 0 ]; then
  # D-200: a diagnosis that does not change the verdict is decoration. FAIL=0
  # with a MEASURED provider outage was printed as an unqualified READY.
  if [ "$WARN" -gt 0 ]; then
    echo "  🟢 READY (FAIL=0) WITH $WARN WARNING(S) -- read them before launching"
    if [ "${VISION_OUTAGE:-0}" = 1 ]; then
      if grep -aq "vision fallback local-ocr" guard.log 2>/dev/null; then
        echo "     provider vision DOWN; images ARE answered via local OCR (TEXT ONLY, not scene understanding)"
      else
        echo "     provider vision outage measured: images will NOT be answered"
      fi
    fi
  else
    echo "  🟢 READY — next: python3 tests/probe_proxy.py --burst 8"
  fi
else echo "  🔴 FIX THE  ITEMS ABOVE BEFORE LAUNCHING claude"; fi
exit $((FAIL > 0))
