#!/usr/bin/env python3
# =============================================================================
# tests/probe_clamp_wiring.py -- does the clamp reach the WIRE, on EVERY path?
#
# WHAT WAS ALREADY PROVEN, and what was not.
#   The first version of this probe called litellm.acompletion directly and
#   showed the capped budget in the outbound body, with an inherited hook as the
#   negative control. That is the SDK path. PRODUCTION is Claude Code -> nginx ->
#   LiteLLM proxy -> ROUTER -> acompletion. The call site is shared, so the router
#   path was INFERRED, not measured -- and this repo has paid twice for exactly
#   that inference (BUG A and BUG C were both "the hook is silent on the real
#   path"). Arm C measures it.
#   Arm A also sent chat_template_kwargs only. No scene uses a thinking dict, but
#   Claude Code SENDS one for extended thinking and the proxy translates it, so
#   the nested carrier is client-reachable and was untested end to end. Arm D
#   measures it.
#
# HOW IT MEASURES WITHOUT TOUCHING ANYTHING LIVE
#   A throwaway HTTP server on 127.0.0.1 captures the body litellm actually sends.
#   The nvidia_nim provider is used so the REAL transformation path runs.
#   No NVIDIA call. No proxy restart. No edit to the loaded guard. No credential.
#
# FOUR ARMS
#   A  SDK,    override, flat carrier      -> must cap
#   B  SDK,    inherited hook              -> must NOT cap (negative control)
#   C  ROUTER, override, flat carrier      -> must cap  (the production path)
#   D  SDK,    override, thinking dict     -> both carriers must agree on the wire
#
# EXIT 0 = proven. 1 = a check FAILED. 3 = NOT OBSERVED (an arm could not run);
# read the printed reason. UNKNOWN is never CLEAN and never FAIL.
# =============================================================================
import asyncio, json, os, sys, threading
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


def _callbacks(override, seen):
    import litellm
    from litellm.integrations.custom_logger import CustomLogger
    import reasoning_clamp as rc

    class WithOverride(CustomLogger):
        async def async_pre_call_deployment_hook(self, kwargs, call_type):
            seen["fired"] = True
            seen["max_tokens"] = kwargs.get("max_tokens")
            seen["report"] = rc.apply(kwargs)
            return kwargs

    class NoOverride(CustomLogger):
        pass

    litellm.callbacks = [WithOverride() if override else NoOverride()]
    litellm.telemetry = False
    litellm.suppress_debug_info = True
    litellm.drop_params = True
    return litellm


async def _run(base, override, router, thinking):
    seen = {}
    litellm = _callbacks(override, seen)
    CAPTURED.clear()
    extra = {"thinking": {"type": "enabled", "budget_tokens": 8192}} if thinking else {
        "chat_template_kwargs": {"enable_thinking": True}}
    call = dict(messages=[{"role": "user", "content": "hi"}], max_tokens=256,
                num_retries=0, **extra)
    if router:
        r = litellm.Router(
            model_list=[{"model_name": "probe-group", "litellm_params": {
                "model": MODEL, "api_base": base, "api_key": FAKE_KEY,
                "drop_params": True, "num_retries": 0}}],
            routing_strategy="simple-shuffle", num_retries=0, timeout=30,
            set_verbose=False, telemetry=False)
        await asyncio.wait_for(r.acompletion(model="probe-group", **call), timeout=45)
    else:
        await asyncio.wait_for(litellm.acompletion(
            model=MODEL, api_base=base, api_key=FAKE_KEY, **call), timeout=45)
    wire = CAPTURED[-1] if CAPTURED else {}
    think = wire.get("thinking")
    return {"seen": seen, "wire_budget": wire.get("reasoning_budget"),
            "wire_max_tokens": wire.get("max_tokens"),
            "wire_think_budget": think.get("budget_tokens") if isinstance(think, dict) else None,
            "wire_keys": sorted(wire.keys())}


def arm(base, override, router=False, thinking=False):
    try:
        return asyncio.run(_run(base, override, router, thinking))
    except Exception as e:
        return {"error": "%s: %s" % (type(e).__name__, str(e)[:220])}


def main():
    srv = serve()
    base = "http://127.0.0.1:%d" % srv.server_address[1]
    print("== clamp wiring probe (capture server %s) ==" % base)
    arms = {
        "A sdk/override/flat":   arm(base, True),
        "B sdk/inherited":       arm(base, False),
        "C ROUTER/override":     arm(base, True, router=True),
        "D sdk/override/thinking": arm(base, True, thinking=True),
    }
    srv.shutdown()

    unknown = []
    for lbl, r in arms.items():
        print("   %s" % lbl)
        if "error" in r:
            unknown.append(lbl)
            print("      NOT OBSERVED: %s" % r["error"])
            continue
        s = r["seen"]
        print("      hook fired        : %s" % s.get("fired", False))
        print("      hook max_tokens   : %s" % s.get("max_tokens"))
        print("      clamp report      : %s" % s.get("report"))
        print("      WIRE budget       : %s" % r["wire_budget"])
        print("      WIRE think budget : %s" % r["wire_think_budget"])
        print("      WIRE keys         : %s" % ", ".join(r["wire_keys"])[:200])

    fails = 0

    def chk(label, got, want):
        nonlocal fails
        ok = got == want
        if not ok:
            fails += 1
        print("   %-6s %-36s got=%s want=%s" % ("OK" if ok else "FAIL", label, got, want))

    def g(k, f, d=None):
        r = arms[k]
        return d if "error" in r else r.get(f, d)

    print("   -- checks --")
    chk("A: hook fired", g("A sdk/override/flat", "seen", {}).get("fired", False), True)
    chk("A: hook saw max_tokens", g("A sdk/override/flat", "seen", {}).get("max_tokens"), 256)
    chk("A: capped budget ON THE WIRE", g("A sdk/override/flat", "wire_budget"), 128)
    chk("B: inherited hook did NOT fire", g("B sdk/inherited", "seen", {}).get("fired", False), False)
    chk("B: no capped budget on the wire", g("B sdk/inherited", "wire_budget"), None)
    chk("C: ROUTER hook fired", g("C ROUTER/override", "seen", {}).get("fired", False), True)
    chk("C: ROUTER capped ON THE WIRE", g("C ROUTER/override", "wire_budget"), 128)
    chk("D: thinking flat cap", g("D sdk/override/thinking", "wire_budget"), 128)
    chk("D: thinking nested cap agrees", g("D sdk/override/thinking", "wire_think_budget"), 128)

    if unknown:
        print("CLAMP_WIRING=NOT-OBSERVED  arms: %s" % ", ".join(unknown))
        raise SystemExit(3)
    print("CLAMP_WIRING=%s" % ("PROVEN" if fails == 0 else "NOT-PROVEN"))
    raise SystemExit(0 if fails == 0 else 1)


if __name__ == "__main__":
    main()
