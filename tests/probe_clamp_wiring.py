#!/usr/bin/env python3
# =============================================================================
# tests/probe_clamp_wiring.py -- does the clamp reach the WIRE?
#
# WHY THIS EXISTS
#   Everything about async_pre_call_deployment_hook is measured: it exists, the
#   dispatcher awaits it, and a non-None return replaces kwargs. What is NOT
#   OBSERVED is whether that hook's kwargs CARRIES max_tokens, and whether a
#   reasoning_budget set there survives into the OUTBOUND body. If kwargs has no
#   max_tokens, cap_for returns None and the wiring is decoration -- this repo's
#   own rule: a guard rail that cannot fail is decoration.
#
# HOW IT MEASURES WITHOUT TOUCHING ANYTHING LIVE
#   A throwaway HTTP server on 127.0.0.1 captures the request body litellm actually
#   sends. litellm.acompletion runs in THIS process against that server via
#   api_base, with the nvidia_nim provider so the REAL transformation path runs.
#   No NVIDIA call. No proxy restart. No edit to the loaded guard. No credential.
#
# TWO ARMS, so the result cannot be vacuous
#   A  a CustomLogger that OVERRIDES the hook and calls reasoning_clamp.apply
#   B  a CustomLogger that INHERITS the base hook (the handler skips it)
#   A must show the capped budget on the wire; B must not.
#
# EXIT 0 = the mechanism is proven. 1 = not proven. 3 = NOT OBSERVED (read stderr).
# =============================================================================
import asyncio, json, os, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

CAPTURED = []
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


async def arm(base, override):
    import litellm
    from litellm.integrations.custom_logger import CustomLogger
    import reasoning_clamp as rc

    seen = {}

    class WithOverride(CustomLogger):
        async def async_pre_call_deployment_hook(self, kwargs, call_type):
            seen["fired"] = True
            seen["keys"] = sorted(kwargs.keys())
            seen["max_tokens"] = kwargs.get("max_tokens")
            rep = rc.apply(kwargs)
            seen["report"] = rep
            return kwargs

    class NoOverride(CustomLogger):
        pass

    litellm.callbacks = [WithOverride() if override else NoOverride()]
    litellm.telemetry = False
    litellm.suppress_debug_info = True
    litellm.drop_params = True

    CAPTURED.clear()
    await asyncio.wait_for(litellm.acompletion(
        model="nvidia_nim/nvidia/nemotron-3-ultra-550b-a55b",
        api_base=base,
        api_key="nvapi-" + "x" * 40,          # synthetic; never a real credential
        messages=[{"role": "user", "content": "hi"}],
        max_tokens=256,
        chat_template_kwargs={"enable_thinking": True},
        num_retries=0,
    ), timeout=45)
    wire = CAPTURED[-1] if CAPTURED else {}
    return {"seen": seen, "wire_budget": wire.get("reasoning_budget"),
            "wire_max_tokens": wire.get("max_tokens"),
            "wire_keys": sorted(wire.keys())}


def main():
    srv = serve()
    base = "http://127.0.0.1:%d" % srv.server_address[1]
    print("== clamp wiring probe (capture server %s) ==" % base)
    try:
        a = asyncio.run(arm(base, True))
        b = asyncio.run(arm(base, False))
    except Exception as e:
        print("   NOT OBSERVED: %s: %s" % (type(e).__name__, str(e)[:300]))
        srv.shutdown()
        raise SystemExit(3)
    srv.shutdown()

    for lbl, r in (("A override", a), ("B inherited", b)):
        s = r["seen"]
        print("   %s" % lbl)
        print("      hook fired        : %s" % s.get("fired", False))
        print("      hook max_tokens   : %s" % s.get("max_tokens"))
        print("      clamp report      : %s" % s.get("report"))
        print("      WIRE budget       : %s" % r["wire_budget"])
        print("      WIRE max_tokens   : %s" % r["wire_max_tokens"])
        print("      WIRE keys         : %s" % ", ".join(r["wire_keys"])[:200])

    fails = 0

    def chk(label, got, want):
        nonlocal fails
        ok = got == want
        if not ok:
            fails += 1
        print("   %-6s %-34s got=%s want=%s" % ("OK" if ok else "FAIL", label, got, want))

    chk("A: hook fired", a["seen"].get("fired", False), True)
    chk("A: hook saw max_tokens", a["seen"].get("max_tokens"), 256)
    chk("A: clamp changed the request", (a["seen"].get("report") or {}).get("changed"), True)
    chk("A: capped budget ON THE WIRE", a["wire_budget"], 128)
    chk("B: no capped budget on the wire", b["wire_budget"] == 128, False)
    print("CLAMP_WIRING=%s" % ("PROVEN" if fails == 0 else "NOT-PROVEN"))
    raise SystemExit(0 if fails == 0 else 1)


if __name__ == "__main__":
    main()
