# MyClaude Skills Catalog

Every capability below is required to live INSIDE this repository and to be
available in EVERY Claude Code session on this machine, with no manual install.

## The architecture that makes both true

    skills/<name>/SKILL.md      tracked source of truth, committed
    skills/<name>/*.md          reference files, read ON DEMAND
    utils/fetch_extras.sh       install_skills() copies source -> ~/.claude/skills/
    install.sh                  calls the installer, so a fresh clone gets them

Claude Code discovers skills in `~/.claude/skills/` (global) or
`<project>/.claude/skills/`. This repo's `.claude/` is gitignored, so the
tracked source lives at `skills/` and is INSTALLED to the global path. That is
the same pattern already proven by reverse_engineer and project_orchestrator.

## Why not load everything at once

Measured in this repo: the REA MCP catalog advertised 229 tools / 3,504,756
bytes / >=876,000 tokens -- about 88% of a 1M window before the system prompt.
It was removed deliberately. Thirteen design packs loaded simultaneously is the
same failure in a different costume, and the source recommendation itself warns
that conflicting style rules degrade output.

Rule, CORRECTED 2026-11-26: the earlier version of this file budgeted the SUM
OF SKILL.md FILE BYTES at 32 KiB. That measures the wrong quantity. Claude Code
skills use progressive disclosure -- the frontmatter name + description is the
discovery surface, and the body is read when the skill is invoked. Summing file
bytes therefore over-counts resident cost, and it scores a ZERO-BYTE (broken,
undiscoverable) SKILL.md as perfectly cheap, which is worse than no metric.

MEASURED 2026-11-27 across the 97 global SKILL.md files:
  sum of FILE bytes       134214   <- the wrong quantity
  sum of name+description   4684   <- the discovery surface, 14% of a 32 KiB budget
So the budget was NEVER breached on the quantity that matters, and no feature
freeze was ever justified.

verify_mode HAS NOW BEEN READ (2026-11-27, lines 305-350). At that point it did
NOT report either number, and its only skill test was [[ -f SKILL.md ]] -- which
passes a ZERO-BYTE file and never compares the installed copy to the tracked
source. Globally there are 27 zero-byte + 7 no-frontmatter + 17 no-SKILL.md = 51
broken entries; that verifier would have certified every one. Existence is not
conformance. It now parses frontmatter, compares bytes, and prints BOTH
quantities for the skills this repo ships (D-49).

The design rule does not depend on either number: keep SKILL.md small and put
everything large in a sibling reference file the agent reads on demand. That is
what reverse_engineer already does -- a small SKILL.md plus COMMANDS.md and
CAPABILITIES.md read only when needed.

A SKILL.md with no frontmatter, no name, or no description is BROKEN, not cheap.
MEASURED 2026-11-27: 114 skill directories, 97 with a SKILL.md, 17 without.
27 zero-byte + 7 no-frontmatter + 17 no-file = 51 UNDISCOVERABLE, every one
FOREIGN. myclaude INSTALLS 3: two TRACKED (project_orchestrator, reverse_engineer) plus
one VENDORED (hallmark, materialised from extras.lock.json). All three are
parsed and byte-compared by fetch_extras.sh --verify (D-49, D-50).
We report foreign breakage; we never edit or delete it.

SCOPE GAP, recorded so the next metric does not repeat it: globbing */SKILL.md
found 97 files, but ~/.claude/skills holds more directories than that. A
directory with NO SKILL.md is exactly as undiscoverable as a zero-byte one, and
the glob cannot see it. Count directories first, then classify each.

## Capability inventory

### UI and design
| id | capability | upstream (UNVERIFIED) | status |
|----|-----------|----------------------|--------|
| ui-audit | audit/critique/polish/live passes; kill generic AI styling | authored here (no upstream) | first-party |
| ui-taste | layout, visual density, brutalist/minimalist/soft, brand kits | taste-skill | pending |
| ui-direction | explicit typographic + aesthetic direction BEFORE code | authored here (no upstream) | first-party |
| ui-system | palettes, font pairings, React/Next/Tailwind/shadcn rules | ui-ux-pro-max | pending |
| ui-remix | extract layout + styling from a reference site into components | /remix | pending |

### Motion
| id | capability | upstream (UNVERIFIED) | status |
|----|-----------|----------------------|--------|
| motion-core | tactile physical motion; timing and easing review | authored here (no upstream) | first-party |
| motion-gsap | pinned heroes, scrubbed timelines, SplitText, Lenis sync | iart-ai gsap-web | pending |
| motion-perf | GPU-only transform/opacity; no layout thrashing | authored here (no upstream) | first-party |
| motion-route | App Router enter/exit with AnimatePresence | iart-ai page-transition | pending |
| motion-a11y | prefers-reduced-motion fallbacks | authored here (no upstream) | first-party |
| motion-3d | WebGL / three.js scenes from reference images | img2threejs | pending |

### Backend and verification
| id | capability | upstream (UNVERIFIED) | status |
|----|-----------|----------------------|--------|
| be-tdd | test-first, plan-before-code, root-cause debugging | authored here (no upstream) | first-party |
| be-docs | live version-specific framework docs | Context7 (MCP) | pending, MCP |
| be-sec | routes, auth flows, SQL, env handling audit | authored here (no upstream) | first-party |
| be-mcp | scaffold MCP servers exposing CRUD to agents | mcp-builder | pending |
| be-e2e | Playwright: E2E flows, API checks, console, screenshots | authored here (no upstream) | first-party |
| imgtext | local OCR read + text render, no network; vision fallback | authored here (no upstream) | first-party |

`PLANNED` = NOT YET AUTHORED. Measured 2026-11-27: eight rows carried
`first-party`, defined here as "authored in this repo now", while skills/ held
only project_orchestrator and reverse_engineer -- neither maps to any of those
eight ids. A tracked document asserting artifacts the tree does not contain is
the same defect as the phantom utils/skills_install.sh this file once named.
The label is now honest. Change it to `first-party` ONLY in the same commit
that adds skills/<id>/SKILL.md.
`pending` = recorded in stack.lock.json as UNVERIFIED; fetched only with
headroom and a provenance check, never blind.

## MCP is a different mechanism

Context7 is a SERVER PROCESS, not a folder of markdown. It cannot satisfy
"files inside myclaude" the same way. The path for it is the github-mcp-server
precedent: vendored launcher in the repo, token in a 0600 file outside git,
user-scope registration, and the tools/list catalog MEASURED before the
registration is allowed to persist.

## Install and verify

    bash utils/fetch_extras.sh --verify      read-only conformance
    bash utils/fetch_extras.sh --install     materialise extras + install skills

There is NO utils/skills_install.sh. An earlier revision of this file documented
three commands for it; the file was never written. fetch_extras.sh already owns
skill installation, and adding a second installer to the same destination is the
two-writer drift this repo has already paid for three times (drop-in, nginx zone,
retired setup-tls). One writer.

RESOLVED, measured 2026-11-27: install_skills() ALREADY enumerates skills/*/
generically -- the D-38 fix is in the file. An earlier revision of this catalog
claimed it was hardcoded; that was read from a grep COUNT, not from the code.
The count of 2 for "hardcoded names" is dest/hallmark twice (mkdir + cp), which
is CORRECT: Hallmark ships from its own vendored repo, not from skills/.
Measured: project_orchestrator and reverse_engineer both repo=YES global=YES
IDENTICAL, both installed by the loop. install.sh defines install_extras at 645
and calls it at 948. Nothing here is open.

The installer never registers an MCP server, never touches .env, and never
modifies a skill this repo does not ship. MEASURED 2026-11-27: 112 foreign
entries in ~/.claude/skills, against 2 that this repo ships. They are out of
scope by ownership -- not ours to fix, budget away, or delete.
