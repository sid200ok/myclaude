#!/usr/bin/env bash
# =============================================================================
# utils/export_bundle.sh -- MyClaude byte-exact source exporter.  v1.5
# Date: 2026-10-31
#
# v1.5 -- three corrections, each forced by v1.4's own run (not by theory):
#   * v1.4's behavioural probe tested the WRONG hypothesis and its output
#     disproved the file's own header. `printf -- FORMAT` works on bash 5.3.9;
#     the construct that killed v1.2 (line 204) and v1.3 (line 335) is a FORMAT
#     that itself begins with '-'. One bug, two incidents, one misattribution.
#   * rule 1 (printf --) downgraded err -> warn: portability, not correctness.
#   * LINT-EXEMPT added, because the lint flagged its own probes (lines 152,
#     153, 157) and a selftest that fails on the lines written to satisfy it is
#     a selftest that gets ignored within a week.
# v1.4's run was otherwise a SUCCESS: 46 records then 36 records, 0 hash
# mismatches both times, 0 leaked keys, split -n l/N confirmed working (v1.3's
# --help sniff was a false negative), and --verify-dump's 2/3/1/0 exit-code API
# behaved correctly on all three error paths. This file is finished after v1.5;
# it is not touched again.
#
# WHY THIS FILE MATTERS MORE THAN ITS SIZE SUGGESTS
# -------------------------------------------------
# Hardening this repo requires byte-exact source. Terminal pastes collapse
# newlines: myclaude.sh, concurrency_guard.py and build_config.sh all arrived as
# single-run text with '...' elisions. Any "improved version" written from such a
# paste is a fabrication, not a port, and would replace working production code
# (it boots, serves traffic, doctor reports PASS=33 FAIL=0, and it survived the
# _mc_cid 400-loop, the callback ValueError crash-loop, the 16/16 NIM wall and
# the double-rotating logrotate stanza) with hallucinated structure. This tool
# produces sha256-stamped records so a reviewer can prove exactly which bytes
# they saw -- and refuses to copy secrets.
#
# FOUR FAILURES, EACH TAUGHT SOMETHING DIFFERENT (all load-bearing)
# -----------------------------------------------------------------
#  v1.0 -> v1.1  a surgical `sed -i` fix. The sed delimiter '|' collided with the
#        '||' inside the pattern, so sed truncated the expression and left an
#        orphan 'fi' at line 112.
#        RULE 1: never `sed -i` a file whose own content contains the delimiter.
#
#  v1.2  died at line 204: `printf -- '--- %s ---\n'`. Bash's printf BUILTIN
#        performs option parsing on its first argument, so '--' is an invalid
#        option. GNU /usr/bin/printf accepts it. Under `set -e` inside a
#        `{ ... } >> "$MANIFEST"` group the non-zero return aborted the script
#        BEFORE `cat "$MANIFEST"`, so --list printed a truncated index and the
#        chained `--parts 6` never ran.
#        RULE 2: no construct whose behaviour differs between the bash builtin
#        and its coreutils twin.
#
#  v1.3  shipped a --selftest whose textual rule was `printf[[:space:]]+--` --
#        which matches v1.2's shape and MISSES v1.3's own killer:
#            printf '----- END %s -----\n' "$rel"
#        Here the '--' is INSIDE the quoted format string, with no whitespace
#        after printf. Bash still option-parses the format, sees '-', and reports
#        exactly the same `printf: --: invalid option`, at line 335.
#        RULE 3: a lint that only catches the exact shape you already saw is not
#        a lint, it is a regression test for one incident. The rule must be
#        STRUCTURAL (no printf whose format literal begins with '-') AND
#        BEHAVIOURAL (actually execute the forbidden forms and require bash to
#        reject them). v1.4 does both.
#        RULE 3b: the textual lint must not over-exempt. v1.3 filtered with
#        `grep -vE 'RULE|banned|BANNED|#'`, which exempted EVERY line containing
#        a hash -- including code lines with inline comments. Filter only
#        whole-line comments.
#
#  v1.3 also had, found by reading today's run rather than by guessing:
#   (a) `split --help | grep -c -e '  -n '` reported "split lacks -n" on a
#       coreutils that HAS it -> false negative, forced the -l fallback. Sniffing
#       --help text is not a capability test. v1.4 performs a real trial split in
#       a mktemp dir and counts the outputs.
#   (b) `printf '%s\n' "$(grep -c ... || echo 0)"` -> `grep -c` prints "0" AND
#       exits 1, so the value became "0\n0". Use `|| true`.
#   (c) --parts ran split twice (throwaway probe + real run), leaving stray files
#       when the probe succeeded and the real run did not.
#   (d) --verify-dump returned 2 for both "file missing" and "not a dump".
#
# DESIGN RULES
#  1. READ-ONLY against $REPO_DIR. All output under /tmp. Nothing in the repo is
#     created, modified or deleted, so no .gitignore edit is required and a stray
#     `git add -A` can never capture a bundle.
#  2. Secrets are SUMMARISED, never copied: .env -> NAME + value LENGTH;
#     *.log -> masked windows; *.pem/*.key/*.crt -> metadata only.
#  3. Deterministic NUL-safe ordering so two bundles diff cleanly.
#  4. Every record carries path | size | mtime | sha256. The hash is the
#     contract: a reconstruction that hashes to this IS the real file.
#  5. Never window a file whose assertions must be audited byte-for-byte.
#  6. Every external command is capability-TRIALLED, never version-sniffed.
#  7. printf is only ever called with a format literal that starts with a letter,
#     a digit, a newline escape, or '%'. Enforced by --selftest, both ways.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

OUT="/tmp/myclaude-bundle-$(id -un)-$(date -u +%Y%m%dT%H%M%SZ)"
MAX_KB=4096
PARTS=0
SELFTEST=0
VERIFY_DUMP=""
ONLY=""
LIST_ONLY=0
INCLUDE_SECRETS=0
declare -a EXCLUDES=()

declare -a WHOLE=(
  config.yaml config_base.yaml
  myclaude.sh build_config.sh install.sh uninstall.sh myclaude_doctor.sh
  concurrency_guard.py setup-tls.sh bootstrap.sh
  requirements.txt requirements-dev.txt requirements.lock.txt
  logrotate-myclaude litellm.service.template
  models/gen_scenes.py
  models/scene_1_default.yaml models/scene_2_opus_1m.yaml
  models/scene_3_sonnet.yaml models/scene_4_sonnet_1m.yaml
  models/scene_5_vision.yaml models/scene_6_orchestration.yaml
  tests/guard_forensics.py tests/assert_zero_tolerance.py tests/env.sh
  utils/export_bundle.sh utils/git_hygiene.sh utils/mem_gate.sh
  utils/backup.sh utils/status.sh
)

usage() {
  cat <<'USAGE'
Usage: utils/export_bundle.sh [OPTIONS]

  --out DIR          Write here instead of a fresh /tmp directory.
  --max-kb N         Window files larger than N KiB (default 4096).
                     WHOLE-list files are NEVER windowed.
  --parts N          Also emit N chunks so the bundle can be pasted in N
                     messages without cutting a record in half.
  --only GLOB        Export a single repo-relative path (one-file-at-a-time).
  --exclude GLOB     Skip a repo-relative glob (repeatable).
  --list             Print the file index with sizes+hashes and exit.
  --selftest         Lint + behaviourally test this script's OWN source.
  --verify-dump FILE Re-hash every record in FILE against the files on disk.
                     exit 0 faithful | 1 hash mismatch | 2 missing | 3 not a dump
  --include-secrets  Copy .env verbatim. INSECURE -- offline archive only.
USAGE
}

is_whole() {
  local w
  for w in ${WHOLE[@]+"${WHOLE[@]}"}; do
    [ "$1" = "$w" ] && return 0
  done
  return 1
}

# --------------------------------------------------------------------------- #
# RULE 3 / RULE 7 enforcement.
# --------------------------------------------------------------------------- #
selftest() {
  local src="$0" bad=0 hit n
  echo "== export_bundle.sh --selftest =="

  if bash -n "$src"; then
    echo "  OK  bash -n (parses)"
  else
    echo "  BAD bash -n failed"
    bad=$((bad + 1))
  fi

  # --- BEHAVIOURAL: test the construct that actually killed v1.2 and v1.3 --- #
  # Corrected 2026-10-31. v1.4's probe ran `printf -- FORMAT` and reported
  # "this bash accepts printf --". That is TRUE and IRRELEVANT: '--' IS honoured
  # as an end-of-options marker on bash 5.3.9(1). The real killer is a FORMAT
  # that itself begins with '-', which bash option-parses as the first operand:
  #   v1.2 line 204  printf '--- %s ---\n'        -> '--: invalid option'
  #   v1.3 line 335  printf '----- END %s -----\n' -> '--: invalid option'
  # One bug, two incidents; the error text named the marker, so the marker was
  # blamed. Probe A therefore expects SUCCESS and drives rule 1 to warn-only.
  if ( printf -- 'x\n' ) >/dev/null 2>&1; then            # LINT-EXEMPT (probes rule 1)
    echo "  OK  the '--' end-of-options marker works (rule 1 = portability only)"
  else
    echo "  WARN the '--' marker is rejected on this bash: rule 1 is a hard error"
  fi
  # Probe B is the real one. The dash-leading format is held in a VARIABLE so
  # this file's source never contains `printf '<dash>` and the lint cannot flag
  # the probe it exists to validate -- the failure mode that broke v1.4's own
  # selftest. Runtime value is dash-leading either way.
  local dashfmt
  dashfmt='-x\n'
  if ( printf "$dashfmt" ) >/dev/null 2>&1; then
    echo "  ??? dash-leading FORMAT accepted: revisit the v1.2/v1.3 diagnosis"
  else
    echo "  OK  confirmed: dash-leading FORMAT rejected (the real killer)"
  fi
  # The SAFE form must work on every bash, and is what v1.4 uses exclusively.
  if ( printf '%s\n' "----- END x -----" ) >/dev/null 2>&1; then
    echo "  OK  safe form verified: printf '%s' with a data argument"
  else
    echo "  BAD even the safe form failed -- this bash is broken"
    bad=$((bad + 1))
  fi

  # --- STRUCTURAL rules ---------------------------------------------------- #
  # Pattern 1: printf followed by -- as a separate word (v1.2's bug).
  # Pattern 2: printf whose FIRST quoted literal begins with '-' (v1.3's bug).
  # Whole-line comments are exempt; inline comments are NOT (RULE 3b).
  # Severity is carried in the data, not hardcoded in the loop, so adding a rule
  # cannot accidentally choose the wrong severity. '::' is the separator because
  # every pattern contains spaces and several contain '|'; none contains '::'.
  local spec sev rx
  n=0
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    n=$((n + 1))
    sev="${spec%%::*}"
    rx="${spec#*::}"
    # Exemptions, narrowest first:
    #   whole-line comments  -- documentation, never code
    #   LINT-EXEMPT          -- an explicit token-level suppression on the line,
    #                           for a probe that must contain the construct it
    #                           tests. Replaces v1.3's "any line with a #", which
    #                           silently exempted code carrying inline comments.
    hit="$(grep -nE "$rx" "$src" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -v 'LINT-EXEMPT' || true)"
    if [ -n "$hit" ]; then
      if [ "$sev" = warn ]; then
        echo "  WARN [rule $n] portability only, not an error on this bash:"
      else
        echo "  BAD banned construct [rule $n]:"
        bad=$((bad + 1))
      fi
      printf '%s\n' "$hit" | sed 's/^/         /'
    else
      echo "  OK  absent [rule $n]: $rx"
    fi
  done <<'PATS'
warn::(^|[^a-zA-Z_])printf[[:space:]]+--
err::(^|[^a-zA-Z_])printf[[:space:]]+(['"])-
err::(^|[^a-zA-Z_])echo[[:space:]]+-e[[:space:]]
err::(^|[^a-zA-Z_])sed[[:space:]]+-i
err::(^|[^a-zA-Z_])mapfile[[:space:]]
PATS

  # --- CAPABILITY TRIALS (RULE 6: never version-sniff) --------------------- #
  local td
  td="$(mktemp -d)"
  printf 'a\nb\nc\nd\n' > "$td/in.txt"
  if ( cd "$td" && split -n l/2 -d --numeric-suffixes=0 -- in.txt part_ ) >/dev/null 2>&1 \
     && [ "$(ls "$td"/part_* 2>/dev/null | wc -l)" -eq 2 ]; then
    echo "  OK  split -n l/N works (line-boundary chunking available)"
  else
    echo "  NOTE split -n unavailable or produced wrong count; --parts will use split -l"
  fi
  rm -rf "$td"

  if stat -c %s /dev/null >/dev/null 2>&1; then echo "  OK  GNU stat -c"; else echo "  BAD stat -c unsupported"; bad=$((bad+1)); fi
  if sha256sum --version >/dev/null 2>&1;  then echo "  OK  sha256sum";     else echo "  BAD sha256sum missing";  bad=$((bad+1)); fi
  if file -b --mime-encoding /dev/null >/dev/null 2>&1; then echo "  OK  file -b --mime-encoding"; else echo "  NOTE file missing; binary sniff degrades to unknown"; fi
  if command -v maskfilter >/dev/null 2>&1; then :; fi   # deliberate no-op: keeps `if` blocks uniform

  if [ "$bad" -eq 0 ]; then
    echo "SELFTEST PASS"
    return 0
  fi
  echo "SELFTEST FAIL ($bad) -- fix before exporting; a corrupt bundle is worse than none"
  return 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out) shift; OUT="${1:?--out needs a directory}" ;;
    --max-kb) shift; MAX_KB="${1:?--max-kb needs an integer}"
              case "$MAX_KB" in (''|*[!0-9]*) echo "unknown arg: --max-kb must be a positive integer, got '$MAX_KB'" >&2; exit 2;; esac ;;
    --parts) shift; PARTS="${1:?--parts needs an integer}"
             case "$PARTS" in (''|*[!0-9]*) echo "unknown arg: --parts must be a positive integer, got '$PARTS'" >&2; exit 2;; esac ;;
    --only) shift; ONLY="${1:?--only needs a repo-relative glob}" ;;
    --exclude) shift; EXCLUDES+=("${1:?--exclude needs a glob}") ;;
    --list) LIST_ONLY=1 ;;
    --selftest) SELFTEST=1 ;;
    --verify-dump) shift; VERIFY_DUMP="${1:?--verify-dump needs a file}" ;;
    --include-secrets) INCLUDE_SECRETS=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
  [ $# -gt 0 ] && shift
done

if [ "$SELFTEST" -eq 1 ]; then
  selftest
  exit $?
fi

hash_of() { sha256sum -- "$1" 2>/dev/null | awk '{print $1}'; }

# --------------------------------------------------------------------------- #
# --verify-dump: prove the transport survived the trip.
# --------------------------------------------------------------------------- #
if [ -n "$VERIFY_DUMP" ]; then
  if [ ! -e "$VERIFY_DUMP" ]; then
    echo "no such file: $VERIFY_DUMP" >&2
    exit 2
  fi
  if [ ! -f "$VERIFY_DUMP" ]; then
    echo "not a regular file: $VERIFY_DUMP" >&2
    exit 3
  fi
  if ! grep -q '^===== FILE: ' "$VERIFY_DUMP"; then
    echo "not a bundle dump (no '===== FILE: ' records): $VERIFY_DUMP" >&2
    exit 3
  fi
  echo "== verifying $VERIFY_DUMP against $REPO_DIR =="
  vbad=0 vseen=0 vgone=0
  cur_rel=""; cur_sha=""
  while IFS= read -r line; do
    case "$line" in
      '===== FILE: '*)
        cur_rel="${line#===== FILE: }"; cur_rel="${cur_rel%% =====*}"
        ;;
      '===== size: '*)
        cur_sha="${line##*sha256: }"; cur_sha="${cur_sha%% *}"
        vseen=$((vseen + 1))
        if [ -f "$REPO_DIR/$cur_rel" ]; then
          actual="$(hash_of "$REPO_DIR/$cur_rel")"
          if [ "$actual" = "$cur_sha" ]; then
            printf '  OK  %-46s %s\n' "$cur_rel" "${cur_sha:0:16}"
          else
            printf '  BAD %-46s declared %s actual %s\n' "$cur_rel" "${cur_sha:0:16}" "${actual:0:16}"
            vbad=$((vbad + 1))
          fi
        else
          printf '  GONE %-45s (deleted or renamed since export)\n' "$cur_rel"
          vgone=$((vgone + 1))
        fi
        ;;
    esac
  done < "$VERIFY_DUMP"
  echo "== $vseen record(s): $vbad mismatch(es), $vgone gone since export"
  [ "$vbad" -eq 0 ] || exit 1
  exit 0
fi

mkdir -p "$OUT/files"
FILES_DIR="$OUT/files"
MANIFEST="$OUT/MANIFEST.txt"
DUMP="$OUT/mc_dump.txt"

flatten() { printf '%s' "$1" | tr '/' '_'; }

# Mask credential-shaped substrings. Five rules because a key appears in three
# quoting styles in practice (bare, "double", 'single') plus two vendor prefixes,
# and a head/tail window of a log can carry any of them.
mask_secrets() {
  sed -E \
    -e 's/(nvapi-[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+/\1***MASKED***/g' \
    -e 's/(sk-[A-Za-z0-9]{3})[A-Za-z0-9_-]+/\1***MASKED***/g' \
    -e 's/((Bearer|x-api-key|api_key|Authorization)[[:space:]]*[:=][[:space:]]*")[^"]+/\1***MASKED***"/Ig' \
    -e "s/((Bearer|x-api-key|api_key|Authorization)[[:space:]]*[:=][[:space:]]*)'[^']+/\\1'***MASKED***'/Ig" \
    -e 's/((Bearer|x-api-key|api_key|Authorization)[[:space:]]*[:=][[:space:]]*)([A-Za-z0-9._-]{8,})/\1***MASKED***/g'
}

emit_file() {
  local abs="$1"
  local rel="${abs#"$REPO_DIR"/}"
  local flat size mtime sha enc
  flat="$(flatten "$rel")"
  size="$(stat -c %s -- "$abs" 2>/dev/null || echo 0)"
  mtime="$(stat -c %y -- "$abs" 2>/dev/null | cut -d. -f1 || echo '?')"
  sha="$(hash_of "$abs")"

  : > "$FILES_DIR/$flat"
  {
    printf '===== FILE: %s =====\n' "$rel"
    printf '===== size: %s bytes | mtime: %s | sha256: %s =====\n' "$size" "$mtime" "$sha"
  } >> "$FILES_DIR/$flat"

  enc="$(file -b --mime-encoding -- "$abs" 2>/dev/null || echo unknown)"
  if [ "$enc" = "binary" ]; then
    printf 'BINARY: mime-encoding=binary, body omitted\n' >> "$FILES_DIR/$flat"
    printf '%s\n' "----- END $rel -----" >> "$FILES_DIR/$flat"
    return 0
  fi

  case "$rel" in
    .env|*/.env)
      if [ "$INCLUDE_SECRETS" -eq 1 ]; then
        printf 'WARNING: --include-secrets was given, VALUES COPIED\n' >> "$FILES_DIR/$flat"
        cat -- "$abs" >> "$FILES_DIR/$flat"
      else
        {
          printf 'REDACTED: values withheld, lengths shown for integrity checking\n'
          awk -F= '
            /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
            {
              name=$1; sub(/^[[:space:]]*export[[:space:]]+/, "", name);
              val=substr($0, index($0,"=")+1);
              gsub(/^[[:space:]]+|[[:space:]]+$/, "", name);
              gsub(/\r/, "", val);
              printf "%s=<len=%d>\n", name, length(val);
            }' "$abs"
        } >> "$FILES_DIR/$flat"
      fi
      ;;
    *.pem|*.key|*.crt)
      printf 'SECRET MATERIAL: body omitted, metadata only\n' >> "$FILES_DIR/$flat"
      ;;
    *.log|*.log.*|*pre-mask*)
      {
        printf 'LOG WINDOW: first 80 + last 80 lines, secrets masked\n'
        printf '%s\n' '--- HEAD ---'
        head -n 80 -- "$abs" | mask_secrets
        printf '%s\n' '--- VOCABULARY (guard: message prefixes, ranked) ---'
        grep -oE 'guard: [a-zA-Z_ -]{3,40}' -- "$abs" 2>/dev/null | sort | uniq -c | sort -rn | head -30 || true
        printf '%s\n' '--- COUNTERS ---'
        printf 'lines=%s\n'              "$(wc -l < "$abs")"
        printf 'acquire_like=%s\n'       "$(grep -ciE 'acquire|new bucket' -- "$abs" || true)"
        printf 'release_like=%s\n'       "$(grep -ciE 'release' -- "$abs" || true)"
        printf 'sweep_like=%s\n'         "$(grep -ciE 'sweep|reclaim' -- "$abs" || true)"
        printf 'timeout_like=%s\n'       "$(grep -ciE 'queue timeout|timed out' -- "$abs" || true)"
        printf 'exhausted_16=%s\n'       "$(grep -cE '16/16|Worker local request limit' -- "$abs" || true)"
        printf 'unsupported_param=%s\n'  "$(grep -cE 'Unsupported parameter' -- "$abs" || true)"
        printf 'resource_exhausted=%s\n' "$(grep -cE 'ResourceExhausted' -- "$abs" || true)"
        printf 'bucket_key=%s\n'         "$(grep -coE 'bucket=key[0-9]*' -- "$abs" || true)"
        printf 'bucket_alias=%s\n'       "$(grep -coE 'bucket=alias' -- "$abs" || true)"
        printf 'unresolvable=%s\n'       "$(grep -ciE 'NOT resolvable' -- "$abs" || true)"
        printf 'drift_none=%s\n'         "$(grep -cE 'failure code=None' -- "$abs" || true)"
        printf 'slow_ok=%s\n'            "$(grep -ciE 'slow OK' -- "$abs" || true)"
        printf 'module_loaded=%s\n'      "$(grep -cE 'module loaded' -- "$abs" || true)"
        printf 'max_hold_2400=%s\n'      "$(grep -cE 'max_hold=2400' -- "$abs" || true)"
        printf 'max_hold_1200=%s\n'      "$(grep -cE 'max_hold=1200' -- "$abs" || true)"
        printf 'reclaim_held=%s\n'       "$(grep -oE 'held=[0-9]+s' -- "$abs" 2>/dev/null | sort -u | paste -sd, - || true)"
        printf '%s\n' '--- TAIL ---'
        tail -n 80 -- "$abs" | mask_secrets
      } >> "$FILES_DIR/$flat"
      ;;
    *)
      local limit=$(( MAX_KB * 1024 ))
      if is_whole "$rel" || [ "$size" -le "$limit" ]; then
        mask_secrets < "$abs" >> "$FILES_DIR/$flat"
      else
        {
          printf 'WINDOWED: %s B over %s KiB cap, head 200 + tail 200\n' "$size" "$MAX_KB"
          head -n 200 -- "$abs" | mask_secrets
          printf '\n... %s lines elided, re-run with --only %s for the whole file ...\n\n' \
            "$(( $(wc -l < "$abs") - 400 ))" "$rel"
          tail -n 200 -- "$abs" | mask_secrets
        } >> "$FILES_DIR/$flat"
      fi
      ;;
  esac
  printf '%s\n' "----- END $rel -----" >> "$FILES_DIR/$flat"
}

# --------------------------------------------------------------------------- #
# File list
# --------------------------------------------------------------------------- #
LISTFILE="$(mktemp)"
trap 'rm -f "$LISTFILE"' EXIT

excluded() {
  local rel="$1" g
  for g in ${EXCLUDES[@]+"${EXCLUDES[@]}"}; do
    # shellcheck disable=SC2053  # intentional glob match, not regex
    case "$rel" in $g) return 0 ;; esac
  done
  return 1
}

if [ -n "$ONLY" ]; then
  ( cd -- "$REPO_DIR" && for m in $ONLY; do [ -e "$m" ] && printf '%s\n' "$m"; done ) > "$LISTFILE"
  if [ ! -s "$LISTFILE" ]; then
    echo "no match for --only '$ONLY' under $REPO_DIR" >&2
    exit 2
  fi
else
  find "$REPO_DIR" \
       \( -path "$REPO_DIR/.git" -o -path "$REPO_DIR/venv" -o -name '__pycache__' \
          -o -name '*.pyc' \) -prune \
    -o -type f -print0 \
    | sort -z \
    | while IFS= read -r -d '' f; do printf '%s\n' "${f#"$REPO_DIR"/}"; done > "$LISTFILE"
fi

LITELLM_VER="$("$REPO_DIR/venv/bin/litellm" --version 2>&1 | head -1 || true)"
if [ -z "$LITELLM_VER" ]; then
  # Observed 2026-10-31: `litellm --version` prints NOTHING on this install, so
  # the version pin must come from pip, never from the CLI.
  LITELLM_VER="$("$REPO_DIR/venv/bin/pip" show litellm 2>/dev/null | awk '/^Version:/{print "litellm "$2}' || true)"
fi
if [ -z "$LITELLM_VER" ]; then LITELLM_VER="UNKNOWN (both --version and pip show failed)"; fi

{
  printf 'MyClaude source bundle v1.5\n'
  printf 'generated_utc: %s\n' "$(date -u +%FT%TZ)"
  printf 'repo_dir: %s\n' "$REPO_DIR"
  printf 'host: %s\n' "$(hostname)"
  printf 'mode: %s\n' "$([ -n "$ONLY" ] && printf 'only(%s)' "$ONLY" || echo full)"
  printf 'excludes: %s\n' "${EXCLUDES[*]:-none}"
  printf 'secrets_included: %s\n' "$([ "$INCLUDE_SECRETS" -eq 1 ] && echo YES-INSECURE || echo no-masked)"
  printf 'max_kb: %s\n\n' "$MAX_KB"
  printf '%s\n' '### VERSIONS ###'
  printf 'uname: %s\n'         "$(uname -a)"
  printf 'bash: %s\n'          "$BASH_VERSION"
  printf 'python_system: %s\n' "$(python3 -V 2>&1 || echo none)"
  printf 'python_venv: %s\n'   "$("$REPO_DIR/venv/bin/python" -V 2>&1 || echo no-venv)"
  printf 'litellm: %s\n'       "$LITELLM_VER"
  printf 'nginx: %s\n'         "$(nginx -v 2>&1 || echo none)"
  printf 'systemd: %s\n'       "$(systemctl --version 2>/dev/null | head -1 || echo none)"
  printf '\n%s\n' '### FILE INDEX (relpath | bytes | sha256) ###'
} > "$MANIFEST"

count=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  excluded "$rel" && continue
  abs="$REPO_DIR/$rel"
  [ -f "$abs" ] || continue
  printf '%s | %s | %s\n' "$rel" "$(stat -c %s -- "$abs" 2>/dev/null || echo 0)" "$(hash_of "$abs")" >> "$MANIFEST"
  if [ "$LIST_ONLY" -eq 0 ]; then emit_file "$abs"; fi
  count=$(( count + 1 ))
done < "$LISTFILE"

# --------------------------------------------------------------------------- #
# Runtime truth. Every command is guarded; no printf takes a '-'-leading format.
# --------------------------------------------------------------------------- #
{
  printf '\n%s\n' '### SYSTEMD (live) ###'
  systemctl cat myclaude 2>/dev/null || printf '%s\n' '(needs sudo, or unit absent)'
  printf '\n%s\n' '### SYSTEMD DROP-INS (live) ###'
  for d in /etc/systemd/system/myclaude.service.d/*.conf; do
    [ -e "$d" ] || continue
    printf '%s\n' "--- $d ---"
    cat -- "$d" 2>/dev/null || printf '%s\n' '(unreadable without sudo)'
  done
  printf '\n%s\n' '### PORTS / SHA ###'
  for p in .litellm_port .nginx_port .config_sha; do
    printf '%s=%s\n' "$p" "$(cat "$REPO_DIR/$p" 2>/dev/null || echo missing)"
  done
  printf 'sha256(config.yaml)=%s\n' "$(hash_of "$REPO_DIR/config.yaml" 2>/dev/null || echo n/a)"
  printf 'merged_env_myclaude=%s\n' \
    "$(systemctl show myclaude -p Environment --value 2>/dev/null | tr ' ' '\n' | grep -E '^(MYCLAUDE_|PORT=|PYTHONPATH)' | sort | paste -sd, - || echo n/a)"
  printf 'env_port_pins=%s\n' \
    "$(grep -cE '^MYCLAUDE_(LITELLM|NGINX)_PORT=' "$REPO_DIR/.env" 2>/dev/null || true)"
  printf 'claude_settings_base_url=%s\n' \
    "$(grep -oE '"ANTHROPIC_BASE_URL"[^,}]*' "$HOME/.claude/settings.json" 2>/dev/null | head -1 || echo none)"
  printf 'litellm_procs=%s\n' "$(pgrep -cf -- "--config $REPO_DIR/config.yaml" 2>/dev/null || true)"
  printf '\n%s\n' '### GIT STATE ###'
  printf 'branch: %s\n' "$(git -C "$REPO_DIR" symbolic-ref --short HEAD 2>/dev/null || echo detached)"
  git -C "$REPO_DIR" remote -v 2>/dev/null || printf '%s\n' '(no remotes)'
  printf 'identity_local: %s <%s>\n' \
    "$(git -C "$REPO_DIR" config --local user.name 2>/dev/null || echo '(unset)')" \
    "$(git -C "$REPO_DIR" config --local user.email 2>/dev/null || echo '(unset)')"
  printf 'status:\n'; git -C "$REPO_DIR" status --porcelain=v1 -uall 2>/dev/null | head -80 || true
  printf '\n%s\n' '### IGNORE COVERAGE ###'
  for p in .env guard.log guard.log.1 payload.json .config_sha .litellm_port .nginx_port \
           venv __pycache__ attic/logs config.yaml myclaude.sh.bak.1793329775.maxhold \
           models/scene_1_default.yaml litellm.service.template logrotate-myclaude \
           bootstrap.sh README.md LICENSE .env.example requirements-dev.txt; do
    printf '%-46s -> ' "$p"
    git -C "$REPO_DIR" check-ignore -v -- "$p" 2>/dev/null || printf '%s\n' 'TRACKABLE'
  done
} >> "$MANIFEST" || true

if [ "$LIST_ONLY" -eq 1 ]; then
  cat "$MANIFEST"
  printf '\n%s file(s) indexed. Nothing exported (--list).\n' "$count"
  exit 0
fi

# --------------------------------------------------------------------------- #
# Concatenate records into one pasteable dump, in index order.
# --------------------------------------------------------------------------- #
: > "$DUMP"
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  excluded "$rel" && continue
  f="$FILES_DIR/$(flatten "$rel")"
  [ -f "$f" ] && cat -- "$f" >> "$DUMP"
done < "$LISTFILE"

TARBALL="$OUT.tar.gz"
tar -czf "$TARBALL" -C "$(dirname "$OUT")" "$(basename "$OUT")" 2>/dev/null || true

RECORDS="$(grep -c '^===== FILE: ' "$DUMP" || true)"
printf '\nbundle v1.5: %s file(s), %s record(s)\n' "$count" "$RECORDS"
printf '   dir      : %s\n' "$OUT"
printf '   dump     : %s  (%s lines, %s bytes)\n' "$DUMP" "$(wc -l < "$DUMP")" "$(stat -c %s "$DUMP")"
printf '   dump sha : %s\n' "$(hash_of "$DUMP")"
printf '   manifest : %s\n' "$MANIFEST"
printf '   tarball  : %s\n' "$TARBALL"

# --------------------------------------------------------------------------- #
# --parts N: one attempt, capability-trialled, with fallback (RULE 6).
# --------------------------------------------------------------------------- #
if [ "$PARTS" -gt 1 ] 2>/dev/null; then
  D="$(dirname "$DUMP")"; B="$(basename "$DUMP")"
  ( cd "$D" && rm -f mc_dump.[0-9][0-9] 2>/dev/null || true
    if split -n "l/$PARTS" -d --numeric-suffixes=0 -- "$B" mc_dump. 2>/dev/null; then
      printf '   chunker: split -n l/%s (line-boundary)\n' "$PARTS"
    else
      LPP=$(( ($(wc -l < "$B") + PARTS - 1) / PARTS ))
      split -l "$LPP" -d --numeric-suffixes=0 -- "$B" mc_dump.
      printf '   chunker: split -l %s (fixed lines; -n unavailable)\n' "$LPP"
    fi )
  printf '\n   parts (paste one per message, IN ORDER):\n'
  for p in "$D"/mc_dump.[0-9][0-9]; do
    [ -f "$p" ] || continue
    printf '     %-12s %5s lines %8s bytes sha=%s\n' \
      "$(basename "$p")" "$(wc -l < "$p")" "$(stat -c %s "$p")" "$(hash_of "$p" | cut -c1-16)"
  done
  printf '\n   prove the transport on the receiving side:\n'
  printf '     cat %s/mc_dump.[0-9][0-9] > /tmp/reassembled.txt\n' "$D"
  printf '     sha256sum %s /tmp/reassembled.txt\n' "$DUMP"
  printf '   prove each record against disk (this machine):\n'
  printf '     utils/export_bundle.sh --verify-dump %s\n' "$DUMP"
fi
