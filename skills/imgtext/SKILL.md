---
name: imgtext
description: "Read an image with the provider's vision model and fall back to LOCAL OCR when it is unavailable, or render text into a PNG, entirely locally with no network. Use when a vision model returns a content-safety 503 or refuses an image; when you must verify what an image actually contains rather than trust a description; when you need a deterministic text-to-image fixture with an unguessable value; or when an image must be produced or read on a machine with no provider access. The local path reads glyphs, not scenes: it does not describe photographs, charts or layout."
argument-hint: "<read PATH | status | selftest | render TEXT>"
version: 1.1.0
---

# Image ↔ text, with a local fallback

The provider's vision path is **measurably down**. On 2026-12-31 13:04 a fresh
six-digit number was rendered locally and sent **as an image** through the edge:

```
provider_vision = DOWN   http = 503
"content safety screening is temporarily unavailable"
```

`config_base.yaml`'s fallback chain for the vision alias is
`vision-supervl → vision-nano-omni` — **both NVIDIA**. A fallback that calls the
same provider is not a fallback. The local engine is.

Two layers, one engine:

| Layer | File | What it does |
|---|---|---|
| Decision | `utils/vision_fallback.py` | tries the provider, falls back to local OCR, stamps provenance |
| Engine | `utils/imgtext.sh` → `utils/imgtext.py` | local render + OCR (`rapidocr`, ONNX bundled in the wheel) |

The decision layer **calls** the engine. It does not reimplement OCR.

## Commands

Run from the repo root. Every command prints **one JSON object** on stdout;
library chatter goes to stderr.

```bash
# Decision layer — use this for "what does this image say?"
venv/bin/python utils/vision_fallback.py read PATH             # auto: provider, then local OCR
venv/bin/python utils/vision_fallback.py read PATH --mode local     # force OCR, no network
venv/bin/python utils/vision_fallback.py read PATH --mode provider  # never fall back
venv/bin/python utils/vision_fallback.py status                # fresh provider-vision probe
venv/bin/python utils/vision_fallback.py selftest --offline    # local round trip only

# Engine — low level, unchanged
bash utils/imgtext.sh read PATH            # image -> text (OCR)
bash utils/imgtext.sh render "TEXT"        # text  -> PNG (writes ./imgtext-render.png)
printf 'line one\nline two\n' | bash utils/imgtext.sh render --out /tmp/m.png
bash utils/imgtext.sh selftest             # render a fresh number, require an exact read
```

`render` options: `--out PATH --size N --width N --margin N --bg NAME --fg NAME`.

## Reading the result — provenance is not optional

- `source: "provider"`, `capability: "model-vision"` — a vision model answered.
- `source: "local-ocr"`, `capability: "ocr-text-only"` — **text extraction only**,
  and `note_degraded` says so. Never present this as scene understanding.
- `verified: false` on every `read`. We cannot prove the provider actually saw an
  arbitrary image. Only `status`/`selftest` know ground truth, because they
  render a fresh unguessable number and require an exact read **plus a no-image
  control**: if the digits appear without the image, the run is `INVALID`.

## When to reach for this

- A vision call failed with 503 / content-safety, and the task is **what does the
  image say** — a screenshot, a scanned page, a terminal capture, a document.
- You need to **prove** an image contains a value, not assert it.
- You must produce or read an image on a box with no provider access.

## When NOT to use it

- **Scene understanding.** "What is in this photo", charts, diagrams, UI layout,
  handwriting, colour judgement — OCR reads glyphs and will return nothing or
  nonsense. Say so instead of guessing.
- Anything where a wrong read is worse than no read. OCR confidence is not
  returned by this wrapper; treat a partial read as a partial read.

## Deeper diagnosis (do not duplicate it)

`utils/probe_image_input.sh` asks a different question: do the **aliases Claude
Code actually sends** deliver the image, across trials, with its own no-image
control? Use it for routing questions:

```bash
bash utils/probe_image_input.sh --trials 3 --max-tokens 8192
```

## Failure modes, stated

- `imgtext wrapper absent` → the engine is not materialised. Remedy:
  `bash utils/fetch_ocr.sh` (lock-first, digest-verified, own 3.13 venv).
- `no TTF font found` → rendering needs a system font; none was discovered.
- `unsupported image extension` → the provider path accepts png/jpg/jpeg/webp/gif.
  The local path reads any file the OCR engine can open.
- `image N bytes exceeds cap` → raise `MYCLAUDE_VISION_MAX_BYTES` deliberately.
- empty `text` on a non-blank image → the content is not text. That is a correct
  answer, not a bug.

## Limits of the guarantee

- The **top-level wheel digest** is compared to `ocr.lock.json`. Transitives are
  version-constrained by the recorded freeze; they are **not** hash-verified.
- `READY` is earned by a **round trip**, not by an import.
- Provider health is cached for `MYCLAUDE_VISION_HEALTH_TTL` (default 60s), so a
  burst of reads costs one probe (two calls: image + control). After the provider
  recovers, up to 60s of reads may still use OCR.
- The proxy venv (3.14, pinned `litellm`) is never touched; OCR lives in
  `vendor/ocr/.venv` (3.13), gitignored.
