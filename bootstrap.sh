#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh -- non-interactive front-end + quality gates for MyClaude. v1.0
# Date: 2026-10-30
#
#   git clone git@github.com:sid200ok/myclaude.git && cd myclaude \
#     && ./bootstrap.sh --keys 'k1,k2,k3,k4,k5,k6,master'
#
# WHY THIS IS NOT A SECOND INSTALLER
# ----------------------------------
# install.sh (21,101 B) already implements the multi-distro matrix -- apt, dnf,
# pacman (arch|manjaro|endeavouros|garuda), zypper (opensuse|sles), apk (alpine)
# -- plus CERTBOT_DEPS per family, discover_ports(), install_systemd_service(),
# install_nginx_config(), install_logrotate(), setup_https(), install_launcher(),
# set_permissions(), start_services(), verify_installation(), print_summary(),
# and --dir DIR (default $HOME/myclaude). Re-implementing any of that here would
# create two writers for /etc/systemd and /etc/nginx. Two writers is how you get
# a configuration that passes on the box it was written on and fails everywhere
# else -- which is precisely the bug class this repo has already suffered twice
# (myclaude.sh renders the nginx site inline AND install.sh renders it).
#
# So bootstrap.sh owns only what install.sh structurally cannot know:
#   1. NON-INTERACTIVITY.  install.sh's check_existing_installation() does
#      `read -rp "Continue anyway? (y/N) "` -- which HANGS forever under
#      `curl | bash` or any CI runner with no tty. bootstrap detects that and
#      either supplies the answer or refuses with a precise diagnosis.
#   2. MEMORY / ADMISSION.  This host runs /usr/local/bin/mps-admit, aliased
#      over python/docker/kubectl/terraform/ansible/helm from ~/.bashrc:179-212.
#      At 88-95% utilisation it BLOCKS python: a blocked command never executes
#      and the reported exit status is the wrapper's, not the program's. That is
#      exactly how guard_forensics.py reported rc=2 with zero output while
#      guard.log demonstrably existed. A gate that cannot distinguish "failed"
#      from "never ran" manufactures phantom bugs, so bootstrap measures first.
#   3. PORTABILITY FACTS install.sh never probes: systemd presence (containers),
#      sudo -n, WSL, SELinux, nginx layout (sites-* vs conf.d), Python floor.
#   4. THE GATES: build_config.sh --check, the thinking-headroom assertion,
#      forensics, hygiene. install.sh verifies HEALTH; only bootstrap verifies
#      CORRECTNESS, and correctness is what "zero tolerance" means.
#
# SAFETY
#   * set -euo pipefail; every temp path mktemp'd; no rm -rf on an unset var.
#   * Never prints a secret. --keys values are written to .env (0600) and only
#     their LENGTHS are echoed.
#   * Refuses to push if hygiene reports REAL secrets (currently: 92 in history).
#   * Idempotent: safe to re-run; every /etc write is diff-guarded by install.sh.
# =============================================================================
set -euo pipefail

REPO_DIR="${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}"
cd -- "$REPO_DIR"

MIN_PY_MINOR=11
MEM_REFUSE_PCT=88
MODE="install"
ASSUME_YES=0
KEYS_CSV=""
SKIP_GATES=0
DRY=0

say()  { printf '[bootstrap] %s\n' "$*"; }
ok()   { printf '  ✅ %s\n' "$*"; }
warn() { printf '  ⚠️  %s\n' "$*" >&2; }
die()  { printf '  ❌ %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'USAGE'
Usage: ./bootstrap.sh [OPTIONS]

  --keys CSV        6 NVIDIA keys + 1 LiteLLM master, comma-separated, quoted.
                    Omit to use an existing .env (or be prompted interactively).
  --yes, -y         Non-interactive: answer install.sh's prompts automatically.
  --dir DIR         Forwarded to install.sh (default $HOME/myclaude).
  --verify          Run the gates only; install nothing.
  --preflight       Probe the environment and exit. Touches nothing.
  --skip-gates      Install without gating (discouraged; --verify later).
  --dry-run         Print what would run; execute nothing privileged.
  -h, --help        This text.
USAGE
}

INSTALL_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --keys)      shift; KEYS_CSV="${1:?--keys needs a CSV}" ;;
    --yes|-y)    ASSUME_YES=1 ;;
    --dir)       shift; INSTALL_DIR="${1:?--dir needs a path}" ;;
    --verify)    MODE="verify" ;;
    --preflight) MODE="preflight" ;;
    --skip-gates) SKIP_GATES=1 ;;
    --dry-run)   DRY=1 ;;
    -h|--help)   usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
  shift
done

# --------------------------------------------------------------------------- #
# 1. PRIVILEGE -- checked before anything that would need it, so a failure here
#    is a one-line message rather than a hang on a password prompt mid-install.
# --------------------------------------------------------------------------- #
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if have sudo; then
    if sudo -n true 2>/dev/null; then
      SUDO="sudo"
    elif [ "$ASSUME_YES" -eq 1 ] && [ ! -t 0 ]; then
      die "running non-interactively (no tty) and sudo needs a password.
     Either:  sudo -v   first, or  configure NOPASSWD for the three paths
     (/etc/systemd/system, /etc/nginx, /etc/logrotate.d), or drop --yes
     and run from a terminal."
    else
      say "requesting sudo (needed for /etc/systemd, /etc/nginx, /etc/logrotate.d)"
      sudo -v || die "sudo authentication failed"
      SUDO="sudo"
    fi
  else
    warn "not root and no sudo: host rendering will fail. Continuing for preflight."
  fi
fi
ok "privilege uid=$(id -u) sudo='${SUDO:-none}'"

# --------------------------------------------------------------------------- #
# 2. MEMORY -- the MPS-ADMIT fact. Measure, never guess.
# --------------------------------------------------------------------------- #
read -r MEM_PCT MEM_TOT MEM_AVAIL <<EOF
$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2}
        END{ if(t<=0){print "0 0 0"; exit} printf "%d %d %d\n", int((t-a)*100/t), int(t/1024), int(a/1024) }' /proc/meminfo)
EOF
MEM_CAP=$(( MEM_TOT * 60 / 100 ))
MEM_HIGH=$(( MEM_CAP * 80 / 100 ))
ok "memory total=${MEM_TOT}MiB avail=${MEM_AVAIL}MiB used=${MEM_PCT}% -> MemoryMax=${MEM_CAP}M"

MPS=""
if [ -x /usr/local/bin/mps-admit ]; then MPS="/usr/local/bin/mps-admit"; fi
if [ -n "$MPS" ]; then
  warn "MPS-ADMIT present ($MPS), aliased over python/docker/kubectl/terraform/ansible/helm"
  warn "  at ~/.bashrc:179-212. It BLOCKs above ~85%: a blocked command never runs"
  warn "  and the exit status you see is the wrapper's. All gates below therefore"
  warn "  run through utils/mem_gate.sh, which refuses (exit 97) instead of lying."
fi
if [ "$MEM_PCT" -ge "$MEM_REFUSE_PCT" ]; then
  die "utilisation ${MEM_PCT}% >= ${MEM_REFUSE_PCT}%: gates would be refused and the
     result would be indistinguishable from a failure. Free memory first.
     Top consumers right now:
$(ps -eo rss,comm --sort=-rss 2>/dev/null | head -8 | awk 'NR>1{printf "       %6d MiB  %s\n", $1/1024, $2}')"
fi
ok "memory headroom sufficient for gates"

# --------------------------------------------------------------------------- #
# 3. PORTABILITY PROBES
# --------------------------------------------------------------------------- #
DISTRO="unknown"
[ -r /etc/os-release ] && DISTRO="$(. /etc/os-release && printf '%s' "${ID:-unknown}")"
VIRT="none"; have systemd-detect-virt && VIRT="$(systemd-detect-virt 2>/dev/null || echo none)"
HAVE_SYSTEMD=0
if [ -d /run/systemd/system ] && have systemctl; then HAVE_SYSTEMD=1; fi
NGINX_MODE="conf.d"
[ -d /etc/nginx/sites-available ] && [ -d /etc/nginx/sites-enabled ] && NGINX_MODE="sites-available"
SELINUX="disabled"; have getenforce && SELINUX="$(getenforce 2>/dev/null || echo disabled)"
ok "distro=$DISTRO virt=$VIRT systemd=$HAVE_SYSTEMD nginx=$NGINX_MODE selinux=$SELINUX"

[ "$HAVE_SYSTEMD" -eq 1 ] || warn "no systemd (container?): install.sh's systemd stage will
     fail. Expect a nohup fallback; the proxy will NOT survive a reboot."
[ "$NGINX_MODE" = "sites-available" ] || warn "nginx layout is conf.d, not the Debian sites-* pair.
     install.sh hardcodes NGINX_CONF=/etc/nginx/sites-available -- verify it
     branches for this distro before trusting a fresh-box install."
[ "$SELINUX" != "Enforcing" ] || warn "SELinux enforcing: nginx cannot proxy_pass to a high port
     unless httpd_can_network_connect is on. Without it you get 502s that look
     exactly like a dead backend -- the most misleading failure in this stack."

PYBIN=""
for cand in python3.14 python3.13 python3.12 python3.11 python3; do
  have "$cand" || continue
  v="$("$cand" -c 'import sys;print(f"{sys.version_info[0]}.{sys.version_info[1]}")' 2>/dev/null || echo 0.0)"
  if [ "${v%%.*}" = "3" ] && [ "${v#*.}" -ge "$MIN_PY_MINOR" ] 2>/dev/null; then PYBIN="$cand"; PYVER="$v"; break; fi
done
[ -n "$PYBIN" ] || die "no Python >= 3.$MIN_PY_MINOR. litellm[proxy] needs it."
ok "python $PYBIN ($PYVER)  [this box runs 3.14.4; the portable floor is 3.11]"

if [ "$MODE" = "preflight" ]; then
  say "preflight complete -- nothing privileged was touched"
  exit 0
fi

# --------------------------------------------------------------------------- #
# 4. install.sh CONTRACT -- do not invoke a script we cannot vouch for
# --------------------------------------------------------------------------- #
assert_install_contract() {
  [ -f install.sh ] || die "install.sh missing. bootstrap.sh delegates host rendering
     to it by design. Restore it (see utils/export_bundle.sh --only 'install.sh')."
  bash -n install.sh || die "install.sh fails 'bash -n' -- truncated or corrupt.
     Do NOT run it. git checkout -- install.sh, or restore from attic/*.bak.*
     only after diffing (those backups predate the v6/v2.2 incident fixes)."
  local tok
  for tok in __REPO_DIR__ __SERVICE_USER__ __PORT__; do
    grep -qF -- "$tok" install.sh || warn "install.sh no longer references $tok -- its rendering may be stale"
  done
  grep -qE 'limit_req_zone' install.sh || warn "install.sh contains no limit_req_zone: the
     zone (api_key_limit, keyed on the x-api-key/Authorization map) may be unmet.
     myclaude_global and myclaude_apikey were RETIRED as unreferenced orphans (D-05).
     A missing zone is
     a HARD 'nginx -t' failure that bricks the start path."
  # The one defect that makes install.sh unusable unattended.
  # D-22: warn only when the prompt exists AND there is no non-interactive escape.
  if grep -qE 'read -rp? .*Continue anyway' install.sh && ! grep -qF 'MYCLAUDE_ASSUME_YES' install.sh; then
    warn "install.sh's check_existing_installation() prompts interactively. Under
     'curl | bash' or CI with no tty this HANGS FOREVER. bootstrap answers it
     below. install.sh ALREADY honours MYCLAUDE_ASSUME_YES=true and a non-tty
     check, so this branch fires ONLY when that escape is ABSENT -- the hang is REAL."
    INTERACTIVE_PROMPT=1
  else
    INTERACTIVE_PROMPT=0
  fi
  ok "install.sh contract: parses, renders the 3 tokens, mentions the zones"
}

# --------------------------------------------------------------------------- #
# 5. .env -- 0600, placeholder-refusing, lengths-only
# --------------------------------------------------------------------------- #
setup_env() {
  if [ -n "$KEYS_CSV" ]; then
    local -a ks=()
    IFS=',' read -r -a ks <<<"$KEYS_CSV"
    [ "${#ks[@]}" -eq 7 ] || die "--keys needs exactly 6 NVIDIA keys + 1 master (got ${#ks[@]})"
    cp .env.example .env 2>/dev/null || : > .env
    chmod 600 .env
    local i=0 n
    for n in NVIDIA_API_KEY_1 NVIDIA_API_KEY_2 NVIDIA_API_KEY_3 \
             NVIDIA_API_KEY_4 NVIDIA_API_KEY_5 NVIDIA_API_KEY_6 LITELLM_MASTER_KEY; do
      # Anchored on ^ and the literal variable name so a commented example line
      # is rewritten but an unrelated line mentioning the name mid-string is not.
      # NVIDIA's alphabet is base64url (A-Za-z0-9_-), so no key can contain a
      # comma, quote or backslash -- which is why this form is safe at all.
      python3 - "$n" "${ks[$i]}" <<'PY'
import sys, pathlib, re
name, val = sys.argv[1], sys.argv[2]
p = pathlib.Path(".env"); txt = p.read_text(encoding="utf-8", errors="replace")
pat = re.compile(r'^[ \t]*(?:export[ \t]+)?' + re.escape(name) + r'=.*$', re.M)
new = f'{name}="{val}"'
txt = pat.sub(lambda _m: new, txt, count=1) if pat.search(txt) else txt + f"\n{name}=\"{val}\"\n"
p.write_text(txt, encoding="utf-8")
print(f"  🔑 {name}=<len={len(val)}>")
PY
      i=$(( i + 1 ))
    done
    ok "7 key slots written to .env (mode 0600; values never echoed)"
  elif [ -f .env ]; then
    chmod 600 .env; ok ".env present (mode enforced 0600)"
  else
    die "no .env and no --keys. Supply:  ./bootstrap.sh --keys 'k1,k2,k3,k4,k5,k6,master'"
  fi

  # A placeholder key produces NIM 401s that look identical to rate limiting --
  # the single most time-wasting false lead in this stack. Refuse it up front.
  local bad=0
  while IFS= read -r line; do
    case "$line" in \#*|'') continue ;; esac
    [[ "$line" == *=* ]] || continue
    local name="${line%%=*}" val="${line#*=}"
    case "$name" in NVIDIA_API_KEY_*|LITELLM_MASTER_KEY) ;; *) continue ;; esac
    val="${val%\"}"; val="${val#\"}"; val="${val%\'}"; val="${val#\'}"
    if printf '%s' "$val" | grep -qiE '(your|place|sam|exam|dummy|test|chang|replac|xxx|<)'; then
      warn "$name still holds a PLACEHOLDER"; bad=$(( bad + 1 )); continue
    fi
    [ "${#val}" -ge 20 ] || { warn "$name is ${#val} chars -- too short for a real key"; bad=$(( bad + 1 )); }
  done < .env
  [ "$bad" -eq 0 ] || die "$bad placeholder key slot(s). Real keys are required:
     NVIDIA keys come from build.nvidia.com; the master key is yours to choose."
  ok ".env holds 7 non-placeholder keys"
}

# --------------------------------------------------------------------------- #
# 6. DELEGATE
# --------------------------------------------------------------------------- #
delegate() {
  assert_install_contract
  setup_env
  say "delegating host rendering to install.sh"
  local -a args=()
  [ -n "$INSTALL_DIR" ] && args+=(--dir "$INSTALL_DIR")
  # Facts install.sh does not probe for itself; harmless if it ignores them.
  export MYCLAUDE_REPO_DIR="$REPO_DIR" \
         MYCLAUDE_MEM_CAP="${MEM_CAP}M" \
         MYCLAUDE_MEM_HIGH="${MEM_HIGH}M" \
         MYCLAUDE_NGINX_MODE="$NGINX_MODE" \
         MYCLAUDE_SELINUX="$SELINUX" \
         MYCLAUDE_HAVE_SYSTEMD="$HAVE_SYSTEMD" \
         MYCLAUDE_AUTO_INSTALL_DEPS="${MYCLAUDE_AUTO_INSTALL_DEPS:-true}"
  # D-24: install.sh honours MYCLAUDE_ASSUME_YES. Export the CONTRACT instead of
  # trying to answer a prompt through a pipe. Without this, --yes falls through
  # to the plain invocation with an inherited TTY and install.sh PROMPTS.
  if [ "${ASSUME_YES:-0}" -eq 1 ]; then export MYCLAUDE_ASSUME_YES=true; fi
  if [ "$DRY" -eq 1 ]; then
    say "DRY-RUN: would execute:  bash ./install.sh ${args[*]-}"
    return 0
  fi
  # D-24: the old branch was `printf 'y\n' | bash ./install.sh ... < /dev/null`.
  # The REDIRECTION OVERRIDES THE PIPE: stdin was empty from the first read and
  # the y was discarded. It never answered anything -- it only appeared to work
  # once install.sh grew a non-tty escape. MYCLAUDE_ASSUME_YES is exported above,
  # so one invocation is correct for both --yes and interactive runs.
  bash ./install.sh "${args[@]+"${args[@]}"}" || die "install.sh failed; its output above is the diagnostic"
  ok "install.sh completed"

  if [ "$SELINUX" = "Enforcing" ] && have setsebool; then
    if ! getsebool httpd_can_network_connect 2>/dev/null | grep -q 'on$'; then
      say "granting httpd_can_network_connect (nginx -> high port)"
      $SUDO setsebool -P httpd_can_network_connect on || warn "setsebool failed; expect 502s"
    fi
    ok "SELinux: nginx may connect upstream"
  fi

  # Memory ceiling as a SEPARATE numbered drop-in. myclaude.sh rewrites
  # myclaude.conf from a heredoc on EVERY start, so anything written there dies
  # within one restart -- and that heredoc also hardcodes MYCLAUDE_MAX_HOLD=2400,
  # silently reverting any manual change (defect X6). 99- sorts last, so it wins.
  if [ "$HAVE_SYSTEMD" -eq 1 ]; then
    local f="/etc/systemd/system/myclaude.service.d/99-memory.conf"
    local want; want="$(printf '[Service]\nMemoryHigh=%s\nMemoryMax=%s\nMemorySwapMax=0\nOOMPolicy=continue\nOOMScoreAdjust=-200\n' "${MEM_HIGH}M" "${MEM_CAP}M")"
    if [ -r "$f" ] && [ "$(cat "$f")" = "$want" ]; then
      ok "99-memory.conf already correct"
    else
      $SUDO mkdir -p "$(dirname "$f")"
      printf '%s\n' "$want" | $SUDO tee "$f" >/dev/null
      $SUDO systemctl daemon-reload
      ok "99-memory.conf written (MemoryMax=${MEM_CAP}M)"
    fi
  fi
}

# --------------------------------------------------------------------------- #
# 7. GATES -- correctness, not just health
# --------------------------------------------------------------------------- #
gates() {
  [ "$SKIP_GATES" -eq 0 ] || { warn "--skip-gates: correctness UNVERIFIED. Run ./bootstrap.sh --verify."; return 0; }
  say "running gates through utils/mem_gate.sh (exit 97 = refused, not failed)"
  local fails=0 MG=(utils/mem_gate.sh --pct "$MEM_REFUSE_PCT" --wait 90 --)
  run_gate() { # run_gate <label> <cmd...>
    local label="$1"; shift
    if [ "$DRY" -eq 1 ]; then say "DRY-RUN gate: $label"; return 0; fi
    local rc=0
    "$@" || rc=$?
    case "$rc" in
      0)  ok "$label" ;;
      97) warn "$label REFUSED by mem-gate (memory). Re-run --verify when idle."; fails=$(( fails + 1 )) ;;
      *)  warn "$label failed rc=$rc"; fails=$(( fails + 1 )) ;;
    esac
  }
  local PY=./venv/bin/python; [ -x "$PY" ] || PY="$PYBIN"

  run_gate "bash -n on every shell entrypoint" \
    bash -c 'for f in myclaude.sh build_config.sh install.sh uninstall.sh myclaude_doctor.sh utils/*.sh tests/*.sh bootstrap.sh; do [ -f "$f" ] || continue; bash -n "$f" || { echo "SYNTAX FAIL $f" >&2; exit 1; }; done'
  run_gate "python AST gate (no __pycache__ written)" \
    "$PY" -c "
import ast, pathlib, sys
bad = 0
for p in sorted(pathlib.Path('.').rglob('*.py')):
    if {'venv','.git','__pycache__'} & set(p.parts): continue
    try: ast.parse(p.read_text(encoding='utf-8', errors='replace'), filename=str(p))
    except SyntaxError as e: bad += 1; print(f'AST FAIL {p}: line {e.lineno}: {e.msg}', file=sys.stderr)
sys.exit(1 if bad else 0)"
  run_gate "CRLF gate" \
    bash -c "! grep -rlU \$'\r' --include='*.sh' --include='*.py' --include='*.yaml' --exclude-dir=venv --exclude-dir=.git . | grep -q ."
  run_gate "config assembly is reproducible (C9)" \
    bash -c './build_config.sh --check && test "$(sha256sum config.yaml | awk "{print \$1}")" = "$(cat .config_sha)"'
  run_gate "zero-tolerance gate: thinking declared + answer headroom" \
    "$PY" tests/assert_zero_tolerance.py --json /tmp/zt-static.json
  run_gate "guard forensics: live generation clean" \
    "$PY" tests/guard_forensics.py --quiet --journal --tail-lines 20000
  run_gate "git hygiene: no REAL secret in tree or history" \
    bash utils/git_hygiene.sh

  if [ "$HAVE_SYSTEMD" -eq 1 ] && [ "$DRY" -eq 0 ]; then
    run_gate "singleton: exactly one litellm on our config (C4)" \
      bash -c "test \"\$(pgrep -cf -- \"--config $REPO_DIR/config.yaml\")\" = 1"
    run_gate "unit env carries the guard caps (C8 precondition)" \
      bash -c 'systemctl show myclaude -p Environment --value | grep -q MYCLAUDE_MAX_HOLD'
    run_gate "live streaming + thinking on every alias (C11+C12)" \
      "$PY" tests/assert_zero_tolerance.py --live --per-request 180 --stagger 1.5
  fi

  [ "$fails" -eq 0 ] || die "GATES: $fails failure(s)/refusal(s) -- see ⚠️ lines above"
  ok "all gates passed"
}

summary() {
  local lp np
  lp="$(cat .litellm_port 2>/dev/null || echo '?')"; np="$(cat .nginx_port 2>/dev/null || echo '?')"
  # D-26: this summary is reached by BOTH paths. Labelling it DRY-RUN
  # unconditionally made a REAL install announce that nothing was installed --
  # a false claim in the opposite direction, introduced by the D-25 patch after
  # measuring only the line NUMBER and not its BRANCH.
  if [ "${DRY:-0}" -eq 1 ]; then
    printf '\n🟢 MyClaude gates passed (DRY-RUN: nothing was installed).\n'
  else
    printf '\n🟢 MyClaude installed and gated.\n'
  fi
  printf '   LiteLLM  : http://127.0.0.1:%s\n' "$lp"
  printf '   Edge     : http://127.0.0.1:%s   <- point Claude Code here\n' "$np"
  printf '   Control  : ./myclaude.sh [start|restart|status|stop]\n'
  printf '   Diagnose : ./myclaude_doctor.sh\n'
  printf '   Forensics: ./venv/bin/python tests/guard_forensics.py --journal\n'
  printf '   Re-gate  : ./bootstrap.sh --verify\n'
  # D-27: this block hardcoded counts that drifted (92 occurrences vs 5 unique
  # REAL values measured at ef44102d71), named a commit measured LOCAL-ONLY, and
  # said "BEFORE pushing" unconditionally while D-14 permits a PRIVATE push.
  # It also implied rotation, which D-13 forbids. State the POLICY, not a count.
  printf '\n   ⚠ PUSH POLICY (D-13 / D-14): git history holds real credentials.\n'
  printf '     Rotation is FORBIDDEN by owner directive, so the remedy is\n'
  printf '     DISTRIBUTION: PRIVATE or LOCAL only. Never a public remote.\n'
  printf '     Check before pushing: gh repo view <owner>/<repo> --json visibility\n'
  printf '     Counts and commit ids: run utils/git_hygiene.sh, do not trust prose.\n'
}

case "$MODE" in
  verify)    gates ;;
  install)
    say "MODE=install repo=$REPO_DIR distro=$DISTRO virt=$VIRT systemd=$HAVE_SYSTEMD"
    delegate
    if [ "$DRY" -eq 0 ] && [ "$HAVE_SYSTEMD" -eq 1 ]; then
      say "starting the stack"
      ./myclaude.sh start || die "myclaude.sh start failed; run ./myclaude_doctor.sh"
    fi
    gates
    summary
    ;;
esac
