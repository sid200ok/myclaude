#!/usr/bin/env python3
"""utils/vision_fallback.py v3.1 -- DB-driven vision circuit + instant local OCR.

OWNER DIRECTIVES (2027-01-01/02):
  * Keys are GOOD. Rotation is NOT the remedy (D-13 stands). The vision outage
    is UPSTREAM: the provider's own curl example returns the same safety-503.
  * When provider vision is known-down, STOP probing it per request. Route
    straight to the local OCR engine -- instantly -- until fresh evidence says
    otherwise. MYCLAUDE_VISION_FORCE_LOCAL=1 pins the route local permanently.
  * The backend tests every key/model on a 12h cadence into a SQLite catalog.
    ROUTE FROM THAT DATABASE. Do not re-test what the catalog just tested.

v3 -> v3.1 (each earned by a measurement)
  V31-0 THE PASTE PATH WAS DEAD CODE. v3's docstring claimed the guard calls
    transform_request; concurrency_guard.py never referenced it. The guard now
    loads this module by PATH (VF-1), calls transform_request in the deployment
    hook (VF-2) and note_failure in the failure hook (VF-3). Proven live: an
    image block becomes a labelled text block with no top-level keys added.
  V31-1 FORCE_LOCAL. Owner directive "keep route on local vision only". Wins
    over DB and latch, never probes. Unset it when the provider recovers.
  V31-2 AN UNFINISHED CATALOG RUN IS NOT EVIDENCE. v3 did `_epoch(fin) or now`,
    so a run with an empty finished_utc became the FRESHEST verdict and beat a
    completed run AND a fresh operator probe. Reproduced. Now only completed
    runs count; the 5 newest are scanned per table. Regression control asserted.
  V31-3 note_failure(). v3 latched only from cmd_read, so a 503 on a REAL paste
    never opened the circuit and every paste paid the same 40-90s again.
  V31-4 calendar imported at module level; malformed base64 fails open (asserted).

CIRCUIT: DOWN latches next_probe_at = now + RECHECK_S (default 43200 = 12h,
matching the catalog cadence). While open, `read --mode auto` and the in-proxy
transform make ZERO provider calls. A fresh catalog run showing any vision OK
clears it immediately; a fresh all-fail run opens it. Newest TIMESTAMP wins.

CAPABILITY HONESTY: local = OCR TEXT EXTRACTION, not scene understanding. Every
local result is stamped source="local-ocr", capability="ocr-text-only", and the
in-band transcription block says so, so the model cannot mistake it for sight.

LATENCY, honestly: the latch removes the 40-90s provider wait. OCR itself is a
cold subprocess (python + 3 ONNX loads) ~1-3s; repeat images hit the sha8 cache.

SECRETS: master key read from .env in-process, sent as a header. Never argv.
STDOUT: exactly one JSON object per invocation. rc 0 ok / 1 not-ok.

USAGE
  vision_fallback.py read IMAGE [--mode auto|provider|local] [--alias A]
  vision_fallback.py status [--alias A]        # force fresh probe (diagnosis)
  vision_fallback.py refresh [--probe]         # DB+latch decision, no net by default
  vision_fallback.py selftest [--offline]

ENV
  MYCLAUDE_VISION_FALLBACK       1|0  in-proxy transform kill switch (default 1)
  MYCLAUDE_VISION_FORCE_LOCAL    1|0  pin the route to local OCR (default 0)
  MYCLAUDE_VISION_RECHECK_S      latch seconds when DOWN (default 43200)
  MYCLAUDE_VISION_PROBE_TIMEOUT  interactive probe seconds (default 20)
  MYCLAUDE_VISION_OCR_TIMEOUT    per-image OCR seconds (default 25)
  MYCLAUDE_VISION_MAX_IMAGES     per request cap (default 4)
  MYCLAUDE_CATALOG_DB            catalog sqlite path
  MYCLAUDE_VISION_STATE          latch path (default <repo>/.vision_health.json)
  MYCLAUDE_VISION_HEALTH_TTL     UP-verdict freshness seconds (default 300)
  MYCLAUDE_IMGTEXT / MYCLAUDE_VISION_BASE_URL / MYCLAUDE_VISION_ALIAS /
  MYCLAUDE_VISION_MAX_BYTES
"""
from __future__ import annotations
import argparse, base64, calendar, json, logging, os, random, re, shutil, sqlite3, subprocess
import sys, tempfile, time
import urllib.error, urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
IMGTEXT = os.environ.get("MYCLAUDE_IMGTEXT") or str(REPO / "utils" / "imgtext.sh")
STATE = Path(os.environ.get("MYCLAUDE_VISION_STATE") or (REPO / ".vision_health.json"))
BASE_OVERRIDE = os.environ.get("MYCLAUDE_VISION_BASE_URL", "").rstrip("/")
HEALTH_TTL = float(os.environ.get("MYCLAUDE_VISION_HEALTH_TTL", "300"))
RECHECK_S = float(os.environ.get("MYCLAUDE_VISION_RECHECK_S", "43200"))
PROBE_TIMEOUT = float(os.environ.get("MYCLAUDE_VISION_PROBE_TIMEOUT", "20"))
OCR_TIMEOUT = float(os.environ.get("MYCLAUDE_VISION_OCR_TIMEOUT", "25"))
MAX_IMAGES = int(os.environ.get("MYCLAUDE_VISION_MAX_IMAGES", "4"))
MAX_BYTES = int(os.environ.get("MYCLAUDE_VISION_MAX_BYTES", str(8 * 1024 * 1024)))
ALIAS = os.environ.get("MYCLAUDE_VISION_ALIAS", "claude-3-5-sonnet-20241022-vision")
DB_PATH = Path(os.environ.get("MYCLAUDE_CATALOG_DB")
               or (Path.home() / ".local/state/myclaude/model-catalog.db"))
IN_PROXY = os.environ.get("MYCLAUDE_VISION_FALLBACK", "1") not in ("0", "false", "no")
FORCE_LOCAL = os.environ.get("MYCLAUDE_VISION_FORCE_LOCAL", "0") not in ("0", "false", "no")
DB_TTL = 60.0
MT = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
      ".webp": "image/webp", ".gif": "image/gif"}
EXT_OF = {v: k for k, v in MT.items()}
NO_TEXT = "NO_TEXT"
TRANSCRIBE = ("Transcribe ALL text visible in this image, verbatim, preserving line "
              "breaks. Output only the transcription. If the image contains no "
              "readable text, output exactly " + NO_TEXT)
HEALTH_PROMPT = "Read the number in this image. Output only its digits."
OCR_PREFIX = ("[Local OCR transcription of the pasted image. Provider vision is "
              "unavailable; this is TEXT EXTRACTION ONLY, not scene understanding.]\n")
OCR_EMPTY = ("[Local OCR found no readable text in the pasted image. Provider "
             "vision is unavailable. Do not infer or describe visual content.]")
SAFETY_RE = re.compile(r"safety screening|content safety", re.I)
_log = logging.getLogger("myclaude.concurrency_guard")
_db_cache = {"ts": 0.0, "v": None}
_ocr_cache = {}


def emit(d, rc=None):
    print(json.dumps(d, ensure_ascii=False))
    return (0 if d.get("ok") else 1) if rc is None else rc


def _imgtext(*args, timeout=240):
    if not os.path.isfile(IMGTEXT):
        return None, ("imgtext wrapper absent: %s -- remedy: bash %s/utils/fetch_ocr.sh"
                      % (IMGTEXT, REPO))
    try:
        r = subprocess.run(["bash", IMGTEXT, *args], capture_output=True,
                           text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "imgtext %s timed out after %ss" % (args[0], timeout)
    except Exception as e:
        return None, "imgtext spawn failed: %s" % type(e).__name__
    obj = None
    for line in reversed((r.stdout or "").splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                obj = json.loads(line); break
            except Exception:
                continue
    if obj is None:
        return None, ("imgtext %s emitted no JSON (rc=%s): %s"
                      % (args[0], r.returncode, (r.stderr or "")[-240:]))
    if not obj.get("ok"):
        return None, "imgtext %s reported: %s" % (args[0], obj.get("error", "unknown"))
    return obj, None


def local_ocr(path, timeout=None):
    o, err = _imgtext("read", str(path), timeout=timeout or OCR_TIMEOUT)
    if err:
        return None, err
    return (o.get("text") or ""), None


def _master():
    p = REPO / ".env"
    if not p.exists():
        return ""
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        m = re.match(r'\s*(?:export\s+)?LITELLM_MASTER_KEY\s*=\s*(.+?)\s*$', line)
        if m:
            v = m.group(1)
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            return v
    return ""


def _base():
    if BASE_OVERRIDE:
        return BASE_OVERRIDE
    f = REPO / ".nginx_port"
    port = f.read_text().strip() if f.exists() else ""
    return "http://127.0.0.1:%s" % port if port else ""


def _block(path):
    ext = Path(path).suffix.lower()
    mt = MT.get(ext)
    if not mt:
        return None, "unsupported image extension %s (png/jpg/jpeg/webp/gif)" % ext
    return {"type": "image", "source": {"type": "base64", "media_type": mt,
            "data": base64.b64encode(Path(path).read_bytes()).decode()}}, None


def _post(alias, content, max_tokens, timeout):
    base, key = _base(), _master()
    if not base or not key:
        return 0, "", "edge port or LITELLM_MASTER_KEY unavailable"
    body = json.dumps({"model": alias, "max_tokens": max_tokens,
                       "messages": [{"role": "user", "content": content}]}).encode()
    rq = urllib.request.Request(base + "/v1/messages", data=body, headers={
        "x-api-key": key, "content-type": "application/json",
        "anthropic-version": "2023-06-01"})
    op = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with op.open(rq, timeout=timeout) as r:
            raw = r.read().decode("utf-8", "replace"); code = r.getcode()
    except urllib.error.HTTPError as e:
        return e.code, "", e.read().decode("utf-8", "replace")[:240]
    except Exception as e:
        return 0, "", type(e).__name__
    txt = ""
    try:
        j = json.loads(raw)
        if isinstance(j.get("content"), list):
            txt = "".join(b.get("text", "") for b in j["content"]
                          if isinstance(b, dict) and b.get("type") == "text")
        elif isinstance(j.get("choices"), list):
            txt = (j["choices"][0].get("message") or {}).get("content") or ""
    except Exception:
        pass
    return code, txt.strip(), ""


def provider_transcribe(path, alias, timeout):
    blk, err = _block(path)
    if err:
        return 0, "", err
    return _post(alias, [{"type": "text", "text": TRANSCRIBE}, blk], 2048, timeout)


def _latch_read():
    try:
        return json.loads(STATE.read_text())
    except Exception:
        return None


def _latch_write(j, ts=None):
    j["ts"] = time.time() if ts is None else float(ts)
    try:
        fd, tmp = tempfile.mkstemp(dir=str(STATE.parent), prefix=STATE.name + ".", suffix=".tmp")
        with os.fdopen(fd, "w") as fh:
            fh.write(json.dumps(j)); fh.flush(); os.fsync(fh.fileno())
        os.replace(tmp, STATE)
    except Exception:
        try:
            os.unlink(tmp)
        except Exception:
            pass
    return j


def _latch_down(detail, source, http=None, ts=None):
    base = time.time() if ts is None else float(ts)
    return _latch_write({"ok": False, "state": "DOWN", "verified": False,
                         "detail": str(detail)[:240], "source": source, "http": http,
                         "next_probe_at": base + RECHECK_S}, ts=ts)


def _latch_up(detail, source, extra=None, ts=None):
    j = {"ok": True, "state": "UP", "verified": True, "detail": detail,
         "source": source, "next_probe_at": 0}
    if extra:
        j.update(extra)
    return _latch_write(j, ts=ts)


def note_failure(code=None, err=None):
    """V31-3: the guard calls this from its failure hooks. A real vision 503 in
    the LIVE request path opens the latch, so the NEXT paste is instant."""
    try:
        e = str(err or "")
        if SAFETY_RE.search(e) or (isinstance(code, int) and code >= 500):
            j = _latch_down(e or "http %s on a live vision call" % code, "live-failure", http=code)
            return {"latched": True, "next_probe_at": j.get("next_probe_at")}
    except Exception:
        pass
    return {"latched": False}


def _epoch(s):
    s = str(s or "")[:19]
    for fmt in ("%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S"):
        try:
            return float(calendar.timegm(time.strptime(s, fmt)))
        except Exception:
            continue
    return 0.0


def _db_verdict():
    """V31-2: an UNFINISHED run is NOT evidence. Only completed runs count."""
    now = time.time()
    if now - _db_cache["ts"] < DB_TTL and _db_cache["v"] is not None:
        return _db_cache["v"]
    v = {"have": False}
    try:
        if DB_PATH.is_file():
            con = sqlite3.connect("file:%s?mode=ro" % DB_PATH, uri=True, timeout=2)
            try:
                best = None
                for pt, rt in (("probe", "run"), ("curl_probe", "curl_run")):
                    try:
                        rows_run = con.execute(
                            "SELECT run_id, finished_utc FROM %s "
                            "WHERE finished_utc IS NOT NULL AND finished_utc<>'' "
                            "ORDER BY run_id DESC LIMIT 5" % rt).fetchall()
                    except Exception:
                        continue
                    for rid, fin in rows_run:
                        ts = _epoch(fin)
                        if ts <= 0:
                            continue
                        try:
                            rows = con.execute(
                                "SELECT model, verdict FROM %s WHERE run_id=? "
                                "AND kind LIKE '%%vision%%'" % pt, (rid,)).fetchall()
                        except Exception:
                            continue
                        if not rows:
                            continue
                        okm = sorted({m for m, vd in rows if str(vd).upper() == "OK"})
                        cand = {"have": True, "ok": bool(okm), "run_id": rid,
                                "table": pt, "finished": ts, "ok_models": okm,
                                "n_rows": len(rows)}
                        if best is None or ts > best["finished"]:
                            best = cand
                        break
                if best:
                    v = best
            finally:
                con.close()
    except Exception:
        pass
    _db_cache.update(ts=now, v=v)
    return v


def probe(alias=ALIAS, timeout=None):
    timeout = timeout or PROBE_TIMEOUT
    d = tempfile.mkdtemp(prefix="mc-vision-health-")
    try:
        png = os.path.join(d, "probe.png")
        n = random.randint(100000, 999999)
        _o, err = _imgtext("render", str(n), "--out", png, "--size", "64",
                           "--width", "12", "--margin", "24")
        if err:
            return _latch_write({"ok": False, "state": "UNKNOWN", "verified": False,
                                 "detail": "cannot render probe: %s" % err,
                                 "source": "probe", "next_probe_at": time.time() + 300})
        blk, err = _block(png)
        if err:
            return _latch_write({"ok": False, "state": "UNKNOWN", "verified": False,
                                 "detail": err, "source": "probe",
                                 "next_probe_at": time.time() + 300})
        code, txt, e = _post(alias, [{"type": "text", "text": HEALTH_PROMPT}, blk], 64, timeout)
        got = "".join(ch for ch in txt if ch.isdigit())
        _c2, t2, _e2 = _post(alias, [{"type": "text", "text": HEALTH_PROMPT}], 64, timeout)
        leaked = str(n) in "".join(ch for ch in t2 if ch.isdigit())
        ok = (code == 200 and got == str(n) and not leaked)
        if leaked:
            return _latch_write({"ok": False, "state": "INVALID", "verified": False,
                                 "detail": "control leaked the number -- run proves nothing",
                                 "source": "probe", "http": code, "wrote": n, "read": got,
                                 "control_leaked": True, "next_probe_at": time.time() + 300})
        if ok:
            return _latch_up("exact", "probe",
                             {"http": code, "wrote": n, "read": got, "control_leaked": False})
        detail = e or ("http %s, no exact read" % code)
        j = _latch_down(detail, "probe", http=code)
        j.update({"wrote": n, "read": got, "control_leaked": False})
        return j
    finally:
        shutil.rmtree(d, ignore_errors=True)


def decide(alias=ALIAS, allow_probe=True, probe_timeout=None):
    """V31-1: FORCE_LOCAL wins over everything. Then newest evidence wins."""
    if FORCE_LOCAL:
        return {"ok": False, "state": "DOWN", "source": "forced",
                "detail": "MYCLAUDE_VISION_FORCE_LOCAL=1 (owner directive)", "cached": True}
    db = _db_verdict()
    la = _latch_read()
    now = time.time()
    db_ts = db.get("finished", 0) if db.get("have") else 0
    la_ts = float(la.get("ts", 0)) if la else 0
    if db.get("have") and db_ts >= la_ts:
        if db["ok"]:
            if not la or la.get("state") != "UP" or la.get("source") != "db" or la_ts < db_ts:
                _latch_up("catalog run %s: vision OK (%s)"
                          % (db["run_id"], ",".join(db["ok_models"])[:120]), "db", ts=db_ts)
            return {"ok": True, "state": "UP", "source": "db", "run_id": db["run_id"],
                    "detail": "catalog vision OK", "cached": True}
        if not la or la.get("source") != "db" or la.get("state") != "DOWN" or la_ts < db_ts:
            _latch_down("catalog run %s: %d vision rows, none OK"
                        % (db["run_id"], db["n_rows"]), "db", ts=db_ts)
        return {"ok": False, "state": "DOWN", "source": "db", "run_id": db["run_id"],
                "detail": "catalog vision all-fail", "cached": True}
    if la:
        if la.get("state") == "DOWN" and now < float(la.get("next_probe_at", 0)):
            return {"ok": False, "state": "DOWN", "source": la.get("source", "latch"),
                    "detail": la.get("detail", ""), "cached": True,
                    "next_probe_at": la.get("next_probe_at")}
        if la.get("state") == "UP" and now - la_ts < HEALTH_TTL:
            return {"ok": True, "state": "UP", "source": la.get("source", "latch"),
                    "detail": la.get("detail", ""), "cached": True}
    if not allow_probe:
        return {"ok": False, "state": "UNKNOWN", "source": "none",
                "detail": "no fresh evidence; in-path never probes", "cached": True}
    j = probe(alias, probe_timeout)
    return {"ok": bool(j.get("ok")), "state": j.get("state", "UNKNOWN"),
            "source": "probe", "detail": j.get("detail", ""), "cached": False,
            "http": j.get("http"), "next_probe_at": j.get("next_probe_at")}


def _images_in(msgs):
    for mi, m in enumerate(msgs or []):
        c = m.get("content") if isinstance(m, dict) else None
        if not isinstance(c, list):
            continue
        for bi, b in enumerate(c):
            if isinstance(b, dict) and b.get("type") in ("image", "image_url"):
                yield mi, bi, b


def _bytes_of(b):
    try:
        if b.get("type") == "image":
            s = b.get("source") or {}
            if s.get("type") == "base64" and s.get("data"):
                return base64.b64decode(s["data"]), s.get("media_type") or "image/png"
        else:
            u = ((b.get("image_url") or {}).get("url")) or ""
            m = re.match(r"data:([^;]+);base64,(.*)$", u, re.S)
            if m:
                return base64.b64decode(m.group(2)), m.group(1)
    except Exception:
        return None, None
    return None, None


def transform_request(data):
    """Called from the guard's deployment hook (VF-2). Acts ONLY on positive
    DOWN evidence. Copy-on-write. No top-level keys added. Fails open."""
    rep = {"acted": False}
    try:
        if not IN_PROXY or not isinstance(data, dict):
            return rep
        msgs = data.get("messages")
        hits = list(_images_in(msgs))
        if not hits:
            return rep
        d = decide(allow_probe=False)
        rep["state"] = d.get("state")
        if d.get("state") != "DOWN":
            return rep
        import hashlib
        new_msgs = [dict(m) if isinstance(m, dict) else m for m in msgs]
        done = chars = 0
        for mi, bi, b in hits[:MAX_IMAGES]:
            raw, mt = _bytes_of(b)
            if raw is None or len(raw) > MAX_BYTES:
                continue
            key8 = hashlib.sha256(raw).hexdigest()[:8]
            if key8 in _ocr_cache:
                txt = _ocr_cache[key8]
            else:
                ext = EXT_OF.get(mt, ".png")
                fd, tp = tempfile.mkstemp(prefix="mc-vision-req-", suffix=ext)
                try:
                    with os.fdopen(fd, "wb") as fh:
                        fh.write(raw)
                    txt, err = local_ocr(tp)
                finally:
                    try:
                        os.unlink(tp)
                    except OSError:
                        pass
                if err:
                    continue
                if len(_ocr_cache) > 64:
                    _ocr_cache.clear()
                _ocr_cache[key8] = txt or ""
            body = (OCR_PREFIX + txt) if (txt or "").strip() else OCR_EMPTY
            content = list(new_msgs[mi]["content"])
            content[bi] = {"type": "text", "text": body}
            new_msgs[mi]["content"] = content
            done += 1; chars += len(txt or "")
        if done:
            data["messages"] = new_msgs
            rep.update(acted=True, images=done, chars=chars, source=d.get("source"))
            _log.info("guard: vision fallback local-ocr images=%d chars=%d src=%s",
                      done, chars, d.get("source"))
        return rep
    except Exception:
        return {"acted": False}


def cmd_read(a):
    p = Path(a.path)
    if not p.is_file():
        return emit({"ok": False, "verb": "read", "error": "no such file: %s" % p})
    if p.stat().st_size > MAX_BYTES:
        return emit({"ok": False, "verb": "read",
                     "error": "image %d bytes exceeds cap %d" % (p.stat().st_size, MAX_BYTES)})
    out = {"verb": "read", "image": str(p), "mode": a.mode, "alias": a.alias, "verified": False}
    t0 = time.time(); d = None
    if a.mode != "local":
        d = decide(alias=a.alias, allow_probe=True)
        out["provider_health"] = {k: d.get(k) for k in
                                  ("state", "source", "detail", "cached", "next_probe_at")}
    if a.mode == "provider" or (a.mode == "auto" and d and d.get("ok")):
        code, txt, e = provider_transcribe(p, a.alias, a.timeout)
        out["provider_http"] = code
        if code == 200 and txt and txt.strip() != NO_TEXT:
            out.update(ok=True, source="provider", capability="model-vision",
                       text=txt, chars=len(txt), seconds=round(time.time() - t0, 2))
            return emit(out)
        if code != 200 or SAFETY_RE.search(e or ""):
            _latch_down(e or "http %s during transcribe" % code, "transcribe", http=code)
            out["latched"] = True
        out["provider_error"] = e or ("empty/NO_TEXT answer" if code == 200 else "http %s" % code)
        if a.mode == "provider":
            out.update(ok=False, error="provider failed and --mode provider forbids fallback")
            return emit(out)
    txt, err = local_ocr(p)
    if err:
        out.update(ok=False, source="none", error=err)
        return emit(out)
    out.update(ok=True, source="local-ocr", capability="ocr-text-only",
               text=txt, chars=len(txt), lines=[l for l in txt.split("\n") if l],
               seconds=round(time.time() - t0, 2))
    if not txt.strip():
        out["note"] = "no text detected by OCR; this image may carry no text at all"
    out["note_degraded"] = ("OCR reads TEXT only. It cannot describe photos, "
                            "interpret diagrams or reason about layout.")
    return emit(out)


def cmd_status(a):
    j = probe(a.alias, timeout=90)
    return emit({"ok": bool(j.get("ok")), "verb": "status",
                 "provider_vision": j.get("state"), "detail": j.get("detail"),
                 "http": j.get("http"), "wrote": j.get("wrote"), "read": j.get("read"),
                 "control_leaked": j.get("control_leaked", False),
                 "verified": bool(j.get("verified")), "alias": a.alias,
                 "next_probe_at": j.get("next_probe_at"),
                 "local_ocr_available": os.path.isfile(IMGTEXT)})


def cmd_refresh(a):
    _db_cache.update(ts=0.0, v=None)
    d = decide(alias=a.alias, allow_probe=a.probe)
    db = _db_verdict()
    return emit({"ok": bool(d.get("ok")), "verb": "refresh", "decision": d,
                 "db": {"path": str(DB_PATH), **{k: db.get(k) for k in
                        ("have", "ok", "run_id", "table", "n_rows", "ok_models")}},
                 "route": "local-ocr" if d.get("state") == "DOWN" else
                          ("provider" if d.get("ok") else "provider (unknown: no down-evidence)")})


def cmd_selftest(a):
    global DB_PATH, STATE, IN_PROXY, FORCE_LOCAL
    fails = []

    def chk(label, cond, extra=""):
        print("   %-4s %-46s %s" % ("OK" if cond else "FAIL", label, extra), file=sys.stderr)
        if not cond:
            fails.append(label)

    d = tempfile.mkdtemp(prefix="mc-vision-selftest-")
    verified = False
    old_db, old_state, old_force = DB_PATH, STATE, FORCE_LOCAL
    try:
        png = os.path.join(d, "n.png")
        n = random.randint(100000, 999999)
        _o, err = _imgtext("render", str(n), "--out", png, "--size", "64",
                           "--width", "12", "--margin", "24")
        chk("local render via imgtext", err is None, err or "")
        if err is None:
            txt, _e = local_ocr(png, timeout=60)
            got = "".join(c for c in (txt or "") if c.isdigit())
            chk("local OCR round trip EXACT", got == str(n), "wrote=%s read=%s" % (n, got))

        dbp = Path(d) / "cat.db"
        con = sqlite3.connect(dbp)
        con.executescript(
            "CREATE TABLE run(run_id INTEGER PRIMARY KEY, started_utc TEXT, finished_utc TEXT);"
            "CREATE TABLE probe(run_id INT, key INT, model TEXT, kind TEXT, verdict TEXT);")
        t1 = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() - 7200))
        con.execute("INSERT INTO run VALUES(1,?,?)", (t1, t1))
        con.execute("INSERT INTO probe VALUES(1,1,'m','vision','MODEL-NOT-FOUND')")
        con.commit(); con.close()
        DB_PATH = dbp; STATE = Path(d) / "latch.json"; FORCE_LOCAL = False
        _db_cache.update(ts=0.0, v=None)
        r1 = decide(allow_probe=False)
        chk("DB all-fail -> DOWN (no probe)", r1["state"] == "DOWN" and r1["source"] == "db", str(r1))
        con = sqlite3.connect(dbp)
        t2 = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() - 3600))
        con.execute("INSERT INTO run VALUES(2,?,?)", (t2, t2))
        con.execute("INSERT INTO probe VALUES(2,1,'m','vision','OK')")
        con.commit(); con.close()
        _db_cache.update(ts=0.0, v=None)
        r2 = decide(allow_probe=False)
        chk("newer DB run OK -> UP, latch cleared", r2["state"] == "UP" and r2["source"] == "db", str(r2))
        con = sqlite3.connect(dbp)
        t3 = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime())
        con.execute("INSERT INTO run VALUES(3,?, '')", (t3,))
        con.execute("INSERT INTO probe VALUES(3,1,'m','vision','MODEL-NOT-FOUND')")
        con.commit(); con.close()
        _db_cache.update(ts=0.0, v=None)
        r2b = decide(allow_probe=False)
        chk("UNFINISHED run is not evidence", r2b["state"] == "UP" and r2b.get("run_id") == 2, str(r2b))
        _latch_down("operator probe 503", "probe", http=503)
        _db_cache.update(ts=0.0, v=None)
        r3 = decide(allow_probe=False)
        chk("fresh latch overrides stale DB", r3["state"] == "DOWN" and r3["source"] == "probe", str(r3))
        t0 = time.time()
        r4 = decide(allow_probe=False)
        chk("open latch decide is instant (<0.5s)", time.time() - t0 < 0.5 and r4["state"] == "DOWN")
        STATE = Path(d) / "latch2.json"
        nf = note_failure(503, "Nvidia_nimException - content safety screening is temporarily unavailable")
        chk("live safety-503 opens the latch", nf.get("latched") is True, str(nf))
        chk("latched state is DOWN", decide(allow_probe=False)["state"] == "DOWN")
        chk("a 200 does not latch", note_failure(200, "ok").get("latched") is False)
        FORCE_LOCAL = True
        chk("FORCE_LOCAL overrides DB UP", decide(allow_probe=False)["source"] == "forced")
        FORCE_LOCAL = False

        tiny = base64.b64encode(Path(png).read_bytes()).decode()
        msgA = {"max_tokens": 64, "messages": [{"role": "user", "content": [
            {"type": "text", "text": "what does it say?"},
            {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": tiny}}]}]}
        orig = json.loads(json.dumps(msgA))
        _latch_down("planted", "probe", http=503)
        rep = transform_request(msgA)
        chk("transform acted on DOWN latch", rep.get("acted") is True, str(rep))
        blk = msgA["messages"][0]["content"][1]
        chk("image block replaced by labelled text",
            blk.get("type") == "text" and "Local OCR" in blk.get("text", ""))
        chk("no top-level keys added (BUG C)", set(msgA) == set(orig))
        chk("caller nested content untouched (COW)",
            orig["messages"][0]["content"][1]["type"] == "image")
        msgB = {"messages": [{"role": "user", "content": [
            {"type": "image_url", "image_url": {"url": "https://example.com/x.png"}}]}]}
        chk("remote URL image left for provider",
            transform_request(msgB).get("acted") is False)
        msgC = {"messages": [{"role": "user", "content": [
            {"type": "image_url", "image_url": {"url": "data:image/png;base64," + tiny}}]}]}
        chk("openai data-URL image transcribed", transform_request(msgC).get("acted") is True)
        bad = {"messages": [{"role": "user", "content": [
            {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                         "data": "!!!not-base64!!"}}]}]}
        chk("malformed base64 fails open", transform_request(bad).get("acted") is False)
        IN_PROXY = False
        chk("kill switch disables transform",
            transform_request(json.loads(json.dumps(orig))).get("acted") is False)
        IN_PROXY = True

        if not a.offline:
            j = probe(a.alias, timeout=90)
            chk("provider probe ran", j.get("state") in ("UP", "DOWN", "UNKNOWN", "INVALID"),
                "%s %s" % (j.get("state"), j.get("detail")))
            if j.get("ok"):
                code, txt, e = provider_transcribe(png, a.alias, 90)
                got = "".join(c for c in txt if c.isdigit())
                verified = (code == 200 and got == str(n))
                chk("provider reads the SAME image EXACTLY", verified, "http=%s" % code)
            else:
                print("   --   provider DOWN/UNKNOWN: local-ocr is the operative route", file=sys.stderr)
        return emit({"ok": not fails, "verb": "selftest", "offline": bool(a.offline),
                     "verified": verified, "failures": fails,
                     "note": "local path = OCR text extraction, not vision"})
    finally:
        DB_PATH, STATE, FORCE_LOCAL = old_db, old_state, old_force
        _db_cache.update(ts=0.0, v=None)
        shutil.rmtree(d, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description="DB-driven vision circuit + local OCR fallback")
    sub = ap.add_subparsers(dest="verb", required=True)
    r = sub.add_parser("read")
    r.add_argument("path")
    r.add_argument("--mode", choices=("auto", "provider", "local"), default="auto")
    r.add_argument("--alias", default=ALIAS)
    r.add_argument("--timeout", type=float, default=120)
    r.set_defaults(fn=cmd_read)
    s = sub.add_parser("status")
    s.add_argument("--alias", default=ALIAS)
    s.set_defaults(fn=cmd_status)
    f = sub.add_parser("refresh")
    f.add_argument("--probe", action="store_true")
    f.add_argument("--alias", default=ALIAS)
    f.set_defaults(fn=cmd_refresh)
    t = sub.add_parser("selftest")
    t.add_argument("--offline", action="store_true")
    t.add_argument("--alias", default=ALIAS)
    t.set_defaults(fn=cmd_selftest)
    a = ap.parse_args()
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
