---
name: be-tdd
description: "Work test-first on backend code: write a failing test that names the behaviour, make it pass minimally, refactor, and debug by root cause rather than symptom. Use when implementing a service, endpoint, data layer or bug fix, or when a fix keeps not holding. Not for UI work."
argument-hint: "<behaviour to implement, or bug to root-cause>"
version: 1.0.0
---

# Backend TDD and Root-Cause Debugging

A fix without a test that fails before it is a guess. A test written after the
code usually asserts what the code does, not what it should do.

## The cycle

1. **Name the behaviour** in one sentence: "rejects an expired token with 401".
2. **Write the test.** Run it. **Watch it fail**, and confirm it fails for the
   reason you expect — not an import error or a missing fixture.
3. **Write the smallest code that passes.** No speculative generality.
4. **Run the whole suite**, not just the new test.
5. **Refactor** with the test green. Behaviour unchanged, structure improved.

If step 2 passes immediately, the test is not testing the new behaviour. Fix the
test before writing code.

## What to test at each layer

| Layer | Assert |
|---|---|
| Pure function | inputs → outputs, including the empty and boundary cases |
| Service | the decision, with I/O faked at the boundary |
| Repository | real queries against a real engine, in a transaction that rolls back |
| HTTP endpoint | status, body shape, headers, and the failure paths |

Do not mock what you own. Mock the network, the clock, and the filesystem.

## Root-cause debugging

Symptom-level fixes are how a bug returns three times.

1. **Reproduce** with the smallest input that fails. If you cannot reproduce it,
   you cannot claim it fixed.
2. **Bisect the path.** Add one observation at a time; halve the search space
   each step. Do not change code while locating the fault.
3. **Name the mechanism** in one sentence: which value was wrong, where it came
   from, and why. "It works now" is not a mechanism.
4. **Write the regression test** that fails on the old code.
5. **Fix the cause**, not the call site that happened to expose it.
6. **Search for siblings** — the same mistake elsewhere in the codebase.

## Rules

- Never delete or weaken a test to make a suite green. Change the code or
  justify the test change explicitly.
- A test that cannot fail is decoration. Prove it fails by breaking the code
  once.
- Report what you ran and what it printed. A green claim without output is
  unverified.
