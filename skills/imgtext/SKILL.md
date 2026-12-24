---
name: imgtext
description: "Read text out of an image (OCR) or render text into a PNG, entirely locally with no network. Use when a vision model is unavailable, returns a content-safety 503, or refuses an image; when you must verify what an image actually contains rather than trust a description; when you need a deterministic text-to-image fixture with an unguessable value; or when an image must be produced or read on a machine with no provider access. Reads glyphs, not scenes: it does not describe photographs, charts or layout."
argument-hint: "<read PATH | render TEXT | selftest>"
version: 1.0.0
---

# Local image ↔ text

The provider's vision path is **measurably down**: both NVIDIA vision models
return the same `content safety screening is temporarily unavailable` 503
direct from the provider, bypassing this proxy. A fallback that calls the same
provider is not a fallback. This one is **local**.

`rapidocr` bundles its three ONNX models inside the wheel, so reading an image
needs **no network at run time**. Rendering uses Pillow and a system TTF.

## Commands

Run from the repo root. Every command prints **one JSON object** on stdout;
library chatter goes to stderr.

```bash
bash utils/imgtext.sh read PATH            # image -> text (OCR)
bash utils/imgtext.sh render "TEXT"        # text  -> PNG (writes ./imgtext-render.png)
printf 'line one\nline two\n' | bash utils/imgtext.sh render --out /tmp/m.png
bash utils/imgtext.sh selftest             # render a fresh number, require an exact read
```

`render` options: `--out PATH --size N --width N --margin N --bg NAME --fg NAME`.

## When to reach for this

- A vision call failed with 503 / content-safety, and the task is **what does the
  image say** — a screenshot, a scanned page, a terminal capture, a rendered fixture.
- You need to **prove** an image contains a value, not assert it. `selftest`
  renders a fresh six-digit number and requires OCR to read it back exactly.
- You must produce an image on a box with no provider access.

## When NOT to use it

- **Scene understanding.** "What is in this photo", charts, diagrams, UI layout,
  handwriting, colour judgement — OCR reads glyphs and will return nothing or
  nonsense. Say so instead of guessing.
- Anything where a wrong read is worse than no read. OCR confidence is not
  returned by this wrapper; treat a partial read as a partial read.

## Failure modes, stated

- `REFUSE OCR venv absent` → the engine is not materialised. Remedy:
  `bash utils/fetch_ocr.sh` (lock-first, digest-verified, own 3.13 venv).
- `no TTF font found` → rendering needs a system font; none was discovered.
- `lines: []` on a non-blank image → the content is not text. That is a correct
  answer, not a bug. A blank image also returns `[]` (asserted as a control).

## Limits of the guarantee

- The **top-level wheel digest** is compared to `ocr.lock.json`. Transitives are
  version-constrained by the recorded freeze; they are **not** hash-verified.
- `READY` is earned by a **round trip**, not by an import. An installed tree that
  cannot read is not ready.
- The proxy venv (3.14, pinned `litellm`) is never touched; OCR lives in
  `vendor/ocr/.venv` (3.13), gitignored.
