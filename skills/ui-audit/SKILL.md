---
name: ui-audit
description: "Audit an existing web UI for visual and interaction defects: hierarchy, spacing rhythm, contrast, type scale, state coverage, focus visibility, and responsive breakage. Use when the user asks to review, critique, polish or QA a page or component that already exists. Not for creating a new design from scratch."
argument-hint: "<path to component, page or URL>"
version: 1.0.0
---

# UI Audit

Review an existing interface and report **specific, located, fixable** defects.
An audit that says "improve the spacing" has not audited anything.

## Method

1. **Read the actual source.** Open the component, its styles, and its tokens.
   Do not audit from a screenshot alone when the code is available.
2. **Enumerate states before judging.** Every interactive element has default,
   hover, focus-visible, active, disabled, loading, empty and error. List which
   exist. A missing state is a defect, not a style opinion.
3. **Measure, do not estimate.** Contrast is a ratio, not "looks low". Spacing is
   a value, not "feels tight". Quote the number and the file:line.

## Checks, in order

| Area | Reject when |
|---|---|
| Hierarchy | two elements compete for primary attention in one viewport |
| Spacing | values off the project's scale, or inconsistent between siblings |
| Type | more than 3 sizes in one view; body below 16px; line-height < 1.4 on prose |
| Contrast | body text below 4.5:1, large text below 3:1, UI borders below 3:1 |
| Focus | `outline: none` without a replacement `:focus-visible` style |
| Targets | interactive target smaller than 44x44 CSS px |
| States | hover exists but focus does not; loading has no skeleton or spinner |
| Overflow | fixed widths, unbreakable strings, or horizontal scroll at 320px |
| Motion | see the `motion-a11y` skill; do not duplicate its checks here |

## Output format

For each finding: **file:line** - **what is wrong** - **the measured value** -
**the concrete fix**. Order by user impact, not by file order.

End with two lists: what you verified, and what you could not verify without
running the app. Never present an unrun check as passed.

## Rules

- Do not rewrite the design. Report defects against the design's own intent.
- If a token system exists, cite the token, not a raw value.
- If you cannot measure something, say NOT OBSERVED and name what would measure it.
