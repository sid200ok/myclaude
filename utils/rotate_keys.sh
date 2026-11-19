#!/usr/bin/env bash
# =============================================================================
# utils/rotate_keys.sh -- rotate the 6 NVIDIA keys + the LiteLLM master key.
#
# WHY THIS EXISTS
#   73 REAL key occurrences live in 90 git commits, and the master key was
#   exposed in a chat transcript. Editing .env does NOT remove git objects, so
#   the ONLY remediation is: rotate every credential, prove it changed, then
#   rewrite history. A previous attempt failed at VERIFICATION (rc=7), not at
#   writing -- so this tool is built around a fingerprint gate, not around hope.
#
# CONTRACT
#   * Refuses to run as root, and refuses to be sourced.
#   * Values are read with `read -rs` (hidden) and NEVER printed.
#   * Baseline fingerprints are captured BEFORE any write, to
#     ~/.local/state/myclaude/rotate-baseline.json (0600, outside git).
#   * .env is backed up OUTSIDE the repo, then written atomically, mode 0600.
#   * Empty input at a prompt KEEPS that key (so you can rotate incrementally).
#   * Exit 0 only if EVERY key's fingerprint differs from the baseline.
#   * Does NOT restart anything. With dynamic ports, a restart re-allocates the
#     edge port AND the new master invalidates live sessions -- do it BETWEEN
#     Claude Code sessions, then re-run `claude`.
#
# MODES
#   --rotate   (default) prompt for 6 keys, mint a new master, write, verify
#   --verify   re-check current .env against the baseline; no prompts, no writes
#   --help
# =============================================================================
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  printf 'REFUSING: run this script, do not source it.\n' >&2
  return 1
fi
set -euo pipefail
if [[ $EUID -eq 0 ]]; then
  printf 'REFUSING: run as your normal user, not root.\n' >&2; exit 2
fi

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ENVF="$REPO/.env"
STATE="${MYCLAUDE_STATE_DIR:-$HOME/.local/state/myclaude}"
BASE="$STATE/rotate-baseline.json"
PY="$REPO/venv/bin/python"; [[ -x "$PY" ]] || PY="$(command -v python3)"
MODE="${1:---rotate}"

say(){ printf '%s\n' "$*"; }
ok(){  printf '  OK   %s\n' "$*"; }
bad(){ printf '  FAIL %s\n' "$*"; }
die(){ printf '\nABORT %s\n' "$*" >&2; exit 1; }

fingerprints() {           # $1 = file, $2 = destination json
  "$PY" - "$1" "$2" <<'PYF'
import hashlib,json,re,sys
env,dest=sys.argv[1],sys.argv[2]; out={}
for l in open(env,encoding="utf-8"):
    m=re.match(r'^(NVIDIA_API_KEY_[1-6]|LITELLM_MASTER_KEY)=(.+)$',l.strip())
    if m:
        v=m.group(2).strip().strip('"').strip("'")
        out[m.group(1)]={"len":len(v),"sha12":hashlib.sha256(v.encode()).hexdigest()[:12]}
json.dump(out,open(dest,"w"),indent=2,sort_keys=True)
PYF
}

mkdir -p "$STATE"; chmod 700 "$STATE"
[[ -f "$ENVF" ]] || die ".env not found at $ENVF"

case "$MODE" in
  --help|-h) sed -n '2,32p' "$0"; exit 0 ;;
  --verify)
    [[ -f "$BASE" ]] || die "no baseline at $BASE -- run --rotate first"
    fingerprints "$ENVF" "$STATE/rotate-current.json"
    "$PY" - "$BASE" "$STATE/rotate-current.json" <<'PYV'
import json,sys
b=json.load(open(sys.argv[1])); c=json.load(open(sys.argv[2]))
bad=0
for k in sorted(set(b)|set(c)):
    ob=b.get(k,{}).get("sha12","-"); oc=c.get(k,{}).get("sha12","-")
    if ob==oc: print("  FAIL UNCHANGED %-20s %s"%(k,oc)); bad+=1
    else:      print("  OK   CHANGED   %-20s %s -> %s"%(k,ob,oc))
print("  rotation_verified: %s"%("PASS" if not bad else "FAIL (%d unchanged)"%bad))
sys.exit(1 if bad else 0)
PYV
    exit $? ;;
  --rotate) ;;
  *) die "unknown mode: $MODE" ;;
esac

# --- baseline BEFORE any write (idempotent: never overwrite an existing one) ---
if [[ ! -f "$BASE" ]]; then
  fingerprints "$ENVF" "$BASE"; chmod 600 "$BASE"
  ok "baseline captured -> $BASE"
else
  ok "baseline already present (kept) -> $BASE"
fi

say ""
say "Paste each NEW NVIDIA key (hidden). Press Enter on an empty line to KEEP it."
say "Get them at https://build.nvidia.com -- one key per slot, 6 slots."
declare -a NEW=()
for i in 1 2 3 4 5 6; do
  printf '  NVIDIA_API_KEY_%s: ' "$i"
  IFS= read -rs v || v=""
  printf '\n'
  if [[ -z "$v" ]]; then NEW+=(""); say "    (kept)"; continue; fi
  if ! printf '%s' "$v" | grep -qE '^nvapi-[A-Za-z0-9_-]{40,}$'; then
    die "NVIDIA_API_KEY_$i does not look like an NVIDIA key (nvapi- + >=40 chars). Nothing written."
  fi
  NEW+=("$v")
done
unset v

MASTER="sk-local-$(openssl rand -hex 32)"
say "  new master minted (len=${#MASTER}, value withheld)"

# --- back up OUTSIDE the repo, then write atomically ---
TS="$(date +%s)"
cp -a "$ENVF" "$STATE/env.bak.$TS"; chmod 600 "$STATE/env.bak.$TS"
ok "backup -> $STATE/env.bak.$TS"

"$PY" - "$ENVF" "$MASTER" "${NEW[@]}" <<'PYW'
import os,re,sys,tempfile
p,master=sys.argv[1],sys.argv[2]; new=sys.argv[3:9]
lines=open(p,encoding="utf-8").read().splitlines(keepends=True)
out=[]
for l in lines:
    m=re.match(r'^NVIDIA_API_KEY_([1-6])=',l)
    if m:
        i=int(m.group(1))-1
        if new[i]: out.append('NVIDIA_API_KEY_%d="%s"\n'%(i+1,new[i])); continue
    if re.match(r'^LITELLM_MASTER_KEY=',l):
        out.append('LITELLM_MASTER_KEY="%s"\n'%master); continue
    out.append(l)
fd,c=tempfile.mkstemp(prefix=".env.",dir=os.path.dirname(os.path.abspath(p)))
with os.fdopen(fd,"w",encoding="utf-8") as fh: fh.write("".join(out))
os.chmod(c,0o600); os.replace(c,p)
PYW
ok ".env written atomically (0600)"

say ""
say "Verifying against the baseline:"
bash "$0" --verify
rc=$?
say ""
if [[ $rc -eq 0 ]]; then
  ok "ALL 7 credentials rotated and proven changed"
  say "NEXT (between Claude Code sessions):"
  say "  1. Revoke the OLD keys at https://build.nvidia.com"
  say "  2. ./myclaude.sh restart        # re-allocates ports by policy"
  say "  3. ./venv/bin/python tests/probe_vision_routing.py --trials 4"
  say "  4. ./myclaude_doctor.sh"
  say "  5. utils/git_hygiene.sh         # history REAL stays >0 until the rewrite"
else
  bad "some keys unchanged -- rotate the remaining slots, then re-run --verify"
fi
exit $rc
