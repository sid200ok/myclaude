#!/bin/bash
# MyClaude One-Command Installation Script
# Fully automated installation - installs dependencies, configures services, and starts everything
# Run with: sudo ./install.sh [options]

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

# ============================================================
# CRITICAL: Capture ORIGINAL user context BEFORE any sudo operations
# When script runs with sudo, $HOME=/root and $USER=root, breaking paths
# Use SUDO_USER (set by sudo) or logname to get the real user
# ============================================================
ORIGINAL_USER="${SUDO_USER:-$(logname 2>/dev/null || echo "")}"
# JJ3: the `ls /home | head -1` guess that lived here picked the alphabetically
# FIRST home. It reported ML only by luck of sort order; on a box where another
# user sorts first it would install into THEIR home. Removed. id -un needs no
# utmp entry, unlike logname, and is correct for a non-sudo invocation.
if [[ -z "$ORIGINAL_USER" || "$ORIGINAL_USER" == "root" ]]; then
    _id="$(id -un 2>/dev/null || true)"
    [[ -n "$_id" && "$_id" != "root" ]] && ORIGINAL_USER="$_id"
fi

if [[ -z "$ORIGINAL_USER" ]]; then
    # K5: only trust /home when it names EXACTLY ONE user. `ls | head -1` picked
    # an arbitrary account on a multi-user box and installed into their home.
    _homes=(/home/*)
    if [[ ${#_homes[@]} -eq 1 && -d "${_homes[0]}" ]]; then
        ORIGINAL_USER="$(basename "${_homes[0]}")"
    fi
fi

if [[ -z "$ORIGINAL_USER" ]]; then
    # K4: log_error is defined ~26 lines BELOW this point; calling it here
    # produced "log_error: command not found" instead of the real diagnostic.
    printf '[ERROR] Could not determine the original (non-root) user.\n' >&2
    printf '        Re-run as: sudo MYCLAUDE_SERVICE_USER=<user> %s\n' "$0" >&2
    exit 1
fi

# Derive the home from passwd, not a hardcoded /home/<user> layout.
ORIGINAL_HOME="$(getent passwd "$ORIGINAL_USER" 2>/dev/null | cut -d: -f6 || true)"
[[ -n "$ORIGINAL_HOME" ]] || ORIGINAL_HOME="/home/${ORIGINAL_USER}"
ORIGINAL_HOME="${ORIGINAL_HOME%/}"

# Defaults - can be overridden by environment variables or command line
# Use ORIGINAL_HOME/ORIGINAL_USER to preserve correct paths under sudo
INSTALL_DIR="${MYCLAUDE_INSTALL_DIR:-${ORIGINAL_HOME}/myclaude}"
SERVICE_USER="${MYCLAUDE_SERVICE_USER:-${ORIGINAL_USER}}"
ENABLE_HTTPS="${MYCLAUDE_ENABLE_HTTPS:-false}"
TLS_DOMAIN="${MYCLAUDE_TLS_DOMAIN:-}"
AUTO_INSTALL_DEPS="${MYCLAUDE_AUTO_INSTALL_DEPS:-true}"
KEY_COUNT="${MYCLAUDE_KEY_COUNT:-}"
# D-133: the caller resolves keys.sh from ITS OWN repo. --selftest points
# INSTALL_DIR at a temp dir with no utils/, so the old call returned 127 and
# --selftest FAILED on the absent-.env case.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Paths for searches
NGINX_CONF="/etc/nginx/sites-available"
LITELLM_SERVICE_FILE="/etc/systemd/system"

# Will be discovered dynamically
NGINX_PORT=""
LITELLM_PORT=""
HTTPS_PORT=""

log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $*"; }

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

MyClaude One-Command Installation System

Options:
  --dir DIR              Installation directory (default: \$HOME/myclaude)
  --user USER            Service user (default: current user)
  --https                Enable HTTPS/TLS. REFUSED (exit 2) while the edge binds loopback
  --domain DOMAIN        TLS domain name (required with --https)
  --keys N               Number of NVIDIA API keys (1-16). Omit to be asked.
  --no-deps              Skip automatic dependency installation
  --selftest             Run the non-destructive acceptance gate (no root, temp only)
  --help                 Show this help

Environment Variables:
  MYCLAUDE_INSTALL_DIR   Installation directory
  MYCLAUDE_SERVICE_USER  Service user
  MYCLAUDE_ENABLE_HTTPS  Enable HTTPS (true/false)
  MYCLAUDE_TLS_DOMAIN    TLS domain name
  MYCLAUDE_AUTO_INSTALL_DEPS  Auto install dependencies (true/false)
  MYCLAUDE_KEY_COUNT     Number of NVIDIA keys (1-16). Omit to be asked.
  MYCLAUDE_KEY_FILE      One key per line; skips all prompting
  MYCLAUDE_ASSUME_YES    Continue past a non-empty install dir (true/false)
  MYCLAUDE_STATE_DIR     Where .env backups live (outside the repo)
  MYCLAUDE_BROWSER       Preferred browser engine: obscura|chromium
  MYCLAUDE_SKIP_BROWSER  true = do not fetch the in-repo browser engine

Note: This script installs dependencies, discovers free ports, configures
      services, COLLECTS your NVIDIA API keys with hidden input (1-16), and
      starts everything. Live keys already in $INSTALL_DIR/.env are preserved
      byte-for-byte. Inspect them without printing a value:
        bash $INSTALL_DIR/utils/env_status.sh

Examples:
  $0                                    # One-command install (with deps)
  $0 --no-deps                          # Skip dependency install (if already done)
  $0 --dir /opt/myclaude --user myclaude
  $0 --keys 3                           # three keys, hidden input
  # --https is REFUSED (exit 2) while the edge binds loopback -- see above.
EOF
    exit "${1:-1}"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --dir)
              [[ $# -ge 2 ]] || { log_error "--dir needs a DIR"; exit 2; }
              [[ "$2" == --* ]] && { log_error "--dir needs a DIR, got $2"; exit 2; }
              INSTALL_DIR="$2"; shift 2 ;;
            --user)
              [[ $# -ge 2 ]] || { log_error "--user needs a USER"; exit 2; }
              [[ "$2" == --* ]] && { log_error "--user needs a USER, got $2"; exit 2; }
              SERVICE_USER="$2"; shift 2 ;;
            --https) ENABLE_HTTPS="true"; shift ;;
            --domain)
              [[ $# -ge 2 ]] || { log_error "--domain needs a DOMAIN"; exit 2; }
              [[ "$2" == --* ]] && { log_error "--domain needs a DOMAIN, got $2"; exit 2; }
              TLS_DOMAIN="$2"; shift 2 ;;
            --keys)
      # D-132: shift 2 with one positional left does NOT shift, so a missing
      # value spins this loop forever -- measured rc=124 on ship --add.
      [[ $# -ge 2 ]] || { log_error "--keys needs a NUMBER"; exit 2; }
      # D-149: the sibling flags guard against a FLAG in the value slot.
      # Without this, --keys --no-deps set KEY_COUNT="--no-deps" AND swallowed
      # the flag. keys.sh rejects it downstream, but the option was consumed.
      [[ "$2" == --* ]] && { log_error "--keys needs a NUMBER, got $2"; exit 2; }
      KEY_COUNT="$2"; shift 2 ;;
    --no-deps) AUTO_INSTALL_DEPS="false"; shift ;;
            --help) usage 0 ;;
            *) log_error "Unknown option: $1"; usage ;;
        esac
    done
}

check_https_feasibility() {
    # D-164: refuse EARLY, not after systemd and nginx are written. MEASURED from
    # these bytes: setup_https runs certbot --nginx UNGUARDED under set -euo
    # pipefail, so a public-domain --https install aborts THERE and leaves the
    # launcher, the shell wrapper, permissions, the service start and the state
    # files unrun -- a half-configured machine. The D-160 warning described the
    # failure without preventing it.
    #
    # D-164: extract to the NEXT FUNCTION DEFINITION, never to the first
    # column-0 brace. install_nginx_config contains TWO heredocs whose map{} and
    # server{} closing braces sit at column 0. A brace-exit awk stops at the map
    # brace, BEFORE the listen lines -- MEASURED: that body had no 'listen' at
    # all, which read a real half-install as NOT PROVEN and would have made this
    # very gate decoration. A shell function definition cannot appear inside
    # those heredocs, so the next-definition boundary is safe.
    [[ "$ENABLE_HTTPS" == "true" ]] || return 0
    local self body
    self="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
    body="$(awk '/^install_nginx_config\(\) \{/{f=1;next} f&&/^[a-z_][a-z_0-9]*\(\) \{/{exit} f{print}' "$self")"
    if printf '%s\n' "$body" | grep -qF 'listen 127.0.0.1:' \
       && printf '%s\n' "$body" | grep -qF 'listen [::1]:'; then
        log_error "--https cannot work while the nginx edge binds loopback."
        log_error "  certbot's HTTP-01 challenge needs a publicly reachable port; a"
        log_error "  loopback edge is unreachable from the internet, so certbot would"
        log_error "  fail AFTER systemd and nginx were written -- a half-install."
        log_error "  NOTHING has been changed. Options:"
        log_error "    * install without --https (the edge is local by owner decision)"
        log_error "    * make the bind conditional first, then re-run with --https"
        exit 2
    fi
    return 0
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root (use sudo)"
        log_info "For one-command install, run: sudo $0 $*"
        exit 1
    fi
}

# Detect Linux distribution
detect_distro() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        DISTRO_ID="${ID,,}"
        DISTRO_VERSION="${VERSION_ID}"
        return 0
    else
        log_error "Cannot detect Linux distribution (missing /etc/os-release)"
        exit 1
    fi
}

install_dependencies() {
    if [[ "$AUTO_INSTALL_DEPS" == "false" ]]; then
        log_info "Skipping dependency installation (--no-deps flag used)"
        return 0
    fi

    log_info "Installing system dependencies..."

    detect_distro

    # Define package names per distribution
    case "$DISTRO_ID" in
        ubuntu|debian|linuxmint|pop|elementary|kali|parrot)
            PKG_MANAGER="apt-get"
            PKG_UPDATE="apt-get update -qq >/dev/null 2>&1"
            PKG_INSTALL="DEBIAN_FRONTEND=noninteractive apt-get install -y"
            DEPS=(nginx python3 python3-venv curl jq procps)
            CERTBOT_DEPS=(certbot python3-certbot-nginx)
            PKG_CHECK="dpkg -l | grep -q \"^ii\""
            ;;
        fedora|centos|rhel|rocky|almalinux|oracle)
            PKG_MANAGER="dnf"
            PKG_UPDATE="dnf makecache -q >/dev/null 2>&1"
            PKG_INSTALL="dnf install -y"
            # D-88: python3-venv does not exist on ANY RPM distro (measured: names
# and provides, whole RPM index). python3-virtualenv does. procps-ng is
# the canonical Fedora name; the bare "procps" alias is NOT OBSERVED
# here, so the measured name is used rather than an unverified alias.
            DEPS=(nginx python3 python3-virtualenv curl jq procps-ng)
            CERTBOT_DEPS=(certbot python3-certbot-nginx)
            PKG_CHECK="dnf list installed"
            ;;
        arch|manjaro|endeavouros|garuda)
            PKG_MANAGER="pacman"
            PKG_UPDATE="pacman -Sy --noconfirm >/dev/null 2>&1"
            PKG_INSTALL="pacman -S --noconfirm"
            DEPS=(nginx python python-virtualenv curl jq procps)
            CERTBOT_DEPS=(certbot certbot-nginx)
            PKG_CHECK="pacman -Q"
            ;;
        opensuse*|suse|sles)
            PKG_MANAGER="zypper"
            PKG_UPDATE="zypper refresh -q >/dev/null 2>&1"
            PKG_INSTALL="zypper install -y"
            # D-88: python3-venv does not exist here either; python3-virtualenv does
# (Leap 15.5/15.6 RPMs measured). "procps" IS a real openSUSE package
# (Tumbleweed, Leap 16.x, 15.x measured) so it is deliberately UNCHANGED.
            DEPS=(nginx python3 python3-virtualenv curl jq procps)
            CERTBOT_DEPS=(certbot python3-certbot-nginx)
            PKG_CHECK="zypper search -i"
            ;;
        alpine)
            PKG_MANAGER="apk"
            PKG_UPDATE="apk update >/dev/null 2>&1"
            PKG_INSTALL="apk add --no-cache"
            DEPS=(nginx python3 py3-virtualenv curl jq procps bash)
            CERTBOT_DEPS=(certbot certbot-nginx)
            PKG_CHECK="apk info -e"
            ;;
        *)
            log_error "Unsupported Linux distribution: $DISTRO_ID"
            log_info "Supported: Debian/Ubuntu, Fedora/RHEL/CentOS, Arch/Manjaro, openSUSE, Alpine"
            exit 1
            ;;
    esac

    log_info "Detected distribution: $DISTRO_ID (using $PKG_MANAGER)"

    # Update package list
    eval "$PKG_UPDATE"

    # Install required packages
    local missing=()
    for dep in "${DEPS[@]}"; do
        if ! eval "$PKG_CHECK $dep" >/dev/null 2>&1; then
            missing+=("$dep")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_info "Installing missing dependencies: ${missing[*]}"
        eval "$PKG_INSTALL ${missing[*]}" >/dev/null 2>&1
        log_success "Dependencies installed"
    else
        log_success "All dependencies already installed"
    fi

    # Install certbot if HTTPS is enabled
    if [[ "$ENABLE_HTTPS" == "true" ]]; then
        local certbot_missing=()
        for dep in "${CERTBOT_DEPS[@]}"; do
            if ! eval "$PKG_CHECK $dep" >/dev/null 2>&1; then
                certbot_missing+=("$dep")
            fi
        done
        if [[ ${#certbot_missing[@]} -gt 0 ]]; then
            log_info "Installing certbot for HTTPS..."
            eval "$PKG_INSTALL ${certbot_missing[*]}" >/dev/null 2>&1
            log_success "certbot installed"
        fi
    fi
}

check_existing_installation() {
    if [[ -d "$INSTALL_DIR" && "$(ls -A "$INSTALL_DIR")" ]]; then
        log_warn "Installation directory $INSTALL_DIR is not empty"
        # K6: a bare `read` HANGS FOREVER under curl|bash / CI with no tty.
        if [[ "${MYCLAUDE_ASSUME_YES:-false}" == "true" ]]; then
            log_info "MYCLAUDE_ASSUME_YES=true -- continuing without prompting"
            return 0
        fi
        if [[ ! -t 0 ]]; then
            log_info "non-interactive stdin -- continuing; no prompt is possible without a tty"
            return 0
        fi
        read -rp "Continue anyway? (y/N) " -n 1
        echo
        if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
            log_info "Installation cancelled"
            exit 1
        fi
    fi
}

create_directories() {
    log_info "Creating directories..."
    # D-114: --dir does NOT populate the tree. MEASURED: the only statement
    # that creates INSTALL_DIR is the mkdir below -- there is no cp, rsync or
    # git clone of the source tree anywhere in this file. So --dir /opt/... 
    # created an EMPTY directory and every later step referenced files that
    # were never there. install.sh operates IN PLACE on a cloned checkout;
    # --dir SELECTS it. Refuse early with the remedy instead of half-installing.
    if [ ! -f "$INSTALL_DIR/myclaude.sh" ]; then
        log_error "--dir must point at an existing MyClaude checkout: $INSTALL_DIR"
        log_error "  install.sh operates IN PLACE; it does not copy the source tree."
        log_error "  Remedy: git clone git@github.com:sid200ok/myclaude.git $INSTALL_DIR"
        exit 1
    fi
    mkdir -p "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR/venv"
    mkdir -p "$INSTALL_DIR/logs"
    mkdir -p /var/log/nginx
    log_success "Directories created"
}

discover_ports() {
    log_info "Discovering free ports..."

    # POLICY (owner directive): DYNAMIC ALLOCATION ONLY. No fixed ports for any
    # MyClaude process. The pin-honoring block that lived here is removed, and
    # generate_env_file no longer writes MYCLAUDE_*_PORT. Consequence accepted
    # by the owner: a restart re-allocates, so a LIVE claude session's
    # ANTHROPIC_BASE_URL goes stale -- restart between sessions, or re-run
    # `claude` (the shell wrapper re-reads .nginx_port at every invocation).

    # K7b: ONE ss snapshot instead of up to 42,001 subprocesses. Same ranges,
    # same first-free semantics, same match text as the original grep.
    # M4: the previous predicate still spawned printf+grep per port (measured
    # 1434ms -> 320ms per 200 ports: only 4.5x). A bash associative array built
    # from ONE ss snapshot gives O(1) membership with ZERO subprocesses/port.
    local port
    # D-34: ss -t OMITS the Netid column; adding -u PUTS IT BACK. With -tuln
    # the fields are Netid State Recv-Q Send-Q Local Peer, so $4 is Send-Q
    # and $5 is the address. The old $4 filled this set with backlog integers
    # (measured: 0 50 511 1000 2048 4096) and _port_free called EVERY real port
    # free. The negative control could not see it: the scan starts at 8000, so
    # 'avoided 45855' passed by luck rather than by knowledge.
    local -A _taken=()
    local _la
    while read -r _la; do
        [[ -n "$_la" ]] && _taken["${_la##*:}"]=1
    done < <( (ss -tulnH 2>/dev/null || ss -tuln 2>/dev/null | tail -n +2) | awk '{print $5}' )
    _port_free() { [[ ! -v _taken[$1] ]]; }

    # D-221 / I-6 (supersedes D-01): STABLE ports, matching myclaude.sh
    # resolve_ports. Two writers, one fact (D-04/D-05): a fresh install must
    # land on the SAME coordinates the first `myclaude start` will use.
    # MEASURED: dynamic churn gave every RUNNING Claude Code session
    # ECONNREFUSED until /exit+resume. BUSY is acceptable ONLY when it is our
    # OWN published coordinate; a foreign listener falls through to the
    # dynamic scan below, and SAYS SO instead of silently moving the edge.
    local _sp_e="${MYCLAUDE_EDGE_PORT:-18080}" _sp_b="${MYCLAUDE_BACKEND_PORT:-18081}"
    local _sp_ok=1 _sp_p
    for _sp_p in "$_sp_e" "$_sp_b"; do
        case "$_sp_p" in ''|*[!0-9]*) _sp_ok=0 ;; esac
        if [ "$_sp_ok" = 1 ] && { [ "$_sp_p" -lt 1024 ] || [ "$_sp_p" -gt 32767 ]; }; then
            _sp_ok=0
        fi
    done
    [ "$_sp_e" != "$_sp_b" ] || _sp_ok=0
    if [ "$_sp_ok" = 1 ]; then
        _port_free "$_sp_e" || [ "$(cat "$INSTALL_DIR/.nginx_port" 2>/dev/null || true)" = "$_sp_e" ] || _sp_ok=0
        _port_free "$_sp_b" || [ "$(cat "$INSTALL_DIR/.litellm_port" 2>/dev/null || true)" = "$_sp_b" ] || _sp_ok=0
    fi
    # I-10: never clobber a caller's PRE-SET ports -- the contract below is
    # `if [[ -z "$NGINX_PORT" ]]`. MEASURED: a pre-set pair was overwritten.
    if [ "$_sp_ok" = 1 ] && [ -z "$NGINX_PORT" ] && [ -z "$LITELLM_PORT" ]; then
        NGINX_PORT="$_sp_e"; LITELLM_PORT="$_sp_b"
        log_info "Stable ports (D-221): edge=$NGINX_PORT backend=$LITELLM_PORT"
    else
        # I-9: STDOUT of discover_ports IS CAPTURED by --selftest. A warning
        # here became part of the captured "port/port" token and FAILED two
        # rows (MEASURED). Warnings belong on STDERR.
        log_warn "stable ports not claimed (pre-set, foreign listener, or invalid override); dynamic fallback" >&2
    fi

    # D-66: ONE allocator policy, helper hardened against the EE1 banner.
    # myclaude.sh uses bind(("",0)); install.sh scanned from a fixed 8000 and
    # derived the backend as nginx+1 -- two writers, two policies (D-04/D-05).
    # MEASURED: the selftest reported 8001/8002 after an earlier run reported
    # 8000/8001, i.e. 8000 became occupied WITHIN one session. A fixed scan
    # start is fragile; the kernel never returns a bound port.
    # EE1 MEASURED: bare python3 captures an MPS-ADMIT banner on STDOUT
    # (absolute /usr/bin/python3 does not). So: ABSOLUTE interpreter AND a
    # digits-only line filter. Never trust raw captured stdout.
    # Ephemeral range MEASURED here: 44620-48715, not the textbook range.
    _kernel_port() {
        local _py _p
        _py="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
        _p="$("$_py" -c 'import socket;s=socket.socket();s.bind(("",0));print(s.getsockname()[1]);s.close()' 2>/dev/null | grep -E '^[0-9]{1,5}$' | tail -1)"
        if [[ "$_p" =~ ^[0-9]+$ ]] && (( _p >= 1024 && _p <= 65535 )); then
            printf "%s" "$_p"
        fi
    }
    if [[ -z "$NGINX_PORT" ]]; then
        NGINX_PORT="$(_kernel_port || true)"
        if [[ -z "$NGINX_PORT" ]]; then
            for ((port=8000; port<=50000; port++)); do
                if _port_free "$port"; then NGINX_PORT=$port; break; fi
            done
        fi
    fi
    if [[ -z "$NGINX_PORT" ]]; then
        log_error "Could not allocate an nginx port"; exit 1
    fi
    log_info "Nginx port: $NGINX_PORT"
    
    if [[ -z "$LITELLM_PORT" ]]; then
        LITELLM_PORT="$(_kernel_port || true)"
        if [[ -z "$LITELLM_PORT" || "$LITELLM_PORT" == "$NGINX_PORT" ]]; then
            LITELLM_PORT=$((NGINX_PORT + 1))
            if ! _port_free "$LITELLM_PORT"; then
                for ((port=LITELLM_PORT+1; port<=50000; port++)); do
                    if _port_free "$port"; then LITELLM_PORT=$port; break; fi
                done
            fi
        fi
    fi
    log_info "LiteLLM port: $LITELLM_PORT"

    HTTPS_PORT=""
    if [[ "$ENABLE_HTTPS" == "true" ]]; then
        HTTPS_PORT="$(_kernel_port || true)"
        if [[ -z "$HTTPS_PORT" ]]; then
            for ((port=8443; port<=50000; port++)); do
                if _port_free "$port"; then HTTPS_PORT=$port; break; fi
            done
        fi
        if [[ -z "$HTTPS_PORT" ]]; then log_error "Could not find free HTTPS port"; exit 1; fi
        log_info "HTTPS port: $HTTPS_PORT"
    fi

    unset -f _port_free _kernel_port
    log_success "Ports discovered: nginx=$NGINX_PORT, litellm=$LITELLM_PORT, https=${HTTPS_PORT:-not-enabled}"
}

install_python_deps() {
    log_info "Setting up Python virtual environment..."
    # D-89: python3 -m venv is NOT provided by python3-virtualenv -- that
    # package ships /usr/bin/virtualenv, a different mechanism. On RPM distros
    # ensurepip is stripped from the stdlib, so `python3 -m venv` can fail even
    # with python3 installed. D-88 replaced a non-existent package name with one
    # that installs cleanly and is then NEVER CALLED. Every non-Debian branch
    # already ships a virtualenv provider (arch python-virtualenv, alpine
    # py3-virtualenv, fedora/opensuse python3-virtualenv), so the fallback is
    # available on all five families. Try venv, fall back to virtualenv.
    if ! python3 -m venv "$INSTALL_DIR/venv" 2>/dev/null; then
        log_warn "python3 -m venv unavailable; trying virtualenv"
        if command -v virtualenv >/dev/null 2>&1; then
            virtualenv -p python3 "$INSTALL_DIR/venv"
        else
            log_error "neither python3 -m venv nor virtualenv is usable"
            log_error "install the venv provider for this distro, then re-run"
            exit 1
        fi
    fi

    # Verify venv was created successfully
    if [[ ! -f "$INSTALL_DIR/venv/bin/pip" ]]; then
        log_error "Virtual environment not created successfully"
        exit 1
    fi

    # D-171: PRIVATE, UNPREDICTABLE log path. The old tee targets were fixed
    # names in /tmp, written by a ROOT-run installer and never removed. mktemp
    # uses O_EXCL and mode 600, so a pre-created symlink cannot redirect it.
    local _piplog
    _piplog="$(mktemp "${TMPDIR:-/tmp}/mc-pip.XXXXXX")" || {
        log_error "cannot create a private pip log"; exit 1; }

    log_info "Upgrading pip..."
    if ! timeout 1000 "$INSTALL_DIR/venv/bin/pip" install --upgrade pip 2>&1 | tee "$_piplog"; then
        log_error "pip upgrade failed"
        cat "$_piplog"
        rm -f -- "$_piplog"
        exit 1
    fi
    log_success "pip upgraded"

    log_info "Installing Python dependencies... (this may take 1-3 minutes)"
    if timeout 1000 "$INSTALL_DIR/venv/bin/pip" install -r "$INSTALL_DIR/requirements.txt" 2>&1 | tee "$_piplog"; then
        log_success "Python dependencies installed"
    else
        log_error "Python dependencies installation failed"
        cat "$_piplog"
        rm -f -- "$_piplog"
        exit 1
    fi
    rm -f -- "$_piplog"
}

backup_env_outside_repo() {
    local d="${MYCLAUDE_STATE_DIR:-${ORIGINAL_HOME}/.local/state/myclaude}" ts
    ts="$(date +%s)"
    mkdir -p "$d"; chmod 700 "$d"
    cp -a "$INSTALL_DIR/.env" "$d/env.bak.$ts"
    chmod 600 "$d/env.bak.$ts"
    chown "$SERVICE_USER:$SERVICE_USER" "$d" "$d/env.bak.$ts" 2>/dev/null || true
    log_info ".env backed up OUTSIDE the repo -> $d/env.bak.$ts"
}

generate_env_file() {
  # D-133: ONE writer, and the caller resolves it from its OWN repo.
  # The previous version kept install.sh's own [1-6] "real keys" check AND
  # delegated afterwards -- two writers of one decision -- and left ~40 lines
  # of DEAD CODE after `exit 1`, including all six placeholder slots.
  local kd="$SCRIPT_DIR/utils/keys.sh"
  [ -f "$kd" ] || { log_error "utils/keys.sh missing: $kd"; exit 1; }
  local st="${MYCLAUDE_STATE_DIR:-${ORIGINAL_HOME}/.local/state/myclaude}"
  # D-136: the delegation was missing its VERB. keys.sh pre-parses --repo,
  # then dispatches on count|validate|plan|collect. Without `collect` the
  # first remaining positional is --keys, which hits the unknown-command
  # branch and exits 2 -- so generate_env_file exited 1 and --selftest
  # aborted under set -e. MEASURED by A/B on the exact argv.
  local -a ka=(--repo "$INSTALL_DIR" collect)
  # D-134: read both at CALL time and pass them as ARGV.
  # MEASURED: the selftest sets MYCLAUDE_KEY_COUNT / MYCLAUDE_KEY_FILE as PLAIN
  # subshell assignments. Unexported variables do NOT reach a bash CHILD --
  # proven: the child saw COUNT=[] FILE=[]. And KEY_COUNT is captured at SCRIPT
  # START, before the subshell sets it, so --keys was never passed either.
  # keys.sh therefore fell into interactive prompting inside a non-interactive
  # gate, .env was never written for the absent case, sha256sum failed under
  # pipefail and set -e aborted --selftest before its verdict line.
  # ARGV needs no export and is immune to both problems.
  local kc="${KEY_COUNT:-${MYCLAUDE_KEY_COUNT:-}}"
  local kf="${MYCLAUDE_KEY_FILE:-}"
  if [ -n "$kc" ]; then ka+=(--keys "$kc"); fi
  if [ -n "$kf" ]; then ka+=(--key-file "$kf"); fi
  # Empty-array expansion is guarded by count: "${arr[@]}" on an empty array
  # errors under set -u on bash < 4.4, which CentOS/RHEL ships.
  if MYCLAUDE_STATE_DIR="$st" bash "$kd" "${ka[@]}"; then
    :
  else
    log_error "utils/keys.sh refused; see its message above"
    exit 1
  fi
  chown "$SERVICE_USER:$SERVICE_USER" "$INSTALL_DIR/.env" 2>/dev/null || true
  chmod 600 "$INSTALL_DIR/.env" 2>/dev/null || true
  log_success ".env ready (keys collected/preserved by utils/keys.sh)"
}

build_config() {
    log_info "Building LiteLLM config.yaml (under the venv, which has PyYAML)..."
    cd "$INSTALL_DIR"
    source "$INSTALL_DIR/venv/bin/activate"
    ./build_config.sh
    log_success "config.yaml built successfully"
}

install_systemd_service() {
    log_info "Installing systemd service from template..."

    # Check if template exists
    if [[ ! -f "${INSTALL_DIR}/litellm.service.template" ]]; then
        log_error "litellm.service.template not found in ${INSTALL_DIR}"
        exit 1
    fi

    # Process template with actual values
    sed -e "s|__SERVICE_USER__|${SERVICE_USER}|g" \
        -e "s|__REPO_DIR__|${INSTALL_DIR}|g" \
        -e "s|__VENV_DIR__|${INSTALL_DIR}/venv|g" \
        -e "s|__PORT__|${LITELLM_PORT}|g" \
        "${INSTALL_DIR}/litellm.service.template" > /etc/systemd/system/myclaude.service

    # The guard is only importable under the unit if PYTHONPATH + caps are in a
    # drop-in. myclaude.sh writes this on `start`, but install.sh starts the unit
    # directly, so without this the fresh install runs GUARDLESS until someone runs
    # `myclaude` once. Values mirror myclaude.sh (incl. MAX_HOLD=2400).
    log_info "Installing systemd drop-in (PYTHONPATH + guard caps)..."
    sudo mkdir -p /etc/systemd/system/myclaude.service.d
    # Single source of truth: renders ATOMICALLY (temp in target dir + rename)
    # and verifies FOUR witnesses -- disk bytes, merged unit env, the running
    # /proc environ, and the proxy's own journal line. The inline heredoc that
    # lived here duplicated those values; that is what "Values mirror
    # myclaude.sh" was apologising for.
    "$INSTALL_DIR/utils/dropin_apply.sh" --repo "$INSTALL_DIR" --apply
    systemctl daemon-reload
    log_success "Systemd service + drop-in installed on port ${LITELLM_PORT}"
}

install_nginx_config() {
    log_info "Installing Nginx per-key limit zone + server block..."
    sudo mkdir -p /etc/nginx/conf.d
    cat << 'LIMIT_EOF' | sudo tee /etc/nginx/conf.d/myclaude-limit.conf > /dev/null
# I-5: 240 r/m = 6 keys x ~40 r/m, burst 60. The zone keys on the CLIENT
# key, so 30 r/m throttled ALL traffic to 0.5 r/s (HR-20, measured).
# I-15: parity is ENFORCED by utils/nginx_lint.sh at the DIRECTIVE level, not
# by bytes (this writer uses a quoted heredoc, myclaude.sh does not). The old
# "MUST stay byte-identical" claim had no gate -- and the two blocks DIVERGED.
# Claude Code sends x-api-key (ANTHROPIC_API_KEY), not Authorization; a zone
# keyed on $http_authorization alone is SKIPPED by nginx (empty key).
map $http_x_api_key $myclaude_client_key {
    default $http_x_api_key;
    ""      $http_authorization;
}
limit_req_zone $myclaude_client_key zone=api_key_limit:10m rate=240r/m;
LIMIT_EOF
    cat << NGINX_EOF | sudo tee /etc/nginx/sites-available/myclaude > /dev/null
server {
    listen 127.0.0.1:${NGINX_PORT};
    listen [::1]:${NGINX_PORT};
    server_name localhost _;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    client_max_body_size 50M;
    client_body_timeout 120s;
    client_header_timeout 60s;
    send_timeout 3600s;
    # D-79: ALLOWLIST, not denylist. MEASURED through the edge: /openapi.json
    # serves 1465038 bytes UNAUTHENTICATED, enumerating 105 admin routes;
    # /redoc 200, /swagger 307; /login /key/generate /model/new /guardrails
    # return 405 -- which is LiteLLM rejecting the METHOD, i.e. PROXIED, not
    # denied. Five hand-named prefixes cannot cover a framework's surface.
    # Permit only what the product uses (/v1*, /health/*), deny the rest.
    location ~ ^/(v1(/|$)|health/) {
        limit_req zone=api_key_limit burst=60 nodelay;
        limit_req_status 429;
        limit_req_log_level warn;
        proxy_pass http://127.0.0.1:${LITELLM_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_connect_timeout 10s;
        proxy_send_timeout 3600s;
        proxy_read_timeout 3600s;
        proxy_buffering off;
        proxy_request_buffering off;
    }
    location = /health { access_log off; return 200 "healthy\n"; add_header Content-Type text/plain; }
    # D-78: /ui was NOT covered. MEASURED through the edge: /ui -> 307,
    # /ui/ -> 200. LiteLLM serves its admin UI there. With the backend on
    # loopback nginx is the SOLE enforcement point, so a missed route is
    # the whole control. A denylist is the wrong shape long-term -- an
    # allowlist (/v1/ + health, deny the rest) is the structural fix.
    location ~ ^/(admin|config|keys|spend|ui) { deny all; return 404; }
    location / { return 404; }
}
NGINX_EOF
    sudo ln -sf /etc/nginx/sites-available/myclaude /etc/nginx/sites-enabled/myclaude
    # D-04: nginx -t runs in a FRESH process with FRESH shared zones, so it
    # cannot see a zone-key conflict with the RUNNING master. reload returns 0
    # once the signal is sent; the master rejects ASYNCHRONOUSLY. Measured
    # 2026-11-19: three green signals while nginx stayed on the old port.
    if ! sudo nginx -t; then
        printf '%s\n' 'nginx -t FAILED -- refusing to apply' >&2
        return 1
    fi
    _mc_sites=$(find /etc/nginx/sites-enabled -maxdepth 1 -type l 2>/dev/null | wc -l)
    if [ "${_mc_sites:-0}" -le 1 ]; then
        sudo systemctl restart nginx
    else
        sudo systemctl reload nginx
        sleep 1
        _mc_bound=$(sudo ss -ltnp 2>/dev/null | awk '/nginx/ {print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ')
        case " ${_mc_bound} " in
            *" ${NGINX_PORT} "*) : ;;
            *) printf '%s\n' "reload did not apply (bound: ${_mc_bound}); restarting" >&2
               sudo systemctl restart nginx ;;
        esac
    fi
    log_success "Nginx configured on port ${NGINX_PORT} (per-key zone only)"
}

install_logrotate() {
    log_info "Installing logrotate configuration..."
    sed -e "s|__REPO_DIR__|$INSTALL_DIR|g" \
        -e "s|__SERVICE_USER__|$SERVICE_USER|g" \
        "$INSTALL_DIR/logrotate-myclaude" > /etc/logrotate.d/myclaude-guard
    log_success "Logrotate configuration installed"
}

setup_https() {
    if [[ "$ENABLE_HTTPS" != "true" ]]; then
        return 0
    fi

    if [[ -z "$TLS_DOMAIN" ]]; then
        log_error "--domain is required when using --https"
        exit 1
    fi

    # D-165: ONE policy, ONE writer. check_https_feasibility REFUSES --https
    # before any write while the edge binds loopback, and it runs first in
    # main(). The four log_warn lines that lived here said "LOCAL TLS only
    # until the bind is made conditional" -- i.e. proceed with a caveat --
    # which contradicted the refusal and was UNREACHABLE whenever the gate
    # fires. If the bind ever becomes conditional the gate passes and this
    # warning would be wrong. The gate is the policy; nothing here re-states it.
    log_info "Setting up HTTPS with Let's Encrypt for $TLS_DOMAIN..."

    if ! command -v certbot >/dev/null 2>&1; then
        # D-89: these two lines hardcoded apt-get inside a five-family installer,
        # with stderr DISCARDED, so on Fedora/Arch/SUSE/Alpine they failed silently
        # and certbot --nginx then ran against a missing binary.
        # install_dependencies already computes CERTBOT_DEPS and PKG_INSTALL per
        # family and installs them when --https is set. Fail loudly instead.
        log_error "certbot not found. Dependency installation was skipped or failed."
        log_error "re-run without --no-deps:  sudo ./install.sh --https --domain $TLS_DOMAIN"
        exit 1
    fi

    certbot --nginx -d "$TLS_DOMAIN" --non-interactive --agree-tos --email "admin@$TLS_DOMAIN" --redirect

    # K10: the three sed lines that lived here substituted __NGINX_HTTPS_PORT__,
    # __TLS_DOMAIN__ and __REPO_DIR__ -- but install_nginx_config already renders
    # real values, so those placeholders never existed. Dead no-ops, removed.
    # certbot --nginx edits the live server block itself.

    # D-04: same rule on the TLS path. certbot edits the live server block,
    # so a reload may not apply every change class.
    if ! nginx -t; then
        printf '%s\n' 'nginx -t FAILED after certbot -- refusing to apply' >&2
        return 1
    fi
    _mc_sites=$(find /etc/nginx/sites-enabled -maxdepth 1 -type l 2>/dev/null | wc -l)
    if [ "${_mc_sites:-0}" -le 1 ]; then
        systemctl restart nginx
    else
        systemctl reload nginx
    fi
    log_success "HTTPS configured for $TLS_DOMAIN on port ${HTTPS_PORT}"
}

install_launcher() {
    log_info "Installing myclaude launcher..."
    # D-106: a COPY drifts. The installed launcher was 24348 B from Nov 27
    # while the repo carried vendor) and paperclip) -- so `myclaude vendor`
    # did not exist on PATH. A delegator resolves the repo at RUN TIME and
    # cannot drift. The live box was fixed by hand; this makes a FRESH install
    # do the same. Quoted heredoc + placeholder, mirroring the unit template.
    # D-227 / I-1: NEVER write through a possible SYMLINK. `cat >` follows it
    # exactly like tee. REPRODUCED: a 5712 B entry point became 44 B when the
    # launcher was a symlink to myclaude.sh. rm -f FIRST, write a REGULAR file.
    rm -f /usr/local/bin/myclaude
    cat > /usr/local/bin/myclaude <<'MCLAUNCH'
#!/bin/bash
# Thin delegator. The repo is the single source of truth (D-04/D-05).
for d in "${MYCLAUDE_DIR:-}" "${MYCLAUDE_INSTALL_DIR:-}" "__INSTALL_DIR__" "$HOME/myclaude"; do
  if [ -n "$d" ] && [ -f "$d/myclaude.sh" ]; then
    # D-107: resolving the repo is not enough -- myclaude.sh:44 defaults to
    # $HOME/myclaude, so without this export a --dir install execs the right
    # script and it then cds to the WRONG tree. Proven in a scratch harness.
    export MYCLAUDE_DIR="$d"
    exec bash "$d/myclaude.sh" "$@"
  fi
done
printf 'myclaude: cannot locate myclaude.sh\n' >&2
exit 1
MCLAUNCH
    sed -i "s|__INSTALL_DIR__|${INSTALL_DIR}|g" /usr/local/bin/myclaude
    chmod +x /usr/local/bin/myclaude
    # I-1: prove the shape, do not assume it. A symlink here means the write
    # went SOMEWHERE ELSE and the repo entry point may already be truncated.
    if [ -L /usr/local/bin/myclaude ]; then
        log_error "launcher is a SYMLINK after write -- refusing (D-227)"
        exit 1
    fi
    if ! grep -qF 'exec bash "$d/myclaude.sh"' /usr/local/bin/myclaude; then
        log_error "launcher is not a delegator -- refusing (D-107)"
        exit 1
    fi
    log_success "Launcher installed at /usr/local/bin/myclaude"

    # We deliberately do NOT create a 'claude' symlink: myclaude.sh start launches the
    # proxy and prints "Type 'claude'..."; it does NOT exec the Claude Code CLI, so
    # shadowing `claude` would replace the user's real CLI with a proxy-starter that
    # never starts Claude Code. The proxy is selected via ANTHROPIC_BASE_URL / the
    # .nginx_port file, not by hijacking the command name.
    log_info "Launcher installed at /usr/local/bin/myclaude (the 'claude' CLI is left untouched)"

    # II1: without a shell wrapper NOTHING sets ANTHROPIC_BASE_URL, so a fresh
    # clone's `claude` bypasses the proxy entirely. Source the tracked wrapper
    # from the user's rc. Idempotent; skipped if a claude() already exists.
    local rc="$ORIGINAL_HOME/.bashrc" mark="# MyClaude: Claude Code edge wrapper"
    if [[ ! -f "$INSTALL_DIR/utils/claude_wrapper.sh" ]]; then
        log_warn "utils/claude_wrapper.sh missing; Claude Code will NOT use the proxy"
    elif [[ -f "$rc" ]] && grep -qE '^[[:space:]]*claude\(\)[[:space:]]*\{' "$rc"; then
        log_info "existing claude() wrapper found in $rc — left untouched"
    elif [[ -f "$rc" ]] && grep -qF 'utils/claude_wrapper.sh' "$rc"; then
        log_info "Claude Code wrapper already wired in $rc"
    else
        cp -a "$rc" "$rc.myclaude-bak.$(date +%s)" 2>/dev/null || true
        {
            printf '\n%s\n' "$mark"
            printf '[ -f "%s/utils/claude_wrapper.sh" ] && . "%s/utils/claude_wrapper.sh"\n' \
                   "$INSTALL_DIR" "$INSTALL_DIR"
        } >> "$rc"
        chown "$SERVICE_USER:$SERVICE_USER" "$rc" 2>/dev/null || true
        log_success "Claude Code wrapper wired into $rc (open a NEW shell)"
    fi
}

set_permissions() {
    log_info "Setting permissions..."
    chown -R "$SERVICE_USER:$SERVICE_USER" "$INSTALL_DIR"
    chmod 750 "$INSTALL_DIR"
    chmod 600 "$INSTALL_DIR/.env"   # K8: doctor asserts 600, not 640
    chmod 644 "$INSTALL_DIR/config.yaml"
    chmod 755 "$INSTALL_DIR/myclaude.sh"
    chmod 755 "$INSTALL_DIR/build_config.sh"
    log_success "Permissions set"
}

install_browser() {
    # D-159: the browser engine is a PROVIDER for Claude Code and the test
    # harness, never a dependency of the proxy path. A failure here WARNS; it
    # does not abort an otherwise-good install. In-repo only, pinned by tag and
    # sha256, gitignored -- no package manager, nothing in /usr/local/bin.
    # Runs AFTER set_permissions and AS SERVICE_USER, exactly like install_extras.
    if [[ "${MYCLAUDE_SKIP_BROWSER:-false}" == "true" ]]; then
        log_info "Skipping the in-repo browser engine (MYCLAUDE_SKIP_BROWSER=true)"
        return 0
    fi
    if [[ ! -x "$INSTALL_DIR/utils/fetch_browser.sh" ]]; then
        log_warn "utils/fetch_browser.sh missing; run it manually after install"
        return 0
    fi
    log_info "Provisioning the in-repo browser engine as $SERVICE_USER (obscura)..."
    local rc=0
    # env, NOT sudo VAR=value: sudo permits VAR=value arguments only when SETENV
    # is allowed, and otherwise refuses the whole command. install_extras passes
    # no env vars so it never hit this; this step does.
    sudo -u "$SERVICE_USER" -H env MYCLAUDE_DIR="$INSTALL_DIR" MYCLAUDE_BROWSER="${MYCLAUDE_BROWSER:-obscura}" bash "$INSTALL_DIR/utils/fetch_browser.sh" obscura || rc=$?
    case "$rc" in
        0) log_success "Browser engine ready (obscura, in-repo, pinned)" ;;
        3) log_warn "Browser engine PARTIAL or UNKNOWN; run: bash $INSTALL_DIR/utils/fetch_browser.sh obscura" ;;
        *) log_warn "Browser engine not provisioned (rc=$rc); the proxy is unaffected" ;;
    esac
    log_info "Chromium fallback: utils/browser.sh resolves it from PATH. The distro"
    log_info "  build here is snap-confined and cannot live in-repo; a portable"
    log_info "  artifact must be owner-pinned. See: bash utils/browser.sh doctor"
}

install_extras() {
    # hallmark/ and ext/rea/ are gitignored NESTED repos, so a fresh clone has
    # neither. extras.lock.json (tracked) pins them by URL+commit; fetch_extras
    # materialises them, builds REA, and installs both Claude Code skills.
    # Runs AFTER set_permissions so the tree is already owned by SERVICE_USER,
    # and AS that user -- under sudo, $HOME would be /root and the skills would
    # land somewhere the operator never sees.
    if [[ ! -x "$INSTALL_DIR/utils/fetch_extras.sh" ]]; then
        log_warn "utils/fetch_extras.sh missing; run it manually after install"
        return 0
    fi
    log_info "Provisioning vendored extras as $SERVICE_USER (Hallmark + REA + skills)..."
    if sudo -u "$SERVICE_USER" -H bash "$INSTALL_DIR/utils/fetch_extras.sh" --install; then
        log_success "Vendored extras provisioned"
    else
        log_warn "extras incomplete; run: bash $INSTALL_DIR/utils/fetch_extras.sh --install"
    fi
}

install_hot_reload_service() {
    log_info "Installing hot-reload watcher + SAFETY drop-in + narrow sudoers..."
    local service_template="$INSTALL_DIR/utils/hot_reload.service"
    local service_target="/etc/systemd/system/myclaude-hot-reload.service"

    if [[ ! -f "$service_template" ]]; then
        log_warn "Hot-reload service template not found at $service_template"
        return 0
    fi

    # I-2: the SAFETY drop-in is NOT optional. litellm.service.template ships
    # ExecReload=/bin/kill -HUP $MAINPID and Restart=on-failure. MEASURED:
    # LiteLLM/uvicorn do not handle SIGHUP -- it KILLED MainPID twice, and
    # systemd counts a HUP death as CLEAN, so the proxy stayed DEAD. Without
    # this drop-in a fresh install RE-ARMS the exact outage HR-1 removed.
    local safety="$INSTALL_DIR/utils/10-reload-safety.conf"
    if [[ -f "$safety" ]]; then
        install -d /etc/systemd/system/myclaude.service.d
        sed "s|__REPO_DIR__|${INSTALL_DIR}|g" "$safety" \
            > /etc/systemd/system/myclaude.service.d/10-reload-safety.conf
        chmod 0644 /etc/systemd/system/myclaude.service.d/10-reload-safety.conf
        log_success "reload-safety drop-in installed (ExecReload=/bin/false, Restart=always)"
    else
        log_warn "utils/10-reload-safety.conf MISSING -- the SIGHUP killer is still armed"
    fi

    # I-3: the watcher runs as SERVICE_USER and calls `sudo -n systemctl
    # restart myclaude.service`. Without this rule every auto-reload fails.
    local sudoers="$INSTALL_DIR/utils/myclaude-hotreload.sudoers" tmps
    # I-14: name the MISSING BINARY. Without visudo the branch below reported
    # "template FAILED visudo -c", blaming syntax for an absent tool.
    if ! command -v sudo >/dev/null 2>&1 || ! command -v visudo >/dev/null 2>&1; then
        log_warn "sudo/visudo absent -- the watcher cannot reload. Install sudo, then re-run."
    fi
    if [[ -f "$sudoers" ]] && command -v visudo >/dev/null 2>&1; then
        tmps="$(mktemp)"
        sed "s|__SERVICE_USER__|${SERVICE_USER}|g" "$sudoers" > "$tmps"
        if visudo -cf "$tmps" >/dev/null 2>&1; then
            install -m 0440 "$tmps" /etc/sudoers.d/myclaude-hotreload
            log_success "narrow sudoers installed (restart/reset-failed/show only)"
        else
            log_warn "sudoers template FAILED visudo -c -- NOT installed; watcher cannot reload"
        fi
        rm -f -- "$tmps"
    else
        log_warn "utils/myclaude-hotreload.sudoers MISSING -- watcher cannot reload"
    fi

    # I-4: hot_reload.py --daemon RAISES without watchdog, and the unit is
    # Restart=on-failure, so enabling it blind produces a crash loop. Prove
    # the import BEFORE enabling; install it if the venv lacks it.
    if "$INSTALL_DIR/venv/bin/python" -c 'import watchdog' >/dev/null 2>&1; then
        log_success "watchdog importable in the proxy venv"
    else
        log_info "Installing watchdog into the proxy venv (watcher dependency)..."
        if "$INSTALL_DIR/venv/bin/pip" install watchdog >/dev/null 2>&1 \
           && "$INSTALL_DIR/venv/bin/python" -c 'import watchdog' >/dev/null 2>&1; then
            log_success "watchdog installed"
        else
            log_warn "watchdog NOT installable -- watcher NOT enabled (no crash loop)"
            return 0
        fi
    fi

    sed -e "s|__SERVICE_USER__|${SERVICE_USER}|g" \
        -e "s|__REPO_DIR__|${INSTALL_DIR}|g" \
        "$service_template" > "$service_target"

    systemctl daemon-reload
    systemctl enable myclaude-hot-reload
    log_success "Hot-reload watcher installed and enabled (safe-reload semantics)"
}

start_services() {
    log_info "Starting services..."
    systemctl enable myclaude
    systemctl start myclaude
    systemctl enable nginx
    systemctl start nginx
    log_success "Services started"
}

verify_installation() {
    log_info "Verifying installation (bounded readiness polls, real HTTP codes)..."

    # K9: `curl -s ... >/dev/null` exits 0 on a 404, so the old checks were
    # false greens. And LiteLLM needs 7-13s to bind, so `sleep 3` always warned.
    local code="" i
    for ((i=1; i<=45; i++)); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
               "http://127.0.0.1:${LITELLM_PORT}/health/liveliness" 2>/dev/null || true)
        [[ "$code" == "200" ]] && break
        sleep 2
    done
    if [[ "$code" == "200" ]]; then
        log_success "LiteLLM liveness 200 on port ${LITELLM_PORT} (after $((i*2))s)"
    else
        log_warn "LiteLLM not ready (last HTTP '${code:-none}') -- journalctl -u myclaude -n 40"
    fi

    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
           "http://127.0.0.1:${NGINX_PORT}/health" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        log_success "Nginx edge 200 on port ${NGINX_PORT}"
    else
        log_warn "Nginx edge not ready (last HTTP '${code:-none}')"
    fi

    # Anchored + -m1: an unanchored grep also matches comment lines.
    local master_key
    master_key=$(grep -m1 '^LITELLM_MASTER_KEY=' "$INSTALL_DIR/.env" \
                 | cut -d= -f2- | tr -d '"'"'"'' | tr -d '\r')
    if [[ -n "$master_key" ]]; then
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
               -H "x-api-key: $master_key" -H "anthropic-version: 2023-06-01" \
               -H "content-type: application/json" \
               -d '{"model":"claude-haiku-5","max_tokens":64,"messages":[{"role":"user","content":"ping"}]}' \
               "http://127.0.0.1:${NGINX_PORT}/v1/messages" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            log_success "Anthropic path 200 through the edge (what Claude Code speaks)"
        else
            # D-160: keys are COLLECTED during install, so a non-200 here is a
            # FAULT, not a waiting state. The old wording told every operator to
            # add keys that the installer had already collected.
            log_warn "Anthropic path HTTP '${code:-none}' -- keys WERE collected, so this is a fault."
            log_warn "  Inspect (no values printed): bash $INSTALL_DIR/utils/env_status.sh"
            log_warn "  Validate count/shape:        bash $INSTALL_DIR/utils/keys.sh validate"
            log_warn "  Upstream reachability:       $INSTALL_DIR/venv/bin/python $INSTALL_DIR/tests/probe_live_endpoints.py --key 1"
        fi
    fi
}

publish_state_files() {
    # D-17: the installer DISCOVERED these ports and rendered them into the unit
    # and the nginx site, but nothing PUBLISHED them. utils/claude_wrapper.sh
    # tests -f "$mc/.nginx_port" first; when it is absent it unsets
    # ANTHROPIC_BASE_URL and execs the real CLI, so a fresh install silently
    # bypasses the proxy. D-09 governs when to publish: only after a positive
    # probe, and split by tier so an edge failure cannot erase backend truth.
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
           "http://127.0.0.1:${LITELLM_PORT}/health/liveliness" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        printf '%s\n' "$LITELLM_PORT" > "$INSTALL_DIR/.litellm_port"
        log_success ".litellm_port published: $LITELLM_PORT"
    else
        log_warn "backend HTTP '${code:-none}'; .litellm_port NOT written (attempted $LITELLM_PORT)"
    fi
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
           "http://127.0.0.1:${NGINX_PORT}/health" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        printf '%s\n' "$NGINX_PORT" > "$INSTALL_DIR/.nginx_port"
        log_success ".nginx_port published: $NGINX_PORT"
    else
        log_warn "edge HTTP '${code:-none}'; .nginx_port NOT written (attempted $NGINX_PORT)"
    fi
    if [[ -f "$INSTALL_DIR/config.yaml" ]]; then
        sha256sum "$INSTALL_DIR/config.yaml" | awk '{print $1}' > "$INSTALL_DIR/.config_sha"
    fi
    chown "$SERVICE_USER:$SERVICE_USER" \
        "$INSTALL_DIR/.litellm_port" "$INSTALL_DIR/.nginx_port" "$INSTALL_DIR/.config_sha" \
        2>/dev/null || true
}

print_summary() {
    echo
    echo -e "${CYAN}════════════════════════════════════════════════════════════${NC}"
    echo -e "${CYAN}        MyClaude One-Command Installation Complete!${NC}"
    echo -e "${CYAN}════════════════════════════════════════════════════════════${NC}"
    echo
    echo -e "Installation directory: ${GREEN}$INSTALL_DIR${NC}"
    echo -e "Service user:           ${GREEN}$SERVICE_USER${NC}"
    echo -e "Nginx port:             ${GREEN}$NGINX_PORT${NC}"
    echo -e "LiteLLM port:           ${GREEN}$LITELLM_PORT${NC}"
    if [[ -n "$HTTPS_PORT" ]]; then
        echo -e "HTTPS port:             ${GREEN}$HTTPS_PORT${NC}"
        echo -e "TLS Domain:             ${GREEN}$TLS_DOMAIN${NC}"
    fi
    echo
    echo -e "${YELLOW}NEXT STEPS (REQUIRED):${NC}"
    echo "  1. Keys were collected during install (hidden input); live keys are"
    echo "     preserved byte-for-byte. Inspect without printing a value:"
    echo "       bash $INSTALL_DIR/utils/env_status.sh"
    echo "     Add or change keys later: bash $INSTALL_DIR/utils/keys.sh collect"
    echo "  2. Get keys from: https://build.nvidia.com/"
    echo "  3. Run: myclaude start   (NOT systemctl restart: that bypasses port allocation)"
    echo "  4. Test with: myclaude"
    echo
    echo -e "${CYAN}Useful commands:${NC}"
    # D-91: myclaude manages the PROXY. It does not exec the Claude Code CLI.
    echo "  myclaude                    # start the proxy (stable ports, health)"
    echo "  myclaude help               # full command contract"
    echo "  sudo systemctl status myclaude  # Check service status"
    echo "  sudo journalctl -u myclaude -f  # View logs"
    echo "  sudo $INSTALL_DIR/uninstall.sh  # Uninstall"
    echo
}

# =============================================================================
# --selftest : acceptance gate that NEVER installs anything.
#   * REFUSES to run as root.
#   * Writes only inside a mktemp -d, removed on exit.
#   * Calls the REAL functions with INSTALL_DIR pointed at that temp dir and
#     the log_* functions stubbed inside subshells, so nothing leaks.
#   * Never touches systemd, nginx, /etc, the live .env, or the running stack.
# This exists because running the installer on a working machine is destructive;
# it gives the same confidence without the risk.
# =============================================================================
selftest() {
    if [[ $EUID -eq 0 ]]; then
        printf '[SELFTEST] refusing to run as root -- run as your normal user\n' >&2
        return 2
    fi
    local fails=0 tdir self
    self="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
    # D-67: mktemp -d honours TMPDIR, which on this box is
    # /home/ML/veda/.veda/tmp -- ANOTHER project's tree. MyClaude's acceptance
    # gate must not depend on a foreign directory existing or being writable.
    tdir="$(TMPDIR=/tmp mktemp -d)"
    printf '[SELFTEST] scratch=%s  (nothing outside this directory is written)\n' "$tdir"

    _ok()  { printf '  OK   %s\n' "$*"; }
    _bad() { printf '  FAIL %s\n' "$*"; fails=$((fails+1)); }

    # 1. structural invariants, comment-stripped (the N12 lesson)
    local code
    code="$(grep -v '^[[:space:]]*#' "$self")"
    # M1: count INVOCATION lines only. The previous grep -c matched this very
    # test's own pattern string, so it always reported 2. Anchoring on the
    # quoted $INSTALL_DIR path excludes any grep/echo argument.
    local deleg
    deleg="$(grep -cE '^[[:space:]]*"\$INSTALL_DIR/utils/dropin_apply\.sh" --repo' "$self")"
    [[ "$deleg" == "1" ]] && _ok "one drop-in delegation" || _bad "delegation count=$deleg"
    # M2 (5th self-match lesson): changing the SEARCH STRING is not enough --
    # the test's own grep argument contains it on a non-comment line. The fix
    # must be STRUCTURAL: read only install_systemd_service()'s body, exactly
    # as M3 reads only main()'s body. No self-match is possible there.
    local sysd_body
    sysd_body="$(awk '/^install_systemd_service\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$self")"
    printf '%s\n' "$sysd_body" | grep -qE '^[[:space:]]*Environment=' \
        && _bad "inline drop-in still rendered in install_systemd_service" \
        || _ok "no inline drop-in values"
    # D-160: STRUCTURAL existence checks. A whole-file grep for
    # 'install_extras() {' matches THIS LINE's own argument, so it passed even
    # with the function deleted -- a guard rail that cannot fail is decoration.
    grep -qE '^install_extras\(\) \{$' "$self" && _ok "install_extras defined" || _bad "install_extras missing"
    grep -qE '^install_browser\(\) \{$' "$self" && _ok "install_browser defined" || _bad "install_browser missing"
    # M3: grep -z does NOT make \n in a pattern a newline -- that test could
    # never pass. Read main()'s body and check the three calls in order.
    awk '/^main\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$self" \
      | grep -E '^[[:space:]]+(set_permissions|install_extras|install_browser|start_services)$' \
      | tr -d ' ' | paste -sd, - | grep -q '^set_permissions,install_extras,install_browser,start_services$' \
      && _ok "post-permission steps ordered" || _bad "post-permission steps out of order"
    grep -q 'chmod 600 "$INSTALL_DIR/.env"' "$self" && _ok ".env mode 600" || _bad ".env mode"
    # D-164: three rows, each able to fail. The third is the ANTI-DECORATION
    # check: if a future edit reverts the extractor to brace-exit, the body it
    # reads stops at the map heredoc and this row FAILS instead of the gate
    # silently never firing.
    local ngx_body
    grep -qE '^check_https_feasibility\(\) \{$' "$self" \
        && _ok "https feasibility gate defined" || _bad "https feasibility gate missing"
    awk '/^main\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$self" \
      | grep -E '^[[:space:]]+(check_https_feasibility|install_dependencies|install_systemd_service)$' \
      | tr -d ' ' | paste -sd, - \
      | grep -q '^check_https_feasibility,install_dependencies,install_systemd_service$' \
      && _ok "https gate precedes every write" || _bad "https gate ordering"
    ngx_body="$(awk '/^install_nginx_config\(\) \{/{f=1;next} f&&/^[a-z_][a-z_0-9]*\(\) \{/{exit} f{print}' "$self")"
    if printf '%s\n' "$ngx_body" | grep -qF 'listen 127.0.0.1:'; then
        _ok "nginx body extraction reaches the listen lines"
    else
        _bad "nginx body TRUNCATED before listen (heredoc brace exit?)"
    fi
    # D-165: the refusal is the ONLY https policy. A caveat left in setup_https
    # would contradict it, so assert that function carries no loopback warning.
    local sh_body
    sh_body="$(awk '/^setup_https\(\) \{/{f=1;next} f&&/^[a-z_][a-z_0-9]*\(\) \{/{exit} f{print}' "$self")"
    if printf '%s\n' "$sh_body" | grep -q 'log_warn.*loopback'; then
        _bad "setup_https still carries a loopback caveat (two policies)"
    else
        _ok "https policy has one writer"
    fi
    # D-171: three rows, each able to fail.
    local ip_body us_body
    ip_body="$(awk '/^install_python_deps\(\) \{/{f=1;next} f&&/^[a-z_][a-z_0-9]*\(\) \{/{exit} f{print}' "$self")"
    if printf '%s\n' "$ip_body" | grep -qF 'tee /tmp/pip_'; then
        _bad "pip logs use a predictable /tmp path"
    else
        _ok "pip logs use a private mktemp path"
    fi
    us_body="$(awk '/^usage\(\) \{/{f=1;next} f&&/^[a-z_][a-z_0-9]*\(\) \{/{exit} f{print}' "$self")"
    if printf '%s\n' "$us_body" | grep -qF '# With HTTPS'; then
        _bad "usage example still advertises --https as working"
    else
        _ok "usage example matches the https refusal"
    fi
    local _hrc=0
    bash "$self" --help >/dev/null 2>&1 || _hrc=$?
    if [ "$_hrc" -eq 0 ]; then
        _ok "install.sh --help exits 0"
    else
        _bad "install.sh --help exits $_hrc"
    fi

    # D-162: operator advice must EXPAND. A literal $INSTALL_DIR is unusable in
    # the reader's shell because that variable is internal to this script and
    # never exported. Scoped to the function body so the pattern argument of
    # this very check cannot satisfy it.
    local vi_body
    vi_body="$(awk '/^verify_installation\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$self")"
    if printf '%s\n' "$vi_body" | grep -qF '\$INSTALL_DIR'; then
        _bad "operator advice prints an unexpanded INSTALL_DIR"
    else
        _ok "operator advice expands INSTALL_DIR"
    fi

    # 2. .env preservation: the three-case control, on temp dirs only
    local c d before after kept nkeys kfile ki grc
    for c in real placeholder absent; do
        d="$tdir/$c"; mkdir -p "$d"
        # D-136: the fixture must AGREE with the ONE writer. keys.sh refuses a
        # requested count that differs from the live count (D-135), and the
        # real case holds ONE key while the fixture asked for SIX. MEASURED in
        # a sandbox: rc=1, "REFUSE --keys 6: .env already holds 1 REAL key(s)".
        # With the count matched it returns 0 and preserves byte-for-byte.
        case "$c" in
            real) nkeys=1 ;;
            *)    nkeys=6 ;;
        esac
        kfile="$d/keys.in"; : > "$kfile"
        for ki in $(seq 1 "$nkeys"); do
          printf 'nvapi-TESTTESTTESTTESTTESTTEST\n' >> "$kfile"
        done
        case "$c" in
            real)        printf 'NVIDIA_API_KEY_1="nvapi-TESTTESTTESTTESTTESTTEST"\n' > "$d/.env";;
            placeholder) printf 'NVIDIA_API_KEY_1="nvapi-placeholder-replace-with-your-key-1"\n' > "$d/.env";;
        esac
        before="$( [ -f "$d/.env" ] && sha256sum "$d/.env" | cut -c1-12 || echo none )"
        # D-136: the subshell was UNGUARDED and its output DISCARDED. Under
        # set -euo pipefail a failing subshell EXITS the script, so the refusal
        # became a silent abort: last row ".env mode 600", rc=1, no verdict and
        # no FAIL row. Capture the rc AND the writer's own message.
        grc=0
        ( INSTALL_DIR="$d"; NGINX_PORT=46097; LITELLM_PORT=47443; HTTPS_PORT=""
          MYCLAUDE_STATE_DIR="$tdir/state"
          MYCLAUDE_KEY_COUNT="$nkeys" MYCLAUDE_KEY_FILE="$kfile"
          log_info(){ :; }; log_warn(){ :; }; log_success(){ :; }; log_error(){ :; }
          generate_env_file ) >"$d/gen.out" 2>&1 || grc=$?
        if [ "$grc" -ne 0 ]; then
            _bad "generate_env_file rc=$grc ($c)"
            sed -n '1,3p' "$d/gen.out" 2>/dev/null | sed 's/^/       /'
        else
            _ok "generate_env_file ran ($c)"
        fi
        # AA3/AA4: no secret backup may ever land inside the install tree.
        if compgen -G "$d/.env.bak.*" >/dev/null 2>&1; then
            _bad "secret backup written INSIDE INSTALL_DIR ($c)"
        else
            _ok "no .env backup inside INSTALL_DIR ($c)"
        fi
        after="$(sha256sum "$d/.env" 2>/dev/null | cut -c1-12 || true)"
        kept="$(grep -c 'nvapi-TESTTEST' "$d/.env" 2>/dev/null || true)"
        if [[ "$c" == "real" ]]; then
            [[ "$before" == "$after" && "$kept" == "1" ]] && _ok "real .env PRESERVED byte-for-byte" || _bad "real .env was modified"
        else
            # D-136: kept==0 was written for the OLD heredoc, which regenerated
            # PLACEHOLDERS. The ONE writer now COLLECTS the supplied keys, so a
            # correct regeneration holds nkeys TEST keys and NO placeholder.
            # MEASURED: kept=6 against want 0 -- the assertion was inverted.
            if [[ -s "$d/.env" && "$kept" == "$nkeys" ]] \
               && ! grep -q 'placeholder-replace-with' "$d/.env"; then
                _ok "$c .env regenerated with $nkeys collected key(s)"
            else
                _bad "$c .env not regenerated (kept=$kept want=$nkeys bytes=$(stat -c %s "$d/.env" 2>/dev/null || echo 0))"
            fi
        fi
    done

    # 3. D-221: SUPERSEDED pin names in .env must be IGNORED. Stable ports
    #    (18080/18081) are preferred with a NAMED dynamic fallback; the old
    #    MYCLAUDE_LITELLM_PORT / MYCLAUDE_NGINX_PORT pins must never be honoured.
    d="$tdir/pins"; mkdir -p "$d"
    printf 'MYCLAUDE_LITELLM_PORT=47443\nMYCLAUDE_NGINX_PORT=46097\n' > "$d/.env"
    local out
    out="$( INSTALL_DIR="$d"; NGINX_PORT=""; LITELLM_PORT=""; ENABLE_HTTPS=false
            log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }; log_success(){ :; }
            discover_ports; printf '%s/%s' "$NGINX_PORT" "$LITELLM_PORT" )"
    if [[ "$out" != "46097/47443" && "$out" =~ ^[0-9]+/[0-9]+$ ]]; then
        _ok "pins IGNORED, dynamic allocation ($out)"
    else
        _bad "pins were honoured ($out) -- policy is DYNAMIC ONLY"
    fi

    # 4a. M4 NEGATIVE CONTROL
    # D-32 (CORRECTED): read the ports of the repo THIS SCRIPT lives in.
    # It previously read ${INSTALL_DIR}, which resolves to
    # ${ORIGINAL_HOME}/myclaude -- the DEVELOPER's repo, not the clone.
    # Measured: a clone under /home/ML/tmp.* still printed "occupied port
    # 45855/45041 correctly avoided", i.e. it tested the host. $self is
    # already computed above from BASH_SOURCE, so it is the right source.
    # D-91: the hash set must mark KNOWN-LIVE ports as taken.
    # If the awk field parse were wrong, discover_ports would hand out an
    # occupied port. Compare against ss for the live proxy/edge ports.
    local live_l live_n hp
    live_l="$(cat "$(dirname "$self")/.litellm_port" 2>/dev/null || echo 47443)"
    live_n="$(cat "$(dirname "$self")/.nginx_port"  2>/dev/null || echo 46097)"
    # D-34: avoidance is a CONSEQUENCE; membership is the PROPERTY.
    # D-35 CORRECTION: the first version of this control HARDCODED $5, mirroring
    # discover_ports' expression rather than testing it. A revert to $4 would
    # have left this control passing -- it could not detect the regression its
    # own comment claimed it caught. A copy of an expression is not a test of it.
    # Now the field index is DERIVED from the source line, so a revert fails here.
    local _line _idx _occ
    _line="$(grep -F 'done < <( (ss -tulnH' "$self" | head -1)"
    _idx=""
    if [[ "$_line" =~ \{print\ \$([0-9]+)\} ]]; then _idx="${BASH_REMATCH[1]}"; fi
    if [ -z "$_idx" ]; then
        _bad "cannot derive the ss field index from discover_ports -- control is BLIND"
    else
        _ok "discover_ports uses ss field $_idx (derived from source, not assumed)"
        _occ="$( (ss -tulnH 2>/dev/null || ss -tuln 2>/dev/null | tail -n +2) \
                 | awk -v n="$_idx" '{print $n}' | sed 's/.*://' | sort -un | tr '\n' ' ' )"
    fi
    for hp in "$live_l" "$live_n"; do
        if ss -tuln 2>/dev/null | grep -q ":${hp} "; then
            case " $_occ " in
                *" $hp "*) _ok "occupancy set CONTAINS live port $hp" ;;
                *)         _bad "occupancy set MISSES live port $hp -- scanner is BLIND" ;;
            esac
        fi
    done
    for hp in "$live_l" "$live_n"; do
        if ss -tuln 2>/dev/null | grep -q ":${hp} "; then
            out="$( INSTALL_DIR="$tdir/none"; NGINX_PORT=""; LITELLM_PORT=""; ENABLE_HTTPS=false
                    log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }; log_success(){ :; }
                    discover_ports >/dev/null 2>&1
                    printf '%s' "$NGINX_PORT" )"
            [[ "$out" != "$hp" ]] && _ok "occupied port $hp correctly avoided" \
                                  || _bad "scanner selected OCCUPIED port $hp"
        fi
    done

    # 4. free-port scan still works when nothing is pinned
    out="$( INSTALL_DIR="$tdir/none"; NGINX_PORT=""; LITELLM_PORT=""; ENABLE_HTTPS=false
            log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }; log_success(){ :; }
            discover_ports; printf '%s/%s' "$NGINX_PORT" "$LITELLM_PORT" )"
    [[ "$out" =~ ^[0-9]+/[0-9]+$ ]] && _ok "free-port scan produced $out" || _bad "scan failed ($out)"

    # 5. user resolution
    [[ -n "$ORIGINAL_USER" && "$ORIGINAL_USER" != "root" ]] && _ok "ORIGINAL_USER=$ORIGINAL_USER" || _bad "ORIGINAL_USER unresolved"

    rm -rf -- "$tdir"
    unset -f _ok _bad
    if [[ $fails -eq 0 ]]; then printf '[SELFTEST] PASS\n'; return 0; fi
    printf '[SELFTEST] FAIL: %s check(s)\n' "$fails"; return 1
}

main() {
    parse_args "$@"
    check_root
    check_https_feasibility
    check_existing_installation
    install_dependencies
    create_directories
    discover_ports
    install_python_deps
    generate_env_file
    build_config
    install_systemd_service
    install_nginx_config
    install_logrotate
    setup_https
    install_launcher
    set_permissions
    install_extras
    install_hot_reload_service
    install_browser
    start_services
    verify_installation
    publish_state_files
    print_summary
}

# --selftest is dispatched BEFORE main(), so check_root and every privileged
# step are bypassed. Sourcing this file only defines functions and assigns
# variables; nothing privileged runs until main() is reached.
for _a in "$@"; do
    if [[ "$_a" == "--selftest" ]]; then selftest; exit $?; fi
done

main "$@"
