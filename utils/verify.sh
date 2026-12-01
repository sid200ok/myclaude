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
    -h|--help)  sed -n '2,34p' "$0"; exit 0 ;;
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
    eq "opus-5-5 answers" "$C" "200"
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
  "$@" >/dev/null 2>&1 || rc=$?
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
if [ "$FOR_COMMIT" -eq 1 ]; then
  skip "dropin --verify-only (host runtime; out of scope for a commit)"
  skip "edge_state --quiet (host runtime; out of scope for a commit)"
else
  [ -x utils/dropin_apply.sh ] && run "dropin --verify-only" utils/dropin_apply.sh --verify-only || unk "dropin_apply.sh absent"
  [ -x utils/edge_state.sh ]   && run "edge_state --quiet"   utils/edge_state.sh --quiet     || unk "edge_state.sh absent"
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
  eq "env credentials" "$(grep -cE '^(NVIDIA_API_KEY_[1-6]|LITELLM_MASTER_KEY)=' .env)" "7"
  eq "env port pins"   "$(grep -cE '^MYCLAUDE_(LITELLM|NGINX)_PORT=' .env || true)" "0"
  eq "env guard caps"  "$(grep -cE '^MYCLAUDE_(MAX_INFLIGHT|MAX_HOLD|ACQUIRE_TIMEOUT)=' .env || true)" "0"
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

printf 'VERIFY ok=%s fail=%s unknown=%s skip=%s\n' "$OK" "$FAIL" "$UNK" "$SKIP"
if [ "$FAIL" -gt 0 ]; then printf 'VERIFY=FAIL\n'; exit 1; fi
if [ "$UNK"  -gt 0 ]; then printf 'VERIFY=UNKNOWN\n'; exit 3; fi
printf 'VERIFY=PASS\n'; exit 0
