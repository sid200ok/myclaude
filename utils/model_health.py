#!/usr/bin/env python3
"""model_health -- READ-ONLY per-(key, model) access matrix. No mutation, no restart.

THREE BUCKETS, NEVER TWO. OK / UNUSABLE / INDETERMINATE, summing to the cell count.
MEASURED DEFECT this replaces: the first version reported "USABLE 4/33" while 62 of
198 cells (31%) had TIMED OUT. A timeout is not "no access". Re-probing key 1's ten
timeouts serially at 90s flipped TWO to OK -- one in 0.8s -- so the headline count
was wrong AND the 12-way/25s default had manufactured the timeout by contention.
Defaults are gentler now, and every TRANSPORT cell gets a bounded serial retry
before any verdict. Cells the retry budget cannot reach stay INDETERMINATE and are
counted as not_retried, never silently promoted to UNUSABLE.

TWO SCOPES.
  default        probe the models CONFIGURED in config.yaml (what we route to).
  --all-listed   ask each key what it LISTS, then probe every listed model on that
                 key. Answers "how much model access does each key have". A non-chat
                 model failing a chat probe is UNUSABLE-BY-CHAT, not "no access".

NOT AN AGENT, NOT A LEARNED MODEL, NOT A CONFIG WRITER. Nothing to infer: a bounded
HTTP probe answers it. LiteLLM reads config.yaml at BOOT; --reload exists but is
dev-only and restarts the worker, which resets the guard's PROCESS-LOCAL semaphores.
The DB-backed admin API needs database_url, unset here. So this tool REPORTS only.

SAFETY. Keys read from .env in-process; never printed, never in argv, never in the
report. Report holds ids, counts and error CLASSES only, 0600, outside the repo.

EXIT 0 report written | 3 UNKNOWN (no keys/models) | 2 usage
"""
import argparse, concurrent.futures as cf, json, os, re, sys, time
import urllib.error, urllib.request

API = "https://integrate.api.nvidia.com/v1"
UNUSABLE = {"MODEL-NOT-FOUND", "OTHER-404", "OTHER-400", "AUTH"}
INDET = {"TRANSPORT", "SAFETY", "RATE"}


def repo():
    return os.environ.get("MYCLAUDE_DIR") or os.environ.get("MYCLAUDE_INSTALL_DIR") \
        or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def keys_of(r):
    out = {}
    p = os.path.join(r, ".env")
    if not os.path.isfile(p):
        return out
    for line in open(p, encoding="utf-8", errors="replace"):
        m = re.match(r"^NVIDIA_API_KEY_(\d+)=(.+)$", line.strip())
        if m:
            out[int(m.group(1))] = m.group(2).strip().strip('"').strip("'")
    return out


def models_of(r):
    import yaml
    c = yaml.safe_load(open(os.path.join(r, "config.yaml"), encoding="utf-8"))
    return sorted({m["litellm_params"]["model"].replace("nvidia_nim/", "")
                   for m in c.get("model_list") or []})


def catalog_of(key, timeout):
    """One call, both facts: the id list AND the provider's own model_type.
    MEASURED: model_type publishes only None and 'vlm', so it CANNOT separate chat
    from non-chat -- the persistent-timeout hypothesis stays unobserved. It DOES
    identify vision-capable models, which is recorded rather than left unused."""
    req = urllib.request.Request(API + "/models",
                                 headers={"Authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as x:
            recs = json.load(x).get("data", [])
        ids = sorted({m["id"] for m in recs})
        types = {m["id"]: (m.get("model_type") or "") for m in recs}
        return ids, types
    except Exception:
        return [], {}


def classify(code, body):
    if code == 200: return "OK"
    if "Not found for account" in body: return "MODEL-NOT-FOUND"
    if "safety screening" in body or "classifier timed out" in body: return "SAFETY"
    if code in (401, 403): return "AUTH"
    if code == 429: return "RATE"
    if code == 0: return "TRANSPORT"
    return "OTHER-%s" % code


# D-212: retry_plan is PURE so it can be tested with planted populations. The
# warning it feeds was never exercised by the shipped proof: the configured scope
# produced ZERO transport cells, so the whole retry block was skipped and the gate
# checked only that the string existed in the source. Presence is not behaviour.
def retry_plan(pend, timeout, budget):
    """(required_seconds, cells_covered, short_by). Waves of two."""
    # D-213: zero time covers ZERO cells. The old branch returned covered=pend,
    # claiming full coverage with no time at all -- and no planted plan used a
    # non-positive timeout, so it was untested.
    if timeout <= 0:
        return 0, 0, 0
    need = ((pend + 1) // 2) * timeout
    covered = min(pend, (budget // timeout) * 2)
    return need, covered, max(0, need - budget)


# D-215: the LOOP is a function with an INJECTED probe and clock, so its
# accounting can be proven on planted populations. MEASURED DEFECT: the previous
# proof ran on ZERO pending cells -- 0+0==0 cannot fail -- and the archive on disk
# still carried the pre-counter schema. retry_plan was pure; the loop, where the
# bug actually lived, was not testable at all.
def run_retry(pend, call, timeout, budget, wave=2, clock=None):
    """(updates, attempted, not_retried). call(model, key, timeout) -> (verdict, secs).

    A wave STARTS whenever elapsed < budget, regardless of whether it will finish,
    so attempts can exceed (budget//timeout)*2. That is why coverage is measured
    here and only ESTIMATED by retry_plan.
    """
    clock = clock or time.time
    deadline = clock() + budget
    updates, attempted, not_retried = {}, 0, 0
    i = 0
    while i < len(pend):
        if clock() >= deadline:
            not_retried = len(pend) - i
            break
        w = pend[i:i + wave]
        with cf.ThreadPoolExecutor(max_workers=max(1, wave)) as ex:
            fu = {ex.submit(call, m, k, timeout): (m, k) for m, k in w}
            for f in cf.as_completed(fu):
                m, k = fu[f]
                updates[(m, k)] = f.result()
        attempted += len(w)
        i += wave
    return updates, attempted, not_retried


# D-218: usable is a BOUND, not a count. A model needs OK on EVERY key to be
# confirmed, so one unmeasured cell excludes it without ruling it out. MEASURED:
# 54 INDETERMINATE cells beside a headline of "3 of 33" -- a lower bound printed
# as a measurement. confirmed = OK everywhere; possible = no key ruled it out.
UNMEASURED = {"TRANSPORT", "SAFETY", "RATE"}


def usable_bounds(per, nkeys):
    """(confirmed, possible) model-id lists. per: model -> {verdict: count}."""
    conf, poss = [], []
    for m, v in sorted(per.items()):
        other = set(v) - {"OK"}
        if v.get("OK", 0) == nkeys:
            conf.append(m); poss.append(m)
        elif not (other - UNMEASURED) and sum(v.values()) == nkeys:
            poss.append(m)
    return conf, poss


def bucket(v):
    return "OK" if v == "OK" else "UNUSABLE" if v in UNUSABLE else "INDETERMINATE"


def probe(model, key, timeout):
    body = json.dumps({"model": model, "max_tokens": 8,
                       "messages": [{"role": "user", "content": "ping"}]}).encode()
    req = urllib.request.Request(API + "/chat/completions", data=body,
                                 headers={"Authorization": "Bearer " + key,
                                          "Content-Type": "application/json"})
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as x:
            x.read(256); return classify(x.status, ""), round(time.time() - t0, 1)
    except urllib.error.HTTPError as e:
        return classify(e.code, e.read().decode("utf-8", "replace")), round(time.time() - t0, 1)
    except Exception as e:
        return classify(0, type(e).__name__), round(time.time() - t0, 1)


def main():
    ap = argparse.ArgumentParser(description="read-only per-key model access matrix")
    ap.add_argument("--all-listed", action="store_true")
    ap.add_argument("--timeout", type=int, default=0, help="first-pass seconds (0=derive)")
    ap.add_argument("--workers", type=int, default=0, help="first-pass concurrency (0=derive)")
    ap.add_argument("--no-retry", action="store_true", help="skip the serial TRANSPORT retry")
    ap.add_argument("--retry-timeout", type=int, default=90)
    ap.add_argument("--retry-budget", type=int, default=600, help="wall-clock cap for the retry pass")
    ap.add_argument("--quick", action="store_true", help="key 1 only")
    ap.add_argument("--json", metavar="PATH")
    ap.add_argument("--selftest", action="store_true",
                    help="planted-verdict controls for bucket(); needs no keys")
    a = ap.parse_args()
    # D-213: --retry-timeout 0 reached urlopen(timeout=0). Negative budgets made
    # covered negative. 0 is legal for --timeout/--workers (means "derive") and for
    # --retry-budget (means "no retry"); it is NOT legal for a per-call timeout.
    for nm, v in (("--timeout", a.timeout), ("--workers", a.workers),
                  ("--retry-timeout", a.retry_timeout), ("--retry-budget", a.retry_budget)):
        if v < 0:
            ap.error("%s must be >= 0 (got %d)" % (nm, v))
    if a.retry_timeout < 1:
        ap.error("--retry-timeout must be >= 1 (got %d)" % a.retry_timeout)
    if a.selftest:
        # D-211: the accounting sum is true BY CONSTRUCTION (one probe per cell),
        # so it catches dropped rows, never a mislabel. These planted verdicts are
        # the only thing that can prove the classification, including the
        # fail-safe: an unknown verdict must land in INDETERMINATE, not UNUSABLE.
        cases = [("OK", "OK"), ("MODEL-NOT-FOUND", "UNUSABLE"),
                 ("OTHER-404", "UNUSABLE"), ("OTHER-400", "UNUSABLE"),
                 ("AUTH", "UNUSABLE"), ("TRANSPORT", "INDETERMINATE"),
                 ("SAFETY", "INDETERMINATE"), ("RATE", "INDETERMINATE"),
                 ("NEVER-SEEN-XYZ", "INDETERMINATE")]
        bad = 0
        for v, want in cases:
            got = bucket(v)
            good = got == want
            bad += 0 if good else 1
            print("   %-16s -> %-14s want %-14s %s"
                  % (v, got, want, "OK" if good else "MISMATCH"))
        # D-212: the budget branch, proven on PLANTED populations. The live proof
        # could not reach it (zero transport cells), so these are the only rows
        # that can fail if the arithmetic or the shortfall test regresses.
        plans = [(60, 90, 480, 2700, 10, 2220),
                 (59, 90, 2700, 2700, 59, 0),
                 (2, 90, 180, 90, 2, 0),
                 (1, 90, 90, 90, 1, 0),
                 (0, 90, 480, 0, 0, 0),
                 (5, 0, 480, 0, 0, 0),
                 (5, 90, 0, 270, 0, 270)]
        for pend, to, bud, wneed, wcov, wshort in plans:
            need, cov, short = retry_plan(pend, to, bud)
            good = (need, cov, short) == (wneed, wcov, wshort)
            bad += 0 if good else 1
            print("   plan(%d,%d,%d) -> need=%d cov=%d short=%d  %s"
                  % (pend, to, bud, need, cov, short, "OK" if good else "MISMATCH"))
        # D-215: the LOOP on PLANTED populations with an injected clock. The clock
        # models the real timeline: deadline read at t=0, then a check before each
        # wave at t=(n-1)*timeout. These reproduce the MEASURED cases exactly --
        # (54,90,120) attempts 4 not 2, and (5,90,30) attempts 2 not 0.
        def fake_clock(to):
            n = [0]
            def c():
                v = max(0, n[0] - 1) * to
                n[0] += 1
                return float(v)
            return c
        loops = [(54, 90, 120, 4, 50), (5, 90, 30, 2, 3),
                 (5, 90, 180, 4, 1), (5, 90, 0, 0, 5),
                 (0, 90, 120, 0, 0), (4, 90, 1000, 4, 0),
                 # D-216: the --no-retry equivalence on the REAL population size.
                 (54, 40, 0, 0, 54)]
        for np_, to, bud, wa, wn in loops:
            pop = [("m%d" % j, 1) for j in range(np_)]
            upd, ga, gn = run_retry(pop, lambda m, k, t: ("TRANSPORT", float(t)),
                                    to, bud, clock=fake_clock(to))
            good = (ga, gn) == (wa, wn) and ga + gn == np_
            bad += 0 if good else 1
            print("   loop(%d,%d,%d) -> attempted=%d not_retried=%d  %s"
                  % (np_, to, bud, ga, gn, "OK" if good else "MISMATCH"))
        upd, ga, gn = run_retry([("m0", 1)], lambda m, k, t: ("OK", 0.1),
                                90, 120, clock=fake_clock(90))
        good = upd.get(("m0", 1), ("", 0))[0] == "OK" and ga == 1 and gn == 0
        bad += 0 if good else 1
        print("   loop flip -> %s  %s" % (upd.get(("m0", 1)), "OK" if good else "MISMATCH"))
        # D-218: the bounds on planted populations. "b" is the row that proves
        # the headline was a lower bound: 5 OK + 1 unmeasured is NOT confirmed and
        # NOT ruled out. "c" has one UNUSABLE, so it is excluded from BOTH.
        pp = {"a": {"OK": 6}, "b": {"OK": 5, "TRANSPORT": 1},
              "c": {"OK": 5, "OTHER-404": 1}, "d": {"TRANSPORT": 6}}
        for name, pop, nk, wc, wp in (
                ("mixed", pp, 6, ["a"], ["a", "b", "d"]),
                ("all-ok", {"a": {"OK": 6}}, 6, ["a"], ["a"]),
                ("ruled-out", {"c": {"OK": 5, "OTHER-404": 1}}, 6, [], []),
                ("empty", {}, 6, [], []),
                ("one-key", {"a": {"OK": 1}}, 1, ["a"], ["a"])):
            c, p = usable_bounds(pop, nk)
            good = c == wc and p == wp
            bad += 0 if good else 1
            print("   bounds(%s) -> confirmed=%s possible=%s  %s"
                  % (name, c, p, "OK" if good else "MISMATCH"))
        print("MODEL_HEALTH_SELFTEST=%s" % ("PASS" if bad == 0 else "FAIL"))
        return 0 if bad == 0 else 1
    r = repo()
    ks = keys_of(r)
    if a.quick:
        ks = {k: v for k, v in ks.items() if k == 1}
    if not ks:
        print("MODEL_HEALTH=UNKNOWN (no keys)"); return 3

    per_key_listed, jobs, mtypes = {}, [], {}
    if a.all_listed:
        to = a.timeout or 45
        wk = a.workers or 6          # was 12: contention manufactured timeouts
        for k in sorted(ks):
            per_key_listed[k], t = catalog_of(ks[k], 40)
            mtypes.update(t)
            print("   key%d lists %d model(s)" % (k, len(per_key_listed[k])))
            jobs += [(m, k) for m in per_key_listed[k]]
        ms = sorted({m for m, _ in jobs})
    else:
        to = a.timeout or 45
        wk = a.workers or 4
        ms = models_of(r)
        jobs = [(m, k) for m in ms for k in sorted(ks)]
    if not jobs:
        print("MODEL_HEALTH=UNKNOWN (keys=%d models=%d)" % (len(ks), len(ms))); return 3

    print("== model_health (read-only; no config write, no restart) ==")
    print("   scope=%s calls=%d workers=%d per-call=%ds"
          % ("all-listed" if a.all_listed else "configured", len(jobs), wk, to))

    res = {}
    with cf.ThreadPoolExecutor(max_workers=max(1, wk)) as ex:
        fut = {ex.submit(probe, m, ks[k], to): (m, k) for m, k in jobs}
        for f in cf.as_completed(fut):
            m, k = fut[f]
            res[(m, k)] = f.result()

    # BOUNDED SERIAL RETRY. A timeout is not a verdict. Waves of two, so the total
    # is bounded by retry_budget + retry_timeout; unreached cells stay INDETERMINATE.
    pend = [(m, k) for (m, k), (v, _) in res.items() if v == "TRANSPORT"]
    # D-214: attempted is MEASURED, not predicted. The loop starts a wave
    # whenever elapsed < budget, so it can attempt MORE than (budget//timeout)*2
    # -- and latency changes how many waves fit. The old report presented that
    # formula as covered_cells, and 2 + 50 did not sum to the 54 pending.
    flipped = attempted = not_retried = 0
    # D-216: --no-retry IS budget 0. The unconditional accounting assertion added
    # by D-214 fired on this legitimate flag: the block was skipped, so attempted
    # and not_retried stayed 0 while pending was non-zero, and the tool exited 1
    # claiming the report was incomplete. Its only proof had pending=0, so 0+0==0
    # could not fail. Routing --no-retry through budget 0 reuses the path already
    # proven by the planted (5,90,0) row: no wave starts, every cell is NOT RETRIED.
    eff_budget = 0 if a.no_retry else a.retry_budget
    if pend:
        if a.no_retry:
            print("   retry SKIPPED (--no-retry): %d TRANSPORT cell(s) stay INDETERMINATE"
                  % len(pend))
        else:
            need, covered, short = retry_plan(len(pend), a.retry_timeout, a.retry_budget)
            print("   retrying %d TRANSPORT cell(s) serially, %ds each, budget %ds"
                  % (len(pend), a.retry_timeout, a.retry_budget))
            print("   required for ALL of them: %ds (waves of 2)" % need)
            if short:
                print("   WARNING: budget covers ~%d of %d cells. Raise it with:"
                      % (covered, len(pend)))
                print("            --retry-budget %d" % need)
        upd, attempted, not_retried = run_retry(
            pend, lambda m, k, to: probe(m, ks[k], to),
            a.retry_timeout, eff_budget)
        for (m, k), (v, sec) in upd.items():
            if v == "OK" and res[(m, k)][0] != "OK":
                flipped += 1
            res[(m, k)] = (v, sec)
    racc = (attempted + not_retried == len(pend))
    print("   retry: pending=%d attempted=%d not-retried=%d FLIPPED-TO-OK=%d  sums=%s"
          % (len(pend), attempted, not_retried, flipped, racc))
    if not racc:
        print("   WARNING: retry accounting does NOT reconcile -- report is incomplete")

    rows = [{"model": m, "key": k, "verdict": res[(m, k)][0],
             "seconds": res[(m, k)][1], "bucket": bucket(res[(m, k)][0])}
            for (m, k) in sorted(res)]
    per, bykey = {}, {}
    for x in rows:
        per.setdefault(x["model"], {}).setdefault(x["verdict"], 0)
        per[x["model"]][x["verdict"]] += 1
        b = bykey.setdefault(x["key"], {"OK": 0, "UNUSABLE": 0, "INDETERMINATE": 0})
        b[x["bucket"]] += 1

    print("   -- PER KEY: OK / UNUSABLE / INDETERMINATE (must sum to the cell count) --")
    sums_ok = True
    for k in sorted(bykey):
        b = bykey[k]; tot = sum(b.values())
        want = len(per_key_listed.get(k, ms))
        good = tot == want
        sums_ok = sums_ok and good
        print("      key%d  OK=%-2d UNUSABLE=%-2d INDETERMINATE=%-2d  of %d  sums=%s"
              % (k, b["OK"], b["UNUSABLE"], b["INDETERMINATE"], want, good))
    print("   ACCOUNTING SUMS : %s" % sums_ok)
    print("   -- PER MODEL --")
    for m in ms:
        d = per.get(m, {}); ok = d.get("OK", 0)
        print("      %-46s OK %d/%d  %s" % (m.split("/")[-1], ok, len(ks),
              " ".join("%s=%d" % (k2, v) for k2, v in sorted(d.items()) if k2 != "OK") or "all keys"))
    usable, maybe = usable_bounds(per, len(ks))
    # D-214: --quick tests ONE key. "every key" without the population overstates.
    print("   USABLE ON EVERY KEY TESTED (%d key%s) : CONFIRMED %d, UP TO %d, of %d"
          % (len(ks), "" if len(ks) == 1 else "s", len(usable), len(maybe), len(ms)))
    print("      %d model(s) have UNMEASURED cells; they are neither usable nor unusable"
          % (len(maybe) - len(usable)))

    st = os.environ.get("MYCLAUDE_STATE_DIR") or os.path.join(
        os.path.expanduser("~"), ".local", "state", "myclaude")
    os.makedirs(st, exist_ok=True); os.chmod(st, 0o700)
    # D-213: a scope-named archive beside the canonical latest. MEASURED: two
    # cheap configured-scope proofs OVERWROTE the 198-cell all-listed matrix the
    # owner had asked for, because both scopes wrote one fixed path.
    out = a.json or os.path.join(st, "model-health.json")
    # D-217: the archive key must include the KEY POPULATION. D-213 keyed it on
    # scope alone, so every --quick --all-listed proof (1 key, 33 cells) overwrote
    # the full 6-key 198-cell matrix -- the same cheap-run-destroys-expensive-result
    # defect D-213 recorded, reintroduced by its own naming.
    arch = os.path.join(st, "model-health.%s.k%d.json"
                        % ("all-listed" if a.all_listed else "configured", len(ks)))
    doc = {"generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "scope": "all-listed" if a.all_listed else "configured",
           "keys": len(ks), "models": len(ms), "cells": len(rows),
           "accounting_sums": sums_ok,
           "retry": {"pending": len(pend), "attempted": attempted,
                     "skipped": bool(a.no_retry),
                     "not_retried": not_retried, "flipped_to_ok": flipped,
                     "accounting_sums": (attempted + not_retried == len(pend)),
                     # D-217: the EFFECTIVE budget governs the run; the requested
                     # one is only an input. MEASURED: the report said budget=600
                     # and predicted 9 covered while skipped=True and attempted=0,
                     # so a reader would diagnose a failure that never happened.
                     "timeout": a.retry_timeout,
                     "budget_requested": a.retry_budget,
                     "budget_effective": eff_budget,
                     "required_seconds": retry_plan(len(pend), a.retry_timeout, a.retry_budget)[0],
                     "required_note": "what retrying ALL of them needs; independent of budget",
                     "predicted_covered_cells": retry_plan(len(pend), a.retry_timeout, eff_budget)[1],
                     "prediction_note": "predicted_covered_cells is an ESTIMATE from "
                                        "(budget_effective//timeout)*2; attempted is what ran"},
           "per_key": {str(k): v for k, v in bykey.items()},
           "per_key_listed_count": {str(k): len(v) for k, v in per_key_listed.items()},
           # D-213: SETS, not counts. The shipped test compared len(v), so six
           # keys listing 33 DIFFERENT models each would still report True. The
           # name promises identity; the test must perform it.
           "listings_identical": (len({tuple(sorted(v)) for v in per_key_listed.values()}) == 1
                                  if per_key_listed else None),
           "listed_union": sorted({m for v in per_key_listed.values() for m in v}),
           "model_types": mtypes,
           "vision_capable": sorted(m for m, t in mtypes.items() if t == "vlm"),
           "type_discriminator_note": "model_type publishes only None/vlm; it does NOT separate chat from non-chat",
           "usable_on_every_key": usable,
           "usable_upper_bound": maybe,
           "bounds_note": "usable_on_every_key is a LOWER bound (OK on every key); "
                          "usable_upper_bound adds models no key ruled out",
           "summary": per, "rows": rows,
           "note": "read-only; INDETERMINATE is not UNUSABLE; config.yaml NOT written; nothing restarted"}
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, indent=2, sort_keys=True); fh.write("\n")
    os.chmod(out, 0o600)
    if os.path.abspath(arch) != os.path.abspath(out):
        with open(arch, "w", encoding="utf-8") as fh:
            json.dump(doc, fh, indent=2, sort_keys=True); fh.write("\n")
        os.chmod(arch, 0o600)
    # D-218: D-217 changed NEW names and left the OLD ones on disk. MEASURED:
    # model-health.all-listed.json held keys=1 cells=33 under a name promising the
    # full matrix, so a glob still read the truncated report. Rename each legacy
    # artifact to carry ITS OWN recorded population and a .legacy marker. Nothing
    # is deleted; the name stops overstating the content.
    for _scope in ("all-listed", "configured"):
        _old = os.path.join(st, "model-health.%s.json" % _scope)
        if not os.path.isfile(_old):
            continue
        try:
            _k = json.load(open(_old)).get("keys")
        except Exception:
            _k = None
        if isinstance(_k, int):
            _new = os.path.join(st, "model-health.%s.k%d.legacy.json" % (_scope, _k))
            if os.path.abspath(_new) != os.path.abspath(_old) and not os.path.exists(_new):
                os.replace(_old, _new)
                print("   retired legacy -> %s" % os.path.basename(_new))
    print("   report -> %s (0600, outside the repo)" % out)
    print("   archive-> %s" % arch)
    print("MODEL_HEALTH=REPORTED")
    retry_ok = (attempted + not_retried == len(pend))
    print("   RETRY ACCOUNTING : %s" % retry_ok)
    return 0 if (sums_ok and retry_ok) else 1


if __name__ == "__main__":
    sys.exit(main())
