---
name: be-sec
description: "Audit backend code for security defects: route authorisation, authentication and session flows, SQL and command injection, secret and env handling, input validation, and unsafe deserialisation. Use when reviewing or writing endpoints, auth, data access or config, or when asked for a security review. Not a penetration test."
argument-hint: "<path to service, route file or config>"
version: 1.0.0
---

# Backend Security Audit

Report **located, exploitable, fixable** defects. "Improve security" is not a
finding. Every item names the file:line, the attacker-controlled input, and the
concrete consequence.

## Checks, in order of blast radius

| Area | Reject when |
|---|---|
| Authorisation | a route reads or writes a resource without checking the caller owns it |
| Authentication | token/session accepted without signature, expiry or audience check |
| Injection | user input concatenated into SQL, shell, path, or a template |
| Secrets | a key literal in source, a secret logged, or an env value echoed |
| Input | unbounded body, unvalidated type, or a mass-assignment into a model |
| Crypto | home-rolled hashing, MD5/SHA1 for passwords, a static IV, `Math.random` for tokens |
| Transport | TLS verification disabled, or an internal service bound to 0.0.0.0 |
| Errors | a stack trace, SQL text or internal path returned to the client |

## Method

1. **Enumerate the routes.** For each: method, path, who may call it, what it
   touches. A route with no authorisation answer is a finding, not an unknown.
2. **Trace untrusted input** from the boundary to the sink. Name every hop.
   Parameterised queries and allow-lists break the chain; escaping alone often
   does not.
3. **Check the failure path.** Auth must fail closed. An exception in a
   permission check must deny, not fall through.
4. **Read the config, not just the code.** Debug flags, CORS `*` with
   credentials, default passwords, and permissive file modes are defects.

## Rules

- Distinguish **exploitable** from **hardening**. Say which, and why.
- Never print a secret value. Name the variable and its location; use
  `utils/env_status.sh`-style fingerprints if one exists in the repo.
- Do not run an exploit against a system you were not asked to test. Static
  findings are static; label them.
- If a check needs runtime evidence you do not have, say NOT OBSERVED and name
  what would observe it.

## Output

Per finding: **file:line** — **class** — **attacker-controlled input** —
**consequence** — **the fix**. Order by blast radius, not by file order. End
with what you verified and what you could not.
