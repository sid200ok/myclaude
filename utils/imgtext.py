#!/usr/bin/env python3
"""imgtext -- LOCAL image<->text. No network at run time.

WHY: the provider's vision path returns content-safety 503 for every vision
model (measured). This is the fallback that does not depend on that provider.
rapidocr bundles its ONNX models inside the wheel, so `read` works offline.

Runs under vendor/ocr/.venv (3.13). Use utils/imgtext.sh, which resolves it.
STDOUT is ALWAYS one JSON object; library chatter is redirected to stderr.
"""
import argparse, contextlib, glob, json, os, random, sys

def _font(size):
    from PIL import ImageFont
    cands = ["/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
             "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"]
    cands += sorted(glob.glob("/usr/share/fonts/**/*Mono*.ttf", recursive=True))
    for p in cands:
        if os.path.isfile(p):
            return ImageFont.truetype(p, size), p
    raise SystemExit(json.dumps({"ok": False, "error": "no TTF font found"}))

def _wrap(text, width):
    out = []
    for para in text.split("\n"):
        if not para:
            out.append(""); continue
        line = ""
        for w in para.split(" "):
            if len(line) + len(w) + 1 > width and line:
                out.append(line); line = w
            else:
                line = (line + " " + w) if line else w
        out.append(line)
    return out

def cmd_render(a):
    from PIL import Image, ImageDraw
    text = a.text if a.text is not None else sys.stdin.read()
    text = text.rstrip("\n")
    if not text:
        print(json.dumps({"ok": False, "error": "empty text"})); return 1
    font, fp = _font(a.size)
    lines = _wrap(text, a.width)
    lh = int(a.size * 1.45)
    pad = a.margin
    w = max(320, int(a.size * 0.62 * a.width) + pad * 2)
    h = lh * len(lines) + pad * 2
    im = Image.new("RGB", (w, h), a.bg)
    d = ImageDraw.Draw(im)
    for i, ln in enumerate(lines):
        d.text((pad, pad + i * lh), ln, font=font, fill=a.fg)
    out = a.out or os.path.join(os.getcwd(), "imgtext-render.png")
    im.save(out)
    dark = sum(1 for v in im.convert("L").tobytes() if v < 128)
    print(json.dumps({"ok": True, "verb": "render", "path": out, "width": w,
                      "height": h, "lines": len(lines), "chars": len(text),
                      "dark_pixels": dark, "font": fp}))
    return 0

def _ocr(path):
    from rapidocr import RapidOCR
    with contextlib.redirect_stdout(sys.stderr):
        r = RapidOCR()(path)
    return list(getattr(r, "txts", None) or [])

def cmd_read(a):
    if not os.path.isfile(a.path):
        print(json.dumps({"ok": False, "error": "no such file: " + a.path})); return 1
    lines = _ocr(a.path)
    print(json.dumps({"ok": True, "verb": "read", "path": a.path,
                      "lines": lines, "text": "\n".join(lines)}))
    return 0

def cmd_selftest(a):
    """Falsifiable: render a FRESH unguessable number, require an exact read."""
    n = random.randint(100000, 999999)
    import tempfile
    d = tempfile.mkdtemp(dir="/tmp")
    rp = os.path.join(d, "p.png")
    ns = argparse.Namespace(text=str(n), size=64, width=12, margin=24,
                            bg="white", fg="black", out=rp)
    with contextlib.redirect_stdout(sys.stderr):
        cmd_render(ns)
    got = "".join(c for c in "".join(_ocr(rp)) if c.isdigit())
    ok = got == str(n)
    print(json.dumps({"ok": ok, "verb": "selftest", "wrote": n, "read": got,
                      "exact": ok, "image": rp}))
    return 0 if ok else 1

def main():
    ap = argparse.ArgumentParser(description="local image<->text, no network")
    sub = ap.add_subparsers(dest="verb", required=True)
    r = sub.add_parser("render", help="text -> PNG")
    r.add_argument("text", nargs="?", default=None)
    r.add_argument("--out"); r.add_argument("--size", type=int, default=32)
    r.add_argument("--width", type=int, default=64)
    r.add_argument("--margin", type=int, default=20)
    r.add_argument("--bg", default="white"); r.add_argument("--fg", default="black")
    r.set_defaults(fn=cmd_render)
    g = sub.add_parser("read", help="image -> text (OCR)")
    g.add_argument("path"); g.set_defaults(fn=cmd_read)
    s = sub.add_parser("selftest", help="render+read round trip")
    s.set_defaults(fn=cmd_selftest)
    a = ap.parse_args()
    return a.fn(a)

if __name__ == "__main__":
    sys.exit(main())
