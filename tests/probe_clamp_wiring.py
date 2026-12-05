#!/usr/bin/env python3
# =============================================================================
# tests/probe_clamp_wiring.py -- does the clamp reach the WIRE, on EVERY path?
#
# THREE DEFECTS IN THE PREVIOUS VERSION, each measured, each fixed here.
#
#  (1) AN INVENTED KWARG ABORTED THE ROUTER ARM. It passed telemetry= to
#      Router.__init__, which is a MODULE attribute, not a constructor parameter:
#      TypeError, so the production path reported NOT OBSERVED. Router kwargs are
#      now DERIVED from inspect.signature and the dropped names are printed, so a
#      future signature change degrades visibly instead of aborting the arm.
#
#  (2) THE NESTED ASSERTION DEMANDED THE IMPOSSIBLE. Arm D required
#      thinking.budget_tokens == 128 ON THE WIRE. MEASURED: the nvidia_nim
#      transformation DROPS the thinking field entirely -- the outbound keys were
#      max_tokens, messages, model, reasoning_budget. The clamp set both carriers
#      correctly in kwargs; the provider discarded one. So the checks are split:
#        * the CLAMP CONTRACT is asserted on kwargs (both carriers agree),
#        * FLAT DELIVERY is asserted on the wire,
#        * the nested wire value is CONDITIONAL: if it survives it must agree,
#          if it is dropped that is an observation, not a failure.
#      A check that cannot pass is not a check.
#
#  (3) THE CALLER READ THE WRONG EXIT CODE. The run line piped this probe through
#      grep and sed without pipefail, so $? was sed's 0 while the probe exited 3.
#      Sandbox: as-written reports 0, pipefail reports 3, capture-then-print
#      reports 3. Callers must capture the output first, or set pipefail.
#
# WHAT IS ALREADY PROVEN
#   A CustomLogger that OVERRIDES async_pre_call_deployment_hook sees the client
#   max_tokens, applies the cap, and the OUTBOUND body carries reasoning_budget.
#   An INHERITED hook is skipped by the handler -- that is the negative control,
#   so the measurement cannot pass vacuously.
#
# HOW IT MEASURES WITHOUT TOUCHING ANYTHING LIVE
#   A throwaway HTTP server on 127.0.0.1 captures the body litellm actually sends.
#   The nvidia_nim provider is used so the REAL transformation path runs.
#   No NVIDIA call. No proxy restart. No edit to the loaded guard. No credential.
#
# FOUR ARMS
#   A  SDK,    override, flat carrier   -> must cap on the wire
#   B  SDK,    inherited hook           -> must NOT cap (negative control)
#   C  ROUTER, override, flat carrier   -> must cap (the path we SHIP)
#   D  SDK,    override, thinking dict  -> clamp contract + flat delivery
#
# EXIT 0 = proven. 1 = a check FAILED. 3 = NOT OBSERVED (an arm could not run).
# UNKNOWN is never CLEAN and never FAIL.
# =============================================================================
import asyncio, inspect, json, os, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

CAPTURED = []
FAKE_KEY = "nvapi-" + "x" * 40          # synthetic; never a real credential
MODEL = "nvidia_nim/nvidia/nemotron-3-ultra-550b-a55b"
REPLY = {
    "id": "chatcmpl-probe", "object": "chat.completion", "created": 0,
    "model": "nvidia/nemotron-3-ultra-550b-a55b",
    "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok"},
                 "finish_reason": "stop"}],
    "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        raw = self.rfile.read(n)
        try:
            CAPTURED.append(json.loads(raw.decode("utf-8")))
        except Exception:
            CAPTURED.append({"_unparsed": raw[:200].decode("utf-8", "replace")})
        body = json.dumps(REPLY).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def serve():
    s = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


def router_kwargs(litellm, base, dropped):
    """DERIVED, never typed. An invented kwarg aborted the router arm before."""
    cand = dict(
        model_list=[{"model_name": "probe-group", "litellm_params": {
            "model": MODEL, "api_base": base, "api_key": FAKE_KEY,
            "drop_params": True, "num_retries": 0}}],
        routing_strategy="simple-shuffle", num_retries=0, timeout=30,
        set_verbose=False, telemetry=False, drop_params=True,
        allowed_fails=2, cooldown_time=30,
    )
    sig = inspect.signature(litellm.Router.__init__).parameters
    var_kw = any(p.kind == p.VAR_KEYWORD for p in sig.values())
    keep = {k: v for k, v in cand.items() if var_kw or k in sig}
    dropped.extend(sorted(set(cand) - set(keep)))
    return keep


def _callbacks(override, seen):
    import litellm
    from litellm.integrations.custom_logger import CustomLogger
    import reasoning_clamp as rc

    class WithOverride(CustomLogger):
        async def async_pre_call_deployment_hook(self, kwargs, call_type):
            seen["fired"] = True
            seen["max_tokens"] = kwargs.get("max_tokens")
            seen["report"] = rc.apply(kwargs)
            # The CLAMP CONTRACT lives in kwargs, not on the wire: the provider
            # may drop a carrier, and that is not the clamp's doing.
            seen["after_flat"] = kwargs.get("reasoning_budget")
            th = kwargs.get("thinking")
            seen["after_nested"] = th.get("budget_tokens") if isinstance(th, dict) else None
            return kwargs

    class NoOverride(CustomLogger):
        pass

    litellm.callbacks = [WithOverride() if override else NoOverride()]
    litellm.telemetry = False
    litellm.suppress_debug_info = True
    litellm.drop_params = True
    return litellm


async def _run(base, override, router, thinking, dropped):
    seen = {}
    litellm = _callbacks(override, seen)
    CAPTURED.clear()
    extra = {"thinking": {"type": "enabled", "budget_tokens": 8192}} if thinking else {
        "chat_template_kwargs": {"enable_thinking": True}}
    call = dict(messages=[{"role": "user", "content": "hi"}], max_tokens=256,
                num_retries=0, **extra)
    if router:
        r = litellm.Router(**router_kwargs(litellm, base, dropped))
        await asyncio.wait_for(r.acompletion(model="probe-group", **call), timeout=45)
    else:
        await asyncio.wait_for(litellm.acompletion(
            model=MODEL, api_base=base, api_key=FAKE_KEY, **call), timeout=45)
    wire = CAPTURED[-1] if CAPTURED else {}
    think = wire.get("thinking")
    return {"seen": seen, "wire_budget": wire.get("reasoning_budget"),
            "wire_max_tokens": wire.get("max_tokens"),
            "wire_think_budget": think.get("budget_tokens") if isinstance(think, dict) else None,
            "wire_think_present": isinstance(think, dict),
            "wire_keys": sorted(wire.keys())}


def arm(base, override, router=False, thinking=False):
    dropped = []
    try:
        r = _run_sync(base, override, router, thinking, dropped)
        r["dropped_kwargs"] = dropped
        return r
    except Exception as e:
        return {"error": "%s: %s" % (type(e).__name__, str(e)[:220]),
                "dropped_kwargs": dropped}


def _run_sync(base, override, router, thinking, dropped):
    return asyncio.run(_run(base, override, router, thinking, dropped))


def main():
    srv = serve()
    base = "http://127.0.0.1:%d" % srv.server_address[1]
    print("== clamp wiring probe (capture server %s) ==" % base)
    arms = {
        "A sdk/override/flat":     arm(base, True),
        "B sdk/inherited":         arm(base, False),
        "C ROUTER/override":       arm(base, True, router=True),
        "D sdk/override/thinking": arm(base, True, thinking=True),
    }
    srv.shutdown()

    unknown = []
    for lbl, r in arms.items():
        print("   %s" % lbl)
        if r.get("dropped_kwargs"):
            print("      router kwargs dropped by signature: %s" % ", ".join(r["dropped_kwargs"]))
        if "error" in r:
            unknown.append(lbl)
            print("      NOT OBSERVED: %s" % r["error"])
            continue
        s = r["seen"]
        print("      hook fired        : %s" % s.get("fired", False))
        print("      hook max_tokens   : %s" % s.get("max_tokens"))
        print("      clamp report      : %s" % s.get("report"))
        print("      kwargs after clamp: flat=%s nested=%s"
              % (s.get("after_flat"), s.get("after_nested")))
        print("      WIRE budget       : %s" % r["wire_budget"])
        print("      WIRE think present: %s  value=%s"
              % (r["wire_think_present"], r["wire_think_budget"]))
        print("      WIRE keys         : %s" % ", ".join(r["wire_keys"])[:200])

    fails = 0

    def chk(label, got, want):
        nonlocal fails
        ok = got == want
        if not ok:
            fails += 1
        print("   %-6s %-38s got=%s want=%s" % ("OK" if ok else "FAIL", label, got, want))

    def g(k, f, d=None):
        r = arms[k]
        return d if "error" in r else r.get(f, d)

    def gs(k, f, d=None):
        return g(k, "seen", {}).get(f, d)

    print("   -- checks --")
    chk("A: hook fired", gs("A sdk/override/flat", "fired", False), True)
    chk("A: hook saw max_tokens", gs("A sdk/override/flat", "max_tokens"), 256)
    chk("A: capped budget ON THE WIRE", g("A sdk/override/flat", "wire_budget"), 128)
    chk("B: inherited hook did NOT fire", gs("B sdk/inherited", "fired", False), False)
    chk("B: no capped budget on the wire", g("B sdk/inherited", "wire_budget"), None)
    chk("C: ROUTER hook fired", gs("C ROUTER/override", "fired", False), True)
    chk("C: ROUTER capped ON THE WIRE", g("C ROUTER/override", "wire_budget"), 128)
    # D: the CLAMP contract, then delivery. The provider may drop the nested
    # carrier; demanding it on the wire was an impossible target.
    chk("D: clamp set flat carrier", gs("D sdk/override/thinking", "after_flat"), 128)
    chk("D: clamp set nested carrier", gs("D sdk/override/thinking", "after_nested"), 128)
    chk("D: flat cap ON THE WIRE", g("D sdk/override/thinking", "wire_budget"), 128)
    if g("D sdk/override/thinking", "wire_think_present", False):
        chk("D: nested agrees IF it survives",
            g("D sdk/override/thinking", "wire_think_budget"), 128)
    else:
        print("   NOTE   D: nested carrier DROPPED by the provider -- observation, not a failure")

    if unknown:
        print("CLAMP_WIRING=NOT-OBSERVED  arms: %s" % ", ".join(unknown))
        raise SystemExit(3)
    print("CLAMP_WIRING=%s" % ("PROVEN" if fails == 0 else "NOT-PROVEN"))
    raise SystemExit(0 if fails == 0 else 1)


if __name__ == "__main__":
    main()
