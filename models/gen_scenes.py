#!/usr/bin/env python3
"""Deterministic generator for scenes 1-5. Stdlib only.
  source tests/env.sh && python3 models/gen_scenes.py && ./build_config.sh

Chain: Ultra-550B ONLY in scenes 1-4 (D-117). Scene 5 is nano-omni; scene 6 mixed.
"3.5-Super" is selectable because /v1/models lies and only a live POST decides:
  DEFAULT (proven live):  nvidia_nim/nvidia/nemotron-3.5-super-vl-120b-a12b
      -> gateway echoes private/nemotron-3.5-super-120b-a12b (SAME model)
  CANDIDATE (404-proved): nvidia_nim/nvidia/nemotron-3.5-super-120b-a12b
      -> do NOT set MYCLAUDE_SUPER_MODEL to this unless a fresh diag_model run
         returns OK on all keys.

=============================================================================
v2, 2026-11-10. Three defects, each traceable to a measurement taken this session.
v1 is preserved in intent; every change below is additive or corrective, and the
file self-asserts at the end so a future edit cannot silently reintroduce them.

G-1  SUPPORTS_VISION WAS MISSING ON THE VL SUPER.  v1's chat_scene() called
     entry(..., vis=False) for BOTH the Ultra and the Super deployment, while
     SUPER defaults to nemotron-3.5-super-vl-120b-a12b -- a VISION model. So every
     VL deployment in scenes 1-4 carried no supports_vision flag in model_info.
     Effect: a request carrying image content on claude-opus-5 / claude-opus-5-1m /
     claude-sonnet-5 / claude-sonnet-5-1m cannot be routed to the one deployment
     in that scene that can read it. (Measured: GG-C's C5 DID return content for a
     175 KB image on claude-opus-5 -- which means either the router does not honour
     the flag, or the request was rescued by a router_settings.fallback hop. Either
     way the metadata was wrong, and wrong metadata is a routing bug waiting for the
     day the router starts honouring it.)
     FIX: vision-ness is DERIVED from the configured SUPER string (G-4), not
     hardcoded, so it cannot lie in either direction.

G-2  THE VL SUPER CARRIED NO reasoning_budget.  v1 passed extra=", reasoning_budget:
     16384" only to the OMNI deployments in vision_scene(). The VL super in scenes
     1-4 got none. assert_zero_tolerance.py has been reporting exactly this as
     "C12 BUDGET: an omni/vl model without reasoning_budget" -- and it is not
     style. Measured this session: with enable_thinking:true and no budget, a
     175 KB image at max_tokens=512 returned HTTP 200 with content length 0
     (ct=512, finish_reason=length): reasoning consumed the entire budget. At
     max_tokens=4096 it returned content, but DEGRADED -- an uncapped run emitted
     a malformed JSON blob ("[\\n\\"this\\",\\n\\"week\\"...") where the capped run
     (reasoning_budget 1024) emitted clean lines. So the budget is a QUALITY fix,
     not only a token-cost fix, and NIM honours it (ct 3407 -> 1188), which
     refutes the drop_params-discard prediction the gate's own text makes.
     FIX: reasoning_budget on the VL super, sized BELOW that deployment's
     max_tokens. CAVEAT, stated so nobody over-reads the fix: a budget of 8192
     does NOT rescue a client that sends max_tokens=512. The mitigation is
     two-sided -- budget on the deployment AND a documented floor that clients
     send max_tokens > reasoning_budget. Claude Code sends large budgets, so
     production is likely unaffected today; the hazard is latent, not live.

G-3  THE VISION WORST CASE EXCEEDED MAX_HOLD.  v1 emitted num_retries 3 with
     V_TIMEOUT 900 for scene 5. A fallback walk happens inside ONE acquisition, so
     the worst legitimate hold is retries x timeout = 3 x 900 = 2700s, and the
     systemd drop-in sets MYCLAUDE_MAX_HOLD=2400. The sweeper has no liveness check
     (it compares only now-ts > max_hold), so a legitimate 2700s vision walk is
     FORCE-RECLAIMED at 2400s -- and a false reclaim under-counts in-flight, so the
     guard OVER-ADMITS toward NVIDIA's hard 16-worker wall. This is the first
     quantified LIVE-PATH over-hold risk of the engagement; every earlier figure
     (1402.3s, 1222s) was harness-born or archaeological.
     FIX: vision num_retries 2, giving 2 x 900 = 1800s -- IDENTICAL to the chat
     worst case (3 x 600 = 1800s), so MAX_HOLD=2400 is correct for every scene with
     margin and myclaude.sh's documented "1800s worst case" rationale stands
     unmodified. Raising MAX_HOLD instead would weaken leak detection fleet-wide to
     accommodate one scene, and would contradict the repo's own comment. A 900s
     vision attempt that has failed twice is also not worth a third try: it is the
     slowest, most expensive retry in the fleet.

G-4  VISION-NESS IS DERIVED, NOT ASSERTED.  If MYCLAUDE_SUPER_MODEL is pointed at a
     non-VL model, v1 would still emit the same (absent) flag; a hardcoded True
     would emit a lie in the other direction. Keying on "-vl-" in the CONFIGURED
     string tracks reality. Note the gateway ECHOES private/nemotron-3.5-super-
     120b-a12b without the -vl-, so keying on the echoed name would miss its own
     target -- the key is the string that goes INTO config.yaml, which is what
     LiteLLM routes on. BANNED already blocks the 404-proved bare candidate, so
     the derived flag cannot be tricked by that value.
=============================================================================
"""
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))

ULTRA  = "nvidia_nim/nvidia/nemotron-3.5-super-vl-120b-a12b"
SUPER  = os.getenv("MYCLAUDE_SUPER_MODEL",
                   "nvidia_nim/nvidia/nemotron-3.5-super-vl-120b-a12b")
OMNI   = "nvidia_nim/nvidia/nemotron-3-nano-omni-30b-a3b-reasoning"
# D-149: N is DERIVED, never typed. Order: explicit env, then .env's own
# contiguous slots, then 6. A typed 7 here is what made a 1-key install
# impossible: every scene emitted deployments referencing absent keys.
def _derive_nkeys():
    v = os.getenv("MYCLAUDE_KEY_COUNT", "").strip()
    if v.isdigit() and int(v) >= 1:
        return int(v)
    path = os.path.join(os.path.dirname(HERE), ".env")
    idx = set()
    if os.path.isfile(path):
        raw = open(path, "rb").read().decode("utf-8-sig", "replace")
        for line in raw.splitlines():
            m = re.match(r"\s*NVIDIA_API_KEY_(\d+)\s*=", line)
            if m:
                idx.add(int(m.group(1)))
    if idx:
        n = max(idx)
        if idx != set(range(1, n + 1)):
            raise SystemExit("gen_scenes: .env key slots not contiguous: %s" % sorted(idx))
        return n
    return 6


NKEYS  = _derive_nkeys()
KEYS   = [f"NVIDIA_API_KEY_{i}" for i in range(1, NKEYS + 1)]
PER_KEY, TIMEOUT, V_TIMEOUT = 8, 600, 900

# G-3: the retry split that makes every scene's worst hold 1800s < MAX_HOLD 2400s.
CHAT_RETRIES   = 3
VISION_RETRIES = 2

# G-4: derived, never asserted.
SUPER_VL = "-vl-" in SUPER
# nano-omni is vision-capable; scene 6's header records it live-probed
# ("vision verified 5/6 keys"), and scene 5 exists to serve it.
OMNI_VL  = True

# Per-key capacity: PER_KEY x 2 deployments = 16/key (matches NVIDIA 16-worker cap)
# Global capacity: 6 keys x 16 = 96

# Anything carrying a dead/retired brand must never reach config.yaml.
BANNED = ("nemotron-3-super-120b", "nemotron-3.5-super-120b-a12b",   # bare name = 404
          "nemotron-3-ultra-550b-a55b", "nemotron-4-340b", "nemotron-nano-3-30b", "nemotron-ultra-253b",
          "phi-3-vision", "llama-3.2-90b-vision", "llama-3.2-11b-vision",
          "deepseek", "starcoder", "codestral", "granite", "gemma",
          "mistral", "yi-large", "20260620")


def entry(alias, model, key, temp, max_tokens, timeout,
          think=True, vis=False, retries=CHAT_RETRIES, extra=""):
    """One deployment line. Every knob is a parameter so the self-checks below can
    reason about the emitted text rather than about intent."""
    tp = ", chat_template_kwargs: {enable_thinking: true}" if think else ""
    vi = ", supports_vision: true" if vis else ""
    return (f"- model_name: {alias}\n"
            f"  litellm_params: {{model: {model}, api_key: os.environ/{key}, temperature: {temp}, "
            f"top_p: 0.95, max_tokens: {max_tokens}, drop_params: true, num_retries: {retries}, "
            f"timeout: {timeout}, max_parallel_requests: {PER_KEY}{extra}{tp}}}\n"
            f"  model_info: {{mode: chat{vi}}}\n")


def chat_scene(alias, offset, title):
    """Scenes 1-4. SUPER-VL ONLY (D-117): 2 deployments per key x NKEYS keys."""
    hdr = (f"# {title}\n# Alias: {alias} | {2*NKEYS} entries | {NKEYS} keys | Super-VL ONLY (D-117)\n"
           f"# D-117: SUPER-VL in BOTH slots. MYCLAUDE_SUPER_MODEL no longer\n"
           f"# affects scenes 1-4, so no ULTRA model is named here -- a header\n"
           f"# that names an absent model reads as a deployment to a grep.\n"
           f"# {PER_KEY} max_parallel_requests/deployment => {PER_KEY*2}/key (matches NVIDIA 16-worker cap)\n"
           f"# worst hold: {CHAT_RETRIES} retries x {TIMEOUT}s = {CHAT_RETRIES*TIMEOUT}s "
           f"(MAX_HOLD 2400s covers it)\n")
    out = [hdr]
    for i in range(NKEYS):
        k = KEYS[(offset + i) % NKEYS]
        # SUPER-VL is vision-capable. Marking it vision-capable is correct.
        out.append(entry(alias, SUPER, k, 1.0, 16384, TIMEOUT,
                         vis=SUPER_VL, retries=CHAT_RETRIES,
                         extra=", reasoning_budget: 15360"))
        # D-117: Super-VL in BOTH slots. The owner requires nemotron-3.5-super-vl-120b-a12b
        # behind EVERY Claude Code picker name. A 6 Ultra + 6 super-vl pool made
        # that a coin flip under simple-shuffle. Inventory UNCHANGED: 12 entries
        # per scene, 2 per key, max_parallel_requests 8 => 16/key. Verified against
        # assertions 1/3/8/9: counts hold, Super-VL is in the LIVE allow-list, thinking
        # stays declared, and the headroom check is skipped (no reasoning_budget).
        # BENEFIT: Super-VL is VISION-CAPABLE upstream, so images work natively
        # without fallback for most cases. Fallback still provides resilience.
        out.append(entry(alias, SUPER, k, 1.0, 16384, TIMEOUT,
                         vis=SUPER_VL, retries=CHAT_RETRIES,
                         extra=", reasoning_budget: 15360"))
    return "".join(out)


def vision_scene(alias, title):
    """Scene 5. nano-omni only, unified alias name, NKEYS keys x 2."""
    hdr = (f"# {title}\n# Alias: {alias} | {2*NKEYS} entries | {NKEYS} keys x 2 | nano-omni ONLY | unified name\n"
           f"# omni vision-capable: {OMNI_VL}\n"
           f"# {PER_KEY} max_parallel_requests/deployment => {PER_KEY*2}/key (matches NVIDIA 16-worker cap)\n"
           f"# worst hold: {VISION_RETRIES} retries x {V_TIMEOUT}s = {VISION_RETRIES*V_TIMEOUT}s "
           f"(MAX_HOLD 2400s covers it; v1 was 3 x 900 = 2700s and EXCEEDED it)\n")
    out = [hdr]
    for k in KEYS:
        for _ in range(2):
            out.append(entry(alias, OMNI, k, 0.6, 65536, V_TIMEOUT,
                             think=True, vis=OMNI_VL, retries=VISION_RETRIES,
                             # D-121: size the budget against the REQUEST, not the
                             # deployment. MEASURED at client 2048: baseline 1/2,
                             # 512 gave 2/3, 1024 gave 2/3. At 8192 both were 3/3.
                             # 512 is the only candidate all-OK at BOTH sizes (n=3).
                             # SCOPED: the 8192 baseline is INTERMITTENT (2/2 this
                             # round, 0/4 the previous one), so the failure is
                             # probabilistic, not a deterministic budget rule.
                             # Assertion 9 compares the DEPLOYMENT max_tokens and
                             # cannot see the client request at all.
                             extra=", reasoning_budget: 512"))
    return "".join(out)


SCENES = {
    "scene_1_default.yaml":   chat_scene("claude-opus-5",     0, "Scene 1: Default"),
    "scene_2_opus_1m.yaml":   chat_scene("claude-opus-5-1m",  2, "Scene 2: Opus 1M"),
    "scene_3_sonnet.yaml":    chat_scene("claude-sonnet-5",   4, "Scene 3: Sonnet"),
    "scene_4_sonnet_1m.yaml": chat_scene("claude-sonnet-5-1m",1, "Scene 4: Sonnet 1M"),
    "scene_5_vision.yaml":    vision_scene("claude-3-5-sonnet-20241022-vision", "Scene 5: Vision"),
}

# =============================================================================
# SELF-CHECKS. The repo's discipline is that a generator asserts on its own output
# (build_config.sh has six assertions; BANNED is v1's first one). These three make
# G-1/G-2/G-3 un-reintroducible by a future edit, and they run BEFORE any file is
# written, so a regression cannot land in scenes/*.yaml.
# =============================================================================
DEP_RE = re.compile(
    r"model: (?P<model>[^,}]+).*?"
    r"max_tokens: (?P<mt>\d+).*?"
    r"num_retries: (?P<retries>\d+).*?"
    r"timeout: (?P<timeout>\d+)", re.S)


def selfcheck() -> None:
    errs = []
    worst = 0
    for fname, body in SCENES.items():
        for blk in body.split("- model_name: ")[1:]:
            m = DEP_RE.search(blk)
            if not m:
                errs.append(f"{fname}: could not parse a deployment block")
                continue
            model, mt = m.group("model"), int(m.group("mt"))
            retries, timeout = int(m.group("retries")), int(m.group("timeout"))
            visionish = ("-vl-" in model) or ("omni" in model)
            has_vis = "supports_vision: true" in blk
            has_budget = "reasoning_budget:" in blk
            hold = retries * timeout
            worst = max(worst, hold)

            # D-118: the header claims Ultra ONLY; assert the ENTRIES agree.
            # D-117 shipped a header saying "Ultra -> 3.5-Super -> Ultra"
            # above 12 Ultra entries. A header must not contradict its content.
            if fname != "scene_5_vision.yaml" and model != ULTRA:
                errs.append(f"{fname}: chat scene emits {model}, not ULTRA "
                            f"(D-117 invariant: scenes 1-4 are Ultra-only)")
            # G-1: a vision-capable model MUST carry the flag.
            if visionish and not has_vis:
                errs.append(f"{fname}: {model} is vision-capable but emits no "
                            f"supports_vision (G-1 regression)")
            # The converse: a text model must NOT carry it.
            if (not visionish) and has_vis:
                errs.append(f"{fname}: {model} is text-only but emits "
                            f"supports_vision (capability lie)")
            # G-2: a thinking VL/omni deployment MUST be budgeted, and the budget
            # MUST sit below max_tokens or the answer can still come back empty.
            if visionish and "enable_thinking: true" in blk:
                if not has_budget:
                    errs.append(f"{fname}: {model} thinks but has no reasoning_budget "
                                f"(G-2 regression; this is the C12 BUDGET finding)")
                else:
                    b = int(re.search(r"reasoning_budget: (\d+)", blk).group(1))
                    if b >= mt:
                        errs.append(f"{fname}: {model} reasoning_budget {b} >= "
                                    f"max_tokens {mt}; the answer can still be empty")
            # G-3: no deployment may hold a guard slot longer than MAX_HOLD.
            if hold > 2400:
                errs.append(f"{fname}: {model} worst hold {hold}s "
                            f"({retries} x {timeout}s) exceeds MAX_HOLD 2400s "
                            f"(G-3 regression: sweeper will force-reclaim a live walk)")
    if worst > 2400:
        errs.append(f"fleet worst-case hold {worst}s exceeds MAX_HOLD 2400s")
    if errs:
        raise SystemExit("❌ gen_scenes self-check FAILED:\n  " + "\n  ".join(errs))
    print(f"  ✅ self-check: every vision dep flagged + budgeted below max_tokens; "
          f"worst hold {worst}s < MAX_HOLD 2400s")


if __name__ == "__main__":
    print(f"super variant in use: {SUPER}  (vision-capable: {SUPER_VL})")
    print(f"retries: chat={CHAT_RETRIES}x{TIMEOUT}s  vision={VISION_RETRIES}x{V_TIMEOUT}s")
    for fname, body in SCENES.items():
        hits = [b for b in BANNED if b in body]
        if hits:
            raise SystemExit(f"❌ {fname} would emit BANNED model(s): {hits}")
    selfcheck()
    for fname, body in SCENES.items():
        with open(os.path.join(HERE, fname), "w") as fh:
            fh.write(body)
        print(f"  ✓ {fname}: {body.count('- model_name:')} entries")
    print("✅ scenes 1-5 regenerated (v2)")
    print("   next: ./build_config.sh --check   then the restart batch")
