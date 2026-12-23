#!/usr/bin/env bash
# =============================================================================
# utils/ship.sh -- ONE command: verify -> stage -> commit -> push. No manual git.
#
# WHY THIS FILE EXISTS
#   Every gate lesson in DECISIONS.md was learned by a commit block that got one
#   detail wrong: a fused subject, an unquoted heredoc that EXECUTED backticks
#   from prose, `git add -A` sweeping in sandbox artifacts, a push that ran after
#   a failed commit and printed success, an expected count derived from belief
#   instead of measurement. Re-typing that block each turn re-invites all of them.
#   This encodes the lessons once.
#
# HARD RULES, each earned by a measurement in this repo
#   * identity must be Siddhant Kumar <stjl093@gmail.com>   (owner directive)
#   * remote must be the canonical PRIVATE SSH URL          (D-14)
#   * utils/verify.sh must exit 0 first                     (behaviour, not text)
#   * stage TRACKED modifications only, plus paths named with --add
#     -- never `git add -A`, which once staged sandbox artifacts
#   * refuse if any staged path matches the forbidden set
#   * subject, BLANK LINE, body -- git otherwise fuses them into one paragraph
#   * body arrives via a file, never an unquoted heredoc
#   * push ONLY inside the commit's success branch
#   * a clean tree with nothing unpushed is a NO-OP, not a success
#
# USAGE
#   myclaude ship -m "subject" [--body-file F] [--add PATH]...
#   myclaude ship --dry-run -m "subject"      # show the plan, write nothing
#
# EXIT CODES  0 shipped or honest no-op   1 refused/failed   2 usage
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
cd "$REPO" || exit 2

SUBJ=""; BODYF=""; DRY=0; ADDS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -m)
      # D-106: shift 2 with one positional left does NOT shift, so a missing
      # value spun this loop forever. Measured: `ship.sh --add` -> TIMEOUT.
      [ "$#" -ge 2 ] || { printf 'ship: -m needs a SUBJECT\n' >&2; exit 2; }
      SUBJ="$2"; shift 2 ;;
    --body-file)
      [ "$#" -ge 2 ] || { printf 'ship: --body-file needs a PATH\n' >&2; exit 2; }
      case "$2" in --*) printf 'ship: --body-file needs a PATH, got %s\n' "$2" >&2; exit 2 ;; esac
      BODYF="$2"; shift 2 ;;
    --add)
      [ "$#" -ge 2 ] || { printf 'ship: --add needs a PATH\n' >&2; exit 2; }
      case "$2" in --*) printf 'ship: --add needs a PATH, got %s\n' "$2" >&2; exit 2 ;; esac
      ADDS+=("$2"); shift 2 ;;
    --dry-run)   DRY=1; shift ;;
    --no-verify) printf 'ship: REFUSE --no-verify was removed. It skipped the\n' >&2
                 printf '      behavioural gate this tool exists to enforce. If verify\n' >&2
                 printf '      reports UNKNOWN, run: sudo -v   then re-run ship.\n' >&2
                 exit 2 ;;
    -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
    *) printf 'ship: unknown arg: %s\n' "$1" >&2; exit 2 ;;
  esac
done
[ -n "$SUBJ" ] || { printf 'ship: -m "subject" is required\n' >&2; exit 2; }
case "$SUBJ" in *$'\n'*) printf 'ship: subject must be one line\n' >&2; exit 2 ;; esac

GIT="$(type -P git)" || { printf 'ship: git absent\n' >&2; exit 1; }
# D-201: a REFUSAL after staging left the operator index modified. MEASURED from
# a CLEAN index: 0 staged -> 4 staged after "REFUSE --add path does not exist".
# D-106 fixed this for the DRY path only. One helper now serves BOTH callers, so
# the unstage logic has one writer and a refusal leaves the index as it found it.
_PRE=""; _STAGED=0
_unstage_ours() {
  [ "$_STAGED" = 1 ] || return 0
  while IFS= read -r _p; do
    [ -n "$_p" ] || continue
    printf '%s\n' "$_PRE" | grep -qxF -- "$_p" && continue
    "$GIT" reset -q HEAD -- "$_p" >/dev/null 2>&1 || true
  done < <("$GIT" diff --cached --name-only)
}
die() { _unstage_ours; printf 'ship: REFUSE %s\n' "$*" >&2; exit 1; }

printf '== identity and remote ==\n'
[ "$("$GIT" config user.name)"  = "Siddhant Kumar" ]     || die "user.name is not Siddhant Kumar"
[ "$("$GIT" config user.email)" = "stjl093@gmail.com" ]  || die "user.email is not stjl093@gmail.com"
[ "$("$GIT" rev-parse --abbrev-ref HEAD)" = "master" ]   || die "not on master"
[ "$("$GIT" remote get-url origin)" = "git@github.com:sid200ok/myclaude.git" ] || die "remote is not the canonical PRIVATE URL"
printf '   OK identity + remote + branch\n'

DIRTY="$("$GIT" status --porcelain | grep -c '^ M\|^M\|^A\|^D\|^R' || true)"
UNP="$("$GIT" rev-list --count origin/master..HEAD 2>/dev/null || echo 0)"
UNTR="$("$GIT" ls-files --others --exclude-standard | grep -c . || true)"
printf '   tracked-modified=%s unpushed=%s untracked=%s\n' "${DIRTY:-0}" "$UNP" "${UNTR:-0}"
# D-201: the NO-OP test ignored the --add set. DIRTY counts TRACKED modifications
# only, so a declared UNTRACKED path was invisible here and ship exited 0 having
# written nothing. MEASURED: --add githooks/pre-commit -> "ALREADY SHIPPED -- NO-OP".
# A new-file-only commit could never be shipped by the tool that exists to ship.
_addnew=0
if [ "${#ADDS[@]}" -gt 0 ]; then
  while IFS= read -r _u; do
    [ -n "$_u" ] || continue
    for _a in "${ADDS[@]}"; do [ "$_u" = "$_a" ] && _addnew=$((_addnew+1)); done
  done < <("$GIT" ls-files --others --exclude-standard)
fi
printf '   declared-adds=%s untracked-declared=%s\n' "${#ADDS[@]}" "$_addnew"
if [ "${DIRTY:-0}" -eq 0 ] && [ "$UNP" -eq 0 ] && [ "$_addnew" -eq 0 ]; then
  printf 'ship: ALREADY SHIPPED -- NO-OP. Nothing was written.\n'; exit 0
fi
# D-104: this gate ran BEFORE --add was applied, so ship refused the very
# files it had been told to add. MEASURED: --add utils/verify.sh --add
# utils/ship.sh still produced "REFUSE 2 untracked path(s); name them with
# --add" -- the remedy it printed was already satisfied. Subtract the --add
# set FIRST. Do NOT simply delete the gate: `git add -u` alone stages ONLY
# tracked files (proven), so myclaude.sh would ship while the two tools it
# execs stayed untracked -- a launcher pointing at absent files in a clone.
_left=""
while IFS= read -r _u; do
  [ -n "$_u" ] || continue
  _named=0
  if [ "${#ADDS[@]}" -gt 0 ]; then
    for _a in "${ADDS[@]}"; do [ "$_u" = "$_a" ] && _named=1; done
  fi
  [ "$_named" -eq 0 ] && _left="${_left}${_u} "
done < <("$GIT" ls-files --others --exclude-standard)
[ -z "$_left" ] || die "untracked and NOT named with --add: $_left"
printf '   OK untracked accounted for (%s named with --add)\n' "${#ADDS[@]}"

printf '== verify (behavioural gate, always) ==\n'
# D-105: forward the declared set. verify.sh carries its OWN untracked
# assertion and runs BEFORE staging, so without this the two gates disagree:
# ship accepted --add, verify then failed on the same two paths. One policy,
# declared once by the caller and enforced by the gate.
# D-108: a COMMIT needs neither root nor an installed launcher. Without this,
# a cold sudo cache (rc=3) or a fresh clone blocked every commit and the agent
# handed the owner "sudo -v" to paste -- the exact hand-off ship exists to end.
# Every tree-level and behavioural check still runs and still blocks on FAIL.
VARGS=(--quiet --for-commit)
if [ "${#ADDS[@]}" -gt 0 ]; then
  for p in "${ADDS[@]}"; do VARGS+=(--allow-untracked "$p"); done
fi
bash utils/verify.sh "${VARGS[@]}"; VRC=$?
[ "$VRC" -eq 0 ] || die "verify rc=$VRC (0 required; 3 means UNKNOWN, not clean -- run: sudo -v)"
printf '   OK verify\n' 

# D-106: --dry-run ended with `git reset`, which resets the WHOLE index to
# HEAD. MEASURED on a scratch repo: a.txt staged by the operator before the
# run, EMPTY after. A dry run must not destroy state it did not create.
_PRE="$("$GIT" diff --cached --name-only)"
printf '== stage ==\n' 
"$GIT" add -u || die "git add -u failed"
_STAGED=1
# ${#ADDS[@]} is safe for an empty array under `set -u`; ${ADDS[@]} is not on
# bash < 4.4. Guard by count, never by expansion.
if [ "${#ADDS[@]}" -gt 0 ]; then
  for p in "${ADDS[@]}"; do
    [ -e "$p" ] || die "--add path does not exist: $p"
    "$GIT" add -- "$p" || die "git add -- $p failed"
  done
fi
N="$("$GIT" diff --cached --name-only | grep -c . || true)"
[ "${N:-0}" -gt 0 ] || die "nothing staged"
for pat in '(^|/)\.env$' '\.bak' '^ext/' '^hallmark/' '^attic/' '^paperclip/' '^vendor/' '(^|/)\.idea' '(^|/)\.vscode' '\.tmp$' '^\.bash' '^\.gitconfig$' '^\.mcp\.json$'; do
  C="$("$GIT" diff --cached --name-only | grep -cE "$pat" || true)"
  [ "${C:-0}" -eq 0 ] || die "staged path matches forbidden pattern: $pat"
done
"$GIT" diff --cached --name-only | sed 's/^/   /'
printf '   OK %s path(s) staged, forbidden set empty\n' "$N"

if [ "$DRY" -eq 1 ]; then
  printf 'ship: DRY RUN -- nothing committed, nothing pushed.\n'
  # Unstage ONLY what THIS run added. Proven: the operator's pre-staged file
  # stays staged, a newly added file returns to untracked, and the file itself
  # is preserved on disk.
  _unstage_ours
  exit 0
fi

printf '== commit ==\n'
if [ -n "$BODYF" ]; then
  [ -f "$BODYF" ] || die "body file not found: $BODYF"
  { printf '%s\n\n' "$SUBJ"; cat "$BODYF"; } | "$GIT" commit -s -F - || die "commit failed -- NOT pushing"
else
  printf '%s\n' "$SUBJ" | "$GIT" commit -s -F - || die "commit failed -- NOT pushing"
fi
printf '   OK commit\n'
printf '== push ==\n'
"$GIT" push origin master || die "push failed"
printf '   unpushed=%s (want 0)\n' "$("$GIT" rev-list --count origin/master..HEAD)"
printf 'SHIP=OK\n'
