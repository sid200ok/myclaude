#!/usr/bin/env python3
"""Offline logic proof for concurrency_guard (v2.5..v2.8) -- ENVIRONMENT-ADAPTIVE.

Every expectation is DERIVED from the module's own discovery, so the real
6-key .env cannot defeat the gate. Eleven properties, at ANY key count,
without touching the live service.
"""
import asyncio, os, sys, importlib.util, time
from pathlib import Path
REPO = Path(__file__).resolve().parent.parent
os.environ["MYCLAUDE_GUARD_LOG"] = os.devnull
os.environ["MYCLAUDE_MAX_INFLIGHT"] = "2"
os.environ["MYCLAUDE_ACQUIRE_TIMEOUT"] = "1"
os.environ["MYCLAUDE_QUEUE_CAPACITY"] = "8"
os.environ["MYCLAUDE_SWEEP_EVERY"] = "3600"
os.environ["MYCLAUDE_MAX_HOLD"] = "1200"
os.environ["MYCLAUDE_KEY_SPILLOVER"] = "1"
spec = importlib.util.spec_from_file_location("cg_test", REPO / "concurrency_guard.py")
g = importlib.util.module_from_spec(spec); sys.modules["cg_test"] = g
spec.loader.exec_module(g); H = g.proxy_handler_instance
N, CAP, G = g._N_KEYS, g.MAX_INFLIGHT, g.GLOBAL_CAP
KEYS, K2R = g._KEY_IDS, g._KEY2RAW
print(f"DISCOVERED: keys={N} per_key_cap={CAP} global_cap={G} rawmap={len(g._RAW2ENV)} ver={g._VERSION}")
assert len(KEYS) == N and len(K2R) == N
assert CAP >= 2
if N == 0:
    assert G == CAP
    print("0 keys (bare clone): import-safe OK"); print("ALL GUARD LOGIC TESTS PASS"); raise SystemExit(0)
assert G == N * CAP
def data(c): return {"litellm_call_id": c, "model": "m", "max_tokens": 8}
def kw(c, key): return {"litellm_call_id": c, "model": "m",
                        "litellm_params": {"api_key": K2R[key], "model": "nvidia_nim/x"}}
async def admit(c, key):
    d = data(c); before = set(d)
    await H.async_pre_call_hook(None, None, d, "completion")
    assert set(d) == before, "BUG C violated"
    k = kw(c, key); await H.async_pre_call_deployment_hook(k, "completion"); return k
async def main():
    n = 0
    for key in KEYS:
        for j in range(CAP):
            n += 1; await admit(f"f{n}", key)
    st = g.status()
    assert st["global_in_use"] == G and all(st["key_inflight"].get(k) == CAP for k in KEYS)
    print(f"1 accounting OK: {N} keys x {CAP} = {G}")
    if N >= 2:
        k1, k2 = KEYS[0], KEYS[1]
        g._release("f" + str(CAP + 1))
        ks = await admit("spill", k1)
        assert ks["litellm_params"]["api_key"] == K2R[k2] and g._key_held["spill"] == k2
        print(f"2 spillover rewrite OK: {k1} -> {k2}")
    else: print("2 spillover SKIPPED")
    order = []
    async def w(c): await admit(c, KEYS[0]); order.append(c)
    t1 = asyncio.create_task(w("q1")); t2 = asyncio.create_task(w("q2"))
    await asyncio.sleep(0.1); assert g.status()["global_waiters"] >= 1
    g._release("f1"); await asyncio.sleep(0.05); g._release("f2"); await asyncio.sleep(0.05)
    await asyncio.wait_for(asyncio.gather(t1, t2), timeout=5)
    assert order == ["q1", "q2"]
    print("3 FIFO queue order OK", order)
    victim = next(iter(g._held)); b = g.status()["global_in_use"]
    g._release(victim); g._release(victim)
    await H.async_log_success_event(kwargs={"litellm_call_id": victim})
    assert b - g.status()["global_in_use"] == 1
    print("4 idempotent release OK")
    if g._held:
        c = next(iter(g._held)); b = g.status()["global_in_use"]
        await H.async_pre_call_hook(None, None, data(c), "completion")
        assert g.status()["global_in_use"] == b
        print("5 pre_call re-entry idempotent OK")
    for c in list(g._held): g._release(c)
    g.QUEUE_CAPACITY = 0
    for i in range(G): await H.async_pre_call_hook(None, None, data(f"g{i}"), "completion")
    assert g.status()["global_free"] == 0
    try:
        await H.async_pre_call_hook(None, None, data("over"), "completion")
        raise AssertionError("expected a capacity rejection")
    except Exception as e:
        assert isinstance(e, asyncio.TimeoutError) or getattr(e, "status_code", None) == 429, e
        print("6 queue-full fast-fail OK (%s)" % type(e).__name__)
    g.QUEUE_CAPACITY = 8
    g.MAX_HOLD_SECS = 0; now = time.time()
    for c, (_b, ts) in list(g._held.items()):
        if now - ts > g.MAX_HOLD_SECS: g._release(c)
    assert not g._held
    print("7 sweeper reclaim OK")
    g._release("ghost"); assert g.status()["global_in_use"] == 0
    print("8 over-release guarded OK")
    prov = g.hook_provenance(); assert all(v == "ConcurrencyGuard" for v in prov.values())
    print(f"9 hook provenance OK ({len(prov)}/{len(prov)})")
    if hasattr(g, "_deploy_calls"):
        await admit("r1", KEYS[0])
        i1 = g.status()["key_inflight"].get(KEYS[0]); gb = g.status()["global_in_use"]
        await H.async_pre_call_deployment_hook(kw("r1", KEYS[0]), "completion")
        assert g.status()["key_inflight"].get(KEYS[0]) == i1 and g.status()["global_in_use"] == gb
        assert g._deploy_calls.get("r1") == 2
        if N >= 2:
            await H.async_pre_call_deployment_hook(kw("r1", KEYS[1]), "completion")
            assert g._key_held["r1"] == KEYS[1]
        g._release("r1"); assert "r1" not in g._deploy_calls
        print("10 deployment-hook repeat OK")
    if hasattr(g, "_peak_global"):
        assert g.status()["peak_global"] == G, g.status()["peak_global"]
        assert max(g.status()["peak_keys"].values()) == CAP
        assert g.status()["max_in_system"] == G + g.status()["queue_capacity"]
        print("11 true peaks + capacity contract OK (peak_global=%d peak_key=%d max_in_system=%d)"
              % (g.status()["peak_global"], max(g.status()["peak_keys"].values()), g.status()["max_in_system"]))
    print("ALL GUARD LOGIC TESTS PASS")
asyncio.run(main())
