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
# D-120: --trials did not exist here -- it belongs to stream_probe.sh. Three
# differential runs passed it, hit the unknown-arg branch and exited 2 before
# any HTTP call, and `|| true` discarded the rc. The harness then read 0/0 as
# "already clean". The image failure is NONDETERMINISTIC (2 OK / 1 NO_ANSWER /
# 1 BLIND on ONE pool), so repetition is the measurement, not a convenience.
TRIALS=1
# D-121: budget overrides, so the safe reasoning_budget can be MEASURED
# without editing config or restarting the proxy. RB goes top-level;
# TB uses the Anthropic-native thinking block. Empty = not sent.
RB=""
TB=""
while [ $# -gt 0 ]; do
  case "$1" in
    --trials) [ "$#" -ge 2 ] || { printf 'probe: --trials needs N\n' >&2; exit 2; }
              case "$2" in --*) printf 'probe: --trials needs N, got %s\n' "$2" >&2; exit 2 ;; esac
              TRIALS="$2"; shift 2 ;;
    --reasoning-budget) [ "$#" -ge 2 ] || { printf 'probe: --reasoning-budget needs N\n' >&2; exit 2; }
              case "$2" in --*) printf 'probe: --reasoning-budget needs N, got %s\n' "$2" >&2; exit 2 ;; esac
              RB="$2"; shift 2 ;;
    --thinking-budget) [ "$#" -ge 2 ] || { printf 'probe: --thinking-budget needs N\n' >&2; exit 2; }
              case "$2" in --*) printf 'probe: --thinking-budget needs N, got %s\n' "$2" >&2; exit 2 ;; esac
              TB="$2"; shift 2 ;;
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
                  # D-121: MEASURED IN A SANDBOX (not on this host) -- `--save --quiet` wrote
                  # "--quiet". Only --models had the flag guard; --save had none.
                  case "$2" in --*) printf 'probe: --save needs PATH, got %s\n' "$2" >&2; exit 2 ;; esac
                  SAVE="$2"; shift 2 ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) printf 'probe: unknown arg: %s\n' "$1" >&2; exit 2 ;;
  esac
done
case "$TRIALS$MAXTOK$TIMEOUT$RB$TB" in *[!0-9]*) printf 'probe: numeric args only\n' >&2; exit 2 ;; esac
case "$TARGET" in edge|backend|both) : ;; *) printf 'probe: --target edge|backend|both\n' >&2; exit 2 ;; esac
PY="$REPO/venv/bin/python"
[ -x "$PY" ] || PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"
"$PY" - "$REPO" "$MAXTOK" "$TIMEOUT" "$TARGET" "$MODELS" "$SAVE" "$TRIALS" "$RB" "$TB" <<'PI_PY'
import base64, json, os, random, re, struct, sys, time, zlib
import urllib.request, urllib.error

repo, maxtok, timeout, target, models, save, trials, rb, tb = sys.argv[1:10]
maxtok, timeout, trials = int(maxtok), int(timeout), int(trials)
if trials < 1:
    print("   note: --trials < 1 coerced to 1"); trials = 1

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
print("== IMAGE INPUT PROBE  max_tokens=%d target=%s trials=%d =="
      % (maxtok, target, trials))
print("   image: %dx%d grayscale PNG, %d bytes (%d b64) -- dependency-free" % (w, h, len(img), len(b64)))
print("   the number is random per run; a NO-IMAGE control proves it cannot be guessed")
print("   override: reasoning_budget=%s thinking.budget_tokens=%s"
      % (rb or "(not sent)", tb or "(not sent)"))
if save: print("   saved: %s" % save)

def ask(base, model, with_image):
    content = []
    if with_image:
        content.append({"type": "image",
                        "source": {"type": "base64", "media_type": "image/png", "data": b64}})
    content.append({"type": "text", "text": PROMPT})
    b = {"model": model, "max_tokens": maxtok,
         "messages": [{"role": "user", "content": content}]}
    if rb: b["reasoning_budget"] = int(rb)
    if tb: b["thinking"] = {"type": "enabled", "budget_tokens": int(tb)}
    body = json.dumps(b).encode()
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
for _trial in range(trials):
    for label, port in need:
        base = "http://127.0.0.1:%s" % port
        for model in models.split():
            r = ask(base, model, True); v = verdict(r)
            c = ask(base, model, False)
            cn = re.sub(r"[^0-9]", "", (c["text"] or "") + (c["think"] or ""))
            leaked = number in cn
            if leaked: invalid += 1
            if v != "VISION_OK": bad += 1
            # D-120: the summary must report EVERY trial. This assignment
            # OVERWROTE per trial, so a 4-trial run summarised ONE verdict --
            # fatal for a nondeterminism investigation, which is exactly what
            # the four picker names produced on ONE pool (2 OK, 1 NO_ANSWER,
            # 1 BLIND). Keep the list; the distribution is the finding.
            results.setdefault((label, model), []).append(v)
            print("   %-8s %-34s %-10s http=%s %5.1fs text=%d think=%d stop=%s served=%s"
                  % (label, model, v, r["http"], r["secs"], len(r["text"]), len(r["think"]),
                     r["stop"], r["model"]))
            if r["err"]: print("      err: %s" % r["err"])
            if v == "BLIND": print("      answer: %s" % r["text"][:150].replace("\n", " "))
            print("      no-image control: http=%s text=%d number-leaked=%s"
                  % (c["http"], len(c["text"]), "YES" if leaked else "no"))
if not results:
    # D-120: zero trials is NOT OBSERVED, never "clean". The previous harness
    # printed "baseline was already clean (0/0)" for runs that never started.
    print("NOT OBSERVED: zero trials completed -- no verdict is claimed.")
    sys.exit(3)
print("== VERDICT ==")
for (label, model), vs in results.items():
    print("   %-8s %-34s %s" % (label, model, " ".join(vs)))
    _ok = sum(1 for v in vs if v == "VISION_OK")
    print("      %d/%d VISION_OK" % (_ok, len(vs)))
if invalid:
    print("   INVALID: the number appeared WITHOUT an image in %d control(s)." % invalid)
    print("   The run proves nothing. Re-run; do not read the verdicts above.")
    sys.exit(1)
vision_alias = [m for m in models.split() if "vision" in m]
code_names = [m for m in models.split() if "vision" not in m]
ok = lambda m: all(results.get((l, m)) and
                   all(v == "VISION_OK" for v in results[(l, m)])
                   for l, _ in need)
if vision_alias and all(ok(m) for m in vision_alias) and not all(ok(m) for m in code_names):
    print("   LOCATED: the VISION alias reads the image; the names Claude Code sends do NOT.")
    print("   That is a ROUTING/alias problem, not a transport or client problem.")
elif all(ok(m) for m in models.split()):
    print("   ALL models read the image. The proxy path is NOT the fault at this size;")
    print("   re-run with --max-tokens 1024 to test the aux-budget path.")
else:
    _t = sum(len(v) for v in results.values())
    _g = sum(v.count("VISION_OK") for v in results.values())
    # D-121: MEASURED IN A SANDBOX -- with 3 of 4 trials VISION_OK the old branch
    # "NO model read the image". The prose was binary; the data is a
    # distribution. Report the counts and name no mechanism from a partial.
    print("   PARTIAL: %d/%d trials read the image." % (_g, _t))
    if _g == 0:
        print("   NO trial read the image (0/%d). Check HTTP codes and err lines." % _t)
    else:
        print("   Mixed outcome on one pool: NOT a routing verdict. Compare the")
        print("   text/think/stop columns above before naming a mechanism.")
print("IMAGE_PROBE=%s" % ("PASS" if bad == 0 and invalid == 0 else "FAIL"))
sys.exit(0 if bad == 0 and invalid == 0 else 1)
PI_PY
