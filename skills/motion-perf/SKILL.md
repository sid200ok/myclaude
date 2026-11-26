---
name: motion-perf
description: "Keep animation on the compositor and out of layout: animate only transform and opacity, never width/height/top/left, avoid layout thrashing in scroll and resize handlers, and measure before claiming 60fps. Use when animation stutters, janks, drops frames, or when reviewing animation code for performance."
argument-hint: "<path to animated component or stylesheet>"
version: 1.0.0
---

# Motion Performance

An animation is cheap when the compositor can run it without the main thread.
It is expensive when every frame forces layout.

## The two properties that are free

`transform` and `opacity`. They are handled by the compositor: no layout, no
paint. Everything else costs at least a paint, and these cost a **layout**:

`width` `height` `top` `left` `right` `bottom` `margin` `padding`
`font-size` `line-height` `border-width` `flex-basis`

Animating any of those on a live list re-lays-out the document per frame.

| Instead of | Use |
|---|---|
| `left` / `top` | `transform: translate()` |
| `width` / `height` | `transform: scale()` |
| `margin` / `padding` | `transform: translate()` on a wrapper |
| showing / hiding | `opacity` + `visibility`, not `display` mid-transition |

## Layout thrashing

Reading a layout property (`offsetHeight`, `getBoundingClientRect`,
`scrollTop`, `computedStyle`) **after** writing a style forces a synchronous
reflow. In a loop this is O(n) reflows per frame.

**Rule: read everything, then write everything.** Never interleave.

```js
// WRONG - forces a reflow per element
items.forEach(el => { el.style.height = el.offsetHeight + 10 + 'px'; });

// RIGHT - one read pass, one write pass
const heights = items.map(el => el.offsetHeight);
items.forEach((el, i) => { el.style.height = heights[i] + 10 + 'px'; });
```

## Scroll and resize

- Handlers must be passive where they do not call `preventDefault`:
  `{ passive: true }`.
- Do the work in `requestAnimationFrame`, coalesced — never directly in the
  event handler.
- Prefer `IntersectionObserver` over scroll-position arithmetic.

## `will-change` is not free

It promotes a layer and costs memory. Apply it **just before** the animation
and remove it after. A permanent `will-change` on many elements is a leak.

## Measure, do not assert

"60fps" is a claim that needs a trace. Record a performance profile with the
animation running and report: frame time distribution, whether any frame
exceeded 16.7 ms, and whether Layout or Paint appears in the flame chart.

**If you cannot run the page, say which findings are static-only.** Reading
code proves a property is layout-triggering; it does not prove the animation
janks on the user's device.

## Output

Per finding: file:line, the property or pattern, why it costs layout or paint,
and the compositor-only replacement. Separate measured from static-only.
