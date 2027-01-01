#!/usr/bin/env bash
# =============================================================================
# utils/rotate_keys.sh v2 -- rotate the NVIDIA keys + the LiteLLM master key.
#
# v1 -> v2 (2026-12-31, security + correctness):
#   R-1 SECRETS NEVER ON ARGV. v1 passed the new master AND all new NVIDIA keys
#       as python argv -> readable by ANY local user via /proc/<pid>/cmdline
#       while the writer ran. v2 pipes them on STDIN (same-user-only, and not
#       in ps). The python code is a fixed -c string; only the non-secret path
#       and count ride argv.
#   R-2 set -e SAFE VERIFY. v1 did `bash "$0" --verify; rc=$?` under set -e, so
#       a FAIL (exit 1) aborted the script BEFORE rc was read -- the else branch
#       was dead code and a partial rotation looked like a crash. v2 captures
#       the status with `|| rc=$?`.
#   R-3 DERIVED N (D-132). v1 hardcoded 6 slots / [1-6]. v2 derives the
#       contiguous 1..N count from .env (a 1-key install is legal).
#   R-4 D-221 note: ports are STABLE now; a restart keeps the edge port. The
#       master rotation still invalidates live sessions -> do it BETWEEN
#       Claude Code sessions, then re-run `claude`.
#
# CONTRACT (preserved): refuses root + sourcing; hidden `read -rs`; baseline
#   fingerprints BEFORE any write to ~/.local/state/myclaude (0600, outside
#   git); .env backed up OUTSIDE the repo; atomic 0600 write; empty input KEEPS
#   a key; exit 0 only if EVERY credential fingerprint differs from baseline.
#   Does NOT restart anything.
#
# MODES: --rotate (default) | --verify | --help
# =============================================================================
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  printf 'REFUSING: run this script, do not source it.\n' >&2; return 1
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

# R-3: derive the contiguous NVIDIA key count from .env (1..N).
derive_n() {
  "$PY" - "$ENVF" <<'PYN'
import re,sys
n=0; seen=set()
for l in open(sys.argv[1],encoding="utf-8"):
    m=re.match(r'^(?:export\s+)?NVIDIA_API_KEY_(\d+)=\S',l.strip())
    if m: seen.add(int(m.group(1)))
while n+1 in seen: n+=1
print(n)
PYN
}

fingerprints() {           # $1 = file, $2 = destination json (derived N)
  "$PY" - "$1" "$2" <<'PYF'
import hashlib,json,re,sys
env,dest=sys.argv[1],sys.argv[2]; out={}
for l in open(env,encoding="utf-8"):
    m=re.match(r'^(?:export\s+)?(NVIDIA_API_KEY_\d+|LITELLM_MASTER_KEY)=(.+)$',l.strip())
    if m:
        v=m.group(2).strip()
        if len(v)>=2 and v[0]==v[-1] and v[0] in "\"'": v=v[1:-1]
        out[m.group(1)]={"len":len(v),"sha12":hashlib.sha256(v.encode()).hexdigest()[:12]}
json.dump(out,open(dest,"w"),indent=2,sort_keys=True)
PYF
}

mkdir -p "$STATE"; chmod 700 "$STATE"
[[ -f "$ENVF" ]] || die ".env not found at $ENVF"
N="$(derive_n)"; [[ "$N" -ge 1 ]] || die "no contiguous NVIDIA_API_KEY_1..N in .env"

case "$MODE" in
  --help|-h) sed -n '2,40p' "$0"; exit 0 ;;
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

if [[ ! -f "$BASE" ]]; then
  fingerprints "$ENVF" "$BASE"; chmod 600 "$BASE"; ok "baseline captured -> $BASE"
else
  ok "baseline already present (kept) -> $BASE"
fi

say ""
say "Paste each NEW NVIDIA key (hidden). Enter on an empty line KEEPS that key."
say "Get them at https://build.nvidia.com -- one key per slot, $N slots."
declare -a NEW=()
for ((i=1;i<=N;i++)); do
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

TS="$(date +%s)"
cp -a "$ENVF" "$STATE/env.bak.$TS"; chmod 600 "$STATE/env.bak.$TS"
ok "backup -> $STATE/env.bak.$TS"

# R-1: secrets on STDIN (line 1 = master, lines 2..N+1 = new keys, empty=keep).
# Only the non-secret path and count ride argv. The -c code is a fixed string.
{ printf '%s\n' "$MASTER"; printf '%s\n' "${NEW[@]}"; } | "$PY" -c '
import os,re,sys,tempfile
p=sys.argv[1]; n=int(sys.argv[2])
lines=sys.stdin.read().split("\n")
master=lines[0]; new=lines[1:1+n]
while len(new)<n: new.append("")
src=open(p,encoding="utf-8").read().splitlines(keepends=True)
out=[]
for l in src:
    m=re.match(r"^(?:export\s+)?NVIDIA_API_KEY_(\d+)=",l)
    if m:
        i=int(m.group(1))-1
        if 0<=i<n and new[i]:
            out.append("NVIDIA_API_KEY_%d=\"%s\"\n"%(i+1,new[i])); continue
    if re.match(r"^(?:export\s+)?LITELLM_MASTER_KEY=",l):
        out.append("LITELLM_MASTER_KEY=\"%s\"\n"%master); continue
    out.append(l)
fd,c=tempfile.mkstemp(prefix=".env.",dir=os.path.dirname(os.path.abspath(p)))
with os.fdopen(fd,"w",encoding="utf-8") as fh: fh.write("".join(out)); fh.flush(); os.fsync(fh.fileno())
os.chmod(c,0o600); os.replace(c,p)
' "$ENVF" "$N"
ok ".env written atomically (0600)"

say ""
say "Verifying against the baseline:"
rc=0
bash "$0" --verify || rc=$?     # R-2: set -e safe
say ""
if [[ $rc -eq 0 ]]; then
  ok "ALL $((N+1)) credentials rotated and proven changed"
  say "NEXT (between Claude Code sessions):"
  say "  1. Revoke the OLD keys at https://build.nvidia.com"
  say "  2. ./myclaude.sh restart        # STABLE ports (D-221); edge stays 18080"
  say "  3. ./venv/bin/python tests/probe_vision_routing.py --trials 4"
  say "  4. ./myclaude_doctor.sh"
  say "  5. utils/git_hygiene.sh         # history REAL stays >0 until the rewrite"
else
  bad "some keys unchanged -- rotate the remaining slots, then re-run --verify"
fi
exit $rc
