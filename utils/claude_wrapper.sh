#!/usr/bin/env bash
# utils/claude_wrapper.sh — wire Claude Code to the MyClaude edge.
#
# WHY THIS FILE EXISTS
#   install.sh installs /usr/local/bin/myclaude (the proxy manager) and
#   deliberately does NOT shadow the `claude` binary. But without a shell
#   wrapper NOTHING sets ANTHROPIC_BASE_URL, so on a fresh clone `claude`
#   talks to Anthropic directly and never uses your NVIDIA keys. The README
#   promised "Test with: claude"; this file makes that true.
#
# SOURCE IT, DO NOT EXECUTE. install.sh adds one guarded line to the user's
# shell rc. Contains NO secret: the master key is read from .env at call time.
#
# Dynamic ports mean the edge MUST be re-read on every invocation.
# ALL informational output goes to STDERR: `claude --json ...` and any script
# capturing stdout must not receive a banner prepended to its payload.
claude() {
    local mc="${MYCLAUDE_DIR:-$HOME/myclaude}" port code master_key
    if [ ! -f "$mc/.nginx_port" ]; then
        echo "⚠️  [MyClaude] Proxy not running. Start it: myclaude" >&2
        unset ANTHROPIC_API_KEY ANTHROPIC_BASE_URL OPENAI_API_KEY OPENAI_BASE_URL CLAUDE_CODE_AUTO_MODE_SERVER
        command claude "$@"; return
    fi
    port=$(cat "$mc/.nginx_port" 2>/dev/null)
    # Anchored + -m1: an unanchored grep also matches comments. cut -f2- keeps
    # any '=' inside the value. Both quote styles and CR are stripped.
    master_key=$(grep -m1 '^LITELLM_MASTER_KEY=' "$mc/.env" 2>/dev/null \
                 | cut -d= -f2- | tr -d '"'"'"'' | tr -d '\r')
    if [ -z "$master_key" ]; then
        echo "⚠️  [MyClaude] LITELLM_MASTER_KEY unreadable from $mc/.env" >&2
        unset ANTHROPIC_API_KEY ANTHROPIC_BASE_URL OPENAI_API_KEY OPENAI_BASE_URL CLAUDE_CODE_AUTO_MODE_SERVER
        command claude "$@"; return
    fi
    # --max-time is load-bearing: a blackholed port would otherwise hang the shell.
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
           "http://127.0.0.1:$port/health" 2>/dev/null)
    if [ "$code" = "200" ]; then
        export ANTHROPIC_API_KEY="$master_key"
        export ANTHROPIC_BASE_URL="http://127.0.0.1:$port"
        # D-142: this gateway TRANSLATES to NVIDIA NIM, so no Anthropic reviewer
        # upstream can produce safeguard_results. Declaring that removes the
        # auto-mode billing notice. SCOPED: all three direct-connection branches
        # unset it again, so a direct session keeps its free server review.
        export CLAUDE_CODE_AUTO_MODE_SERVER=0
        export OPENAI_API_KEY="$master_key"
        # /v1 is required: the OpenAI SDK appends /chat/completions to the base.
        # The Anthropic base stays bare; its SDK appends /v1/messages itself.
        export OPENAI_BASE_URL="http://127.0.0.1:$port/v1"
        echo "🔗 [MyClaude] Claude Code -> local proxy on port $port" >&2
    else
        echo "⚠️  [MyClaude] Edge $port unhealthy (HTTP ${code:-none}). Run: myclaude" >&2
        # Never leave a PREVIOUS port exported: that silently targets a dead edge.
        unset ANTHROPIC_API_KEY ANTHROPIC_BASE_URL OPENAI_API_KEY OPENAI_BASE_URL CLAUDE_CODE_AUTO_MODE_SERVER
    fi
    command claude "$@"
}
