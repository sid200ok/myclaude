# MyClaude — Work Register

Three states, never merged:

- **DONE** — a measurement proved it. The evidence is named.
- **OPEN** — a measurement proved a defect. The fix is scoped.
- **NOT OBSERVED** — never measured. Not "probably fine", not "probably broken".

Rule: an item moves to DONE only when a command output proves it, and the
command is recorded. A commit message is not evidence. A grep count without an
anchor is not evidence. A `tail` window is not evidence of absence.

Companion: `DECISIONS.md` holds the *why* (D-01…D-46). This file holds the *what*.

---

## A. DONE — measured and proven

| # | Item | Evidence |
|---|---|---|
| A1 | Dynamic ports only (D-01) | `.env` pins=0; `install.sh` pin writes=0; `--selftest` asserts "pins IGNORED, dynamic allocation" |
| A2 | ACQUIRE_TIMEOUT=258 (D-02) | writer constant 258; unit env 258; `/proc` 258; journal 258; rationale in the rendered drop-in |
| A3 | MAX_HOLD=2400 (D-03) | derived from generator: chat 3×600, vision 2×900, both 1800s |
| A4 | nginx apply mode (D-04) | both writers gate on `nginx -t`, count enabled sites, restart when sole-site, verify bound socket otherwise |
| A5 | Zone keyed on client key (D-05) | `map $http_x_api_key` in both writers; orphan `myclaude_global`/`myclaude_apikey` removed; `nginx -T` confirms |
| A6 | Guard provenance (D-06) | `.bashrc` MYCLAUDE_ exports=0; witness reads `journalctl -u myclaude`, `src=journal` |
| A7 | `/proc` read-attempt (D-07) | `test -r` oracle removed; `via=sudo` observed; NUL-safe `tr` inside the pipe |
| A8 | All three caps compared (D-08) | unit and guard branches compare cap AND acquire AND hold; verdict names all three |
| A9 | Tier-split state publication (D-09) | `myclaude.sh` 224/273; `install.sh publish_state_files` after probes |
| A10 | Installer publishes coordinates (D-17) | `--selftest` 16/16; `.litellm_port`/`.nginx_port`/`.config_sha` written after positive probes |
| A11 | UNKNOWN outranks derived RED (D-18) | PATH-shim control: rc=3 with downgrade note, real cache untouched, warm rc=0 |
| A12 | `setup-tls.sh` retired + callers (D-20/21) | archive untracked; README/PRD/export_bundle/backup/git_hygiene/bootstrap all repointed |
| A13 | `--yes` forwards the contract (D-24) | export at 293 precedes invocation at 303; dead `printf 'y \| … < /dev/null` removed |
| A14 | Summary labelled by mode (D-26) | dry run prints "gates passed (DRY-RUN…)"; both labels present, conditional on DRY |
| A15 | Push POLICY replaces counts (D-27) | `92 REAL` hardcode=0; policy block present |
| A16 | status.sh UNKNOWN branch (D-43/45/46) | `--repo-dir $T` control: rc=0, UNKNOWN=2, real ports=0, stderr says "NOT probed" |
| A17 | Canonical remote | `git@github.com:sid200ok/myclaude.git`, visibility PRIVATE, unpushed 0, no redirect |
| A18 | Fresh-clone selftest in a container | 786 tracked files, mode 755, `[SELFTEST] PASS`, docker_rc=0 |
| A19 | Vision routing determinism | unguessable 6-digit numbers, 8/8 on mixed pools; wired into doctor §6b |
| A20 | GitHub MCP narrowed | live `tools/list` through the registered wrapper: 9 tools / 28,958 B / ~7.2k tokens |
| A21 | `.env` invariants (D-13) | 7 credentials, 0 pins, 0 guard caps, mode 600, owner ML:ML — re-verified every session |
| A22 | Doctor contract | FAIL=0 with a warm cache; pass count grows, so the contract is FAIL=0 not a number |
| A24 | `status.sh` header matches the code | `grep -nE '^[[:space:]]*set ' utils/status.sh` -> rc=1, NO active set line; lines 7-8 are comments. The header claimed `set -uo pipefail`. D-47 rewrote it from the measured count (0), derived at write time. Formerly OPEN B4 |
| A23 | `git_hygiene` verdict is visibility-aware | four branches read: TREE REAL -> do not commit or push; HISTORY + PRIVATE/LOCAL -> advisory; HISTORY + PUBLIC -> rc=1; HISTORY + UNKNOWN -> advisory with a comment that an install publishes nothing. Formerly listed as OPEN B3 |

---

## B. OPEN — measured defects, fix scoped

| # | Item | Measurement | Fix | Priority |
|---|---|---|---|---|
| B1 | **Host disk** | `C:` 3.9G / 100%, falling across sessions; `errors=remount-ro` armed on a dynamically-expanding vhdx | Windows-side: free space. Not a code change | **P0 operational** |
| B2 | **Self-matching gates** | 14 instances. Latest: `grep -c '8000/8001 GUESSES'` counted the comment describing its removal | Strip `^\s*#` before every code assertion; make checks semantic, not lexical | P1 |
| B5 | **PRD is local-only** | `.gitignore:84` ignores `PRD.md`; every PRD fix is invisible to a clone | Owner policy (D-40). Ship corrections in README/DECISIONS instead | P2 note |
| B6 | **`rotate_keys.sh` has no D-13 guard** | writes `NVIDIA_API_KEY_*` and `LITELLM_MASTER_KEY`; guards only source + EUID | Owner's call: add a refusal guard, or leave the tool unused by decision | P2 owner |
| B7 | **`--expect-hold` asymmetry** | `--expect-acquire` / `--expect-cap` absent, so a negative control cannot override the two newly-compared fields | Add both flags | P3 |

---

> **B4 CLOSED 2026-11-24 -> A24.** It was marked `done` in the Priority column
> but LEFT in the OPEN table, so the register claimed six open defects when five
> were open. The gate counted 6 and passed because the expectation had been set
> to 6. A completed row in the OPEN section is the same defect D-47 names: the
> register must match the measurement, not the author's intent.

> **B3 WITHDRAWN 2026-11-24.** It asserted "line 368 `REAL SECRET(S) PRESENT --
> do not push`, unconditional". The comment-filtered grep for that string returned
> EMPTY, and the four verdict branches were then read: the gate ALREADY splits
> TREE from HISTORY and ALREADY reads visibility. The row was written from
> recollection, not measurement — in the very file whose preamble demands
> measurement. Moved to A23. The ID gap is deliberate: it records that B3 existed
> and was refuted, rather than silently renumbering history.

## C. NOT OBSERVED — never measured, deliberately not assumed

| # | Item | Why it is unobserved | How to observe it |
|---|---|---|---|
| C1 | **systemd + nginx stages of a fresh install** | a plain container has no systemd; the selftest covers logic only | systemd-enabled container or a spare VM. **Never this box** |
| C2 | **`uninstall.sh` destructive path** | only `--dry-run` has executed | same container as C1, against a copy |
| C3 | **`MYCLAUDE_ASSUME_YES` receipt by a real `install.sh`** | dry-run returns before the invocation; proven by construction, not measurement | C1's run settles it |
| C4 | **`utils/status.sh` in full** | read in fragments: 7–8, 112–153, 217–230 | full read before any further edit |
| C5 | **`bootstrap.sh` in full** | read in fragments and patched; 410 lines | full read |
| C6 | **`utils/export_bundle.sh` end-to-end** | the `is_whole` consumer was read; the exporter has not been run in this arc | run the prune expression, then a real export to a scratch dir |
| C7 | **Real Ctrl+V image paste in Claude Code** | proven at the API layer with unguessable numbers; the human path is untested | paste a screenshot in a live session |
| C8 | **Skill enumeration in a live session** | files installed and tracked; Claude Code listing them is unobserved | ask "list your available skills" |

---

## D. Sequencing

1. **B1** — Windows disk. Gates everything; a read-only root makes every other
   item unmeasurable.
2. **C1 + C2 + C3** — one systemd-enabled container run settles three unknowns
   and is the last unrun test of the one-command promise.
3. **B2** — instrument honesty. Cheap, and it prevents the next false finding.
   B3 is withdrawn; see A23.
4. **B4, B7, C4, C5, C6** — small reads and small fixes.
5. **C7, C8** — human proofs, two minutes each.
6. **B5, B6** — owner decisions, not engineering.

## E. What is explicitly out of scope

- **Rotation, revocation, any `.env` key write** — D-13, owner directive,
  permanent. The remedy is distribution (D-14), not credential change.
- **Public push** — D-14. PRIVATE or LOCAL only.
- **Port pins** — D-01.
- **Restoring ACQUIRE=120** — D-02. It reintroduces the guard's own 503.
