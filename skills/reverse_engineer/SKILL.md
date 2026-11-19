---
name: reverse_engineer
description: "Reverse-engineer native binaries, JavaScript/Electron apps, managed PE/.NET assemblies and web bundles using the locally built REA CLI. Use when the user asks to inspect exports/symbols/imports, analyse or decompile an executable or app bundle, capture a UI/browser scenario, or names REA. REA is a command-line tool here, NOT an MCP tool server."
argument-hint: "<target path or question>"
version: 1.1.0
---

# REA — Reverse Engineer Anything (CLI mode)

## There are NO REA MCP tools — never look for `rea_*`

REA's MCP catalog advertises **229 tools / 3,504,756 bytes / >=876,000 tokens**
(~88% of a 1M window before the system prompt). That registration was measured,
rejected and removed. Re-advertising it breaks the session. REA is driven
**through Bash**; this skill costs ~3 KB and loads only when relevant.

## Invocation

```bash
node "$HOME/myclaude/ext/rea/scripts/rea.mjs" <command> [args]
```

Built in place (`npm ci && npm run build:cached`, rea@6.8.0). If it reports
"compiled runtime is missing", re-run exactly that in `$HOME/myclaude/ext/rea`.
**Never** substitute `npx` — that executes a different copy from the npm cache.

## Workflow (follow in order)

1. `node …/rea.mjs doctor` — confirm readiness before a real target.
2. Read `COMMANDS.md` in this skill directory for the generated command map,
   or run `--help` / `<command> --help`. **Never assume a command exists.**
3. `node …/rea.mjs <command> … --token-count` — price the output FIRST.
4. Then narrow with `--filter-output <keys>` or `--token-limit <n>`
   (`--token-offset <n>` to page). Use `--schema` on a command to learn its
   real key paths before filtering. `--format json|yaml|md|toon|jsonl`.
5. Read `CAPABILITIES.md` for which providers are actually available on this
   host. Commands needing an absent engine will fail — report that and stop;
   do not install third-party engines.

## Safety

- Only analyse targets the user owns or is authorised to inspect.
- Validate a command on a small target before a large one.
- REA state is per-process; never expect two concurrent sessions to share it.
- Never dump a full binary analysis into the conversation.
