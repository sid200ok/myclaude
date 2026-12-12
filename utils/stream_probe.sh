#!/usr/bin/env bash
# =============================================================================
# utils/stream_probe.sh -- assert the SSE TERMINATOR, not the HTTP status.
#
# WHY THIS FILE EXISTS
#   Every behavioural gate in this project posted {"max_tokens": 8} with NO
#   "stream" field. Claude Code sends stream:true and reads SSE for tens of
#   seconds. A proxy can answer an 8-token non-streaming request perfectly and
#   still truncate a long stream -- which is exactly the failure the owner hit:
#     "API Error: The response stopped arriving. The response above may be
#      incomplete."
#   A 200 status proves the stream STARTED. Only `message_stop` proves it
#   FINISHED. This tool measures that, at both layers, so the cause is located
#   rather than argued about.
#
# THE DECISIVE A/B
#   backend-direct (127.0.0.1:.litellm_port) bypasses nginx entirely.
#   edge          (127.0.0.1:.nginx_port)   traverses it.
#   backend COMPLETE + edge TRUNCATED  -> nginx implicated.
#   both TRUNCATED                     -> upstream/LiteLLM/guard; nginx exonerated.
#   both COMPLETE                      -> not reproduced at this size; raise --max-tokens.
#
# FIVE VERDICTS, each a distinct mechanism
#   COMPLETE   message_stop present, answer text > 0
#   TRUNCATED  no message_stop (drop, reset, or mid-stream error)
#   STARVED    message_stop PRESENT but zero answer text -- reasoning ate the
#              budget. Protocol-complete, so a DIFFERENT error class.
#   HTTP_FAIL  non-200 before any stream (400/401/429/503)
#   NOT OBSERVED  ports/key unreadable -- never reported as clean
#
# SAFETY
#   Read-only. Never writes config, never restarts anything, never prints the
#   master key. Reads .env for the key and the two state files for ports.
#
# EXIT CODES
#   0 every probe COMPLETE   1 any TRUNCATED/STARVED/HTTP_FAIL
#   2 usage                  3 NOT OBSERVED
# =============================================================================
set -uo pipefail

REPO="${MYCLAUDE_DIR:-${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
TRIALS=3
# D-122: request-level reasoning_budget override, so the TEXT side can be
# measured without editing config or restarting. Empty = not sent.
RB=""
MAXTOK=2048
MODEL="claude-opus-5-5"
TIMEOUT=180
TARGET="both"

while [ $# -gt 0 ]; do
  case "$1" in
    --trials)
      # D-122: shift 2 with one positional left returns 1 and DOES NOT SHIFT,
      # so the while loop re-reads the same flag forever. D-106 fixed this in
      # verify.sh and ship.sh and MISSED this file -- one policy, three writers,
      # two fixed. An agent calling this with a missing value got a Bash call
      # with no output and no end.
      [ "$#" -ge 2 ] || { printf 'stream_probe: %s needs a value\n' "$1" >&2; exit 2; }
      case "$2" in --*) printf 'stream_probe: %s needs a value, got %s\n' "$1" "$2" >&2; exit 2 ;; esac
      TRIALS="$2"; shift 2 ;;
    --max-tokens)
      # D-122: shift 2 with one positional left returns 1 and DOES NOT SHIFT,
      # so the while loop re-reads the same flag forever. D-106 fixed this in
      # verify.sh and ship.sh and MISSED this file -- one policy, three writers,
      # two fixed. An agent calling this with a missing value got a Bash call
      # with no output and no end.
      [ "$#" -ge 2 ] || { printf 'stream_probe: %s needs a value\n' "$1" >&2; exit 2; }
      case "$2" in --*) printf 'stream_probe: %s needs a value, got %s\n' "$1" "$2" >&2; exit 2 ;; esac
      MAXTOK="$2"; shift 2 ;;
    --model)
      # D-122: shift 2 with one positional left returns 1 and DOES NOT SHIFT,
      # so the while loop re-reads the same flag forever. D-106 fixed this in
      # verify.sh and ship.sh and MISSED this file -- one policy, three writers,
      # two fixed. An agent calling this with a missing value got a Bash call
      # with no output and no end.
      [ "$#" -ge 2 ] || { printf 'stream_probe: %s needs a value\n' "$1" >&2; exit 2; }
      case "$2" in --*) printf 'stream_probe: %s needs a value, got %s\n' "$1" "$2" >&2; exit 2 ;; esac
      MODEL="$2"; shift 2 ;;
    --timeout)
      # D-122: shift 2 with one positional left returns 1 and DOES NOT SHIFT,
      # so the while loop re-reads the same flag forever. D-106 fixed this in
      # verify.sh and ship.sh and MISSED this file -- one policy, three writers,
      # two fixed. An agent calling this with a missing value got a Bash call
      # with no output and no end.
      [ "$#" -ge 2 ] || { printf 'stream_probe: %s needs a value\n' "$1" >&2; exit 2; }
      case "$2" in --*) printf 'stream_probe: %s needs a value, got %s\n' "$1" "$2" >&2; exit 2 ;; esac
      TIMEOUT="$2"; shift 2 ;;
    --target)
      # D-122: shift 2 with one positional left returns 1 and DOES NOT SHIFT,
      # so the while loop re-reads the same flag forever. D-106 fixed this in
      # verify.sh and ship.sh and MISSED this file -- one policy, three writers,
      # two fixed. An agent calling this with a missing value got a Bash call
      # with no output and no end.
      [ "$#" -ge 2 ] || { printf 'stream_probe: %s needs a value\n' "$1" >&2; exit 2; }
      case "$2" in --*) printf 'stream_probe: %s needs a value, got %s\n' "$1" "$2" >&2; exit 2 ;; esac
      TARGET="$2"; shift 2 ;;
    --reasoning-budget)
      # D-122: shift 2 with one positional left returns 1 and DOES NOT SHIFT,
      # so the while loop re-reads the same flag forever. D-106 fixed this in
      # verify.sh and ship.sh and MISSED this file -- one policy, three writers,
      # two fixed. An agent calling this with a missing value got a Bash call
      # with no output and no end.
      [ "$#" -ge 2 ] || { printf 'stream_probe: %s needs a value\n' "$1" >&2; exit 2; }
      case "$2" in --*) printf 'stream_probe: %s needs a value, got %s\n' "$1" "$2" >&2; exit 2 ;; esac
      RB="$2"; shift 2 ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) printf 'unknown arg: %s\n' "$1" >&2; exit 2 ;;
  esac
done
case "$TRIALS$MAXTOK$TIMEOUT$RB" in *[!0-9]*) printf 'numeric args only\n' >&2; exit 2 ;; esac
case "$TARGET" in both|edge|backend) : ;; *) printf 'target: both|edge|backend\n' >&2; exit 2 ;; esac

PY="$REPO/venv/bin/python"
[ -x "$PY" ] || PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"

"$PY" - "$REPO" "$TRIALS" "$MAXTOK" "$MODEL" "$TIMEOUT" "$TARGET" "$RB" <<'SP_PY'
import json, os, re, sys, time, urllib.request, urllib.error

repo, trials, maxtok, model, timeout, target, rb = sys.argv[1:8]
trials, maxtok, timeout = int(trials), int(maxtok), int(timeout)
# D-98: a stream can be protocol-COMPLETE and still contain a silence long
# enough that Claude Code aborts with "the response stopped arriving".
# Override inline: MYCLAUDE_GAP_LIMIT=20 bash utils/stream_probe.sh ...
GAPLIMIT = float(os.environ.get("MYCLAUDE_GAP_LIMIT", "30"))

def portfile(name):
    try:
        v = open(os.path.join(repo, name), encoding="utf-8").read().strip()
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
if not key or (target in ("both", "edge") and not ep) or (target in ("both", "backend") and not bp):
    print("NOT OBSERVED: key=%s edge=%s backend=%s"
          % ("present" if key else "ABSENT", ep or "ABSENT", bp or "ABSENT"))
    sys.exit(3)

PROMPT = ("Write a detailed technical explanation of how a reverse proxy handles "
          "server-sent events, covering buffering, timeouts and connection reuse. "
          "Use at least six paragraphs.")

def probe(base):
    _b = {"model": model, "max_tokens": maxtok, "stream": True,
          "messages": [{"role": "user", "content": PROMPT}]}
    if rb: _b["reasoning_budget"] = int(rb)
    body = json.dumps(_b).encode()
    req = urllib.request.Request(base + "/v1/messages", data=body,
        headers={"content-type": "application/json", "x-api-key": key,
                 "anthropic-version": "2023-06-01", "accept": "text/event-stream"})
    t0 = time.time(); first = None; nbytes = 0
    # TTFB and total CANNOT see a mid-stream stall. Track the MAX GAP
    # between consecutive reads, and the byte offset where it happened.
    # D-100: _last starts at None, NOT t0. The first read's "gap" IS the
    # time-to-first-byte, and the guard queues by design -- counting it
    # would RED a healthy queued request. ttfb is reported separately.
    _last = None; gapmax = 0.0; gapat = 0
    ev = {}; stop = None; term = False; err = None; txt = 0; think = 0; http = None
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            http = r.status
            for raw in r:
                if first is None:
                    first = time.time() - t0
                nbytes += len(raw)
                _now = time.time()
                if _last is not None and _now - _last > gapmax:
                    gapmax = _now - _last; gapat = nbytes
                _last = _now
                line = raw.decode("utf-8", "replace").strip()
                if line.startswith("event:"):
                    n = line.split(":", 1)[1].strip(); ev[n] = ev.get(n, 0) + 1
                elif line.startswith("data:"):
                    try:
                        d = json.loads(line[5:].strip())
                    except Exception:
                        continue
                    t = d.get("type")
                    if t:
                        ev[t] = ev.get(t, 0) + 1
                    if t == "message_stop":
                        term = True
                    if t == "message_delta":
                        sr = (d.get("delta") or {}).get("stop_reason")
                        if sr: stop = sr
                    if t == "content_block_delta":
                        dd = d.get("delta") or {}
                        if dd.get("type") == "text_delta":
                            txt += len(dd.get("text") or "")
                        elif dd.get("type") == "thinking_delta":
                            think += len(dd.get("thinking") or "")
                    if t == "error":
                        err = json.dumps(d)[:200]
    except urllib.error.HTTPError as e:
        http = e.code
        try:
            err = "HTTP %s %s" % (e.code, e.read().decode()[:160])
        except Exception:
            err = "HTTP %s" % e.code
    except Exception as e:
        err = type(e).__name__ + ": " + str(e)[:160]
    return dict(http=http, first=first, elapsed=time.time() - t0, bytes=nbytes,
                events=ev, stop=stop, term=term, err=err, text=txt, think=think,
                gapmax=gapmax, gapat=gapat)

def verdict(r):
    # D-98: the old logic returned COMPLETE for stop_reason=max_tokens.
    # MEASURED on the owner's own six trials: 3 of 6 were max_tokens with
    # think > text -- the answer was CUT, and the tool called it COMPLETE.
    if r["http"] != 200: return "HTTP_FAIL"
    if not r["term"]:    return "TRUNCATED"
    # D-100: TRANSPORT classes outrank CONTENT classes. MEASURED: with
    # MYCLAUDE_GAP_LIMIT=0 the run returned STARVED while the STALL detail
    # line printed -- text==0 was tested first, so content shadowed transport.
    if r["gapmax"] > GAPLIMIT: return "STALLED"
    if r["text"] == 0:   return "STARVED"
    if r["stop"] == "max_tokens": return "BUDGET_CUT"
    return "COMPLETE"

targets = []
if target in ("both", "backend"): targets.append(("backend", "http://127.0.0.1:%s" % bp))
if target in ("both", "edge"):    targets.append(("edge",    "http://127.0.0.1:%s" % ep))

print("== STREAM PROBE  model=%s max_tokens=%d trials=%d reasoning_budget=%s =="
      % (model, maxtok, trials, rb or "(not sent)"))
print("   terminator required: message_stop   (a 200 alone proves nothing)")
res = {}
bad = 0
for name, base in targets:
    got = []
    for i in range(trials):
        r = probe(base); v = verdict(r); got.append(v)
        if v != "COMPLETE": bad += 1
        print("   %-8s trial %d/%d  %-11s http=%s ttfb=%s total=%.1fs GAPMAX=%.1fs bytes=%d text=%d think=%d stop=%s term=%s"
              % (name, i + 1, trials, v, r["http"],
                 ("%.2fs" % r["first"]) if r["first"] is not None else "none",
                 r["elapsed"], r["gapmax"], r["bytes"], r["text"], r["think"], r["stop"], r["term"]))
        if r["gapmax"] > GAPLIMIT:
            print("      STALL: %.1fs of silence ending at byte %d (limit %.0fs)"
                  % (r["gapmax"], r["gapat"], GAPLIMIT))
        if r["err"]:
            print("      err: %s" % r["err"])
        if v != "COMPLETE":
            print("      events: %s" % json.dumps(r["events"], sort_keys=True))
    res[name] = got

print("== VERDICT ==")
for name, got in res.items():
    print("   %-8s %s" % (name, " ".join(got)))
if GAPLIMIT < 5:
    print("   FORCED THRESHOLD (GAP_LIMIT=%gs): STALLED verdicts are CONSTRUCTED" % GAPLIMIT)
    print("   by the artificial limit. No product finding is claimed.")
elif "backend" in res and "edge" in res:
    # Locate NGINX by TRANSPORT only. BUDGET_CUT and STARVED are content verdicts
    # and must not be read as nginx truncating the stream.
    TOK = ("COMPLETE", "BUDGET_CUT", "STARVED")
    bok = all(v in TOK for v in res["backend"])
    eok = all(v in TOK for v in res["edge"])
    if bok and not eok:
        print("   TRANSPORT: backend clean, edge failed -> NGINX implicated.")
    elif not bok and not eok:
        print("   TRANSPORT: BOTH failed -> upstream/LiteLLM/guard. nginx exonerated.")
    elif not bok and eok:
        print("   ODD: backend fails, edge clean -> re-run; possible intermittency.")
    else:
        print("   TRANSPORT: CLEAN at both layers -- no truncation, no stall.")
        if bad:
            print("   CONTENT: %d trial(s) cut by the TOKEN BUDGET (see BUDGET_CUT)." % bad)
        else:
            print("   NOT REPRODUCED at this size. Raise --max-tokens or --trials.")
if any(v == "STARVED" for g in res.values() for v in g):
    print("   STARVED present: message_stop ARRIVED but answer text is 0 --")
    print("   reasoning consumed the budget. Protocol-complete: a DIFFERENT class.")
if any(v == "BUDGET_CUT" for g in res.values() for v in g):
    print("   BUDGET_CUT present: message_stop ARRIVED but stop_reason=max_tokens.")
    print("   The answer was cut by the TOKEN BUDGET, not by the transport.")
    print("   This run asked max_tokens=%d." % maxtok)
    print("   Scenes declare reasoning_budget=8192; this client asked %d." % maxtok)
    print("   Assertion 9 tests the DEPLOYMENT budget, not the request.")
# Only emit the causal line when the stall is genuine (GAPLIMIT > 0, not
# a forced test with GAPLIMIT=0) and gapmax actually exceeded it.
if GAPLIMIT > 0 and any(v == "STALLED" for g in res.values() for v in g):
    print("   STALLED present: this is the mechanism behind the owner's error")
    print("   'The response stopped arriving' -- a silence, not a truncation.")
print("STREAM_PROBE=%s" % ("PASS" if bad == 0 else "FAIL"))
sys.exit(0 if bad == 0 else 1)
SP_PY
