---
name: ui-direction
description: "Choose an explicit typographic and aesthetic direction BEFORE writing UI code: type pairing, scale, palette, density, motion character, and one reference mood. Use when starting a new page, app, component library or redesign and no design direction has been agreed yet. Not for auditing an existing UI."
argument-hint: "<what is being built, and for whom>"
version: 1.0.0
---

# UI Direction

Decide the direction **before** the first line of markup. A page written
without one defaults to generic: system font, even greys, uniform spacing,
nothing memorable. That default is a decision made by omission.

## Produce these six decisions, in writing, first

| Decision | Must be concrete |
|---|---|
| Type pairing | named display face + named text face, or one family with two weights |
| Type scale | the ratio (1.2 / 1.25 / 1.333) and the base size in px |
| Palette | one accent, one neutral ramp with 5 stops, semantic red/amber/green |
| Density | compact / comfortable / spacious, expressed as a base spacing unit |
| Motion character | none / subtle / expressive, with a duration band in ms |
| Mood | ONE sentence naming the feel, and ONE thing this UI must not look like |

Write them as a short block the user can approve or reject. Do not bury them
in code comments.

## Rules

- **One accent.** Two competing accents is the most common cause of a page
  that looks unresolved.
- **Contrast is a constraint, not a preference.** Body text >= 4.5:1 against
  its background; large text >= 3:1. Choose the palette to satisfy this, do
  not patch it afterwards.
- **Name the anti-reference.** "Not a dashboard clone", "not a marketing
  template" is more useful than three adjectives.
- If the project already has tokens, the direction is expressed **in those
  tokens**. Do not invent a parallel system.
- If the user has a brand, the brand wins. Ask for it before choosing.

## Then, and only then

Hand the approved direction to implementation. Every later choice — spacing,
radius, shadow, easing — should be traceable to one of the six decisions. If
a choice cannot be traced, the direction was incomplete.

## Output

The six decisions, the anti-reference, and any open question that would change
them. Nothing else. Do not write code in this step.
