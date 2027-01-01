#!/usr/bin/env python3
"""
MyClaude Safe Reload  (v2.1 -- honest semantics, replaces the SIGHUP design)
===========================================================================
v2.1 (HR-8): the daemon reads the source-hash baseline from DISK on every
 decision, so myclaude.sh's post-start re-baseline (HR-7b) is honored across
 processes; the startup baseline is persisted. No SIGHUP is ever sent.
MEASURED FACT (2026-12-31, this repo): LiteLLM/uvicorn do NOT handle SIGHUP.
`systemctl reload myclaude` (ExecReload=/bin/kill -HUP $MAINPID) KILLED the
proxy twice (MainPID code=killed signal=HUP at 02:29:20 and 02:31:53), and
systemd treats a HUP death as a CLEAN exit, so Restart=on-failure did NOT
bring it back. The old "zero-downtime hot reload" was a service killer.

What this tool actually does now (safe reload):
  1. validate   -- build_config.sh --check, module syntax/import, .env
  2. snapshot   -- config.yaml + .config_sha (for real rollback)
  3. rebuild    -- ./build_config.sh
  4. restart    -- sudo -n systemctl restart myclaude.service (SAME port,
                   nginx untouched, published coordinates unchanged)
  5. health     -- poll backend /health/liveliness until 200 (early-bail on
                   unit 'failed'), then verify the PROXIED edge path
  6. witness    -- compare guard.log caps vs the unit's drop-in env (warn)
  7. rollback   -- on post-apply failure restore the snapshot and restart

Honest contract: a restart interrupts in-flight requests for ~5-10s. TRUE
zero-downtime for model-list changes is Phase 2 (LiteLLM admin API
/model/new + /model/{id}/update); code/env changes need blue/green.

Design rules kept from the old file: secret hygiene (never log values),
single failure accounting, no in-process importlib.reload of live modules
(the CLI is a DIFFERENT process than the proxy -- reloading here never
affected the service, it only polluted guard.log with fake load lines).
"""
from __future__ import annotations

import argparse
import asyncio
import fcntl
import hashlib
import json
import logging
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Set, Tuple
from urllib.request import build_opener, ProxyHandler

REPO_DIR = Path(__file__).resolve().parent.parent
UNIT = "myclaude.service"
WATCHER_UNIT = "myclaude-hot-reload.service"
SYSTEMCTL = shutil.which("systemctl") or "/usr/bin/systemctl"
GUARD_LOG_ENVS = ("MYCLAUDE_GUARD_LOG", "GUARD_LOG")
PLACEHOLDER_HINTS = ("placeholder", "your-key", "your_key", "changeme")

logger = logging.getLogger("myclaude.hot_reload")
_NO_PROXY = build_opener(ProxyHandler({}))

try:
    from watchdog.observers import Observer
    from watchdog.observers.polling import PollingObserver
    from watchdog.events import FileSystemEventHandler
    HAVE_WATCHDOG = True
except ImportError:
    HAVE_WATCHDOG = False
    FileSystemEventHandler = object


# ---------------------------------------------------------------- helpers
def _run(cmd: List[str], timeout: float, cwd: Path,
         env: Optional[dict] = None) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, cwd=str(cwd), env=env, capture_output=True,
                          text=True, timeout=timeout)


def _tail(s: str, n: int = 400) -> str:
    s = (s or "").strip()
    return s[-n:]


def _systemctl_show(unit: str, props: List[str]) -> Dict[str, str]:
    """Unprivileged read of unit properties."""
    cmd = [SYSTEMCTL, "show", unit]
    for p in props:
        cmd += ["-p", p]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        out: Dict[str, str] = {}
        for line in r.stdout.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                out[k] = v
        return out
    except Exception:
        return {}


def _sudo_systemctl(args: List[str], timeout: float = 60.0) -> None:
    cmd = ["sudo", "-n", SYSTEMCTL] + args
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(
            f"'sudo -n systemctl {' '.join(args)}' failed: {_tail(r.stderr)} | "
            "fix: run 'sudo -v' first, or install utils/myclaude-hotreload.sudoers "
            "into /etc/sudoers.d/ (required for the unattended watcher daemon)")


def _http_200(url: str, timeout: float = 3.0) -> bool:
    try:
        with _NO_PROXY.open(url, timeout=timeout) as resp:
            return resp.getcode() == 200
    except Exception:
        return False


def parse_env_file(path: Path) -> Dict[str, str]:
    """Line-based .env parser (same shape as myclaude.sh load_env).
    Comments and empty values are NOT keys; matched quote pairs are unwrapped."""
    out: Dict[str, str] = {}
    if not path.exists():
        return out
    raw = path.read_bytes().decode("utf-8-sig", "replace")
    raw = raw.replace("\r\n", "\n").replace("\r", "\n")
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        k, v = line.split("=", 1)
        k, v = k.strip(), v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
            out[k] = v
    return out


def derive_nvidia_keys(env: Dict[str, str]) -> List[str]:
    """D-132: N is DERIVED and CONTIGUOUS (1..N), never hardcoded to 6."""
    keys: List[str] = []
    i = 1
    while True:
        v = env.get(f"NVIDIA_API_KEY_{i}", "")
        if not v:
            break
        keys.append(v)
        i += 1
    return keys


def _atomic_write(path: Path, text: str, mode: int = 0o600) -> None:
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=path.name + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


# ---------------------------------------------------------------- config/state
@dataclass
class ReloadConfig:
    debounce_ms: int = 500
    debounce_max_s: float = 5.0
    validation_timeout: float = 30.0
    build_timeout: float = 60.0
    reload_timeout: float = 90.0
    rollback_on_failure: bool = True


@dataclass
class ReloadState:
    last_good_config_sha: str = ""
    last_source_hash: str = ""
    last_reload_time: float = 0.0
    reload_count: int = 0
    failed_reloads: int = 0
    in_progress: bool = False
    last_error: Optional[str] = None

    @classmethod
    def load(cls, repo: Path) -> "ReloadState":
        p = repo / ".hot_reload_state.json"
        try:
            data = json.loads(p.read_text())
            return cls(**{k: data[k] for k in cls.__dataclass_fields__ if k in data})
        except Exception:
            return cls()

    def save(self, repo: Path) -> None:
        try:
            _atomic_write(repo / ".hot_reload_state.json", json.dumps(asdict(self), indent=2))
        except Exception as e:
            logger.warning("could not persist reload state: %s", e)


# ---------------------------------------------------------------- validator
class ConfigValidator:
    @staticmethod
    def validate_build(repo: Path, timeout: float) -> Tuple[bool, str]:
        try:
            r = _run(["./build_config.sh", "--check"], timeout, repo)
            if r.returncode == 0:
                return True, "build_config.sh --check passed"
            return False, f"build_config.sh --check failed: {_tail(r.stderr or r.stdout)}"
        except subprocess.TimeoutExpired:
            return False, "build_config.sh --check timed out"
        except Exception as e:
            return False, f"validation error: {e}"

    @staticmethod
    def validate_module(repo: Path, name: str, timeout: float = 20.0) -> Tuple[bool, str]:
        path = repo / f"{name}.py"
        if not path.exists():
            return False, f"{name}.py not found"
        env = dict(os.environ)
        for var in GUARD_LOG_ENVS:
            env[var] = os.devnull
        try:
            r = _run([sys.executable, "-m", "py_compile", str(path)], timeout, repo, env)
            if r.returncode != 0:
                return False, f"syntax error: {_tail(r.stderr)}"
            r = _run([sys.executable, "-c",
                      "import importlib, sys; importlib.import_module(sys.argv[1])", name],
                     timeout, repo, env)
            if r.returncode != 0:
                return False, f"import error: {_tail(r.stderr)}"
            return True, f"{name}.py OK"
        except subprocess.TimeoutExpired:
            return False, f"{name}.py validation timed out"
        except Exception as e:
            return False, f"validation error: {e}"

    @staticmethod
    def validate_env(repo: Path) -> Tuple[bool, str]:
        path = repo / ".env"
        if not path.exists():
            return False, ".env not found"
        env = parse_env_file(path)
        keys = derive_nvidia_keys(env)
        if not keys:
            return False, "NVIDIA_API_KEY_1 missing or empty (contiguous 1..N required)"
        idxs = sorted(int(m.group(1)) for k in env
                      if (m := re.fullmatch(r"NVIDIA_API_KEY_(\d+)", k)))
        if idxs != list(range(1, len(keys) + 1)):
            return False, f"non-contiguous NVIDIA key slots: {idxs}"
        master = env.get("LITELLM_MASTER_KEY", "")
        if not master:
            return False, "LITELLM_MASTER_KEY missing or empty"
        for k, v in env.items():
            if k.startswith("NVIDIA_API_KEY_") or k == "LITELLM_MASTER_KEY":
                if any(h in v.lower() for h in PLACEHOLDER_HINTS):
                    return False, f"{k} looks like a placeholder value"
        return True, f".env OK ({len(keys)} NVIDIA keys + master)"

    @classmethod
    def validate_all(cls, repo: Path, cfg: ReloadConfig) -> Tuple[bool, List[str]]:
        errors: List[str] = []
        ok, msg = cls.validate_build(repo, cfg.validation_timeout)
        if not ok:
            errors.append(f"config: {msg}")
        for mod in ("concurrency_guard", "reasoning_clamp"):
            ok, msg = cls.validate_module(repo, mod)
            if not ok:
                errors.append(f"{mod}: {msg}")
        ok, msg = cls.validate_env(repo)
        if not ok:
            errors.append(f".env: {msg}")
        return not errors, errors


# ---------------------------------------------------------------- keys
class KeyManager:
    """Live .env key pool. Parse-then-swap; atomic 0600 writes; backups are
    COPIES (the old rotate_keys MOVED .env away, then read a missing file and
    wrote an EMPTY .env -- losing LITELLM_MASTER_KEY and every other variable
    while reporting success)."""

    def __init__(self, env_path: Path):
        self.env_path = Path(env_path)
        self._keys: Dict[str, str] = {}
        self.reload()

    def reload(self) -> Tuple[bool, str]:
        try:
            new = parse_env_file(self.env_path)
            self._keys = {k: v for k, v in new.items()
                          if k.startswith("NVIDIA_API_KEY_") or k == "LITELLM_MASTER_KEY"}
            return True, f"loaded {len(self._keys)} key entries"
        except Exception as e:
            return False, f"key reload failed (previous pool kept): {e}"

    def get_nvidia_keys(self) -> List[str]:
        return derive_nvidia_keys(self._keys)

    def get_master_key(self) -> Optional[str]:
        return self._keys.get("LITELLM_MASTER_KEY")

    def _backup(self) -> None:
        if not self.env_path.exists():
            return
        bak = self.env_path.with_name(f"{self.env_path.name}.bak.{int(time.time())}")
        shutil.copy2(self.env_path, bak)
        os.chmod(bak, 0o600)
        baks = sorted(self.env_path.parent.glob(self.env_path.name + ".bak.*"))
        for old in baks[:-3]:
            try:
                old.unlink()
            except OSError:
                pass

    def _write(self, lines: List[str]) -> None:
        self._backup()
        _atomic_write(self.env_path, "\n".join(lines) + "\n", 0o600)
        self.reload()

    def update_key(self, name: str, value: str) -> Tuple[bool, str]:
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
            return False, "invalid key name"
        if any(c in value for c in '\r\n\x00"\\') or not value:
            return False, "value must be non-empty and contain no quotes/backslash/newlines"
        try:
            lines = self.env_path.read_text().splitlines() if self.env_path.exists() else []
            pat = re.compile(rf"^\s*(export\s+)?{re.escape(name)}=")
            found = False
            out = []
            for line in lines:
                if pat.match(line):
                    out.append(f'{name}="{value}"')
                    found = True
                else:
                    out.append(line)
            if not found:
                out.append(f'{name}="{value}"')
            self._write(out)
            return True, f"updated {name}"
        except Exception as e:
            return False, f"update failed: {e}"

    def rotate_keys(self, new_keys: List[str]) -> Tuple[bool, str]:
        if not new_keys or any((not k) or any(c in k for c in '\r\n\x00"\\') for k in new_keys):
            return False, "keys must be non-empty, no quotes/backslash/newlines"
        try:
            current = self.get_nvidia_keys()
            n = len(current) if current else len(new_keys)
            if len(new_keys) != n:
                return False, f"provide exactly {n} keys (current contiguous pool size)"
            lines = self.env_path.read_text().splitlines() if self.env_path.exists() else []
            out, idx, seen = [], 0, set()
            for line in lines:
                m = re.match(r"^\s*(export\s+)?NVIDIA_API_KEY_(\d+)=", line)
                if m and idx < n:
                    slot = idx + 1
                    out.append(f'NVIDIA_API_KEY_{slot}="{new_keys[idx]}"')
                    seen.add(slot)
                    idx += 1
                else:
                    out.append(line)
            for slot in range(1, n + 1):
                if slot not in seen:
                    out.append(f'NVIDIA_API_KEY_{slot}="{new_keys[slot - 1]}"')
            self._write(out)
            return True, f"rotated {n} NVIDIA keys (all other .env entries preserved)"
        except Exception as e:
            return False, f"rotation failed: {e}"


# ---------------------------------------------------------------- reloader
class SafeReloader:
    def __init__(self, repo: Path, cfg: Optional[ReloadConfig] = None):
        self.repo = Path(repo)
        self.cfg = cfg or ReloadConfig()
        self.state = ReloadState.load(self.repo)
        self.state.in_progress = False
        self._lock: Optional[asyncio.Lock] = None

    def source_files(self) -> List[Path]:
        files = [self.repo / "config_base.yaml", self.repo / "ocr.lock.json", self.repo / ".env"]
        models = self.repo / "models"
        if models.is_dir():
            files += sorted(p for p in models.rglob("*") if p.suffix in (".yaml", ".yml"))
        return [p for p in files if p.is_file()]

    def source_hash(self) -> str:
        h = hashlib.sha256()
        for p in sorted(self.source_files()):
            h.update(str(p.relative_to(self.repo)).encode())
            h.update(p.read_bytes())
        return h.hexdigest()

    def _ensure_lock(self) -> None:
        if self._lock is None:
            self._lock = asyncio.Lock()

    def status(self) -> Dict[str, Any]:
        show = _systemctl_show(UNIT, ["LoadState", "ActiveState", "SubState", "MainPID",
                                      "ExecMainStartTimestamp", "Environment"])
        unit_env: Dict[str, str] = {}
        for tok in shlex.split(show.get("Environment", "")):
            if "=" in tok:
                k, v = tok.split("=", 1)
                if k.startswith("MYCLAUDE_"):
                    unit_env[k] = v
        bp = (self.repo / ".litellm_port").read_text().strip() if (self.repo / ".litellm_port").exists() else ""
        ep = (self.repo / ".nginx_port").read_text().strip() if (self.repo / ".nginx_port").exists() else ""
        backend_ok = _http_200(f"http://127.0.0.1:{bp}/health/liveliness") if bp else False
        edge_ok = _http_200(f"http://127.0.0.1:{ep}/health/liveliness") if ep else False
        guard_line, agree = "", None
        glog = self.repo / "guard.log"
        if glog.exists():
            lines = [l for l in glog.read_text(errors="replace").splitlines() if "module loaded" in l]
            if lines:
                guard_line = lines[-1]
                m = re.search(r"cap=(\d+) acquire_timeout=(\d+)s max_hold=(\d+)s", guard_line)
                if m and unit_env:
                    agree = (int(m.group(1)) == int(unit_env.get("MYCLAUDE_MAX_INFLIGHT", "-1"))
                             and int(m.group(2)) == int(unit_env.get("MYCLAUDE_ACQUIRE_TIMEOUT", "-1"))
                             and int(m.group(3)) == int(unit_env.get("MYCLAUDE_MAX_HOLD", "-1")))
        watcher = _systemctl_show(WATCHER_UNIT, ["LoadState", "ActiveState"])
        return {
            "unit": {"name": UNIT, **show, "guard_env": unit_env},
            "ports": {"backend": bp or None, "edge": ep or None},
            "health": {"backend_liveliness": backend_ok, "edge_proxied_liveliness": edge_ok},
            "guard": {"last_module_loaded_line": guard_line or None,
                      "caps_match_unit_env": agree},
            "watcher": watcher,
            "reload_state": asdict(self.state),
        }

    async def reload(self, reason: str) -> Tuple[bool, str]:
        self._ensure_lock()
        assert self._lock is not None
        async with self._lock:
            if self.state.in_progress:
                return False, "reload already in progress"
            lock_fd = os.open(str(self.repo / ".hot_reload.lock"), os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                os.close(lock_fd)
                return False, "another process is reloading (flock busy)"
            self.state.in_progress = True
            start = time.time()
            warnings: List[str] = []
            snapshot: Optional[Tuple[bytes, Optional[bytes]]] = None
            applied = False
            port = ""
            try:
                active = await asyncio.to_thread(
                    lambda: _systemctl_show(UNIT, ["ActiveState"]).get("ActiveState"))
                if active != "active":
                    return False, (f"{UNIT} is '{active}'. A reload cannot start a stopped stack; "
                                   "run: myclaude start")
                await asyncio.to_thread(_sudo_systemctl, ["show", UNIT, "-p", "ActiveState", "--value"])

                logger.info("phase 1/5: validate (%s)", reason)
                ok, errors = await asyncio.to_thread(ConfigValidator.validate_all, self.repo, self.cfg)
                if not ok:
                    raise ValueError(f"validation failed: {errors}")

                cfg_p, sha_p = self.repo / "config.yaml", self.repo / ".config_sha"
                snapshot = (cfg_p.read_bytes(), sha_p.read_bytes() if sha_p.exists() else None)
                bp_file = self.repo / ".litellm_port"
                port = bp_file.read_text().strip() if bp_file.exists() else ""
                if not port:
                    raise RuntimeError(".litellm_port not published; run: myclaude start")

                logger.info("phase 2/5: rebuild config.yaml")
                r = await asyncio.to_thread(_run, ["./build_config.sh"], self.cfg.build_timeout, self.repo)
                if r.returncode != 0:
                    raise RuntimeError(f"build_config.sh failed: {_tail(r.stderr or r.stdout)}")
                applied = True

                logger.info("phase 3/5: controlled restart of %s", UNIT)
                try:
                    await asyncio.to_thread(_sudo_systemctl, ["reset-failed", UNIT])
                except Exception:
                    pass
                await asyncio.to_thread(_sudo_systemctl, ["restart", UNIT], 90.0)

                logger.info("phase 4/5: backend health gate")
                healthy = False
                for _ in range(int(self.cfg.reload_timeout)):
                    st = await asyncio.to_thread(
                        lambda: _systemctl_show(UNIT, ["ActiveState"]).get("ActiveState"))
                    if st == "failed":
                        raise RuntimeError(f"{UNIT} entered 'failed' after restart")
                    if await asyncio.to_thread(_http_200, f"http://127.0.0.1:{port}/health/liveliness"):
                        healthy = True
                        break
                    await asyncio.sleep(1)
                if not healthy:
                    raise RuntimeError(f"backend not healthy within {self.cfg.reload_timeout:.0f}s")

                ep_file = self.repo / ".nginx_port"
                if ep_file.exists():
                    ep = ep_file.read_text().strip()
                    if not await asyncio.to_thread(_http_200, f"http://127.0.0.1:{ep}/health/liveliness"):
                        warnings.append("edge /health/liveliness (proxied) did not return 200")
                else:
                    warnings.append(".nginx_port not published; edge not verified")
                st = await asyncio.to_thread(self.status)
                if st["guard"]["caps_match_unit_env"] is False:
                    warnings.append("guard.log caps disagree with unit env (check drop-in provenance)")

                self.state.last_good_config_sha = hashlib.sha256(cfg_p.read_bytes()).hexdigest()
                self.state.last_source_hash = self.source_hash()
                self.state.last_reload_time = time.time()
                self.state.reload_count += 1
                self.state.last_error = None
                self.state.save(self.repo)
                msg = f"safe reload completed in {time.time() - start:.1f}s"
                if warnings:
                    msg += " | warnings: " + "; ".join(warnings)
                logger.info(msg)
                return True, msg
            except Exception as e:
                self.state.failed_reloads += 1
                self.state.last_error = str(e)
                self.state.save(self.repo)
                logger.error("safe reload FAILED: %s", e)
                if applied and snapshot and self.cfg.rollback_on_failure:
                    logger.warning("rolling back: restoring previous config.yaml and restarting")
                    try:
                        cfg_p, sha_p = self.repo / "config.yaml", self.repo / ".config_sha"
                        _atomic_write(cfg_p, snapshot[0].decode(), 0o644)
                        if snapshot[1] is not None:
                            _atomic_write(sha_p, snapshot[1].decode(), 0o644)
                        await asyncio.to_thread(_sudo_systemctl, ["restart", UNIT], 90.0)
                        for _ in range(30):
                            if await asyncio.to_thread(_http_200, f"http://127.0.0.1:{port}/health/liveliness"):
                                logger.warning("rollback OK: previous config is serving")
                                break
                            await asyncio.sleep(1)
                        else:
                            logger.error("rollback restart did not become healthy; run: myclaude start")
                    except Exception as re_:
                        logger.error("rollback failed: %s -- run: myclaude start", re_)
                return False, str(e)
            finally:
                self.state.in_progress = False
                try:
                    fcntl.flock(lock_fd, fcntl.LOCK_UN)
                finally:
                    os.close(lock_fd)


# ---------------------------------------------------------------- watcher (daemon)
class _SourceHandler(FileSystemEventHandler):
    """Debounced source-file events. Honors debounce_ms AND caps total delay.
    Excludes GENERATED artifacts (config.yaml) so rebuilds cannot retrigger us."""
    WATCH_SUFFIX = {".yaml", ".yml", ".json"}
    EXCLUDE_NAMES = {"config.yaml", ".hot_reload_state.json"}

    def __init__(self, callback: Callable[[Set[Path]], None], debounce_ms: int, max_s: float):
        self.callback = callback
        self.debounce_s = debounce_ms / 1000.0
        self.max_s = max_s
        self._pending: Set[Path] = set()
        self._first = 0.0
        self._timer: Optional[threading.Timer] = None
        self._lock = threading.Lock()

    def _wanted(self, p: Path) -> bool:
        name = p.name
        if name in self.EXCLUDE_NAMES or name.startswith(".env.bak") or ".bak." in name:
            return False
        if name.endswith((".tmp", ".swp", ".swx", "~")):
            return False
        return p.suffix in self.WATCH_SUFFIX or name == ".env"

    def _add(self, raw: str) -> None:
        p = Path(raw)
        if not self._wanted(p):
            return
        with self._lock:
            if not self._pending:
                self._first = time.time()
            self._pending.add(p.resolve())
            if self._timer:
                self._timer.cancel()
            delay = min(self.debounce_s, max(0.0, self._first + self.max_s - time.time()))
            if delay <= 0:
                self._fire_locked()
            else:
                self._timer = threading.Timer(delay, self._fire)
                self._timer.daemon = True
                self._timer.start()

    def on_modified(self, event):
        if not event.is_directory:
            self._add(event.src_path)

    def on_created(self, event):
        if not event.is_directory:
            self._add(event.src_path)

    def on_moved(self, event):
        if not event.is_directory:
            self._add(event.dest_path)

    def _fire(self):
        with self._lock:
            self._fire_locked()

    def _fire_locked(self):
        if not self._pending:
            return
        batch, self._pending = self._pending, set()
        self._first = 0.0
        try:
            self.callback(batch)
        except Exception as e:
            logger.error("watcher callback error: %s", e)


class SourceWatcher:
    """inotify observer with a REAL polling fallback. Each dir scheduled ONCE."""

    def __init__(self, repo: Path, cfg: ReloadConfig, callback: Callable[[Set[Path]], None]):
        self.repo = repo
        self.handler = _SourceHandler(callback, cfg.debounce_ms, cfg.debounce_max_s)
        self.observer = Observer()
        self.mode = "inotify"

    def _dirs(self) -> Dict[str, bool]:
        dirs = {str(self.repo): False}
        models = self.repo / "models"
        if models.is_dir():
            dirs[str(models)] = True
        return dirs

    def start(self):
        dirs = self._dirs()
        for d, rec in dirs.items():
            self.observer.schedule(self.handler, d, recursive=rec)
        try:
            self.observer.start()
        except OSError:
            logger.warning("inotify unavailable; falling back to polling observer")
            self.observer = PollingObserver(timeout=2)
            self.mode = "polling"
            for d, rec in dirs.items():
                self.observer.schedule(self.handler, d, recursive=rec)
            self.observer.start()
        logger.info("source watcher started (%s) on %d dir(s)", self.mode, len(dirs))

    def stop(self):
        self.observer.stop()
        self.observer.join(timeout=5)
        logger.info("source watcher stopped")


class HotReloadService:
    def __init__(self, repo: Path, cfg: Optional[ReloadConfig] = None):
        self.repo = Path(repo)
        self.cfg = cfg or ReloadConfig()
        self.reloader = SafeReloader(self.repo, self.cfg)
        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._stop: Optional[asyncio.Event] = None
        self._last_attempt_hash = ""
        self._last_attempt_ts = 0.0
        self.watcher: Optional[SourceWatcher] = None

    def _disk_baseline(self) -> str:
        """HR-8 (v2.1): read the source-hash baseline from DISK on every
        decision. myclaude.sh v7.2 re-baselines .hot_reload_state.json after a
        manual start (HR-7b); v2.0 compared against the daemon's IN-MEMORY
        copy, which that external write never refreshed -- so the next
        unrelated file event could fire a redundant restart. Disk is the
        single source of truth shared by both processes."""
        try:
            data = json.loads((self.repo / ".hot_reload_state.json").read_text())
            return str(data.get("last_source_hash", ""))
        except Exception:
            return self.reloader.state.last_source_hash

    def _on_fs_event(self, paths: Set[Path]):
        # watchdog thread -> event loop thread (the ONLY safe bridge)
        if self._loop and self._stop and not self._stop.is_set():
            self._loop.call_soon_threadsafe(self._enqueue)

    def _enqueue(self):
        h = self.reloader.source_hash()
        if h == self._disk_baseline():
            logger.info("source change had no effective content change; skipping")
            return
        if h == self._last_attempt_hash and time.time() - self._last_attempt_ts < 30:
            logger.info("same failed content attempted <30s ago; backing off")
            return
        self._last_attempt_hash, self._last_attempt_ts = h, time.time()
        asyncio.create_task(self._reload_and_recheck())

    async def _reload_and_recheck(self):
        ok, msg = await self.reloader.reload("watcher")
        logger.info("watcher reload: ok=%s %s", ok, msg)
        # coalesce edits that landed DURING the reload (bounded single re-check)
        if self.reloader.source_hash() != self._disk_baseline():
            self._enqueue()

    async def run(self):
        if not HAVE_WATCHDOG:
            raise RuntimeError("watchdog is not installed in this interpreter; "
                               "run: venv/bin/pip install watchdog")
        self._loop = asyncio.get_running_loop()
        self._stop = asyncio.Event()
        # HR-8: PERSIST the startup baseline so disk and daemon agree from the
        # first event (changes made while the daemon was down are NOT replayed
        # as a surprise restart at boot; the operator's start already applied
        # the current sources).
        self.reloader.state.last_source_hash = self.reloader.source_hash()
        self.reloader.state.save(self.repo)
        self.watcher = SourceWatcher(self.repo, self.cfg, self._on_fs_event)
        for sig in (signal.SIGTERM, signal.SIGINT):
            self._loop.add_signal_handler(sig, self._stop.set)
        self._loop.add_signal_handler(signal.SIGHUP, self._enqueue)
        self.watcher.start()
        logger.info("hot-reload daemon ready (safe-reload semantics; no SIGHUP to LiteLLM)")
        try:
            await self._stop.wait()
        finally:
            self.watcher.stop()
            logger.info("hot-reload daemon stopped")


# ---------------------------------------------------------------- CLI
def main() -> int:
    parser = argparse.ArgumentParser(
        description="MyClaude safe reload (validate -> rebuild -> health-gated restart)")
    parser.add_argument("command", nargs="?", choices=["reload", "validate", "status", "daemon"])
    parser.add_argument("--repo-dir", default=".")
    parser.add_argument("--daemon", action="store_true")
    parser.add_argument("--status", action="store_true")
    parser.add_argument("--reload", action="store_true")
    parser.add_argument("--validate", action="store_true")
    args = parser.parse_args()

    repo = Path(args.repo_dir).resolve()
    os.chdir(repo)
    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s")
    cfg = ReloadConfig()
    reloader = SafeReloader(repo, cfg)

    cmd = args.command
    for flag in ("daemon", "status", "reload", "validate"):
        if getattr(args, flag):
            cmd = flag
    if not cmd:
        parser.print_help()
        return 0

    if cmd == "validate":
        ok, errors = ConfigValidator.validate_all(repo, cfg)
        if ok:
            print("OK: all validations passed")
            return 0
        print("FAIL: validation failed:")
        for e in errors:
            print(f"  - {e}")
        return 1

    if cmd == "status":
        print(json.dumps(reloader.status(), indent=2, default=str))
        return 0

    if cmd == "reload":
        ok, msg = asyncio.run(reloader.reload("manual"))
        print(("OK: " if ok else "FAIL: ") + msg)
        return 0 if ok else 1

    if cmd == "daemon":
        try:
            asyncio.run(HotReloadService(repo, cfg).run())
            return 0
        except RuntimeError as e:
            print(f"FAIL: {e}")
            return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
