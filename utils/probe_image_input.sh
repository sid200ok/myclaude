#!/usr/bin/env bash
# =============================================================================
# utils/probe_image_input.sh -- can the names Claude Code SENDS actually SEE an
# image? Measured with an unguessable number rendered into a PNG, plus a
# NO-IMAGE negative control so a guess can never score as sight.
#
# WHY THIS FILE EXISTS
#   Owner report: pasting an image into Claude Code's input box used to work and
#   now does not. Every existing gate posts TEXT ONLY (max_tokens:8, "hi"), so
#   the image path has NEVER been gated. tests/probe_vision_routing.py asks a
#   different question -- is routing across the VISION POOL deterministic. This
#   asks: do the aliases Claude Code actually sends (claude-opus-5-5,
#   -sonnet-5-5, -haiku-5-5) deliver the image to a model that can read it, or is
#   it silently dropped on the way to a text-only deployment? drop_params:true
#   is on 74/74 deployments, so a stripped image degrades to a confident HTTP
#   200 -- which no status-code gate can see.
#
# THE INSTRUMENT
#   A 6-digit number is generated per run and rendered as a dependency-free
#   grayscale PNG (pure zlib+struct, no Pillow). The model is asked to read it.
#   The digits cannot be guessed, and the SAME prompt is sent WITHOUT the image
#   as a control: if the number appears there, the run is INVALID, not a pass.
#
# VERDICTS
#   VISION_OK   the exact number is in the answer text
#   BLIND       HTTP 200, answer text present, number ABSENT  <- silent drop
#   NO_ANSWER   HTTP 200 but zero answer text (reasoning ate the budget)
#   HTTP_FAIL   non-200 before any answer
#   NOT OBSERVED  ports/key unreadable -- never reported as clean
#
# SAFETY
#   Read-only. No config writes, no restarts, no secret values printed.
#   Nothing is written to disk unless --save PATH is given.
#
# EXIT CODES  0 all models saw the image   1 any failure   2 usage   3 not observed
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
MAXTOK=8192
TIMEOUT=180
TARGET="edge"
MODELS="claude-opus-5-5 claude-3-5-sonnet-20241022-vision"
SAVE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --max-tokens) [ "$#" -ge 2 ] || { printf 'probe: --max-tokens needs N\n' >&2; exit 2; }
                  MAXTOK="$2"; shift 2 ;;
    --timeout)    [ "$#" -ge 2 ] || { printf 'probe: --timeout needs N\n' >&2; exit 2; }
                  TIMEOUT="$2"; shift 2 ;;
    --models)     [ "$#" -ge 2 ] || { printf 'probe: --models needs a list\n' >&2; exit 2; }
                  case "$2" in --*) printf 'probe: --models needs a list\n' >&2; exit 2 ;; esac
                  MODELS="$2"; shift 2 ;;
    --target)     [ "$#" -ge 2 ] || { printf 'probe: --target needs edge|backend|both\n' >&2; exit 2; }
                  TARGET="$2"; shift 2 ;;
    --save)       [ "$#" -ge 2 ] || { printf 'probe: --save needs PATH\n' >&2; exit 2; }
                  SAVE="$2"; shift 2 ;;
    -h|--help)    sed -n '2,33p' "$0"; exit 0 ;;
    *) printf 'probe: unknown arg: %s\n' "$1" >&2; exit 2 ;;
  esac
done
case "$MAXTOK$TIMEOUT" in *[!0-9]*) printf 'probe: numeric args only\n' >&2; exit 2 ;; esac
case "$TARGET" in edge|backend|both) : ;; *) printf 'probe: --target edge|backend|both\n' >&2; exit 2 ;; esac
PY="$REPO/venv/bin/python"
[ -x "$PY" ] || PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
"$PY" - "$REPO" "$MAXTOK" "$TIMEOUT" "$TARGET" "$MODELS" "$SAVE" <<'PI_PY'
import base64, json, os, random, re, struct, sys, time, zlib
import urllib.request, urllib.error

repo, maxtok, timeout, target, models, save = sys.argv[1:7]
maxtok, timeout = int(maxtok), int(timeout)

FONT = {
 "0":["01110","10001","10011","10101","11001","10001","01110"],
 "1":["00100","01100","00100","00100","00100","00100","01110"],
 "2":["01110","10001","00001","00010","00100","01000","11111"],
 "3":["11111","00010","00100","00010","00001","10001","01110"],
 "4":["00010","00110","01010","10010","11111","00010","00010"],
 "5":["11111","10000","11110","00001","00001","10001","01110"],
 "6":["00110","01000","10000","11110","10001","10001","01110"],
 "7":["11111","00001","00010","00100","01000","01000","01000"],
 "8":["01110","10001","10001","01110","10001","10001","01110"],
 "9":["01110","10001","10001","01111","00001","00010","01100"],
}
def render(text, scale=16, pad=16):
    cw, ch = 5*scale, 7*scale
    w = pad + len(text)*(cw+pad); h = ch + 2*pad
    g = [[255]*w for _ in range(h)]
    x0 = pad
    for c in text:
        rows = FONT[c]
        for ry in range(7):
            for rx in range(5):
                if rows[ry][rx] == "1":
                    for dy in range(scale):
                        for dx in range(scale):
                            g[pad+ry*scale+dy][x0+rx*scale+dx] = 0
        x0 += cw + pad
    return w, h, [bytes(r) for r in g]
def png(w, h, rows):
    raw = b"".join(b"\x00"+r for r in rows)
    def chunk(t, d):
        c = t+d
        return struct.pack(">I", len(d))+c+struct.pack(">I", zlib.crc32(c) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9))
            + chunk(b"IEND", b""))

def portfile(n):
    try:
        v = open(os.path.join(repo, n), encoding="utf-8").read().strip()
        return v if re.fullmatch(r"[0-9]{2,5}", v) else ""
    except OSError:
        return ""
key = ""
try:
    for line in open(os.path.join(repo, ".env"), encoding="utf-8"):
        m = re.match(r'^LITELLM_MASTER_KEY=(.+)$', line.strip())
        if m:
            key = m.group(1).strip().strip('"').strip("'"); break
except OSError:
    pass
ep, bp = portfile(".nginx_port"), portfile(".litellm_port")
need = []
if target in ("edge", "both"): need.append(("edge", ep))
if target in ("backend", "both"): need.append(("backend", bp))
if not key or any(not p for _, p in need):
    print("NOT OBSERVED: key=%s edge=%s backend=%s"
          % ("present" if key else "ABSENT", ep or "ABSENT", bp or "ABSENT"))
    sys.exit(3)

number = "".join(random.choice("0123456789") for _ in range(6))
w, h, rows = render(number)
img = png(w, h, rows)
b64 = base64.b64encode(img).decode()
if save:
    with open(save, "wb") as f: f.write(img)
PROMPT = "Read the number printed in this image. Reply with the digits only."
print("== IMAGE INPUT PROBE  max_tokens=%d target=%s ==" % (maxtok, target))
print("   image: %dx%d grayscale PNG, %d bytes (%d b64) -- dependency-free" % (w, h, len(img), len(b64)))
print("   the number is random per run; a NO-IMAGE control proves it cannot be guessed")
if save: print("   saved: %s" % save)

def ask(base, model, with_image):
    content = []
    if with_image:
        content.append({"type": "image",
                        "source": {"type": "base64", "media_type": "image/png", "data": b64}})
    content.append({"type": "text", "text": PROMPT})
    body = json.dumps({"model": model, "max_tokens": maxtok,
                       "messages": [{"role": "user", "content": content}]}).encode()
    req = urllib.request.Request(base + "/v1/messages", data=body,
        headers={"content-type": "application/json", "x-api-key": key,
                 "anthropic-version": "2023-06-01"})
    t0 = time.time(); http = None; err = None; d = {}
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            http = r.status
            d = json.loads(r.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        http = e.code
        try: err = e.read().decode("utf-8", "replace")[:220]
        except Exception: err = "HTTP %s" % e.code
    except Exception as e:
        err = type(e).__name__ + ": " + str(e)[:180]
    txt = []; think = []
    for blk in (d.get("content") or []):
        t = blk.get("type")
        if t == "text": txt.append(blk.get("text") or "")
        elif t == "thinking": think.append(blk.get("thinking") or "")
    if not txt and d.get("reasoning_content"): think.append(str(d["reasoning_content"]))
    return dict(http=http, err=err, text="".join(txt), think="".join(think),
                stop=d.get("stop_reason"), secs=time.time()-t0, model=d.get("model"))

def verdict(r):
    if r["http"] != 200: return "HTTP_FAIL"
    if not r["text"].strip(): return "NO_ANSWER"
    if number in re.sub(r"[^0-9]", "", r["text"]) or number in r["text"]: return "VISION_OK"
    return "BLIND"

bad = 0; invalid = 0; results = {}
for label, port in need:
    base = "http://127.0.0.1:%s" % port
    for model in models.split():
        r = ask(base, model, True); v = verdict(r)
        c = ask(base, model, False)
        cn = re.sub(r"[^0-9]", "", (c["text"] or "") + (c["think"] or ""))
        leaked = number in cn
        if leaked: invalid += 1
        if v != "VISION_OK": bad += 1
        results[(label, model)] = v
        print("   %-8s %-34s %-10s http=%s %5.1fs text=%d think=%d stop=%s served=%s"
              % (label, model, v, r["http"], r["secs"], len(r["text"]), len(r["think"]),
                 r["stop"], r["model"]))
        if r["err"]: print("      err: %s" % r["err"])
        if v == "BLIND": print("      answer: %s" % r["text"][:150].replace("\n", " "))
        print("      no-image control: http=%s text=%d number-leaked=%s"
              % (c["http"], len(c["text"]), "YES" if leaked else "no"))
print("== VERDICT ==")
for (label, model), v in results.items():
    print("   %-8s %-34s %s" % (label, model, v))
if invalid:
    print("   INVALID: the number appeared WITHOUT an image in %d control(s)." % invalid)
    print("   The run proves nothing. Re-run; do not read the verdicts above.")
    sys.exit(1)
vision_alias = [m for m in models.split() if "vision" in m]
code_names = [m for m in models.split() if "vision" not in m]
ok = lambda m: all(results.get((l, m)) == "VISION_OK" for l, _ in need)
if vision_alias and all(ok(m) for m in vision_alias) and not all(ok(m) for m in code_names):
    print("   LOCATED: the VISION alias reads the image; the names Claude Code sends do NOT.")
    print("   That is a ROUTING/alias problem, not a transport or client problem.")
elif all(ok(m) for m in models.split()):
    print("   ALL models read the image. The proxy path is NOT the fault at this size;")
    print("   re-run with --max-tokens 1024 to test the aux-budget path.")
elif not any(ok(m) for m in models.split()):
    print("   NO model read the image, including the vision alias. Upstream/carrier")
    print("   problem, not the alias map. Check the HTTP codes and err lines above.")
print("IMAGE_PROBE=%s" % ("PASS" if bad == 0 and invalid == 0 else "FAIL"))
sys.exit(0 if bad == 0 and invalid == 0 else 1)
PI_PY
