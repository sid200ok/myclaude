---
name: be-e2e
description: "Write and run end-to-end tests with Playwright: user flows through the real UI, API contract checks, console and network error capture, and screenshots on failure. Use when adding E2E coverage, reproducing a bug that only appears in a browser, or verifying a flow after a change. Not for unit tests."
argument-hint: "<flow to cover, or bug to reproduce>"
version: 1.0.0
---

# End-to-End Testing

An E2E test earns its cost only if it fails when the user's flow breaks and
passes when it works. A flaky test is worse than no test: it trains everyone to
ignore red.

## Rules that prevent flake

1. **Never `sleep`.** Wait on a condition: `expect(locator).toBeVisible()`,
   `waitForResponse`, `waitForURL`. A fixed delay is a race you have not hit yet.
2. **Select by role and accessible name**, not CSS classes or nth-child. A
   refactor should not break a test; a behaviour change should.
3. **One flow per test**, with its own data. Tests must not depend on order or
   on a previous test's leftovers.
4. **Assert the outcome, not the click.** "Clicked Save" is not a pass;
   "the record appears in the list after reload" is.

## What every run must capture

| Capture | Why |
|---|---|
| Console errors and warnings | a broken flow often logs before it visibly fails |
| Failed network requests (4xx/5xx) | the UI can look fine while the API rejected the write |
| Screenshot + trace on failure | a red test with no artefact cannot be debugged after the fact |
| The API response body for contract checks | status 200 with the wrong shape is still a defect |

Fail the test on an unexpected console error or a failed request, not only on a
missing element. Otherwise the suite reports green while the app is broken.

## Structure

- **API checks** run first and fast: status, body shape, headers, auth failure
  paths. They localise a break before a browser is launched.
- **UI flows** cover the paths a user actually takes: sign in, create, edit,
  delete, and the empty and error states.
- **Seed and clean up** through the API, not the UI. Setup through the UI makes
  every test depend on the sign-in flow.

## Reporting

State what ran, what passed, and what was not covered. A green run on a subset
is not a green suite. If a flow could not be exercised — no seed data, no
credentials, an unreachable service — say NOT OBSERVED and name the blocker.
Never report an unrun test as passed.
