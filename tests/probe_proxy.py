#!/usr/bin/env python3
"""tests/probe_proxy.py v3 -- evidence-grade proxy probe. Nothing is typed twice.

WHY v3 (each change earned by a measurement on 2027-01-02)
  P-1 §5 TYPED THE WRONG LIMITER. The header said "30r/m burst=10" while the live
      zone is 240r/m burst=60 nodelay. With nodelay, burst+1 = 61 requests pass in
      one instant; the probe fired 14, saw zero 429, and printed "limit_req_zone
      may not be in http{}" -- a FALSE diagnosis of a working limiter. v3 DERIVES
      rate/burst from the live nginx files (fallback: the repo writers, source
      named) and fires above the derived threshold. It uses GET /v1/models, which
      is inside the same location and zone but costs NO upstream call.
  P-2 §4 TYPED "cap=2". The real ceiling is 16/key x N = 96 global, so burst=8 is
      ONE wave and a ~1x latency ratio is CORRECT -- not "the cap was not engaged".
      v3 derives the cap and prints the expected wave count.
  P-3 §1 COUNTED AN UPSTREAM OUTAGE AS OUR FAILURE. The vision alias returns the
      provider's safety-503; doctor 5b classifies that as an outage, this probe
      called it a FAILURE. v3 attributes it and reports WARN, never FAIL.
  P-4 THE PASTE PATH WAS NEVER PROBED END TO END. §1 used a REMOTE image URL, and
      the guard deliberately leaves remote URLs to the provider (SSRF + latency),
      so that test can never exercise the local circuit. v3 adds §6: a FRESH
      rendered number sent as an INLINE base64 image through the running edge, in
      BOTH wire shapes, asserting the digits come back and that guard.log records
      the transform in the RUNNING process. That is the owner's acceptance test.

EXIT 0 pass | 1 a real failure | 3 nothing measurable
USAGE
  python3 tests/probe_proxy.py --selftest
  python3 tests/probe_proxy.py                 # full
  python3 tests/probe_proxy.py --guard-only    # §4 only
  python3 tests/probe_proxy.py --burst 160     # saturate the guard
"""
import argparse, base64, json, os, re, subprocess, sys, tempfile, time
import urllib.error, urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHAT = ["claude-opus-5", "claude-opus-5-1m", "claude-sonnet-5", "claude-sonnet-5-1m", "claude-haiku-5"]
PICKER = "claude-opus-5-5"          # what Claude Code actually sends
VIS = "claude-3-5-sonnet-20241022-vision"
IMG_URL = "https://assets.ngc.nvidia.com/products/api-catalog/phi-3-5-vision/example1b.jpg"
SAFETY = re.compile(r"safety screening|content safety", re.I)
TOOLS = [{"type": "function", "function": {
    "name": "read_file", "description": "Read a file from disk",
    "parameters": {"type": "object", "properties": {"path": {"type": "string"}},
                   "required": ["path"]}}}]


# ---------------------------------------------------------------- pure helpers
def parse_rate_burst(limit_txt, site_txt):
    """DERIVED, never typed. Returns None when no zone is present."""
    m = re.search(r"limit_req_zone\s+\S+\s+zone=(\w+):\S+\s+rate=(\d+)r/([sm]);", limit_txt)
    if not m:
        return None
    zone, n, unit = m.group(1), int(m.group(2)), m.group(3)
    b = re.search(r"limit_req\s+zone=%s\s+burst=(\d+)(\s+nodelay)?" % re.escape(zone), site_txt)
    burst = int(b.group(1)) if b else 0
    nodelay = bool(b and b.group(2))
    return {"zone": zone, "rate_per_min": n if unit == "m" else n * 60,
            "rps": n / 60.0 if unit == "m" else float(n), "burst": burst,
            "nodelay": nodelay, "immediate": burst + 1 if nodelay else burst}


def waves(n, cap):
    return (n + cap - 1) // cap if cap > 0 else 0


def digits(s):
    return "".join(c for c in (s or "") if c.isdigit())


def nginx_cfg():
    """Live files first (0644, no sudo). Fallback: the repo writers. Source named."""
    live_l = "/etc/nginx/conf.d/myclaude-limit.conf"
    live_s = "/etc/nginx/sites-available/myclaude"
    try:
        return parse_rate_burst(open(live_l).read(), open(live_s).read()), "live nginx files"
    except OSError:
        pass
    try:
        src = open(os.path.join(BASE, "myclaude.sh")).read()
        lim = src.split("<< LIMIT_EOF", 1)[1].split("\nLIMIT_EOF", 1)[0]
        sit = src.split("<< NGINX_EOF", 1)[1].split("\nNGINX_EOF", 1)[0]
        return parse_rate_burst(lim.replace("\\$", "$"), sit.replace("\\$", "$")), "repo writer myclaude.sh"
    except Exception:
        return None, "unavailable"


def caps():
    """Per-key cap x key count from the UNIT env and keys.sh -- never typed."""
    per = None
    try:
        r = subprocess.run(["systemctl", "show", "myclaude", "-p", "Environment", "--value"],
                           capture_output=True, text=True, timeout=15)
        m = re.search(r"MYCLAUDE_MAX_INFLIGHT=(\d+)", r.stdout or "")
        if m:
            per = int(m.group(1))
    except Exception:
        pass
    n = None
    try:
        k = subprocess.run(["bash", os.path.join(BASE, "utils", "keys.sh"), "count"],
                           capture_output=True, text=True, timeout=15)
        v = (k.stdout or "").strip()
        if v.isdigit() and int(v) >= 1:
            n = int(v)
    except Exception:
        pass
    if per is None:
        g = os.path.join(BASE, "concurrency_guard.py")
        m = re.search(r'MYCLAUDE_MAX_INFLIGHT",\s*"(\d+)"', open(g).read())
        per = int(m.group(1)) if m else None
    return per, n, (per * n if per and n else None)


def ctx():
    p = os.path.join(BASE, ".env")
    raw = open(p, "rb").read().decode("utf-8-sig", "replace").replace("\r\n", "\n")
    for line in raw.splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1); v = v.strip()
            if len(v) > 1 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            os.environ.setdefault(k.strip(), v)
    mk = os.environ.get("LITELLM_MASTER_KEY", "")
    if not mk:
        sys.exit("LITELLM_MASTER_KEY empty -- source tests/env.sh first")
    np_ = open(os.path.join(BASE, ".nginx_port")).read().strip()
    lp = open(os.path.join(BASE, ".litellm_port")).read().strip()
    return np_, lp, mk


def http(url, mk, payload=None, timeout=180, method=None):
    """One call. Headers carry the key; argv never does."""
    hdrs = {"x-api-key": mk, "Authorization": "Bearer " + mk, "Content-Type": "application/json"}
    if payload is not None:
        hdrs["Accept"] = "text/event-stream" if payload.get("stream") else "application/json"
    res = {"ok": False, "verdict": "?", "content": "", "reasoning": "", "tool_calls": None,
           "chunks": 0, "done": False, "lat": 0.0, "err": "", "body": "", "model": ""}
    tmap = {}
    t0 = time.time()
    try:
        data = json.dumps(payload).encode() if payload is not None else None
        req = urllib.request.Request(url, data=data, headers=hdrs,
                                     method=method or ("POST" if data else "GET"))
        with urllib.request.urlopen(req, timeout=timeout) as r:
            if payload is not None and payload.get("stream"):
                for raw in r:
                    line = raw.decode("utf-8", "replace").strip()
                    if not line.startswith("data:"):
                        continue
                    c = line[5:].strip()
                    if c == "[DONE]":
                        res["done"] = True; break
                    res["chunks"] += 1
                    try:
                        d = json.loads(c)
                    except Exception:
                        continue
                    res["model"] = d.get("model") or res["model"]
                    for ch in d.get("choices") or []:
                        dl = ch.get("delta") or {}
                        res["content"] += dl.get("content") or ""
                        res["reasoning"] += dl.get("reasoning_content") or ""
                        for tc in dl.get("tool_calls") or []:
                            s = tmap.setdefault(tc.get("index", 0), {"name": "", "args": ""})
                            f = tc.get("function") or {}
                            s["name"] += f.get("name") or ""
                            s["args"] += f.get("arguments") or ""
                    for b in d.get("content") or []:
                        if isinstance(b, dict) and b.get("type") == "text":
                            res["content"] += b.get("text") or ""
            else:
                txt = r.read().decode("utf-8", "replace"); res["body"] = txt[:2000]
                try:
                    d = json.loads(txt)
                except Exception:
                    d = {}
                res["model"] = d.get("model", "")
                msg = ((d.get("choices") or [{}])[0]).get("message") or {}
                res["content"] = msg.get("content") or ""
                res["reasoning"] = msg.get("reasoning_content") or ""
                res["tool_calls"] = msg.get("tool_calls")
                for b in d.get("content") or []:
                    if isinstance(b, dict) and b.get("type") == "text":
                        res["content"] += b.get("text") or ""
        if tmap:
            res["tool_calls"] = [{"function": v} for _, v in sorted(tmap.items())]
        res["ok"] = True; res["verdict"] = "OK"
    except urllib.error.HTTPError as e:
        t = e.read().decode("utf-8", "replace")
        res["verdict"] = "HTTP_%d" % e.code; res["body"] = t[:2000]
        try:
            res["err"] = json.loads(t).get("error", {}).get("message", t)[:200]
        except Exception:
            res["err"] = t[:200]
    except Exception as e:
        res["verdict"] = "EXC_" + type(e).__name__; res["err"] = str(e)[:200]
    res["lat"] = time.time() - t0
    return res


def dump(r, indent="      "):
    if not r["body"]:
        return
    print(indent + "full body:")
    for ln in (r["body"].splitlines() or [r["body"]])[:8]:
        print(indent + "  " + ln[:160])


def guard_log_tail(mark_lines):
    """NEW lines only, by line count -- no clock arithmetic, no rotation trap."""
    p = os.path.join(BASE, "guard.log")
    try:
        with open(p, "r", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        return []
    return lines[mark_lines:]


def log_len():
    p = os.path.join(BASE, "guard.log")
    try:
        return sum(1 for _ in open(p, "r", errors="replace"))
    except OSError:
        return 0


def fixture_number():
    """Fresh unguessable number, PROVEN geometry (524x140, 64px glyphs)."""
    import random
    n = str(random.randint(100000, 999999))
    d = tempfile.mkdtemp(prefix="mc-pp-")
    png = os.path.join(d, "n.png")
    r = subprocess.run(["bash", os.path.join(BASE, "utils", "imgtext.sh"), "render", n,
                        "--out", png, "--size", "64", "--width", "12", "--margin", "24"],
                       capture_output=True, text=True)
    if r.returncode != 0 or not os.path.isfile(png):
        return None, None, None
    rb = subprocess.run(["bash", os.path.join(BASE, "utils", "imgtext.sh"), "read", png],
                        capture_output=True, text=True)
    txt = ""
    for ln in reversed(rb.stdout.splitlines()):
        if ln.strip().startswith("{"):
            try:
                txt = json.loads(ln).get("text", ""); break
            except Exception:
                pass
    return n, base64.b64encode(open(png, "rb").read()).decode(), digits(txt) == n


def selftest():
    f = 0
    def chk(label, got, want):
        nonlocal f
        ok = got == want
        if not ok:
            f += 1
        print("   %-4s %-44s got=%s want=%s" % ("OK" if ok else "FAIL", label, got, want))
    lim = "limit_req_zone $k zone=api_key_limit:10m rate=240r/m;\n"
    sit = "limit_req zone=api_key_limit burst=60 nodelay;\n"
    c = parse_rate_burst(lim, sit)
    chk("rate derived", c["rate_per_min"], 240)
    chk("burst derived", c["burst"], 60)
    chk("nodelay derived", c["nodelay"], True)
    chk("immediate = burst+1", c["immediate"], 61)
    chk("14 <= immediate -> 0 expected 429", max(0, 14 - c["immediate"]), 0)
    old = parse_rate_burst(lim.replace("240", "30"), sit.replace("60", "10"))
    chk("old policy immediate", old["immediate"], 11)
    chk("14 under old policy -> 3 expected", max(0, 14 - old["immediate"]), 3)
    chk("no zone -> None", parse_rate_burst("# nothing\n", sit), None)
    chk("per-second rate", parse_rate_burst("limit_req_zone $k zone=z:1m rate=4r/s;",
                                            "limit_req zone=z burst=2 nodelay;")["rate_per_min"], 240)
    chk("waves 8/96", waves(8, 96), 1)
    chk("waves 160/96", waves(160, 96), 2)
    chk("waves 96/96", waves(96, 96), 1)
    chk("waves 97/96", waves(97, 96), 2)
    chk("digits strips noise", digits("the number is 4 2 7 1."), "4271")
    chk("safety regex matches provider msg",
        bool(SAFETY.search("content safety screening is temporarily unavailable")), True)
    chk("safety regex rejects a real bug", bool(SAFETY.search("AttributeError: 'X'")), False)
    print("PROBE_SELFTEST=%s" % ("PASS" if f == 0 else "FAIL"))
    return 0 if f == 0 else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--burst", type=int, default=8)
    ap.add_argument("--guard-only", action="store_true")
    ap.add_argument("--skip-limiter", action="store_true")
    ap.add_argument("--limiter-n", type=int, default=0, help="0 = derive burst+10")
    ap.add_argument("--alias", default=PICKER)
    a = ap.parse_args()
    if a.selftest:
        return selftest()

    np_, lp, mk = ctx()
    edge = "http://127.0.0.1:%s" % np_
    back = "http://127.0.0.1:%s" % lp
    per, nk, gcap = caps()
    cfg, csrc = nginx_cfg()
    print("edge=%s backend=%s" % (edge, back))
    print("caps: per-key=%s keys=%s global=%s   nginx: %s [%s]"
          % (per, nk, gcap, cfg, csrc))
    print("=" * 100)
    fails = warns = 0

    if not a.guard_only:
        print("1) ALIAS RESOLUTION - STREAM (text; the production shape)")
        for al in CHAT:
            r = http(edge + "/v1/chat/completions", mk,
                     {"model": al, "max_tokens": 32, "stream": True,
                      "messages": [{"role": "user", "content": "Reply 'ok'"}]})
            good = r["ok"] and r["chunks"] > 1 and (r["content"] or r["reasoning"])
            if not good:
                fails += 1
            print("  %s %-24s %-9s %5.1fs chunks=%3d %r"
                  % ("OK " if good else "BAD", al, r["verdict"], r["lat"], r["chunks"],
                     (r["content"] or r["reasoning"] or r["err"])[:24]))
            if not good:
                dump(r)

        print("\n2) TOOL CALLS - STREAM THROUGH NGINX (Claude Code's real workload)")
        r = http(edge + "/v1/chat/completions", mk,
                 {"model": "claude-opus-5", "tools": TOOLS, "tool_choice": "auto",
                  "max_tokens": 200, "stream": True,
                  "messages": [{"role": "user", "content": "Read /etc/hostname using the tool."}]})
        tc = r["tool_calls"]
        if not r["ok"]:
            fails += 1
        elif not tc:
            warns += 1
        print("  %s %-9s %5.1fs chunks=%d tools=%s"
              % ("OK " if tc else "WARN", r["verdict"], r["lat"], r["chunks"],
                 (tc[0]["function"]["name"] if tc else "NONE")))
        if not r["ok"]:
            dump(r)

        print("\n3) NON-STREAM MONITOR (aux calls; WARN only)")
        ns = Counter()
        for al in CHAT[:2]:
            r = http(edge + "/v1/chat/completions", mk,
                     {"model": al, "max_tokens": 16, "stream": False,
                      "messages": [{"role": "user", "content": "Reply ok"}]})
            ns[r["verdict"]] += 1
            print("    %-24s %-9s %s" % (al, r["verdict"], r["err"][:80]))
        if not ns.get("OK"):
            warns += 1
            print("    WARN non-stream %s - run tests/diag_paths.py" % dict(ns))

    print("\n4) GUARD - LITELLM DIRECT, burst=%d (nginx bypassed)" % a.burst)
    def one(_):
        return http(back + "/v1/chat/completions", mk,
                    {"model": "claude-opus-5", "max_tokens": 8, "stream": True,
                     "messages": [{"role": "user", "content": "Say hi."}]}, timeout=300)
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=a.burst) as ex:
        rs = list(ex.map(one, range(a.burst)))
    wall = time.time() - t0
    c = Counter(x["verdict"] for x in rs)
    ok = c.get("OK", 0)
    leak = sum(1 for x in rs if "503" in x["verdict"]
               or "ResourceExhausted" in x.get("err", "")
               or "Worker local total" in x.get("err", ""))
    lat = sorted(x["lat"] for x in rs if x["ok"])
    w = waves(a.burst, gcap) if gcap else None
    print("    wall=%.1fs results=%s success=%d/%d 503-leak=%d" % (wall, dict(c), ok, a.burst, leak))
    if lat:
        print("    latency min=%.1fs max=%.1fs ratio=%.1fx   expected waves=%s (global cap %s)"
              % (lat[0], lat[-1], lat[-1] / max(lat[0], 0.1), w, gcap))
        if w == 1:
            print("    NOTE one wave: a ~1x ratio is CORRECT here, NOT 'cap not engaged'.")
    if leak:
        fails += 1
        print("    BAD GUARD LEAK - inspect guard.log + the PYTHONPATH drop-in")
    elif ok == a.burst:
        print("    OK  all served, zero 503 escaped")
    else:
        warns += 1
        print("    WARN %d failed (not 503)" % (a.burst - ok))
    for x in rs:
        if not x["ok"] and x["body"]:
            dump(x); break

    if not a.guard_only and not a.skip_limiter:
        print("\n5) NGINX LIMITER - GET /v1/models (same zone, ZERO upstream cost)")
        if cfg is None:
            fails += 1
            print("    BAD no limit_req_zone found [%s] - the limiter is ABSENT" % csrc)
        else:
            n2 = a.limiter_n or (cfg["immediate"] + 10)
            print("    derived: rate=%dr/m burst=%d nodelay=%s -> %d pass instantly"
                  % (cfg["rate_per_min"], cfg["burst"], cfg["nodelay"], cfg["immediate"]))
            if n2 <= cfg["immediate"]:
                warns += 1
                print("    WARN n=%d <= %d: cannot saturate; raise --limiter-n" % (n2, cfg["immediate"]))
            else:
                with ThreadPoolExecutor(max_workers=min(n2, 128)) as ex:
                    rs2 = list(ex.map(lambda _: http(edge + "/v1/models", mk, timeout=60), range(n2)))
                c2 = Counter(x["verdict"] for x in rs2)
                n429 = c2.get("HTTP_429", 0)
                print("    %d simultaneous -> %s" % (n2, dict(c2)))
                if n429 >= 1:
                    print("    OK  limiter engaged (%d rejected). NOT a guard failure." % n429)
                else:
                    fails += 1
                    print("    BAD zone present but 0 rejected above the threshold - limiter INERT")

    if not a.guard_only:
        print("\n6) VISION PASTE PATH - INLINE base64 through the RUNNING edge")
        n, b64, readable = fixture_number()
        if n is None:
            warns += 1
            print("    WARN fixture render failed - run: bash utils/imgtext.sh selftest")
        else:
            print("    fixture=%s  local OCR reads it back exactly: %s" % (n, readable))
            mark = log_len()
            shapes = [
                ("anthropic /v1/messages", edge + "/v1/messages",
                 {"model": a.alias, "max_tokens": 256,
                  "messages": [{"role": "user", "content": [
                      {"type": "text", "text": "Read the number in this image. Reply with the digits only."},
                      {"type": "image", "source": {"type": "base64",
                                                   "media_type": "image/png", "data": b64}}]}]}),
                ("openai /v1/chat/completions", edge + "/v1/chat/completions",
                 {"model": a.alias, "max_tokens": 256,
                  "messages": [{"role": "user", "content": [
                      {"type": "text", "text": "Read the number in this image. Reply with the digits only."},
                      {"type": "image_url", "image_url": {"url": "data:image/png;base64," + b64}}]}]}),
            ]
            for label, url, pl in shapes:
                r = http(url, mk, pl, timeout=240)
                got = digits(r["content"])
                good = r["ok"] and n in got
                if not good:
                    fails += 1
                print("  %s %-30s %-9s %5.1fs answer_digits=%r"
                      % ("OK " if good else "BAD", label, r["verdict"], r["lat"], got[:24]))
                if not good:
                    dump(r)
            time.sleep(1)
            new = guard_log_tail(mark)
            fired = [l for l in new if "vision fallback local-ocr" in l]
            print("    guard.log transform lines this window: %d" % len(fired))
            for l in fired[:2]:
                print("      " + l.strip()[:150])
            if fired:
                print("    OK  the RUNNING process transformed the paste (local OCR route)")
            else:
                print("    NOTE no transform line: provider vision is UP (catalog cleared the")
                print("         latch) or the circuit saw no DOWN evidence. Digits above decide.")

        print("\n7) UPSTREAM VISION STATE - remote URL, direct to the provider (WARN only)")
        r = http(edge + "/v1/chat/completions", mk,
                 {"model": VIS, "max_tokens": 64, "stream": True,
                  "messages": [{"role": "user", "content": [
                      {"type": "text", "text": "One sentence: what is in this image?"},
                      {"type": "image_url", "image_url": {"url": IMG_URL}}]}]}, timeout=200)
        if r["ok"]:
            print("    OK  upstream vision answering")
        elif SAFETY.search(r["err"] or r["body"]):
            warns += 1
            print("    WARN UPSTREAM OUTAGE (safety-503). Not a MyClaude defect; remote URLs")
            print("         are deliberately left to the provider (SSRF + latency), so the")
            print("         local circuit does not and should not rewrite them.")
        else:
            warns += 1
            print("    WARN upstream vision %s %s" % (r["verdict"], (r["err"] or "")[:90]))

    print("\n" + "=" * 100)
    print("VERDICT: %s%s" % ("PASS" if not fails else "%d FAILURE(S)" % fails,
                             "  (%d warnings)" % warns if warns else ""))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
