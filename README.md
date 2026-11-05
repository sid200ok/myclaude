# MyClaude: Production-Ready AI Proxy System

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![GitHub stars](https://img.shields.io/github/stars/S-V-J/myclaude?style=social)](https://github.com/S-V-J/myclaude/stargazers)
[![GitHub forks](https://img.shields.io/github/forks/S-V-J/myclaude?style=social)](https://github.com/S-V-J/myclaude/network/members)

## 🚀 Overview

MyClaude is a production-ready Claude Code → NVIDIA NIM proxy built on declarative LiteLLM behind nginx. Eight modules were deleted by moving their duties into declarative configuration: `router_settings.fallbacks` replaces the fallback manager and circuit breaker; `allowed_fails`/`cooldown_time` replaces health monitoring; per-deployment `max_parallel_requests: 7` × 2 deployments/key replaces the rate limiter; the `concurrency_guard` queue replaces RAM throttling and fan-out; `simple-shuffle` across 12 deployments/key replaces key rotation. Inventory reconciles exactly: 13 nano-omni + 27 ultra + 6 lightning + 28 supervl = **74** deployments across 6 scene YAMLs and 6 NVIDIA API keys (`NVIDIA_API_KEY_1`…`_6`).

## 🏆 Key Features & Improvements

### 🔐 **Enterprise Security & Reliability**
- **Circuit Breaker Pattern**: Prevents cascade failures with CLOSED/OPEN/HALF_OPEN states per API key/model
- **Health Monitoring**: LiteLLM `allowed_fails`/`cooldown_time` tracks failures; no percentile tracking
- **Retry Logic**: LiteLLM `num_retries`/`retry_after` + nginx burst; no smart classification module
- **API Key Rotation**: Staggered usage across fallback chains to maximize NVIDIA quota utilization
- **Rate Limiting**: Per-API-key 30r/m (NVIDIA compliant) via an nginx `limit_req` zone on `$http_authorization`

### 🛠️ **Production-Ready Infrastructure**
- **Multi-Distro Installation**: One-command install on Debian/Ubuntu, Fedora/RHEL, Arch/Manjaro, openSUSE, Alpine
- **Dynamic Port Assignment**: Ephemeral port allocation (`bind(("",0))`) recorded in `.litellm_port`/`.nginx_port`; optionally pinned via `MYCLAUDE_LITELLM_PORT`/`MYCLAUDE_NGINX_PORT` in `.env`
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

[![Sponsor](https://img.shields.io/static/v1?label=Sponsor&message=%E2%9D%A4&logo=GitHub&color=EA4AAA&style=for-the-badge)](https://github.com/sponsors/S-V-J)
[![GitHub Sponsors](https://img.shields.io/badge/GitHub-Sponsor-EA4AAA?style=for-the-badge&logo=github&logoColor=white)](https://github.com/sponsors/S-V-J)

*Even a small contribution (e.g., $2) or a ⭐ star on this repository is highly appreciated. Thank you for believing in practical, open-source engineering!*

---

## 📋 Installation

### 🚀 One-Command Installation (Recommended)

```bash
# Clone (HTTPS) and install with automatic dependency detection
git clone https://github.com/S-V-J/myclaude.git ~/myclaude
cd ~/myclaude
sudo ./install.sh

# Or over SSH:
# git clone git@github.com:S-V-J/myclaude.git ~/myclaude

# Or with the GitHub CLI:
# gh repo clone S-V-J/myclaude ~/myclaude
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
2. Run: `myclaude` (this starts the proxy with dynamic ports and health checks)
3. Test with: `claude` (or `myclaude`)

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
| **nginx rate limit** | Per-key 30 r/m enforcement | `limit_req_zone $http_authorization zone=api_key_limit:10m rate=30r/m` + burst=10 nodelay |
| **Scene YAMLs (6)** | Model inventory | 74 deployments / 6 aliases; `max_parallel_requests: 7` × 2 deployments/key = 14/key |
| **systemd drop-in** | Guard caps + PYTHONPATH | `MYCLAUDE_MAX_INFLIGHT=14`, `MYCLAUDE_ACQUIRE_TIMEOUT=120`, `MYCLAUDE_MAX_HOLD=2400` |

### Data Flow

| Step | What happens |
|------|--------------|
| 1 | `myclaude.sh` allocates dynamic ports (`bind(("",0))`), rebuilds `config.yaml` from scene YAMLs |
| 2 | nginx reverse proxy enforces per-key 30 r/m (`api_key_limit` on `$http_authorization`) |
| 3 | LiteLLM proxy (systemd, security-hardened, single worker) serves `config.yaml` with 74 deployments |
| 4 | `concurrency_guard` queues at 14/alias; sweeper force-releases at 2400s |
| 5 | LiteLLM router `simple-shuffle`s across 12 deployments/key with declarative fallbacks |
| 6 | NVIDIA NIM serves Nemotron-3 Ultra / 3.5-Super / nano-omni / lightning |
| 7 | Response returns via nginx → Claude Code |

### Rate Limiting (NVIDIA Compliant)
- **Per-API-Key Limit**: 30 requests/minute (meets NVIDIA requirements)
- **Implementation**: nginx `limit_req` zone `api_key_limit` on `$http_authorization` (per-key only; no global zone)

### Fallback Chain Architecture
Each scene implements a **staggered 6-key chain** (Ultra → 3.5-Super → Ultra) across 6 NVIDIA_API_KEY_n:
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

# myclaude does NOT forward args to Claude Code; run `claude` separately
myclaude --help
myclaude --version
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

# Restart services
sudo systemctl restart myclaude nginx
# or
myclaude restart

# Stop services
myclaude stop
# or
sudo systemctl stop myclaude nginx
```

### Configuration Management
```bash
# Rebuild config.yaml after editing scene files
./build_config.sh

# Edit NVIDIA API keys
nano ~/myclaude/.env
# Then restart:
sudo systemctl restart myclaude

# Enable HTTPS/TLS
sudo ./setup-tls.sh --domain api.example.com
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

# Test LiteLLM health (requires master key)
MASTER_KEY=$(grep LITELLM_MASTER_KEY ~/myclaude/.env | cut -d= -f2 | sed 's/^"//;s/"$//')
curl -H "Authorization: Bearer $MASTER_KEY" http://localhost:$(cat ~/myclaude/.litellm_port)/health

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

# Re-run install to pick new ports (preserves existing API keys)
sudo ./install.sh --no-deps
```

### Performance Issues

---

## 📁 File Structure

```
myclaude/
├── .env                  # Environment variables (API keys, ports) - REPLACE PLACEHOLDERS
├── .env.example          # Template for .env file
├── build_config.sh       # Combines scene YAML files into config.yaml
├── install.sh            # One-command installer (multi-distro support)
├── myclaude.sh           # Dynamic port manager & systemd launcher
├── setup-tls.sh          # Let's Encrypt TLS/SSL setup script
├── uninstall.sh          # Complete removal utility
├── utils/                # Backup & status utilities
│   ├── backup.sh         # Configuration backup/restore
│   └── status.sh         # Service status & health checks
│   ├── scene_1_default.yaml    # Default scene (Ultra→Super→Ultra chain)
│   ├── scene_2_opus_1m.yaml    # Opus 1M scene (staggered keys)
│   ├── scene_3_sonnet.yaml     # Sonnet scene (staggered keys)
│   ├── scene_4_sonnet_1m.yaml  # Sonnet 1M scene (staggered keys)
│   ├── scene_5_vision.yaml     # Vision scene (scene_5)
│   └── scene_6_orchestration.yaml # Backend orchestration scene (scene_6)
├── config_base.yaml      # Base LiteLLM configuration
└── config.yaml           # Generated configuration (run build_config.sh)
```

---

## 🔐 Security Features

| Layer | Implementation |
|-------|----------------|
| **systemd** | `NoNewPrivileges=true`, `PrivateTmp=true`, `ProtectSystem=full`, `ProtectHome=read-only`, `ReadWritePaths=__REPO_DIR__` (this is WHY guard.log at repo root is writable), `ProtectKernelTunables=yes`, `ProtectKernelModules=yes` |
| **nginx** | Security headers (X-Content-Type-Options, X-Frame-Options, Referrer-Policy), admin path blocking (`/admin/*`, `/config/*`, etc.),  |
| **Rate Limiting** | Per-API-key 30r/m (NVIDIA NIM compliant) via an nginx `limit_req` zone on `$http_authorization` |
| **File Permissions** | `.env` = 600, install directory = 750, owned by service user |
| **TLS/SSL** | TLS 1.2/1.3 only, modern cipher suites, HSTS, OCSP stapling (when enabled via setup-tls.sh) |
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
2. Review existing [GitHub Issues](https://github.com/S-V-J/myclaude/issues)
3. Submit a new issue with detailed reproduction steps
4. For critical issues, contact maintainers directly

**Happy coding with MyClaude!** 🚀
