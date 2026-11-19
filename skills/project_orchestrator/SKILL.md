---
name: project_orchestrator
description: "Break a large project into specialised roles and drive it to completion with Claude Code subagents: architecture, backend, frontend, DevOps, QA, security, docs, data. Use when the user asks to plan or orchestrate a whole project, wants work divided among agents, or names the project orchestrator. Not for single-file edits."
argument-hint: "<project description or goal>"
version: 1.0.0
---

# Project Orchestrator

Coordinate a multi-part project by delegating to Claude Code subagents and
verifying each result yourself. **You remain accountable for integration** — a
subagent's report is a claim, not evidence.

## Mechanism (what actually exists)

Delegate with the **Task / Agent tool**. There is no `/project-orchestrator`
slash command; this skill is invoked by name or by the Skill tool. Subagents
share the working directory, so agree file ownership before dispatching any
parallel work.

## Roles

| Role | Owns |
|---|---|
| Architect | interfaces, data model, module boundaries, ADRs |
| Backend | services, APIs, persistence, migrations |
| Frontend | UI, state, client-side integration |
| DevOps | build, CI, packaging, deployment, systemd/nginx |
| QA | tests, fixtures, regression gates |
| Security | authn/z, secret handling, input validation, dependency risk |
| Data | schemas, pipelines, ETL, backfills |
| Docs | README, runbooks, inline rationale |

## Workflow

1. **Scope** — restate the goal, list constraints, name what is out of scope.
2. **Plan** — write the task list with an owner and a *checkable* acceptance
   test per task. Prefer tasks that touch disjoint files.
3. **Dispatch** — one subagent per task; give it the acceptance test verbatim.
   Run in parallel only when file ownership is disjoint.
4. **Verify** — run the acceptance test yourself. Read the diff. A green report
   with no command output is unverified.
5. **Integrate** — resolve interface drift between tasks; re-run the full gate.
6. **Report** — what is done and proven, what is deferred, and why.

## Rules

- Never mark a task complete on a subagent's word alone.
- Never let two subagents edit the same file concurrently.
- Prefer the repo's existing gates over new ad-hoc checks.
- If a task cannot be verified, say so and stop rather than reporting success.
- State unresolved risks explicitly; do not bury them in a summary.
