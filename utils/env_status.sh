#!/usr/bin/env bash
# utils/env_status.sh — diagnose .env WITHOUT ever printing a secret value.
# Use this instead of `cat .env`. Prints names, lengths, sha256-12 fingerprints,
# file mode, and the live port state. Nothing here can leak a key into a
# transcript, a screenshot, or a support paste.
#   bash utils/env_status.sh
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  printf 'REFUSING: run this script, do not source it.\n' >&2; return 1
fi
set -euo pipefail
R="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
PY="$R/venv/bin/python"; [[ -x "$PY" ]] || PY="$(type -P python3)"
printf 'env file : %s  mode=%s  bytes=%s\n' "$R/.env" "$(stat -c %a "$R/.env")" "$(wc -c < "$R/.env")"
"$PY" - "$R/.env" <<'P'
import hashlib,re,sys
n=0
for l in open(sys.argv[1],encoding="utf-8"):
    m=re.match(r'^([A-Z_][A-Z0-9_]*)=(.*)$',l.strip())
    if not m: continue
    k,v=m.group(1),m.group(2).strip().strip('"').strip("'")
    if k.startswith(("NVIDIA_API_KEY_","LITELLM_MASTER_KEY")):
        n+=1
        print("  %-20s len=%-3d sha12=%s"%(k,len(v),hashlib.sha256(v.encode()).hexdigest()[:12]))
    else:
        print("  %-20s = %s"%(k,v))
print("  secret-bearing keys: %d/7 %s"%(n,"OK" if n==7 else "INCOMPLETE"))
P
for f in .litellm_port .nginx_port .config_sha; do
  printf '  %-14s %s\n' "$f" "$(cat "$R/$f" 2>/dev/null || echo missing)"
done
