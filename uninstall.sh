#!/bin/bash
# =============================================================================
# MyClaude Uninstallation Script — v2.0
#
# FIVE DEFECTS FIXED, each read in v1 rather than assumed:
#  GG1 create_backup did `cp -r $INSTALL_DIR /tmp/...` — that copied .env (LIVE
#      KEYS) into /tmp plus venv + github-mcp-server + hallmark + node_modules:
#      >1 GB into tmpfs (= RAM) on a 10.9 GB box under MPS admission. It could
#      OOM the machine DURING uninstall and it leaked secrets. Now: small
#      critical set only, into ~/.local/state/myclaude, mode 0700.
#  GG2 v1 left the `github` user-scope MCP registration in ~/.claude.json
#      pointing at utils/github_mcp_run.sh. After removal EVERY Claude Code
#      session errored on a missing command. Now removed by file edit + verify.
#  GG3 v1 left ~/.claude/skills/*, the whole myclaude.service.d/ directory, and
#      conf.d/myclaude-limit.conf ("preserved for safety" — but that zone is
#      OURS). Now removed. 99-memory.conf is MPS's and is NEVER touched.
#  GG4 v1 prompted `read -rp` (hangs with no TTY) and asked to DELETE the tree.
#      Owner directive: never lose the API keys. Default is now PRESERVE;
#      deletion needs --purge-dir AND typing PURGE, after a backup.
#  GG5 v1 never knew about the two orphan zones hand-added to nginx.conf by the
#      retired architecture. Removed here, gated on nginx -t with auto-revert.
#
# WHAT IT WILL NEVER DO
#   * Delete .env unless --purge-dir is given AND confirmed, and only after a
#     0600 backup outside the repo.
#   * Touch another site's nginx config, another unit's drop-in, or MPS files.
#   * Disable nginx system-wide unless MyClaude was its only enabled site.
# =============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log_info(){ echo -e "${BLUE}[INFO]${NC} $*"; }
log_success(){ echo -e "${GREEN}[OK]${NC} $*"; }
log_warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error(){ echo -e "${RED}[ERROR]${NC} $*"; }

SERVICE_NAME="myclaude"
# JJ1: logname needs a utmp entry, which WSL often lacks, and "exactly one
# entry in /home" is false on this box (two entries). Both failed silently and
# left SERVICE_USER empty -> USER_HOME=/home/ -> every user-scoped path wrong.
# Ordered resolution, each step independent of utmp:
ORIGINAL_USER="${SUDO_USER:-}"
if [[ -z "$ORIGINAL_USER" ]]; then
    _ln="$(logname 2>/dev/null || true)"
    [[ -n "$_ln" && "$_ln" != "root" ]] && ORIGINAL_USER="$_ln"
fi
if [[ -z "$ORIGINAL_USER" ]]; then
    _id="$(id -un 2>/dev/null || true)"
    [[ -n "$_id" && "$_id" != "root" ]] && ORIGINAL_USER="$_id"
fi
SERVICE_USER="${MYCLAUDE_SERVICE_USER:-$ORIGINAL_USER}"
if [[ -z "$SERVICE_USER" || "$SERVICE_USER" == "root" ]]; then
    # Last resort: who owns the installation tree. Correct under sudo too.
    _own="$(stat -c %U "${MYCLAUDE_INSTALL_DIR:-$HOME/myclaude}" 2>/dev/null || true)"
    [[ -n "$_own" && "$_own" != "root" ]] && SERVICE_USER="$_own"
fi
USER_HOME="$(getent passwd "$SERVICE_USER" 2>/dev/null | cut -d: -f6 || true)"
if [[ -z "$USER_HOME" && -n "$SERVICE_USER" && -d "/home/$SERVICE_USER" ]]; then
    USER_HOME="/home/$SERVICE_USER"
fi
USER_HOME="${USER_HOME%/}"          # normalize: /home/ -> /home (rejected below)
INSTALL_DIR="${MYCLAUDE_INSTALL_DIR:-$USER_HOME/myclaude}"
STATE_DIR="$USER_HOME/.local/state/myclaude"
SKIP_BACKUP="${SKIP_BACKUP:-false}"
ASSUME_YES=false
PURGE_DIR=false
DRY_RUN=false
BACKUP_DIR=""

usage(){
    cat <<EOF
Usage: sudo $0 [OPTIONS]

  --dir DIR         Installation directory (default: \$HOME/myclaude)
  --skip-backup     Skip the pre-uninstall backup
  --yes             Non-interactive (also automatic when stdin is not a TTY)
  --purge-dir       ALSO delete the installation directory. Requires --yes or
                    typing PURGE. A 0600 backup of .env is taken FIRST.
  --dry-run         Print exactly what would be removed. Touches NOTHING.
  --help            This text

DEFAULT BEHAVIOUR: services, unit, drop-in, nginx render, logrotate, launcher,
MCP registrations and MyClaude skills are removed. The installation directory
and its .env are PRESERVED.
EOF
    exit "${1:-0}"
}

parse_args(){
    while [[ $# -gt 0 ]]; do
        case $1 in
            --dir) INSTALL_DIR="$2"; shift 2 ;;
            --skip-backup) SKIP_BACKUP="true"; shift ;;
            --yes|-y) ASSUME_YES=true; shift ;;
            --purge-dir) PURGE_DIR=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --help|-h) usage ;;
            *) log_error "Unknown option: $1"; usage 2 ;;
        esac
    done
    [[ -t 0 ]] || ASSUME_YES=true
}

# JJ2: a rehearsal must not under-report. Validate resolution BEFORE the
# dry-run branch, and refuse rather than print paths under a bogus home.
require_resolved_user(){
    [[ -n "$SERVICE_USER" && "$SERVICE_USER" != "root" ]] || {
        log_error "cannot resolve the invoking user; set MYCLAUDE_SERVICE_USER=<user>"; exit 1; }
    [[ "$USER_HOME" == /* && "$USER_HOME" != "/" && "$USER_HOME" != "/home" && -d "$USER_HOME" ]] || {
        log_error "cannot resolve a usable home for '$SERVICE_USER' (got '$USER_HOME')"; exit 1; }
}

check_root(){ [[ $EUID -eq 0 ]] || { log_error "must run as root (use sudo)"; exit 1; }
    [[ -n "$SERVICE_USER" && "$SERVICE_USER" != "root" ]] || {
        log_error "cannot resolve the service user; set MYCLAUDE_SERVICE_USER"; exit 1; }
}

create_backup(){
    [[ "$SKIP_BACKUP" == "true" ]] && { log_warn "backup skipped as requested"; return 0; }
    BACKUP_DIR="$STATE_DIR/uninstall-backup-$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
    # SMALL critical set only. venv / vendored trees are reproducible and huge.
    for f in .env .env.example config_base.yaml config.yaml .litellm_port .nginx_port .config_sha \
             extras.lock.json github-mcp.lock.json; do
        [[ -f "$INSTALL_DIR/$f" ]] && cp -a "$INSTALL_DIR/$f" "$BACKUP_DIR/" || true
    done
    [[ -d "$INSTALL_DIR/models" ]] && cp -a "$INSTALL_DIR/models" "$BACKUP_DIR/" || true
    mkdir -p "$BACKUP_DIR/etc"
    for f in "/etc/systemd/system/${SERVICE_NAME}.service" \
             "/etc/systemd/system/${SERVICE_NAME}.service.d/myclaude.conf" \
             /etc/nginx/sites-available/myclaude /etc/nginx/conf.d/myclaude-limit.conf \
             /etc/nginx/nginx.conf /etc/logrotate.d/myclaude-guard /etc/logrotate.d/myclaude \
             /usr/local/bin/myclaude; do
        [[ -f "$f" ]] && cp -a "$f" "$BACKUP_DIR/etc/$(basename "$f")" || true
    done
    [[ -f "$USER_HOME/.claude.json" ]] && cp -a "$USER_HOME/.claude.json" "$BACKUP_DIR/claude.json" || true
    chmod -R go-rwx "$BACKUP_DIR"
    chown -R "$SERVICE_USER:$SERVICE_USER" "$STATE_DIR" "$BACKUP_DIR" 2>/dev/null || true
    log_success "backup (small set, 0700, outside git): $BACKUP_DIR"
}

remove_mcp_registrations(){
    local cj="$USER_HOME/.claude.json"
    [[ -f "$cj" ]] || { log_info "no ~/.claude.json — nothing to unregister"; return 0; }
    # HH4: Claude Code rewrites ~/.claude.json while it runs. A concurrent edit
    # can lose either our removal or its state. Warn, proceed, then VERIFY by
    # re-reading -- and say so plainly if the registration came back.
    if pgrep -u "$SERVICE_USER" -f 'claude' >/dev/null 2>&1; then
        log_warn "a Claude Code process is RUNNING for $SERVICE_USER"
        log_warn "  it may rewrite ~/.claude.json and undo this removal."
        log_warn "  close your Claude sessions and re-run to be certain."
    fi
    log_info "Removing MyClaude MCP registrations (github, rea)..."
    python3 - "$cj" "$SERVICE_USER" <<'PY'
import json,os,sys
p,owner=sys.argv[1],sys.argv[2]
d=json.load(open(p,encoding="utf-8")); removed=[]
for name in ("github","rea"):
    if name in (d.get("mcpServers") or {}):
        d["mcpServers"].pop(name); removed.append("global:"+name)
    for proj,v in (d.get("projects") or {}).items():
        if name in (v.get("mcpServers") or {}):
            v["mcpServers"].pop(name); removed.append("%s:%s"%(proj,name))
if removed:
    tmp=p+".tmp"
    json.dump(d,open(tmp,"w",encoding="utf-8"),indent=2)
    os.chmod(tmp,os.stat(p).st_mode & 0o7777); os.replace(tmp,p)
print("  removed:", removed or "none")
# verify by RE-READING, never by trusting the write
d2=json.load(open(p,encoding="utf-8"))
left=[n for n in ("github","rea") if n in (d2.get("mcpServers") or {})]
for proj,v in (d2.get("projects") or {}).items():
    left += ["%s:%s"%(proj,n) for n in ("github","rea") if n in (v.get("mcpServers") or {})]
print("  file-verified remaining:", left or "NONE")
PY
    chown "$SERVICE_USER:$SERVICE_USER" "$cj" 2>/dev/null || true
    log_success "MCP registrations cleared"
}

remove_skills(){
    log_info "Removing MyClaude skills (only ours)..."
    for s in hallmark reverse_engineer project_orchestrator; do
        if [[ -d "$USER_HOME/.claude/skills/$s" ]]; then
            rm -rf -- "$USER_HOME/.claude/skills/$s"
            log_info "  removed skill: $s"
        fi
    done
    log_success "Skills removed (other skills untouched)"
}

stop_services(){
    log_info "Stopping MyClaude service..."
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    log_success "Service stopped"
}

remove_systemd(){
    log_info "Removing systemd unit and OUR drop-in only..."
    rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
    local d="/etc/systemd/system/${SERVICE_NAME}.service.d"
    if [[ -d "$d" ]]; then
        rm -f "$d/myclaude.conf"
        # 99-memory.conf belongs to the Memory Protection System. Leave it.
        if [[ -z "$(ls -A "$d" 2>/dev/null)" ]]; then rmdir "$d"; log_info "  drop-in dir removed (empty)"
        else log_warn "  drop-in dir kept — foreign files remain: $(ls -A "$d" | paste -sd, -)"; fi
    fi
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
    log_success "systemd cleaned"
}

remove_nginx(){
    log_info "Removing nginx render, our zone, and the retired orphan zones..."
    # HH2: v2.0 reverted ONLY the nginx.conf orphan edit. The larger removals
    # (site + zone) had no rollback, so a foreign site referencing api_key_limit
    # would leave nginx broken after uninstall. Save ALL FOUR, restore ALL FOUR.
    local save f flat
    save="$(mktemp -d)"
    local -a FILES=(/etc/nginx/sites-enabled/myclaude
                    /etc/nginx/sites-available/myclaude
                    /etc/nginx/conf.d/myclaude-limit.conf
                    /etc/nginx/nginx.conf)
    for f in "${FILES[@]}"; do
        if [[ -e "$f" || -L "$f" ]]; then
            flat="${f//\//_}"; cp -a "$f" "$save/$flat"
        fi
    done
    rm -f /etc/nginx/sites-enabled/myclaude /etc/nginx/sites-available/myclaude
    rm -f /etc/nginx/conf.d/myclaude-limit.conf
    if grep -qE 'zone=(myclaude_global|myclaude_apikey):' /etc/nginx/nginx.conf 2>/dev/null; then
        if nginx -T 2>/dev/null | grep -qE 'limit_req zone=(myclaude_global|myclaude_apikey)\b'; then
            log_warn "  orphan zones ARE referenced by some site — leaving them alone"
        else
            python3 - <<'PYN'
import re
p="/etc/nginx/nginx.conf"; s=open(p).read()
s=re.sub(r'[ \t]*#[^\n]*MyClaude Rate Limiting Zones[^\n]*\n','',s)
s=re.sub(r'[ \t]*limit_req_zone[^\n]*zone=(myclaude_global|myclaude_apikey):[^\n]*\n','',s)
open(p,"w").write(s)
PYN
            log_info "  orphan zones removed"
        fi
    fi
    if nginx -t >/dev/null 2>&1; then
        if systemctl is-active --quiet nginx; then systemctl reload nginx; fi
        rm -rf -- "$save"
        log_success "nginx configuration removed and reloaded"
    else
        log_error "nginx -t FAILED after removal — RESTORING all four artifacts"
        nginx -t 2>&1 | sed 's/^/     /' | tail -6
        for f in "${FILES[@]}"; do
            flat="${f//\//_}"
            if [[ -e "$save/$flat" || -L "$save/$flat" ]]; then
                mkdir -p "$(dirname "$f")"; cp -a "$save/$flat" "$f"
            fi
        done
        rm -rf -- "$save"
        if nginx -t >/dev/null 2>&1; then
            systemctl is-active --quiet nginx && systemctl reload nginx
            log_warn "nginx restored to its pre-uninstall state — remove the foreign reference first"
        else
            log_error "nginx STILL failing after restore — inspect: sudo nginx -t"
        fi
    fi
    local n; n="$(find /etc/nginx/sites-enabled/ -type l 2>/dev/null | wc -l)"
    if [[ "$n" -eq 0 ]]; then
        log_info "no sites left enabled — stopping nginx (disable it yourself if desired)"
        systemctl stop nginx 2>/dev/null || true
    fi
}

remove_logrotate(){
    log_info "Removing logrotate configuration..."
    rm -f /etc/logrotate.d/myclaude-guard /etc/logrotate.d/myclaude
    log_success "logrotate removed"
}

remove_launcher(){
    rm -f /usr/local/bin/myclaude
    # II1 counterpart: remove the rc hook we added, leaving any hand-written
    # claude() alone. Marker-scoped, backed up.
    local rc="$USER_HOME/.bashrc" mark="# MyClaude: Claude Code edge wrapper"
    if [[ -f "$rc" ]] && grep -qF "$mark" "$rc"; then
        cp -a "$rc" "$rc.myclaude-bak.$(date +%s)"
        python3 - "$rc" "$mark" <<'PYRC'
import sys
p,mark=sys.argv[1],sys.argv[2]
out=[]; skip=False
for l in open(p,encoding="utf-8"):
    if l.rstrip("\n")==mark: skip=True; continue
    if skip and "claude_wrapper.sh" in l: skip=False; continue
    skip=False; out.append(l)
open(p,"w",encoding="utf-8").write("".join(out))
PYRC
        chown "$SERVICE_USER:$SERVICE_USER" "$rc" 2>/dev/null || true
        log_info "  rc hook removed from $rc"
    fi
    log_success "Launcher removed"
}

cleanup_tmp(){
    rm -f /tmp/myclaude*.lock 2>/dev/null || true
    rm -rf /tmp/myclaude 2>/dev/null || true
    log_success "Temp files cleaned"
}

maybe_purge_dir(){
    if [[ "$PURGE_DIR" != "true" ]]; then
        log_success "Installation directory PRESERVED: $INSTALL_DIR (.env intact)"
        return 0
    fi
    [[ -d "$INSTALL_DIR" ]] || { log_warn "directory not found: $INSTALL_DIR"; return 0; }
    if [[ "$ASSUME_YES" != "true" ]]; then
        echo -n "Type PURGE to delete $INSTALL_DIR (including .env): "
        read -r r; [[ "$r" == "PURGE" ]] || { log_warn "not confirmed — preserved"; return 0; }
    fi
    [[ -f "$INSTALL_DIR/.env" ]] && { mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
        cp -a "$INSTALL_DIR/.env" "$STATE_DIR/env.pre-purge.$(date +%s)"
        chmod 600 "$STATE_DIR"/env.pre-purge.* ; chown -R "$SERVICE_USER:$SERVICE_USER" "$STATE_DIR" 2>/dev/null || true
        log_info ".env backed up to $STATE_DIR before purge"; }
    rm -rf -- "$INSTALL_DIR"
    log_success "Installation directory purged"
}

print_summary(){
    echo; echo -e "${CYAN}═══ MyClaude uninstallation complete ═══${NC}"
    echo "  Removed : unit + our drop-in, nginx render + zone + orphans, logrotate,"
    echo "            launcher, MCP registrations, MyClaude skills"
    echo "  Kept    : $INSTALL_DIR (with .env) unless --purge-dir was given"
    echo "            99-memory.conf (MPS), other nginx sites, other skills"
    echo "            $USER_HOME/.config/myclaude/github.env  (GitHub PAT, 0600)"
    echo "            $STATE_DIR/  (env backups, rotate-baseline.json)"
    [[ -n "$BACKUP_DIR" ]] && echo "  Backup  : $BACKUP_DIR (0700)"
    echo "  Manual  : TLS certs under /etc/letsencrypt/live/, and the shell"
    echo "            claude()/myclaude() functions in $USER_HOME/.bashrc"
    echo
}

# HH3: rehearsal. Enforced HERE, so no destructive function is even called.
dry_run_plan(){
    echo; echo -e "${CYAN}═══ DRY RUN — nothing will be touched ═══${NC}"
    # JJ2: print the resolution so an under-reporting plan is visible at a glance.
    echo "Resolved: user=$SERVICE_USER  home=$USER_HOME  dir=$INSTALL_DIR"
    local f
    echo "Would REMOVE:"
    for f in "/etc/systemd/system/${SERVICE_NAME}.service" \
             "/etc/systemd/system/${SERVICE_NAME}.service.d/myclaude.conf" \
             /etc/nginx/sites-enabled/myclaude /etc/nginx/sites-available/myclaude \
             /etc/nginx/conf.d/myclaude-limit.conf \
             /etc/logrotate.d/myclaude-guard /etc/logrotate.d/myclaude \
             /usr/local/bin/myclaude; do
        [[ -e "$f" || -L "$f" ]] && echo "  file   $f"
    done
    for f in "$USER_HOME/.claude/skills/hallmark" "$USER_HOME/.claude/skills/reverse_engineer" \
             "$USER_HOME/.claude/skills/project_orchestrator"; do
        [[ -d "$f" ]] && echo "  skill  $f"
    done
    grep -qE 'zone=(myclaude_global|myclaude_apikey):' /etc/nginx/nginx.conf 2>/dev/null \
        && echo "  zones  myclaude_global / myclaude_apikey in nginx.conf (only if unreferenced)"
    [[ -f "$USER_HOME/.claude.json" ]] && python3 - "$USER_HOME/.claude.json" <<'PYD'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8")); hits=[]
for n in ("github","rea"):
    if n in (d.get("mcpServers") or {}): hits.append("global:"+n)
    for p,v in (d.get("projects") or {}).items():
        if n in (v.get("mcpServers") or {}): hits.append(p+":"+n)
print("  mcp    "+(", ".join(hits) if hits else "none registered"))
PYD
    echo "Would KEEP:"
    echo "  $INSTALL_DIR (and .env) — purge requires --purge-dir"
    echo "  $USER_HOME/.config/myclaude/github.env"
    echo "  $STATE_DIR/"
    echo "  99-memory.conf, other nginx sites, other skills"
    echo; echo "No backup, no removal, no reload was performed."
}

main(){
    parse_args "$@"
    # II2: a read-only rehearsal needs no privileges. Every path it reads is
    # world- or user-readable. Requiring root here is why the first rehearsal
    # attempt died on a cold sudo cache and the gate stayed unproven.
    require_resolved_user
    if [[ "$DRY_RUN" == "true" ]]; then dry_run_plan; exit 0; fi
    check_root
    # II8: never build an rm -rf target from an unvalidated home path.
    [[ "$USER_HOME" == /* && "$USER_HOME" != "/" && -d "$USER_HOME" ]] || {
        log_error "refusing to proceed: USER_HOME='$USER_HOME' is not a usable absolute directory"; exit 1; }
    log_info "Uninstalling MyClaude — dir=$INSTALL_DIR user=$SERVICE_USER purge=$PURGE_DIR"
    create_backup
    remove_mcp_registrations
    remove_skills
    stop_services
    remove_systemd
    remove_nginx
    remove_logrotate
    remove_launcher
    cleanup_tmp
    maybe_purge_dir
    print_summary
}
main "$@"
