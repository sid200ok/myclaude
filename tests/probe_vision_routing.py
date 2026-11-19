#!/usr/bin/env python3
"""
tests/probe_vision_routing.py -- deterministic vision-routing gate for MyClaude.

WHY THIS FILE EXISTS
    A vision probe that asks "what colour is this red square?" can pass without
    the image ever reaching the model: the colour is guessable and any non-empty
    reply looks like success. This probe renders a FRESH RANDOM 6-DIGIT NUMBER
    into a PNG on every single call. Guess odds are 1 in 900000, so a correct
    answer is proof that the image bytes traversed
        client -> nginx -> litellm -> NVIDIA NIM -> back
    and were actually interpreted by a vision-capable deployment.

WHAT IT DETECTS
    * Mixed-pool routing defects: claude-sonnet-5 / -1m / opus-5 / -1m span
      text-only (ultra) and vision (super-vl) deployments. An image landing on a
      text-only deployment yields a NON-RETRYABLE HTTP 400.
    * Heterogeneous upstream endpoints: two deployments of the same model id on
      different API keys can differ in multimodal support.
    * Silent image stripping (e.g. a mis-set drop_params): would show as HTTP 200
      with a wrong/empty answer rather than a 400.

EXIT CODES
    0 = every probed alias met its required pass rate
    1 = at least one alias regressed  (use this as a CI / pre-launch gate)
    2 = configuration error (missing port file, missing master key, bad args)

USAGE
    ./venv/bin/python tests/probe_vision_routing.py
    ./venv/bin/python tests/probe_vision_routing.py --trials 8 --verbose
    ./venv/bin/python tests/probe_vision_routing.py --aliases claude-sonnet-5 claude-haiku-5

NO SECRET IS EVER PRINTED. The master key is read from .env in-process and used
only as an outbound header.
"""

import argparse
import base64
import io
import json
import os
import random
import re
import sys
import urllib.error
import urllib.request

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    sys.stderr.write("FATAL: Pillow is required. Run with ./venv/bin/python\n")
    raise SystemExit(2)

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# alias -> minimum fraction of trials that must read the number correctly.
# Vision-only pools are held to 100%; mixed pools are held to 100% as well
# because the vision-first fallback chain is supposed to make them deterministic.
DEFAULT_ALIASES = {
    "myclaude-worker-vision-supervl": 1.0,
    "myclaude-worker-vision-nano-omni": 1.0,
    "claude-3-5-sonnet-20241022-vision": 1.0,
    "claude-sonnet-5": 1.0,
    "claude-haiku-5": 1.0,
}


def read_master_key() -> str:
    """Read LITELLM_MASTER_KEY from .env without echoing it. Anchored match so a
    commented or documentation line can never be mistaken for the real key."""
    path = os.path.join(REPO, ".env")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            for line in handle:
                m = re.match(r'^\s*LITELLM_MASTER_KEY\s*=\s*(.+?)\s*$', line)
                if m:
                    return m.group(1).strip().strip('"').strip("'")
    except OSError as exc:
        sys.stderr.write("FATAL: cannot read %s: %s\n" % (path, exc))
        raise SystemExit(2)
    sys.stderr.write("FATAL: LITELLM_MASTER_KEY not found in .env\n")
    raise SystemExit(2)


def read_port(filename: str) -> str:
    """Port state files are written by myclaude.sh; nginx is the client edge."""
    path = os.path.join(REPO, filename)
    try:
        with open(path, "r", encoding="utf-8") as handle:
            value = handle.read().strip()
    except OSError as exc:
        sys.stderr.write("FATAL: cannot read %s: %s\n" % (path, exc))
        raise SystemExit(2)
    if not value.isdigit():
        sys.stderr.write("FATAL: %s does not contain a port: %r\n" % (path, value))
        raise SystemExit(2)
    return value


def render_number_png(digits: str) -> str:
    """Render `digits` large and black on white, return base64 PNG.
    A fresh image per call means no caching layer can fake a pass."""
    image = Image.new("RGB", (460, 150), (255, 255, 255))
    draw = ImageDraw.Draw(image)
    try:
        font = ImageFont.load_default(size=80)   # Pillow >= 10.1
    except TypeError:
        font = ImageFont.load_default()          # older Pillow fallback
    draw.text((25, 35), digits, fill=(0, 0, 0), font=font)
    buffer = io.BytesIO()
    image.save(buffer, format="PNG")
    return base64.b64encode(buffer.getvalue()).decode("ascii")


def post_messages(port: str, master: str, alias: str, content, timeout: int):
    """POST the exact Anthropic wire shape Claude Code uses on Ctrl+V."""
    body = {"model": alias, "max_tokens": 1500,
            "messages": [{"role": "user", "content": content}]}
    request = urllib.request.Request(
        "http://127.0.0.1:%s/v1/messages" % port,
        data=json.dumps(body).encode("utf-8"),
        headers={"content-type": "application/json",
                 "x-api-key": master,
                 "anthropic-version": "2023-06-01"},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            payload = json.load(response)
        text = " ".join(b.get("text", "") for b in payload.get("content", [])
                        if b.get("type") == "text")
        return response.status, text, payload.get("stop_reason")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", "replace")[:200], None
    except Exception as exc:                      # noqa: BLE001 - report, never crash
        return 0, "%s: %s" % (type(exc).__name__, exc), None


def digits_only(text: str) -> str:
    return re.sub(r"\D", "", text)


def main() -> int:
    parser = argparse.ArgumentParser(description="Unguessable-number vision routing gate")
    parser.add_argument("--trials", type=int, default=4,
                        help="calls per alias (default 4; use 8 for a launch gate)")
    parser.add_argument("--timeout", type=int, default=120, help="per-call timeout seconds")
    parser.add_argument("--aliases", nargs="*", default=None,
                        help="override the alias list (thresholds become 1.0)")
    parser.add_argument("--verbose", action="store_true", help="print every call")
    args = parser.parse_args()
    if args.trials < 1:
        sys.stderr.write("FATAL: --trials must be >= 1\n")
        return 2

    targets = ({a: 1.0 for a in args.aliases} if args.aliases else dict(DEFAULT_ALIASES))
    port = read_port(".nginx_port")
    master = read_master_key()
    question = "What number is printed in this image? Reply with only the digits."

    print("vision routing gate -> nginx 127.0.0.1:%s | %d trial(s)/alias" % (port, args.trials))
    failures = []
    for alias, required in targets.items():
        passed = 0
        for _ in range(args.trials):
            number = str(random.randint(100000, 999999))
            content = [
                {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                             "data": render_number_png(number)}},
                {"type": "text", "text": question},
            ]
            status, text, stop = post_messages(port, master, alias, content, args.timeout)
            hit = (status == 200 and number in digits_only(text))
            passed += int(hit)
            if args.verbose or not hit:
                print("  %-38s sent=%s HTTP=%s stop=%s got=%r %s"
                      % (alias, number, status, stop, text.strip()[:60],
                         "READ" if hit else "MISS"))
        rate = passed / args.trials
        ok = rate >= required
        print("  %-38s %d/%d (%.0f%%) required %.0f%%  %s"
              % (alias, passed, args.trials, rate * 100, required * 100,
                 "PASS" if ok else "FAIL"))
        if not ok:
            failures.append(alias)

    # Text control: proves the model can echo digits at all, so a MISS above
    # cannot be blamed on formatting or instruction-following.
    control = str(random.randint(100000, 999999))
    status, text, _ = post_messages(port, master, "claude-haiku-5",
                                    "Reply with only these digits: %s" % control,
                                    args.timeout)
    print("  text control (haiku) HTTP=%s %s" % (status, "PASS" if control in text else "FAIL"))

    if failures:
        print("GATE: FAIL -> %s" % ", ".join(failures))
        return 1
    print("GATE: PASS -> vision routing is deterministic on every probed alias")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
