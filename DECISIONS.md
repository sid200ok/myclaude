# MyClaude — Decision Ledger

Every entry is a decision that was **measured**, not assumed. Each one names the
measurement, the reason, and what breaks if it is reverted. This file exists
because a deliberate, documented change (`ACQUIRE=258`) was later investigated
as unexplained drift by the same author, and a false "origin untraced" claim
reached a commit message. Consult this ledger before calling anything an anomaly.

---

## D-01 — Ports are DYNAMIC ONLY. Pins are forbidden.

**Owner directive, verbatim:** keep dynamic ports allocation only; no fixed ports
system to any processes in myclaude processes.

**Why it is viable:** `claude()` in the shell rc re-reads `.nginx_port` on EVERY
invocation, and `utils/edge_state.sh` derives the authoritative edge from the
kernel socket plus a live probe. A moving edge therefore self-heals; nothing
needs a stable port.

**Enforcement:** `.env` must contain zero `MYCLAUDE_*_PORT` lines.
`install.sh`'s `generate_env_file` must not write them.
`utils/edge_state.sh` reports a pin as `PINNED-violates-directive` and returns 1.

**Reverting costs:** nothing operational. It only re-breaks the directive.
Twice in this engagement pins were added as a convenience; both were wrong.

---

## D-02 — ACQUIRE_TIMEOUT = 258, not 120. Do not restore 120.

**Measured** by `tests/guard_forensics.py`: at `MAX_INFLIGHT=14` a legal
30-request burst needs ~3 rounds x p95 76.3 s = **~229 s** of queueing. At 120 s
the guard emitted its **own** 503 under legitimate load — a self-inflicted
outage, not an upstream one. `258 = 229 + ~13% margin`.

**Independent of MAX_HOLD:** `acquire_timeout` bounds WAITING FOR A SLOT;
`max_hold` bounds HOLDING one. They are different contracts.

**Writer:** `utils/dropin_apply.sh`, `ACQUIRE="258"`. The rationale is in the
comment above the assignment AND, since v1.8, in the rendered drop-in itself.

**The compiled default in `concurrency_guard.py` is still 120.** That is the
fallback for a bare `python3` import with no unit environment — which is why
probe imports announce `120s/1200s`. It is NOT evidence of drift. Never
reconcile the drop-in down to the default.

---

## D-03 — MAX_HOLD = 2400, derived from the generator, not chosen.

`models/gen_scenes.py` emits two timeouts: scenes 1-4 chat `num_retries 3 x 600
= 1800 s`; scene 5 vision `num_retries 2 x 900 = 1800 s`. A fallback walk happens
inside ONE acquisition, so the worst legitimate hold is retries x timeout.
2400 covers both with margin. A 1222 s hold was measured on 2026-10-26 against
the old 1200 s default.

**The sweeper has no liveness check** — it compares only `now - ts > max_hold`.
A false reclaim frees a slot WHILE ITS CALL STILL RUNS, under-counts in-flight,
and over-admits toward NVIDIA's 16-worker wall. If vision `num_retries` returns
to 3, MAX_HOLD must exceed 2700 **first**.

---

## D-04 — nginx apply mode is chosen from the collateral, then verified.

**Measured 2026-11-19:** `[emerg] limit_req "api_key_limit" uses the
"$myclaude_client_key" key while previously it used the "$http_authorization"
key`. A `limit_req_zone` shared-memory key is owned by the RUNNING master and
**cannot be re-keyed by SIGHUP**.

Three signals were green while the config was rejected:
- `nginx -t` passed — a fresh process with fresh zones cannot see the conflict.
- `systemctl reload nginx` returned 0 — `nginx -s reload` exits 0 once the
  signal is sent; the master rejects **asynchronously**.
- systemd printed `Reloaded`.

nginx stayed on the old port for hours. **Rule:** sole enabled site -> full
restart (no collateral, applies every change class). Multi-site -> reload, then
compare the bound socket to the intent and escalate. Every path gated on
`nginx -t`. Behaviour, not exit status, is the proof of apply.

---

## D-05 — The zone key is the client key, not `$http_authorization`.

Claude Code sends `x-api-key`. nginx **skips** a `limit_req` whose key evaluates
to empty, so a zone keyed on `$http_authorization` alone never limited the
primary client. Both writers emit `map $http_x_api_key $myclaude_client_key`
with an `Authorization` fallback. The retired `myclaude_global` /
`myclaude_apikey` zones were unreferenced orphans and were removed.

---

## D-06 — Guard provenance comes from the unit JOURNAL, never `guard.log | tail -1`.

`guard.log` is written by ANY process that imports `concurrency_guard`:
`build_config.sh`, `myclaude_doctor.sh`, the probe battery. Those run in the
operator shell WITHOUT the unit environment and announce compiled defaults.
`journalctl -u myclaude` is provenance-scoped **by construction** — a shell-side
import can never appear there.

v1.4 compared only the timestamp, so a post-start probe import satisfied
`le >= pstart_e`, mismatched hold, and printed "THE PROXY ITSELF MISREAD THE
DROP-IN" while `/proc` and the merged unit both said 2400. The proxy was
innocent, and the start path aborted repeatedly on that verdict.

**Never re-add `export MYCLAUDE_*` to `.bashrc`.** It makes every probe announce
unit values and destroys this distinction.

---

## D-07 — `/proc/<pid>/environ`: attempt the READ, never `test -r`.

Measured on this host: `sudo -n test -r` -> NO while `sudo -n cat` -> SUCCEEDS;
plain `test -r` -> YES while plain `cat` -> EMPTY. `access(2)` looks at mode
bits; `environ`'s `open()` additionally requires ptrace read access
(YAMA `ptrace_scope=1`, and the operator shell is not an ancestor of the
service). The two disagree in **both** directions. The sudo fallback is
load-bearing. An unreadable file is a DISTINCT state, never absent, never wrong.

**NUL trap:** never capture the raw file into a bash variable — command
substitution discards NUL. `tr '\0' '\n'` runs INSIDE the pipe, before capture.

---

## D-08 — All three caps are compared in EVERY witness.

v1.7 parsed `acquire` in the unit branch and printed it, but compared only hold
and cap; the guard branch compared only hold. A proxy could boot with the right
hold and the wrong cap/acquire and be certified `agree`.

**Why it is reachable:** the unit carries `EnvironmentFile=.env`, and systemd
**EnvironmentFile OVERRIDES Environment=** for the same key. One stray
`MYCLAUDE_ACQUIRE_TIMEOUT` line in `.env` would retune the queueing contract
silently. Since v1.8 both witnesses compare cap AND acquire AND hold.

---

## D-09 — State files are published only after a positive probe, and split by tier.

`.litellm_port` is published as soon as LiteLLM answers; `.nginx_port` only after
the edge answers. Gating BOTH on edge health erased the backend coordinates
whenever the edge failed, turning one edge failure into four doctor FAILs and a
vision gate that could not run. On edge failure the attempted port is printed,
never written.

---

## D-10 — Assertions about code must not match prose or themselves.

Recurring failure, six instances: a check for `"X" not in file` fired on the
changelog explaining X; a check for a command fired on the comment forbidding
it; a section-scoped rule was tested file-wide; a `:` delimiter collided with a
regex payload and silently truncated the test. **Rule:** strip comment lines
before asserting on code; scope the assertion to the section it governs; never
parse a delimiter that can appear in the payload.

---

## D-11 — Rotation is a provider action, and it gates the PUSH only.

Six NVIDIA keys and the master key exist in git history and in an external
transcript. `filter-repo` cannot un-send strings that already left the box.
**Rotate, do not rewrite.** Verified by sha256-12 fingerprint against
`~/.local/state/myclaude/rotation/before.txt` — never by length, because a
reissued `nvapi` key is the same length as its predecessor.

Current state: `rotation_verified_rc=7`, all seven UNCHANGED. Local commits are
permitted; the push is not. A private repository is a legitimate alternative
launch that does not require rotation.

---

## D-12 — Vendored trees are ignored and pruned, never committed.

`ext/` (34,856 files) and `hallmark/` (879 files) are gitignored and pruned from
the export expression. Measured cost of an unpruned tree: 8161 files / 94 MB in
one bundle. Prune coverage is proven by running the **expression**, never by
running the exporter.
