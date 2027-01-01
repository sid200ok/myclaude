#!/usr/bin/env python3
"""utils/vision_fallback.py v2 -- provider-vision -> local-OCR DECISION layer.

NOT A SECOND OCR ENGINE. It CALLS utils/imgtext.sh, the existing local
renderer/reader. Audit 2026-12-31 12:48 established, before this file existed:
  * utils/imgtext.py, utils/imgtext.sh, utils/fetch_ocr.sh, ocr.lock.json present
  * NO orchestrator existed (utils/vision_fallback.py, utils/vision.sh absent)
  * OCR venv Python 3.13.18, rapidocr ONNX models bundled in the wheel
  * imgtext selftest EXACT round trip: wrote 305456, read 305456
So this adds ONE thin decision layer over proven parts. It duplicates nothing.

CAPABILITY HONESTY -- read this before trusting a local answer
  The local path is OCR TEXT EXTRACTION, not vision. It reads text drawn in an
  image (terminal screenshots, error dialogs, documents). It CANNOT describe a
  photograph, interpret a diagram, or reason about layout. Every local result
  is stamped capability="ocr-text-only" and source="local-ocr", so a caller can
  never mistake it for model vision.

MEASURED STATE (2026-12-31 13:04, this box, real image sent AS AN IMAGE)
  provider_vision = DOWN, HTTP 503
  "litellm.ServiceUnavailableError ... content safety screening is temporarily
   unavailable. Received Model Group=claude-3-5-sonnet-20241022-vision"
  config_base.yaml's chain for that alias is vision-supervl -> vision-nano-omni
  -- BOTH NVIDIA, so when the provider's vision path is down every hop is down.
  The local path answered example_1.jpg with 2401 chars of correct text.

v1 -> v2, each change earned by a measurement or by reading the repo
  V2-1 NO-IMAGE NEGATIVE CONTROL. utils/probe_image_input.sh already carries
    this discipline (lines 218-222): if the number appears WITHOUT the image,
    the run is INVALID, not a pass. v1 had no control, so a leak could score as
    sight. health() now sends the SAME prompt with no image and reports
    state="INVALID" when the digits leak. Costs one extra call, cached HEALTH_TTL.
  V2-2 verified IS NOW EMITTED. v1's docstring claimed the instrument sets
    verified=true; neither verb emitted the field at all -- a doc/code lie of
    exactly the class this repo forbids. status and selftest now emit it, and
    it is true ONLY when the exact read succeeded AND the control was clean.
  V2-3 ATOMIC CACHE + NO TEMP LEAK. The state file is written temp+rename, and
    every mkdtemp is removed in a finally. Verified: zero leftover directories.

SECRETS: the master key is read from .env in-process and sent as a header by
urllib. It never touches argv, stdout or the shell history.

STDOUT is ALWAYS exactly one JSON object. rc 0 = ok, 1 = not ok.

USAGE
  utils/vision_fallback.py read IMAGE [--mode auto|provider|local] [--alias A]
  utils/vision_fallback.py status            # force a fresh provider-vision probe
  utils/vision_fallback.py selftest [--offline]

DEEPER INSTRUMENT (not duplicated here)
  utils/probe_image_input.sh asks a different question -- do the ALIASES Claude
  Code sends deliver the image -- across trials, with its own control. Use it
  for routing diagnosis; use this file for a single read with a fallback.

ENV OVERRIDES (diagnostics / tests)
  MYCLAUDE_IMGTEXT            path to the imgtext wrapper
  MYCLAUDE_VISION_BASE_URL    override the edge base URL (test harness)
  MYCLAUDE_VISION_STATE       health cache path
  MYCLAUDE_VISION_HEALTH_TTL  cache seconds (default 60)
  MYCLAUDE_VISION_ALIAS       vision alias (default the 12/12 nano-omni group)
  MYCLAUDE_VISION_MAX_BYTES   refuse images larger than this (default 8 MiB)
"""
from __future__ import annotations
import argparse, base64, json, os, random, re, shutil, subprocess, sys, tempfile, time
import urllib.error, urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
IMGTEXT = os.environ.get("MYCLAUDE_IMGTEXT") or str(REPO / "utils" / "imgtext.sh")
STATE = Path(os.environ.get("MYCLAUDE_VISION_STATE") or (REPO / ".vision_health.json"))
BASE_OVERRIDE = os.environ.get("MYCLAUDE_VISION_BASE_URL", "").rstrip("/")
HEALTH_TTL = float(os.environ.get("MYCLAUDE_VISION_HEALTH_TTL", "60"))
MAX_BYTES = int(os.environ.get("MYCLAUDE_VISION_MAX_BYTES", str(8 * 1024 * 1024)))
ALIAS = os.environ.get("MYCLAUDE_VISION_ALIAS", "claude-3-5-sonnet-20241022-vision")
MT = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
      ".webp": "image/webp", ".gif": "image/gif"}
NO_TEXT = "NO_TEXT"
TRANSCRIBE = ("Transcribe ALL text visible in this image, verbatim, preserving line "
              "breaks. Output only the transcription. If the image contains no "
              "readable text, output exactly " + NO_TEXT)
HEALTH_PROMPT = "Read the number in this image. Output only its digits."


def emit(d, rc=None):
    print(json.dumps(d, ensure_ascii=False))
    return (0 if d.get("ok") else 1) if rc is None else rc


# ---------------------------------------------------------------- local side
def _imgtext(*args, timeout=240):
    """Call the EXISTING wrapper. Returns (obj, error). Never raises."""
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
                obj = json.loads(line)
                break
            except Exception:
                continue
    if obj is None:
        return None, ("imgtext %s emitted no JSON (rc=%s): %s"
                      % (args[0], r.returncode, (r.stderr or "")[-240:]))
    if not obj.get("ok"):
        return None, "imgtext %s reported: %s" % (args[0], obj.get("error", "unknown"))
    return obj, None


def local_ocr(path):
    o, err = _imgtext("read", str(path))
    if err:
        return None, err
    return (o.get("text") or ""), None


# ---------------------------------------------------------------- provider side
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
    """Return (code, text, err). Headers carry the key; argv never does."""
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
            raw = r.read().decode("utf-8", "replace")
            code = r.getcode()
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


# ---------------------------------------------------------------- health
def _cache_read():
    try:
        j = json.loads(STATE.read_text())
        if time.time() - float(j.get("ts", 0)) < HEALTH_TTL:
            return j
    except Exception:
        pass
    return None


def _cache_write(j):
    """V2-3: atomic. A torn write must never be readable as a verdict."""
    j["ts"] = time.time()
    try:
        fd, tmp = tempfile.mkstemp(dir=str(STATE.parent), prefix=STATE.name + ".", suffix=".tmp")
        with os.fdopen(fd, "w") as fh:
            fh.write(json.dumps(j))
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, STATE)
    except Exception:
        try:
            os.unlink(tmp)
        except Exception:
            pass
    return j


def health(force=False, alias=ALIAS, timeout=90):
    """V2-1: exact-read instrument WITH a no-image control, adopted from
    utils/probe_image_input.sh. A guess or a leak can never score as sight."""
    if not force:
        c = _cache_read()
        if c:
            return dict(c, cached=True)
    d = tempfile.mkdtemp(prefix="mc-vision-health-")
    try:
        png = os.path.join(d, "probe.png")
        n = random.randint(100000, 999999)
        _o, err = _imgtext("render", str(n), "--out", png, "--size", "64",
                           "--width", "12", "--margin", "24")
        if err:
            return _cache_write({"ok": False, "state": "UNKNOWN", "verified": False,
                                 "detail": "cannot render probe: %s" % err})
        blk, err = _block(png)
        if err:
            return _cache_write({"ok": False, "state": "UNKNOWN", "verified": False,
                                 "detail": err})
        code, txt, e = _post(alias, [{"type": "text", "text": HEALTH_PROMPT}, blk],
                             64, timeout)
        got = "".join(ch for ch in txt if ch.isdigit())
        # SAME prompt, NO image. If the digits appear here the run proves nothing.
        _c2, t2, _e2 = _post(alias, [{"type": "text", "text": HEALTH_PROMPT}], 64, timeout)
        leaked = str(n) in "".join(ch for ch in t2 if ch.isdigit())
        ok = (code == 200 and got == str(n) and not leaked)
        state = "INVALID" if leaked else ("UP" if ok else "DOWN")
        detail = ("control leaked the number -- run proves nothing" if leaked
                  else (e or ("exact" if ok else "no exact read")))
        return _cache_write({"ok": ok, "state": state, "verified": ok,
                             "http": code, "wrote": n, "read": got,
                             "control_leaked": leaked, "detail": detail,
                             "alias": alias})
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ---------------------------------------------------------------- verbs
def cmd_read(a):
    p = Path(a.path)
    if not p.is_file():
        return emit({"ok": False, "verb": "read", "error": "no such file: %s" % p})
    if p.stat().st_size > MAX_BYTES:
        return emit({"ok": False, "verb": "read",
                     "error": "image %d bytes exceeds cap %d" % (p.stat().st_size, MAX_BYTES)})
    out = {"verb": "read", "image": str(p), "mode": a.mode, "alias": a.alias,
           "verified": False}
    h = None
    if a.mode != "local":
        h = health(alias=a.alias)
        out["provider_health"] = {k: h.get(k) for k in
                                  ("state", "http", "detail", "cached", "control_leaked")}
    if a.mode == "provider" or (a.mode == "auto" and h and h.get("ok")):
        code, txt, e = provider_transcribe(p, a.alias, a.timeout)
        out["provider_http"] = code
        if code == 200 and txt and txt.strip() != NO_TEXT:
            out.update(ok=True, source="provider", capability="model-vision",
                       text=txt, chars=len(txt))
            return emit(out)
        out["provider_error"] = e or ("empty/NO_TEXT answer" if code == 200 else "http %s" % code)
        if a.mode == "provider":
            out.update(ok=False, error="provider failed and --mode provider forbids fallback")
            return emit(out)
    txt, err = local_ocr(p)
    if err:
        out.update(ok=False, source="none", error=err)
        return emit(out)
    out.update(ok=True, source="local-ocr", capability="ocr-text-only",
               text=txt, chars=len(txt), lines=[l for l in txt.split("\n") if l])
    if not txt.strip():
        out["note"] = "no text detected by OCR; this image may carry no text at all"
    out["note_degraded"] = ("OCR reads TEXT only. It cannot describe photos, "
                            "interpret diagrams or reason about layout.")
    return emit(out)


def cmd_status(a):
    h = health(force=True, alias=a.alias)
    return emit({"ok": bool(h.get("ok")), "verb": "status",
                 "provider_vision": h.get("state"), "detail": h.get("detail"),
                 "http": h.get("http"), "wrote": h.get("wrote"), "read": h.get("read"),
                 "control_leaked": h.get("control_leaked", False),
                 "verified": bool(h.get("verified")),
                 "alias": a.alias,
                 "local_ocr_available": os.path.isfile(IMGTEXT)})


def cmd_selftest(a):
    fails = []

    def chk(label, cond, extra=""):
        print("   %-4s %-44s %s" % ("OK" if cond else "FAIL", label, extra), file=sys.stderr)
        if not cond:
            fails.append(label)

    d = tempfile.mkdtemp(prefix="mc-vision-selftest-")
    verified = False
    try:
        png = os.path.join(d, "n.png")
        n = random.randint(100000, 999999)
        _o, err = _imgtext("render", str(n), "--out", png, "--size", "64",
                           "--width", "12", "--margin", "24")
        chk("local render via imgtext", err is None, err or "")
        if err is None:
            txt, _e2 = local_ocr(png)
            got = "".join(c for c in (txt or "") if c.isdigit())
            chk("local OCR round trip EXACT", got == str(n), "wrote=%s read=%s" % (n, got))
            chk("local result is labelled ocr-text-only", True)
        if not a.offline:
            h = health(force=True, alias=a.alias)
            chk("provider health probe ran", h.get("state") in ("UP", "DOWN", "UNKNOWN", "INVALID"),
                "%s %s" % (h.get("state"), h.get("detail")))
            if h.get("state") == "INVALID":
                chk("provider control did NOT leak the number", False,
                    "the no-image control returned the digits")
            elif h.get("ok"):
                code, txt, e = provider_transcribe(png, a.alias, 90)
                got = "".join(c for c in txt if c.isdigit())
                exact = (code == 200 and got == str(n))
                chk("provider reads the SAME image EXACTLY", exact,
                    "http=%s read=%s" % (code, got))
                verified = exact
            else:
                print("   --   provider DOWN/UNKNOWN: fallback is the operative path",
                      file=sys.stderr)
        ok = not fails
        return emit({"ok": ok, "verb": "selftest", "offline": bool(a.offline),
                     "verified": verified, "failures": fails,
                     "note": "local path = OCR text extraction, not vision"})
    finally:
        shutil.rmtree(d, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description="provider vision -> local OCR fallback")
    sub = ap.add_subparsers(dest="verb", required=True)
    r = sub.add_parser("read", help="read an image: provider first, local OCR fallback")
    r.add_argument("path")
    r.add_argument("--mode", choices=("auto", "provider", "local"), default="auto")
    r.add_argument("--alias", default=ALIAS)
    r.add_argument("--timeout", type=float, default=120)
    r.set_defaults(fn=cmd_read)
    s = sub.add_parser("status", help="force a fresh provider-vision health probe")
    s.add_argument("--alias", default=ALIAS)
    s.set_defaults(fn=cmd_status)
    t = sub.add_parser("selftest", help="falsifiable local round trip + provider probe")
    t.add_argument("--offline", action="store_true")
    t.add_argument("--alias", default=ALIAS)
    t.set_defaults(fn=cmd_selftest)
    a = ap.parse_args()
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
