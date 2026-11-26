---
name: motion-a11y
description: "Make animation and transition code accessible and safe: honour prefers-reduced-motion, avoid vestibular triggers, keep focus and scroll stable, and bound duration and looping. Use when adding or reviewing CSS transitions, keyframes, scroll effects, parallax, autoplaying media, or any animation library usage."
argument-hint: "<path to animated component or stylesheet>"
version: 1.0.0
---

# Motion Accessibility

Motion is an enhancement. It must be removable without removing information.

## Non-negotiable

1. **`prefers-reduced-motion` is honoured, not merely present.** A media query
   that only shortens durations still moves things. Reduce means: remove
   translation, rotation, scale and parallax; keep opacity and colour if they
   carry no spatial meaning.

   ```css
   @media (prefers-reduced-motion: reduce) {
     *, *::before, *::after {
       animation-duration: .01ms !important;
       animation-iteration-count: 1 !important;
       transition-duration: .01ms !important;
       scroll-behavior: auto !important;
     }
   }
   ```
   Then verify the JS path too: `matchMedia('(prefers-reduced-motion: reduce)')`
   for any animation driven by script or a library, which the CSS above cannot reach.

2. **No vestibular triggers.** Reject large-area parallax, full-page zoom,
   spinning or oscillating motion, and anything that moves the background
   relative to the foreground.

3. **Nothing flashes more than 3 times per second.** This is a seizure risk,
   not a preference.

4. **Motion never moves focus or scroll.** An animation must not shift the
   focused element out from under the user, nor scroll the page unexpectedly.

## Bounds

| Property | Limit |
|---|---|
| UI transition | 150-300 ms |
| Entrance / exit | <= 400 ms |
| Looping decoration | must be pausable, and stopped under reduced motion |
| Autoplaying media | muted, pausable, and off under reduced motion |
| Easing | ease-out for entrances, ease-in for exits; no bounce on UI chrome |

## Method

Enumerate every `transition`, `@keyframes`, `animation`, `scroll-behavior`,
`requestAnimationFrame` and library call in the target. For each, state:
does it move space, is it bounded, is it reduced-motion aware, is it pausable.
Report the ones that fail, with file:line and the specific property.

## Rules

- Prefer `transform` and `opacity`; they do not trigger layout.
- Never animate `width`, `height`, `top`, `left` on a live list.
- If you cannot run the page, say which checks are static-only and which need
  a browser. Do not report a runtime check as passed from reading code.
