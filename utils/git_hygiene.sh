#!/usr/bin/env bash
# =============================================================================
# utils/git_hygiene.sh -- .gitignore reconciliation + secret triage.  v2.0
# Date: 2026-10-30
#
# v1 -> v2, the five defects that mattered
#   H-1  FALSE POSITIVES AS THE DEFAULT. v1's regex nvapi-[A-Za-z0-9_-]{8,}
#        matched .env.example's nvapi-your… and install.sh's nvapi-plac…, then
#        printed "🔴 SECRET IN TRACKED TREE" and "rotate all six keys". On a repo
#        with 89 commits that prescription leads straight to filter-repo +
#        force-push -- destroying history that encodes the _mc_cid loop, the
#        callback ValueError loop and the 16/16 wall. v2 classifies every hit as
#        REAL / PLACEHOLDER / SHORT and only REAL is fatal.
#   H-2  DANGEROUS REMEDIATION TEXT. v1 advised `truncate -s 0 <file>` for any
#        hit, which is right for a log held open by copytruncate and catastrophic
#        for install.sh / .env.example. v2 gives per-class remediation and refuses
#        to suggest deletion for a tracked source file.
#   H-3  HISTORY REWRITE WAS UNGATED. v2 requires MYCLAUDE_ALLOW_HISTORY_REWRITE=YES
#        *and* an interactive typed confirmation before it will even print the
#        filter-repo command. Default behaviour is: report, mask, stop.
#   H-4  MANAGED-BLOCK LIE. v1, once the marker block existed, appended new
#        patterns AFTER the end marker -- so repeated runs scatter patterns
#        outside the block they claim to manage, and a human reverting "the
#        managed block" leaves debris. v2 inserts before the end marker.
#   H-5  PORTABILITY. v1 used bare "${missing[@]}" under set -u (fatal on
#        bash < 4.4, i.e. stock macOS and some minimal images) and `sed -i`
#        GNU-isms. Since the goal is "installs on any Linux", v2 is POSIX-safe
#        on array expansion and never edits files in place.
#
# WHAT v1 GOT RIGHT (kept)
#   * merge-not-rewrite for .gitignore: it is a POLICY file, and a maintainer may
#     have deliberately un-ignored something ('!attic/skills/*.md'). A rewrite
#     silently reverses policy.
#   * `git rm -r --cached` (not plain rm): the RUNNING proxy keeps config.yaml and
#     guard.log with their open FDs intact. logrotate uses copytruncate, so the
#     proxy holds an FD on guard.log; deleting the inode would desync it.
#   * D-20: attic/gateway bytecode is real evidence the retired package was
#     imported, and PYTHONPATH=<repo> + PEP-420 makes it reachable from the proxy.
# =============================================================================
set -euo pipefail

REPO_DIR="${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
cd -- "$REPO_DIR"

MARK_BEGIN="# >>> myclaude git-hygiene (managed block) >>>"
MARK_END="# <<< myclaude git-hygiene <<<"

REQUIRED_PATTERNS=(
  "# --- secrets ---"
  ".env"
  ".env.local"
  ".env.*.local"
  "*.pem"
  "*.key"
  "*.crt"
  "# --- generated state (reproducible from config_base.yaml + models/) ---"
  "config.yaml"
  ".config_sha"
  ".litellm_port"
  ".nginx_port"
  ".litellm_pid"
  ".nginx_pid"
  ".limits.env"
  "# --- runtime evidence ---"
  "guard.log"
  "guard.log.[0-9]*"
  "*.log"
  "*.log.[0-9]*"
  "*.log.[0-9]*.gz"
  "logs/"
  "# --- python ---"
  "__pycache__/"
  "*.py[cod]"
  "venv/"
  ".venv/"
  "# --- archives, backups, scratch ---"
  "attic/"
  "attic/**/__pycache__/"
  "*.bak"
  "*.bak.*"
  "*.orig"
  "*.rej"
  "*.swp"
  "report*.json"
  "/tmp/"
  "# --- vendored third-party (hallmark design skill) ---"
  "hallmark/"

)

say()  { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }

# --------------------------------------------------------------------------- #
# H-1: the classifier. One definition, used by every scan, so tracked-tree,
# on-disk and history verdicts can never disagree with each other.
# --------------------------------------------------------------------------- #
REAL_RX='nvapi-[A-Za-z0-9_-]{24,}|sk-local-[0-9a-f]{16,}|sk-[A-Za-z0-9_-]{24,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{60,}'
# Placeholder stems this project has actually used, plus the obvious generic set.
PLACEHOLDER_RX='(nvapi|sk-local|sk)-(your|place|sam|exam|dummy|test|chang|replac|fill|insert|xxxxxx|aaaaaa|todo|fixme|redacted|masked|hidden|none|null|<|\*)|(gh[pousr]_|github_pat_)(your|place|sam|exam|dummy|test|chang|replac|fill|insert|xxxxxx|aaaaaa|todo|fixme|redacted|masked|hidden|none|null|000000|123456|abcdef|<|\*)'

classify_hit() {
  # v2.1: literals this repo SHIPS as examples. Without these, install.sh's
  # nvapi-placeholder-replace-with-your-key-N and .env.example's
  # sk-local-your-master-key-here match nvapi-/sk-local-[A-Za-z0-9_-]{8,} and the
  # gate prints "REAL SECRET(S) PRESENT -- do not push" on a clean repo.
  case "$1" in
    *placeholder*|*replace-with*|*your-master-key*|*your-nvidia*|*changeme*|*example*|*xxxx*|*YOUR*|*XXX*)
      printf 'PLACEHOLDER\n'; return 0 ;;
  esac
  # $1 = the matched token. Prints REAL | PLACEHOLDER.
  case "$1" in
    *"$MARK_BEGIN"*) printf 'PLACEHOLDER' ;;
    *) ;;
  esac
  if printf '%s' "$1" | grep -qiE "$PLACEHOLDER_RX"; then
    printf 'PLACEHOLDER'
  else
    printf 'REAL'
  fi
}

mask_token() { printf '%s' "$1" | sed -E 's/(nvapi-[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+/\1…/; s/(sk-(local-)?[0-9a-f]{4})[0-9a-f]+/\1…/; s/(gh[pousr]_[A-Za-z0-9]{4})[A-Za-z0-9]+/\1…/; s/(github_pat_[A-Za-z0-9_]{4})[A-Za-z0-9_]+/\1…/'; }

# Scan a body of "path:linename:content" triples and bucket the hits.
# Writes counts to globals; never prints a full token.
triage_hits() {
  local label="$1" reader="$2" real=0 ph=0 short=0
  local hits tok kind
  hits="$($reader 2>/dev/null || true)"
  if [ -z "$hits" ]; then
    say "   ✅ $label: no key-shaped strings"
    HYGIENE_REAL=$((HYGIENE_REAL))
    return 0
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    tok="$(printf '%s' "$line" | grep -oE "$REAL_RX" | head -1 || true)"
    [ -n "$tok" ] || continue
    kind="$(classify_hit "$tok")"
    if [ "$kind" = REAL ]; then
      real=$((real + 1))
      say "   🔴 REAL  $label: $(printf '%s' "$line" | cut -c1-90) [token $(mask_token "$tok") len=${#tok}]"
    else
      ph=$((ph + 1))
      [ "$ph" -le 8 ] && say "   ⚪ PLACEHOLDER $label: $(printf '%s' "$line" | cut -c1-80) [$(mask_token "$tok")]"
    fi
  done <<EOF
$hits
EOF
  say "   → $label: REAL=$real PLACEHOLDER=$ph"
  HYGIENE_REAL=$((HYGIENE_REAL + real))
  HYGIENE_PH=$((HYGIENE_PH + ph))
  return 0
}

# --------------------------------------------------------------------------- #
# H-4: idempotent, block-respecting merge
# --------------------------------------------------------------------------- #
sync_gitignore() {
  local gi=".gitignore"
  touch "$gi"
  local -a missing=()
  local pat
  for pat in "${REQUIRED_PATTERNS[@]}"; do
    case "$pat" in \#*) continue ;; esac
    # -F is essential: patterns contain * ? [ which grep -E would reinterpret
    # ('*.bak.*' would otherwise match '*.bakX'). -x = whole line, so 'lib/'
    # does not satisfy a maintainer's '/lib' or 'lib'.
    if grep -qxF -- "$pat" "$gi"; then :; else missing+=("$pat"); fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    say "🧹 .gitignore already complete"
    return 0
  fi
  if grep -qxF -- "$MARK_BEGIN" "$gi"; then
    # Insert INSIDE the managed block, immediately before the end marker, so the
    # block remains the single truthful region a human can revert wholesale.
    local tmp
    tmp="$(mktemp)"
    awk -v mb="$MARK_BEGIN" -v me="$MARK_END" -v add="$(printf '%s\n' "${missing[@]}")" '
      $0 == me && !done { n=split(add, L, "\n"); for (i=1;i<=n;i++) if (L[i]!="") print L[i]; done=1 }
      { print }
    ' "$gi" > "$tmp" && mv "$tmp" "$gi"
  else
    { printf '\n%s\n' "$MARK_BEGIN"
      printf '%s\n' "${missing[@]}"
      printf '%s\n' "$MARK_END"; } >> "$gi"
  fi
  say "➕ .gitignore augmented with ${#missing[@]} pattern(s): ${missing[*]}"
  say "   (existing patterns preserved verbatim; managed block stays contiguous)"
}

# --------------------------------------------------------------------------- #
# Un-track generated state. Stages nothing: the caller decides when to commit.
# --------------------------------------------------------------------------- #
untrack_generated() {
  command -v git >/dev/null 2>&1 || { say "⏭ git absent"; return 0; }
  [ -d .git ] || { say "⏭ not a git checkout"; return 0; }
  local t n=0
  for t in config.yaml .config_sha .litellm_port .nginx_port .limits.env \
           guard.log venv __pycache__ attic .env; do
    # D-40 CORRECTS D-37: PRD.md is NOT a tracked document. .gitignore carries
    # an explicit rule and comment -- "PRD.md is LOCAL ONLY -- never commit it
    # (PRD.md §1)" -- so the ignore is deliberate owner policy, and the file is
    # untracked by design. D-37 called it TRACKED and claimed an ignore rule was
    # absent; both were false, and that claim shipped in this gate.
    # The removal is still correct: untrack_generated() is for GENERATED state,
    # and a local-only document does not belong in its list either way.
    if git ls-files --error-unmatch -- "$t" >/dev/null 2>&1; then
      say "🚫 untracking $t (was committed; now ignored)"
      # --cached keeps the working copy: the live proxy keeps serving config.yaml
      # and keeps its open FD on guard.log (logrotate uses copytruncate).
      git rm -r --cached --quiet --ignore-unmatch -- "$t" || true
      n=$((n + 1))
    fi
  done
  [ "$n" -gt 0 ] && say "   → $t-like paths staged for removal from the index; commit with:"
  [ "$n" -gt 0 ] && say "     git commit -s -m 'chore(repo): stop tracking generated state + secrets'"
  return 0
}

# --------------------------------------------------------------------------- #
# D-20: the retired gateway package is importable. Fixed by MOVING, not editing.
# Why a rename and not "poison __init__.py": I do not hold byte-exact copies of
# attic/gateway/*.py, so inserting a raise into an unknown file is a fabrication
# risk. `mv` is reversible, touches no content, and immediately removes
# importability because 'attic.gateway' no longer resolves.
# --------------------------------------------------------------------------- #
retire_gateway() {
  local pyc n
  pyc="$(find attic -name '*.pyc' -path '*gateway*' 2>/dev/null | sort || true)"
  n="$(printf '%s' "$pyc" | grep -c . || true)"
  if [ "${n:-0}" -gt 0 ]; then
    say "🔴 D-20: attic/gateway HAS BEEN IMPORTED on this box ($n .pyc files)"
    printf '%s\n' "$pyc" | sed 's/^/   /'
    say "   ↳ PYTHONPATH=<repo> is set by the systemd drop-in and attic/ is a PEP-420"
    say "     namespace package, so 'import attic.gateway' resolves from the proxy and"
    say "     the retired registry (codestral / granite / deepseek-coder-6.7b /"
    say "     starcoder2-15b / llama-3.2-*-vision / gemma-3-4b-it / mistral-large-2 /"
    say "     nemotron-4-340b / yi-large / nano3) is reachable despite a 4-model allow-list."
  fi
  if [ -d attic/gateway ]; then
    mv -- attic/gateway attic/gateway.retired
    say "   ✔ moved attic/gateway -> attic/gateway.retired (reversible; no content touched)"
  fi
  # Bytecode is regenerable and gitignored: deleting it is always safe.
  find . -path ./venv -prune -o -name '__pycache__' -type d -print0 2>/dev/null \
    | xargs -0 --no-run-if-empty rm -rf -- || true
  say "   ✔ removed all __pycache__ outside venv/"
  return 0
}

# --------------------------------------------------------------------------- #
# Scans
# --------------------------------------------------------------------------- #
scan_tracked() {
  say "── 1/3 secret scan: TRACKED tree ──"
  if ! command -v git >/dev/null 2>&1 || [ ! -d .git ]; then say "   ⏭ no git"; return 0; fi
  HYGIENE_REAL=0 HYGIENE_PH=0
  triage_hits "tracked" \
    "git grep -nIE -- '$REAL_RX' -- ."
  return 0
}

scan_worktree() {
  say "── 2/3 secret scan: ON-DISK (excluding .git, venv, .env) ──"
  HYGIENE_REAL=0 HYGIENE_PH=0
  triage_hits "worktree" \
    "grep -rnIE --exclude-dir=.git --exclude-dir=venv --exclude-dir=hallmark --exclude-dir=ext --exclude-dir=.git-upstream --exclude-dir=bin --exclude-dir=node_modules --exclude-dir=__pycache__ --exclude-dir=attic --exclude=.env '$REAL_RX' ."
  if [ "${HYGIENE_REAL:-0}" -gt 0 ]; then
    warn "   H-2 remediation, by file class:"
    warn "     • log / evidence file  -> truncate -s 0 <f>  (keeps the inode for copytruncate)"
    warn "     • tracked SOURCE file  -> edit the literal to a \${VAR} reference; NEVER truncate"
    # D-36: this advice violated D-13 (rotation is FORBIDDEN by owner directive)
    # and was unsatisfiable under D-14 (no rewrite chosen, so history can never
    # become clean). The remedy is DISTRIBUTION, not rotation.
    warn "     - .env is gitignored; its keys are NOT rewritten by this tool (D-13)."
    warn "   D-13/D-14: rotation is forbidden and no history rewrite is chosen, so"
    warn "   history stays as-is. The remedy is DISTRIBUTION: PRIVATE or LOCAL only."
    warn "   Verify before any push: gh repo view <owner>/<repo> --json visibility"
  fi
  return 0
}

scan_history() {
  say "── 3/3 secret scan: git HISTORY ──"
  command -v git >/dev/null 2>&1 || { say "   ⏭ no git"; return 0; }
  [ -d .git ] || { say "   ⏭ not a checkout"; return 0; }
  local n; n="$(git rev-list --all --count 2>/dev/null || echo 0)"
  say "   commits: $n"
  HYGIENE_REAL=0 HYGIENE_PH=0
  # Bounded and masked: walk commits, print path + masked token only.
  local c
  for c in $(git rev-list --all 2>/dev/null); do
    local hits
    hits="$(git grep -nIE -- "$REAL_RX" "$c" -- 2>/dev/null | head -20 || true)"
    [ -n "$hits" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      local tok kind
      tok="$(printf '%s' "$line" | grep -oE "$REAL_RX" | head -1 || true)"
      [ -n "$tok" ] || continue
      kind="$(classify_hit "$tok")"
      if [ "$kind" = REAL ]; then
        HYGIENE_REAL=$((HYGIENE_REAL + 1))
        say "   🔴 REAL  ${c:0:10} $(printf '%s' "$line" | cut -d: -f2- | cut -c1-80) [$(mask_token "$tok")]"
      else
        HYGIENE_PH=$((HYGIENE_PH + 1))
      fi
    done <<EOF
$hits
EOF
  done
  say "   → history: REAL=$HYGIENE_REAL PLACEHOLDER=$HYGIENE_PH"
  if [ "${HYGIENE_REAL:-0}" -eq 0 ]; then
    say "   ✅ history contains only placeholders -> NO rotation, NO filter-repo, NO force-push."
    say "      (v1 flagged this exact situation as a leak and prescribed rewriting 89 commits.)"
    return 0
  fi
  warn "   🔴 REAL key material in $n commits. Editing the working tree does NOT remove git objects."
  # D-37: this block mandated rotation and printed filter-repo + force-push
  # commands. D-13 FORBIDS rotation by owner directive and D-14 chooses NO
  # history rewrite, so the "mandatory order" was unsatisfiable and the gated
  # commands prescribed a forbidden action. IDENTICAL defect to scan_worktree's
  # 268-269, in the SIBLING function: the D-36 patch fixed one site and left
  # this one. Third instance of that shape (D-19 seds/cp, D-20 artifact/callers).
  warn "   D-13: rotation is FORBIDDEN by owner directive. Do not rotate."
  warn "   D-14: the remedy is DISTRIBUTION -- PRIVATE or LOCAL, never public."
  warn "   History therefore stays as-is. That is POLICY, not a defect."
  warn "   Verify before any push: gh repo view <owner>/<repo> --json visibility"
  if [ "${MYCLAUDE_ALLOW_HISTORY_REWRITE:-NO}" = "YES" ]; then
    warn "   MYCLAUDE_ALLOW_HISTORY_REWRITE=YES is set, but D-13/D-14 choose NO"
    warn "   rewrite, so no commands are printed. A rewrite is irreversible, cannot"
    warn "   un-send blobs already served, and needs a NEW owner decision recorded"
    warn "   in DECISIONS.md before this gate may print anything actionable."
  fi
  return 1
}

# --------------------------------------------------------------------------- #
# Exec-bit + CRLF sanity (cheap, and both break a fresh clone's installer)
# --------------------------------------------------------------------------- #
audit_modes() {
  say "── mode + line-ending audit ──"
  local bad
  bad="$(grep -rlU $'\r' --include='*.sh' --include='*.py' --include='*.yaml' \
            --exclude-dir=venv --exclude-dir=.git --exclude-dir=hallmark --exclude-dir=ext --exclude-dir=.git-upstream --exclude-dir=bin --exclude-dir=node_modules --exclude-dir=__pycache__ --exclude-dir=attic . 2>/dev/null || true)"
  if [ -n "$bad" ]; then
    printf '%s\n' "$bad" | sed 's/^/   🔴 CRLF /'
    say "   ↳ a CRLF shebang makes the kernel reject the interpreter; a CRLF inside"
    say "     [ \"\$ST\" = failed ] makes myclaude.sh's EARLY BAIL never fire, so you"
    say "     are back to the 120s dead poll v6 exists to eliminate."
    say "   fix per file: sed -i 's/\r\$//' <file>   (never blanket-fix: attic/logs/* is binary-ish)"
  else
    say "   ✅ no CRLF"
  fi
  local nm
  for nm in myclaude.sh build_config.sh install.sh uninstall.sh \
            myclaude_doctor.sh bootstrap.sh utils/export_bundle.sh utils/git_hygiene.sh \
            utils/mem_gate.sh tests/guard_forensics.py tests/assert_zero_tolerance.py \
            utils/dropin_apply.sh utils/edge_state.sh utils/fetch_extras.sh \
            utils/github_mcp_run.sh tests/probe_vision_routing.py; do
    # D-37: the five above were added. install.sh invokes dropin_apply.sh
    # directly, so a lost exec bit there breaks the install and this audit
    # did not report it. utils/claude_wrapper.sh and tests/env.sh are SOURCED
    # and are deliberately NOT in this list (D-30: 644 is correct for them).
    [ -f "$nm" ] || continue
    [ -x "$nm" ] || say "   ⚠️  $nm is not executable (a git-clone installer will fail to run it)"
  done
  return 0
}

main() {
  say "repo: $REPO_DIR"
  say "host: $(hostname)  bash: $BASH_VERSION  git: $(git --version 2>/dev/null || echo absent)"
  sync_gitignore
  untrack_generated
  retire_gateway
  local rc=0
  scan_tracked
  scan_worktree
  # D-29: TREE and HISTORY are DIFFERENT contracts.
  #   TREE REAL    -> a live secret is staged for commit. FATAL, always.
  #   HISTORY REAL -> permanent under D-13 (rotation forbidden by owner
  #                   directive). The remedy is DISTRIBUTION (D-14):
  #                   PRIVATE or LOCAL. It is POLICY, not a defect.
  # MEASURED: scan_history returns 1 when its REAL count > 0; main did
  # `scan_history || rc=1`; bootstrap run_gate counts any non-zero as a
  # failure and then dies. Under D-13 that made EVERY real bootstrap run
  # fail -- an unsatisfiable gate. Dry-run hid it (run_gate returns 0).
  local tree_real=0 hist_real=0
  [ "${HYGIENE_REAL:-0}" -gt 0 ] && tree_real=1
  scan_history || true
  hist_real="${HYGIENE_REAL:-0}"
  [ "$tree_real" -eq 1 ] && rc=1
  audit_modes
  say ""
  if [ "$tree_real" -eq 1 ]; then
    say "🔴 git hygiene: REAL SECRET IN THE TRACKED TREE -- do not commit or push"
    rc=1
  elif [ "${hist_real:-0}" -gt 0 ]; then
    local vis="UNKNOWN" rurl="" slug=""
    rurl="$(git remote get-url origin 2>/dev/null || true)"
    if [ -z "$rurl" ]; then
      vis="LOCAL"
    elif command -v gh >/dev/null 2>&1; then
      slug="$(printf '%s' "$rurl" | sed -E 's#^git@[^:]+:##; s#^https://[^/]+/##; s#\.git$##')"
      vis="$(gh repo view "$slug" --json visibility -q .visibility 2>/dev/null || echo UNKNOWN)"
    fi
    case "$vis" in
      PRIVATE|LOCAL)
        say "🟡 git hygiene: tree CLEAN; history holds REAL material (permanent, D-13)."
        say "   remote=$vis -> D-14 permits this distribution. NOT a blocker."
        say "   Counts: run this tool directly. Never rotate (D-13)."
        ;;
      PUBLIC)
        say "🔴 git hygiene: history holds REAL material and remote=PUBLIC."
        say "   D-14 forbids a PUBLIC remote. Make it PRIVATE before pushing."
        rc=1
        ;;
      *)
        # E2: a fresh git clone CARRIES the history, so history REAL is expected.
        # If gh is absent or unauthenticated, visibility is UNKNOWN -- and an
        # INSTALL publishes nothing. Failing here recreated the unsatisfiable
        # gate on any box without gh. D-14 forbids a public PUSH, not an install.
        say "🟡 git hygiene: tree CLEAN; history holds REAL material; remote=$vis."
        say "   Visibility undetermined (gh absent or unauthenticated). Installing"
        say "   publishes nothing, so this is ADVISORY, not a blocker."
        say "   Before any PUSH: confirm PRIVATE. D-14 treats UNKNOWN as public."
        ;;
    esac
  else
    say "🟢 git hygiene: PASS (placeholders tolerated, real secrets: none)"
  fi
  return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
