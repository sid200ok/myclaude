# MyClaude: Production-Ready AI Proxy System

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![GitHub stars](https://img.shields.io/github/stars/sid200ok/myclaude?style=social)](https://github.com/sid200ok/myclaude/stargazers)
[![GitHub forks](https://img.shields.io/github/forks/sid200ok/myclaude?style=social)](https://github.com/sid200ok/myclaude/network/members)

## 🚀 Overview

MyClaude is a production-ready Claude Code → NVIDIA NIM proxy built on declarative LiteLLM behind nginx. Eight modules were deleted by moving their duties into declarative configuration: `router_settings.fallbacks` replaces the fallback manager and circuit breaker; `allowed_fails`/`cooldown_time` replaces health monitoring; per-deployment `max_parallel_requests: 7` × 2 deployments/key replaces the rate limiter; the `concurrency_guard` queue replaces RAM throttling and fan-out; `simple-shuffle` across 12 deployments per alias (2 per key × 6 keys) replaces key rotation. Inventory reconciles exactly: 13 nano-omni + 27 ultra + 6 lightning + 28 supervl = **74** deployments across 6 scene YAMLs and 6 NVIDIA API keys (`NVIDIA_API_KEY_1`…`_6`).

## 🏆 Key Features & Improvements

### 🔐 **Enterprise Security & Reliability**
- **Declarative Failure Handling**: no circuit-breaker module. LiteLLM `allowed_fails: 2` / `cooldown_time: 30` per deployment replaces it, and `router_settings.fallbacks` walks a vision-first chain
- **Health Monitoring**: LiteLLM `allowed_fails`/`cooldown_time` tracks failures; no percentile tracking
- **Retry Logic**: LiteLLM `num_retries`/`retry_after` + nginx burst; no smart classification module
- **Key Spread**: `simple-shuffle` across 12 deployments per alias (2 per key × 6 keys). There is no rotation module — the router spreads load and the guard queues at 14 in-flight per alias
- **Rate Limiting**: per-API-key 30 r/m via an nginx `limit_req` zone keyed on a `map` of `$http_x_api_key` with `$http_authorization` fallback. **Claude Code sends `x-api-key`, not `Authorization`** — a zone keyed on `$http_authorization` alone is silently skipped by nginx (empty key)

### 🛠️ **Production-Ready Infrastructure**
- **Multi-Distro Installation**: One-command install on Debian/Ubuntu, Fedora/RHEL, Arch/Manjaro, openSUSE, Alpine
- **Dynamic Ports Only**: ephemeral allocation (`bind(("",0))`) on every start, published to `.litellm_port`/`.nginx_port` **only after both tiers answer health**. Port pinning is deliberately **not supported**. The `claude()` shell wrapper re-reads `.nginx_port` on every invocation, so a fresh session always targets the live edge
- **Security Hardening**: systemd services with NoNewPrivileges, ProtectSystem=full, ProtectHome=read-only
- **Comprehensive Logging**: Plain-text guard.log (`[guard] HH:MM:SS LEVEL...`) + journald; health endpoints on nginx `/health` and LiteLLM `/health/liveliness`
- **Backup & Recovery**: Built-in utilities for configuration backup/restore

### 📊 **Observability & Management**
- **Rich Status Reporting**: Detailed health metrics for all subsystems

- **Health Checks**: nginx `/health` (200) + LiteLLM `/health/liveliness` (200) only
- **Rich CLI Interface**: `myclaude status`, `myclaude restart`, `myclaude stop`

---

## 💝 Sponsor Support

If you find this project useful, please consider sponsoring its development:

[![Sponsor](https://img.shields.io/static/v1?label=Sponsor&message=%E2%9D%A4&logo=GitHub&color=EA4AAA&style=for-the-badge)](https://github.com/sponsors/sid200ok)
[![GitHub Sponsors](https://img.shields.io/badge/GitHub-Sponsor-EA4AAA?style=for-the-badge&logo=github&logoColor=white)](https://github.com/sponsors/sid200ok)

*Even a small contribution (e.g., $2) or a ⭐ star on this repository is highly appreciated. Thank you for believing in practical, open-source engineering!*

---

## 📋 Installation

### 🚀 One-Command Installation (Recommended)

```bash
# Clone (HTTPS) and install with automatic dependency detection
git clone https://github.com/sid200ok/myclaude.git ~/myclaude
cd ~/myclaude
sudo ./install.sh

# Or over SSH:
# git clone git@github.com:sid200ok/myclaude.git ~/myclaude

# Or with the GitHub CLI:
# gh repo clone sid200ok/myclaude ~/myclaude
```

That's it! The installation script **automatically**:
1. ✅ Detects your Linux distribution and installs required dependencies
2. ✅ Discovers free ports to avoid conflicts
3. ✅ Creates Python virtual environment and installs dependencies
4. ✅ Generates secure configuration with random master key
5. ✅ Sets up systemd service with security hardening
6. ✅ Configures nginx reverse proxy with per-API-key rate limiting
7. ✅ Installs logrotate configuration
8. ✅ Starts all services and verifies health

**After installation completes:**
1. Edit `~/myclaude/.env` and replace placeholder NVIDIA API keys with your actual keys from [build.nvidia.com](https://build.nvidia.com/)
2. Run: `myclaude` (starts the proxy with dynamic ports and health checks)
3. **Open a NEW shell.** `install.sh` sources `utils/claude_wrapper.sh` from your
   `~/.bashrc`; an already-open terminal has not read it yet.
4. Test with: `claude` — you should see `🔗 [MyClaude] Claude Code -> local proxy on port N`
   on stderr. If you see no banner, the wrapper is not loaded in that shell.

### ⚙️ Installation Options

```bash
# Skip dependency installation (if already installed)
sudo ./install.sh --no-deps

# Custom installation directory and service user
sudo ./install.sh --dir /opt/myclaude --user myclaude

# With HTTPS/TLS (Let's Encrypt)
sudo ./install.sh --https --domain api.example.com

# Combine options
sudo ./install.sh --dir /opt/myclaude --user myclaude --https --domain api.example.com
```

### Supported Linux Distributions
| Distribution Family | Supported Distributions |
|---------------------|-------------------------|
| **Debian/Ubuntu** | Ubuntu, Debian, Linux Mint, Pop!_OS, Kali Linux, etc. |
| **RHEL/Fedora** | Fedora, CentOS Stream, RHEL, Rocky Linux, AlmaLinux |
| **Arch/Manjaro** | Arch Linux, Manjaro, EndeavourOS, Garuda |
| **SUSE/openSUSE** | openSUSE Leap/Tumbleweed, SLES |
| **Alpine** | Alpine Linux |

### Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `MYCLAUDE_INSTALL_DIR` | `$HOME/myclaude` | Installation directory |
| `MYCLAUDE_SERVICE_USER` | Current user | Service user for systemd |
| `MYCLAUDE_ENABLE_HTTPS` | `false` | Enable HTTPS/TLS |
| `MYCLAUDE_TLS_DOMAIN` | — | TLS domain name (required with --https) |
| `MYCLAUDE_AUTO_INSTALL_DEPS` | `true` | Auto-install system dependencies |

---

## 🏗️ System Architecture

### Core Components

| Component | Purpose | Key Features |
|-----------|---------|--------------|
| **concurrency_guard** | Per-alias queueing semaphore | `MAX_INFLIGHT=14`; 4-layer release (iterator/emitter/post-failure/sweeper); `MAX_HOLD=2400s` |
| **LiteLLM router_settings** | Declarative fallbacks | `fallbacks:` per alias; `allowed_fails=2`/`cooldown_time=30s` replaces circuit breaker; `simple-shuffle` routing |
| **nginx rate limit** | Per-key 30 r/m enforcement | `map $http_x_api_key $myclaude_client_key` (Authorization fallback) → `limit_req_zone $myclaude_client_key zone=api_key_limit:10m rate=30r/m` + burst=10 nodelay |
| **Scene YAMLs (6)** | Model inventory | **74 deployments across 16 aliases**; `max_parallel_requests: 7` × 2 deployments/key = 14/key |
| **systemd drop-in** | Guard caps + PYTHONPATH | `MYCLAUDE_MAX_INFLIGHT=14`, `MYCLAUDE_ACQUIRE_TIMEOUT=258`, `MYCLAUDE_MAX_HOLD=2400` (258 is measured, not chosen: a legal 30-request burst at cap 14 needs ~229 s of queueing; at 120 the guard emitted its OWN 503. See DECISIONS.md D-02) |

### Data Flow

| Step | What happens |
|------|--------------|
| 1 | `myclaude.sh` allocates dynamic ports (`bind(("",0))`), rebuilds `config.yaml` from scene YAMLs |
| 2 | nginx reverse proxy enforces per-key 30 r/m (`api_key_limit` keyed on the `x-api-key`/`Authorization` map) |
| 3 | LiteLLM proxy (systemd, security-hardened, single worker) serves `config.yaml` with 74 deployments |
| 4 | `concurrency_guard` queues at 14/alias; sweeper force-releases at 2400s |
| 5 | LiteLLM router `simple-shuffle`s across 12 deployments per alias with declarative fallbacks |
| 6 | NVIDIA NIM serves Nemotron-3 Ultra / 3.5-Super / nano-omni / lightning |
| 7 | Response returns via nginx → Claude Code |

### Rate Limiting (NVIDIA Compliant)
- **Per-API-Key Limit**: 30 requests/minute (meets NVIDIA requirements)
- **Implementation**: one zone, `api_key_limit`, keyed on `$myclaude_client_key` — a `map` that prefers `$http_x_api_key` and falls back to `$http_authorization`. Both empty ⇒ no per-key limit, but the guard still caps at 14/alias. The retired `myclaude_global`/`myclaude_apikey` zones were removed as unreferenced orphans

### Fallback Chain Architecture
Each Claude-Code alias falls back **vision-first**: `claude-3-5-sonnet-20241022-vision`
(12/12 vision-flagged nano-omni) is the first destination, then the sibling text
aliases. That makes an image request deterministic on the first hop instead of a
coin flip across a pool that is half text-only. Deployments per alias are spread
across all 6 keys:
- **Scenes 1-4** (Opus/Opus-1M/Sonnet/Sonnet-1M): 12 entries each = 2 deployments/key × 6 keys (Ultra + 3.5-Super)
- **Scene 5** (Vision): 12 entries = 2 deployments/key × 6 keys (nano-omni only, unified alias)
- **Scene 6** (Orchestration): 2 routers + 10 workers across 6 keys (Ultra, 3.5-Super, nano-omni, lightning)
- **Total**: 13 nano-omni + 27 ultra + 6 lightning + 28 supervl = **74 deployments**

---

## 📖 Usage

### Basic Usage
```bash
# Launch MyClaude proxy (starts services if needed)
myclaude

# myclaude manages the PROXY only. It does not forward args to Claude Code.
myclaude status
myclaude restart
myclaude stop
# Then launch the CLI separately — the shell wrapper injects the live edge:
claude
```

### Service Management
```bash
# Check service status
sudo systemctl status myclaude
sudo systemctl status nginx

# View service logs (follow)
sudo journalctl -u myclaude -f
sudo journalctl -u nginx -f

# Check MyClaude status utility
./utils/status.sh          # Basic status
./utils/status.sh --live   # Live log view

# View application logs
tail -f ~/myclaude/guard.log

# Restart the proxy on the SUPPORTED path (allocates ports, renders nginx,
# verifies the drop-in, restamps .config_sha):
myclaude restart
# nginx alone may be reloaded directly:
sudo systemctl reload nginx

# Stop services
myclaude stop
# or
sudo systemctl stop myclaude nginx
```

### Configuration Management
```bash
# Rebuild config.yaml after editing scene files
./build_config.sh

# Inspect .env WITHOUT printing any secret value
bash utils/env_status.sh

# D-39: credentials are NOT rotated here. Owner directive D-13 forbids rotation
# and revocation outright; the remedy for history exposure is DISTRIBUTION
# (D-14: PRIVATE or LOCAL only). utils/rotate_keys.sh remains in the tree,
# unused by decision. Do not add a rotation step to this block.

# ALWAYS restart on the supported path. A raw `systemctl restart myclaude`
# skips port allocation, the nginx render, the four-witness drop-in check and
# .config_sha -- it is how the unit and nginx get out of sync.
./myclaude.sh restart

# Enable HTTPS/TLS
sudo ./install.sh --https --domain api.example.com
```

### Backup & Recovery
```bash
# Create backup (configuration only)
./utils/backup.sh

# Create backup with logs
./utils/backup.sh --include-logs

# Create backup to custom location
./utils/backup.sh --backup-dir /mnt/backups/myclaude

# List available backups
./utils/backup.sh list

# Restore from backup
sudo ./utils/backup.sh restore /path/to/backup.tar.gz
```

---

## 🔧 Troubleshooting

### Services Won't Start
```bash
# Check service status
sudo systemctl status myclaude
sudo systemctl status nginx

# Check logs for errors
sudo journalctl -u myclaude -n 50
sudo journalctl -u nginx -n 50

# Check port conflicts
ss -tuln   # live ports: cat ~/myclaude/.nginx_port and ~/myclaude/.litellm_port (not a fixed range)
```

### Health Checks Failing
```bash
# Test nginx health
curl http://localhost:$(cat ~/myclaude/.nginx_port)/health

# LiteLLM liveness (no auth needed; /health is NOT the liveness route)
curl -s -o /dev/null -w '%{http_code}\n' \
  http://127.0.0.1:$(cat ~/myclaude/.litellm_port)/health/liveliness

# Inspect .env WITHOUT printing any secret value
bash ~/myclaude/utils/env_status.sh

# Test full health check
./utils/status.sh
```

### NVIDIA API Key Issues
- Verify keys are valid at [build.nvidia.com](https://build.nvidia.com/)
- Check all keys are set in `.env` (NVIDIA_API_KEY_1 through NVIDIA_API_KEY_6)
- Ensure keys have access to required Nemotron models
- Check LiteLLM logs for auth errors: `tail -f ~/myclaude/guard.log`

### Port Conflicts
```bash
# Find what's using a port
ss -tulnp | grep :<PORT>

# Ports are allocated fresh on EVERY start. No reinstall is needed:
./myclaude.sh restart
```

### Performance Issues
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

## 🧩 Claude Code Integration

| Piece | What it does |
|-------|--------------|
| `utils/claude_wrapper.sh` | Sourced from your shell rc by `install.sh`. Sets `ANTHROPIC_BASE_URL` to the **current** edge on every `claude` call, and `OPENAI_BASE_URL` with the required `/v1`. Unsets them when the edge is unhealthy, so a stale port is never used |
| **GitHub MCP** | `github-mcp-server/` vendored (MIT). Registered globally at user scope via `utils/github_mcp_run.sh`, narrowed to **9 tools / ~7.2k tokens** with `--tools` + `--read-only`. Token lives in `~/.config/myclaude/github.env` (0600), never in the repo |
| **REA** | `ext/rea` (gitignored, pinned by `extras.lock.json`). Used as a **CLI via the `reverse_engineer` skill**, not as an MCP server — its catalog measures 229 tools / 3.4 MB / ≥876k tokens |
| **Hallmark** | Design skill, pinned by `extras.lock.json`, installed to `~/.claude/skills/hallmark` |
| `skills/project_orchestrator` | Multi-role project delegation with per-task acceptance tests |

```bash
# Non-destructive installer rehearsal (no root, temp dirs only)
bash install.sh --selftest

# Removal rehearsal — prints the plan and the resolved user, touches nothing
./uninstall.sh --dry-run
```

---

## 📁 File Structure

```
myclaude/
├── .env                  # 6 NVIDIA keys + master key (0600). NO ports — dynamic only
├── .env.example          # Template for .env file
├── build_config.sh       # Combines scene YAML files into config.yaml
├── install.sh            # One-command installer (multi-distro support)
├── myclaude.sh           # Dynamic port manager & systemd launcher
├── uninstall.sh          # Complete removal utility
├── models/               # Scene YAMLs + generator (NOT under utils/)
│   ├── gen_scenes.py
│   ├── scene_1_default.yaml
│   ├── scene_2_opus_1m.yaml
│   ├── scene_3_sonnet.yaml
│   ├── scene_4_sonnet_1m.yaml
│   ├── scene_5_vision.yaml
│   └── scene_6_orchestration.yaml
├── config_base.yaml      # Cross-cutting policy; build_config.sh appends scenes
├── config.yaml           # GENERATED — do not edit, do not commit
├── concurrency_guard.py  # Per-alias queueing semaphore (CustomLogger instance)
├── myclaude_doctor.sh    # Full-stack health check (8 sections incl. vision routing)
├── skills/               # Tracked Claude Code skills (installed to ~/.claude/skills)
│   ├── reverse_engineer/SKILL.md      # REA as a CLI, not an MCP catalog
│   └── project_orchestrator/SKILL.md
├── github-mcp-server/    # Vendored (MIT). Source committed; bin/ is not
├── github-mcp.lock.json  # release tag + binary sha256 pin
├── extras.lock.json      # Hallmark + REA pins (gitignored nested repos)
├── tests/
│   ├── env.sh                    # dual-mode .env loader/validator
│   ├── probe_vision_routing.py   # unguessable-number vision gate
│   ├── assert_zero_tolerance.py  # streaming + thinking, every path
│   └── guard_forensics.py        # guard.log generation analysis
└── utils/
    ├── dropin_apply.sh    # atomic systemd drop-in + FOUR witnesses
    ├── fetch_extras.sh    # materialise vendored extras, sha256-verified
    ├── github_mcp_run.sh  # MCP launcher; token stays in a 0600 file
    ├── env_status.sh      # .env diagnosis WITHOUT printing secrets
    ├── rotate_keys.sh     # fingerprint-gated rotation; UNUSED by directive D-13
    ├── git_hygiene.sh     # push gate (REAL vs PLACEHOLDER classifier)
    ├── mem_gate.sh        # refuse heavy gates under memory pressure
    ├── backup.sh  status.sh  export_bundle.sh
```

---

## 🔐 Security Features

| Layer | Implementation |
|-------|----------------|
| **systemd** | `NoNewPrivileges=true`, `PrivateTmp=true`, `ProtectSystem=full`, `ProtectHome=read-only`, `ReadWritePaths=__REPO_DIR__` (this is WHY guard.log at repo root is writable), `ProtectKernelTunables=yes`, `ProtectKernelModules=yes` |
| **nginx** | Security headers (X-Content-Type-Options, X-Frame-Options, Referrer-Policy), admin surface denied (`/admin`, `/config`, `/keys`, `/spend` → 404), SSE unbuffered (`proxy_buffering off`) |
| **Rate Limiting** | Per-API-key 30 r/m via one nginx `limit_req` zone keyed on the `x-api-key`/`Authorization` map (see Rate Limiting above) |
| **File Permissions** | `.env` = 600, install directory = 750, owned by service user |
| **TLS/SSL** | TLS 1.2/1.3 only, modern cipher suites, HSTS, OCSP stapling (when enabled via `install.sh --https --domain`; note this re-runs the installer and re-allocates ports) |
| **Process Isolation** | systemd service isolation, nginx worker process separation |
| **Secrets Management** | API keys never logged, master key auto-generated, .env file protected |

---

## 📈 Performance Characteristics

| Metric | Specification |
|--------|---------------|
| **Startup Time** | < 10 seconds (dependency installation excluded) |
| **Guard Queue Cap** | 14 in-flight per alias (MAX_INFLIGHT) |
| **Max Hold / Sweeper** | 2400s (sweeper force-releases; reclaim = leak evidence) |
| **Per-Key Concurrency** | 14 in-flight (max_parallel_requests: 7 × 2 deployments/key) |
| **Global Concurrency** | 84 in-flight (general_settings.global_max_parallel_requests) |
| **NVIDIA Hard Wall** | 16 workers per key (ResourceExhausted if exceeded) |
| **Health Endpoints** | nginx `/health` (200), LiteLLM `/health/liveliness` (200) |
| **Metrics** | `/metrics` returns 400 (`telemetry: false`) |

---

## 👥 Contributing

We welcome contributions! Please open an issue or pull request for details on:
- Reporting bugs
- Suggesting features
- Submitting pull requests
- Code style guidelines
- Testing procedures

---

## 📄 License

MyClaude is licensed under the [MIT License](LICENSE).

---

## 🙏 Acknowledgments

- [NVIDIA](https://www.nvidia.com/) for providing the Nemotron 3 model series via NVIDIA NIM
- [LiteLLM](https://litellm.ai/) for the excellent LLM proxy abstraction
- The open-source community for inspiration and foundational work
- All contributors who have helped improve this project

---

## 💬 Support

If you encounter issues or have questions:
1. Check the 🔧 Troubleshooting section above
2. Review existing [GitHub Issues](https://github.com/sid200ok/myclaude/issues)
3. Submit a new issue with detailed reproduction steps
4. For critical issues, contact maintainers directly

**Happy coding with MyClaude!** 🚀
