#!/usr/bin/env python3
# =============================================================================
# utils/nvidia_video.py -- Cosmos3-Nano video client AND entitlement probe.
# Stdlib only. Reads the key from .env. Never prints it, never puts it in argv.
#
# WHY THIS FILE EXISTS, AND WHAT IT CANNOT DO
#   The owner asked for video generation. MEASURED FROM UPSTREAM, not guessed:
#   the documented bearer-key route
#       POST https://ai.api.nvidia.com/v1/cosmos/nvidia/cosmos3-nano
#   returns plain-text "404 page not found" for many developer accounts whose
#   keys work fine on Nemotron and on NVCF discovery. One reporter got a
#   STRUCTURED 404 from the function dispatcher -- "Function 'd09cd49d-...':
#   Not found for account" -- and the function was absent from 234 authorised
#   functions. The working playground uses a DIFFERENT browser gateway
#   (/v2/predict/models/qc69jvmznzxy/cosmos3-nano, credentials:'include',
#   nv-captcha-token), which is not a bearer-key API.
#   => This is an ACCOUNT ENTITLEMENT / ROUTING gap on NVIDIA's side. No code
#      change here makes it work. This tool's job is to say WHICH state we are
#      in, precisely, and to become useful the moment access is granted.
#
# THE PAYLOAD SHAPE IS DERIVED FROM REPORTS, NOT FROM THE CHAT API
#   The pasted example {"messages":[{"role":"user","content":""}]} is the CHAT
#   shape and is wrong for Cosmos. Documented fields: model_mode, prompt,
#   resolution (e.g. 480_9_16 / 720_9_16), num_frames, fps, num_inference_steps,
#   guidance_scale. Defaults below use a tier reporters actually used.
#
# FIVE OUTCOMES, NEVER CONFLATED
#   OK        200 + b64_video  -> MP4 written OUTSIDE the repo        exit 0
#   GATED     404 text/plain   -> entitlement/routing, NOT our bug    exit 4
#   SCHEMA    400/422          -> our payload is wrong; body printed  exit 5
#   AUTH      401/403          -> key rejected                        exit 6
#   UNKNOWN   transport failed -> no verdict at all                   exit 3
#   A missing response body is UNKNOWN, never a finding. The previous probe
#   opened the output file before checking curl's exit code and died with
#   FileNotFoundError, which taught us nothing.
#
# USAGE
#   python3 utils/nvidia_video.py --probe            # classify, no video write
#   python3 utils/nvidia_video.py --dry-run          # print payload, no key, no call
#   python3 utils/nvidia_video.py --prompt "..." [--out FILE]
#   --key-slot N   choose NVIDIA_API_KEY_N (default 1)
# =============================================================================
import argparse
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request

URL = "https://ai.api.nvidia.com/v1/cosmos/nvidia/cosmos3-nano"
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATE = os.path.expanduser("~/.local/state/myclaude")


def read_key(slot):
    """Read NVIDIA_API_KEY_<slot> from .env. Never printed, never in argv."""
    path = os.path.join(REPO, ".env")
    want = "NVIDIA_API_KEY_%d" % slot
    try:
        raw = open(path, "rb").read().decode("utf-8-sig", "replace")
    except OSError:
        return ""
    for line in raw.replace("\r\n", "\n").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.strip() == want:
            return v.strip().strip('"').strip("'")
    return ""


def payload(a):
    return {
        "model_mode": a.mode,
        "prompt": a.prompt,
        "resolution": a.resolution,
        "num_frames": a.frames,
        "fps": a.fps,
        "num_inference_steps": a.steps,
        "guidance_scale": a.guidance,
    }


def redact(text, key):
    if key:
        text = text.replace(key, "[REDACTED]")
    return re.sub(r"(nvapi-[A-Za-z0-9_-]{6,}|sk-[A-Za-z0-9_-]{6,})", "[REDACTED]", text)


def main():
    p = argparse.ArgumentParser(add_help=True)
    p.add_argument("--prompt", default="A red cube on a wooden table, slow camera push-in.")
    p.add_argument("--mode", default="text2video")
    p.add_argument("--resolution", default="480_9_16")
    p.add_argument("--frames", type=int, default=49)
    p.add_argument("--fps", type=int, default=24)
    p.add_argument("--steps", type=int, default=35)
    p.add_argument("--guidance", type=float, default=6.0)
    p.add_argument("--key-slot", type=int, default=1)
    p.add_argument("--timeout", type=int, default=180)
    p.add_argument("--out", default="")
    p.add_argument("--probe", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    a = p.parse_args()

    body = payload(a)
    if a.dry_run:
        print("== payload (no key, no request) ==")
        print(json.dumps(body, indent=2, sort_keys=True))
        print("NVIDIA_VIDEO=DRY-RUN")
        return 0

    key = read_key(a.key_slot)
    if not key:
        print("   UNKNOWN: NVIDIA_API_KEY_%d not readable from .env" % a.key_slot)
        print("NVIDIA_VIDEO=UNKNOWN")
        return 3
    print("   key slot %d: configured (value never shown)" % a.key_slot)

    req = urllib.request.Request(
        URL, data=json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + key,
                 "Content-Type": "application/json",
                 "Accept": "application/json"},
        method="POST")

    code, ctype, raw, err = None, "", b"", ""
    try:
        with urllib.request.urlopen(req, timeout=a.timeout) as r:
            code, ctype = r.status, (r.headers.get("content-type") or "")
            raw = r.read()
    except urllib.error.HTTPError as e:
        code, ctype = e.code, (e.headers.get("content-type") or "")
        try:
            raw = e.read()
        except Exception:
            raw = b""
    except Exception as e:
        # TRANSPORT FAILURE. No body exists. This is UNKNOWN, not a finding.
        err = "%s: %s" % (type(e).__name__, str(e)[:160])

    if code is None:
        print("   UNKNOWN: transport failed -- %s" % redact(err, key))
        print("   No HTTP status was received; entitlement is NOT determined.")
        print("NVIDIA_VIDEO=UNKNOWN")
        return 3

    text = raw.decode("utf-8", "replace")
    print("   HTTP=%s content-type=%s bytes=%d" % (code, ctype or "(none)", len(raw)))

    if code == 200:
        try:
            d = json.loads(text)
        except Exception:
            print("   UNKNOWN: 200 but body is not JSON")
            print("NVIDIA_VIDEO=UNKNOWN")
            return 3
        print("   response keys: %s" % sorted(d.keys()))
        b64 = d.get("b64_video") or d.get("video") or ""
        if not b64:
            print("   OK status but NO video field -- read the keys above.")
            print("NVIDIA_VIDEO=UNKNOWN")
            return 3
        if a.probe:
            print("   entitlement CONFIRMED (probe: video not written)")
            print("NVIDIA_VIDEO=OK")
            return 0
        os.makedirs(STATE, exist_ok=True)
        out = a.out or os.path.join(STATE, "cosmos.mp4")
        if os.path.abspath(out).startswith(os.path.abspath(REPO) + os.sep):
            print("   REFUSE: --out must be OUTSIDE the repo")
            print("NVIDIA_VIDEO=REFUSED")
            return 2
        data = base64.b64decode(b64)
        with open(out, "wb") as fh:
            fh.write(data)
        print("   video written: %d bytes -> %s" % (len(data), out))
        print("NVIDIA_VIDEO=OK")
        return 0

    if code == 404 and "text/plain" in ctype:
        print("   GATED: plain-text 404 from the router, BEFORE model routing.")
        print("   Upstream reports the same for valid keys while the playground")
        print("   works; the NVCF function is absent from authorised lists.")
        print("   This is an ACCOUNT ENTITLEMENT gap, not a payload defect.")
        print("   Remedy: request Public API Endpoints activation for cosmos3-nano")
        print("           on the NVIDIA Developer forums. No code change helps.")
        print("   body: %s" % redact(text[:120], key))
        print("NVIDIA_VIDEO=GATED")
        return 4

    if code in (400, 422):
        print("   SCHEMA: the endpoint EXISTS and rejected our payload.")
        print("   body: %s" % redact(text[:400], key))
        print("NVIDIA_VIDEO=SCHEMA")
        return 5

    if code in (401, 403):
        print("   AUTH: key rejected. body: %s" % redact(text[:200], key))
        print("NVIDIA_VIDEO=AUTH")
        return 6

    print("   UNCLASSIFIED %s: %s" % (code, redact(text[:300], key)))
    print("NVIDIA_VIDEO=UNKNOWN")
    return 3


if __name__ == "__main__":
    sys.exit(main())
