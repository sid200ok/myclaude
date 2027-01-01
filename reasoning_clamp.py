#!/usr/bin/env python3
# =============================================================================
# reasoning_clamp.py -- request-time reasoning cap. PURE, stdlib only.
#
# WHY THIS FILE EXISTS
#   MEASURED dose-response on the reference host, by CLIENT max_tokens:
#       256  -> answer text 0           (reasoning ate the whole budget)
#       1024 -> 6/6 stop_reason=max_tokens
#       2048 -> haiku 3/4 cut, think 3363 chars with NO declared budget
#       8192 -> 6/6 complete
#   build_config.sh assertion 9 compares the budget with the DEPLOYMENT
#   max_tokens, which the CLIENT never chose -- so the check passes while a
#   256-token auxiliary call returns an EMPTY answer. That is Claude Code's
#   title/compaction call shape, not a synthetic case.
#
#   SCOPE IS DERIVED, NEVER TYPED. An earlier header carried a typed count that
#   had drifted. Run `--audit` for the live figures; the ledger records the old
#   and new numbers. A number in a comment is how that drift happened.
#
# THE RULE, and its two invariants (both swept over 4000 random cases)
#   cap = client_max_tokens // SHARE, then min(cap, declared) when declared.
#   (1) NEVER RAISES: with a declared budget the result is <= it.
#   (2) ALWAYS LEAVES ROOM: client - cap >= 4 for any client >= MIN_CLIENT.
#   Below MIN_CLIENT, or with no client budget, it returns None -- DO NOT TOUCH.
#
# SHARE=2 is a HYPOTHESIS, not a measured constant. The dose-response after
# wiring picks it; it is a parameter so the measurement can vary it without
# editing code.
#
# BOTH CARRIERS: reasoning_budget and thinking.budget_tokens. A deployment with
# NEITHER still thinks, so the cap is INJECTED, not only clamped -- the haiku
# case, measured.
#
# COPY-ON-WRITE, and this is why the module is safe to wire. The LiteLLM
# dispatcher does modified_kwargs = kwargs.copy(), which is SHALLOW: nested
# dicts are SHARED with the caller. MEASURED in a sandbox: writing
# thinking.budget_tokens in place left the CALLER's dict at the capped value;
# replacing the nested dict left the caller untouched. So the nested carrier is
# REPLACED, never mutated. Any retry path reusing the original kwargs sees the
# original budget. The selftest asserts this as a property, not a comment.
#
# FAIL OPEN
#   apply() never raises. It runs inside a live request path; a clamp that threw
#   would break the proxy. Any problem leaves data UNCHANGED.
#
# STATUS: ACTIVE (S6). concurrency_guard imports this as _rc and calls
#   _rc.apply(kwargs) inside async_pre_call_deployment_hook on EVERY request.
#   All three wiring steps below are DONE: the override exists, the hook is in
#   REQUIRED_HOOKS (9/9 owned, doctor section 3), and the dose-response was
#   re-run -- non-zero answer text at 256 / 1024 / 8192. DO NOT re-wire it;
#   a second call site would clamp twice. The text below is HISTORY.
#   The mutation hook is CONFIRMED: CustomLogger.async_pre_call_deployment_hook
#   is documented for modifying the request after a deployment is selected, and
#   the dispatcher awaits each callback and assigns a non-None result back into
#   kwargs. So no amendment to the guard's frozen-data invariant is needed.
#   Wiring still requires THREE things and ONE owner-approved restart:
#     * an OVERRIDE on ConcurrencyGuard -- the handler compares the bound method
#       against the base to decide whether a callback overrides it, so an
#       inherited method is skipped;
#     * the hook name added to REQUIRED_HOOKS, or the provenance gate does not
#       cover the new surface;
#     * the dose-response re-run at 256 / 1024 / 8192 requiring NON-ZERO answer
#       text, which is what picks SHARE.
#   Whether reasoning_budget reaches NVIDIA is settled BEHAVIOURALLY (a request
#   cap changed answer-present from 0/3 to 3/3) but the MECHANISM is NOT
#   OBSERVED: the field is absent from every nvidia_nim supported-param list.
#
# SELFTEST: python3 reasoning_clamp.py --selftest   (exit 0 = PASS)
# AUDIT:    python3 reasoning_clamp.py --audit      (derives scope from config)
# =============================================================================

SHARE = 2
MIN_CLIENT = 8


def cap_for(client, declared=None, share=SHARE):
    """Return the reasoning cap, or None meaning DO NOT TOUCH."""
    if not isinstance(client, int) or isinstance(client, bool):
        return None
    if client < MIN_CLIENT:
        return None
    try:
        share = int(share)
    except (TypeError, ValueError):
        share = SHARE
    if share < 2:
        share = 2
    cap = client // share
    cap = max(0, min(cap, client - 1))
    if isinstance(declared, int) and not isinstance(declared, bool) and declared >= 0:
        cap = min(cap, declared)
    return cap


def apply(data, share=SHARE):
    """Clamp both carriers in a request body. Returns a report dict.

    The flat carrier is set on `data`. The nested carrier is REPLACED, never
    mutated, because the dispatcher's copy of kwargs is shallow.
    """
    rep = {"changed": False, "client": None, "cap": None, "from": None,
           "key_added": False}
    try:
        if not isinstance(data, dict):
            return rep
        client = data.get("max_tokens")
        if client is None:
            client = data.get("max_completion_tokens")
        rep["client"] = client
        declared = data.get("reasoning_budget")
        think = data.get("thinking")
        if declared is None and isinstance(think, dict):
            declared = think.get("budget_tokens")
        rep["from"] = declared
        cap = cap_for(client, declared, share)
        rep["cap"] = cap
        if cap is None:
            return rep
        if declared is None or cap < declared:
            rep["key_added"] = "reasoning_budget" not in data
            data["reasoning_budget"] = cap
            if isinstance(think, dict) and "budget_tokens" in think:
                data["thinking"] = {**think, "budget_tokens": cap}
            rep["changed"] = True
    except Exception:
        return {"changed": False, "client": None, "cap": None, "from": None,
                "key_added": False}
    return rep


def _audit():
    """Derive the scope from config.yaml. Never type these numbers again."""
    import os
    try:
        import yaml
    except ImportError:
        print("AUDIT=UNKNOWN (PyYAML absent -- run under venv/bin/python)")
        raise SystemExit(3)
    p = os.path.join(os.path.dirname(os.path.abspath(__file__)), "config.yaml")
    if not os.path.exists(p):
        print("AUDIT=UNKNOWN (config.yaml absent -- run build_config.sh)")
        raise SystemExit(3)
    ml = (yaml.safe_load(open(p, encoding="utf-8")) or {}).get("model_list") or []
    think = declared = 0
    for m in ml:
        lp = m.get("litellm_params") or {}
        ctk = lp.get("chat_template_kwargs") or {}
        if ctk.get("enable_thinking") is True or lp.get("enable_thinking") is True:
            think += 1
        if lp.get("reasoning_budget") is not None:
            declared += 1
    print("== reasoning_clamp audit (derived from config.yaml) ==")
    print("   deployments        : %d" % len(ml))
    print("   enable_thinking    : %d" % think)
    print("   declared budget    : %d" % declared)
    print("   would INJECT a key : %d" % (len(ml) - declared))
    print("AUDIT=OK")


def _selftest():
    import random
    fails = 0

    def chk(label, got, want):
        nonlocal fails
        ok = got == want
        if not ok:
            fails += 1
        print("   %-6s %-34s got=%s want=%s" % ("OK" if ok else "FAIL", label, got, want))

    def fixture():
        return {"max_tokens": 256,
                "thinking": {"type": "enabled", "budget_tokens": 8192}}

    print("== reasoning_clamp selftest ==")
    chk("256 declared 8192 -> 128", cap_for(256, 8192), 128)
    chk("1024 declared 8192 -> 512", cap_for(1024, 8192), 512)
    chk("2048 no budget -> 1024", cap_for(2048, None), 1024)
    chk("8192 declared 512 unchanged", cap_for(8192, 512), 512)
    chk("client 7 -> DO NOT TOUCH", cap_for(7, 8192), None)
    chk("no client -> DO NOT TOUCH", cap_for(None, 8192), None)
    chk("bool is not an int budget", cap_for(True, 8192), None)

    random.seed(7)
    raise_v = room_v = 0
    for _ in range(4000):
        c = random.randint(8, 200000)
        d = random.choice([None, 0, 64, 512, 8192, 16384, random.randint(0, 40000)])
        cap = cap_for(c, d)
        if cap is None:
            room_v += 1
            continue
        if d is not None and cap > d:
            raise_v += 1
        if c - cap < 4:
            room_v += 1
    chk("NEVER RAISES (4000 cases)", raise_v, 0)
    chk("ALWAYS LEAVES ROOM (4000)", room_v, 0)

    d = fixture()
    apply(d)
    chk("thinking dict carrier clamped", d["thinking"]["budget_tokens"], 128)

    # COPY-ON-WRITE. The dispatcher's copy is SHALLOW, so a fresh fixture per
    # arm is required -- reusing one after it was mutated makes the control
    # vacuous, which is exactly how an earlier version of this test failed.
    caller = fixture()
    shallow = caller.copy()
    apply(shallow)
    chk("caller nested dict UNTOUCHED", caller["thinking"]["budget_tokens"], 8192)
    chk("copy carries the cap", shallow["thinking"]["budget_tokens"], 128)
    chk("nested dict is a new object", shallow["thinking"] is caller["thinking"], False)

    d = {"max_tokens": 256, "thinking": {"budget_tokens": 8192}}
    apply(d)
    chk("no-type thinking stays consistent", d["thinking"]["budget_tokens"], 128)
    d = {"max_tokens": 2048, "chat_template_kwargs": {"enable_thinking": True}}
    r = apply(d)
    chk("haiku: cap INJECTED", d.get("reasoning_budget"), 1024)
    chk("injection adds a key", r["key_added"], True)
    d = {"max_tokens": 256, "reasoning_budget": 512}
    r = apply(d)
    chk("clamp-only adds no key", r["key_added"], False)
    d = {"reasoning_budget": 8192}
    apply(d)
    chk("no client budget untouched", d["reasoning_budget"], 8192)
    chk("garbage fails open", apply("not a dict")["changed"], False)
    print("CLAMP_SELFTEST=%s" % ("PASS" if fails == 0 else "FAIL"))
    raise SystemExit(0 if fails == 0 else 1)


if __name__ == "__main__":
    import sys
    a = sys.argv[1:]
    if a and a[0] == "--selftest":
        _selftest()
    if a and a[0] == "--audit":
        _audit()
        raise SystemExit(0)
    print("usage: reasoning_clamp.py {--selftest|--audit}")
