#!/usr/bin/env bash
# =============================================================================
# utils/fetch_extras.sh -- vendored extras provisioning for MyClaude
# -----------------------------------------------------------------------------
# WHY THIS FILE EXISTS
#   hallmark/ and ext/rea/ are NESTED GIT REPOS and are .gitignore'd in this
#   repo (you cannot commit a nested .git without submodule machinery). So a
#   fresh `git clone` of myclaude contains NEITHER, and install.sh cannot
#   install what is not there. That breaks the project's core requirement:
#   "installable by git clone, one command, on any Linux".
#
#   This script closes that gap WITHOUT submodules: a small TRACKED lock file
#   (extras.lock.json) records upstream URL + exact commit for each extra, and
#   this script materialises them at those pins, builds REA, and installs both
#   Claude Code skills.
#
# SYSTEMIC ROLE
#   install.sh (or an operator) calls this once during provisioning. It is
#   idempotent: re-running reconciles to the lock and changes nothing else.
#   It never touches .env, config.yaml, systemd, nginx, or ~/.claude.json.
#
# MODES
#   --record    derive extras.lock.json from the extras ALREADY on this disk
#               (real origin URLs + real HEAD SHAs; nothing is guessed)
#   --install   materialise extras at the locked pins, build REA, install skills
#   --verify    read-only: confirm pins, build artefacts and skill installs
#   --help      usage
#
# SAFETY
#   * MUST BE RUN, NOT SOURCED. A source-guard below refuses, so it can never
#     take your interactive shell down with it.
#   * set -euo pipefail is safe HERE because this is an executed script.
#   * No secret is read, printed or written.
#   * REA is installed as a CLI + skill. Its MCP server is NEVER registered:
#     the catalog measures 229 tools / 3.5 MB / >=876k tokens and would break
#     every Claude session in this directory.
# =============================================================================

# --- source guard: refuse to be sourced (protects the interactive shell) ------
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  printf 'REFUSING: run this script, do not source it:  bash utils/fetch_extras.sh --help\n' >&2
  return 1
fi

set -euo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
LOCK="$REPO/extras.lock.json"
MODE="${1:---help}"

say()  { printf '%s\n' "$*"; }
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31mABORT\033[0m %s\n' "$*" >&2; exit 1; }

# Prefer the project venv python (has the pinned deps); fall back to system.
PY="$REPO/venv/bin/python"
[[ -x "$PY" ]] || PY="$(command -v python3 || true)"
[[ -n "$PY" ]] || die "no python3 available"

# D-38: EXTRA_PATHS lived here and was NEVER READ. The extras list existed in
# three places (this dead array, --record's tuple, and the lock iteration), so
# adding an extra meant editing several sites and this one looked authoritative
# while doing nothing. --record's tuple is the DISCOVERY set; --install and
# --verify derive everything from extras.lock.json, which is the single source.

usage() {
  cat <<'USAGE'
utils/fetch_extras.sh --record | --install | --verify | --help

  --record   Write extras.lock.json from the extras present on this disk.
             Run this ONCE on the machine that already has them (this box).
             Commit the resulting extras.lock.json -- it is the contract a
             fresh clone uses.
  --install  Clone/checkout each extra at its locked commit, build REA
             (npm ci && npm run build:cached), install both skills into
             ~/.claude/skills/. Idempotent.
  --verify   Read-only conformance check against the lock.

Never registers the REA MCP server. Never modifies .env/config/systemd/nginx.
USAGE
}

# --- memory headroom: this box runs an admission wrapper that blocks near 85% -
mem_check() {
  local avail
  avail="$(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  if [[ "$avail" -lt 900 ]]; then
    warn "MemAvailable=${avail}MiB is low; npm build may be blocked by MPS-ADMIT"
  else
    ok "memory headroom ${avail}MiB"
  fi
}

# --- derive the lock from what is actually on disk ---------------------------
record_mode() {
  say "== RECORD: deriving pins from the live nested repos =="
  "$PY" - "$REPO" "$LOCK" <<'PYREC'
import json, os, subprocess, sys
repo, lock = sys.argv[1], sys.argv[2]
entries = {}
for rel in ("hallmark", "ext/rea"):
    d = os.path.join(repo, rel)
    if not os.path.isdir(os.path.join(d, ".git")):
        print("  SKIP %s (no nested .git)" % rel); continue
    def git(*a):
        return subprocess.run(["git", "-C", d, *a], capture_output=True,
                              text=True, check=True).stdout.strip()
    url = git("config", "--get", "remote.origin.url")
    # v1.1: an SSH pin cannot be cloned anonymously. "One command install on
    # any Linux" must not depend on the operator's private key, so normalise
    # GitHub SSH remotes to HTTPS. Non-GitHub remotes are preserved verbatim.
    if url.startswith("git@github.com:"):
        url = "https://github.com/" + url.split(":", 1)[1]
    elif url.startswith("ssh://git@github.com/"):
        url = "https://github.com/" + url.split("ssh://git@github.com/", 1)[1]
    sha = git("rev-parse", "HEAD")
    entries[rel] = {"url": url, "commit": sha}
    print("  pinned %-10s %s @ %s" % (rel, url, sha[:12]))
if not entries:
    print("ABORT: no extras found to record"); raise SystemExit(1)
doc = {"schema": 1,
       "note": "Vendored extras. gitignored nested repos; materialised by utils/fetch_extras.sh",
       "extras": entries}
with open(lock, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True); fh.write("\n")
print("  wrote %s" % lock)
PYREC
  if git -C "$REPO" check-ignore -q extras.lock.json 2>/dev/null; then
    bad "extras.lock.json is GIT-IGNORED -- a fresh clone would not receive it"
    die "add an exception for extras.lock.json before committing"
  fi
  ok "extras.lock.json is TRACKABLE (commit it)"
}

# --- materialise one extra at its pin ----------------------------------------
# v1.1: defence in depth -- normalise at clone time too, so a hand-edited or
# pre-v1.1 lock carrying an SSH URL still clones anonymously.
normalise_url() {
  printf '%s' "$1" | sed -E 's#^git@github\.com:#https://github.com/#; s#^ssh://git@github\.com/#https://github.com/#'
}

fetch_one() {
  local rel="$1" url="$2" sha="$3" dir="$REPO/$1"
  url="$(normalise_url "$url")"
  if [[ ! -d "$dir/.git" ]]; then
    say "  cloning $rel"
    mkdir -p -- "$(dirname -- "$dir")"
    git clone --quiet "$url" "$dir" || die "clone failed: $url"
  fi
  local have
  have="$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo none)"
  if [[ "$have" != "$sha" ]]; then
    say "  reconciling $rel -> ${sha:0:12}"
    git -C "$dir" fetch --quiet origin || die "fetch failed: $rel"
    git -C "$dir" checkout --quiet --detach "$sha" || die "checkout failed: $rel @ $sha"
  fi
  ok "$rel @ $(git -C "$dir" rev-parse --short HEAD)"
}

build_rea() {
  local d="$REPO/ext/rea"
  [[ -d "$d" ]] || die "ext/rea missing after fetch"
  command -v npm >/dev/null 2>&1 || die "npm not found (install Node.js >= 20)"
  if [[ ! -d "$d/node_modules" ]]; then
    say "  REA: npm ci (first build, several minutes)"
    ( cd "$d" && npm ci --no-audit --no-fund ) || die "npm ci failed in ext/rea"
  else
    ok "REA: node_modules present"
  fi
  say "  REA: npm run build:cached"
  ( cd "$d" && npm run build:cached ) || die "REA build failed"
  # Prove the compiled runtime actually answers, rather than trusting the build.
  if timeout 40 node "$d/scripts/rea.mjs" --help >/dev/null 2>&1; then
    ok "REA runtime answers --help"
  else
    die "REA built but the runtime does not answer --help"
  fi
}

# ---------------------------------------------------------------------------
# GitHub MCP server: the SOURCE is committed in this repo (owner directive),
# but the 29M release binary is NOT. This materialises it from the pinned
# release and verifies it against github-mcp.lock.json. Plain HTTPS -- no gh,
# no Go toolchain, no auth needed for a public release asset.
# ---------------------------------------------------------------------------
materialise_github() {
  local lock="$REPO/github-mcp.lock.json" d="$REPO/github-mcp-server"
  if [[ ! -f "$lock" ]]; then
    warn "github-mcp.lock.json absent -- skipping GitHub MCP binary"
    return 0
  fi
  local tag arch asset want sha
  tag="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1]))['release_tag'])" "$lock")"
  want="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1])).get('binary_sha256') or '')" "$lock")"
  case "$(uname -m)" in
    x86_64|amd64) arch=x86_64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) warn "unsupported arch $(uname -m) for GitHub MCP"; return 0 ;;
  esac
  asset="github-mcp-server_Linux_${arch}.tar.gz"
  mkdir -p "$d/bin"
  if [[ -x "$d/bin/github-mcp-server" ]]; then
    sha="$(sha256sum "$d/bin/github-mcp-server" | cut -d' ' -f1)"
    if [[ -n "$want" && "$sha" == "$want" ]]; then
      ok "GitHub MCP binary present and sha256 matches the lock"
      return 0
    fi
    warn "GitHub MCP binary present but sha differs -- re-downloading"
  fi
  local t url
  t="$(mktemp -d)"
  url="https://github.com/github/github-mcp-server/releases/download/${tag}/${asset}"
  say "  GitHub MCP: downloading ${asset} (${tag})"
  if ! curl -fsSL --max-time 300 -o "$t/$asset" "$url"; then
    rm -rf -- "$t"; die "download failed: $url"
  fi
  tar -xzf "$t/$asset" -C "$t" || { rm -rf -- "$t"; die "extract failed: $asset"; }
  local b
  b="$(find "$t" -type f -name github-mcp-server | head -1)"
  [[ -n "$b" ]] || { rm -rf -- "$t"; die "binary not found inside $asset"; }
  sha="$(sha256sum "$b" | cut -d' ' -f1)"
  if [[ -n "$want" && "$arch" == "x86_64" && "$sha" != "$want" ]]; then
    rm -rf -- "$t"; die "sha256 MISMATCH for $asset (want $want got $sha) -- refusing to install"
  fi
  if [[ "$arch" != "x86_64" ]]; then
    warn "arch=$arch is not the pinned arch; sha256=$sha recorded but not pinned"
  fi
  install -m 755 "$b" "$d/bin/github-mcp-server"
  rm -rf -- "$t"
  ok "GitHub MCP binary installed (sha256 ${sha:0:12})"
}

install_skills() {
  local dest="$HOME/.claude/skills"
  mkdir -p -- "$dest"
  # Hallmark: its own repo carries skills/hallmark/SKILL.md
  if [[ -f "$REPO/hallmark/skills/hallmark/SKILL.md" ]]; then
    mkdir -p -- "$dest/hallmark"
    cp -a "$REPO/hallmark/skills/hallmark/." "$dest/hallmark/"
    ok "skill installed: hallmark"
  else
    warn "hallmark/skills/hallmark/SKILL.md absent -- skipped"
  fi
  # D-38: OUR tracked skills. project_orchestrator was created and committed but
  # omitted here, so a fresh clone received TWO of THREE. Enumerate the tracked
  # directory instead of naming each one, so a new skill cannot be forgotten.
  local sdir sname
  for sdir in "$REPO"/skills/*/; do
    [[ -f "$sdir/SKILL.md" ]] || continue
    sname="$(basename -- "$sdir")"
    mkdir -p -- "$dest/$sname"
    cp -a "$sdir." "$dest/$sname/"
    ok "skill installed: $sname"
  done
}

# --- refuse to leave the REA MCP hazard armed --------------------------------
mcp_guard() {
  "$PY" - <<'PYMCP'
import json, os
p = os.path.expanduser("~/.claude.json")
hits = []
try:
    d = json.load(open(p, encoding="utf-8"))
    if "rea" in (d.get("mcpServers") or {}): hits.append("GLOBAL")
    for k, v in (d.get("projects") or {}).items():
        if "rea" in (v.get("mcpServers") or {}): hits.append("project:" + k)
except FileNotFoundError:
    pass
except Exception as e:
    print("  WARN could not read ~/.claude.json: %s" % e); raise SystemExit(0)
if hits:
    print("  \033[31mFAIL\033[0m REA MCP registered at: %s" % ", ".join(hits))
    print("       Remove it:  claude mcp remove rea -s local")
    print("       229 tools / 3.5 MB / >=876k tokens will break every session here.")
    raise SystemExit(1)
print("  \033[32mOK\033[0m   REA MCP not registered (CLI+skill architecture intact)")
PYMCP
}

install_mode() {
  [[ -f "$LOCK" ]] || die "no extras.lock.json -- run --record on the source machine first"
  say "== INSTALL: materialising extras at the locked pins =="
  mem_check
  while IFS=$'\t' read -r rel url sha; do
    [[ -n "$rel" ]] || continue
    fetch_one "$rel" "$url" "$sha"
  done < <("$PY" - "$LOCK" <<'PYREAD'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
for rel, e in sorted(d["extras"].items()):
    print("%s\t%s\t%s" % (rel, e["url"], e["commit"]))
PYREAD
)
  build_rea
  materialise_github
  install_skills
  mcp_guard || die "REA MCP hazard is armed -- disarm it, then re-run --verify"
  say ""
  ok "extras provisioned. Next: ./myclaude.sh restart && ./myclaude_doctor.sh"
}

verify_mode() {
  [[ -f "$LOCK" ]] || die "no extras.lock.json"
  say "== VERIFY (read-only) =="
  local rc=0
  while IFS=$'\t' read -r rel url sha; do
    [[ -n "$rel" ]] || continue
    local dir="$REPO/$rel" have
    have="$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo none)"
    if [[ "$have" == "$sha" ]]; then ok "$rel pin matches ${sha:0:12}"
    else bad "$rel pin drift: have=${have:0:12} want=${sha:0:12}"; rc=1; fi
  done < <("$PY" - "$LOCK" <<'PYREAD2'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
for rel, e in sorted(d["extras"].items()):
    print("%s\t%s\t%s" % (rel, e["url"], e["commit"]))
PYREAD2
)
  [[ -d "$REPO/ext/rea/node_modules" ]] && ok "REA node_modules present" || { bad "REA not installed"; rc=1; }
  timeout 40 node "$REPO/ext/rea/scripts/rea.mjs" --help >/dev/null 2>&1 \
    && ok "REA runtime answers" || { bad "REA runtime silent"; rc=1; }
  # D-38: verify every skill the repo ships, not a hardcoded pair.
  local -a want_skills=(hallmark)
  local sdir
  for sdir in "$REPO"/skills/*/; do
    [[ -f "$sdir/SKILL.md" ]] && want_skills+=("$(basename -- "$sdir")")
  done
  for s in "${want_skills[@]}"; do
    [[ -f "$HOME/.claude/skills/$s/SKILL.md" ]] && ok "skill present: $s" || { bad "skill missing: $s"; rc=1; }
  done
  # D-49: existence is not conformance. [[ -f ]] passes a ZERO-BYTE SKILL.md,
  # and it never compares the installed copy to the tracked source. MEASURED
  # 2026-11-27 globally: 27 zero-byte + 7 no-frontmatter + 17 no-SKILL.md = 51
  # broken entries, all foreign. This verifier would have certified every one.
  # Now, for the skills THIS repo ships only: parse frontmatter, compare bytes,
  # and report BOTH quantities so the wrong one cannot decide a budget again.
  local sk_out sk_rc
  sk_out="$("$PY" - "$REPO" "$HOME/.claude/skills" <<'PYSK'
import os, re, sys
repo, dest = sys.argv[1], sys.argv[2]
sd = os.path.join(repo, "skills")
pairs = []
if os.path.isdir(sd):
    for n in sorted(os.listdir(sd)):
        p = os.path.join(sd, n, "SKILL.md")
        if os.path.isfile(p): pairs.append((n, p, "tracked"))
# D-50: hallmark is VENDORED, not tracked. install_skills() copies it from
# hallmark/skills/hallmark/, and the existence loop above already includes it.
# D-49 enumerated only skills/*/, so the LARGEST skill (18 KB) and the only one
# installed from a gitignored nested repo got an EXISTENCE check only -- exactly
# the zero-byte / drift hazard this block exists to catch. Scope mismatch, D-23.
hp = os.path.join(repo, "hallmark", "skills", "hallmark", "SKILL.md")
if os.path.isfile(hp): pairs.append(("hallmark", hp, "vendored"))
bad = 0; fm = 0; fb = 0
for n, src, kind in pairs:
    dst = os.path.join(dest, n, "SKILL.md")
    raw = open(src, "rb").read()
    txt = raw.decode("utf-8", "replace")
    fb += len(raw)
    m = re.match(r"^---\s*\n(.*?)\n---", txt, re.S)
    nm = re.search(r"^name:\s*(.+)$", m.group(1), re.M) if m else None
    de = re.search(r"^description:\s*(.+)$", m.group(1), re.M) if m else None
    if not (nm and de):
        print("  FAIL %s (%s): no frontmatter name+description -- UNDISCOVERABLE" % (n, kind)); bad += 1; continue
    fm += len(nm.group(1).encode()) + len(de.group(1).encode())
    if not os.path.isfile(dst):
        print("  FAIL %s (%s): not installed" % (n, kind)); bad += 1; continue
    if open(dst, "rb").read() != raw:
        print("  FAIL %s (%s): installed copy DRIFTED from source" % (n, kind)); bad += 1; continue
    print("  OK   %s (%s): frontmatter valid, installed copy identical" % (n, kind))
print("  MEASURED installed skills=%d (tracked=%d vendored=%d)  discovery surface=%d B  file bytes=%d B"
      % (len(pairs), sum(1 for x in pairs if x[2]=="tracked"),
         sum(1 for x in pairs if x[2]=="vendored"), fm, fb))
print("  (discovery surface = frontmatter name+description, the progressive-")
print("   disclosure cost. File bytes are NOT resident context. Budget the first.)")
# D-51: a status label in CATALOG.md is a CLAIM ABOUT THE TREE. Eight rows once
# said first-party while skills/ held two unrelated directories. Demoting them
# was a one-time edit; nothing enforced the legend. Now the verifier does.
cat = os.path.join(sd, "CATALOG.md")
if os.path.isfile(cat):
    claimed = []
    for line in open(cat, encoding="utf-8"):
        if "| first-party |" in line:
            cells = [c.strip() for c in line.split("|")]
            if len(cells) > 2 and cells[1]:
                claimed.append(cells[1].strip("` *"))
    unbacked = [c for c in claimed
                if not os.path.isfile(os.path.join(sd, c, "SKILL.md"))]
    print("  CATALOG first-party=%d  unbacked=%d" % (len(claimed), len(unbacked)))
    # D-55: rows->files is only half the contract. Two shipped tracked skills
    # (project_orchestrator, reverse_engineer) had NO catalog row in two
    # consecutive measurements and the gate could not see them, because it only
    # walked the rows. They are integration pieces, deliberately outside the
    # capability roadmap -- so this is an ADVISORY, not a failure. But it must be
    # printed, or the next session re-discovers it and calls it a defect.
    listed = set()
    for line in open(cat, encoding="utf-8"):
        cells = [c.strip() for c in line.split("|")]
        if len(cells) > 2 and cells[1]:
            listed.add(cells[1].strip("` *"))
    orphans = sorted(d for d in os.listdir(sd)
                     if os.path.isfile(os.path.join(sd, d, "SKILL.md"))
                     and d not in listed)
    print("  CATALOG shipped-without-row=%d %s" % (len(orphans), orphans or ""))
    if orphans:
        print("       ADVISORY: integration skills, outside the capability roadmap.")
        print("       Not a failure. Rows->files is gated above; files->rows is reported here.")
    for c in unbacked:
        print("  FAIL CATALOG claims first-party but skills/%s/SKILL.md is ABSENT" % c)
    bad += len(unbacked)
sys.exit(1 if bad else 0)
PYSK
)" && sk_rc=0 || sk_rc=$?
  printf '%s\n' "$sk_out"
  [[ "$sk_rc" -eq 0 ]] || rc=1
  if [[ -f "$REPO/github-mcp.lock.json" ]]; then
    local gw gs
    gw="$("$PY" -c "import json,sys;print(json.load(open(sys.argv[1])).get('binary_sha256') or '')" "$REPO/github-mcp.lock.json")"
    if [[ -x "$REPO/github-mcp-server/bin/github-mcp-server" ]]; then
      gs="$(sha256sum "$REPO/github-mcp-server/bin/github-mcp-server" | cut -d' ' -f1)"
      if [[ -n "$gw" && "$gs" == "$gw" ]]; then ok "GitHub MCP binary sha256 matches lock"
      else bad "GitHub MCP binary sha drift: ${gs:0:12} vs ${gw:0:12}"; rc=1; fi
    else bad "GitHub MCP binary missing -- run --install"; rc=1; fi
    [[ -x "$REPO/utils/github_mcp_run.sh" ]] && ok "GitHub MCP wrapper executable" \
      || { bad "utils/github_mcp_run.sh missing/not executable"; rc=1; }
  fi
  mcp_guard || rc=1
  [[ $rc -eq 0 ]] && ok "extras VERIFY PASS" || bad "extras VERIFY FAIL"
  return $rc
}

case "$MODE" in
  --record)  record_mode ;;
  --install) install_mode ;;
  --verify)  verify_mode ;;
  --help|-h) usage ;;
  *) usage; die "unknown mode: $MODE" ;;
esac
