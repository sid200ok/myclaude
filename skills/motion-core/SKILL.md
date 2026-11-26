---
name: motion-core
description: "Design tactile, physical motion for UI: pick spring vs curve, set duration and easing from the interaction's meaning, choreograph enter/exit, and review timing that feels wrong. Use when adding or refining animation, transitions, micro-interactions, or when motion feels floaty, sluggish or mechanical. Not for accessibility rules or performance profiling."
argument-hint: "<component or interaction to animate>"
version: 1.0.0
---

# Motion Core

Motion communicates cause. Every animation should answer: *what moved, why, and
where did it come from?* If it answers none of those, remove it.

## Pick the model from the interaction

| Interaction | Model | Why |
|---|---|---|
| User-driven, interruptible (drag, sheet, toggle) | **spring** | velocity carries through; can be interrupted mid-flight |
| System-driven, fixed (toast, modal, page) | **curve** | deterministic start and end, predictable choreography |
| Following the pointer | **no animation** | any lag reads as latency |

A curve on an interruptible gesture snaps when reversed. A spring on a fixed
entrance overshoots unpredictably. Match the model to who controls it.

## Timing bands

| Element | Duration |
|---|---|
| Instant feedback (press, hover, focus) | 100-150 ms |
| Small state change (toggle, checkbox) | 150-250 ms |
| Enter / exit of a panel or menu | 200-350 ms |
| Large surface (modal, sheet, page) | 300-450 ms |

Above ~500 ms the interface feels slow regardless of how good the curve is.

## Easing carries meaning

- **ease-out** for entrances — fast start, gentle arrival. The thing arrives.
- **ease-in** for exits — gentle start, fast departure. The thing leaves.
- **ease-in-out** for movement between two on-screen positions.
- **linear** only for continuous loops (spinners) and progress.
- **Never bounce on UI chrome.** Overshoot belongs on playful, user-initiated
  objects, not on a dialog the user must read.

## Choreography

- Exit is faster than enter, typically ~70% of the enter duration.
- Stagger siblings by 20-40 ms; more than 6 items should not stagger at all.
- Animate from where the thing came from: a menu grows from its trigger, a
  detail view expands from its thumbnail. Origin is information.

## Review method

For each animation in the target, state: trigger, model, duration, easing,
origin, and what it tells the user. Flag any that cannot answer the last one.

## Rules

- Prefer one well-tuned motion over three decorative ones.
- If reduced-motion is requested, this skill defers to `motion-a11y`.
- If a frame budget is in question, defer to `motion-perf`.
- Report static findings as static. "Feels sluggish" needs a duration, not an
  adjective.
