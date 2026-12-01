# MyClaude

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

Claude Code on your own NVIDIA NIM keys. MyClaude is a LiteLLM proxy behind
nginx that translates Claude Code's Anthropic-format requests into
OpenAI-compatible calls and routes them to NVIDIA NIM. Six NVIDIA API keys,
74 deployments, 16 aliases, and a concurrency guard that keeps you under
NVIDIA's per-key worker limit.

The design rule is configuration over code. Eight modules were deleted and
their duties moved into declarative config: `router_settings.fallbacks`
replaces the fallback manager and circuit breaker; `allowed_fails` /
`cooldown_time` replaces health monitoring; per-deployment
`max_parallel_requests: 7` x 2 deployments per key replaces the rate limiter;
the `concurrency_guard` queue replaces RAM throttling and fan-out;
`simple-shuffle` across 12 deployments per alias (2 per key x 6 keys)
replaces key rotation. Inventory reconciles exactly: 13 nano-omni + 51 ultra
+ 6 lightning + 4 supervl = **74 deployments** across 6 scene YAMLs and
6 NVIDIA API keys (`NVIDIA_API_KEY_1`...`_6`).

## What you get

### Reliability
- No circuit-breaker module. LiteLLM `allowed_fails: 2` / `cooldown_time: 30`
  per deployment handles failure, and `router_settings.fallbacks` walks a
  vision-first chain.
- Retries: LiteLLM `num_retries` / `retry_after` plus nginx burst. No smart
  classification module.
- Key spread: `simple-shuffle` across 12 deployments per alias (2 per key x
  6 keys). There is no rotation module; the router spreads load and the
  guard queues at 14 in-flight per alias.
- Rate limiting: 30 r/m per API key, enforced by one nginx `limit_req` zone
  keyed on a map of `$http_x_api_key` with `$http_authorization` fallback.
  Claude Code sends `x-api-key`, not `Authorization`. A zone keyed on
  `$http_authorization` alone is silently skipped by nginx (empty key), so
  the map is load-bearing.

### Infrastructure
- One-command install on Debian/Ubuntu, Fedora/RHEL, Arch/Manjaro, openSUSE
  and Alpine.
- Dynamic ports only. Ephemeral allocation (`bind(("",0))`) on every start,
  published to `.litellm_port` / `.nginx_port` only after both tiers answer
  health. Port pinning is deliberately not supported. The `claude()` shell
  wrapper re-reads `.nginx_port` on every invocation, so a fresh session
  always targets the live edge.
- systemd hardening: NoNewPrivileges, ProtectSystem=full, ProtectHome=read-only.
- Memory ceiling computed at install and on every start: `MemoryMax` = 60% of
  `MemTotal`, `MemoryHigh` = 80% of that cap, `MemorySwapMax=0`. Written by the
  single drop-in writer so `install.sh` and `myclaude` cannot drift.
- Model-name compatibility: `router_settings.model_group_alias` maps the names
  current Claude Code sends (`claude-opus-5-5`, `-sonnet-5-5`, `-haiku-5-5`)
  onto the served pools, so a fresh install answers the first message.
- Logging: plain-text guard.log plus journald. Health endpoints: nginx
  `/health`, LiteLLM `/health/liveliness`.
- Backup and restore utilities.

### Observability
- `myclaude status` reports services, autostart state, live ports and the guard tail.
- `myclaude logs [-f] [-n N] [guard|proxy|edge]` reads every log source.
- `utils/edge_state.sh` cross-checks the edge against four sources: nginx
  config on disk, kernel sockets, live probes, and the state files.
- `myclaude status`, `myclaude restart`, `myclaude stop`.

---

## Sponsor

If this project is useful to you: https://github.com/sponsors/sid200ok

---

## Installation

This repository is private by policy (see Distribution below). You need
access to sid200ok/myclaude, or your own copy of the tree.

### One command

```bash
git clone https://github.com/sid200ok/myclaude.git ~/myclaude
cd ~/myclaude
sudo ./install.sh

# or over SSH:
# git clone git@github.com:sid200ok/myclaude.git ~/myclaude

# or with the GitHub CLI:
# gh repo clone sid200ok/myclaude ~/myclaude
```

The installer:
1. Detects your distribution and installs missing dependencies.
2. Allocates free ports.
3. Creates the Python venv and installs pinned dependencies.
4. Generates .env with a random master key and placeholder NVIDIA keys.
5. Installs the systemd unit plus an atomic drop-in, verified by four witnesses.
6. Renders the nginx site with the per-key rate limit.
7. Installs logrotate config and the `myclaude` launcher.
8. Wires the `claude()` wrapper into your shell rc.
9. Materialises vendored extras (Hallmark, REA, GitHub MCP binary) from the lock files.
10. Starts everything, verifies health, then publishes the port state files.

After it finishes:
1. Edit `~/myclaude/.env` and put your real NVIDIA keys in the six slots.
   Get them at https://build.nvidia.com/
2. Run `myclaude` to start the proxy.
3. Open a NEW shell. The wrapper is sourced from your `~/.bashrc`; an
   already-open terminal has not read it yet.
4. Run `claude`. On stderr you should see:
   `[MyClaude] Claude Code -> local proxy on port N`
   No banner means the wrapper is not loaded in that shell.

### Options

```bash
# Skip dependency installation (if already installed)
sudo ./install.sh --no-deps

# Custom installation directory and service user
# A DIFFERENT directory: clone there FIRST. install.sh operates IN PLACE
# on a checkout; --dir selects it, it does not copy the source tree.
git clone git@github.com:sid200ok/myclaude.git /opt/myclaude
sudo /opt/myclaude/install.sh --dir /opt/myclaude --user myclaude

# With HTTPS/TLS (Let's Encrypt)
sudo ./install.sh --https --domain api.example.com

# Combine options
sudo /opt/myclaude/install.sh --dir /opt/myclaude --user myclaude --https --domain api.example.com
```

### Supported distributions
| Family | Distributions |
|---------------------|-------------------------|
| Debian/Ubuntu | Ubuntu, Debian, Linux Mint, Pop!_OS, Kali Linux, etc. |
| RHEL/Fedora | Fedora, CentOS Stream, RHEL, Rocky Linux, AlmaLinux |
| Arch/Manjaro | Arch Linux, Manjaro, EndeavourOS, Garuda |
| SUSE/openSUSE | openSUSE Leap/Tumbleweed, SLES |
| Alpine | Alpine Linux |

### Environment variables

| Variable | Default | Description |
|----------|---------|-------------|
| `MYCLAUDE_INSTALL_DIR` | `$HOME/myclaude` | Installation directory |
| `MYCLAUDE_SERVICE_USER` | Current user | Service user for systemd |
| `MYCLAUDE_ENABLE_HTTPS` | `false` | Enable HTTPS/TLS |
| `MYCLAUDE_TLS_DOMAIN` | none | TLS domain name (required with --https) |
| `MYCLAUDE_AUTO_INSTALL_DEPS` | `true` | Auto-install system dependencies |

---

## Architecture

### Core components

| Component | Purpose | Key facts |
|-----------|---------|-----------|
| **concurrency_guard** | Per-alias queueing semaphore | `MAX_INFLIGHT=14`; 4-layer release (iterator/emitter/post-failure/sweeper); `MAX_HOLD=2400s` |
| **LiteLLM router_settings** | Declarative fallbacks | `fallbacks:` per alias; `allowed_fails=2` / `cooldown_time=30s`; `simple-shuffle` routing |
| **nginx rate limit** | Per-key 30 r/m enforcement | `map $http_x_api_key $myclaude_client_key` (Authorization fallback) -> `limit_req_zone $myclaude_client_key zone=api_key_limit:10m rate=30r/m` + burst=10 nodelay |
| **Scene YAMLs (6)** | Model inventory | **74 deployments across 16 aliases**; `max_parallel_requests: 7` x 2 deployments per key = 14 per key |
| **systemd drop-in** | Guard caps + PYTHONPATH | `MYCLAUDE_MAX_INFLIGHT=14`, `MYCLAUDE_ACQUIRE_TIMEOUT=258`, `MYCLAUDE_MAX_HOLD=2400`. 258 is measured, not chosen: a legal 30-request burst at cap 14 needs ~229 s of queueing; at 120 the guard emitted its own 503. See DECISIONS.md D-02 |

### Data flow

| Step | What happens |
|------|--------------|
| 1 | `myclaude.sh` allocates dynamic ports (`bind(("",0))`), rebuilds `config.yaml` from scene YAMLs |
| 2 | nginx enforces per-key 30 r/m (`api_key_limit` keyed on the `x-api-key`/`Authorization` map) |
| 3 | LiteLLM (systemd, hardened, single worker) serves `config.yaml` with 74 deployments |
| 4 | `concurrency_guard` queues at 14 per alias; sweeper force-releases at 2400 s |
| 5 | LiteLLM router `simple-shuffle`s across 12 deployments per alias with declarative fallbacks |
| 6 | NVIDIA NIM serves Nemotron-3 Ultra / 3.5-Super / nano-omni / lightning |
| 7 | Response returns via nginx to Claude Code |

### Rate limiting
- Per-API-key limit: 30 requests/minute (NVIDIA's free tier is ~40 r/m; stay under 30).
- Implementation: one zone, `api_key_limit`, keyed on `$myclaude_client_key`,
  a map that prefers `$http_x_api_key` and falls back to `$http_authorization`.
  Both empty means no per-key limit, but the guard still caps at 14 per alias.
  The retired `myclaude_global` / `myclaude_apikey` zones were removed as
  unreferenced orphans.

### Fallback chains
Each Claude-Code alias falls back vision-first: `claude-3-5-sonnet-20241022-vision`
(12/12 vision-flagged nano-omni) is the first destination, then the sibling text
aliases. That makes an image request deterministic on the first hop instead of a
coin flip across a pool that is half text-only. Deployments per alias are spread
across all 6 keys:
- Scenes 1-4 (Opus/Opus-1M/Sonnet/Sonnet-1M): 12 entries each = 2 deployments per key x 6 keys (Ultra ONLY since D-117 -- every picker name resolves here)
- Scene 5 (Vision): 12 entries = 2 deployments per key x 6 keys (nano-omni only, unified alias)
- Scene 6 (Orchestration): 2 routers + 10 workers across 6 keys (Ultra, 3.5-Super, nano-omni, lightning)
- Total: 13 nano-omni + 51 ultra + 6 lightning + 4 supervl = **74 deployments**

---

## Usage

### Basics
```bash
# Launch the proxy (starts services if needed)
myclaude

# myclaude manages the PROXY only. It does not forward args to Claude Code.
myclaude help          # full command contract
myclaude status
myclaude logs -f
myclaude restart
myclaude stop
myclaude enable        # autostart at boot
myclaude disable

# Then launch the CLI separately; the shell wrapper injects the live edge:
claude
```

### Service management
```bash
myclaude status        # services, autostart, live ports, guard tail
myclaude logs          # last 40 guard + proxy journal lines
myclaude logs -f       # follow
myclaude logs -n 100   # last 100
myclaude logs guard    # guard.log only
myclaude logs proxy    # LiteLLM journal only
myclaude logs edge     # nginx journal only

myclaude restart       # allocates ports, renders nginx, verifies the drop-in,
                       # restamps .config_sha, republishes the state files
myclaude stop

myclaude enable        # start automatically at boot
myclaude disable       # do not start at boot
myclaude help          # the full command contract
```

### Configuration
```bash
# After editing scene files, rebuild AND reload on the supported path.
# myclaude restart runs build_config.sh, restamps .config_sha and reapplies
# nginx; running build_config.sh alone leaves the proxy serving old bytes.
myclaude restart

# Inspect .env WITHOUT printing any secret value
bash utils/env_status.sh

# Credentials are not rotated here. Owner directive (DECISIONS.md D-13)
# forbids rotation and revocation; the remedy for history exposure is
# distribution control (D-14: private or local only). utils/rotate_keys.sh
# stays in the tree, unused by decision.

# ALWAYS restart on the supported path. A raw `systemctl restart myclaude`
# skips port allocation, the nginx render, the four-witness drop-in check
# and .config_sha. It is how the unit and nginx get out of sync.
myclaude restart

# Enable HTTPS/TLS (re-runs the installer and re-allocates ports)
sudo ./install.sh --https --domain api.example.com
```

### Third-party source: `myclaude vendor`

```bash
myclaude vendor list               # every registered item: kind, enabled, pin
myclaude vendor fetch <name>       # shallow, single-branch, pinned checkout
myclaude vendor fetch --all        # all registered items (large download)
myclaude vendor doctor             # activation cost + hazards, read-only
myclaude paperclip status          # alias for: vendor status paperclip
```

**Fetch is not enable.** Every checkout lives inside this repo, gitignored and
pinned by commit; none is committed into MyClaude's history. Nothing here
activates a skill, plugin or MCP server, runs fetched code, or installs a
package. Activation is a separate explicit decision: MCP tool schemas enter
**every** session's context, and skill hooks execute shell commands.

Implemented but NOT exercised on the reference host: the `virtualenv`
fallback in `install.sh`. Debian uses `python3 -m venv`, so that branch is
unreachable here; it exists for the four non-Debian families.

### Backup and recovery
```bash
./utils/backup.sh                              # configuration only
./utils/backup.sh --include-logs               # with logs
./utils/backup.sh --backup-dir /mnt/backups/myclaude
./utils/backup.sh list
sudo ./utils/backup.sh restore /path/to/backup.tar.gz
```

---

## Troubleshooting

### Services won't start
```bash
myclaude status
myclaude logs -n 50 proxy
myclaude logs -n 50 edge
```

### Health checks failing
```bash
# nginx edge
curl http://localhost:$(cat ~/myclaude/.nginx_port)/health

# LiteLLM liveness (no auth needed; /health is NOT the liveness route)
curl -s -o /dev/null -w '%{http_code}\n' \
  http://127.0.0.1:$(cat ~/myclaude/.litellm_port)/health/liveliness

# Inspect .env WITHOUT printing any secret value
bash ~/myclaude/utils/env_status.sh

# Full report
myclaude status
```

### NVIDIA API key issues
- Verify keys at https://build.nvidia.com/
- All six must be set in `.env` (NVIDIA_API_KEY_1 through NVIDIA_API_KEY_6).
- Ensure keys have access to the Nemotron models in the scenes.
- Auth errors: `tail -f ~/myclaude/guard.log`

### Port conflicts
```bash
ss -tulnp | grep :<PORT>
# Ports are allocated fresh on EVERY start. No reinstall is needed:
myclaude restart
```

### Performance issues
```bash
# Queueing, reclaims and failure latencies, per generation
./venv/bin/python tests/guard_forensics.py --quiet --tail-lines 20000

# Streaming + thinking + non-empty answer on every configured path
./venv/bin/python tests/assert_zero_tolerance.py --selfcheck

# Vision routing determinism (unguessable number rendered per call)
./venv/bin/python tests/probe_vision_routing.py --trials 8
```
A `SWEeper reclaiming` line means either a leaked slot or a false reclaim of a
still-live call. `acquire_timeout` must exceed the queueing delay of a legal
burst: at cap 14 a 30-request burst needs ~3 rounds, so 120 s is undersized.

---

## Claude Code integration

| Piece | What it does |
|-------|--------------|
| `utils/claude_wrapper.sh` | Sourced from your shell rc by `install.sh`. Sets `ANTHROPIC_BASE_URL` to the current edge on every `claude` call, and `OPENAI_BASE_URL` with the required `/v1`. Unsets them when the edge is unhealthy, so a stale port is never used |
| GitHub MCP | `github-mcp-server/` vendored (MIT). Registered globally at user scope via `utils/github_mcp_run.sh`, narrowed to **9 tools / ~7.2k tokens** with `--tools` + `--read-only`. Token lives in `~/.config/myclaude/github.env` (0600), never in the repo |
| REA | `ext/rea` (gitignored, pinned by `extras.lock.json`). Used as a CLI via the `reverse_engineer` skill, not as an MCP server; its catalog measures 229 tools / 3.4 MB / >=876k tokens |
| Hallmark | Design skill, pinned by `extras.lock.json`, installed to `~/.claude/skills/hallmark` |
| `skills/project_orchestrator` | Multi-role project delegation with per-task acceptance tests |
| Paperclip | `paperclip/` -- gitignored nested checkout of `paperclipai/paperclip` (MIT), pinned by `vendor.lock.json` and managed by `utils/vendor.sh`. **Source only:** MyClaude does not start it. Upstream needs Node >= 24.11 and defaults to a fixed port 3100 with embedded PostgreSQL and state in `~/.paperclip`, which conflicts with the dynamic-port policy (D-01). Telemetry is on upstream by default; opt out with `DO_NOT_TRACK=1` |

```bash
# Non-destructive installer rehearsal (no root, temp dirs only)
bash install.sh --selftest

# Removal rehearsal: prints the plan and the resolved user, touches nothing
./uninstall.sh --dry-run
```

---

## Documentation

- `DECISIONS.md`: the decision ledger. Every entry names its measurement, the
  reason, and what breaks if it is reverted. Read it before calling anything
  an anomaly.
- `BACKLOG.md`: the work register, in three states that are never merged:
  DONE (a measurement proved it), OPEN (a measurement proved a defect),
  NOT OBSERVED (never measured; not "probably fine").

### Distribution

This repository is private, deliberately. Git history contains real
credential material from an earlier era of the project. Rotation is not
being performed (D-13), so the remedy is distribution control: the repo
stays private or local (D-14). A fresh clone is unaffected: `install.sh`
generates a new master key and placeholder NVIDIA slots, so the committed
tree carries no live credential.

### What is proven, and what is not

Proven by measurement:

```bash
bash install.sh --selftest            # installer acceptance, no root, temp dirs only
./uninstall.sh --dry-run              # removal plan, touches nothing
./myclaude_doctor.sh                  # contract is FAIL=0, not a fixed pass count
utils/dropin_apply.sh --verify-only   # disk, unit, /proc, journal: four witnesses
utils/edge_state.sh                   # disk == bound == answering == state file
./venv/bin/python tests/probe_vision_routing.py --trials 8
```

PROVEN: a fresh clone of the pushed tree carries everything the installer's
acceptance gate needs. A clone of HEAD produced 798 tracked files with 41
executable bits intact, and `install.sh --selftest` ran to `[SELFTEST] PASS`
from inside that clone. `.env` and `venv/` are absent by design -- the
installer creates them.

STILL NOT OBSERVED: a real install on a pristine systemd host. The selftest
exercises the installer's logic without root and without touching systemd,
nginx or `/etc`; it is not a substitute for watching the service stages run.

Measured on the reference host: kernel port allocation at both writers with
different ports each run, a loopback-only backend, an nginx allowlist returning
404 for `/openapi.json`, `/ui/` and `/redoc` while `/health` answers 200,
`claude-opus-5-5` answering 200 through the edge, and a computed memory ceiling
in the systemd drop-in, checked by the disk witness. Re-apply it with
`utils/dropin_apply.sh --apply` after upgrading; an older drop-in without the
ceiling is reported as DISAGREE until then, by design.

Never run `install.sh` on a machine with a working MyClaude install. Use
`--selftest`, or a throwaway container.

---

## File structure

```
myclaude/
├── .env                  # 6 NVIDIA keys + master key (0600). No ports; dynamic only
├── .env.example          # template
├── DECISIONS.md          # decision ledger: measurement, reason, revert cost
├── BACKLOG.md            # work register: DONE / OPEN / NOT OBSERVED
├── bootstrap.sh          # non-interactive wrapper + gate suite around install.sh
├── build_config.sh       # combines scene YAMLs into config.yaml
├── install.sh            # one-command installer (multi-distro)
├── uninstall.sh          # removal utility (--dry-run rehearses)
├── myclaude.sh           # dynamic port manager + systemd launcher
├── myclaude_doctor.sh    # health check, 8 sections incl. vision routing
├── concurrency_guard.py  # per-alias queueing semaphore (CustomLogger instance)
├── config_base.yaml      # cross-cutting policy; build_config.sh appends scenes
├── config.yaml           # GENERATED. Do not edit, do not commit
├── litellm.service.template  # systemd unit template
├── logrotate-myclaude    # guard.log rotation stanza
├── payload.json          # sample API request payload
├── requirements.txt      # pinned runtime deps
├── requirements-dev.txt  # dev deps
├── requirements.lock.txt # full lock
├── models/
│   ├── gen_scenes.py
│   ├── scene_1_default.yaml
│   ├── scene_2_opus_1m.yaml
│   ├── scene_3_sonnet.yaml
│   ├── scene_4_sonnet_1m.yaml
│   ├── scene_5_vision.yaml
│   └── scene_6_orchestration.yaml
├── skills/               # tracked Claude Code skills, installed to ~/.claude/skills
│   ├── reverse_engineer/SKILL.md
│   └── project_orchestrator/SKILL.md
├── github-mcp-server/    # vendored (MIT). Source committed; bin/ is not
├── github-mcp.lock.json  # release tag + binary sha256 pin
├── extras.lock.json      # Hallmark + REA pins (gitignored nested repos)
├── vendor.lock.json      # registry: every third-party pin (derived, never typed)
├── paperclip/            # GITIGNORED checkout. Never committed; fetch materialises it
├── tests/
│   ├── env.sh                    # dual-mode .env loader/validator
│   ├── probe_vision_routing.py   # unguessable-number vision gate
│   ├── assert_zero_tolerance.py  # streaming + thinking on every path
│   └── guard_forensics.py        # guard.log generation analysis
└── utils/
    ├── dropin_apply.sh    # atomic systemd drop-in, four witnesses
    ├── vendor.sh          # ONE writer for ALL third-party checkouts; refuses if not ignored
    ├── nginx_lint.sh      # renders both nginx writers and lints with nginx -t
    ├── edge_state.sh      # edge/backend truth from disk, kernel, probes, state
    ├── fetch_extras.sh    # materialise vendored extras, sha256-verified
    ├── github_mcp_run.sh  # MCP launcher; token stays in a 0600 file
    ├── claude_wrapper.sh  # sourced from your rc; selects the live edge
    ├── env_status.sh      # .env diagnosis without printing secrets
    ├── rotate_keys.sh     # fingerprint-gated rotation; unused by D-13
    ├── git_hygiene.sh     # push gate (REAL vs PLACEHOLDER classifier)
    ├── live_forensics.sh  # live guard/journal forensics
    ├── mem_gate.sh        # refuse heavy gates under memory pressure
    ├── backup.sh          # config backup/restore
    ├── status.sh          # service status + health
    └── export_bundle.sh   # masked source bundle for review
```

---

## Security

| Layer | Implementation |
|-------|----------------|
| systemd | `NoNewPrivileges=true`, `PrivateTmp=true`, `ProtectSystem=full`, `ProtectHome=read-only`, `ReadWritePaths=__REPO_DIR__` (this is why guard.log at repo root is writable), `ProtectKernelTunables=yes`, `ProtectKernelModules=yes` |
| nginx | Security headers (X-Content-Type-Options, X-Frame-Options, Referrer-Policy), edge is an **allowlist**: only `/v1*` and `/health/*` are proxied; everything else returns 404 (admin UI, `/openapi.json`, `/redoc`, `/swagger` included), SSE unbuffered (`proxy_buffering off`) |
| Rate limiting | Per-API-key 30 r/m via one nginx `limit_req` zone keyed on the `x-api-key`/`Authorization` map (see Rate limiting above) |
| File permissions | `.env` = 600, install directory = 750, owned by the service user |
| TLS | TLS 1.2/1.3 only, modern cipher suites, HSTS, OCSP stapling (when enabled via `install.sh --https --domain`; note this re-runs the installer and re-allocates ports) |
| Process isolation | systemd service isolation, nginx worker process separation |
| Secrets | API keys never logged, master key auto-generated on install, .env protected |

---

## Performance

| Metric | Value |
|--------|-------|
| Startup | 7-17 s to LiteLLM readiness (measured across restarts); dependency install excluded |
| Guard queue cap | 14 in-flight per alias (MAX_INFLIGHT) |
| Max hold / sweeper | 2400 s (sweeper force-releases; a reclaim is leak evidence) |
| Per-key concurrency | 14 in-flight (max_parallel_requests: 7 x 2 deployments per key) |
| Global concurrency | 84 in-flight (general_settings.global_max_parallel_requests) |
| NVIDIA hard wall | 16 workers per key (ResourceExhausted if exceeded) |
| Health endpoints | nginx `/health` (200), LiteLLM `/health/liveliness` (200) |
| Metrics | `/metrics` returns 401 (auth-gated; measured through the edge) |

---

## Contributing

Issues and pull requests are welcome. Keep changes scoped: one fix per
commit, and state the measurement that motivated it. DECISIONS.md is the
format used for anything non-obvious.

## License

MIT. See [LICENSE](LICENSE).

## Acknowledgments

- [NVIDIA](https://www.nvidia.com/) for the Nemotron 3 model series via NVIDIA NIM
- [LiteLLM](https://litellm.ai/) for the proxy abstraction
- The open-source community

## Support

1. Check the Troubleshooting section above.
2. Existing issues: https://github.com/sid200ok/myclaude/issues
3. New issue with reproduction steps if nothing matches.
