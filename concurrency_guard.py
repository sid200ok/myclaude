"""
MyClaude per-API-key concurrency guard for LiteLLM - v2.9 (vision circuit).
===========================================================================
PRESERVED CONTRACTS (do not break; myclaude.sh / dropin / doctor grep these):
  * load line:  guard: module loaded cap=N acquire_timeout=Ns max_hold=Ns ...
  * armed line: guard: fifo queue armed (global=N, per-key=N, keys=N, max_waiters=N, ...)
  * sweeper:    guard: sweeper started (every Ns, force-release after Ns)
  * reclaim:    guard: SWEeper reclaiming leaked slot cid=... bucket=... held=...s
  * new bucket: guard: new key=<id> cap=N
  * stats:      guard: stats global=X/Y waiters=N held=N keys=...
  * queue full: guard: all keys saturated, queue full -> raising for rotation
  * callback registration MUST be concurrency_guard.proxy_handler_instance
  * exactly ONE construction; state is module-level; ONE LiteLLM process.
  * BUG C: async_pre_call_hook NEVER mutates the outbound payload.
  * BUG D(ii): the router picks the upstream key AFTER async_pre_call_hook, so
    pre_call does ADMISSION ONLY; real key control lives in the deployment hook.

CAPACITY CONTRACT
  max_in_system = GLOBAL_CAP + QUEUE_CAPACITY
  Requests beyond that are REJECTED, not queued. MEASURED 2026-12-31 08:45:
  global=96, queue=32 => 128 admitted, 32 rejected out of a 160 burst. That was
  the guard enforcing correctly, NOT a defect; the probe's expectation was wrong.

v2.8 -> v2.9 (VF-1/2/3). MEASURED 2027-01-02 01:10: the paste path was DEAD
CODE. utils/vision_fallback.py v3.1 existed and its docstring claimed the guard
called it, but concurrency_guard.py v2.8 never referenced it: the live smoke
test died with "module 'g' has no attribute '_vf'". The block that ran it had
`set -uo pipefail` WITHOUT -e and no `|| exit 1` on that step, so it continued
and COMMITTED a message claiming v2.9 wiring that did not exist. Both the
wiring and a gate against that class of false provenance ship here.
  VF-1 LOAD THE DECISION LAYER BY PATH. utils/vision_fallback.py is a utility,
    not a package. importlib.util, fail open, stdlib only. NO network and NO
    DB read at import time -- both are lazy inside the module.
  VF-2 THE PASTE PATH. transform_request runs in the deployment hook BEFORE the
    clamp. When -- and ONLY when -- there is positive DOWN evidence (catalog DB,
    12h latch, or FORCE_LOCAL) it replaces base64/data-URL image blocks with a
    labelled local-OCR text block. Copy-on-write, no top-level keys added,
    capped images/bytes/seconds, fails open. Remote URL images are left for the
    provider (no in-path fetch: SSRF + latency). Kill: MYCLAUDE_VISION_FALLBACK=0.
  VF-3 LIVE FAILURES OPEN THE CIRCUIT, SCOPED TO VISION. note_failure is called
    from both failure hooks, but ONLY on vision evidence: a safety message, or
    an image-bearing request that returned 5xx. A capacity rejection
    (TimeoutError, or HTTP 429) has no >=500 status and MUST NOT latch -- the
    first draft latched on "has images" alone, which would have marked the
    provider DOWN every time an image request hit a full queue. Regression
    control asserted below and in the offline selftest.

Earlier hardening retained verbatim: HR-9/19/22/23/24/25/26/27/28.
"""
import asyncio
import logging
import os
import re
import sys
import time
from typing import Any, AsyncIterator, Dict, Optional, Tuple

# ---- tunables (override via .env / systemd Environment=) -------------------
MAX_INFLIGHT    = int(os.getenv("MYCLAUDE_MAX_INFLIGHT", "16"))
ACQUIRE_TIMEOUT = float(os.getenv("MYCLAUDE_ACQUIRE_TIMEOUT", "120"))
MAX_HOLD_SECS   = float(os.getenv("MYCLAUDE_MAX_HOLD", "1200"))
SWEEP_EVERY     = float(os.getenv("MYCLAUDE_SWEEP_EVERY", "30"))
# HR-25: 96 slots + 128 waiters = 224 in-system; 2 waves x 76.3s p95 < 258s.
QUEUE_CAPACITY  = int(os.getenv("MYCLAUDE_QUEUE_CAPACITY", "128"))
SPILLOVER       = os.getenv("MYCLAUDE_KEY_SPILLOVER", "1") not in ("0", "false", "no")
REJECT_HTTP     = os.getenv("MYCLAUDE_REJECT_HTTP_STATUS", "0") not in ("0", "false", "no")
_VERSION = "2.9-vision-circuit"

_HERE = os.path.dirname(os.path.abspath(__file__))
GUARD_LOG = os.getenv("MYCLAUDE_GUARD_LOG", os.path.join(_HERE, "guard.log"))

# HR-23: escape every C0 control (incl. NUL, LF, CR) and DEL. A line-oriented
# log that a gate greps must never carry a raw control byte.
_CTRL = re.compile(r"[\x00-\x1f\x7f]")


class _Sanitise(logging.Filter):
    def filter(self, record):
        try:
            msg = record.getMessage()
        except Exception:
            record.msg, record.args = "<unprintable log record>", ()
            return True
        clean = _CTRL.sub(lambda m: "\\x%02x" % ord(m.group()), msg)
        if clean != msg:
            record.msg, record.args = clean, ()
        return True


logger = logging.getLogger("myclaude.concurrency_guard")
if not logger.handlers:
    logger.setLevel(logging.INFO)
    logger.propagate = False
    _fmt = logging.Formatter("[guard] %(asctime)s %(levelname)s %(message)s", "%H:%M:%S")
    for _h in (logging.StreamHandler(sys.stderr),
               logging.FileHandler(GUARD_LOG, encoding="utf-8")):
        _h.setFormatter(_fmt)
        logger.addHandler(_h)
if not any(isinstance(f, _Sanitise) for f in logger.filters):
    logger.addFilter(_Sanitise())

try:
    from litellm.integrations.custom_logger import CustomLogger as _Base
    HAS_CUSTOM_LOGGER = True
except Exception:
    class _Base:
        def __init__(self, *a, **kw): pass
    HAS_CUSTOM_LOGGER = False

# ---- key maps (D-132: N is DERIVED and CONTIGUOUS, never hardcoded) --------
def _build_raw_map() -> Dict[str, str]:
    """raw nvapi value -> NVIDIA_API_KEY_n, from os.environ AND .env on disk.
    os.environ wins on conflict (BUG D(i): the unit Environment= carries no
    NVIDIA keys at import time)."""
    m: Dict[str, str] = {}
    names = [f"NVIDIA_API_KEY_{i}" for i in range(1, 33)]
    for n in names:
        v = os.getenv(n)
        if v:
            m[v.strip().strip('"').strip("'")] = n
    try:
        raw = open(os.path.join(_HERE, ".env"), "rb").read().decode("utf-8-sig", "replace")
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
            if re.fullmatch(r"NVIDIA_API_KEY_\d+", k) and v:
                m.setdefault(v, k)
    except OSError:
        pass
    return m

_RAW2ENV: Dict[str, str] = _build_raw_map()
_ENV2RAW: Dict[str, str] = {v: k for k, v in _RAW2ENV.items()}
_N_KEYS = 0
while f"NVIDIA_API_KEY_{_N_KEYS + 1}" in _ENV2RAW:
    _N_KEYS += 1
# HR-22: ZERO KEYS MUST STILL IMPORT (bare clone: build_config --check, doctor 3).
_KEY_IDS = [f"key{i}" for i in range(1, _N_KEYS + 1)]
_KEY2RAW: Dict[str, str] = {f"key{i}": _ENV2RAW[f"NVIDIA_API_KEY_{i}"]
                            for i in range(1, _N_KEYS + 1)}
GLOBAL_CAP = max(1, _N_KEYS) * MAX_INFLIGHT
MAX_IN_SYSTEM = GLOBAL_CAP + max(0, QUEUE_CAPACITY)

# ---- state (module-level: shared by every instance in THIS process) --------
_sems: Dict[str, asyncio.BoundedSemaphore] = {}
_inflight: Dict[str, int] = {}
_held: Dict[str, Tuple[str, float]] = {}
_key_held: Dict[str, str] = {}
_global_held: set = set()
_cid_by_task: Dict[int, str] = {}
_entered: set = set()
_lock = asyncio.Lock()
_global_sem: Optional[asyncio.BoundedSemaphore] = None
_sweeper_running = False
_logged_buckets: Dict[str, str] = {}
_deploy_calls: Dict[str, int] = {}
_key_health: Dict[str, bool] = {}
_key_last_failure: Dict[str, float] = {}
_waiting = 0                                      # HR-28 authoritative waiters
_peak_global = 0                                  # HR-24 lifetime high-water
_peak_key: Dict[str, int] = {}                    # HR-24 per-key high-water
_vf_transforms = 0                                # VF-2 lifetime count
_vf_latches = 0                                   # VF-3 lifetime count

logger.info(f"guard: module loaded cap={MAX_INFLIGHT} acquire_timeout={ACQUIRE_TIMEOUT:.0f}s "
            f"max_hold={MAX_HOLD_SECS:.0f}s base={'CustomLogger' if HAS_CUSTOM_LOGGER else 'shim'} "
            f"rawmap={len(_RAW2ENV)} log={GUARD_LOG} ver={_VERSION}")
logger.info(f"guard: fifo queue armed (global={GLOBAL_CAP}, per-key={MAX_INFLIGHT}, "
            f"keys={_N_KEYS}, max_waiters={QUEUE_CAPACITY}, spillover={int(SPILLOVER)}) "
            f"max_in_system={MAX_IN_SYSTEM} reject_http={int(REJECT_HTTP)}")
if _N_KEYS == 0:
    logger.error("guard: NO NVIDIA keys discovered (no .env beside the module and none "
                 "in the environment). Per-key control is DISABLED; the global ceiling "
                 "still bounds admission at %d. Expected only on a bare clone." % GLOBAL_CAP)
if not HAS_CUSTOM_LOGGER:
    logger.error("guard: SHIM BASE ACTIVE -- litellm CustomLogger not importable here; "
                 "the real proxy loader will reject a shim-derived instance. Run the "
                 "venv interpreter (venv/bin/litellm), not system python.")

# ---- helpers ---------------------------------------------------------------
def _capacity_reject(msg: str) -> BaseException:
    """HR-26: 429 + Retry-After when enabled and available, else TimeoutError.
    Never raises from here; the caller raises the returned object."""
    if REJECT_HTTP:
        try:
            from fastapi import HTTPException
            return HTTPException(status_code=429, detail=msg,
                                 headers={"Retry-After": "5"})
        except Exception:
            pass
    return asyncio.TimeoutError(msg)


def _resolve_bucket(data: Any) -> Tuple[str, str]:
    if not isinstance(data, dict):
        return "alias:unknown", "alias"
    lp = data.get("litellm_params")
    lp = lp if isinstance(lp, dict) else {}
    raw = lp.get("api_key") or data.get("api_key") or ""
    if isinstance(raw, str):
        raw = raw.strip()
        m = re.fullmatch(r"os\.environ/NVIDIA_API_KEY_(\d+)", raw)
        if m:
            return f"key{m.group(1)}", "placeholder"
        if raw in _RAW2ENV:
            return _RAW2ENV[raw].replace("NVIDIA_API_KEY_", "key"), "rawmap"
        if raw.startswith("nvapi-"):
            return "key-unknown", "raw-unmapped"
    model = data.get("model") or lp.get("model") or "unknown"
    return f"alias:{model}", "alias"

def _is_key_healthy(key_id: str) -> bool:
    if not _key_health.get(key_id, True):
        if time.time() - _key_last_failure.get(key_id, 0) > 30:
            _key_health[key_id] = True
            return True
        return False
    return True

def _mark_key_unhealthy(key_id: str) -> None:
    _key_health[key_id] = False
    _key_last_failure[key_id] = time.time()
    logger.warning(f"guard: key {key_id} marked unhealthy")

def _waiters(sem) -> int:
    w = getattr(sem, "_waiters", None)
    return len(w) if w else 0

async def _get_sem(key_id: str) -> asyncio.BoundedSemaphore:
    async with _lock:
        sem = _sems.get(key_id)
        if sem is None:
            # D-204: BOUNDED. A plain Semaphore let extra release() calls
            # inflate the cap silently toward NVIDIA's 16-worker wall.
            sem = asyncio.BoundedSemaphore(MAX_INFLIGHT)
            _sems[key_id] = sem
            _inflight[key_id] = 0
            logger.info(f"guard: new key={key_id} cap={MAX_INFLIGHT}")
        return sem

async def _get_global_sem() -> asyncio.BoundedSemaphore:
    global _global_sem
    async with _lock:
        if _global_sem is None:
            _global_sem = asyncio.BoundedSemaphore(GLOBAL_CAP)
        return _global_sem

def _pick_free_key(exclude: str) -> Optional[str]:
    for k in sorted(_KEY_IDS, key=lambda x: _inflight.get(x, 0)):
        if k == exclude or not _is_key_healthy(k):
            continue
        sem = _sems.get(k)
        if sem is None or not sem.locked():
            return k
    return None

def _ensure_sweeper() -> None:
    global _sweeper_running
    if _sweeper_running:
        return
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        return
    _sweeper_running = True
    asyncio.create_task(_sweeper())
    logger.info(f"guard: sweeper started (every {SWEEP_EVERY:.0f}s, "
                f"force-release after {MAX_HOLD_SECS:.0f}s)")

async def _sweeper() -> None:
    while True:
        try:
            await asyncio.sleep(SWEEP_EVERY)
            now = time.time()
            stale = [cid for cid, (_b, ts) in list(_held.items()) if now - ts > MAX_HOLD_SECS]
            for cid in stale:
                bucket, ts = _held[cid]
                logger.error(f"guard: SWEeper reclaiming leaked slot "
                             f"cid={cid} bucket={bucket} held={now - ts:.0f}s")
                _release(cid)
            # HR-19c proof of RELEASE + HR-24 lifetime peaks.
            _g = _global_sem
            logger.info("guard: stats global=%d/%d waiters=%d held=%d keys=%s "
                        "peak_global=%d peak_keys=%s"
                        % ((GLOBAL_CAP - _g._value) if _g else 0, GLOBAL_CAP,
                           _waiting, len(_held),
                           ",".join("%s:%d" % (k, _inflight.get(k, 0)) for k in _KEY_IDS),
                           _peak_global,
                           ",".join("%s:%d" % (k, _peak_key.get(k, 0)) for k in _KEY_IDS)))
        except asyncio.CancelledError:
            return
        except Exception as e:
            logger.error(f"guard: sweeper error (continuing): {e}")

def _release_key(cid: str) -> None:
    key = _key_held.pop(cid, None)
    if not key:
        return
    _inflight[key] = max(0, _inflight.get(key, 0) - 1)
    sem = _sems.get(key)
    if sem is not None:
        try:
            sem.release()
        except (ValueError, RuntimeError) as e:
            logger.error(f"guard: over-release bucket={key} cid={cid} ({e}); "
                         f"cap may be inflated -- investigate")

def _release(cid: Optional[str]) -> None:
    """Idempotent: pops once, frees per-key AND global. Safe from async/sync."""
    if not cid:
        return
    ent = _held.pop(cid, None)
    if ent is None:
        return
    for k, v in list(_cid_by_task.items()):
        if v == cid:
            del _cid_by_task[k]
    _entered.discard(cid)
    _deploy_calls.pop(cid, None)
    _release_key(cid)
    if cid in _global_held:
        _global_held.discard(cid)
        if _global_sem is not None:
            try:
                _global_sem.release()
            except (ValueError, RuntimeError) as e:
                logger.error(f"guard: global over-release cid={cid} ({e})")

def _cid_from(obj: Any) -> Optional[str]:
    if not isinstance(obj, dict):
        return None
    cid = obj.get("litellm_call_id") or obj.get("_mc_cid")
    if cid:
        return str(cid)
    task = asyncio.current_task()
    if task is not None:
        return _cid_by_task.get(id(task))
    return None

def _drift(data: Any, cache: Any, where: str) -> None:
    logger.error(f"guard: {where} got non-dict data (type={type(data).__name__}); "
                 f"cache type={type(cache).__name__}. LiteLLM signature drift -> guard "
                 f"INERT for this call. Do NOT ignore: the cap is not applied.")

# ---- callback surface ------------------------------------------------------
class ConcurrencyGuard(_Base):
    """Per-key queueing guard. Instantiated EXACTLY ONCE at module scope."""

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        try:
            super().__init__(*args, **kwargs)
        except TypeError:
            pass
        self.name = "myclaude_concurrency_guard"

    async def async_pre_call_deployment_hook(self, kwargs, call_type):
        """Sanctioned kwargs-mutation point. VF-2 vision transform, then the
        reasoning clamp, then the REAL per-key cap with spillover."""
        # VF-2 (v2.9): known-down provider vision -> replace image blocks with
        # labelled local-OCR text BEFORE the model (and the clamp) sees them.
        # Never probes in-path, adds no top-level keys, fails open.
        if _vf is not None and isinstance(kwargs, dict):
            try:
                # A4: OCR is a blocking subprocess (~1-3s). Running it inline
                # stalls the WHOLE event loop for every concurrent request.
                _r = await asyncio.to_thread(_vf.transform_request, kwargs)
                if isinstance(_r, dict) and _r.get("acted"):
                    global _vf_transforms
                    _vf_transforms += 1
            except Exception:
                pass
        if isinstance(kwargs, dict) and _rc is not None:
            try:
                _rc.apply(kwargs)
            except Exception:
                pass
        if not isinstance(kwargs, dict):
            return kwargs
        try:
            cid = _cid_from(kwargs)
            if cid is None or cid not in _held:
                t = asyncio.current_task()
                alt = _cid_by_task.get(id(t)) if t is not None else None
                if alt and alt in _held:
                    cid = alt
                else:
                    return kwargs
            key, method = _resolve_bucket(kwargs)
            if key not in _KEY_IDS:
                return kwargs
            _deploy_calls[cid] = _deploy_calls.get(cid, 0) + 1
            if _key_held.get(cid) == key:
                # HR-19a: repeat invocation, SAME key -> slot already held.
                return kwargs
            if cid in _key_held:
                _release_key(cid)
            sem = await _get_sem(key)
            if sem.locked():
                target = _pick_free_key(exclude=key) if SPILLOVER else None
                if target and target in _KEY2RAW:
                    lp = kwargs.get("litellm_params")
                    lp = dict(lp) if isinstance(lp, dict) else {}
                    lp["api_key"] = _KEY2RAW[target]
                    kwargs["litellm_params"] = lp
                    key, method = target, "spillover"
                    sem = await _get_sem(key)
                    logger.info(f"guard: spillover to {key}")
                try:
                    await asyncio.wait_for(sem.acquire(), timeout=ACQUIRE_TIMEOUT)
                except asyncio.TimeoutError:
                    logger.warning(f"guard: queue timeout after {ACQUIRE_TIMEOUT:.0f}s (key={key})")
                    raise
            else:
                await sem.acquire()
            _key_held[cid] = key
            _inflight[key] = _inflight.get(key, 0) + 1
            if _inflight[key] > _peak_key.get(key, 0):
                _peak_key[key] = _inflight[key]
            bucket, ts = _held[cid]
            _held[cid] = (key, ts)
            _logged_buckets[key] = method
            logger.info(f"guard: key={key} resolved via {method} "
                        f"call_type={call_type} cid={cid} busy={_inflight[key]} "
                        f"n={_deploy_calls.get(cid,1)}")
        except asyncio.TimeoutError:
            raise
        except Exception as e:
            if getattr(e, "status_code", None) is not None:
                raise
            logger.error(f"guard: deployment hook error (non-fatal): {e}")
        return kwargs

    async def async_pre_call_hook(self, user_api_key_dict=None, cache=None,
                                  data=None, call_type=None) -> Any:
        """ADMISSION ONLY (global FIFO semaphore). INVARIANT (BUG C): never
        write into `data`."""
        global _peak_global, _waiting
        try:
            if not isinstance(data, dict):
                _drift(data, cache, "async_pre_call_hook")
                return data
            _ensure_sweeper()
            task = asyncio.current_task()
            cid = str(data.get("litellm_call_id") or f"task{id(task):x}")
            if task is not None:
                _cid_by_task[id(task)] = cid
            # HR-9: admission is idempotent across retry/fallback re-entry.
            if cid in _global_held:
                return data
            gsem = await _get_global_sem()
            # HR-28: count waiters OURSELVES, before any await. _waiters(sem)
            # reads sem._waiters, but asyncio.wait_for runs acquire() in a
            # SEPARATE task, so under a simultaneous burst the deque is still
            # empty when the next arrival checks it -- the cap leaked and MORE
            # than QUEUE_CAPACITY requests queued. Reproduced: 20 arrivals at
            # global=12 queue=4 produced 0 rejections instead of 4.
            if gsem.locked():
                if QUEUE_CAPACITY <= 0 or _waiting >= QUEUE_CAPACITY:
                    logger.warning("guard: all keys saturated, queue full -> raising for rotation "
                                   f"(in_system_cap={MAX_IN_SYSTEM} waiters={_waiting})")
                    raise _capacity_reject("All keys saturated, queue full")
                _waiting += 1
                try:
                    await asyncio.wait_for(gsem.acquire(), timeout=ACQUIRE_TIMEOUT)
                except asyncio.TimeoutError:
                    if task is not None:
                        _cid_by_task.pop(id(task), None)
                    logger.warning(f"guard: queue timeout after {ACQUIRE_TIMEOUT:.0f}s")
                    raise
                finally:
                    _waiting -= 1
            else:
                await gsem.acquire()
            _global_held.add(cid)
            _held[cid] = ("global", time.time())
            busy = GLOBAL_CAP - gsem._value
            if busy > _peak_global:
                _peak_global = busy
            prov, _m = _resolve_bucket(data)
            logger.info(f"guard: admitted cid={cid} provisional={prov} "
                        f"global_in_use={busy}")
            if task is not None:
                def _backstop(t, _cid=cid):
                    try:
                        if not (t.cancelled() or t.exception() is not None):
                            return
                        if _cid in _held and _cid not in _entered:
                            logger.warning(f"guard: task-done backstop released cid={_cid} "
                                           f"(iterator never entered)")
                            _release(_cid)
                    except Exception as _e:
                        logger.error(f"guard: backstop error: {_e}")
                task.add_done_callback(_backstop)
        except asyncio.TimeoutError:
            raise
        except Exception as e:
            # HR-27: an intentional HTTP rejection must never be downgraded to
            # "non-fatal, request proceeds" -- that would be fail-open.
            if getattr(e, "status_code", None) is not None:
                raise
            logger.error(f"guard: pre_call error (non-fatal, request proceeds): {e}")
        return data

    async def async_post_call_success_hook(self, data=None, user_api_key_dict=None,
                                           response=None) -> Any:
        return response

    async def async_post_call_failure_hook(self, request_data=None,
                                           original_exception=None,
                                           user_api_key_dict=None,
                                           response=None, **kwargs: Any) -> None:
        try:
            cid = _cid_from(request_data)
            if cid:
                _release(cid)
                logger.warning(f"guard: post_call_failure released cid={cid} "
                               f"exc={type(original_exception).__name__}: "
                               f"{str(original_exception)[:140]}")
            # VF-3 (v2.9): latch ONLY on vision evidence. A capacity rejection
            # (TimeoutError / HTTP 429) on an image request is NOT provider
            # failure and must never mark vision DOWN.
            _vf_note(original_exception, request_data)
        except Exception as e:
            logger.error(f"guard: post_call_failure error: {e}")

    async def async_post_call_streaming_iterator_hook(self, user_api_key_dict=None,
                                                      response=None,
                                                      request_data=None,
                                                      **kwargs: Any) -> AsyncIterator[Any]:
        cid = _cid_from(request_data) if isinstance(request_data, dict) else None
        if not cid and isinstance(response, dict):
            cid = _cid_from(response)
        if cid:
            _entered.add(cid)
        try:
            if hasattr(response, "__aiter__"):
                async for chunk in response:
                    yield chunk
            elif hasattr(response, "__iter__"):
                for chunk in response:
                    yield chunk
            else:
                yield response
        finally:
            if cid:
                _release(cid)

    async def async_log_success_event(self, kwargs=None, response_obj=None,
                                      start_time=None, end_time=None) -> None:
        try:
            cid = _cid_from(kwargs)
            _release(cid)
            dt = (end_time - start_time).total_seconds() if (start_time and end_time) else 0.0
            if dt > 60:
                logger.info(f"guard: slow OK latency={dt:.1f}s cid={cid}")
        except Exception as e:
            logger.error(f"guard: success-release error: {e}")

    async def async_log_failure_event(self, kwargs=None, response_obj=None,
                                      start_time=None, end_time=None) -> None:
        try:
            cid = _cid_from(kwargs)
            if cid and cid in _key_held:
                body = str(getattr(response_obj, "body", response_obj))
                code = getattr(response_obj, "status_code", None)
                if code == 429 or "ResourceExhausted" in body or "429" in body:
                    _mark_key_unhealthy(_key_held[cid])
            _release(cid)
            dt = (end_time - start_time).total_seconds() if (start_time and end_time) else 0.0
            code = getattr(response_obj, "status_code", None)
            body = getattr(response_obj, "body", response_obj)
            logger.warning(f"guard: failure code={code} latency={dt:.2f}s :: {str(body)[:160]}")
            # VF-3 (v2.9): same vision-only scoping as the post-failure hook.
            _vf_note(response_obj if response_obj is not None else body, kwargs,
                     code=code, body=body)
        except Exception as e:
            logger.error(f"guard: failure-release error: {e}")

    def log_success_event(self, kwargs=None, response_obj=None,
                          start_time=None, end_time=None) -> None:
        try:
            _release(_cid_from(kwargs))
        except Exception as e:
            logger.error(f"guard: sync success-release error: {e}")

    def log_failure_event(self, kwargs=None, response_obj=None,
                          start_time=None, end_time=None) -> None:
        try:
            _release(_cid_from(kwargs))
        except Exception as e:
            logger.error(f"guard: sync failure-release error: {e}")

proxy_handler_instance = ConcurrencyGuard()

try:
    import reasoning_clamp as _rc
except Exception:
    _rc = None

# VF-1 (v2.9): load the vision DECISION layer by PATH (a utility, not a package).
# Fail open; stdlib only; NO network and NO DB read at import time.
try:
    import importlib.util as _ilu
    _vf_spec = _ilu.spec_from_file_location(
        "myclaude_vision_fallback", os.path.join(_HERE, "utils", "vision_fallback.py"))
    _vf = _ilu.module_from_spec(_vf_spec)
    _vf_spec.loader.exec_module(_vf)
except Exception:
    _vf = None


def _vf_has_images(obj) -> bool:
    """True when the payload carries an inline or URL image block."""
    try:
        for m in (obj or {}).get("messages") or []:
            c = m.get("content") if isinstance(m, dict) else None
            if isinstance(c, list):
                for b in c:
                    if isinstance(b, dict) and b.get("type") in ("image", "image_url"):
                        return True
    except Exception:
        pass
    return False


def _vf_note(exc_or_obj, payload, code=None, body=None) -> None:
    """VF-3: open the vision circuit ONLY on vision evidence.
    A safety message always counts. Otherwise an image-bearing request must
    have returned >=500. Capacity rejections (TimeoutError, 429) never latch."""
    global _vf_latches
    if _vf is None:
        return
    try:
        txt = str(body) if body is not None else str(exc_or_obj)
        sc = code if isinstance(code, int) else getattr(exc_or_obj, "status_code", None)
        safety = ("safety screening" in txt) or ("content safety" in txt)
        if safety or (_vf_has_images(payload) and isinstance(sc, int) and sc >= 500):
            rep = _vf.note_failure(sc, txt)
            if isinstance(rep, dict) and rep.get("latched"):
                _vf_latches += 1
                logger.warning("guard: vision circuit LATCHED (code=%s safety=%s)"
                               % (sc, safety))
    except Exception:
        pass


REQUIRED_HOOKS = (
    "async_pre_call_deployment_hook",
    "async_pre_call_hook",
    "async_post_call_success_hook",
    "async_post_call_failure_hook",
    "async_post_call_streaming_iterator_hook",
    "async_log_success_event",
    "async_log_failure_event",
    "log_success_event",
    "log_failure_event",
)

def hook_provenance() -> Dict[str, str]:
    out: Dict[str, str] = {}
    for h in REQUIRED_HOOKS:
        owner = None
        for k in type(proxy_handler_instance).__mro__:
            if k is object:
                continue
            if h in k.__dict__:
                owner = k.__name__
                break
        out[h] = owner or "MISSING"
    return out

def status() -> Dict[str, Any]:
    now = time.time()
    g = _global_sem
    return {
        "version": _VERSION,
        "base": "CustomLogger" if HAS_CUSTOM_LOGGER else "shim",
        "cap_per_bucket": MAX_INFLIGHT,
        "acquire_timeout_s": ACQUIRE_TIMEOUT,
        "max_hold_s": MAX_HOLD_SECS,
        "handlers": len(logger.handlers),
        "guard_log": GUARD_LOG,
        "raw_map_entries": len(_RAW2ENV),
        "instance": type(proxy_handler_instance).__name__,
        "hook_provenance": hook_provenance(),
        "buckets": {b: {"in_use": MAX_INFLIGHT - s._value, "free": s._value}
                    for b, s in _sems.items()},
        "entered_iterators": len(_entered),
        "task_hints": len(_cid_by_task),
        "held_slots": {cid: {"bucket": b, "age_s": round(now - ts, 1)}
                       for cid, (b, ts) in _held.items()},
        "resolution_methods": dict(_logged_buckets),
        "keys": _N_KEYS,
        "global_cap": GLOBAL_CAP,
        "global_in_use": (GLOBAL_CAP - g._value) if g else 0,
        "global_free": g._value if g else GLOBAL_CAP,
        "global_waiters": _waiting,
        "key_inflight": dict(_inflight),
        "spillover_enabled": SPILLOVER,
        "deploy_hook_calls": sum(_deploy_calls.values()),
        "queue_capacity": QUEUE_CAPACITY,
        "max_in_system": MAX_IN_SYSTEM,
        "peak_global": _peak_global,
        "peak_keys": dict(_peak_key),
        "reject_http": REJECT_HTTP,
        "vision_layer_loaded": _vf is not None,
        "vision_transforms": _vf_transforms,
        "vision_latches": _vf_latches,
    }
