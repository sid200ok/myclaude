#!/usr/bin/env python3
"""model_catalog -- periodic per-key capability catalog. SQLite. INFORMS ONLY.

WHY. The provider changes without notice: a model is withdrawn, a safety layer
starts refusing images, a new model appears. Nothing recorded that over time.

WHAT IT MEASURES, IN ORDER, AND WHY THAT ORDER.
  list    GET /v1/models per key -> ids + the provider's own model_type.
  chat    minimal non-stream call. This is the GATE for deeper tests: a model
          that cannot answer chat is not a candidate for stream/think/vision.
  stream  SSE: time to first byte, total seconds, content chars.
  think   enable_thinking: reasoning chars vs answer chars.
  vision  a FRESH unguessable number rendered to PNG; exact read required.
Deeper kinds run ONLY on chat-OK pairs, so the cost is bounded by what works
rather than by the full 33 x keys x kinds cross product.

WHAT IT DOES NOT DO. It never writes config.yaml, never restarts anything, and
never touches .env. LiteLLM reads config at BOOT and the DB-backed admin API
needs database_url, which this install does not set -- so a background config
writer would produce a file the running proxy never reads. Applying a finding
is a separate, explicit command.

CATEGORY ERRORS ARE RECORDED, NOT HIDDEN. Many listed ids are embeddings,
safety guards, retrieval or translation endpoints. A chat probe against them
fails CORRECTLY. The verdict is per (key, model, KIND), never one global flag.

VIDEO generation: no such endpoint is listed for these keys. Recorded as
NOT OBSERVED rather than probed with an invented request.

SAFETY. Keys read from .env in-process, never printed, never in argv, never
stored. The DB holds ids, counts, timings and verdict classes only, mode 0600,
outside the repo.

EXIT 0 catalog written | 3 UNKNOWN (no keys) | 2 usage
"""
import argparse, base64, concurrent.futures as cf, io, json, os, random, re
import sqlite3, sys, time, urllib.error, urllib.request

API = "https://integrate.api.nvidia.com/v1"
UNUSABLE = {"MODEL-NOT-FOUND", "OTHER-404", "OTHER-400", "AUTH", "NOT-CHAT"}
INDET = {"TRANSPORT", "SAFETY", "RATE"}


def repo():
    return os.environ.get("MYCLAUDE_DIR") or os.environ.get("MYCLAUDE_INSTALL_DIR") \
        or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def state():
    d = os.environ.get("MYCLAUDE_STATE_DIR") or os.path.join(
        os.path.expanduser("~"), ".local", "state", "myclaude")
    os.makedirs(d, exist_ok=True); os.chmod(d, 0o700)
    return d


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


def classify(code, body):
    if code == 200: return "OK"
    if "Not found for account" in body: return "MODEL-NOT-FOUND"
    if "safety screening" in body or "classifier timed out" in body: return "SAFETY"
    if code in (401, 403): return "AUTH"
    if code == 429: return "RATE"
    if code == 0: return "TRANSPORT"
    return "OTHER-%s" % code


def bucket(v):
    return "OK" if v == "OK" else "UNUSABLE" if v in UNUSABLE else "INDETERMINATE"


def _req(key, path, body=None, timeout=30, stream=False):
    data = json.dumps(body).encode() if body is not None else None
    r = urllib.request.Request(API + path, data=data,
        headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
    return urllib.request.urlopen(r, timeout=timeout)


def list_models(key):
    try:
        with _req(key, "/models", timeout=40) as x:
            recs = json.load(x).get("data", [])
        return {m["id"]: (m.get("model_type") or "") for m in recs}
    except Exception:
        return {}


def probe(kind, model, key, timeout):
    """(verdict, seconds, ttfb, chars). Never raises."""
    t0 = time.time()
    if kind == "vision":
        try:
            from PIL import Image, ImageDraw, ImageFont
            n = random.randint(100000, 999999)
            f = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", 64)
            im = Image.new("RGB", (520, 140), "white")
            ImageDraw.Draw(im).text((24, 34), str(n), font=f, fill="black")
            b = io.BytesIO(); im.save(b, format="PNG")
            url = "data:image/png;base64," + base64.b64encode(b.getvalue()).decode()
            content = [{"type": "text", "text": "Read the number. Reply digits only."},
                       {"type": "image_url", "image_url": {"url": url}}]
        except Exception:
            return "NO-FONT", 0.0, 0.0, 0
    else:
        n = None
        content = "ping"
    # D-221: 1024, not 64. MEASURED on inkling-2-mini: max_tokens=64 -> 503,
    # 512 -> 200 with 43 answer chars and 284 reasoning chars. A 64-token budget
    # is consumed by reasoning, so 35 STREAM-EMPTY rows across three runs were
    # this parameter's fault, not the models'.
    body = {"model": model, "max_tokens": 1024 if kind != "chat" else 8,
            "messages": [{"role": "user", "content": content}]}
    if kind == "stream":
        body["stream"] = True
    if kind == "think":
        body["chat_template_kwargs"] = {"enable_thinking": True}
        body["max_tokens"] = 512
    try:
        with _req(key, "/chat/completions", body, timeout) as x:
            if kind != "stream":
                d = json.loads(x.read().decode())
                msg = (d.get("choices") or [{}])[0].get("message", {})
                txt = msg.get("content") or ""
                # D-221: the think test promised reasoning-vs-answer and read
                # only content, so OK meant did-not-raise. Both are counted now.
                rea = len(msg.get("reasoning_content") or "")
                if kind == "think":
                    v = "OK" if rea and txt else ("NO-REASONING" if not rea else "NO-ANSWER")
                    return v, round(time.time() - t0, 2), 0.0, len(txt)
                if kind == "vision":
                    got = "".join(c for c in txt if c.isdigit())
                    v = "OK" if got == str(n) else "VISION-WRONG"
                else:
                    v = "OK"
                return v, round(time.time() - t0, 2), 0.0, len(txt)
            ttfb = 0.0; chars = 0; rchars = 0
            for raw in x:
                if not raw.startswith(b"data:"):
                    continue
                if ttfb == 0.0:
                    ttfb = round(time.time() - t0, 2)
                if raw.strip() == b"data: [DONE]":
                    break
                try:
                    ch = json.loads(raw[5:].decode())
                except Exception:
                    continue
                dl = (ch.get("choices") or [{}])[0].get("delta", {})
                chars += len(dl.get("content") or "")
                rchars += len(dl.get("reasoning_content") or "")
            # D-221: content-less but reasoning-bearing is REASONING-ONLY, a
            # distinct fact from an empty stream. Neither is silently "OK".
            v = "OK" if chars else ("REASONING-ONLY" if rchars else "STREAM-EMPTY")
            return v, round(time.time() - t0, 2), ttfb, chars
    except urllib.error.HTTPError as e:
        return classify(e.code, e.read().decode("utf-8", "replace")), round(time.time() - t0, 2), 0.0, 0
    except Exception as e:
        return classify(0, type(e).__name__), round(time.time() - t0, 2), 0.0, 0


SCHEMA = """
CREATE TABLE IF NOT EXISTS run(
  run_id INTEGER PRIMARY KEY AUTOINCREMENT,
  started_utc TEXT, finished_utc TEXT, keys INTEGER, scope TEXT,
  budget INTEGER, not_reached INTEGER DEFAULT 0);
CREATE TABLE IF NOT EXISTS listing(
  run_id INTEGER, key INTEGER, model TEXT, model_type TEXT,
  PRIMARY KEY(run_id,key,model));
CREATE TABLE IF NOT EXISTS probe(
  run_id INTEGER, key INTEGER, model TEXT, kind TEXT,
  verdict TEXT, bucket TEXT, seconds REAL, ttfb REAL, chars INTEGER,
  PRIMARY KEY(run_id,key,model,kind));
CREATE INDEX IF NOT EXISTS probe_model ON probe(model,kind);
"""


def main():
    ap = argparse.ArgumentParser(description="periodic per-key capability catalog (read-only)")
    ap.add_argument("--budget", type=int, default=5400, help="wall-clock cap, seconds")
    ap.add_argument("--timeout", type=int, default=20, help="per-call seconds")
    ap.add_argument("--workers", type=int, default=6)
    ap.add_argument("--quick", action="store_true", help="key 1 only")
    ap.add_argument("--kinds", default="chat,stream,think,vision")
    ap.add_argument("--db", metavar="PATH")
    a = ap.parse_args()
    for nm, v in (("--budget", a.budget), ("--timeout", a.timeout), ("--workers", a.workers)):
        if v < 1:
            ap.error("%s must be >= 1 (got %d)" % (nm, v))
    r = repo()
    ks = keys_of(r)
    if a.quick:
        ks = {k: v for k, v in ks.items() if k == 1}
    if not ks:
        print("MODEL_CATALOG=UNKNOWN (no keys)"); return 3
    kinds = [k.strip() for k in a.kinds.split(",") if k.strip()]
    deep = [k for k in kinds if k != "chat"]
    db = a.db or os.path.join(state(), "model-catalog.db")
    cx = sqlite3.connect(db); cx.executescript(SCHEMA)
    t0 = time.time(); deadline = t0 + a.budget
    cur = cx.execute("INSERT INTO run(started_utc,keys,scope,budget) VALUES(?,?,?,?)",
                     (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), len(ks),
                      "quick" if a.quick else "all", a.budget))
    rid = cur.lastrowid
    print("== model_catalog run %d (informs only; no config write, no restart) ==" % rid)

    listed = {}
    for k in sorted(ks):
        listed[k] = list_models(ks[k])
        print("   key%d lists %d model(s)" % (k, len(listed[k])))
        cx.executemany("INSERT OR REPLACE INTO listing VALUES(?,?,?,?)",
                       [(rid, k, m, t) for m, t in listed[k].items()])
    cx.commit()
    jobs = [(m, k) for k in sorted(ks) for m in sorted(listed[k])]
    if not jobs:
        print("MODEL_CATALOG=UNKNOWN (nothing listed)"); return 3

    def sweep(pairs, kind, out):
        left = 0
        with cf.ThreadPoolExecutor(max_workers=a.workers) as ex:
            fu = {}
            for m, k in pairs:
                if time.time() >= deadline:
                    left += 1; continue
                fu[ex.submit(probe, kind, m, ks[k], a.timeout)] = (m, k)
            for f in cf.as_completed(fu):
                m, k = fu[f]
                v, s, tb, ch = f.result()
                out.append((rid, k, m, kind, v, bucket(v), s, tb, ch))
        return left

    rows = []; not_reached = 0
    print("   phase chat: %d cell(s)" % len(jobs))
    not_reached += sweep(jobs, "chat", rows)
    cx.executemany("INSERT OR REPLACE INTO probe VALUES(?,?,?,?,?,?,?,?,?)", rows); cx.commit()
    ok_pairs = [(m, k) for _, k, m, kd, v, _, _, _, _ in rows if kd == "chat" and v == "OK"]
    print("   chat OK: %d pair(s) -> deeper kinds %s" % (len(ok_pairs), deep or "none"))
    for kind in deep:
        more = []
        n = sweep(ok_pairs, kind, more)
        not_reached += n
        cx.executemany("INSERT OR REPLACE INTO probe VALUES(?,?,?,?,?,?,?,?,?)", more)
        cx.commit()
        good = sum(1 for x in more if x[4] == "OK")
        print("   %-7s OK %d/%d  not-reached=%d" % (kind, good, len(ok_pairs), n))
        rows += more

    cx.execute("UPDATE run SET finished_utc=?, not_reached=? WHERE run_id=?",
               (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), not_reached, rid))
    cx.commit()
    print("   -- PER KEY (chat) --")
    for k in sorted(ks):
        c = cx.execute("SELECT bucket,COUNT(*) FROM probe WHERE run_id=? AND key=? AND kind='chat' GROUP BY bucket",
                       (rid, k)).fetchall()
        d = dict(c)
        print("      key%d OK=%-2d UNUSABLE=%-2d INDETERMINATE=%-2d"
              % (k, d.get("OK", 0), d.get("UNUSABLE", 0), d.get("INDETERMINATE", 0)))
    print("   -- BEST STREAMING (chat+stream OK, by ttfb) --")
    for m, tb, s in cx.execute(
            "SELECT model,MIN(ttfb),AVG(seconds) FROM probe "
            "WHERE run_id=? AND kind='stream' AND verdict='OK' GROUP BY model ORDER BY MIN(ttfb) LIMIT 6",
            (rid,)):
        print("      %-46s ttfb=%.2fs total=%.2fs" % (m.split("/")[-1], tb, s))
    print("   video generation: NOT OBSERVED (no such endpoint listed)")
    # D-221: an in-flight run must not read as a clean one. finished_utc existed
    # in the schema and was never printed.
    for row in cx.execute("SELECT run_id,started_utc,COALESCE(finished_utc,'RUNNING'),keys,scope "
                          "FROM run ORDER BY run_id DESC LIMIT 3"):
        print("   run=%s start=%s finish=%s keys=%s scope=%s" % row)
    print("   not_reached=%d  elapsed=%ds  db=%s" % (not_reached, int(time.time() - t0), db))
    os.chmod(db, 0o600)
    cx.close()
    print("MODEL_CATALOG=WRITTEN")
    return 0


if __name__ == "__main__":
    sys.exit(main())
