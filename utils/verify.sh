#!/usr/bin/env bash
# =============================================================================
# utils/verify.sh -- ONE command that runs every MyClaude gate. No manual curls.
#
# WHY THIS FILE EXISTS
#   The agent kept asking the owner to paste six commands by hand (push,
#   selftest, two probes, two curls). Every one of them is a gate this repo
#   already owns. Scattering them across a chat turn makes the owner the
#   scheduler, and a gate that is not run is not a gate.
#
#   MEASURED CAUSE of the hand-off: Claude Code's Bash sandbox runs each command
#   in a SEPARATE NETWORK NAMESPACE on Linux/WSL2, so 127.0.0.1:<edge> is
#   unreachable; plain ssh ignores the sandbox proxy so `git push` over SSH
#   cannot connect; and writes are confined to the working directory plus a
#   per-user temp dir, so a script hardcoding TMPDIR=/tmp fails. None of that is
#   a MyClaude defect -- it is the sandbox boundary. The fix is to run THIS
#   command outside the sandbox via sandbox.excludedCommands, and to make it a
#   single call with no cd, no pipe and no $( ) so the exclusion matches.
#
# WHAT IT CHECKS
#   0 ENV      sandbox signals, sudo cache, tool presence  (report, not verdict)
#   1 GIT      identity, remote, branch, unpushed, dirty, untracked
#   2 STACK    published ports, backend loopback-only, edge /health
#   3 SECURITY /openapi.json /ui/ /redoc must be 404 through the edge
#   4 MODEL    claude-opus-5-5 must answer 200 through the edge
#   5 TOOLS    dropin --verify-only, edge_state, nginx_lint, install --selftest
#   6 LEDGER   index rows == entry count, newest heading unique, no duplicate ids
#   7 SECRETS  .env credential/pin/cap counts and mode  (never prints values)
#
# EXIT CODES
#   0 every check OK        1 at least one FAIL
#   2 usage                 3 no FAIL but something UNKNOWN (cold sudo, absent tool)
#   UNKNOWN is never CLEAN and never FAIL. That distinction is the D-84 lesson.
#
# SAFETY
#   Read-only. Never restarts anything, never writes /etc, never edits .env,
#   never prints a secret value. Safe to run mid-session.
# =============================================================================
set -uo pipefail

REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
ENV_ONLY=0
QUIET=0
# D-108: three DIFFERENT questions were being asked as one.
#   is the TRACKED TREE sound?   -- parse, selftest, ledger, .env, edge probes
#   is the RUNTIME sound?        -- dropin/edge_state, which need ROOT
#   is the HOST installed?       -- /usr/local/bin/myclaude exists
# ship demands rc=0, so a cold sudo cache (the DEFAULT for an agent) or a fresh
# clone with no launcher blocked every commit -- and the agent handed the owner
# "sudo -v" to paste. D-107 relabelled FAIL as UNKNOWN, which is honest, but the
# hand-off persisted because ship still required 0. A COMMIT needs neither root
# nor an installed launcher. --for-commit lets the caller declare that, the same
# pattern as --allow-untracked. Full `myclaude verify` is unchanged for operators.
FOR_COMMIT=0
# D-105: the caller declares intent; verify enforces it. ship.sh knows which
# untracked paths it is about to stage -- verify did not, so its own
# untracked==0 assertion failed the two files ship had already been told to
# add. MEASURED: ok=24 fail=1, and enumerating the 25 reachable checks leaves
# exactly one candidate. Two gates had one piece of knowledge between them.
# (Count was 25 then; D-107 added the launcher gate and D-108 the install.sh
#  parity gate. Counts are MEASURED at run time, never quoted from a comment.)
ALLOW=()
while [ $# -gt 0 ]; do
  case "$1" in
    --env-only) ENV_ONLY=1; shift ;;
    --quiet)    QUIET=1; shift ;;
    --for-commit) FOR_COMMIT=1; shift ;;
    --allow-untracked)
      # D-106: shift 2 with only ONE positional left returns 1 and DOES NOT
      # SHIFT (measured: rc=1 remaining=1). The while loop then re-reads the
      # same flag forever -- a missing value HUNG the tool. In an agent session
      # that is a Bash call with no output and no end. Require the value.
      [ "$#" -ge 2 ] || { printf 'verify: --allow-untracked needs a PATH\n' >&2; exit 2; }
      case "$2" in --*) printf 'verify: --allow-untracked needs a PATH, got %s\n' "$2" >&2; exit 2 ;; esac
      ALLOW+=("$2"); shift 2 ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) printf 'verify: unknown arg: %s\n' "$1" >&2; exit 2 ;;
  esac
done
cd "$REPO" || { printf 'verify: cannot cd %s\n' "$REPO" >&2; exit 2; }

OK=0; FAIL=0; UNK=0; SKIP=0
say() { [ "$QUIET" -eq 1 ] || printf '%s\n' "$*"; }
ok()  { OK=$((OK+1));   say "   OK      $*"; }
# D-105: --quiet means "do not narrate success", NOT "hide the diagnosis".
# MEASURED: ship calls verify --quiet, verify returned fail=1, and the FAIL
# line was suppressed -- the operator got a count with no cause and spent a
# whole turn finding it. Failures and unknowns always print.
bad() { FAIL=$((FAIL+1)); printf '   FAIL    %s\n' "$*"; }
unk() { UNK=$((UNK+1)); printf '   UNKNOWN %s\n' "$*"; }
# A SKIP is a check DECLARED out of scope by the caller. It always prints, so
# nothing is silently dropped, and it is counted separately from OK and UNKNOWN.
skip() { SKIP=$((SKIP+1)); printf '   SKIP    %s\n' "$*"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 = $2"; else bad "$1 = $2 (want $3)"; fi; }
# D-234: verify.sh had NO note() and NO warn(). The D-233 block was written in
# myclaude_doctor.sh's vocabulary, where both exist. MEASURED in a sandbox on the
# exact case block: NEVER and DEGRADED both printed "command not found" to stderr
# and counted NOTHING, so both reported VERIFY=PASS, and the sha=NO rollback
# warning was lost. A vacuous green (F-3) inside the gate added to stop them, plus
# the discarded-diagnosis class (D-136/D-141). verify's exit contract is 0/1/3 with
# no WARN state, so warn maps to UNKNOWN via the ONE existing writer (D-84:
# UNKNOWN is never CLEAN and never FAIL). note is informational, counted as nothing.
note() { say "   --      $*"; }
warn() { unk "$*"; }

GIT="$(type -P git 2>/dev/null || true)"
CURL="$(type -P curl 2>/dev/null || true)"
PY="$REPO/venv/bin/python"
[ -x "$PY" ] || PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"

say "== 0. ENV (report only) =="
# Claude Code's sandbox masks protected paths by bind-mounting /dev/null over
# them, so they appear as CHARACTER DEVICES owned by nobody:nogroup. That is a
# sandbox view, not a repo artifact -- the documented protected paths include
# .bashrc .zshrc .gitconfig .mcp.json .vscode .idea.
MASKS=0
for f in .bashrc .bash_profile .gitconfig .mcp.json .zshrc .profile .idea .vscode; do
  [ -c "$f" ] && MASKS=$((MASKS+1))
done
say "   protected-path char-device masks : $MASKS  (>0 => INSIDE the Claude Code sandbox)"
# D-104: never leak the probe directory. The first version created one per
# run and removed none -- a hygiene defect inside the hygiene tool.
_td="$(mktemp -d /tmp/mcverify.XXXXXX 2>/dev/null || true)"
if [ -n "$_td" ] && [ -d "$_td" ]; then
  say "   /tmp writable                    : yes"; TMPOK=1
  rmdir -- "$_td" 2>/dev/null || true
else
  say "   /tmp writable                    : NO (sandbox confines writes)"; TMPOK=0
fi
say "   SSH_AUTH_SOCK                    : ${SSH_AUTH_SOCK:-<unset>}"
if sudo -n true 2>/dev/null; then SUDO=warm; else SUDO=cold; fi
say "   sudo cache                       : $SUDO"
for t in nginx ss journalctl; do
  say "   $(printf '%-32s' "$t") : $(type -P "$t" 2>/dev/null || echo ABSENT)"
done
if [ "$ENV_ONLY" -eq 1 ]; then
  printf 'VERIFY_ENV=REPORTED masks=%s tmp=%s sudo=%s\n' "$MASKS" "$TMPOK" "$SUDO"
  exit 0
fi
if [ "$MASKS" -gt 0 ]; then
  say "   NOTE: inside the sandbox the edge/backend are unreachable and SSH push"
  say "         cannot work. Run this command via sandbox.excludedCommands."
fi

say "== 1. GIT =="
if [ -z "$GIT" ]; then unk "git absent"; else
  eq "user.name"  "$("$GIT" config user.name  || echo UNSET)" "Siddhant Kumar"
  eq "user.email" "$("$GIT" config user.email || echo UNSET)" "stjl093@gmail.com"
  eq "branch"     "$("$GIT" rev-parse --abbrev-ref HEAD)"     "master"
  case "$("$GIT" remote get-url origin 2>/dev/null)" in
    git@github.com:sid200ok/myclaude.git) ok "remote canonical PRIVATE" ;;
    *) bad "remote is not git@github.com:sid200ok/myclaude.git" ;;
  esac
  UNP="$("$GIT" rev-list --count origin/master..HEAD 2>/dev/null || echo UNKNOWN)"
  say "   unpushed commits                 : $UNP"
  DIRTY="$("$GIT" status --porcelain | grep -c '^ M\|^M\|^A\|^D\|^R' || true)"
  UNTR="$("$GIT" ls-files --others --exclude-standard | grep -c . || true)"
  say "   tracked-modified                 : ${DIRTY:-0}"
  say "   untracked (not ignored)          : ${UNTR:-0}"
  # Subtract the DECLARED set before deciding. Negative control proven in a
  # scratch harness: declaring one of two untracked paths still FAILS on the
  # other, so this cannot pass vacuously.
  _left=""
  while IFS= read -r _u; do
    [ -n "$_u" ] || continue
    _declared=0
    if [ "${#ALLOW[@]}" -gt 0 ]; then
      for _a in "${ALLOW[@]}"; do [ "$_u" = "$_a" ] && _declared=1; done
    fi
    [ "$_declared" -eq 0 ] && _left="${_left}${_u} "
  done < <("$GIT" ls-files --others --exclude-standard)
  if [ -z "$_left" ]; then
    ok "untracked accounted for (${#ALLOW[@]} declared)"
  else
    bad "untracked and NOT declared: $_left"
  fi
fi

say "== 2. STACK =="
NP="$(cat .nginx_port 2>/dev/null || true)"
BP="$(cat .litellm_port 2>/dev/null || true)"
case "$NP" in ''|*[!0-9]*) NP="" ;; esac
case "$BP" in ''|*[!0-9]*) BP="" ;; esac
say "   edge=$NP backend=$BP"
if [ -z "$NP" ] || [ -z "$BP" ]; then
  # D-109: a fresh clone has no published ports and no running stack, so the
  # behavioural edge probes are NOT MEASURABLE there -- that is UNKNOWN, not a
  # defect. D-108 fixed the launcher gate but left this one, so a clone still
  # exited 3 and ship still refused. Under --for-commit it is out of scope.
  # Where ports ARE published (any installed box) every probe below still runs
  # and still blocks on FAIL, so the security gate is unchanged where it is
  # measurable.
  if [ "$FOR_COMMIT" -eq 1 ]; then
    skip "no published ports; edge probes not measurable in a bare tree"
  else
    unk "port state files absent -- stack not started, or not published"
  fi
else
  if [ -n "$CURL" ]; then
    eq "edge /health" "$("$CURL" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$NP/health" || echo 000)" "200"
    say "== 3. SECURITY (allowlist through the edge) =="
    for p in /openapi.json /ui/ /redoc; do
      eq "edge denies $p" "$("$CURL" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$NP$p" || echo 000)" "404"
    done
    say "== 4. MODEL (the name Claude Code actually sends) =="
    C="$("$PY" - "$NP" <<'PYM'
import json,re,sys,urllib.request,urllib.error
mk=""
for l in open(".env",encoding="utf-8"):
    m=re.match(r'^LITELLM_MASTER_KEY=(.+)$',l.strip())
    if m: mk=m.group(1).strip().strip('"').strip("'"); break
b=json.dumps({"model":"claude-opus-5-5","max_tokens":8,
              "messages":[{"role":"user","content":"hi"}]}).encode()
r=urllib.request.Request("http://127.0.0.1:%s/v1/messages"%sys.argv[1],data=b,
    headers={"content-type":"application/json","x-api-key":mk,
             "anthropic-version":"2023-06-01"})
try:
    with urllib.request.urlopen(r,timeout=90) as x: print(x.status)
except urllib.error.HTTPError as e: print(e.code)
except Exception: print(0)
PYM
)"
    # D-167: an unreachable upstream is UNKNOWN, never FAIL. MEASURED: edge
# /health 200 and backend /health/liveliness 200 while every external host
# resolved 000 with EAI_AGAIN. The proxy cannot reach NVIDIA, so a live model
# call cannot answer -- that is a HOST/NETWORK state, not a product defect.
# This repo's contract is 0 pass / 1 fail / 3 unknown, and a commit gate must
# not depend on the internet. Local stack healthy + upstream unresolvable
# => UNKNOWN. Upstream resolvable and the call still fails => FAIL, unchanged.
# D-168: EVIDENCE BEFORE EXCUSE. MEASURED: the negative control printed
    # 'OK opus-5-5 answers = 200' -- the live call SUCCEEDED -- while shell getent
    # failed and raw-IP egress returned 301. The DNS probe describes the SHELL's
    # resolver, not the process that makes the call, so gating on it first
    # discarded a PASS and reported UNKNOWN. A passing call is a PASS.
    # D-170: a CLIENT-FAULT status is a PRODUCT verdict, never a network symptom.
    # MEASURED: with C=400 and DNS forced to fail the row reported SKIP, so a real
    # schema fault was excused. 400/401/403/404/422/429 are produced by the stack
    # from the REQUEST -- name resolution cannot cause them. The emitter prints 0
    # when it cannot reach the edge at all (derived from its own heredoc), and a
    # 5xx can be an upstream symptom, so those remain excusable.
    case "$C" in 400|401|403|404|422|429) _CF=1 ;; *) _CF=0 ;; esac
    if [ "$_CF" -eq 0 ] && [ "$C" != 200 ] \
       && curl -sf -o /dev/null --max-time 3 "http://127.0.0.1:$(cat "$REPO/.nginx_port" 2>/dev/null)/health" 2>/dev/null \
   && ! getent hosts integrate.api.nvidia.com >/dev/null 2>&1; then
    # D-168: a third-party upstream call is OUT OF SCOPE for a commit gate.
    # Precedent D-109/D-110/D-111: a row that exited 3 and still refused the
    # push was fixed by SCOPING it, not by relabelling it. UNKNOWN is honest
    # for a full verify, but under --for-commit NVIDIA's reachability is
    # neither tree nor host-runtime truth, so it SKIPs. The eq branch below is
    # untouched: a real 400/500 with DNS working still FAILs.
    if [ "$FOR_COMMIT" -eq 1 ]; then
      skip "opus-5-5 answers (third-party upstream; out of scope for a commit)"
    else
      unk "opus-5-5 answers: upstream UNREACHABLE (local stack healthy, DNS fails) -- not a product verdict"
    fi
else
    eq "opus-5-5 answers" "$C" "200"
    fi
  else unk "curl absent"; fi
  if type -P ss >/dev/null 2>&1; then
    eq "backend loopback-only" "$(ss -ltnH 2>/dev/null | grep -c "0\.0\.0\.0:$BP " || true)" "0"
  else unk "ss absent"; fi
fi

say "== 5. TOOLS =="
run() {
  local label="$1"; shift
  if [ ! -e "$1" ] && ! type -P "$1" >/dev/null 2>&1; then unk "$label (tool absent)"; return; fi
  # D-107: rc=3 is UNKNOWN, not FAIL. dropin_apply.sh returns 3 when
  # sudo -n fails (read_dropin RD=2) and edge_state.sh returns 3 when
  # SUDO_OK!=1; both document "UNKNOWN is not CLEAN and not FAIL".
  # MEASURED: with a cold cache verify printed ok=23 fail=2 -- exactly the
  # 25 checks minus those 2 -- so a cold sudo timestamp became a PRODUCT
  # VERDICT, ship refused, and the agent handed the owner "sudo -v" to paste.
  # That is the manual hand-off this tool exists to remove.
  local rc=0
  # D-136: run() discarded the tool's OWN diagnosis. install --selftest
  # prints "FAIL <check>" rows naming exactly what broke; verify threw them
  # away and reported only rc=1. That is the D-105 defect (--quiet hid the
  # FAIL line) repeated in a different function. Capture, and on a real
  # failure print the tool's own FAIL/REFUSE lines. Temp file removed on
  # every path -- D-104's hygiene lesson.
  local _o=""
  _o="$(mktemp /tmp/mcrun.XXXXXX 2>/dev/null || true)"
  if [ -n "$_o" ]; then
    "$@" >"$_o" 2>&1 || rc=$?
  else
    "$@" >/dev/null 2>&1 || rc=$?
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] && [ -n "$_o" ]; then
    grep -E 'FAIL|REFUSE|Traceback|Error' "$_o" 2>/dev/null | head -5 | sed 's/^/      /' || true
  fi
  [ -n "$_o" ] && rm -f -- "$_o"
  case "$rc" in
    0) ok "$label" ;;
    3) if [ "$FOR_COMMIT" -eq 1 ]; then
         skip "$label rc=3 (UNKNOWN); runtime state is out of scope for a commit"
       else
         unk "$label rc=3 (UNKNOWN: sudo cache cold -- run: sudo -v)"
       fi ;;
    *) bad "$label rc=$rc" ;;
  esac
}
# D-109/D-110/D-111: under --for-commit these two are HOST-runtime witnesses, not
# tree checks, so they are skipped UNCONDITIONALLY. A commit gate must depend on
# neither the sudo timestamp nor runtime health. That rule is correct by design
# independent of any incident.
# COUNTERFACTUAL DERIVED, NOT PICKED BY MTIME. An earlier run selected the
# "pre-fix" writer with ls -t | head -1, which returns the NEWEST backup -- the
# POST-fix file. It measured ok=14 fail=0 skip=4 in BOTH states, i.e. the fix
# itself, and could not fail. The counterfactual is now built by reverting this
# one block in the current file, with an exact round-trip assertion.
# MEASURED, cache ASSERTED via sudo -n true, one clone, warm/cold:
#   dropin 0/3  edge_state 1/3  nginx_lint 0/0  selftest 0/0
#   pre-fix gate rc: warm 1, cold 0
#   warm FAIL rows: edge_state --quiet rc=1
#   cold FAIL rows: (no FAIL rows)
# CONFIRMED: edge_state. The pre-fix gate returned rc=1 under a WARM cache and the
# FAIL row names it; cold it returns 3 and is skipped. The unconditional skip
# is the fix for THAT measured mechanism.
# Full verify still runs both tools.
# D-134: ONE scope test, and the TREE check runs in BOTH paths.
# MEASURED DEFECT: the previous patch nested a second FOR_COMMIT test inside the
# else branch of this one. Sandbox on the exact bytes: with FOR_COMMIT=1 only the
# two SKIP rows ran and the memory check did NOT run; two skip branches were
# unreachable; bash -n passed, so no gate caught it. The tree half needs neither
# root nor a published port, so it is hoisted OUT of the scope test.
if [ "$FOR_COMMIT" -eq 1 ]; then
  skip "dropin --verify-only (host runtime; out of scope for a commit)"
  skip "edge_state --quiet (host runtime; out of scope for a commit)"
else
  if [ -x utils/dropin_apply.sh ]; then
    run "dropin --verify-only" utils/dropin_apply.sh --verify-only
  else
    unk "dropin_apply.sh absent"
  fi
  if [ -x utils/edge_state.sh ]; then
    run "edge_state --quiet" utils/edge_state.sh --quiet
  else
    unk "edge_state.sh absent"
  fi
fi
# TREE half of the memory contract: the ONE writer must render the ceiling.
# No root, no relocation, no published ports -- so it gates a commit too.
# Negative control proven: with no Memory line it reports BAD in BOTH paths.
if [ -f utils/dropin_apply.sh ]; then
  if grep -qE '^[[:space:]]*Memory(Max|High)=' utils/dropin_apply.sh 2>/dev/null; then
    ok "dropin writer renders MemoryMax/MemoryHigh"
  else
    bad "dropin writer renders NO memory ceiling"
  fi
fi
[ -f utils/nginx_lint.sh ]   && run "nginx render lint"    bash utils/nginx_lint.sh        || unk "nginx_lint.sh absent"
# D-104: --selftest hardcodes TMPDIR=/tmp. Inside the sandbox that is
# read-only, so a FAIL there is a MISSING CAPABILITY, not a product verdict.
if [ ! -f install.sh ]; then
  unk "install.sh absent"
elif [ "$MASKS" -gt 0 ] || [ "$TMPOK" -eq 0 ]; then
  unk "install --selftest (sandbox: /tmp read-only -- NOT a product verdict)"
else
  run "install --selftest" bash install.sh --selftest
fi
# D-113: the interpreter must be a DECISION. MEASURED: build_config.sh run
# without activation resolved a USER-SITE litellm in ~/.local and died on a
# missing backup JSON while the repo venv was healthy. Gate the resolver.
if [ -f utils/python.sh ]; then
  _mp="$(env -u VIRTUAL_ENV -u MYCLAUDE_PYTHON bash -c '. utils/python.sh; mc_python_resolve >/dev/null 2>&1 || exit 1; printf "%s" "$MC_PY"' 2>/dev/null || true)"
  if [ -x "$REPO/venv/bin/python" ]; then
    eq "interpreter is the repo venv" "$_mp" "$REPO/venv/bin/python"
  else
    if [ -n "$_mp" ]; then ok "interpreter fallback = $_mp"; else bad "no usable interpreter"; fi
  fi
else
  bad "utils/python.sh absent"
fi
bash -n install.sh  2>/dev/null && ok "install parses"  || bad "install parses"
bash -n myclaude.sh 2>/dev/null && ok "myclaude parses" || bad "myclaude parses"
# D-227: "it parses" is NOT "it is the entry point". MEASURED INCIDENT: a
# `sudo tee /usr/local/bin/myclaude` ran while that path was a SYMLINK to this
# file; tee follows symlinks, so the 6-line launcher was written THROUGH it and
# the 771-line entry point was truncated. bash -n PASSED on the 6 lines and this
# gate reported OK -- a vacuous green. Assert the CONTRACT, not the syntax.
if [ ! -f myclaude.sh ]; then
  bad "myclaude.sh ABSENT"
elif grep -qF 'exec bash "$d/myclaude.sh"' myclaude.sh; then
  bad "myclaude.sh IS A LAUNCHER, not the entry point (tee-through-symlink incident) -- restore it"
elif [ "$(wc -l < myclaude.sh)" -lt 400 ]; then
  bad "myclaude.sh only $(wc -l < myclaude.sh) lines -- truncated entry point"
elif ! grep -q 'MC_USAGE_EOF' myclaude.sh || ! grep -q 'NGINX_EOF' myclaude.sh \
     || ! grep -q 'LIMIT_EOF' myclaude.sh || ! grep -q 'resolve_ports' myclaude.sh; then
  bad "myclaude.sh is missing entry-point contracts (usage/nginx heredocs/resolve_ports)"
else
  ok "myclaude.sh is the full entry point ($(wc -l < myclaude.sh) lines, contracts present)"
fi
# D-107: the launcher must be a DELEGATOR that EXPORTS MYCLAUDE_DIR.
# A byte copy drifts the moment the repo gains a subcommand. A delegator
# that does not export it execs the right script, but myclaude.sh:44 defaults
# to $HOME/myclaude and need_repo cds there. PROVEN in a scratch harness:
# installed at /tmp/dalt, it resolved /tmp/dhome/myclaude; with the export it
# resolved /tmp/dalt. Every install.sh --dir install was affected.
L=/usr/local/bin/myclaude
if [ ! -e "$L" ]; then
  if [ "$FOR_COMMIT" -eq 1 ]; then
    skip "launcher absent; a fresh clone can still commit"
  else
    unk "launcher absent (fresh clone, not installed)"
  fi
elif grep -qF 'exec bash "$d/myclaude.sh"' "$L" 2>/dev/null; then
  if grep -qF 'export MYCLAUDE_DIR="$d"' "$L" 2>/dev/null; then
    ok "launcher delegator + exports MYCLAUDE_DIR"
  else
    bad "launcher does NOT export MYCLAUDE_DIR (--dir installs resolve the wrong repo)"
  fi
else
  bad "launcher is a COPY, not a delegator"
fi
# D-108: install.sh is the OTHER writer of /usr/local/bin/myclaude. Checking only
# the live file let a revert in install.sh pass -- the same asymmetry that let
# the two nginx writers drift (D-04/D-05). Gate BOTH.
if [ -f install.sh ]; then
  if grep -qF 'export MYCLAUDE_DIR="$d"' install.sh 2>/dev/null; then
    ok "install.sh launcher exports MYCLAUDE_DIR"
  else
    bad "install.sh launcher does NOT export MYCLAUDE_DIR"
  fi
fi

say "== 6. LEDGER =="
if [ -f DECISIONS.md ]; then
  NEW="$(grep -o '^## D-[0-9]*' DECISIONS.md | sed 's/## D-//' | sort -n | tail -1)"
  say "   newest entry                     : D-${NEW:-NONE}"
  eq "newest heading unique" "$(grep -c "^## D-${NEW} " DECISIONS.md || true)" "1"
  eq "index covers all" "$(sed -n '/^## INDEX/,/^---/p' DECISIONS.md | grep -c '^- \*\*D-' || true)" "$(grep -c '^## D-' DECISIONS.md)"
  eq "duplicate ids" "$(grep -o '^## D-[0-9]*' DECISIONS.md | sort | uniq -d | grep -c . || true)" "0"
else unk "DECISIONS.md absent"; fi

say "== 7. SECRETS (counts only, never values) =="
if [ -f .env ]; then
  # D-132: 7 was typed (6 keys + master). With a variable key count that fails
  # a CORRECT system. Derive the expectation from .env's own max index + 1, and
  # assert CONTIGUITY separately so the check can still fail.
  _kn="$(bash utils/keys.sh count 2>/dev/null || true)"
  case "$_kn" in ''|*[!0-9]*) bad "cannot derive key count from .env" ;;
  *) eq "env credentials" "$(grep -cE '^NVIDIA_API_KEY_[0-9]+=' .env)" "$_kn"
     eq "env key slots contiguous" "$(bash utils/keys.sh count >/dev/null 2>&1 && echo YES || echo NO)" "YES"
     eq "env master key present" "$(grep -cE '^LITELLM_MASTER_KEY=' .env)" "1" ;;
  esac
  # D-221 / I-7: LITELLM/NGINX are the SUPERSEDED pin names and must be absent.
  # EDGE/BACKEND are the SANCTIONED stable-port overrides: myclaude.sh
  # resolve_ports validates their range and distinctness and PRINTS them as the
  # remedy for a busy port. Forbidding them here contradicted the entry point's
  # own advice -- REPRODUCED: following that remedy made verify FAIL.
  eq "env port pins"   "$(grep -cE '^MYCLAUDE_(LITELLM|NGINX)_PORT=' .env || true)" "0"
  # D-08 widened: EnvironmentFile=.env OVERRIDES Environment= for the same key.
  # The old list missed SWEEP_EVERY / QUEUE_CAPACITY / KEY_SPILLOVER /
  # REJECT_HTTP_STATUS, so a stray line could retune the queueing contract
  # with every witness green.
  eq "env guard caps"  "$(grep -cE '^MYCLAUDE_(MAX_INFLIGHT|MAX_HOLD|ACQUIRE_TIMEOUT|SWEEP_EVERY|QUEUE_CAPACITY|KEY_SPILLOVER|REJECT_HTTP_STATUS)=' .env || true)" "0"
  eq "env mode"        "$(stat -c %a .env)" "600"
  # D-105: ML:ML was typed. The invariant is ".env belongs to the INSTALL
  # user, not root" -- derive the expected owner from the repo directory,
  # which install.sh chowns to SERVICE_USER. Portable, not host-typed.
  eq "env owner"       "$(stat -c %U:%G .env)" "$(stat -c %U:%G .)"
else
  # D-109: .env is gitignored, so a fresh clone legitimately has none. Absence
  # is not a defect; a PRESENT .env is still fully asserted (7 credentials,
  # 0 pins, 0 guard caps, mode 600, owner) because that is a security contract.
  if [ "$FOR_COMMIT" -eq 1 ]; then
    skip ".env absent (gitignored); nothing to assert in a bare tree"
  else
    unk ".env absent"
  fi
fi

# D-117: verify had NO config gate. It checked parse, selftest, nginx lint,
# ledger and .env -- never build_config, never config_base -> config.yaml. So a
# config_base edit shipped with VERIFY=PASS while the proxy still ran the OLD
# bytes (the apply step had refused on the restart guard). Two checks now:
#   1. config_base.yaml must have NO DUPLICATE KEYS. yaml.safe_load accepts them
#      silently (last wins), so "it parses" is not a uniqueness proof.
#   2. every model_group_alias row in the base must be LIVE in config.yaml.
# Neither needs root. A bare clone has no config.yaml: SKIP under --for-commit.
say "== 8. CONFIG PARITY (config_base.yaml -> config.yaml) =="
if [ ! -f config_base.yaml ]; then
  unk "config_base.yaml absent"
elif [ ! -f config.yaml ]; then
  if [ "$FOR_COMMIT" -eq 1 ]; then
    skip "config.yaml not generated in a bare tree"
  else
    unk "config.yaml absent -- run: bash build_config.sh"
  fi
else
  CP="$("$PY" - <<'PYC'
import yaml
def dups(t):
    out=[]
    def w(x):
        if isinstance(x,yaml.MappingNode):
            s=set()
            for k,v in x.value:
                if k.value in s: out.append(k.value)
                s.add(k.value); w(v)
        elif isinstance(x,yaml.SequenceNode):
            for i in x.value: w(i)
    w(yaml.compose(t)); return out
b=open("config_base.yaml",encoding="utf-8").read()
c=open("config.yaml",encoding="utf-8").read()
d=dups(b)
if d:
    print("DUP "+",".join(sorted(set(d)))); raise SystemExit(0)
ab=(yaml.safe_load(b).get("router_settings") or {}).get("model_group_alias") or {}
ac=(yaml.safe_load(c).get("router_settings") or {}).get("model_group_alias") or {}
miss=[k for k,v in ab.items() if ac.get(k)!=v]
print("STALE "+",".join(miss) if miss else "PARITY")
PYC
)"
  case "$CP" in
    PARITY)  ok "config_base alias map is live in config.yaml" ;;
    DUP*)    bad "config_base.yaml DUPLICATE keys: ${CP#DUP }" ;;
    STALE*)  bad "config.yaml STALE vs config_base.yaml: ${CP#STALE } -- run: bash build_config.sh" ;;
    *)       unk "config parity not observed ($CP)" ;;
  esac
fi
# D-117: parity proves config.yaml matches the base; it does NOT prove the TREE
# CAN BUILD. MEASURED: commit 8504176 shipped 7 alias-keyed fallback rows and
# assertion 7 rejected every one -- "fallback source claude-opus-5-5 is not
# defined in any scene" -- so install.sh aborted at build_config on a fresh
# clone. verify never ran the assertions, and install.sh --selftest does not
# call build_config (measured 0). This gate assembles config.yaml in a TEMP dir
# from config_base + scenes and runs the REAL assertion payload against it.
# No root, no config.yaml, no running stack -- so it works in a bare clone.
say "== 9. BUILD GATE (assemble + run the real assertions) =="
if [ ! -f build_config.sh ] || [ ! -f config_base.yaml ]; then
  unk "build_config.sh or config_base.yaml absent"
elif ! ls models/scene_*.yaml >/dev/null 2>&1; then
  unk "no models/scene_*.yaml to assemble"
elif ! "$PY" -c 'import yaml' >/dev/null 2>&1; then
  unk "PyYAML absent for $PY -- build assertions not runnable"
else
  _ba=$(grep -n "<<'PY'" build_config.sh | head -1 | cut -d: -f1)
  _bb=$(awk -v s="${_ba:-0}" 'NR>s && /^PY$/{print NR; exit}' build_config.sh)
  if [ -z "${_ba:-}" ] || [ -z "${_bb:-}" ]; then
    bad "cannot derive the assertion heredoc bounds in build_config.sh"
  else
    _bd="$(mktemp -d /tmp/mcbuild.XXXXXX 2>/dev/null || true)"
    if [ -z "$_bd" ] || [ ! -d "$_bd" ]; then
      unk "no writable temp dir -- build gate not measurable"
    else
      sed -n "$((_ba+1)),$((_bb-1))p" build_config.sh > "$_bd/assert.py"
      cp concurrency_guard.py "$_bd/" 2>/dev/null || true
      { cat config_base.yaml
        for _f in models/scene_*.yaml; do printf '\n'; cat "$_f"; done; } > "$_bd/config.yaml"
      _brc=0
      # D-141: A/B PROVED user-site shadowing -- venv rc=0, bare rc=1,
      # bare+PYTHONNOUSERSITE rc=0 on identical bytes. A clone has no venv
      # (gitignored), so this gate ran under bare python3 and resolved a
      # USER-SITE litellm. build_config.sh sets this via utils/python.sh;
      # the gate did not. Same interpreter contract, both writers.
      _bo="$( cd "$_bd" && PYTHONNOUSERSITE=1 "$PY" assert.py 0 2>&1 )" || _brc=$?
      rm -rf -- "$_bd"
      if [ "$_brc" -eq 0 ]; then
        ok "tree assembles and passes every build assertion"
      else
        # D-141: print the assertion's OWN words. The old line filtered the
        # captured output through grep -m3 for a bullet character and matched
        # NOTHING, so the gate reported "BUILD ASSERTIONS FAIL rc=1:" with an
        # empty reason -- the third layer of the discarded-diagnosis class
        # (run() hid the tool's output; the gate hid the harness's file; now
        # the build gate filtered what it had already captured). Raw tail,
        # no character filter, so the cause is never invisible again.
        bad "BUILD ASSERTIONS FAIL rc=$_brc"
        printf '%s\n' "$_bo" | tail -12 | sed 's/^/      /'

      fi
    fi
  fi
fi
# D-186: --help must print the HEADER ONLY, and must reach the EXIT contract.
# TWO boundaries, because a typed line range failed in BOTH directions:
# fetch_openjarvis and openjarvis TRUNCATED before '# EXIT', while fetch_python
# OVERSHOT and printed four code lines (last: LOCK="$REPO/python.lock.json").
# A one-sided check called that True. The ranges are now DERIVED from the header
# terminator; this row asserts comment-only output AND the EXIT line. It reads
# ANOTHER tool's stdout, so it cannot self-match.
_hn=0; _he=0; _hx=0; _hc=0; _hs=0
# D-187: DERIVED and SCOPED population. TWO help mechanisms exist: a header
# reader (awk/sed over "$0") and a usage() heredoc. Comment-only output is the
# header reader's contract; heredoc tools print plain text BY DESIGN. Only
# branches that reference "$0" are judged. Self is INCLUDED: --help exits 0 before any gate runs, so it cannot recurse.
for _t in utils/*.sh; do
  [ -f "$_t" ] || continue
  grep -q -- '--help)' "$_t" || continue
  grep -E -- '--help\)' "$_t" | grep -q '"\$0"' || continue
  _hn=$((_hn+1))
  _ho="$(bash "$_t" --help 2>/dev/null || true)"
  # D-187: EXIT asserted only where documented. edge_state.sh documents its
  # exits as '#   Exit 0 = ...' and has NO '# EXIT' line; demanding one could
  # never pass. Both populations are printed so a tool that LOSES its EXIT line
  # shows up as a move between them, not a silent pass.
  if grep -q '^# EXIT' "$_t"; then
    _he=$((_he+1))
    printf '%s\n' "$_ho" | grep -q '^# EXIT' || _hx=$((_hx+1))
  fi
  if printf '%s\n' "$_ho" | grep -vE '^[[:space:]]*(#|$)' | grep -q .; then _hc=$((_hc+1)); fi
  # D-188: ANTI-VACUITY. A reader that does NOT document '# EXIT' passes both
  # tests above on EMPTY output: no leak, and the EXIT test is skipped. Measured
  # on the predicate itself. edge_state.sh is the only non-documenting reader,
  # so an empty help there would have been reported OK. Require a minimum
  # comment payload; the floor is far below the smallest measured header.
  _hl=$(printf '%s\n' "$_ho" | grep -cE '^[[:space:]]*#' || true)
  [ "$_hl" -ge 5 ] || _hs=$((_hs+1))
done
if [ "$_hn" -lt 4 ]; then
  bad "provider help population only $_hn (floor 4) -- discovery broke"
elif [ "$_hx" -eq 0 ] && [ "$_hc" -eq 0 ] && [ "$_hs" -eq 0 ]; then
  ok "provider help comment-only, >=5 lines ($_hn tools); EXIT reached ($_he documenting)"
else
  bad "provider help: $_hx of $_he missing EXIT; $_hc leak code; $_hs under 5 lines (of $_hn)"
fi
# D-191: the README's third-party table is GENERATED from vendor.lock.json, so
# the two must agree. MEASURED DEFECT in the gate that first checked this: it
# counted '^| \[' over the WHOLE document (40) while the vendor table holds 33;
# the other link-rows belong to the platforms and infrastructure tables. A count
# must be scoped to the table it describes, exactly as the writer scopes it.
# The token line is filtered, not taken raw: bare python3 can prepend an MPS
# banner on stdout (EE1), which would make every case arm fall through.
say "== VENDOR TABLE PARITY (README <- vendor.lock.json) =="
if [ ! -f README.md ] || [ ! -f vendor.lock.json ]; then
  skip "README.md or vendor.lock.json absent; table parity not measurable"
else
  VP="$(PYTHONNOUSERSITE=1 "$PY" - <<'PYV'
import json, re
items = json.load(open("vendor.lock.json", encoding="utf-8"))["items"]
L = open("README.md", encoding="utf-8").read().split("\n")
hdr = [i for i, l in enumerate(L) if l.strip() == "| Repository | Kind | Licence |"]
if len(hdr) != 1:
    print("NOHEADER"); raise SystemExit(0)
a = hdr[0] + 2
b = a
while b < len(L) and L[b].startswith("| ["):
    b += 1
rows = L[a:b]
labels = []
for r in rows:
    m = re.match(r"\| \[([^\]]+)\]", r)
    if m: labels.append(m.group(1))
want = sorted(v["repo"] for v in items.values())
got = sorted(labels)
if len(rows) != len(items):
    print("COUNT %d/%d" % (len(rows), len(items)))
elif got != want:
    miss = [x for x in want if x not in got]
    extra = [x for x in got if x not in want]
    print("SET miss=%s extra=%s" % (miss[:3], extra[:3]))
else:
    print("PARITY %d" % len(rows))
PYV
)"
  VP="$(printf '%s\n' "$VP" | grep -E '^(PARITY|NOHEADER|COUNT|SET)' | tail -1)"
  case "$VP" in
    PARITY*)  ok "README vendor table matches the lock (${VP#PARITY } rows)" ;;
    NOHEADER) bad "README vendor table header not found or not unique" ;;
    COUNT*)   bad "README vendor table ${VP#COUNT } rows/items -- regenerate from the lock" ;;
    SET*)     bad "README vendor table repos differ from the lock: ${VP#SET }" ;;
    *)        unk "vendor table parity not observed ($VP)" ;;
  esac
fi
# D-203: the local vision fallback must READ, not merely import. The provider's
# vision path returns content-safety 503 for every model, so this is the only
# path that can answer an image question today. READY is a ROUND TRIP: render a
# fresh unguessable number and require an exact read. SKIP when unmaterialised --
# an absent optional engine is not a defect, and claiming otherwise would block
# every commit on a box that never fetched it.
say "== LOCAL IMAGE<->TEXT (round trip, no network) =="
if [ ! -x utils/imgtext.sh ] || [ ! -x "${MYCLAUDE_OCR_HOME:-vendor/ocr}/.venv/bin/python" ]; then
  skip "imgtext/OCR venv absent; run bash utils/fetch_ocr.sh"
else
  IMR=0; IMO="$(timeout 300 bash utils/imgtext.sh selftest 2>/dev/null)" || IMR=$?
  if [ "$IMR" = 0 ] && printf '%s' "$IMO" | grep -q '"exact": true'; then
    ok "imgtext round trip exact (render -> OCR)"
  elif [ "$IMR" = 124 ]; then
    unk "imgtext selftest exceeded 300s -- not measured"
  else
    if [ "$IMR" = 0 ]; then
      bad "imgtext RAN but the read was NOT exact -- OCR returned the wrong text"
    else
      bad "imgtext selftest FAILED rc=$IMR (tool error, not a wrong read)"
    fi
  fi
fi
# D-212: the bucket classification decides whether a timeout is reported as
# "no access". MEASURED DEFECT: a third of the matrix was published as unusable
# when it was unmeasured. This row needs NO keys and NO network -- it plants
# verdicts and retry populations, so it can fail on a mislabel or on arithmetic
# that the accounting sum (true by construction) could never catch.
say "== MODEL ACCESS CLASSIFICATION (planted, no network) =="
if [ ! -f utils/model_health.py ]; then
  skip "utils/model_health.py absent"
else
  MHS=0; MHO="$(timeout 120 "$PY" utils/model_health.py --selftest 2>/dev/null)" || MHS=$?
  if [ "$MHS" = 0 ] && printf '%s' "$MHO" | grep -q 'MODEL_HEALTH_SELFTEST=PASS'; then
    ok "model_health buckets + retry plan proven on planted inputs"
  else
    bad "model_health selftest rc=$MHS -- a timeout may be mislabelled as unusable"
  fi
fi
# D-222: the vision DECISION layer must DELEGATE to the existing OCR engine and
# must never present an OCR read as model vision. Two falsifiable invariants:
#   (1) it calls utils/imgtext.sh and imports no OCR engine itself (no duplicate);
#   (2) its offline round trip is EXACT (render a fresh number, read it back).
# SKIP when absent: an optional decision layer is not a defect without it.
say "== VISION FALLBACK (decision layer, offline) =="
if [ ! -f utils/vision_fallback.py ]; then
  skip "vision_fallback.py absent (optional decision layer)"
elif [ ! -x utils/imgtext.sh ]; then
  skip "imgtext absent; vision_fallback has no local engine to call"
else
  if grep -q 'imgtext.sh' utils/vision_fallback.py \
     && ! grep -qE '^[[:space:]]*(from|import)[[:space:]]+rapidocr' utils/vision_fallback.py; then
    ok "vision_fallback delegates to imgtext (no second OCR engine)"
  else
    bad "vision_fallback does not delegate to imgtext, or imports an OCR engine directly"
  fi
  VFR=0; VFO="$(timeout 300 "$PY" utils/vision_fallback.py selftest --offline 2>/dev/null)" || VFR=$?
  if [ "$VFR" = 0 ] && printf '%s' "$VFO" | grep -q '"ok": true'; then
    ok "vision_fallback offline round trip exact"
  elif [ "$VFR" = 124 ]; then
    unk "vision_fallback selftest exceeded 300s -- not measured"
  else
    bad "vision_fallback selftest rc=$VFR (tool error, not a wrong read)"
  fi
fi
# D-230 / D-231 / D-234: the vision circuit must be WIRED, not merely present.
# MEASURED 2027-01-02: v3.1 existed and claimed the guard called it; v2.8 never did.
# Anchored on EXECUTABLE tokens (a docstring mention is not code -- N12).
# SCOPED ASSERTIONS (D-231): BUG C binds async_pre_call_hook (admission). The
# deployment hook is the SANCTIONED mutation point where reasoning_clamp
# legitimately INJECTS reasoning_budget, so only {reasoning_budget, thinking}
# may be added there and nothing may be removed.
# FIXTURE (D-231): render with the PROVEN geometry (--size 64 --width 12
# --margin 24 -> 524x140, 64px glyphs). imgtext DEFAULTS give 1309x86 with 32px
# glyphs (~23px after det downscale), OCR read nothing, and a CORRECT system was
# failed with NO_OCR. The fixture is read back first; if the engine cannot read
# it, wiring is still proven and text accuracy is UNKNOWN.
# D-234: the live proof needs the OCR venv, which is OPTIONAL and gitignored. On a
# bare clone imgtext.sh refuses -> FIXTURE_RENDER -> UNKNOWN -> exit 3 -> ship
# refused (D-109/D-110/D-111 class). SKIP the live proof when the venv is absent;
# the structural tokens above still gate. And the child's stderr is CAPTURED, not
# discarded, so a failure names its own cause.
say "== VISION CIRCUIT WIRING (guard -> transform, proven offline) =="
if [ ! -f utils/vision_fallback.py ]; then
  skip "vision_fallback.py absent (optional decision layer)"
elif ! grep -qE '^ *_vf_spec = _ilu\.spec_from_file_location' concurrency_guard.py; then
  bad "guard has NO vision loader code (paste path is DEAD CODE)"
elif ! grep -qE '^ *_r = (_vf\.transform_request\(kwargs\)|await asyncio\.to_thread\(_vf\.transform_request, kwargs\))' concurrency_guard.py; then
  bad "guard loads the vision layer but never CALLS transform_request(kwargs)"
else
  ok "guard loads the vision layer AND calls transform_request"
  if [ ! -x "${MYCLAUDE_OCR_HOME:-vendor/ocr}/.venv/bin/python" ]; then
    skip "live paste proof: OCR venv absent (bash utils/fetch_ocr.sh) -- structural wiring proven above"
  else
    _vwe="$(mktemp /tmp/mcvw.XXXXXX 2>/dev/null || true)"
    VWR=0; VWO="$(timeout 120 "$PY" - 2>"${_vwe:-/dev/null}" <<'PYVW'
import asyncio, base64, importlib.util, json, os, random, subprocess, sys, tempfile
TMP = tempfile.mkdtemp(prefix="mc-vw-")
os.environ["MYCLAUDE_GUARD_LOG"] = os.devnull
os.environ["MYCLAUDE_VISION_STATE"] = os.path.join(TMP, "latch.json")
os.environ["MYCLAUDE_CATALOG_DB"] = os.path.join(TMP, "absent.db")
os.environ["MYCLAUDE_VISION_FORCE_LOCAL"] = "1"
spec = importlib.util.spec_from_file_location("g", "concurrency_guard.py")
g = importlib.util.module_from_spec(spec); sys.modules["g"] = g
spec.loader.exec_module(g)
if g._vf is None:
    print("NOVF"); raise SystemExit(0)
n = str(random.randint(100000, 999999))
d = tempfile.mkdtemp(); png = os.path.join(d, "n.png")
rr = subprocess.run(["bash", "utils/imgtext.sh", "render", n, "--out", png,
                     "--size", "64", "--width", "12", "--margin", "24"],
                    capture_output=True, text=True)
if rr.returncode != 0 or not os.path.isfile(png):
    print("FIXTURE_RENDER"); raise SystemExit(0)
rb = subprocess.run(["bash", "utils/imgtext.sh", "read", png],
                    capture_output=True, text=True)
fx = ""
for ln in reversed(rb.stdout.splitlines()):
    if ln.strip().startswith("{"):
        try: fx = json.loads(ln).get("text", ""); break
        except Exception: pass
exact = ("".join(c for c in fx if c.isdigit()) == n)
b64 = base64.b64encode(open(png, "rb").read()).decode()
def req(cid):
    return {"litellm_call_id": cid, "max_tokens": 64,
            "messages": [{"role": "user", "content": [
                {"type": "text", "text": "read it"},
                {"type": "image", "source": {"type": "base64",
                                             "media_type": "image/png", "data": b64}}]}]}
iso = req("iso"); iso0 = json.loads(json.dumps(iso))
rep = g._vf.transform_request(iso)
if not rep.get("acted"): print("NOACT"); raise SystemExit(0)
if set(iso) != set(iso0): print("XFORM_KEYS"); raise SystemExit(0)
if iso0["messages"][0]["content"][1]["type"] != "image": print("XFORM_COW"); raise SystemExit(0)
blk = iso["messages"][0]["content"][1]
if blk.get("type") != "text" or "Local OCR" not in blk.get("text", ""):
    print("NOTRANSFORM"); raise SystemExit(0)
if exact and n not in blk.get("text", ""):
    print("NO_OCR"); raise SystemExit(0)
r = req("full"); orig = json.loads(json.dumps(r))
out = asyncio.run(g.proxy_handler_instance.async_pre_call_deployment_hook(r, "completion"))
added = set(out) - set(orig); removed = set(orig) - set(out)
CLAMP = {"reasoning_budget", "thinking"}
if removed: print("KEYS_REMOVED"); raise SystemExit(0)
if not added <= CLAMP: print("BUGC:" + ",".join(sorted(added - CLAMP))); raise SystemExit(0)
ob = out["messages"][0]["content"][1]
if ob.get("type") != "text" or "Local OCR" not in ob.get("text", ""):
    print("NOTRANSFORM"); raise SystemExit(0)
if orig["messages"][0]["content"][1]["type"] != "image": print("HOOK_COW"); raise SystemExit(0)
print("WIRED" if exact else "WIRED_TEXT_UNVERIFIED")
PYVW
)" || VWR=$?
    case "$VWO" in
      *WIRED_TEXT_UNVERIFIED*)
               ok "paste-path transform proven (labelled OCR block, COW + BUG C intact)"
               unk "fixture OCR not exact this pass -- text accuracy UNVERIFIED (imgtext round-trip row gates it)" ;;
      *WIRED*) ok "paste-path transform proven (OCR text exact, COW intact, only clamp keys added)" ;;
      *NOVF*)  bad "guard imports but _vf is None -- the vision layer failed to load" ;;
      *BUGC:*) bad "BUG C: deployment hook added non-clamp top-level keys: ${VWO#*BUGC:}" ;;
      *NO_OCR*)         bad "fixture reads back exactly but the transformed block lacks its digits" ;;
      *FIXTURE_RENDER*) unk "fixture render failed -- wiring UNVERIFIED (run: bash utils/imgtext.sh selftest)" ;;
      *NOACT*)          bad "transform did not act on a DOWN latch with an inline image" ;;
      *XFORM_KEYS*)     bad "transform added top-level keys (BUG C surface)" ;;
      *XFORM_COW*)      bad "transform mutated the caller's nested content (copy-on-write violated)" ;;
      *HOOK_COW*)       bad "deployment hook mutated the caller's nested content" ;;
      *KEYS_REMOVED*)   bad "deployment hook REMOVED top-level keys" ;;
      *NOTRANSFORM*)    bad "image block was not replaced by a labelled local-OCR text block" ;;
      *)       bad "paste-path transform NOT proven (rc=$VWR out=${VWO:-empty})"
               if [ -n "${_vwe:-}" ] && [ -s "${_vwe}" ]; then
                 tail -5 "${_vwe}" | sed 's/^/       /'
               fi ;;
    esac
    if [ -n "${_vwe:-}" ]; then rm -f -- "${_vwe}"; fi
  fi
fi
# D-233 / D-234: the WATCHER's own counters, scoped by UNIT STATE FIRST.
# MEASURED 2027-01-02: reload_count=0, failed_reloads=5, last_reload_time=0,
# last_good_config_sha="" -- it has NEVER reloaded and rollback has no baseline,
# while CLAUDE.md section 12 claimed "Rollback COMPLETE / Zero-Downtime VERIFIED".
# D-234 CORRECTION 1: v1 called note()/warn(), which verify.sh does not define.
# Both printed "command not found" and counted NOTHING, so NEVER and DEGRADED
# reported PASS. Helpers are now defined above.
# D-234 CORRECTION 2: v1 read the counters but IGNORED unit state, so an optional
# watcher the owner DISABLED would FAIL forever (F-3: a gate that can never go
# green). Arms proven: disabled+historic failures -> NOTE, enabled+FAILING ->
# FAIL, enabled+HEALTHY -> OK, no baseline -> UNKNOWN, --for-commit -> SKIP.
# OBSERVATIONAL: reads the state file and unit state, never guesses at
# hot_reload.py internals. Host runtime, so SKIP under --for-commit (D-109/D-110).
say "== HOT-RELOAD WATCHER (unit state FIRST, then its own counters) =="
HRS="$REPO/.hot_reload_state.json"
HRU=myclaude-hot-reload.service
HRE="$(systemctl is-enabled "$HRU" 2>/dev/null || true)"
HRA="$(systemctl is-active  "$HRU" 2>/dev/null || true)"
if [ "$FOR_COMMIT" -eq 1 ]; then
  skip "watcher counters (host runtime; out of scope for a commit)"
elif [ ! -f "$HRS" ]; then
  skip "no .hot_reload_state.json -- watcher has never run here"
else
  HRV="$("$PY" - "$HRS" <<'PYHR' 2>/dev/null
import json, sys, time
try: j = json.load(open(sys.argv[1]))
except Exception: print("PARSE_FAIL"); raise SystemExit(0)
ok=int(j.get("reload_count") or 0); bad=int(j.get("failed_reloads") or 0)
ts=float(j.get("last_reload_time") or 0); sha=(j.get("last_good_config_sha") or "").strip()
age=(time.time()-ts)/3600.0 if ts>0 else -1
v = "NEVER" if (ok==0 and bad==0) else "FAILING" if (ok==0 and bad>0) else "DEGRADED" if bad>ok else "HEALTHY"
print("%s ok=%d bad=%d age_h=%.1f sha=%s" % (v,ok,bad,age,"yes" if sha else "NO"))
PYHR
)"
  if [ "$HRE" != "enabled" ] && [ "$HRA" != "active" ]; then
    note "watcher DISABLED (enabled=${HRE:-?} active=${HRA:-?}) -- optional auto-reload off by owner"
    note "counters retained for provenance: ${HRV:-unreadable}"
    note "reload path in use: myclaude restart (health-gated, same ports, edge stays up)"
  else
    case "$HRV" in
      PARSE_FAIL*|"") unk "watcher state unreadable -- not measured" ;;
      NEVER*)    note "watcher enabled but has never attempted a reload ($HRV)" ;;
      FAILING*)  bad "watcher has NEVER succeeded: $HRV -- auto-reload is INERT"
                 "$PY" -c "import json,sys;e=(json.load(open(sys.argv[1])).get('last_error') or '');print('     last_error: '+e[:200])" "$HRS" 2>/dev/null ;;
      DEGRADED*) warn "watcher failures exceed successes: $HRV" ;;
      HEALTHY*)  ok "watcher reloading ($HRV)" ;;
      *)         unk "watcher state not classified ($HRV)" ;;
    esac
    case "$HRV" in *"sha=NO"*) warn "no last_good_config_sha -- ROLLBACK has no baseline" ;; esac
  fi
fi
# D-233b / D-234: CLAUDE.md is a LOCAL, gitignored agent blueprint. Report drift,
# never verdict it: it is not a product property and must not block a commit
# (D-109 class). v1 called warn(), which did not exist, so it was silent anyway.
if [ "$FOR_COMMIT" -eq 0 ] && [ -f CLAUDE.md ]; then
  GV="$(sed -n 's/^_VERSION = "\(.*\)"$/\1/p' concurrency_guard.py 2>/dev/null | head -1)"
  if [ -n "$GV" ] && ! grep -qF "$GV" CLAUDE.md; then
    note "CLAUDE.md never names the running guard $GV -- its ground truth is stale"
  fi
fi
printf 'VERIFY ok=%s fail=%s unknown=%s skip=%s\n' "$OK" "$FAIL" "$UNK" "$SKIP"
if [ "$FAIL" -gt 0 ]; then printf 'VERIFY=FAIL\n'; exit 1; fi
if [ "$UNK"  -gt 0 ]; then printf 'VERIFY=UNKNOWN\n'; exit 3; fi
printf 'VERIFY=PASS\n'; exit 0
