#!/usr/bin/env bash
# =============================================================================
# utils/vendor.sh -- the ONE writer for every third-party checkout inside MyClaude.
#
# WHY ONE WRITER
#   Paperclip, plugin packs, skill packs and MCP servers are all the same shape:
#   a pinned, gitignored git checkout under the MyClaude root. Two writers to one
#   destination is the drift this project has already paid for three times
#   (D-04/D-05). So there is ONE registry (vendor.lock.json) and ONE script.
#
# LAYOUT
#   $MYCLAUDE_DIR/<subdir>/   e.g. ./paperclip , ./vendor/ponytail
#   Every checkout is gitignored and pinned by commit. Nothing is vendored into
#   MyClaude's own history (D-14: this repo is private).
#
# THE GITLINK HAZARD, and the gate that closes it
#   An un-ignored nested git repo is staged by `git add -A` as a GITLINK (mode
#   160000), not as files: a clone then receives an EMPTY directory. So fetch
#   refuses unless `git check-ignore` passes.
#   MEASURED IN A SANDBOX, seven cases: a trailing-slash pattern matches
#   DIRECTORIES ONLY, and git decides directory-ness by lstat. A path that does
#   not exist yet is NOT a directory, so pattern "paperclip/" does NOT match the
#   query "paperclip" before the clone -- rc=1. That is a chicken-and-egg: the
#   gate demands the directory exist, only the clone creates it, and the gate
#   blocks the clone. Querying WITH a trailing slash ("paperclip/") returns 0
#   both before and after the clone, and still returns 1 when no pattern exists.
#   The gate therefore queries "$subdir/" -- never "$subdir".
#
# WHAT THIS SCRIPT DOES NOT DO
#   * It does NOT activate anything. Fetching source is not enabling it. Skills,
#     plugins and MCP servers have FOUR different activation contracts (ClawHub,
#     a plugin marketplace, an MCP registration, an npm CLI), and MCP tool
#     schemas are injected into EVERY session -- this ledger already measured one
#     catalog at 229 tools / >=876k tokens. Enabling is a separate, explicit,
#     per-item decision with a token budget, not a side effect of fetch.
#   * It does NOT run any fetched code, install any package, or touch .env,
#     systemd, nginx or /etc.
#
# EE1 / EE6 DISCIPLINE
#   git/gh/node are resolved to ABSOLUTE paths and every captured value is
#   shape-filtered, because a wrapper on this host prints an ADMIT banner on
#   stdout (measured again this session on `node --version`).
#
# EXIT CODES
#   0 ok   1 failure/refused   2 usage   3 NOT OBSERVED (tool absent)
# =============================================================================
set -uo pipefail

REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
LOCK="$REPO/vendor.lock.json"
GIT="$(type -P git 2>/dev/null || true)"
GH="$(type -P gh 2>/dev/null || true)"
NODEBIN="$(type -P node 2>/dev/null || true)"

say()  { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die()  { printf '%s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'VL_USAGE_EOF'
myclaude vendor -- pinned third-party checkouts inside the MyClaude root

COMMANDS
  list                     every registered item: kind, enabled, present, pin
  status <name>            read-only detail for one item
  fetch  <name|--all>      materialise the pinned checkout (shallow, idempotent)
  update <name>            REPORT ONLY: upstream tip vs the pin
  update <name> --pin      move the checkout AND the lock to the tip
  pin    <name>            record the checkout's current HEAD into the lock
  remove <name> [--force]  delete the checkout (refuses on local edits)
  doctor                   activation cost + hazards, read-only
  help                     this text

ALIAS
  myclaude paperclip <cmd>  ==  myclaude vendor <cmd> paperclip

NOTES
  * Fetch is NOT enable. Nothing here activates a skill, plugin or MCP server,
    runs fetched code, or installs a package. Activation is a separate explicit
    decision: MCP tool schemas enter EVERY session's context, and skill hooks
    execute shell commands.
  * Every checkout is gitignored and pinned by commit; none is committed into
    MyClaude's history.

EXIT CODES
  0 ok   1 failure or refused   2 usage   3 NOT OBSERVED (tool absent)
VL_USAGE_EOF
}

vl_py() {
  local py="$REPO/venv/bin/python"
  [ -x "$py" ] || py="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
  printf '%s' "$py"
}

vl_names() {
  [ -f "$LOCK" ] || die "missing registry: $LOCK"
  local out
  out="$( "$(vl_py)" - "$LOCK" <<'VL_NAMES'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
for k in sorted((d.get("items") or {})):
    print(k)
VL_NAMES
)"
  printf '%s\n' "$out" | grep -E '^[a-z0-9][a-z0-9._-]*$' || true
}

vl_field() {  # vl_field <name> <key>  -> one shape-filtered value
  local name="$1" key="$2" out
  out="$( "$(vl_py)" - "$LOCK" "$name" "$key" <<'VL_FIELD'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
it=(d.get("items") or {}).get(sys.argv[2]) or {}
v=it.get(sys.argv[3],"")
if isinstance(v,bool): v="true" if v else "false"
if isinstance(v,(int,float)): v=str(v)
if not isinstance(v,str): v=""
print(v.replace("\n"," ").replace("\r"," "))
VL_FIELD
)"
  printf '%s' "$out" | head -1
}

vl_set() {  # vl_set <name> <key> <value>   atomic, preserves everything else
  "$(vl_py)" - "$LOCK" "$1" "$2" "$3" <<'VL_SET'
import datetime,json,os,sys,tempfile
p,name,key,val=sys.argv[1:5]
d=json.load(open(p,encoding="utf-8"))
it=(d.get("items") or {}).get(name)
if it is None: raise SystemExit("no such item: "+name)
it[key]=val
d["updated_utc"]=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
fd,t=tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(p)),prefix=".vl.",suffix=".tmp")
with os.fdopen(fd,"w",encoding="utf-8") as f:
    json.dump(d,f,indent=2,ensure_ascii=False); f.write("\n")
os.chmod(t,os.stat(p).st_mode&0o7777); os.replace(t,p)
print("   %s.%s = %s" % (name,key,val))
VL_SET
}

need_item() {
  case "$1" in ''|*[!a-z0-9._-]*) die "invalid item name: $1" ;; esac
  vl_names | grep -qxF "$1" || die "unknown item: $1  (try: myclaude vendor list)"
  V_NAME="$1"
  V_REPO="$(vl_field "$1" repo)"
  V_HTTPS="$(vl_field "$1" https)"
  V_REF="$(vl_field "$1" ref)"
  V_COMMIT="$(vl_field "$1" commit)"
  V_SUBDIR="$(vl_field "$1" subdir)"
  V_KIND="$(vl_field "$1" kind)"
  [ -n "$V_REPO" ] && [ -n "$V_REF" ] && [ -n "$V_SUBDIR" ] || die "incomplete registry entry: $1"
  case "$V_SUBDIR" in
    ""|"."|/*|*/|*..*|*//*|*[!a-zA-Z0-9._/-]*) die "unsafe subdir: $V_SUBDIR" ;;
  esac
  case "$V_SUBDIR" in */*/*) die "subdir allows at most one slash: $V_SUBDIR" ;; esac
  V_DEST="$REPO/$V_SUBDIR"
}

require_ignored() {
  [ -e "$REPO/.git" ] || { say "   note: not a git work tree -- gitlink gate n/a"; return 0; }
  [ -n "$GIT" ] || { warn "NOT OBSERVED: git absent"; exit 3; }
  # TRAILING SLASH IS LOAD-BEARING. See the header: a dir-only pattern does not
  # match a not-yet-existing path, so querying without the slash refuses forever.
  if ! "$GIT" -C "$REPO" check-ignore -q "$V_SUBDIR/" 2>/dev/null; then
    warn "REFUSE: $V_SUBDIR/ is not gitignored in $REPO"
    warn "  An un-ignored nested repo becomes a GITLINK on 'git add -A' and a"
    warn "  clone would receive an EMPTY directory."
    warn "  Remedy:  printf '%s\\n' '$V_SUBDIR/' >> '$REPO/.gitignore'"
    exit 1
  fi
}

v_remote() { "$GIT" -C "$V_DEST" remote get-url origin 2>/dev/null || true; }
v_head()   { "$GIT" -C "$V_DEST" rev-parse HEAD 2>/dev/null | grep -E '^[0-9a-f]{40}$' | tail -1; }
v_dirty()  { "$GIT" -C "$V_DEST" status --porcelain 2>/dev/null | grep -c . || true; }

# Any GitHub remote form -> owner/repo. Strips .git, a trailing slash, and all
# six host prefixes, then lowercases (GitHub owner/repo is case-insensitive).
# Non-GitHub remotes (e.g. a local test path) pass through unchanged.
v_canon() {
  local u="$1"
  u="${u%.git}"; u="${u%/}"
  case "$u" in
    git@github.com:*)       u="${u#git@github.com:}" ;;
    ssh://git@github.com/*) u="${u#ssh://git@github.com/}" ;;
    https://github.com/*)   u="${u#https://github.com/}" ;;
    http://github.com/*)    u="${u#http://github.com/}" ;;
    git://github.com/*)     u="${u#git://github.com/}" ;;
    github.com/*)           u="${u#github.com/}" ;;
  esac
  printf '%s' "$u" | tr 'A-Z' 'a-z'
}

guard_dest() {
  [ -L "$V_DEST" ] && die "REFUSE: $V_DEST is a symlink"
  if [ -e "$V_DEST" ]; then
    [ -d "$V_DEST/.git" ] || die "REFUSE: $V_DEST exists and is not a git checkout"
    # D-97: gh repo clone writes an SSH remote WITH a .git suffix --
    # MEASURED: git@github.com:paperclipai/paperclip.git. The old patterns
    # (*github.com/$V_REPO and *github.com:$V_REPO) carry NO trailing wildcard,
    # so they must match to end-of-string and .git defeated both. Every fetch
    # after the first REFUSED, and update/pin/remove refused too. Canonicalise
    # BOTH sides to owner/repo instead of globbing the URL.
    _got="$(v_canon "$(v_remote)")"
    _want="$(v_canon "$V_REPO")"
    if [ "$_got" != "$_want" ] && [ "$(v_remote)" != "$V_HTTPS" ]; then
      die "REFUSE: $V_DEST origin is $_got; expected $_want"
    fi
  fi
  return 0
}

clone_here() {
  [ -n "$GIT" ] || { warn "NOT OBSERVED: git absent"; exit 3; }
  say "   clone $V_REPO ref=$V_REF depth=1 single-branch no-tags"
  if [ -n "$GH" ] && "$GH" auth status >/dev/null 2>&1; then
    "$GH" repo clone "$V_REPO" "$V_DEST" -- --depth 1 --single-branch --no-tags --branch "$V_REF" \
      || die "gh repo clone failed"
  else
    "$GIT" clone --depth 1 --single-branch --no-tags --branch "$V_REF" "$V_HTTPS" "$V_DEST" \
      || die "git clone failed"
  fi
}

cmd_fetch() {
  need_item "$1"; require_ignored; guard_dest
  if [ -d "$V_DEST/.git" ]; then say "   present: $V_DEST"; else clone_here; fi
  local h; h="$(v_head)"; [ -n "$h" ] || die "cannot read HEAD of $V_DEST"
  if [ -n "$V_COMMIT" ] && [ "$h" != "$V_COMMIT" ]; then
    say "   pin differs; fetching the pinned commit"
    if "$GIT" -C "$V_DEST" fetch --depth 1 origin "$V_COMMIT" >/dev/null 2>&1; then
      "$GIT" -C "$V_DEST" checkout --detach FETCH_HEAD >/dev/null 2>&1 || die "checkout failed"
      h="$(v_head)"
    else
      warn "NOT OBSERVED: server refused a shallow fetch of $V_COMMIT"
      warn "  left at $h. To move the pin: myclaude vendor update $V_NAME --pin"
      exit 1
    fi
  fi
  [ -n "$V_COMMIT" ] || vl_set "$V_NAME" commit "$h" >/dev/null
  say "   $V_NAME HEAD=$h pin=${V_COMMIT:-$h} size=$(du -sh "$V_DEST" 2>/dev/null | cut -f1)"
  say "   FETCH OK: $V_NAME"
}

cmd_status() {
  need_item "$1"
  say "== vendor status: $V_NAME =="
  say "   repo    : $V_REPO"
  say "   kind    : ${V_KIND:-source}"
  say "   ref     : $V_REF"
  say "   pin     : ${V_COMMIT:-<unpinned>}"
  say "   dest    : $V_DEST"
  if [ -e "$REPO/.git" ] && [ -n "$GIT" ]; then
    if "$GIT" -C "$REPO" check-ignore -q "$V_SUBDIR/" 2>/dev/null
    then say "   ignored : YES (no gitlink hazard)"
    else say "   ignored : NO -- fetch will REFUSE"; fi
  fi
  if [ -d "$V_DEST/.git" ]; then
    local h; h="$(v_head)"
    say "   present : YES"
    say "   HEAD    : ${h:-UNKNOWN}"
    say "   dirty   : $(v_dirty) path(s)"
    say "   size    : $(du -sh "$V_DEST" 2>/dev/null | cut -f1)"
    if [ -n "$V_COMMIT" ]; then
      [ "$h" = "$V_COMMIT" ] && say "   pin match: YES" || say "   pin match: NO"
    fi
  else
    say "   present : NO (run: myclaude vendor fetch $V_NAME)"
  fi
  say "   enabled : $(vl_field "$V_NAME" enabled)"
  say "   upstream size: $(vl_field "$V_NAME" size_kb) KB (GitHub API, at verify time)"
  say "   STATUS OK"
}

cmd_list() {
  say "== vendor registry (fetch is NOT enable) =="
  printf '   %-22s %-8s %-8s %-8s %s\n' NAME KIND ENABLED PRESENT PIN
  local n
  for n in $(vl_names); do
    need_item "$n"
    printf '   %-22s %-8s %-8s %-8s %s\n' "$n" "${V_KIND:-source}" \
      "$(vl_field "$n" enabled)" \
      "$([ -d "$V_DEST/.git" ] && echo YES || echo NO)" \
      "${V_COMMIT:0:12}"
  done
  say "   LIST OK"
}

cmd_update() {
  need_item "$1"; shift
  local pin=0
  case "${1:-}" in ""|--report) : ;; --pin) pin=1 ;; *) warn "unknown option: $1"; exit 2 ;; esac
  [ -d "$V_DEST/.git" ] || die "no checkout -- run: myclaude vendor fetch $V_NAME"
  guard_dest
  "$GIT" -C "$V_DEST" fetch --depth 1 origin "$V_REF" >/dev/null 2>&1 || die "fetch failed"
  local tip; tip="$("$GIT" -C "$V_DEST" rev-parse FETCH_HEAD 2>/dev/null | grep -E '^[0-9a-f]{40}$' | tail -1)"
  [ -n "$tip" ] || die "cannot resolve FETCH_HEAD"
  say "   current : $(v_head)"
  say "   upstream: $tip"
  [ "$pin" -eq 1 ] || { say "   REPORT ONLY -- nothing written."; return 0; }
  [ "$(v_dirty)" = "0" ] || die "REFUSE: local edits present"
  "$GIT" -C "$V_DEST" checkout --detach "$tip" >/dev/null 2>&1 || die "checkout failed"
  vl_set "$V_NAME" commit "$tip"
  say "   UPDATE OK"
}

cmd_pin() {
  need_item "$1"
  [ -d "$V_DEST/.git" ] || die "no checkout at $V_DEST"
  local h; h="$(v_head)"
  case "$h" in ''|*[!0-9a-f]*) die "refusing to pin a non-SHA: $h" ;; esac
  [ "${#h}" -eq 40 ] || die "refusing to pin a short SHA"
  vl_set "$V_NAME" commit "$h"
}

cmd_remove() {
  need_item "$1"; shift
  local force=0
  case "${1:-}" in "") : ;; --force) force=1 ;; *) warn "unknown option: $1"; exit 2 ;; esac
  [ -e "$V_DEST" ] || { say "   absent -- nothing to do"; return 0; }
  guard_dest
  if [ "$force" -eq 0 ] && [ "$(v_dirty)" != "0" ]; then
    die "REFUSE: $(v_dirty) local edit(s). Use remove $V_NAME --force to discard."
  fi
  rm -rf -- "$V_DEST" || die "remove failed"
  say "   removed: $V_DEST (registry entry kept; fetch re-materialises it)"
}

cmd_doctor() {
  say "== vendor doctor: activation cost, read-only =="
  say "   Fetching source is cheap and reversible. ACTIVATION is not:"
  say "   * MCP servers inject tool schemas into EVERY session. This ledger"
  say "     measured one catalog at 229 tools / >=876k tokens. Enabling many"
  say "     servers globally can exhaust the window before the first message."
  say "   * Skill and plugin hooks EXECUTE SHELL COMMANDS. Each enabled item is"
  say "     a supply-chain principal with shell access on every session."
  say "   * Activation contracts differ: ClawHub, plugin marketplace, MCP"
  say "     registration, npm CLI. There is no single uniform 'enable'."
  say "   git  : ${GIT:-ABSENT}"
  say "   gh   : ${GH:-ABSENT}"
  if [ -n "$NODEBIN" ]; then
    say "   node : $("$NODEBIN" --version 2>/dev/null | grep -E '^v[0-9]' | tail -1)"
  else
    say "   node : ABSENT"
  fi
  say "   enabled items: $(vl_names | while read -r n; do [ "$(vl_field "$n" enabled)" = "true" ] && echo x; done | grep -c x || true)"
  say "   DOCTOR OK"
}

case "${1:-help}" in help|-h|--help) usage; exit 0 ;; esac
cmd="$1"; shift || true
case "$cmd" in
  list)   cmd_list ;;
  doctor) cmd_doctor ;;
  status|fetch|update|pin|remove)
    [ "$#" -ge 1 ] || { warn "usage: myclaude vendor $cmd <name>"; exit 2; }
    if [ "$cmd" = "fetch" ] && [ "$1" = "--all" ]; then
      rc=0
      for n in $(vl_names); do cmd_fetch "$n" || rc=1; done
      exit "$rc"
    fi
    "cmd_$cmd" "$@" ;;
  *) warn "vendor: unknown command: $cmd"; usage >&2; exit 2 ;;
esac
