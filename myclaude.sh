#!/bin/bash
# =============================================================================
# myclaude.sh - the SINGLE entry point for the MyClaude proxy.  v7.2
#
# v7.1 -> v7.2 (2026-12-31, earned by two measurements):
#   D-221 STABLE PORTS (SUPERSEDES D-01). MEASURED 03:21: every start churned
#         ports; a RUNNING Claude Code session keeps its old base URL, so it
#         got ECONNREFUSED until /exit+resume. edge=18080 backend=18081 by
#         default; override MYCLAUDE_EDGE_PORT/MYCLAUDE_BACKEND_PORT in .env.
#   HR-5  concurrency_guard._acquire_slot was an ORPHANED module-level def
#         (col 0 at line 326; class at 540) -> every pre_call AttributeError
#         -> guard FAILED OPEN. Repaired by utils/patch_guard.py (binding).
#   HR-6  nginx apply is RELOAD-FIRST (graceful; the edge socket survives).
#         The old '1 site -> full restart' branch DROPPED the edge socket.
#         NG1's verify-bound-socket + escalation is preserved.
#   HR-7  start holds .hot_reload.lock (the watcher's OWN lock) so an
#         auto-reload can never trample a manual start; restart keeps nginx
#         UP (MC_KEEP_EDGE=1) so sessions see retryable 502, not refusal;
#         start re-baselines the watcher hash (no redundant auto-reload).
#   HR-20 nginx edge rate 30r/m -> 240r/m, burst 10 -> 60 (see LIMIT_EOF below).
#         Re-applied after the D-227 restore from myclaude.sh.bak.1798688476.
#
# v7 -> v7.1 (2026-12-31, earned by a measurement):
#   HR-1  hot-reload NEVER sends SIGHUP. MEASURED: ExecReload=/bin/kill -HUP
#         killed LiteLLM MainPID twice (02:29:20, 02:31:53); systemd counts a
#         HUP death as CLEAN, so Restart=on-failure left the proxy DEAD.
#         utils/hot_reload.py v2 now does validate -> rebuild -> health-gated
#         systemctl restart on the SAME ports. See 10-reload-safety.conf.
#   HR-2  hot-reload subcommands (reload|validate|status|daemon|start|stop)
#         actually work; v7 forwarded bare words to an argparse that only
#         understood --flags, so the documented contract exited 2.
#   HR-3  status grep typo 'SWEeper' fixed; pre_call errors now surface.
#   HR-4  stop's pgrep pattern takes tail -1 (D-67 banner hardening parity).
#
# v6 -> v7, four structural changes, each earned by a measurement:
#
#   V7-1 DISPATCH BEFORE CREDENTIALS. v6 loaded .env (exit 1 on any problem) and
#        allocated two ephemeral ports at TOP LEVEL, before `case "$1"`. So
#        `myclaude help` failed outright on a box with no .env, and `status`
#        spawned python3 three times to allocate ports it never used. Help,
#        status, logs, enable and disable need NO credentials and NO ports.
#        Only start/restart load .env and allocate.
#
#   V7-2 REAL help, AND A NON-ZERO EXIT FOR AN UNKNOWN COMMAND. v6 had no help
#        branch: `myclaude help` fell through to `*)`, printed one usage line and
#        exited 0 -- so `myclaude frobnicate` also exited 0. Now help is explicit
#        and an unknown command exits 2.
#
#   V7-3 status MUST NOT PROMPT. v6 line 314 ran `sudo journalctl`, which blocked
#        mid-report on a tty and vanished silently without one. Now sudo -n, with
#        an honest UNKNOWN when the cache is cold.
#
#   V7-4 stop MUST COUNT COLLATERAL. start counts enabled nginx sites before
#        touching nginx; stop stopped it unconditionally, taking every other
#        site down. Now symmetric.
#
# PRESERVED, each previously measured and proven:
#   PORTABILITY   MYCLAUDE_DIR / MYCLAUDE_INSTALL_DIR override (install.sh --dir)
#   EE6           eval accepts ONLY ^export NAME= lines (MPS banner injection)
#   D-01          SUPERSEDED by D-221 (stable ports) -- dynamic churn killed
#                 live sessions; see header. All other records stand.
#   D-09 / MM2    .litellm_port published after backend health, .nginx_port after
#                 edge health -- split by tier so an edge failure cannot erase
#                 backend truth
#   MM4           on edge failure the attempted port is PRINTED, never written
#   NG1 / D-04    nginx apply mode chosen from collateral, then the BOUND SOCKET
#                 is verified; a rejected SIGHUP escalates to a full restart
#   DD4           pgrep -f ERE-escapes the config path and excludes our own PID
#   v6            reset-failed before restart; EARLY BAIL on 'failed'
#   v7            per-key concurrency cap 16 (was 14); spillover + queue when saturated
#
# USAGE: myclaude {start|restart|status|logs|stop|enable|disable|help|hot-reload}
#        Run `myclaude help` for the full contract.
# =============================================================================

MYCLAUDE_DIR="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$HOME/myclaude}}"
DOTENV="$MYCLAUDE_DIR/.env"
UNIT="myclaude"

usage() {
    # The heredoc delimiter MUST NOT appear as a line anywhere in the body.
    # The previous version used USAGE as BOTH the delimiter and a section
    # heading, so bash closed the heredoc at the heading (line 52) and parsed
    # the remaining help text as commands -- "read logs (see below)" hit '('
    # and the whole script failed bash -n. Delimiter is now MC_USAGE_EOF and
    # the heading is COMMANDS.
    cat <<'MC_USAGE_EOF'
myclaude - single entry point for the MyClaude proxy (Claude Code -> NVIDIA NIM)

COMMANDS
  myclaude                      same as `myclaude start`
  myclaude start                resolve STABLE ports, rebuild config, apply the drop-in,
                                render nginx, start both tiers, verify health,
                                publish .litellm_port / .nginx_port
  myclaude restart              stop-to-start; the nginx EDGE STAYS UP (live sessions
                                see a brief retryable 502, never a dead port)
  myclaude status               services, autostart state, live ports, guard tail
  myclaude logs [opts] [target] read logs (see below)
  myclaude stop                 stop the proxy, sweep stray litellm processes,
                                clear the published state files
  myclaude enable               start the proxy automatically at boot
  myclaude disable              do not start it at boot
  myclaude verify [--env-only]   run EVERY gate; exit 0 pass / 1 fail / 3 unknown
  myclaude ship -m "subject"     verify, stage, commit, push -- one command
  myclaude vendor {list|status|fetch|update|pin|remove|doctor}
                                pinned third-party checkouts inside this repo
  myclaude paperclip {fetch|status|update|pin|remove}
                                manage the Paperclip source at ./paperclip
  myclaude hot-reload {reload|validate|status|daemon|start|stop}
                                SAFE reload: validate -> rebuild -> health-gated
                                restart on the SAME ports (brief interruption;
                                in-flight streams are cut). NEVER SIGHUP.
                                start/stop manage the optional watcher unit
                                (myclaude-hot-reload.service).
  myclaude help                 this text

LOGS
  myclaude logs                 last 40 guard lines + 40 proxy journal lines
  myclaude logs -f              follow (guard lines also reach journald)
  myclaude logs -n 100          last 100 lines
  myclaude logs guard           guard.log only
  myclaude logs proxy           LiteLLM journal only
  myclaude logs edge            nginx journal only

NOTES
  * Ports are STABLE (D-221, supersedes D-01): edge=18080 backend=18081 by
    default, below the Linux ephemeral range so outbound sockets cannot
    collide. Override in .env: MYCLAUDE_EDGE_PORT / MYCLAUDE_BACKEND_PORT
    (1024-32767). MEASURED: dynamic churn gave every RUNNING Claude Code
    session ECONNREFUSED until /exit+resume; a fixed edge survives restarts.
  * myclaude start and myclaude restart do EVERYTHING. Do not run
    systemctl restart myclaude, build_config.sh, or nginx by hand: those skip
    port allocation, the nginx render, the four-witness drop-in check and
    .config_sha, which is how the unit and nginx get out of sync.
  * hot-reload NEVER sends SIGHUP: LiteLLM/uvicorn die on it (measured
    2026-12-31, MainPID killed twice). Reload = validated rebuild + a
    controlled systemctl restart + backend health gate. Ports do NOT change.
  * enable/disable change BOOT policy only. Use start/stop for right now.
  * On WSL, systemd units start when the distro starts. Windows boot does not
    start WSL by itself.

EXIT CODES
  0 success   1 runtime failure   2 unknown command or bad usage
MC_USAGE_EOF
}

need_repo() {
    cd "$MYCLAUDE_DIR" || { echo "cannot cd $MYCLAUDE_DIR" >&2; exit 1; }
    # D-113: VIRTUAL_ENV does NOT select the interpreter -- only PATH does
    # (measured). The old `[ -z "$VIRTUAL_ENV" ]` guard therefore SKIPPED
    # activation whenever another project's venv was active, while PATH
    # still pointed at that foreign python. Resolve explicitly instead.
    # shellcheck disable=SC1091
    # D-114: a missing resolver must be NAMED, not "command not found".
    [ -f "$MYCLAUDE_DIR/utils/python.sh" ] || {
      printf 'myclaude: resolver missing: %s/utils/python.sh\n' "$MYCLAUDE_DIR" >&2
      printf '   this tree is incomplete; re-clone or restore utils/python.sh\n' >&2
      exit 1; }
    . "$MYCLAUDE_DIR/utils/python.sh"
    mc_python_resolve || exit 1
}

# Called ONLY by start/restart. help/status/logs/enable/disable never need it.
load_env() {
    [ -f "$DOTENV" ] || { echo "$DOTENV missing" >&2; exit 1; }
    local exports
    exports=$(python3 - "$DOTENV" <<'PY'
import shlex, sys, re
raw = open(sys.argv[1], "rb").read().decode("utf-8-sig", "replace")
raw = raw.replace("\r\n", "\n").replace("\r", "\n")
for line in raw.splitlines():
    line = line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    k, v = k.strip(), v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
        print(f"export {k}={shlex.quote(v)}")
PY
)
    # EE6: eval executes whatever the child printed. If python3 is an alias or
    # wrapper that writes a banner to stdout, that banner becomes a command.
    # Accept ONLY well-formed export statements.
    exports=$(printf '%s\n' "$exports" | grep -E '^export [A-Za-z_][A-Za-z0-9_]*=' || true)
    if [ -z "$exports" ]; then
        echo ".env parser produced 0 usable exports - unreadable/empty, or stdout polluted" >&2
        exit 1
    fi
    eval "$exports"
    local missing="" i v
    # D-132: N is DERIVED from .env, not typed. The six-slot loop refused to
  # start a legitimate 1-key install. utils/keys.sh owns the count and asserts
  # CONTIGUITY -- count alone would call slots 1,2,4 sound.
  local nkeys
  nkeys="$(bash "${MYCLAUDE_DIR}/utils/keys.sh" count 2>/dev/null || true)"
  case "$nkeys" in ''|*[!0-9]*) echo "cannot derive NVIDIA key count from .env" >&2; exit 1 ;; esac
  for i in $(seq 1 "$nkeys"); do
        eval "v=\${NVIDIA_API_KEY_$i:-}"
        [ -n "$v" ] || missing="$missing NVIDIA_API_KEY_$i"
    done
    [ -n "${LITELLM_MASTER_KEY:-}" ] || missing="$missing LITELLM_MASTER_KEY"
    if [ -n "$missing" ]; then
        echo ".env did not load (missing:$missing)" >&2
        exit 1
    fi
    echo ".env loaded via python parser ($nkeys keys + master)"
}

get_free_port() {
    # D-67: EE1 parity with install.sh. Bare python3 can be a wrapper that
    # prints an ADMIT banner on STDOUT -- MEASURED on this host. This file
    # escaped it only because venv/bin/activate puts venv/bin first in PATH:
    # ordering, not a defence. With no venv the banner becomes the "port".
    # Absolute interpreter AND an all-digits line filter, range-checked.
    local _py _p
    _py="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
    _p="$("$_py" -c 'import socket;s=socket.socket();s.bind(("",0));print(s.getsockname()[1]);s.close()' 2>/dev/null | grep -E '^[0-9]{1,5}$' | tail -1)"
    if [[ "$_p" =~ ^[0-9]+$ ]] && (( _p >= 1024 && _p <= 65535 )); then
        printf "%s\n" "$_p"
    else
        return 1
    fi
}

port_state() {   # port_state <port> -> prints FREE or BUSY (D-67 filtered)
    local _py
    _py="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
    "$_py" -c 'import socket,sys
s=socket.socket()
# D-221b: match SERVER semantics (uvicorn/nginx set SO_REUSEADDR). A TIME_WAIT
# port is rebindable by them; without this the probe said BUSY and restart aborted.
s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
try:
    s.bind(("127.0.0.1",int(sys.argv[1])));print("FREE")
except OSError:
    print("BUSY")
finally:
    s.close()' "$1" 2>/dev/null | grep -E '^(FREE|BUSY)$' | tail -1
}

resolve_ports() {
    # D-221: STABLE ports. BUSY is acceptable ONLY when the port is our own
    # published coordinate (we are restarting ourselves); a foreign listener
    # is a hard, named error -- never a silent fallback to a random port.
    NGINX_PORT="${MYCLAUDE_EDGE_PORT:-18080}"
    LITELLM_PORT="${MYCLAUDE_BACKEND_PORT:-18081}"
    local p st
    for p in "$NGINX_PORT" "$LITELLM_PORT"; do
        case "$p" in ''|*[!0-9]*) echo "invalid port '$p' (MYCLAUDE_EDGE_PORT/MYCLAUDE_BACKEND_PORT)" >&2; exit 1 ;; esac
        if (( p < 1024 || p > 32767 )); then
            echo "port $p outside 1024-32767: stay BELOW the ephemeral range (32768-60999)" >&2
            exit 1
        fi
    done
    if [ "$NGINX_PORT" = "$LITELLM_PORT" ]; then
        echo "edge and backend ports must differ (both '$NGINX_PORT')" >&2; exit 1
    fi
    st="$(port_state "$NGINX_PORT")"
    [ -n "$st" ] || { echo "cannot probe edge port $NGINX_PORT (python3 failed)" >&2; exit 1; }
    if [ "$st" = BUSY ] && [ "$(cat .nginx_port 2>/dev/null)" != "$NGINX_PORT" ]; then
        echo "edge port $NGINX_PORT is BUSY and not ours. Inspect: ss -ltnp | grep :$NGINX_PORT" >&2
        echo "   pick another: echo 'MYCLAUDE_EDGE_PORT=18090' >> .env" >&2
        exit 1
    fi
    st="$(port_state "$LITELLM_PORT")"
    [ -n "$st" ] || { echo "cannot probe backend port $LITELLM_PORT (python3 failed)" >&2; exit 1; }
    if [ "$st" = BUSY ] && [ "$(cat .litellm_port 2>/dev/null)" != "$LITELLM_PORT" ]; then
        echo "backend port $LITELLM_PORT is BUSY and not ours. Inspect: ss -ltnp | grep :$LITELLM_PORT" >&2
        echo "   pick another: echo 'MYCLAUDE_BACKEND_PORT=18091' >> .env" >&2
        exit 1
    fi
    echo "Stable ports (D-221): edge=$NGINX_PORT backend=$LITELLM_PORT"
}

wait_for() {   # wait_for <url> <tries> <label>
    local url="$1" tries="$2" label="$3" i
    for i in $(seq 1 "$tries"); do
        if curl -sf -o /dev/null --max-time 3 "$url"; then
            echo "$label ready (${i}s)"; return 0
        fi
        sleep 1
    done
    echo "$label NOT ready after ${tries}s"; return 1
}

ng_sites() { find /etc/nginx/sites-enabled -maxdepth 1 -type l 2>/dev/null | wc -l; }

# V7-2: help is answered BEFORE anything that could fail. No repo, no .env,
# no sudo, no python. It must work on a box where nothing is installed yet.
case "${1:-}" in
    help|-h|--help) usage; exit 0 ;;
esac

need_repo

case "${1:-start}" in
    start|"")
        load_env
        # HR-7: hold the SAME lock the watcher flocks (SafeReloader.reload in
        # utils/hot_reload.py). While we hold it, a watcher-triggered reload
        # gets 'flock busy' and SKIPS -- auto-reload can never trample a start.
        exec 9>"$MYCLAUDE_DIR/.hot_reload.lock"
        flock -x 9
        # D-221 (supersedes D-01): STABLE ports; live sessions depend on them.
        resolve_ports

        echo "Starting MyClaude Proxy System..."
        echo "Rebuilding config.yaml..."
        if [ -x ./build_config.sh ]; then
            ./build_config.sh || { echo "build_config.sh failed - aborting."; exit 1; }
        else
            echo "build_config.sh not found/executable. Cannot proceed."; exit 1
        fi
        # D-114: the cleanup used to run BEFORE the build. MEASURED in a scratch
        # tree with a failing build_config.sh: BOTH port files were gone while
        # the live stack was still running, so claude() lost its coordinates.
        # That is exactly what happened during the D-112 package outage. A
        # failed build must not destroy state it did not create. The files are
        # still republished only AFTER health (D-09/MM2), so the intent of the
        # cleanup -- no stale coordinates during the restart window -- is kept.
        echo "Cleaning up stale state files..."
        # HR-6/D-09: never delete a coordinate that is STILL TRUE. With stable
        # ports the edge keeps serving this exact port across the whole start,
        # so .nginx_port survives (new claude() shells work mid-start too).
        rm -f .litellm_port .litellm_pid .nginx_pid
        if [ "$(cat .nginx_port 2>/dev/null)" != "$NGINX_PORT" ] || ! systemctl is-active --quiet nginx; then
            rm -f .nginx_port
        fi
        sha256sum config.yaml | awk '{print $1}' > .config_sha

        # D-09: state files are NOT written here. dropin_apply.sh can abort below,
        # and writing them first is what left .litellm_port naming a dead port.
        echo "LiteLLM port: $LITELLM_PORT    Nginx port: $NGINX_PORT (published after health)"

        echo "Ensuring systemd drop-in (WorkingDirectory/PYTHONPATH/guard caps)..."
        sudo mkdir -p /etc/systemd/system/${UNIT}.service.d
        "${MYCLAUDE_DIR}/utils/dropin_apply.sh" --repo "$MYCLAUDE_DIR" --apply || exit 1

        echo "Updating ${UNIT}.service with port $LITELLM_PORT..."
        sudo sed -i "s/--port [0-9]\+/--port $LITELLM_PORT/g" /etc/systemd/system/${UNIT}.service
        sudo sed -i "s/Environment=\"PORT=[0-9]\+\"/Environment=\"PORT=$LITELLM_PORT\"/g" /etc/systemd/system/${UNIT}.service
        sudo systemctl daemon-reload

        echo "Generating Nginx config for port $NGINX_PORT..."
        sudo mkdir -p /etc/nginx/conf.d
        cat << LIMIT_EOF | sudo tee /etc/nginx/conf.d/myclaude-limit.conf >/dev/null
# Edge rate limit -- HR-20 (D-228): 240 r/m = 6 keys x ~40 r/m, burst 60.
# The zone keys on the CLIENT key, so the old 30 r/m throttled ALL traffic to
# 0.5 r/s while the fleet offered 6 x ~40. MEASURED: the 429 bodies were nginx
# HTML, not LiteLLM JSON -- a self-inflicted outage, the D-17 class one layer up.
# MEASURED: the claude() wrapper exports ANTHROPIC_API_KEY, so Claude Code sends
# x-api-key, NOT Authorization. nginx SKIPS a limit_req whose key is empty, so
# keying this zone on \$http_authorization alone made the 30 r/m limit INERT for
# the primary client. Map x-api-key first, fall back to Authorization for
# OpenAI-style callers. Both empty -> empty key -> no per-key limit (the guard
# still caps at 16/key, so this is not an unbounded path).
map \$http_x_api_key \$myclaude_client_key {
    default \$http_x_api_key;
    ""      \$http_authorization;
}
limit_req_zone \$myclaude_client_key zone=api_key_limit:10m rate=240r/m;
LIMIT_EOF

        cat << NGINX_EOF | sudo tee /etc/nginx/sites-available/myclaude >/dev/null
server {
    listen 127.0.0.1:$NGINX_PORT;
    listen [::1]:$NGINX_PORT;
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

        proxy_pass http://127.0.0.1:$LITELLM_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_connect_timeout 10s;
        proxy_send_timeout 3600s;
        proxy_read_timeout 3600s;

        # CRITICAL for Claude Code: SSE must not be buffered
        proxy_buffering off;
        proxy_request_buffering off;
    }

    location = /health {
        access_log off;
        return 200 "healthy\n";
        add_header Content-Type text/plain;
    }

    # Never expose LiteLLM admin surface
    # D-78: /ui was NOT covered. MEASURED through the edge: /ui -> 307,
    # /ui/ -> 200. LiteLLM serves its admin UI there. With the backend on
    # loopback nginx is the SOLE enforcement point, so a missed route is
    # the whole control. A denylist is the wrong shape long-term -- an
    # allowlist (/v1/ + health, deny the rest) is the structural fix.
    location ~ ^/(admin|config|keys|spend|ui) {
        deny all;
        return 404;
    }
    location / { return 404; }
}
NGINX_EOF

        sudo ln -sf /etc/nginx/sites-available/myclaude /etc/nginx/sites-enabled/myclaude
        if ! sudo nginx -t >/dev/null 2>&1; then
            echo "Nginx config test failed:"; sudo nginx -t; exit 1
        fi

        echo "Restarting ${UNIT}.service..."
        # v6: a crash loop latches the unit in 'failed' with StartLimitBurst
        # exhausted; restart then refuses to run ExecStart at all.
        sudo systemctl reset-failed "$UNIT" 2>/dev/null || true
        sudo systemctl restart "$UNIT"

        # v6 EARLY BAIL: unit state is authoritative and instant.
        BOOT_FAILED=0
        for i in $(seq 1 90); do
            ST=$(systemctl is-active "$UNIT" 2>/dev/null || true)
            if [ "$ST" = "active" ]; then break; fi
            if [ "$ST" = "failed" ]; then BOOT_FAILED=1; break; fi
            sleep 1
        done
        if [ "$BOOT_FAILED" -eq 1 ]; then
            echo "${UNIT}.service entered 'failed' after ${i}s - aborting early"
            echo "   Decisive lines:"
            sudo journalctl -u "$UNIT" -n 80 --no-pager 2>/dev/null \
              | grep -E "ValueError|Traceback|Error|error|guard:|callback" | tail -20
            echo "   Full log: myclaude logs -n 120 proxy"
            exit 1
        fi

        if ! wait_for "http://127.0.0.1:$LITELLM_PORT/health/liveliness" 90 "LiteLLM"; then
            wait_for "http://127.0.0.1:$LITELLM_PORT/health" 30 "LiteLLM (/health)" || {
                echo "--- last 40 log lines ---"; sudo journalctl -u "$UNIT" -n 40 --no-pager
                exit 1
            }
        fi

        # MM2: backend readiness is INDEPENDENT of the edge. Publish its port now.
        echo "$LITELLM_PORT" > .litellm_port
        echo ".litellm_port published: $LITELLM_PORT (backend confirmed ready)"

        echo "Applying nginx (backend is warm; the edge socket must NOT drop)..."
        # HR-6 (refines NG1/D-04): RELOAD FIRST, always. MEASURED 03:21: the
        # old '1 site -> full restart' branch CLOSED the edge socket and live
        # sessions got ECONNREFUSED. reload is graceful: the listening socket
        # survives and old workers drain. NG1's exception still holds (a
        # zone-KEY change is rejected ASYNCHRONOUSLY), so VERIFY the bound
        # socket and escalate to a full restart only when reload failed.
        if ! sudo nginx -t >/dev/null 2>&1; then
            echo "nginx -t FAILS - not touching a running edge. Error:"
            sudo nginx -t 2>&1 | sed 's/^/     /'
        elif ! systemctl is-active --quiet nginx; then
            sudo systemctl start nginx || echo "nginx start failed"
        else
            echo "   graceful reload (edge socket stays bound)"
            if ! sudo systemctl reload nginx; then
                echo "reload command failed:"
                sudo journalctl -u nginx -n 20 --no-pager | sed 's/^/     /'
            fi
            sleep 1
            NG_BOUND=$(sudo ss -ltnp 2>/dev/null | grep -i nginx | awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ')
            case " ${NG_BOUND} " in
                *" $NGINX_PORT "*) : ;;
                *)
                    echo "reload did NOT apply: bound [$NG_BOUND] != intended $NGINX_PORT"
                    echo "   nginx says:"; sudo journalctl -u nginx -n 12 --no-pager | grep -E 'emerg|warn' | sed 's/^/     /'
                    echo "Escalating to a full restart (nginx -t already passed)..."
                    sudo systemctl restart nginx || echo "nginx restart failed"
                    ;;
            esac
        fi

        if wait_for "http://127.0.0.1:$NGINX_PORT/health" 20 "MyClaude Proxy (nginx)"; then
            echo "$NGINX_PORT" > .nginx_port
            echo "MyClaude Proxy is healthy and ready on port $NGINX_PORT!"
        else
            # MM4: never leave the operator without the attempted coordinates.
            echo "nginx edge NOT ready. Attempted edge port: $NGINX_PORT"
            echo "   Backend IS up: .litellm_port=$(cat .litellm_port 2>/dev/null)"
            echo "   .nginx_port deliberately NOT written (claude() must not target a dead edge)"
            echo "   nginx says:"; sudo journalctl -u nginx -n 20 --no-pager | sed 's/^/     /'
            echo "   Recover: myclaude restart"
        fi

        sleep 2
        if grep -q "guard: module loaded" guard.log 2>/dev/null; then
            echo "concurrency_guard WIRED (guard.log: $(grep 'module loaded' guard.log | tail -1))"
        else
            echo "guard.log has no 'module loaded' - callbacks not firing?"
            echo "   Check: myclaude logs -n 60 proxy"
        fi

        # D-208: verify the CURRENT generation. The --apply above ran BEFORE the
        # restart, so its four witnesses described the process it was about to
        # replace. MEASURED: it reported proxy start 11:00:18 while the new
        # generation loaded at 11:02:06. A disagreement here is a WARNING, not an
        # abort -- the stack is already serving and the ports are published.
        echo "Re-verifying the drop-in against the RUNNING generation..."
        if "${MYCLAUDE_DIR}/utils/dropin_apply.sh" --repo "$MYCLAUDE_DIR" --verify-only >/tmp/mc-postverify.log 2>&1; then
            echo "   post-restart witnesses AGREE ($(grep -m1 'proxy start' /tmp/mc-postverify.log | sed 's/^ *//'))"
        else
            echo "   WARNING: post-restart witnesses DISAGREE -- the running process may not"
            echo "            carry the drop-in. Inspect: utils/dropin_apply.sh --verify-only"
            tail -6 /tmp/mc-postverify.log | sed 's/^/      /'
        fi

        # D-220: fire-and-forget catalog refresh. --no-block returns immediately,
        # so a multi-hour capability sweep can never slow this start. Guarded on
        # the unit existing and on a user manager being reachable; every failure
        # is swallowed because the catalog is optional and the proxy is not.
        if systemctl --user cat myclaude-catalog.service >/dev/null 2>&1; then
            systemctl --user start --no-block myclaude-catalog.service >/dev/null 2>&1 || true
            echo "catalog refresh queued in the background (12h timer; does not block this start)"
        fi

        # HR-7b: re-baseline the watcher's source hash. build_config.sh
        # REGENERATES models/scene_*.yaml; without this the watcher could see
        # 'changed' sources and fire a redundant restart right after this start.
        if [ -f "${MYCLAUDE_DIR}/utils/hot_reload.py" ]; then
            HR_PY_BASE="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
            "$HR_PY_BASE" - "$MYCLAUDE_DIR" <<'PY' 2>/dev/null || echo "   note: watcher re-baseline skipped"
import sys
from pathlib import Path
repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "utils"))
from hot_reload import SafeReloader
r = SafeReloader(repo)
r.state.last_source_hash = r.source_hash()
r.state.save(repo)
print("   watcher source-hash re-baselined (no redundant auto-reload)")
PY
        fi

        echo "Tip: open a NEW shell, then type 'claude'."
        ;;

    verify)
        shift || true
        exec bash "${MYCLAUDE_DIR}/utils/verify.sh" "$@"
        ;;

    ship)
        shift || true
        exec bash "${MYCLAUDE_DIR}/utils/ship.sh" "$@"
        ;;

    vendor)
        shift || true
        exec bash "${MYCLAUDE_DIR}/utils/vendor.sh" "$@"
        ;;

    paperclip)
        shift || true
        exec bash "${MYCLAUDE_DIR}/utils/vendor.sh" "${1:-status}" paperclip "${@:2}"
        ;;

    restart|--restart)
        echo "Restarting MyClaude Proxy System..."
        # D-208: the help promises a FULL stop-to-start, and the stray sweep lives
        # ONLY in stop. This branch was a bare `exec start`, so the most-used
        # operation never swept strays -- and this file's own stop comment says a
        # stray doubles the guard cap past NVIDIA's 16-worker wall. MEASURED: the
        # body was three lines with no stop. Now it matches the contract.
        # HR-7c: keep the EDGE alive across restart. MEASURED: stopping nginx
        # gave live sessions fatal ECONNREFUSED; with the edge up the backend
        # gap surfaces as retryable 502 instead.
        MC_KEEP_EDGE=1 bash "$0" stop || exit 1
        exec bash "$0" start
        ;;

    status)
        # V7-3: no credentials, no port allocation, and NO sudo prompt.
        echo "MyClaude Status:"
        echo "--- autostart at boot ---"
        printf '   %s: %s\n' "$UNIT" "$(systemctl is-enabled "$UNIT" 2>&1)"
        printf '   nginx : %s\n' "$(systemctl is-enabled nginx 2>&1)"
        echo "--- live coordinates ---"
        printf '   edge    (.nginx_port)  : %s\n' "$(cat .nginx_port 2>/dev/null || echo 'not published')"
        printf '   backend (.litellm_port): %s\n' "$(cat .litellm_port 2>/dev/null || echo 'not published')"
        echo "--- ${UNIT}.service ---"; systemctl status "$UNIT" --no-pager -n 12
        echo ""; echo "--- nginx.service ---"; systemctl status nginx --no-pager -n 12
        echo ""; echo "--- guard (guard.log, last 12) ---"
        tail -n 12 guard.log 2>/dev/null || echo "   (no guard.log yet)"
        echo ""; echo "--- guard (journal) ---"
        if sudo -n true 2>/dev/null; then
            # HR-3: 'SWEeper' typo fixed; pre_call errors and force-releases now surface.
            sudo -n journalctl -u "$UNIT" --no-pager -n 300 2>/dev/null \
              | grep -E "guard: (new bucket|sweeper|queue timeout|module|pre_call error|force-release)" | tail -8
        else
            echo "   UNKNOWN: sudo cache cold. Run 'sudo -v' then 'myclaude status'."
            echo "   guard.log above is complete and needs no privileges."
        fi
        ;;

    logs)
        # V7-1: no credentials needed. The guard writes to BOTH guard.log and
        # stderr->journald, so following the journal covers guard + proxy.
        shift || true
        FOLLOW=0; N=40; TARGET=all
        while [ $# -gt 0 ]; do
            case "$1" in
                -f|--follow) FOLLOW=1 ;;
                -n) shift; N="${1:-40}" ;;
                -n*) N="${1#-n}" ;;
                guard|proxy|edge|all) TARGET="$1" ;;
                *) printf 'unknown logs option: %s\n' "$1" >&2; exit 2 ;;
            esac
            shift || true
        done
        case "$N" in ''|*[!0-9]*) printf 'logs -n needs a number, got: %s\n' "$N" >&2; exit 2 ;; esac
        if ! sudo -n true 2>/dev/null; then
            echo "note: sudo cache cold - journal targets need 'sudo -v'. guard.log works now." >&2
        fi
        if [ "$FOLLOW" -eq 1 ]; then
            case "$TARGET" in
                guard) exec tail -n "$N" -F guard.log ;;
                edge)  exec sudo journalctl -u nginx -n "$N" -f ;;
                *)     exec sudo journalctl -u "$UNIT" -u nginx -n "$N" -f ;;
            esac
        fi
        case "$TARGET" in
            guard|all)
                echo "--- guard.log (last $N) ---"
                tail -n "$N" guard.log 2>/dev/null || echo "   (no guard.log yet)"
                ;;
        esac
        case "$TARGET" in
            proxy|all)
                echo ""; echo "--- ${UNIT} journal (last $N) ---"
                sudo -n journalctl -u "$UNIT" --no-pager -n "$N" 2>/dev/null \
                  || echo "   UNKNOWN: run 'sudo -v' then retry."
                ;;
        esac
        case "$TARGET" in
            edge)
                echo "--- nginx journal (last $N) ---"
                sudo -n journalctl -u nginx --no-pager -n "$N" 2>/dev/null \
                  || echo "   UNKNOWN: run 'sudo -v' then retry."
                ;;
        esac
        ;;

    enable)
        # Boot policy only. Does NOT start anything now.
        sudo systemctl enable "$UNIT" || exit 1
        # nginx carries the edge, so it must also come up at boot.
        sudo systemctl enable nginx || exit 1
        printf '%s: %s\n' "$UNIT" "$(systemctl is-enabled "$UNIT" 2>&1)"
        printf 'nginx : %s\n' "$(systemctl is-enabled nginx 2>&1)"
        echo "Boot policy set. Use 'myclaude start' to bring it up now."
        echo "On WSL: units start when the distro starts; Windows boot does not start WSL."
        ;;

    disable)
        sudo systemctl disable "$UNIT" || exit 1
        printf '%s: %s\n' "$UNIT" "$(systemctl is-enabled "$UNIT" 2>&1)"
        # V7-4 symmetry: never disable nginx while another site depends on it.
        SITES=$(ng_sites)
        if [ "${SITES:-0}" -le 1 ]; then
            sudo systemctl disable nginx || exit 1
            printf 'nginx : %s\n' "$(systemctl is-enabled nginx 2>&1)"
        else
            echo "nginx left ENABLED: ${SITES} sites are enabled, not only ours."
        fi
        echo "Boot policy cleared. The running stack is untouched; use 'myclaude stop' for that."
        ;;

    stop)
        echo "Stopping MyClaude Proxy System..."
        sudo systemctl stop "$UNIT"
        # V7-4 + HR-7c: restart sets MC_KEEP_EDGE=1 so the edge socket SURVIVES
        # (live sessions see retryable 502 during the gap, not fatal refusal).
        SITES=$(ng_sites)
        if [ "${MC_KEEP_EDGE:-0}" = "1" ]; then
            echo "edge kept UP (restart in progress; nginx continues serving)"
        elif [ "${SITES:-0}" -le 1 ]; then
            sudo systemctl stop nginx
        else
            echo "nginx left RUNNING: ${SITES} sites are enabled, not only ours."
            echo "   Our edge will return 502 until 'myclaude start'."
        fi
        # Strays are a CORRECTNESS bug: guard semaphores are process-local, so N
        # processes on this config permit 16*N in-flight and NVIDIA's 16-worker
        # wall returns. DD4: pgrep -f takes an ERE, so escape the path and
        # exclude our own PID -- this branch KILLS what it matches.
        # HR-4: tail -1 for D-67 parity (a stdout banner must not become the pattern).
        PAT="--config $(python3 -c 'import sys;print("".join("\\"+c if c in "[]\\.^$*+?(){}|" else c for c in sys.argv[1]))' "$MYCLAUDE_DIR/config.yaml" | tail -1)"
        STRAYS=$(pgrep -f -- "$PAT" 2>/dev/null | grep -vw "$$" || true)
        if [ -n "$STRAYS" ]; then
            echo "Stray litellm process(es) holding our config.yaml: $(echo $STRAYS | tr '\n' ' ')"
            echo "   (they double the guard cap; terminating)"
            sudo kill $STRAYS 2>/dev/null || true
            sleep 3
            STRAYS=$(pgrep -f -- "$PAT" 2>/dev/null | grep -vw "$$" || true)
            if [ -n "$STRAYS" ]; then
                echo "   still alive, sending SIGKILL: $(echo $STRAYS | tr '\n' ' ')"
                sudo kill -9 $STRAYS 2>/dev/null || true
                sleep 1
            fi
            if pgrep -f -- "$PAT" 2>/dev/null | grep -vw "$$" >/dev/null; then
                echo "could not terminate strays - investigate: pgrep -af '$PAT'"
            else
                echo "   strays cleared"
            fi
        fi
        sudo systemctl reset-failed "$UNIT" 2>/dev/null || true
        if [ "${MC_KEEP_EDGE:-0}" = "1" ]; then
            # .nginx_port is STILL TRUE (edge is serving) -- do not erase it.
            rm -f .litellm_port .litellm_pid .nginx_pid .config_sha
        else
            rm -f .litellm_port .nginx_port .litellm_pid .nginx_pid .config_sha
        fi
        echo "Stopped and cleaned up."
        ;;

    hot-reload)
        # HR-1/HR-2: map the DOCUMENTED subcommands to the safe-reload CLI.
        # v7 exec'd hot_reload.py with bare words that argparse rejected (exit 2),
        # and the old CLI 'reload' sent SIGHUP, which KILLED LiteLLM (measured).
        shift || true
        HR_PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
        HR_SUB="${1:-status}"
        case "$HR_SUB" in
            start|stop|restart)
                if [ ! -f /etc/systemd/system/myclaude-hot-reload.service ]; then
                    echo "watcher unit not installed. Render utils/hot_reload.service first:" >&2
                    echo "  see the hot-reload install step in the runbook (sed __REPO_DIR__/__SERVICE_USER__)." >&2
                    exit 1
                fi
                exec sudo systemctl "$HR_SUB" myclaude-hot-reload.service
                ;;
            reload|validate|status|daemon)
                shift || true
                exec "$HR_PY" "${MYCLAUDE_DIR}/utils/hot_reload.py" "--$HR_SUB" "$@"
                ;;
            --*)
                exec "$HR_PY" "${MYCLAUDE_DIR}/utils/hot_reload.py" "$@"
                ;;
            *)
                printf 'myclaude hot-reload: unknown subcommand: %s\n' "$HR_SUB" >&2
                echo "usage: myclaude hot-reload {reload|validate|status|daemon|start|stop}" >&2
                exit 2
                ;;
        esac
        ;;

    *)
        # V7-2: an unknown command is an ERROR, not a silent success.
        printf 'myclaude: unknown command: %s\n\n' "${1:-}" >&2
        usage >&2
        exit 2
        ;;
esac
