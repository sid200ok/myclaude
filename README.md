# MyClaude — Run Claude Code on your own NVIDIA NIM keys

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20WSL2-blue)](#supported-distributions)
[![Cost](https://img.shields.io/badge/software-free%20forever-brightgreen)](#is-myclaude-free)
[![Keys](https://img.shields.io/badge/NVIDIA%20keys-1%20to%2016-blue)](#how-many-nvidia-keys-do-i-need)
[![Setup help](https://img.shields.io/badge/optional%20setup%20help-available-orange)](#optional-hands-on-deployment-help-paid)
[![PRs](https://img.shields.io/badge/PRs-welcome-brightgreen)](#contributing)

**MyClaude is a free, open-source, self-hosted proxy that lets Anthropic's
[Claude Code](https://claude.com/claude-code) CLI run on
[NVIDIA NIM](https://build.nvidia.com/) Nemotron models using your own API keys.**
It is a LiteLLM proxy behind nginx that translates Claude Code's Anthropic-format
requests into OpenAI-compatible calls. It works with **1 to 16 NVIDIA keys** — the
installer asks how many you have and takes them one at a time with hidden input.
At the reference host's 6 keys that is **74 deployments across 16 aliases**,
with a concurrency guard that keeps you under NVIDIA's per-key worker limit.
Runs on Linux and WSL2. Apache-2.0. No telemetry. No subscription.

> **Searching for:** Claude Code free alternative · Claude Code with NVIDIA NIM ·
> Claude Code without an Anthropic API bill · self-hosted Claude Code proxy ·
> LiteLLM Anthropic-to-OpenAI translation · Nemotron coding proxy · Claude Code
> on WSL2 — this project does all of those.

## Contents

- [Is MyClaude free?](#is-myclaude-free)
- [Read this before you install](#read-this-before-you-install)
- [Optional: hands-on deployment help (paid)](#optional-hands-on-deployment-help-paid)
- [How many NVIDIA keys do I need?](#how-many-nvidia-keys-do-i-need)
- [What you get](#what-you-get) · [Installation](#installation) · [Architecture](#architecture)
- [Usage](#usage) · [Verify and ship](#verify-and-ship) · [Troubleshooting](#troubleshooting) · [Security](#security)
- [FAQ](#faq) · [Credits](#credits-and-acknowledgments) · [License](#license)

---

## Measured configuration (2027-01-01) — supersedes older figures below

Where any figure later in this document conflicts with this block, **this block
wins**. The older numbers are historical snapshots, kept for provenance.

| Fact | Current, measured | Older text says |
|---|---|---|
| Ports | **STABLE**: edge `18080`, backend `18081` (D-221). Overrides: `MYCLAUDE_EDGE_PORT` / `MYCLAUDE_BACKEND_PORT` (1024-32767) | "dynamic ports only" |
| nginx edge rate | **240 r/m, burst 60** — 6 keys x ~40 r/m. The zone keys on the CLIENT key, so 30 r/m throttled *all* traffic to 0.5 r/s | "30 r/m, burst 10" |
| Per-key concurrency | **16** (`max_parallel_requests: 8` x 2 deployments/key) | 14 (7 x 2) |
| Global ceiling | **16 N** -> **96** at N=6 | 14 N -> 84 |
| Guard | **v2.8-key-aware-fifo**, enforcing. Global FIFO admission + per-key control; overflow queue 128 (`max_in_system` 224); overflow is **rejected by contract** | v2.3/v2.4, per-alias 14 |
| Scenes 1-4 | **nemotron-3.5-super-vl-120b-a12b in BOTH slots** — vision-capable (D-117) | "Ultra-only, text-only" |
| Reasoning clamp | **ACTIVE** in `async_pre_call_deployment_hook`, fails open | "INERT" |
| Hot reload | **NEVER SIGHUP.** validate -> rebuild -> health-gated `systemctl restart` on the SAME ports. `ExecReload=/bin/false`, `Restart=always` | SIGHUP reload |
| Vision | provider safety-503 measured DOWN; `utils/vision_fallback.py` delegates to the local `utils/imgtext.sh` OCR engine. Local results are **text extraction, not scene understanding** | provider-only |

`myclaude hot-reload {reload|validate|status|daemon|start|stop}` is part of the
command contract. Credential **rotation remains forbidden by owner directive
D-13**; the applied mitigation is distribution control (D-14) — note that a
loopback bind does **not** protect upstream NVIDIA keys.

---

## Is MyClaude free?

**Yes. The software is free and open source under the Apache-2.0 licence, forever.**
Use it, modify it, fork it, redistribute it, use it commercially — no cost, no paid
tier, no licence key, no feature gate, no account.

Two things are **not** free, and neither is charged by this project:

| Item | Who charges | Notes |
|---|---|---|
| NVIDIA NIM API usage | NVIDIA | You bring your own keys. The free tier has rate limits; heavy use may need a paid NVIDIA plan. |
| Claude Code CLI itself | Anthropic | Install it from Anthropic. MyClaude only redirects where it sends requests. |
| **Optional** hands-on setup help | me, personally | Entirely optional — [see below](#optional-hands-on-deployment-help-paid). Never required to use the software. |

---

## Read this before you install

MyClaude installs a **systemd service**, an **nginx site**, a **Python virtual
environment** and a **shell wrapper**. It needs `sudo`, allocates ports, writes to
`/etc`, and manages a background service.

| You are… | Recommendation |
|---|---|
| Comfortable with a Linux terminal, `systemctl`, `nginx` and reading logs | **Install it yourself.** The [one-command install](#installation) works and [troubleshooting](#troubleshooting) covers the common failures. |
| New to Linux, or unsure what `sudo`, systemd or a reverse proxy do | **Do not run the installer blind.** A failed install can leave a half-configured service or a shell wrapper that stops `claude` starting. Consider the [paid setup help](#optional-hands-on-deployment-help-paid), or ask a developer friend. |
| On Windows without WSL2 | Not native. Set up WSL2 (Ubuntu) first. |
| On macOS | Not supported. The installer targets Linux families only. |

**Always rehearse first — these touch nothing:**

```bash
bash install.sh --selftest      # no root, temp dirs only
./uninstall.sh --dry-run        # prints the removal plan, changes nothing
```

**Never run `install.sh` on a machine that already has a working MyClaude install.**
Use `--selftest`, or a throwaway container.

---

## Optional: hands-on deployment help (paid)

If you want this running but are not confident doing it yourself, I offer
**forward deployment assistance** — I do the install with you and hand over a
working, verified system. **This is a payment for my time, not for the software.**
The code stays Apache-2.0 and free whether or not you ever pay.

### What is included

- A live screen-share session where I install and configure MyClaude on your machine
- NVIDIA NIM key setup guidance and `.env` configuration — **you** create the keys; I never ask for or store them
- Verification that the proxy answers, the edge allowlist denies the admin surface, and Claude Code connects
- A short handover: start, stop, status, logs, recovery
- Follow-up questions about that installation for 14 days

### What is not included

- I cannot approve your NVIDIA account, raise your rate limits, or grant model access
- I do not sell, rent, share or provide API keys — you use your own
- I cannot guarantee NVIDIA's free tier stays free, or that upstream APIs never change
- No uptime SLA, no 24/7 support, no guarantee of a fix for upstream bugs
- Not a substitute for Anthropic's own support for the Claude Code CLI

### Price

| Region | Price | Channel |
|---|---|---|
| India | **₹2,999.99** | UPI |
| International | **US $35.99** | Stripe · Payoneer · direct SWIFT |
| International (EUR) | **€33.99** | Stripe · Payoneer · direct SWIFT |

- UPI ID: _not yet published — email or open an issue and I will send it._
- Card link (Stripe): _not yet published — email or open an issue and I will send it._
- Payoneer and direct SWIFT details are shared on request.

### Cannot pay, but want to use MyClaude?

**Please still reach out.** Two options, and I am open to others:

1. **Pay what you can.** Tell me what is realistic. No minimum, no judgement —
   students and people in lower-income regions especially.
2. **Help spread the word instead.** Star the repository and share it — X/Twitter,
   LinkedIn, Reddit, YouTube, Discord, your blog, your college or dev group. A
   genuine post about what you built is worth more to this project than the fee.

Either way, **the software is yours under Apache-2.0 regardless.**

### How to reach me

- Email: stjl093@gmail.com
- Or open a GitHub issue titled `Deployment help` with your OS and what you tried.
- Please **never** paste API keys, tokens or `.env` contents into an issue or email.

---

## How many NVIDIA keys do I need?

**One is enough. Up to 16 are supported.** More keys spread load across NVIDIA's
per-key worker wall; they are not required for correctness.

The installer **asks how many keys you have**, then reads each one with hidden
input. Nothing is echoed, nothing enters shell history, and `.env` is created
`0600` before any content is written. An existing `.env` holding real keys is
**preserved byte-for-byte** — the installer never overwrites live credentials.

Everything downstream is derived from that count, never typed:

| Keys (N) | Deployments | Global in-flight ceiling | Aliases |
|---|---|---|---|
| 1 | 24 | 14 | 16 |
| 3 | 44 | 42 | 16 |
| 6 | 74 | 84 | 16 |
| 16 | 174 | 224 | 16 |

The formulas are `deployments = 10N + 14` and `ceiling = 14N`. The 14 per key
comes from scenes 1-5, which place 2 deployments per key at `max_parallel_requests: 7`.
Scene 6 is HAND-WRITTEN and folded to 1..N by modulo, so at small N one key carries
more: **measured at N=1, all 24 deployments reference key 1**, which the per-deployment
limits would allow 168 in-flight on that single key against NVIDIA's 16-worker wall.
The **global ceiling 14N** is what holds the fleet under it. **Measured**, not asserted: N=1 built
24 deployments with ceiling 14, N=3 built 44 with 42, and N=6 built 74 with 84 —
byte-identical to the configuration this repository ships.

Non-interactive installs:

```bash
sudo ./install.sh --keys 3                 # ask for exactly 3, hidden input
MYCLAUDE_KEY_COUNT=3 sudo -E ./install.sh  # same, via the environment
MYCLAUDE_KEY_COUNT=3 MYCLAUDE_KEY_FILE=/path/to/keys sudo -E ./install.sh
                                           # one key per line, no prompts at all
```

Inspect or change the count later:

```bash
bash utils/keys.sh count      # derived from .env, asserts contiguity
bash utils/keys.sh validate   # shape + contiguity; never prints a value
bash utils/keys.sh plan 3     # would 3 keys be within the wall?
bash utils/keys.sh plan --keys 3
```

---

## What you get

### Reliability
- No circuit-breaker module. LiteLLM `allowed_fails: 2` / `cooldown_time: 30` per
  deployment handles failure, and `router_settings.fallbacks` walks a vision-first chain.
- Retries: LiteLLM `num_retries` / `retry_after` plus nginx burst. No classification module.
- Key spread: `simple-shuffle` across 2 deployments per key. No rotation module;
  the router spreads load and the guard queues at 14 in-flight per alias.
- Rate limiting: 30 r/m per API key, one nginx `limit_req` zone keyed on a map of
  `$http_x_api_key` with `$http_authorization` fallback. Claude Code sends
  `x-api-key`, not `Authorization`; a zone keyed on `Authorization` alone is
  silently skipped by nginx (empty key), so the map is load-bearing.

### Answer text on small requests
`reasoning_clamp.py` caps the reasoning budget against the **client's**
`max_tokens`, at the deployment hook. Measured before the fix: a 256-token
request returned **zero** answer text — reasoning consumed the whole budget,
which is exactly the shape of Claude Code's title and compaction calls. After
one restart: non-zero answer text at **256, 1024 and 8192**. The clamp never
raises a declared budget, always leaves answer room, and fails open.

### Memory recall for Claude Code
`utils/recall.py` is a **stdlib-only** local memory store (SQLite FTS5 + BM25).
A `UserPromptSubmit` hook injects at most 3 short facts beside each prompt, so
any model behind the proxy starts with project context. No model, no GPU, no
new dependency. It refuses credential-shaped and imperative content at write,
redacts at read, and fails open — a memory layer must never block a prompt.

```bash
./venv/bin/python utils/recall.py add nginx "The limit_req zone keys on x-api-key."
./venv/bin/python utils/recall.py search "why does nginx skip the rate limit"
./venv/bin/python utils/recall.py doctor    # self-test in an isolated store
./venv/bin/python utils/recall.py scan      # flag credential-shaped rows, no values
```

### Browser automation (obscura first, chromium fallback)
`utils/browser.sh` is the ONE browser decision, mirroring `utils/python.sh`.
**Obscura** is a Rust headless engine (Apache-2.0) that speaks the Chrome
DevTools Protocol, so Puppeteer and Playwright drive it unchanged — which is
what makes chromium a genuine fallback rather than a circular dependency.

```bash
bash utils/browser.sh doctor        # what is present, what is resolved, why
bash utils/browser.sh engine        # obscura | chromium | none
bash utils/browser.sh resolve       # absolute path to the chosen engine
bash utils/browser.sh cdp-command   # the exact command to serve CDP
bash utils/browser.sh selftest      # planted fixtures, no host dependence
bash utils/fetch_browser.sh obscura --check   # read-only rehearsal
bash utils/fetch_browser.sh obscura           # pinned tag + sha256, idempotent
```

**Arrival is a pinned archive, not a clone.** `git clone` of a Rust engine gives
source; a runnable binary needs `cargo build`. Upstream ships prebuilt Linux
archives, so `utils/fetch_browser.sh` downloads one, verifies its **sha256
against the published digest**, and extracts into `vendor/obscura/` — gitignored,
never committed, nothing in `/usr/local/bin`, no package manager. The archive
carries **two** executables (`obscura` and `obscura-worker`) that must stay
co-located for parallel `scrape`; a lone binary is **PARTIAL**, never clean.
**Both** the fresh-extract and the idempotent path require the binary to actually
execute here before printing READY. `install.sh` runs this step as the service
user after permissions; a failure **warns** and never aborts the install.

**Measured on the reference host:** both engines honour the port they are asked
for — `asked == announced` and `/json/version` answers — so `cdp-command` is a
real promise. Obscura blocks private IPs by default, and MyClaude's edge is
loopback, so the resolver emits `--allow-private-network` for you.

**Chromium is the fallback, and the in-repo rule has a limit.** The distro build
here is **snap-confined** (`/usr/bin/snap`) and cannot be relocated under
`vendor/`. `MYCLAUDE_BROWSER_IN_REPO_ONLY=1` therefore reports chromium ABSENT
rather than silently using a system path, and `fetch_browser.sh chromium` exits 3
instead of guessing a URL. Honouring the directive for chromium needs an
owner-pinned **portable** artifact.

Obscura is **pre-1.0 and experimental**: no extensions, no persistent profiles,
no headed mode, and known iframe/accessibility/screenshot fidelity gaps. A
successful CDP connection is **not** Chrome parity. **Fetch is not enable** —
nothing here registers an MCP server or starts a daemon.

### Local image ↔ text (the vision fallback that needs no provider)
The provider's vision path is **measurably down**: both vision models return the
same `content safety screening is temporarily unavailable` 503 **direct from
NVIDIA**. A fallback that calls the same provider is not a fallback.

`utils/imgtext.sh` reads text out of an image and renders text into a PNG,
**entirely locally**. `rapidocr` bundles its three ONNX models inside the wheel,
so reading needs **no network at run time**.

```bash
bash utils/fetch_ocr.sh                  # own 3.13 venv, digest-verified, idempotent
bash utils/imgtext.sh read PATH          # image -> text (OCR)
bash utils/imgtext.sh render "TEXT"      # text  -> PNG
bash utils/imgtext.sh selftest           # fresh number, exact read required
```

**READY is a round trip, not an import.** The writer renders a fresh unguessable
number and refuses unless OCR reads it back exactly; `utils/verify.sh` asserts the
same thing on every commit. A blank image reads as empty — asserted as a control,
so the row cannot pass by inventing text.

**It reads glyphs, not scenes.** Screenshots, scans and rendered fixtures yes;
"what is in this photo", charts and layout no. The `imgtext` skill states that
limit, and `utils/fetch_extras.sh --install` installs it into `~/.claude/skills/`
alongside the others — the installer enumerates `skills/*/`, so a new skill
cannot be forgotten.

**Hash scope:** the top-level wheel's sha256 is compared to `ocr.lock.json`;
transitives are version-constrained by the recorded freeze and are **not**
hash-verified. The proxy venv stays on `litellm 1.100.0` and never receives OCR.

### OpenJarvis (provider status; MyClaude is its model endpoint)
`utils/openjarvis.sh` reports whether OpenJarvis can run here and what it would
talk to. **Owner decision:** use its `inference-litellm` extra pointed at
**MyClaude's own edge**, reusing the keys already in `.env`. No Ollama, no local
model download, no Rust build, no second credential.

```bash
bash utils/openjarvis.sh status     # PREREQ / UNKNOWN / READY, with reasons
bash utils/openjarvis.sh releases   # PEP 440 classification from PyPI
bash utils/openjarvis.sh schema     # reads the INSTALLED package, never guesses
bash utils/openjarvis.sh selftest   # planted fixtures, both verdict directions
```

**Measured from PyPI:** `Requires-Python <3.14,>=3.10`, extra `inference-litellm`,
Apache-2.0, newest **final** release **1.0.4** (`is_prerelease=False`). The
reference host runs **3.14 only**, so a **separate interpreter** is required. The
proxy venv must **not** be reused — it carries the pinned `litellm 1.100.0`
runtime. The interpreter and the package are now INSTALLED and CONFIGURED, and one live
call answers through the edge (`utils/openjarvis_run.sh prove`).

The interpreter arrives the same way obscura does: `bash utils/fetch_python.sh`
derives the tag, asset and **sha256** from `astral-sh/python-build-standalone`,
verifies the digest, and extracts a baseline `x86_64-unknown-linux-gnu`
`install_only` build into `vendor/python313/` — gitignored, no package manager,
nothing outside the repo. The tag, asset and **sha256** live in the TRACKED
`python.lock.json`, so a fresh clone reproduces the same interpreter; `--latest`
is the explicit upgrade and rewrites that lock, which you then commit. With a
lock present `gh` is not needed. `--check` rehearses the fetch without writing.
`bin/python3` there is a **symlink**, so discovery accepts links and proves the
tree by running it and requiring a usable `pip`. The proxy `venv` is **3.14** and
must not be reused for OpenJarvis — activating it does not satisfy the `<3.14`
prerequisite.

A **definite** finding outranks an unknown: with no interpreter *and* no
published port the verdict is `PREREQ`, not `UNKNOWN`. A partial schema dump
returns **3**, never the ready code — asserted on the import-success path too,
with a negative control that fails if that exit is removed.

**Arrival is digest-verified.** `utils/fetch_openjarvis.sh` builds
`vendor/openjarvis/.venv` from `vendor/python313`, downloads the pinned wheel and
**compares its sha256** to `openjarvis.lock.json` before installing that verified
file. Transitives are version-constrained by the recorded freeze — they are **not**
hash-verified. `--latest` is the explicit upgrade and re-derives the wheel/digest
pair. The proxy venv stays on `litellm 1.100.0` and never receives OpenJarvis.

`status` separates **arrival** from **configuration**: with the package installed
but `config.toml` absent it reports `PREREQ`, not `READY`. The wiring is MEASURED: `_HOST_MAP["litellm"]` is `None` and `_make_engine`
passes only `default_model`, so `config.toml` carries the engine choice and the
default model, while the base URL and key come from `OPENAI_API_BASE` /
`OPENAI_BASE_URL` / `OPENAI_API_KEY` at run time. `utils/openjarvis_run.sh` is the
ONE writer of that config and the ONE place that supplies that environment from
the published edge port and the master key already in `.env` — no new credential,
no key in argv, none printed. SSRF protection guards tools and connectors, not
the engine path, so loopback needs no relaxation.

```bash
bash utils/openjarvis_run.sh configure   # round-trip verified before it writes
bash utils/openjarvis_run.sh prove       # ONE live call through your edge
bash utils/openjarvis_run.sh run <cmd>   # child gets base+key; nothing else does
bash utils/openjarvis_run.sh selftest    # 8 python arms + 3 run-contract arms
```

**Fetch is not enable** — the fetch tools register nothing and start no daemon.
Activation is a separate explicit act: this host has **2** MCP servers
registered in `~/.claude.json`, and `obscura mcp` exposes **38** browser tools
over stdio. Registering a server puts its tool schemas in every session's
context, so it is an owner decision, not a side effect of fetching.

### Infrastructure
- One-command install on Debian/Ubuntu, Fedora/RHEL, Arch/Manjaro, openSUSE, Alpine.
- **Dynamic ports only.** Ephemeral allocation (`bind(("",0))`) on every start,
  published to `.litellm_port` / `.nginx_port` only after that tier answers health.
  Port pinning is deliberately unsupported. The `claude()` wrapper re-reads
  `.nginx_port` on every invocation, so a fresh session targets the live edge.
- systemd hardening: NoNewPrivileges, ProtectSystem=full, ProtectHome=read-only.
- Memory ceiling computed at install and on every start: `MemoryMax` = 60% of
  `MemTotal`, `MemoryHigh` = 80% of that cap, `MemorySwapMax=0`. One drop-in writer,
  verified by four witnesses, so `install.sh` and `myclaude` cannot drift.
- Model-name compatibility: `router_settings.model_group_alias` maps the 14 picker names
  current Claude Code sends onto the served pools, so a fresh install answers the
  first message. Measured pickers: `claude-fable-5-2`, `claude-fable-5-2-5`, `claude-haiku-5-5`, `claude-opus-5-5`, `claude-opus-5-5-1m`, `claude-sonnet-5-5`, `claude-sonnet-5-5-1m`.
- Logging: plain-text `guard.log` plus journald, with logrotate.
- Backup and restore utilities.

### Observability
- `myclaude status` — services, autostart, live ports, guard tail.
- `myclaude logs [-f] [-n N] [guard|proxy|edge]` — every log source.
- `utils/edge_state.sh` — cross-checks the edge against four sources: nginx config
  on disk, kernel sockets, live probes, and the state files.
- `./myclaude_doctor.sh` — the launch gate. Its contract is **FAIL=0**, not a fixed pass count.

---

## Sponsor

If this project is useful to you: https://github.com/sponsors/sid200ok

---

## Installation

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
4. **Asks how many NVIDIA keys you have (1–16)** and reads each one silently,
   then generates a random master key. Real keys already present are preserved.
5. Installs the systemd unit plus an atomic drop-in, verified by four witnesses.
6. Renders the nginx site with the per-key rate limit.
7. Installs logrotate config and the `myclaude` launcher.
8. Wires the `claude()` wrapper into your shell rc.
9. Materialises vendored extras from the lock files.
10. Fetches the in-repo browser engine (obscura, pinned tag + sha256). A failure
    here **warns** and never aborts the install — the proxy needs no browser.
    Skip it with `MYCLAUDE_SKIP_BROWSER=true`.
11. Starts everything, verifies health, then publishes the port state files.

After it finishes:
1. If you skipped key entry, add them with `bash utils/keys.sh collect`.
   Get keys at https://build.nvidia.com/
2. Run `myclaude` to start the proxy.
3. Open a **NEW shell** — the wrapper is sourced from `~/.bashrc`; an already-open
   terminal has not read it.
4. Run `claude`. On stderr you should see:
   `[MyClaude] Claude Code -> local proxy on port N`
   No banner means the wrapper is not loaded in that shell.

### Options

```bash
sudo ./install.sh --keys 1        # one key is enough
sudo ./install.sh --no-deps       # skip dependency installation

# A DIFFERENT directory: clone there FIRST. install.sh operates IN PLACE
# on a checkout; --dir selects it, it does not copy the source tree.
git clone git@github.com:sid200ok/myclaude.git /opt/myclaude
sudo /opt/myclaude/install.sh --dir /opt/myclaude --user myclaude

# LOCAL TLS ONLY. Both nginx writers bind 127.0.0.1 / [::1] by owner security
# decision, so a PUBLIC domain cannot reach the edge and an HTTP-01 challenge
# will not complete. install.sh REFUSES --https with exit 2 before any write.
# Make the bind conditional first if you need a public TLS endpoint.
sudo ./install.sh --https --domain api.example.com
```

### Supported distributions
| Family | Distributions |
|---|---|
| Debian/Ubuntu | Ubuntu, Debian, Linux Mint, Pop!_OS, Kali Linux, etc. |
| RHEL/Fedora | Fedora, CentOS Stream, RHEL, Rocky Linux, AlmaLinux |
| Arch/Manjaro | Arch Linux, Manjaro, EndeavourOS, Garuda |
| SUSE/openSUSE | openSUSE Leap/Tumbleweed, SLES |
| Alpine | Alpine Linux |

### Environment variables
| Variable | Default | Description |
|---|---|---|
| `MYCLAUDE_INSTALL_DIR` | `$HOME/myclaude` | Installation directory |
| `MYCLAUDE_SERVICE_USER` | Current user | Service user for systemd |
| `MYCLAUDE_KEY_COUNT` | asked on a tty, else 6 | Number of NVIDIA keys (1–16) |
| `MYCLAUDE_KEY_FILE` | none | One key per line; skips all prompting |
| `MYCLAUDE_ENABLE_HTTPS` | `false` | Enable HTTPS/TLS |
| `MYCLAUDE_TLS_DOMAIN` | none | TLS domain (required with `--https`) |
| `MYCLAUDE_AUTO_INSTALL_DEPS` | `true` | Auto-install system dependencies |
| `MYCLAUDE_ASSUME_YES` | `false` | Continue past a non-empty install dir |
| `MYCLAUDE_STATE_DIR` | `~/.local/state/myclaude` | Where `.env` backups live (outside the repo) |
| `MYCLAUDE_BROWSER` | `obscura` | Preferred browser engine: `obscura` or `chromium` |
| `MYCLAUDE_BROWSER_IN_REPO_ONLY` | `0` | `1` = resolve **both** engines from this repo only |
| `MYCLAUDE_BROWSER_PORT` | `9222` | CDP port printed by `browser.sh cdp-command` |
| `MYCLAUDE_SKIP_BROWSER` | `false` | `true` = installer does not fetch the browser engine |
| `OPENJARVIS_HOME` | `<repo>/vendor/openjarvis` | Where the OpenJarvis venv lives (in-repo) |
| `MYCLAUDE_OJ_MODEL` | `openai/claude-opus-5-5` | Model OpenJarvis asks your edge for |
| `MYCLAUDE_OCR_HOME` | `<repo>/vendor/ocr` | Where the local OCR venv lives (in-repo) |

---

## Architecture

### Core components
| Component | Purpose | Key facts |
|---|---|---|
| **concurrency_guard** | Per-alias queueing semaphore | `2.3-deployment-hook-clamp`; `MAX_INFLIGHT=14`; 9 required hooks; 4-layer release (iterator/emitter/post-failure/sweeper); `MAX_HOLD=2400s` |
| **reasoning_clamp** | Request-time reasoning cap | Runs in `async_pre_call_deployment_hook`, the hook LiteLLM documents for mutation. Copy-on-write, fails open |
| **LiteLLM router_settings** | Declarative fallbacks | `fallbacks:` per alias and per picker name; `allowed_fails=2` / `cooldown_time=30s`; `simple-shuffle` |
| **nginx rate limit** | Per-key 30 r/m | `map $http_x_api_key $myclaude_client_key` → `limit_req_zone … rate=30r/m` + `burst=10 nodelay` |
| **Scene YAMLs (6)** | Model inventory | **74 deployments across 16 aliases** at N=6; scenes 1–5 generated, scene 6 folded to 1..N |
| **systemd drop-in** | Guard caps + PYTHONPATH | `MYCLAUDE_MAX_INFLIGHT=14`, `MYCLAUDE_ACQUIRE_TIMEOUT=258`, `MYCLAUDE_MAX_HOLD=2400`. 258 is measured: a legal 30-request burst at cap 14 needs ~229 s of queueing; at 120 the guard emitted its own 503 |

### Data flow
| Step | What happens |
|---|---|
| 1 | `myclaude.sh` allocates dynamic ports, regenerates scenes at the live N, rebuilds `config.yaml` |
| 2 | nginx enforces per-key 30 r/m on the `x-api-key`/`Authorization` map |
| 3 | LiteLLM (systemd, hardened, single worker) serves `config.yaml` |
| 4 | `concurrency_guard` queues at 14 per alias; the sweeper force-releases at 2400 s |
| 5 | The deployment hook caps the reasoning budget against the client's `max_tokens` |
| 6 | The router `simple-shuffle`s across the pool with declarative fallbacks |
| 7 | NVIDIA NIM serves Nemotron-3 Ultra / 3.5-Super-VL / nano-omni / lightning |
| 8 | The response returns via nginx to Claude Code |

### Fallback chains
Scenes 1–4 are **Ultra-only**, and Ultra is text-only upstream. So every picker
name maps to one group, and an image **always** needs the alias-keyed fallback.
`claude-3-5-sonnet-20241022-vision` is 100% nano-omni and vision-flagged, so it is
the **first** destination — an image is rescued deterministically on the first hop
instead of a coin flip. Accepted trade-off: a text request that fails for other
reasons reaches a 30B vision model before the larger text models. A correct answer
beats a 400, and text failures are rare because the guard queues rather than rejects.

---

## Usage

```bash
myclaude               # start the proxy (dynamic ports, health, state files)
myclaude status
myclaude logs -f
myclaude restart       # the SUPPORTED path: ports, nginx, drop-in, .config_sha
myclaude stop
myclaude enable        # autostart at boot
myclaude disable
myclaude help          # full command contract

claude                 # launch the CLI separately; the wrapper injects the edge
```

`myclaude` manages the **proxy only**. It does not forward arguments to Claude Code.
Commands measured in this tree: `disable enable help logs paperclip restart ship start status stop vendor verify`.

**Never** run `systemctl restart myclaude`, `build_config.sh` or nginx by hand.
Those skip port allocation, the nginx render, the four-witness drop-in check and
`.config_sha` — which is how the unit and nginx get out of sync.

### Configuration
```bash
myclaude restart                  # after editing scene files or policy
bash utils/env_status.sh          # inspect .env WITHOUT printing any secret
bash utils/keys.sh validate       # key count, contiguity, shape
```

Credentials are **not** rotated by this tooling. Owner directive (DECISIONS.md D-13)
forbids rotation and revocation; the remedy for history exposure is distribution
control (D-14). `utils/rotate_keys.sh` stays in the tree, unused by decision.

### Third-party source: `myclaude vendor`
```bash
myclaude vendor list               # every registered item: kind, enabled, pin
myclaude vendor fetch <name>       # shallow, single-branch, pinned checkout
myclaude vendor fetch --all
myclaude vendor doctor             # activation cost + hazards, read-only
myclaude paperclip status
```

**Fetch is not enable.** Every checkout lives inside this repo, gitignored and
pinned by commit; none is committed into MyClaude's history. Nothing here activates
a skill, plugin or MCP server, runs fetched code, or installs a package. Activation
is a separate explicit decision: MCP tool schemas enter **every** session's context,
and skill hooks execute shell commands.

### Backup and recovery
```bash
./utils/backup.sh
./utils/backup.sh --include-logs
./utils/backup.sh list
sudo ./utils/backup.sh restore /path/to/backup.tar.gz
```

---

## Verify and ship

Two commands replace the six an operator used to paste by hand.

```bash
myclaude verify                    # EVERY gate. 0 pass / 1 fail / 3 unknown
myclaude verify --for-commit       # tree scope; host-runtime witnesses SKIP
myclaude ship -m "subject"         # verify, stage, commit, push -- one command
myclaude ship -m "subject" --add path/to/new-file
```

`UNKNOWN` is never `CLEAN` and never `FAIL`. A cold sudo cache or an absent tool
is reported honestly instead of becoming a product verdict. An untracked file
that was not declared with `--add` **blocks the push**, and the refusal names it.

The launch gate is separate and makes live calls:

```bash
./myclaude_doctor.sh --fast         # structural gate: ~15s, no root, no prompts
sudo -v && ./myclaude_doctor.sh    # FULL live gate: 1627s (27 min) measured,
                                   #   worst case 2880s (48 min). Contract is FAIL=0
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
curl http://localhost:$(cat ~/myclaude/.nginx_port)/health
curl -s -o /dev/null -w '%{http_code}\n' \
  http://127.0.0.1:$(cat ~/myclaude/.litellm_port)/health/liveliness
bash ~/myclaude/utils/env_status.sh
```

### NVIDIA API key issues
- Verify keys at https://build.nvidia.com/
- `bash utils/keys.sh validate` reports the count, contiguity and shape — never a value.
- Slots must be **contiguous** (`1,2,4` is refused: count 3, max 4).
- Auth errors: `myclaude logs -f guard`

### Port conflicts
```bash
ss -tulnp | grep :<PORT>
myclaude restart      # ports are allocated fresh on EVERY start
```

### Empty answers on short requests
Reasoning can consume a small `max_tokens` entirely. The deployment-hook clamp
addresses this; if you still see it, confirm the running guard is current:

```bash
grep 'module loaded' guard.log | tail -1
bash utils/stream_probe.sh --trials 3 --max-tokens 256 --target edge --model claude-opus-5-5
```

### Performance
```bash
./venv/bin/python tests/guard_forensics.py --quiet --tail-lines 20000
./venv/bin/python tests/assert_zero_tolerance.py --selfcheck
./venv/bin/python tests/probe_vision_routing.py --trials 8
```

A `SWEeper reclaiming` line means either a leaked slot or a false reclaim of a
still-live call. `acquire_timeout` must exceed the queueing delay of a legal burst.

---

## Claude Code integration
| Piece | What it does |
|---|---|
| `utils/claude_wrapper.sh` | Sourced from your shell rc. Sets `ANTHROPIC_BASE_URL` to the current edge on every `claude` call, and `OPENAI_BASE_URL` with the required `/v1`. Unsets them when the edge is unhealthy, so a stale port is never used |
| Auto-mode notice | This gateway **translates** to NIM, so no Anthropic reviewer can produce `safeguard_results`. The wrapper declares `CLAUDE_CODE_AUTO_MODE_SERVER=0` **on the gateway path only**, which removes the classifier-billing notice; all three direct-connection branches unset it again. That variable is documented as temporary and may be removed in a later Claude Code release |
| `utils/recall.py` | Stdlib-only local memory recall, injected beside each prompt |
| Browser provider | `utils/browser.sh` resolves **obscura first, chromium fallback** — both speak CDP, so the fallback is a real substitute. It installs nothing and starts nothing; `myclaude start` is untouched because the proxy path needs no browser |
| GitHub MCP | `github-mcp-server/` vendored (MIT). Registered at user scope via `utils/github_mcp_run.sh`, narrowed with `--tools` + `--read-only`. Token lives in `~/.config/myclaude/github.env` (0600), never in the repo |
| REA | `ext/rea` (gitignored, pinned by `extras.lock.json`). Used as a CLI via the `reverse_engineer` skill, not as an MCP server |
| Hallmark | Design skill, pinned by `extras.lock.json`, installed to `~/.claude/skills/hallmark` |
| Skills (11) | `be-e2e`, `be-sec`, `be-tdd`, `imgtext`, `motion-a11y`, `motion-core`, `motion-perf`, `project_orchestrator`, `reverse_engineer`, `ui-audit`, `ui-direction` |
| Paperclip | `paperclip/` — gitignored nested checkout (MIT), pinned by `vendor.lock.json`. **Source only:** MyClaude does not start it. Upstream needs Node ≥ 24.11 and defaults to a fixed port with embedded PostgreSQL, which conflicts with the dynamic-port policy. Telemetry is on upstream by default; opt out with `DO_NOT_TRACK=1` |

---

## Documentation

- `DECISIONS.md` — the decision ledger. Every entry names its measurement, the
  reason, and what breaks if it is reverted. Read it before calling anything an anomaly.
- `BACKLOG.md` — the work register, in three states that are never merged:
  DONE (a measurement proved it), OPEN (a measurement proved a defect),
  NOT OBSERVED (never measured; not "probably fine").
- `PRD.md` — product requirements.

### Distribution

MyClaude is Apache-2.0-licensed and **public** (measured via `gh repo view`). A fresh clone carries
**no live credential**: the installer generates a new master key and collects your
own NVIDIA keys.

**History notice:** an earlier era of this project committed credential material.
Treat any key you find in history as compromised, never use it, and generate your
own. The current tree carries none.

**Discoverability:** this repository is **public** and indexed. Git history
contains credential material from an earlier era. Rotation is **not** the remedy:
the owner directive forbids rotation and revocation (see Configuration above).
The applied mitigation is **distribution control** — both nginx writers bind
`127.0.0.1` / `[::1]`, so the LOCAL master key found in history is not usable from off-box. That bind
does **not** protect UPSTREAM provider keys: an NVIDIA key authenticates to
NVIDIA from any host, so a published provider key is compromised regardless of
where this edge listens.
`utils/public_gate.py` streams every git object and reports which live
credentials appear in history. Run it before announcing the project.

**Never commit your `.env`.** It is gitignored, mode `600`, and holds your NVIDIA
keys plus the local master key. `utils/git_hygiene.sh` classifies REAL vs PLACEHOLDER
values and gates pushes; `utils/verify.sh` asserts the derived credential count,
contiguity, the absence of port pins and guard caps, the mode and the owner.

### What is proven, and what is not

```bash
bash install.sh --selftest            # installer acceptance, no root, temp dirs only
./uninstall.sh --dry-run              # removal plan, touches nothing
./myclaude_doctor.sh --fast           # ~15s structural; full live run ~27 min
utils/dropin_apply.sh --verify-only   # disk, unit, /proc, journal: four witnesses
utils/edge_state.sh                   # disk == bound == answering == state file
./venv/bin/python tests/probe_vision_routing.py --trials 8
./venv/bin/python tests/probe_clamp_wiring.py
```

**PROVEN:** 1..N keys end to end — the collector accepts 1, 3 and 6; the assembler
built 24 / 44 / 74 deployments with ceilings 14 / 42 / 84, and N=6 is byte-identical
to the shipped config. A fresh clone of the pushed tree carries everything the
installer's acceptance gate needs: **821 tracked files with 58 executable bits**
intact — derived from the index at this commit. Clone acceptance is measured SEPARATELY and names its own commit: at `0d673a7`
a fresh clone held 821 tracked files with 58 executable bits and
`install.sh --selftest` returned `[SELFTEST] PASS`.
The count and the verdict are deliberately separate sentences, so updating a
count can never re-assert a test that was not re-run.
`.env` and `venv/` are absent by design — the installer creates them.

**PROVEN:** the reasoning cap reaches the outbound body on the SDK path **and** the
router path, with an inherited hook as the negative control; and after one restart
every client size tested emitted non-zero answer text.

**STILL NOT OBSERVED:** a real install on a pristine systemd host, and
`uninstall.sh`'s destructive path. The selftest exercises the installer's logic
without root and without touching systemd, nginx or `/etc`; it is not a substitute
for watching the service stages run. MEASURED since: `/v1/models` now answers **200** through the edge, and every
configured key authenticates individually. A LIVE slow-OK p95 exists (152.4 s
at the time of measurement), which implies a legal burst-30 at cap 14 needs
~457 s against `ACQUIRE_TIMEOUT=258` — the sizing decision is the owner's and
is still open. Images are currently refused by the PROVIDER: both vision
models return the same content-safety 503 direct from NVIDIA.

---

## File structure

```
myclaude/
├── .env                  # your NVIDIA keys + master key (0600). No ports; dynamic only
├── DECISIONS.md          # decision ledger: measurement, reason, revert cost
├── BACKLOG.md            # work register: DONE / OPEN / NOT OBSERVED
├── PRD.md                # product requirements
├── bootstrap.sh          # non-interactive wrapper + gate suite around install.sh
├── build_config.sh       # regenerates scenes at N, folds scene 6, scales the cap, asserts
├── install.sh            # one-command installer (multi-distro, asks 1..16 keys)
├── uninstall.sh          # removal utility (--dry-run rehearses)
├── myclaude.sh           # dynamic port manager + systemd launcher
├── myclaude_doctor.sh    # launch gate, 13 sections; --fast skips live probes
├── concurrency_guard.py  # per-alias queueing semaphore (CustomLogger instance)
├── reasoning_clamp.py    # request-time reasoning cap (pure, stdlib, fails open)
├── config_base.yaml      # cross-cutting policy; build_config.sh appends scenes
├── config.yaml           # GENERATED. Do not edit, do not commit
├── litellm.service.template
├── logrotate-myclaude
├── requirements*.txt     # runtime, dev, and full lock
├── attic/                # GITIGNORED, local-only: retired code kept for provenance
├── models/
│   ├── gen_scenes.py     # derives NKEYS; generates scenes 1-5; self-checks
│   ├── scene_1_default.yaml … scene_5_vision.yaml   # GENERATED
│   └── scene_6_orchestration.yaml                   # hand-written, folded to 1..N
├── skills/               # 11 tracked Claude Code skills + CATALOG.md + stack.lock.json
├── github-mcp-server/    # vendored (MIT). Source committed; bin/ is not
├── github-mcp.lock.json  # release tag + binary sha256 pin
├── extras.lock.json      # Hallmark + REA pins (gitignored nested repos)
├── vendor.lock.json      # registry: 33 third-party pins (derived, never typed)
├── paperclip/ vendor/ ext/   # GITIGNORED checkouts; fetch materialises them
├── tests/                # 11 python probes and gates
│   ├── probe_clamp_wiring.py     # does the cap reach the wire, on every path?
│   ├── probe_vision_routing.py   # unguessable-number vision gate
│   ├── assert_zero_tolerance.py  # streaming + thinking on every path
│   └── guard_forensics.py        # guard.log generation analysis
└── utils/                # 29 shell tools
    ├── keys.sh           # ONE writer for key count, collection, validation, plan
    ├── recall.py         # local memory recall (stdlib only)
    ├── imgtext.sh        # local image<->text dispatcher (OCR venv, never the proxy venv)
    ├── imgtext.py        # render / read / selftest; stdout is one JSON object
    ├── fetch_ocr.sh      # ONE writer for OCR arrival (digest-verified, round-trip READY)
    ├── python.sh         # ONE interpreter decision (no user-site shadowing)
    ├── verify.sh         # every gate in one command
    ├── ship.sh           # verify, stage, commit, push
    ├── dropin_apply.sh   # atomic systemd drop-in, four witnesses
    ├── nginx_lint.sh     # renders both nginx writers and lints with nginx -t
    ├── edge_state.sh     # edge/backend truth from disk, kernel, probes, state
    ├── stream_probe.sh   # streaming / thinking / answer-text dose-response
    ├── probe_image_input.sh  # unguessable rendered-number image gate
    ├── claude_wrapper.sh # sourced from your rc; selects the live edge
    ├── git_hygiene.sh    # push gate (REAL vs PLACEHOLDER classifier)
    ├── browser.sh        # ONE browser decision: obscura first, chromium fallback
    ├── fetch_browser.sh  # ONE writer for engine arrival (pinned tag + sha256)
    ├── route_inspector.py # READ-ONLY: which live group a message maps to
    ├── fetch_python.sh   # ONE writer for a pinned portable CPython (in-repo)
    ├── openjarvis.sh     # OpenJarvis provider status (MyClaude is its endpoint)
    ├── openjarvis_run.sh # ONE writer for OpenJarvis config + the edge wiring
    ├── fetch_openjarvis.sh # ONE writer for OpenJarvis arrival (digest-verified)
    ├── nvidia_video.py   # Cosmos3-Nano client AND entitlement classifier
    ├── public_gate.py    # streams every git object; reports live creds in history
    ├── env_status.sh     # .env diagnosis without printing secrets
    └── vendor.sh, backup.sh, status.sh, mem_gate.sh, …
```

---

## Security
| Layer | Implementation |
|---|---|
| systemd | `NoNewPrivileges=true`, `PrivateTmp=true`, `ProtectSystem=full`, `ProtectHome=read-only`, `ReadWritePaths=<repo>` (why `guard.log` at repo root is writable), `ProtectKernelTunables=yes`, `ProtectKernelModules=yes` |
| nginx | Security headers; the edge is an **allowlist** — only `/v1*` and `/health/*` are proxied, everything else returns 404 (admin UI, `/openapi.json`, `/redoc`, `/swagger`, `/metrics` included); SSE unbuffered |
| Rate limiting | Per-API-key 30 r/m via one `limit_req` zone on the `x-api-key`/`Authorization` map |
| File permissions | `.env` = 600, install directory = 750, owned by the service user |
| Key handling | Hidden input (`read -rs`), never in argv, stdout or shell history; `.env` created 0600 before any content; backups outside the repo; live keys never overwritten |
| Memory recall | Refuses credential-shaped and imperative content at write, redacts at read, stores outside git |
| TLS | TLS 1.2/1.3, modern ciphers, HSTS, OCSP stapling via `--https --domain`. **REFUSED**: `--https` exits 2 before any write while the edge binds loopback |
| Secrets | API keys never logged; master key auto-generated; `.env` protected |

---

## Performance
| Metric | Value |
|---|---|
| Startup | 7–17 s to LiteLLM readiness (measured across restarts); dependency install excluded |
| Guard queue cap | 14 in-flight per alias (`MAX_INFLIGHT`) |
| Max hold / sweeper | 2400 s (a reclaim is leak evidence) |
| Per-key concurrency | 14 in-flight (`max_parallel_requests: 7` × 2 deployments per key) |
| Global concurrency | 84 in-flight at N=6 (`global_max_parallel_requests`, derived as 14N) |
| NVIDIA hard wall | 16 workers per key (`ResourceExhausted` if exceeded) |
| Health endpoints | nginx `/health` (200), LiteLLM `/health/liveliness` (200) |
| `/metrics` through the edge | **404** — the allowlist never proxies it. An earlier version of this table claimed 401; that was measured wrong |
| `/openapi.json` · `/ui/` · `/redoc` | 404 · 404 · 404 |

---

## FAQ

**Is MyClaude free?** Yes. Apache-2.0, free forever, no paid tier, no licence key,
no telemetry. You pay only NVIDIA for API usage and Anthropic for Claude Code itself.

**How many NVIDIA keys do I need?** **One.** Up to 16 are supported. The installer
asks and takes them one at a time with hidden input. See
[the table](#how-many-nvidia-keys-do-i-need) for what each count builds.

**Do I need an Anthropic API key or subscription?** MyClaude routes Claude Code's
requests to NVIDIA NIM instead of Anthropic's API, so inference is billed by NVIDIA
against your own keys. Install the Claude Code CLI from Anthropic; check Anthropic's
current terms for your usage.

**Does it work on Windows?** Not natively. Use WSL2 with Ubuntu.

**Does it work on macOS?** No. The installer targets the five Linux families above.

**Can I paste images into Claude Code?** The routing is deterministic — every
picker selection reaches a vision-capable pool first. **Whether an image is
answered depends on the provider.** Measured 2026-12-23: both vision models
returned the same `content safety screening is temporarily unavailable` 503
direct from NVIDIA, so images failed while text worked. `myclaude_doctor.sh`
section 5b distinguishes that outage from a routing defect.

**Why did I see a notice about auto-mode classifier charges?** This gateway
translates to NIM, which has no Anthropic reviewer, so the server-side checks cannot
reach the session. The wrapper now declares that on the gateway path, which removes
the notice. It does not make classification free, and the variable is documented as
temporary. The durable no-classifier path is `bypassPermissions` in an isolated environment.

**Is this affiliated with Anthropic or NVIDIA?** No. Independent project. Both names
are trademarks of their owners.

**Something broke during install.** Run `myclaude status` and
`myclaude logs -n 50 proxy`, then read [Troubleshooting](#troubleshooting). If you are
not comfortable debugging a systemd/nginx stack, see
[deployment help](#optional-hands-on-deployment-help-paid).

**Can I use this commercially?** Yes — Apache-2.0 permits it. Third-party checkouts
keep their own licences; read them before redistributing.

**I cannot afford the setup fee.** Reach out. Pay-what-you-can, or share the project
instead. The software is free either way.

## Contributing

Issues and pull requests are welcome. Keep changes scoped: one fix per commit, and
state the measurement that motivated it. `DECISIONS.md` is the format for anything
non-obvious. Run `myclaude verify` before `myclaude ship`.

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

## Credits and acknowledgments

MyClaude is glue. The capability comes from these projects and providers.

### Platforms and models
| Provider | What they supply |
|---|---|
| [NVIDIA](https://www.nvidia.com/) · [NVIDIA NIM](https://build.nvidia.com/) | The Nemotron 3 model series and the inference API this proxy routes to. **You bring your own keys.** |
| [Anthropic](https://www.anthropic.com/) · [Claude Code](https://claude.com/claude-code) | The Claude Code CLI and the Anthropic Messages wire format MyClaude translates. Not affiliated with or endorsed by Anthropic. |

### Core infrastructure
| Project | Role here | Licence |
|---|---|---|
| [LiteLLM](https://litellm.ai/) (BerriAI) | Proxy, router, fallbacks, Anthropic↔OpenAI translation | MIT |
| [nginx](https://nginx.org/) | Edge, rate limiting, SSE streaming, allowlist | BSD-2-Clause |
| [Python](https://www.python.org/) | Runtime, the concurrency guard, the clamp, memory recall | PSF |
| [systemd](https://systemd.io/) | Service supervision and hardening | LGPL-2.1+ |
| [bubblewrap](https://github.com/containers/bubblewrap) · [socat](http://www.dest-unreach.org/socat/) | Sandbox dependencies for Claude Code on Linux/WSL2 | LGPL / GPL |

### Registered third-party sources (`myclaude vendor`)

Every entry below is pinned by commit in `vendor.lock.json` — this table is
**generated from that file**, not typed. **Fetch is not enable**: these are
gitignored checkouts, never vendored into MyClaude's history, and each keeps its
own licence. `see upstream LICENSE` means GitHub's classifier did not match a
template — read the upstream LICENSE before enabling or redistributing. Note that
`smtg-ai/claude-squad` is **AGPL-3.0** and `trailofbits/skills` is **CC-BY-SA-4.0**: both are
copyleft, with terms that differ from MIT.

| Repository | Kind | Licence |
|---|---|---|
| [affaan-m/ECC](https://github.com/affaan-m/ECC) | skills | MIT |
| [AgriciDaniel/claude-seo](https://github.com/AgriciDaniel/claude-seo) | plugin | MIT |
| [anthropics/claude-plugins-official](https://github.com/anthropics/claude-plugins-official) | plugin | Apache-2.0 |
| [anthropics/rattle](https://github.com/anthropics/rattle) | source | Apache-2.0 |
| [anthropics/skills](https://github.com/anthropics/skills) | skills | see upstream LICENSE |
| [ccusage/ccusage](https://github.com/ccusage/ccusage) | cli | MIT |
| [ChromeDevTools/chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp) | mcp | Apache-2.0 |
| [ComposioHQ/awesome-claude-plugins](https://github.com/ComposioHQ/awesome-claude-plugins) | plugin | see upstream LICENSE |
| [davila7/claude-code-templates](https://github.com/davila7/claude-code-templates) | cli | MIT |
| [DietrichGebert/ponytail](https://github.com/DietrichGebert/ponytail) | skills | MIT |
| [github/spec-kit](https://github.com/github/spec-kit) | plugin | MIT |
| [google/elephant-goldfish-model](https://github.com/google/elephant-goldfish-model) | plugin | Apache-2.0 |
| [haydenschmitty/floorplan](https://github.com/haydenschmitty/floorplan) | skills | MIT |
| [JayPokale/Chisle](https://github.com/JayPokale/Chisle) | skills | MIT |
| [JuliusBrussee/caveman](https://github.com/JuliusBrussee/caveman) | skills | Apache-2.0 |
| [Manavarya09/design-extract](https://github.com/Manavarya09/design-extract) | skills | MIT |
| [mattpocock/skills](https://github.com/mattpocock/skills) | skills | MIT |
| [microsoft/playwright-mcp](https://github.com/microsoft/playwright-mcp) | mcp | Apache-2.0 |
| [multica-ai/andrej-karpathy-skills](https://github.com/multica-ai/andrej-karpathy-skills) | skills | see upstream LICENSE |
| [musistudio/claude-code-router](https://github.com/musistudio/claude-code-router) | cli | MIT |
| [nextlevelbuilder/ui-ux-pro-max-skill](https://github.com/nextlevelbuilder/ui-ux-pro-max-skill) | skills | MIT |
| [nizos/tdd-guard](https://github.com/nizos/tdd-guard) | plugin | MIT |
| [nyldn/claude-octopus](https://github.com/nyldn/claude-octopus) | plugin | MIT |
| [obra/superpowers](https://github.com/obra/superpowers) | plugin | MIT |
| [oraios/serena](https://github.com/oraios/serena) | mcp | see upstream LICENSE |
| [paperclipai/paperclip](https://github.com/paperclipai/paperclip) | source | MIT |
| [rtk-ai/rtk](https://github.com/rtk-ai/rtk) | cli | Apache-2.0 |
| [smtg-ai/claude-squad](https://github.com/smtg-ai/claude-squad) | cli | AGPL-3.0 |
| [thedotmack/claude-mem](https://github.com/thedotmack/claude-mem) | plugin | Apache-2.0 |
| [trailofbits/skills](https://github.com/trailofbits/skills) | skills | CC-BY-SA-4.0 |
| [upstash/context7](https://github.com/upstash/context7) | mcp | MIT |
| [wshobson/agents](https://github.com/wshobson/agents) | skills | MIT |
| [Yeachan-Heo/oh-my-claudecode](https://github.com/Yeachan-Heo/oh-my-claudecode) | plugin | MIT |

### Also bundled or referenced

- **Hallmark** — design skill, pinned by `extras.lock.json`
- **REA** — reverse-engineering CLI, pinned by `extras.lock.json`
- **GitHub MCP server** — vendored under MIT; see `github-mcp.lock.json`
- **Paperclip** (`paperclipai/paperclip`, MIT) — source only; MyClaude does not run it

### The people

Everyone who filed an issue, tested an install on a distribution I do not run, or
reported a measurement that contradicted my assumption. Several entries in
`DECISIONS.md` exist because someone proved me wrong. Thank you.

**Trademarks:** Claude and Claude Code are trademarks of Anthropic. NVIDIA and
Nemotron are trademarks of NVIDIA Corporation. MyClaude is an independent project
and is not affiliated with, endorsed by, or sponsored by either.

## Support

1. Check [Troubleshooting](#troubleshooting).
2. Existing issues: https://github.com/sid200ok/myclaude/issues
3. New issue with reproduction steps if nothing matches.
