#!/usr/bin/env python3
"""model_health -- READ-ONLY per-(key, model) access matrix. No mutation, no restart.

WHY THIS EXISTS. The provider withdraws models without notice: measured, every
Ultra deployment 404s while three other upstreams answer on every key. The router
already handles that PER REQUEST via allowed_fails/cooldown_time plus the fallback
chains. What was missing is a PERSISTENT per-key picture an operator can read.

TWO SCOPES.
  default        probe the models CONFIGURED in config.yaml (what we route to).
  --all-listed   ask each key what it LISTS, then probe every listed model on that
                 key. This answers "how much model access does each key have".
                 Listing is not usable: a chat probe against a non-chat model
                 legitimately fails, and that is a correct answer, not a bug.

NOT AN AGENT, NOT A LEARNED MODEL, NOT A CONFIG WRITER. There is no training data
and nothing to infer: a bounded HTTP probe answers the question exactly. LiteLLM
reads config.yaml at BOOT and the DB-backed admin API needs database_url, which
this install does not set, so a background config writer would produce a file the
running proxy never reads. This tool REPORTS and stops.

SAFETY. Keys are read from .env in-process; never printed, never in argv, never
written to the report. The report holds model ids, counts and error CLASSES only,
mode 0600, outside the repo.

EXIT 0 report written | 3 UNKNOWN (no keys/models) | 2 usage
"""
import argparse, concurrent.futures as cf, json, os, re, sys, time
import urllib.error, urllib.request

API = "https://integrate.api.nvidia.com/v1"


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


def listed_of(key, timeout):
    req = urllib.request.Request(API + "/models",
                                 headers={"Authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as x:
            return sorted({m["id"] for m in json.load(x).get("data", [])})
    except Exception:
        return []


def classify(code, body):
    if code == 200: return "OK"
    if "Not found for account" in body: return "MODEL-NOT-FOUND"
    if "safety screening" in body or "classifier timed out" in body: return "SAFETY"
    if code in (401, 403): return "AUTH"
    if code == 429: return "RATE"
    if code == 0: return "TRANSPORT"
    return "OTHER-%s" % code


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
    ap.add_argument("--all-listed", action="store_true",
                    help="probe every model each key LISTS, not just the configured ones")
    ap.add_argument("--timeout", type=int, default=0, help="per-call seconds (0 = derive)")
    ap.add_argument("--workers", type=int, default=0, help="concurrency (0 = derive)")
    ap.add_argument("--quick", action="store_true", help="key 1 only")
    ap.add_argument("--json", metavar="PATH", help="report path (default: state dir)")
    a = ap.parse_args()
    r = repo()
    ks = keys_of(r)
    if a.quick:
        ks = {k: v for k, v in ks.items() if k == 1}
    if not ks:
        print("MODEL_HEALTH=UNKNOWN (no keys)"); return 3

    per_key_listed, jobs = {}, []
    if a.all_listed:
        to = a.timeout or 25
        wk = a.workers or 12
        for k in sorted(ks):
            per_key_listed[k] = listed_of(ks[k], 40)
            print("   key%d lists %d model(s)" % (k, len(per_key_listed[k])))
            jobs += [(m, k) for m in per_key_listed[k]]
        ms = sorted({m for m, _ in jobs})
    else:
        to = a.timeout or 45
        wk = a.workers or 6
        ms = models_of(r)
        jobs = [(m, k) for m in ms for k in sorted(ks)]
    if not jobs:
        print("MODEL_HEALTH=UNKNOWN (keys=%d models=%d)" % (len(ks), len(ms))); return 3

    worst = (len(jobs) + wk - 1) // wk * to
    print("== model_health (read-only; no config write, no restart) ==")
    print("   scope=%s calls=%d workers=%d per-call=%ds worst-case~%ds"
          % ("all-listed" if a.all_listed else "configured", len(jobs), wk, to, worst))

    rows = []
    with cf.ThreadPoolExecutor(max_workers=max(1, wk)) as ex:
        fut = {ex.submit(probe, m, ks[k], to): (m, k) for m, k in jobs}
        for f in cf.as_completed(fut):
            m, k = fut[f]
            v, s = f.result()
            rows.append({"model": m, "key": k, "verdict": v, "seconds": s})
    rows.sort(key=lambda x: (x["model"], x["key"]))

    per, bykey = {}, {}
    for x in rows:
        per.setdefault(x["model"], {}).setdefault(x["verdict"], 0)
        per[x["model"]][x["verdict"]] += 1
        bykey.setdefault(x["key"], {}).setdefault(x["verdict"], 0)
        bykey[x["key"]][x["verdict"]] += 1

    print("   -- PER KEY: usable model access --")
    for k in sorted(bykey):
        d = bykey[k]; ok = d.get("OK", 0); tot = sum(d.values())
        print("      key%d  USABLE %d/%d  %s" % (k, ok, tot,
              " ".join("%s=%d" % (k2, v) for k2, v in sorted(d.items()) if k2 != "OK") or "all"))
    print("   -- PER MODEL --")
    for m in ms:
        d = per.get(m, {}); ok = d.get("OK", 0)
        print("      %-46s OK %d/%d  %s" % (m.split("/")[-1], ok, len(ks),
              " ".join("%s=%d" % (k2, v) for k2, v in sorted(d.items()) if k2 != "OK") or "all keys"))
    usable = [m for m in ms if per.get(m, {}).get("OK", 0) == len(ks)]
    print("   USABLE ON EVERY KEY : %d of %d" % (len(usable), len(ms)))

    st = os.environ.get("MYCLAUDE_STATE_DIR") or os.path.join(
        os.path.expanduser("~"), ".local", "state", "myclaude")
    os.makedirs(st, exist_ok=True); os.chmod(st, 0o700)
    out = a.json or os.path.join(st, "model-health.json")
    doc = {"generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "scope": "all-listed" if a.all_listed else "configured",
           "keys": len(ks), "models": len(ms),
           "per_key": {str(k): v for k, v in bykey.items()},
           "per_key_listed_count": {str(k): len(v) for k, v in per_key_listed.items()},
           "usable_on_every_key": usable, "summary": per, "rows": rows,
           "note": "read-only report; config.yaml is NOT written and nothing is restarted"}
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, indent=2, sort_keys=True); fh.write("\n")
    os.chmod(out, 0o600)
    print("   report -> %s (0600, outside the repo)" % out)
    print("MODEL_HEALTH=REPORTED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
