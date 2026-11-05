#!/usr/bin/env bash
# =============================================================================
# utils/live_forensics.sh -- containment wrapper for tests/guard_forensics.py
# v1.0 2026-11-01
#
# WHY THIS FILE EXISTS INSTEAD OF A PATCH TO guard_forensics.py:
#   F-11 is proven: guard_forensics' "-- LIVE generation (the only one that
#   matters)" is gens[-1] over a list built from EVERY file discover_files()
#   finds, and that set includes attic/logs/litellm.log.pre-mask-2026-10-25 and
#   (since the 2026-11-01 02:07 restart) rotated guard.log.N.  Measured:
#       3 files -> live_idx=215 max_hold=1200.0   (the ATTIC's last generation)
#       1 file  -> live_idx=1   max_hold=2400.0   (guard.log's real newest)
#   So for six turns every conclusion drawn from "the live generation" --
#   C8 UNPROVEN, releases=0, reclaims=none, D-21's 77/0 -- described October 25.
#
#   The real fix touches discover_files() and verdict(), and I have never read
#   either body.  Patching them from collapsed knowledge-base fragments is the
#   exact move that shipped v1.2 of the gate with an unbalanced paren.  So this
#   wrapper constrains the INPUT instead: it runs the tool against a directory
#   holding exactly one symlink, guard.log.  Q-d proved --repo is honoured and
#   that this yields files=1 and max_hold=2400.0.
#
#   Containment does not need the root cause to be right.  It does not matter
#   whether the third file is guard.log.1, the attic log, or something else: the
#   file set is forced to one either way.
#
# WHY ORDERING ALONE WOULD NOT HAVE FIXED IT (F-11b, found 2026-11-01):
#   guard.log now contains TWO 'module loaded' lines 22 seconds apart --
#       02:07:24  max_hold=1200s   <- ./build_config.sh, a bare-python3 import
#       02:07:46  max_hold=2400s   <- the systemd unit, the SERVING process
#   gens[-1] picked the right one only because the serving import happened to
#   come last.  Run 'build_config.sh --check' after a restart -- which doctor
#   does -- and the newest generation becomes the 1200s MODULE DEFAULT, printed
#   under a heading that says it is the only one that matters.
#   Therefore: do not TRUST recency.  SELECT the newest generation whose
#   (cap, acquire_timeout, max_hold) triple EQUALS the unit's declared
#   Environment=.  If none matches, the mismatch IS the finding.  A selector that
#   validates against an independent source cannot silently pick a diagnostic
#   import, and it cannot pick an attic generation either.
#
# WHY THE PROVENANCE HEADER (F-12, found 2026-11-01):
#   The isolated run reported max_hold=2400.0 CORRECTLY and STILL printed
#   time=None.  With D-18 (formatter is '%H:%M:%S', no date) the tool cannot say
#   WHEN anything happened, and it never said WHICH FILE.  That absence of
#   provenance is why a wrong answer looked authoritative for six turns.  So this
#   wrapper prints path + mtime + index from OUTSIDE the log, and prints
#   "time/date unavailable in the log format" rather than leaving a blank that
#   reads as "nothing happened".
#
# EXIT CODES
#   0  serving generation found, forensics clean
#   1  serving generation found, forensics has findings
#   3  PROVENANCE FAILURE: no generation matches the unit env (or the unit env
#      is unreadable and --require-unit was given).  This is a finding about the
#      log or the service, not about this wrapper.
#   2  this wrapper's own error (missing forensics, missing log, bad arg)
# =============================================================================
set -euo pipefail

REPO="${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
FORENSICS="$REPO/tests/guard_forensics.py"
LOG="$REPO/guard.log"
UNIT="${LIVE_FORENSICS_UNIT:-myclaude}"
TAIL="${LIVE_FORENSICS_TAIL:-20000}"
OUT=""
SELFTEST=0
REQUIRE_UNIT=0
QUIET=0

usage() {
  cat <<EOF
usage: utils/live_forensics.sh [--json PATH] [--tail N] [--unit NAME]
                               [--require-unit] [--selftest] [-q]

Runs tests/guard_forensics.py against guard.log ALONE, then selects the serving
generation by cross-checking (cap, acquire_timeout, max_hold) against the
systemd unit's Environment=.  Guards against F-11 (attic/rotated logs entering
the 'live generation') and F-11b (a bare-python3 diagnostic import being newer
than the serving one).

  --json PATH      where to write the forensics report (default: temp, discarded)
  --tail N         lines to read from guard.log (default $TAIL)
  --unit NAME      systemd unit to read Environment= from (default $UNIT)
  --require-unit   exit 3 if the unit env cannot be read (default: warn and
                   fall back to newest-generation, loudly labelled)
  --selftest       run the real thing and assert the wrapper's own invariants
  -q               only the verdict lines

exit 0 clean | 1 forensics findings | 3 provenance failure | 2 wrapper error
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --json)         OUT="${2:-}"; [ -n "$OUT" ] || { echo "--json needs a path" >&2; exit 2; }; shift 2 ;;
    --tail)         TAIL="${2:-}"; [ -n "$TAIL" ] || { echo "--tail needs a number" >&2; exit 2; }; shift 2 ;;
    --unit)         UNIT="${2:-}"; [ -n "$UNIT" ] || { echo "--unit needs a name" >&2; exit 2; }; shift 2 ;;
    --require-unit) REQUIRE_UNIT=1; shift ;;
    --selftest)     SELFTEST=1; shift ;;
    -q|--quiet)     QUIET=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    --)             shift ;;
    *)              echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$TAIL" in (*[!0-9]*|'') echo "--tail must be a positive integer: $TAIL" >&2; exit 2 ;; esac

say() { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 2; }

[ -f "$FORENSICS" ] || die "❌ forensics not found: $FORENSICS"
[ -f "$LOG" ]       || die "❌ guard.log not found: $LOG (has the service ever started here?)"

PY="$REPO/venv/bin/python"
[ -x "$PY" ] || PY=python3
command -v "$PY" >/dev/null 2>&1 || die "❌ no interpreter ($PY)"

# ── 1. read the unit's declared triple.  Unprivileged: systemctl show, never
#       journalctl (doctor warns that journal access expires and a probe that
#       needs sudo is a probe that reports 'unknown' as 'healthy').
U_CAP="" U_ACQ="" U_HOLD="" U_SRC="unreadable"
if ENVV="$(systemctl show "$UNIT" -p Environment --value 2>/dev/null)"; then
  U_CAP="$(printf '%s\n' "$ENVV" | tr ' ' '\n' | sed -n 's/^MYCLAUDE_MAX_INFLIGHT=//p' | head -1)"
  U_ACQ="$(printf '%s\n' "$ENVV" | tr ' ' '\n' | sed -n 's/^MYCLAUDE_ACQUIRE_TIMEOUT=//p' | head -1)"
  U_HOLD="$(printf '%s\n' "$ENVV" | tr ' ' '\n' | sed -n 's/^MYCLAUDE_MAX_HOLD=//p' | head -1)"
  if [ -n "$U_CAP" ] && [ -n "$U_ACQ" ] && [ -n "$U_HOLD" ]; then
    U_SRC="$UNIT (systemctl show -p Environment)"
  fi
fi
if [ "$U_SRC" = "unreadable" ] && [ "$REQUIRE_UNIT" = 1 ]; then
  printf '🔴 PROVENANCE: cannot read Environment= from unit %s; --require-unit given, so refusing to guess which generation serves.\n' "$UNIT" >&2
  exit 3
fi

# ── 2. isolate: a temp dir holding ONE symlink.  This is the containment.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/liveforensics.XXXXXX")"
cleanup() { rm -rf -- "$WORK" 2>/dev/null || true; }
trap cleanup EXIT INT TERM
ln -s -- "$LOG" "$WORK/guard.log" || die "❌ cannot symlink $LOG into $WORK"

JSON="${OUT:-$WORK/report.json}"

say "── provenance ──────────────────────────────────────────────────────────"
say "  log            : $LOG"
say "  log mtime      : $(date -r "$LOG" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
say "  log size       : $(wc -c < "$LOG" 2>/dev/null || echo unknown) bytes, $(wc -l < "$LOG" 2>/dev/null || echo ?) lines"
say "  isolated dir   : $WORK (1 symlink; attic/*, guard.log.N, *.bak.* excluded by construction)"
say "  unit triple    : cap=${U_CAP:-?} acquire=${U_ACQ:-?}s max_hold=${U_HOLD:-?}s   [$U_SRC]"
say "  forensics      : $FORENSICS"

# ── 3. run it.  forensics exits 1 on findings, which is NOT an error here.
rc=0
"$PY" "$FORENSICS" --repo "$WORK" --tail-lines "$TAIL" --json "$JSON" --quiet || rc=$?
case "$rc" in
  0|1) : ;;                                  # clean, or findings: both expected
  97) die "❌ mem-gate refused (memory). Close the claude processes and re-run." ;;
  *)  say "  ⚠️  forensics exited $rc (2 = its own crash). Reporting what parsed." ;;
esac

[ -f "$JSON" ] || die "❌ forensics wrote no report ($JSON); cannot select a generation"

# ── 4. select the SERVING generation by cross-check, and report provenance.
LF_JSON="$JSON" LF_CAP="$U_CAP" LF_ACQ="$U_ACQ" LF_HOLD="$U_HOLD" \
LF_SRC="$U_SRC" LF_LOG="$LOG" LF_RC="$rc" LF_SELFTEST="$SELFTEST" \
"$PY" - <<'SEL'
import json, os, sys, time

d = json.load(open(os.environ["LF_JSON"]))
gens = d.get("generations") or []
files = d.get("files")
log = os.environ["LF_LOG"]
frc = int(os.environ["LF_RC"])
selftest = os.environ["LF_SELFTEST"] == "1"

def triple(g):
    return (g.get("cap"), g.get("acquire_timeout_s"), g.get("max_hold_s"))

def fmt(t):
    try:
        return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(float(t)))
    except (TypeError, ValueError):
        return "unknown"

print("── generation selection ──────────────────────────────────────────────")
print(f"  files forensics claims to have read : {files if files is not None else '(field absent)'}")
print(f"  generations parsed                  : {len(gens)}")
if not gens:
    print("🔴 PROVENANCE: zero generations parsed from guard.log. Either the log is")
    print("   empty/rotated away, or guard_forensics' grammar no longer matches the")
    print("   guard's format. Refusing to report a 'live generation'.")
    sys.exit(3)

newest = gens[-1]
print(f"  newest by parse order : #{newest.get('index')} triple={triple(newest)} "
      f"time={newest.get('time')!r} date={newest.get('date')!r}")

want = None
if all(os.environ.get(k) for k in ("LF_CAP", "LF_ACQ", "LF_HOLD")):
    try:
        want = (int(os.environ["LF_CAP"]), float(os.environ["LF_ACQ"]), float(os.environ["LF_HOLD"]))
    except ValueError:
        want = None

if want is None:
    print(f"  unit triple           : NOT AVAILABLE ({os.environ.get('LF_SRC','?')})")
    print("  ⚠️  falling back to newest-by-order. This is exactly the assumption")
    print("     F-11b breaks: a bare-python3 diagnostic import can be NEWER than")
    print("     the serving one. Treat the numbers below as UNVERIFIED.")
    chosen, matched = newest, False
else:
    print(f"  unit triple           : {want}   [{os.environ.get('LF_SRC','?')}]")
    chosen, matched = None, False
    for g in reversed(gens):
        if triple(g) == want:
            chosen, matched = g, True
            break
    if chosen is None:
        chosen, matched = newest, False
        worlds = sorted({triple(g) for g in gens}, key=lambda t: (str(t[0]), str(t[1]), str(t[2])))
        print("🔴 PROVENANCE FAILURE: no parsed generation matches the unit env.")
        print(f"   unit declares {want}")
        print(f"   log contains  {worlds}")
        print("   Reading of this, in order of likelihood:")
        print("     1. the service was restarted and guard.log rotated/truncated,")
        print("        so the serving generation is in a guard.log.N this wrapper")
        print("        deliberately excludes -- re-run with the rotated file in")
        print("        place, or raise --tail;")
        print("     2. the drop-in was edited but the unit was not reloaded")
        print("        (systemctl daemon-reload + restart), so the process runs a")
        print("        config the unit no longer declares -- this is a REAL defect;")
        print("     3. guard_forensics' numeric parsing drifted (D-03/F-12 class).")
        print("   Reporting the newest generation anyway, clearly unlabelled as")
        print("   serving, because a wrapper that prints nothing loses information.")
    else:
        idx = chosen.get("index")
        if chosen is newest:
            print(f"  ✅ newest generation #{idx} matches the unit env. Serving.")
        else:
            print(f"  🔴 F-11b FIRED: newest generation #{newest.get('index')} triple="
                  f"{triple(newest)} does NOT match the unit; it is a diagnostic")
            print(f"     import (bare python3, module defaults), not the server.")
            print(f"  ✅ serving generation is #{idx} triple={triple(chosen)} -- "
                  f"selected by cross-check, not by recency.")

# ── provenance header for the chosen generation (F-12)
print("── serving generation ────────────────────────────────────────────────")
try:
    st = os.stat(log)
    print(f"  source file : {log}")
    print(f"  source mtime: {fmt(st.st_mtime)}  ({st.st_size} bytes)")
except OSError as exc:
    print(f"  source file : {log}  (stat failed: {exc})")
print(f"  index       : #{chosen.get('index')} of {len(gens)}")
print(f"  triple      : cap={chosen.get('cap')} acquire={chosen.get('acquire_timeout_s')}s "
      f"max_hold={chosen.get('max_hold_s')}s rawmap={chosen.get('rawmap')} base={chosen.get('base')!r}")
print(f"  log path field: {chosen.get('log_path') or chosen.get('log') or '(absent)'}")
if chosen.get("time") is None and chosen.get("date") is None:
    print("  time/date   : ABSENT FROM THE LOG FORMAT (D-18: fmt='%H:%M:%S', no date;")
    print("                F-12: guard_forensics leaves both fields None even when it")
    print("                could read a time).  WHEN this generation started is not")
    print("                recoverable from the report -- use the mtime above, and fix")
    print("                the formatter in concurrency_guard.py (B-9, one line).")
else:
    print(f"  time/date   : {chosen.get('time')!r} / {chosen.get('date')!r}")
rel = chosen.get("releases"); rec = chosen.get("reclaims")
print(f"  traffic     : releases={rel} reclaims={len(rec) if isinstance(rec, list) else rec}")
if not rel:
    print("  ⚠️  zero releases in this generation: it is either brand new or idle, so")
    print("     MAX_HOLD headroom (C8) is a DESIGN proof here, not a measurement.")
for n in (chosen.get("notes") or []):
    print(f"  note        : {n}")

print("── forensics verdict ─────────────────────────────────────────────────")
for f in (d.get("findings") or []):
    print(f"  🔴 {f}")
for w in (d.get("warnings") or []):
    print(f"  ⚠️  {w}")
if not (d.get("findings") or []):
    print("  🟢 no findings on the constrained file set")
    print("     (D-21's '77 alias-buckets / 0 key-buckets' came from a 3-file set")
    print("      including an attic pre-mask log; it is a hypothesis for P7 to test")
    print("      here, not a confirmed finding.)")

# ── selftest: assert the wrapper's own invariants, on real data
if selftest:
    print("── selftest ──────────────────────────────────────────────────────")
    fails = []
    n_files = len(files) if isinstance(files, (list, tuple)) else None
    if n_files is not None and n_files != 1:
        fails.append(f"containment failed: forensics read {n_files} files, expected 1 "
                     f"({files})")
    else:
        print("  ✅ containment holds: exactly 1 file read")
    if want is None:
        fails.append("unit env unreadable; cannot assert the cross-check")
    elif not matched:
        fails.append("no generation matched the unit env (see PROVENANCE above)")
    else:
        print("  ✅ cross-check holds: a generation matches Environment=")
    if chosen.get("max_hold_s") is None:
        fails.append("max_hold absent from the chosen generation")
    else:
        print(f"  ✅ max_hold reported: {chosen.get('max_hold_s')}s")
    if fails:
        for x in fails:
            print(f"  🔴 {x}")
        sys.exit(3)
    print("  🟢 SELFTEST PASS")

sys.exit(0 if (frc in (0,) and matched) else (1 if frc == 1 else 3))
SEL
