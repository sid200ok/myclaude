#!/usr/bin/env bash
# =============================================================================
# utils/github_mcp_run.sh -- launcher for the VENDORED GitHub MCP server.
#
# WHY A WRAPPER AND NOT A DIRECT COMMAND
#   Claude Code stores an MCP server's command + env in ~/.claude.json. Inlining
#   GITHUB_PERSONAL_ACCESS_TOKEN there would copy a live secret into a file that
#   gets backed up, exported and synced. This wrapper keeps the token in ONE
#   0600 file OUTSIDE git and never echoes it. The wrapper itself is tracked,
#   contains no secret, and is reproducible from a fresh clone.
#
# STDOUT IS SACRED: MCP speaks JSON-RPC on stdout. Every diagnostic here goes to
# stderr, and nothing is printed before exec, or the stream would be corrupted.
#
# TUNABLES (environment, all optional)
#   MYCLAUDE_GITHUB_ENV      token file (default ~/.config/myclaude/github.env)
#   MYCLAUDE_GITHUB_TOOLS    exact tool names (default: 9 measured core tools)
#   MYCLAUDE_GITHUB_TOOLSETS opt-in whole groups; ADDS to the above (union)
#   MYCLAUDE_GITHUB_READONLY set to 0 to allow write tools (NOT recommended)
# =============================================================================
set -euo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO/github-mcp-server/bin/github-mcp-server"
ENVF="${MYCLAUDE_GITHUB_ENV:-$HOME/.config/myclaude/github.env}"

if [ ! -x "$BIN" ]; then
    printf 'github-mcp: binary missing: %s\n' "$BIN" >&2
    printf '  materialise it: bash "%s/utils/fetch_extras.sh" --install\n' "$REPO" >&2
    exit 1
fi
if [ ! -r "$ENVF" ]; then
    printf 'github-mcp: token file missing/unreadable: %s\n' "$ENVF" >&2
    printf '  create it (0600) with GITHUB_PERSONAL_ACCESS_TOKEN=<fine-grained PAT>\n' >&2
    exit 1
fi

set -a
# shellcheck disable=SC1090
. "$ENVF"
set +a
: "${GITHUB_PERSONAL_ACCESS_TOKEN:?not set in the token file}"

ARGS=(stdio)
[ "${MYCLAUDE_GITHUB_READONLY:-1}" = "0" ] || ARGS+=(--read-only)
# MEASURED via tools/list on this exact binary (v2.2.0, --read-only):
#   --toolsets=repos,issues,pull_requests            -> 22 tools / 61,084 B / ~15.3k tok
#   --toolsets=... PLUS --tools=...                  -> 23 tools (UNION, not intersection)
#   --tools=<9 names> ALONE                          ->  9 tools / 28,958 B / ~7.2k tok
# So the default is the surgical set. --toolsets is OPT-IN only.
ARGS+=(--tools="${MYCLAUDE_GITHUB_TOOLS:-get_me,get_file_contents,list_issues,issue_read,pull_request_read,list_pull_requests,search_code,list_commits,get_commit}")
if [ -n "${MYCLAUDE_GITHUB_TOOLSETS:-}" ]; then
    ARGS+=(--toolsets="$MYCLAUDE_GITHUB_TOOLSETS")
fi

exec "$BIN" "${ARGS[@]}" "$@"
