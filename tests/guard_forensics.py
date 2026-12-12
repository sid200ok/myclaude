#!/usr/bin/env python3
# =============================================================================
# tests/guard_forensics.py -- authoritative interpreter of ~/myclaude/guard.log
# v2.1  2026-11-01
#
# WHAT v1 GOT RIGHT (preserved verbatim in intent)
#   * generation-boundary segmentation, because the Formatter is "%H:%M:%S"
#     (no date) so 200 imports across 5 days are an interleaved soup;
#   * template skeletonisation, because 396 'failure code' lines are one
#     taxonomy, not 396 facts;
#   * reading journald too, because guard.log CANNOT record the OSError that
#     kills it (the throw happens while constructing the handler that would
#     have written it) -- so 'clean guard.log' must never mean 'no outages';
#   * stdlib only, so it runs on a bare clone during incident response.
#
# WHAT v1 GOT WRONG (all fixed here)
#   F-1  SYNTAXERROR. The D-07 block was written as
#          rep.warnings.append(f"... {sum(drift.values()) 'failure' line(s) ...")
#                        if False else rep.warnings.append(f"... {sum(...)} ...")
#        Inside the first f-string's replacement field, `sum(...) 'failure'`
#        is two adjacent expressions with no operator -> invalid Python at
#        PARSE time. The module therefore never compiled and never ran. The
#        `if False else` was a botched edit that left the dead branch in.
#        v2: one append, no conditional expression, no dead branch.
#   F-2  --hold-margin WAS SILENTLY IGNORED. verdict() accepted the parameter
#        and then hardcoded 0.8. An operator who passed --hold-margin 0.6 got
#        0.8 and no indication. v2: the value is threaded through and echoed
#        into the report so the threshold used is always auditable.
#   F-3  PLACEHOLDER FALSE POSITIVES. SECRET_RES matched `nvapi-your-key-here`
#        and `nvapi-place…` in .env.example / install.sh. A forensics tool that
#        cries wolf on templates trains its operator to ignore 🔴 lines -- which
#        is how a real leak later ships. v2: placeholder-aware, with an explicit
#        PLACEHOLDER allowlist and a length floor of 24 payload chars.
#   F-4  SOURCE BACKUPS PARSED AS LOGS. discover_files() globbed *.bak and
#        *.bak.*, so myclaude.sh.bak.1793329775.maxhold and the two
#        attic/concurrency_guard.py.bak.* were fed to a log parser. Result:
#        thousands of bogus 'unmatched' lines, and secret hits extracted from
#        OLD SOURCE rather than from any log. v2: logs and non-logs are
#        separated; non-logs are reported as UNPARSED COVERAGE, and only
#        --include-backups opts them in.
#   F-5  SILENT OPEN FAILURE. open_maybe_gzip() caught OSError and returned
#        iter(()) while discarding `exc`, so a missing/unreadable rotation looked
#        like an empty file -- indistinguishable from 'no findings'. v2: records
#        a coverage warning naming the file and the errno.
#   F-6  MONKEY-PATCHED ATTRIBUTE. `cur.warnings_note = "rawmap=0"` stuffed an
#        undeclared attribute onto a dataclass instance and nothing read it.
#        v2: a real `notes: List[str]` field.
#   F-7  ASYMMETRIC NUMERIC PARSING. cap/rawmap used int(kvs[...]) directly while
#        acquire_timeout/max_hold stripped non-numerics first. A future
#        `cap=14x` would raise ValueError inside the parser of an incident tool.
#        v2: one _num() helper used everywhere.
#   F-8  DEAD CODE. `for code, examples in list(live.kv.items())[:0]: pass` and
#        unused imports (Iterator, Tuple). v2: removed.
#   F-9  NO MEMORY BOUND. guard.log is 100 KB today; with delaycompress and 5
#        days of 200-import churn it will not stay that way, and this tool runs
#        on a box whose admission controller blocks python at 88% memory.
#        v2: --tail-lines bounds the read per file, and the tool reports when it
#        truncated so a bounded read is never mistaken for a full one.
#  F-10  PER-ALIAS PEAKS LIVED ONLY IN AN EXTERNAL grep. v2: internalised, so
#        the D-21 alias-vs-key argument is self-contained and reproducible.
#
# WHAT v2.0 GOT WRONG (all fixed in v2.1, 2026-11-01)
#   F-11  LIVE vs HISTORY WERE THE SAME LIST.  discover_files() globbed
#         repo/guard.log, guard.log.[0-9]*, *.gz, logs/* AND attic/logs/* into
#         one list, and verdict() published gens[-1] as "the only one that
#         matters".  Measured three times: 3 files -> idx 215, max_hold=1200.0
#         (the ATTIC's last generation); guard.log alone -> idx 1, 2400.0 (the
#         serving process).  C8 UNPROVEN, releases=0, reclaims=none and D-21's
#         77/0 all described October 25 under a heading claiming they described
#         the running service -- for six turns, to a reviewer who trusted the
#         heading.  Sorting by timestamp could NOT have fixed it: the Formatter
#         is '%H:%M:%S' (no date, D-18), so 200+ imports across 5 days are
#         time-ambiguous by construction.  Authority must come from FILE
#         IDENTITY.  v2.1: live is repo/guard.log ONLY -- a claim about the
#         running process can only be supported by the file the running process
#         holds open.  Rotated and archived files are still READ (the attic file
#         is named 'litellm.log.pre-mask-2026-10-25', and 'pre-mask' is a
#         confession that keys were once written there; reading it is how the
#         scrub is PROVEN complete instead of assumed) but their generations go
#         to a separate list no verdict may consult.  Empty live + non-empty
#         history is a FINDING, not a silence: an absence must never be readable
#         as health.
#   F-13  D-21 WAS A FALSE POSITIVE BY CONSTRUCTION.  v2.0 tested
#         'if "key" not in rep.bucket_kinds', but the guard names key buckets
#         key1..key6 with NO colon, so the extracted kind is "key3" and the
#         literal "key" is never a member.  The negation was always true and
#         every alias bucket printed "... 0 key-buckets" while key3/key4 sat in
#         the same Counter.  Measured: {'key3': 3, 'key4': 1, 'UNRESOLVABLE': 6,
#         'alias': 77} against a finding asserting zero key-buckets.  v2.1
#         matches on PREFIX and counts LIVE generations only (rep.bucket_kinds
#         accumulates across live and history, so using it here would put
#         archived traffic under a heading about the running process -- F-11 in
#         a new place), and treats MIXED as its own state: both kinds existing
#         means the guard keys on the API key when it can and falls back to the
#         alias when it cannot (async_pre_call_hook runs before the router
#         selects a deployment).  That is CONDITIONAL ENFORCEMENT, not
#         "structurally false": different finding, different fix, different
#         severity, reported as such.
#   F-14  total_lines WAS DOUBLE-COUNTED.  '+= counted' (all lines read off disk)
#         plus '+= 1' per examined line, so 'lines : total=5544' with
#         parsed=982 + unmatched=1758 = 2740 real -- the 1758 foreign lines are
#         64% of what was examined, not the 32% the inflated total implies.
#         v2.1: scanned_lines (off disk) vs total_lines (examined = parsed +
#         unparsed), and the share is printed so it cannot be misread again.
#         A coverage-honesty bug in the tool whose purpose is coverage honesty.
#   F-15  '-> Tuple2:' with Tuple never imported.  Latent NameError, kept alive
#         only by 'from __future__ import annotations' -- which also proves the
#         module has never been linted or introspected.  Fixed.
#
#  F-17  scanned_lines WAS ZERO ON THE DEFAULT PATH. F-14 split 'scanned' (off
#        disk) from 'examined' (parsed + unparsed) but incremented scanned only
#        inside the --tail-lines branch. MEASURED: default scanned=0 examined=
#        10639; with --tail-lines 20000 scanned=10639. A coverage-honesty defect
#        in the tool whose purpose is coverage honesty, created by the fix for
#        the previous coverage-honesty defect. Both paths now count.
#
# F-12  RETRACTED.  v2.1 was drafted claiming "guard_forensics leaves time/date
#       None even when it could read a time".  THAT WAS WRONG, and reading the
#       real file disproves it:
#           cur = Generation(index=..., time=m.group("time"), date=m.group("date"))
#           summary() -> {"started_at": self.time, "date": self.date, ...}
#       The tool populates the time and serialises it as 'started_at'.  The
#       reviewer's probe asked for the key 'time', got None, and promoted a
#       key-name bug in ITS OWN READER into a named defect of correct code.
#       Recorded here rather than deleted, because the failure mode is general:
#       a confident claim about a file you have not read.  Callers must read
#       'started_at'.
#
# F-16 RESOLVED (below). THE ORIGINAL NOTE IS KEPT FOR PROVENANCE:
#   F-16  With F-11 resolved, a freshly rotated guard.log holds only 'module
#         loaded' lines and zero traffic, so live.percentiles() is empty and
#         C8/D-17 sizing is permanently unprovable on this box.  The fix is to
#         size from the newest HISTORY generation that has samples and label it
#         as history.  Deliberately not smuggled into this patch: it is a fifth
#         change with its own blast radius.  What v2.1 DOES fix is the stale
#         instruction in that branch -- v2.0 said "widen --tail-lines", which
#         cannot help a 2-line live file, and telling an operator to do the
#         impossible is a defect created by F-11's own fix.
#         RESOLVED: history_sizing() selects the newest HISTORY generation that
#         carries slow-OK samples, prefers one whose (cap, acquire_timeout,
#         max_hold) world matches live, and reports the burst-30 estimate as a
#         WARNING plus a separate JSON block. It emits no finding, so it cannot
#         change the exit code: history informs, live decides. The estimate is
#         labelled HISTORY-DERIVED wherever it is printed.
#
#         CITATION CORRECTION: this item is F-16. Session summaries repeatedly
#         called it 'F-20', a number that appears nowhere in this file. See
#         DECISIONS.md D-189.
#
# EXIT CODES (this is a gate, not a report)
#   0  clean       no key material; live generation 0 drift / 0 reclaims /
#                  0 unresolvable / 0 exceptions
#   1  findings    operator must act before launch
#   3  warnings    only with --fail-on-warning (default: findings alone decide)
#   2  unusable    no log artifacts found, or the tool itself died
# =============================================================================
from __future__ import annotations

import argparse
import glob
import gzip
import json
import os
import re
import statistics
import subprocess
import sys
import time
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Sequence, TextIO, Tuple   # F-15: Tuple

# --------------------------------------------------------------------------- #
# Grammar
# --------------------------------------------------------------------------- #
# concurrency_guard's Formatter: "[guard] %(asctime)s %(levelname)s %(message)s"
# with datefmt "%H:%M:%S" today, and (once D-18 is fixed) "%Y-%m-%d %H:%M:%S".
# Both shapes are accepted so this tool survives the guard upgrade it recommends.
LINE_RE = re.compile(
    r"^\[guard\]\s+(?:(?P<date>\d{4}-\d{2}-\d{2})\s+)?(?P<time>\d{2}:\d{2}:\d{2})\s+"
    r"(?P<level>[A-Z]+)\s+guard:\s*(?P<msg>.*)$"
)
KV_RE = re.compile(r"(?P<k>[a-zA-Z_][a-zA-Z0-9_]*)=(?P<v>\S+)")
EXC_RE = re.compile(
    r"\b(ValueError|KeyError|AttributeError|TypeError|RuntimeError|OSError|"
    r"ImportError|TimeoutError|CancelledError|asyncio\.TimeoutError|AssertionError|"
    r"MemoryError|RecursionError)\b"
)

# --------------------------------------------------------------------------- #
# Secret detection -- F-3
# --------------------------------------------------------------------------- #
# Payload floor: a real NVIDIA NIM key is nvapi- + ~42 chars. Templates in this
# repo are nvapi-your-key-here / nvapi-placeholder-key. 24 payload chars clears
# every placeholder this project has ever contained while still catching a
# truncated paste of a real key.
_MIN_PAYLOAD = 24
SECRET_RES = {
    "nvidia-nim-key": re.compile(r"\bnvapi-(?P<p>[A-Za-z0-9_\-]{%d,})" % _MIN_PAYLOAD),
    "litellm-master": re.compile(r"\bsk-(?:local-)?(?P<p>[A-Za-z0-9_\-]{16,})"),
    "generic-bearer": re.compile(r"Bearer\s+(?P<p>[A-Za-z0-9_\-]{24,})"),
}
# A token is a PLACEHOLDER if its payload begins with one of these English stems.
# Deliberately generous: a false 'placeholder' verdict on a real key is caught by
# the independent scan in utils/git_hygiene.sh, and vice versa.
_PLACEHOLDER_STEM = re.compile(
    r"^(?:your|pla(?:ce|cey)|sam|exam|dummy|test|chang|replac|fill|insert|xxx+|"
    r"aaa+|todo|fixme|redacted|masked|hidden|none|null|example|sample|<|\*|$)",
    re.IGNORECASE,
)


def classify_token(payload: str) -> str:
    """REAL | PLACEHOLDER | SHORT. Never returns the token."""
    if _PLACEHOLDER_STEM.search(payload):
        return "PLACEHOLDER"
    if len(payload) < _MIN_PAYLOAD:
        return "SHORT"
    return "REAL"


# --------------------------------------------------------------------------- #
# Template normalisation -- the mechanism that makes 396 lines legible
# --------------------------------------------------------------------------- #
# Order is load-bearing: secrets BEFORE numbers (so a key never becomes <n> and
# loses its identity as a leak), uuid before hex, quoted before path.
_T_SECRET = re.compile(r"\b(?:nvapi|sk|sk-local)-[A-Za-z0-9_\-]+\b")
_T_UUID = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b")
_T_HEX = re.compile(r"\b[0-9a-f]{12,}\b")
_T_QUOTED = re.compile(r"\"[^\"]*\"|'[^']*'")
_T_PATH = re.compile(r"/[\w./\-]+")
_T_NUM = re.compile(r"\b\d+(?:\.\d+)?\b")


def skeletonize(msg: str) -> str:
    s = _T_SECRET.sub("<secret>", msg)
    s = _T_UUID.sub("<uuid>", s)
    s = _T_HEX.sub("<hex>", s)
    s = _T_QUOTED.sub("<str>", s)
    s = _T_PATH.sub("<path>", s)
    s = _T_NUM.sub("<n>", s)
    return re.sub(r"\s+", " ", s).strip()


def _num(raw: Optional[str]) -> Optional[float]:
    """F-7: one numeric coercion for every kv, tolerant of unit suffixes."""
    if raw is None:
        return None
    stripped = re.sub(r"[^0-9.]", "", str(raw))
    if stripped in ("", ".", "-"):
        return None
    try:
        return float(stripped)
    except ValueError:
        return None


# --------------------------------------------------------------------------- #
# Records
# --------------------------------------------------------------------------- #
@dataclass
class Generation:
    """One import of concurrency_guard == one immutable set of module constants.

    Answers 'which of the 200 module-loaded lines is real?' -- the LAST one, if
    the process has not restarted since. Only the live generation may drive a
    verdict; every earlier one is archaeology.

    F-11 sharpens that contract: 'the last one' means the last one of the file
    the SERVING PROCESS HOLDS OPEN, not the last one of the last file globbed.
    A Generation carries no source path because it must never be identified by
    position in a merged list; the caller keeps live and history apart.
    """
    index: int
    time: str
    date: Optional[str]
    cap: Optional[int] = None
    acquire_timeout: Optional[float] = None
    max_hold: Optional[float] = None
    base: str = ""
    rawmap: Optional[int] = None
    log_path: str = ""
    level_counts: Counter = field(default_factory=Counter)
    templates: Counter = field(default_factory=Counter)
    kv: Dict[str, List[str]] = field(default_factory=lambda: defaultdict(list))
    slow_latencies: List[float] = field(default_factory=list)
    stream_samples: List[Dict[str, Any]] = field(default_factory=list)   # C11
    think_samples: List[Dict[str, Any]] = field(default_factory=list)    # C12
    buckets_new: Counter = field(default_factory=Counter)
    alias_peaks: Counter = field(default_factory=Counter)                # F-10
    reclaims: List[Dict[str, Any]] = field(default_factory=list)
    unresolvable: Counter = field(default_factory=Counter)
    releases: int = 0
    exceptions: Counter = field(default_factory=Counter)
    unknown_hooks: Counter = field(default_factory=Counter)
    orphan_lines: int = 0
    line_count: int = 0
    notes: List[str] = field(default_factory=list)                       # F-6

    def percentiles(self) -> Dict[str, Any]:
        lat = sorted(self.slow_latencies)
        if not lat:
            return {}
        def q(p: float) -> float:
            i = min(len(lat) - 1, max(0, int(round(p * (len(lat) - 1)))))
            return round(lat[i], 1)
        return {
            "n": len(lat), "p50": q(0.50), "p95": q(0.95), "p99": q(0.99),
            "max": round(lat[-1], 1), "mean": round(statistics.fmean(lat), 1),
        }

    def drift_taxonomy(self) -> Dict[str, int]:
        return {k.split(":", 1)[1]: len(v) for k, v in self.kv.items()
                if k.startswith("failure_code:")}

    def summary(self) -> Dict[str, Any]:
        return {
            "index": self.index, "started_at": self.time, "date": self.date,
            "cap": self.cap, "acquire_timeout_s": self.acquire_timeout,
            "max_hold_s": self.max_hold, "base": self.base, "rawmap": self.rawmap,
            "guard_log": self.log_path, "lines": self.line_count,
            "levels": dict(self.level_counts), "releases": self.releases,
            "new_buckets": dict(self.buckets_new),
            "alias_peaks": dict(self.alias_peaks.most_common()),
            "unresolvable_buckets": dict(self.unresolvable),
            "reclaims": self.reclaims, "exceptions": dict(self.exceptions),
            "unknown_hooks": dict(self.unknown_hooks),
            "orphan_lines": self.orphan_lines, "notes": list(self.notes),
            "slow_latency": self.percentiles(),
            "stream_samples": self.stream_samples[-20:],
            "think_samples": self.think_samples[-20:],
            "drift_taxonomy": self.drift_taxonomy(),
            "drift_templates": dict(self.templates.most_common(12)),
        }


@dataclass
class Report:
    files: List[str] = field(default_factory=list)        # F-11: LIVE only
    history: List[str] = field(default_factory=list)      # F-11: READ, never live
    skipped: List[str] = field(default_factory=list)      # F-4
    total_lines: int = 0            # F-14: EXAMINED == parsed + unparsed
    scanned_lines: int = 0          # F-14: read off disk, incl. blanks skipped
    parsed: int = 0
    unparsed: int = 0
    truncated_files: List[str] = field(default_factory=list)  # F-9
    coverage_gaps: List[str] = field(default_factory=list)    # F-5
    globals_: Counter = field(default_factory=Counter)
    templates_all: Counter = field(default_factory=Counter)
    bucket_kinds: Counter = field(default_factory=Counter)    # ALL FILES (context)
    bucket_kinds_live: Dict[str, int] = field(default_factory=dict)  # F-11/F-13
    n_history_generations: int = 0                            # F-11 auditability
    secret_real: Dict[str, List[str]] = field(default_factory=dict)
    secret_placeholder: Counter = field(default_factory=Counter)
    generations: List[Generation] = field(default_factory=list)
    journal_checked: bool = False
    journal_failures: List[str] = field(default_factory=list)
    findings: List[str] = field(default_factory=list)
    warnings: List[str] = field(default_factory=list)
    hold_margin_used: float = 0.8                             # F-2
    history_sizing: Dict[str, Any] = field(default_factory=dict)  # F-16


# --------------------------------------------------------------------------- #
# Input plumbing
# --------------------------------------------------------------------------- #
LOG_SUFFIX_OK = (".log", ".gz")
LOG_HINTS = ("guard.log", "litellm.log")


def looks_like_log(path: str) -> bool:
    """F-4: only log artifacts are parsed. Source backups are coverage, not data."""
    base = os.path.basename(path)
    if base.endswith(".gz"):
        return any(base.startswith(h.split(".")[0]) or ".log." in base or h in base
                   for h in LOG_HINTS) or ".log" in base
    if any(h in base for h in LOG_HINTS):
        return True
    if base.endswith(LOG_SUFFIX_OK) and not base.endswith(".py"):
        return True
    return False


def open_maybe_gzip(path: str, rep: Report) -> TextIO:
    """F-5: never raise, never fail silently -- a hole in coverage is a finding."""
    try:
        if path.endswith(".gz"):
            return gzip.open(path, "rt", encoding="utf-8", errors="replace")
        return open(path, "r", encoding="utf-8", errors="replace")
    except OSError as exc:
        rep.coverage_gaps.append(f"{path}: unreadable ({exc.strerror or exc})")
        return iter(())  # type: ignore[return-value]


def discover_files(repo: str, extra: Sequence[str], include_backups: bool
                   ) -> Tuple[List[str], List[str], List[str]]:
    """Split candidates into (live_logs, history_logs, non_logs).  F-11, F-15.

    'live' is the ONE file the serving process holds open -- repo/guard.log.
    Rotated (guard.log.N / .gz) and archived (logs/*, attic/logs/*) files are
    HISTORY. Both are read; only the live list may drive a verdict, because
    gens[-1] is published as "the only one that matters" and a verdict about the
    running process cannot be supported by a file the running process closed.

    History is read on purpose. The attic file is named
    'litellm.log.pre-mask-2026-10-25', and 'pre-mask' is a confession that keys
    were once written there and scrubbed -- reading it is how the scrub is PROVEN
    complete instead of assumed. Secret scanning accumulates across live AND
    history for exactly that reason. Generations do not.

    Measured 2026-11-01, before this split, all three files in one list:
        live_idx=215 max_hold=1200.0   <- the ATTIC's last generation
    with repo/guard.log alone:
        live_idx=1   max_hold=2400.0   <- the real serving process
    Every verdict drawn from the first described October 25.

    --file entries deliberately land in HISTORY, not live: 'live' is a claim
    about the running service, and only the process's own path can support it.
    A caller who wants a different file treated as live is asking a question this
    tool cannot answer, and the honest answer is to say so rather than relabel.

    Backups (*.bak, *.bak.*, *.maxhold) are listed but not parsed unless
    --include-backups, because feeding shell/python source to a log grammar
    manufactures thousands of fake 'unmatched' lines (F-4) and harvests secrets
    from OLD SOURCE rather than from any log. When opted in they join HISTORY,
    never live.
    """
    live_pats = [os.path.join(repo, "guard.log")]
    hist_pats = [
        os.path.join(repo, "guard.log.[0-9]*"),
        os.path.join(repo, "guard.log.[0-9]*.gz"),
        os.path.join(repo, "logs", "*.log*"),
        os.path.join(repo, "attic", "logs", "*"),
    ]
    backup_pats = [
        os.path.join(repo, "*.bak"), os.path.join(repo, "*.bak.*"),
        os.path.join(repo, "attic", "*.bak"), os.path.join(repo, "attic", "*.bak.*"),
    ]
    live: List[str] = []
    hist: List[str] = []
    nonlogs: List[str] = []
    seen: set = set()

    def take(f: str, bucket: List[str]) -> None:
        if os.path.isfile(f) and f not in seen:
            seen.add(f)
            bucket.append(f)

    for p in live_pats:
        for f in sorted(glob.glob(p)):
            take(f, live if looks_like_log(f) else nonlogs)
    for p in hist_pats:
        for f in sorted(glob.glob(p)):
            take(f, hist if looks_like_log(f) else nonlogs)
    for p in backup_pats:
        for f in sorted(glob.glob(p)):
            take(f, hist if include_backups else nonlogs)
    for f in extra:
        take(f, hist if looks_like_log(f) else nonlogs)
    return live, hist, nonlogs


def scan_secrets(line: str, path: str, rep: Report) -> None:
    """F-3: classify before alarming. Report COUNT + 10-char prefix, never the key."""
    for label, rx in SECRET_RES.items():
        for m in rx.finditer(line):
            payload = m.group("p")
            kind = classify_token(payload)
            if kind == "PLACEHOLDER":
                rep.secret_placeholder[f"{label}:{payload[:6].lower()}"] += 1
            elif kind == "REAL":
                tok = m.group(0)
                rep.secret_real.setdefault(path, []).append(
                    f"{label}:{tok[:10]}…(len={len(tok)})")
            # SHORT is deliberately dropped: below the floor it is noise, and the
            # independent 8-char-floor scan in git_hygiene.sh covers that band.


# --------------------------------------------------------------------------- #
# Parser
# --------------------------------------------------------------------------- #
def parse_stream(fh, path: str, rep: Report, gens: List[Generation],
                 tail_lines: int) -> None:
    """Single pass. Generation model: 'module loaded' CLOSES one and OPENS the next.

    Lines before the first load belong to index -1 ('pre-first-load'), which is
    exactly where a D-02-shaped crash would appear if it could -- and its
    emptiness is itself the evidence, stated explicitly rather than inferred.

    F-11: `gens` is supplied by the CALLER and is either the live list or the
    history list, never both. This function has no opinion about which; it only
    appends in file order. The separation that v2.0 lacked lives here by
    parameter rather than by convention.
    """
    # F-9: bounded read. deque(maxlen) keeps memory flat on a multi-MB rotation
    # while preserving the tail, which is where the live generation always is.
    from collections import deque
    buf: Sequence[str]
    if tail_lines > 0:
        tail = deque(maxlen=tail_lines)
        counted = 0
        for _ in fh:
            counted += 1
        # Re-open for the real pass: cheap, and avoids holding a full copy.
        try:
            fh.close()  # type: ignore[union-attr]
        except Exception:
            pass
        rep.scanned_lines += counted        # F-14: was total_lines, double-counted
        if counted > tail_lines:
            rep.truncated_files.append(f"{path} ({counted} lines, read last {tail_lines})")
        fh2 = open_maybe_gzip(path, rep)
        tail.clear()
        for raw in fh2:
            tail.append(raw)
        try:
            fh2.close()  # type: ignore[union-attr]
        except Exception:
            pass
        buf = list(tail)
    else:
        buf = list(fh)
        # F-17: scanned_lines was incremented ONLY in the bounded branch, so the
        # DEFAULT whole-file read reported scanned=0 with examined=10639 -- lines
        # examined that were allegedly never read. MEASURED both ways before the
        # fix. This is F-14's own class (coverage honesty) reintroduced by F-14's
        # fix. len(buf) is every line off disk, blanks included, exactly as the
        # bounded branch counts them, so the two modes are now comparable.
        rep.scanned_lines += len(buf)

    cur: Optional[Generation] = None
    for raw in buf:
        line = raw.rstrip("\n")
        if not line.strip():
            continue
        rep.total_lines += 1
        scan_secrets(line, path, rep)

        m = LINE_RE.match(line)
        if not m:
            if cur is not None:
                cur.orphan_lines += 1
                for e in EXC_RE.findall(line):
                    cur.exceptions[e] += 1
            rep.unparsed += 1
            continue

        rep.parsed += 1
        msg = m.group("msg").strip()
        lvl = m.group("level")
        kvs = {k: v for k, v in KV_RE.findall(msg)}
        skel = skeletonize(msg)
        rep.templates_all[skel] += 1
        rep.globals_[msg.split(" ", 1)[0].lower()] += 1

        # ---- generation boundary -------------------------------------- #
        if msg.startswith("module loaded"):
            cur = Generation(index=len(gens), time=m.group("time"), date=m.group("date"))
            cur.log_path = kvs.get("log", "")
            capv = _num(kvs.get("cap"))
            cur.cap = int(capv) if capv is not None else None
            cur.base = kvs.get("base", "")
            rawv = _num(kvs.get("rawmap"))
            cur.rawmap = int(rawv) if rawv is not None else None
            cur.acquire_timeout = _num(kvs.get("acquire_timeout"))
            cur.max_hold = _num(kvs.get("max_hold"))
            gens.append(cur)
            if cur.rawmap == 0:
                cur.notes.append("rawmap=0: .env unreadable at import -> key resolution impossible")
            if not cur.base or cur.base.lower().startswith(("shim", "object")):
                cur.notes.append(f"base={cur.base or '(none)'}: CustomLogger unavailable -> C1 boot-ValueError risk")
            continue

        if cur is None:
            cur = Generation(index=len(gens), time="(pre-first-load)", date=None)
            gens.append(cur)

        cur.line_count += 1
        cur.level_counts[lvl] += 1
        cur.templates[skel] += 1
        for e in EXC_RE.findall(msg):
            cur.exceptions[e] += 1

        # ---- semantic classification ---------------------------------- #
        low = msg.lower()
        if msg.startswith("failure"):
            code = kvs.get("code") or (skel.split(" ")[1] if len(skel.split(" ")) > 1 else "?")
            cur.kv[f"failure_code:{code}"].append(skel)
        elif msg.startswith("slow ok") or "slow ok" in low:
            lat = _num(kvs.get("latency") or kvs.get("latency_s") or kvs.get("took"))
            if lat is not None:
                cur.slow_latencies.append(lat)
        elif "chunk" in low or "stream" in low:
            # C11: reserved so the guard's future stream_integrity telemetry lands
            # here with zero code change. Absence is reported as a gap, not silence.
            cur.stream_samples.append({"time": m.group("time"), "raw": msg[:180]})
        elif "thinking" in low or "reasoning" in low:
            cur.think_samples.append({"time": m.group("time"), "raw": msg[:180]})
        elif msg.startswith("new bucket"):
            b = kvs.get("bucket", "?")
            cur.buckets_new[b] += 1
            kind = b.split(":", 1)[0] if ":" in b else b
            rep.bucket_kinds[kind] += 1          # ALL FILES: context, not verdict
            if kind == "alias":
                cur.alias_peaks[b.split(":", 1)[1] if ":" in b else b] += 1
        elif "not resolvable" in low:
            cur.unresolvable[kvs.get("bucket", "?")] += 1
            rep.bucket_kinds["UNRESOLVABLE"] += 1
        elif msg.startswith("sweeper reclaiming") or "reclaiming leaked" in low:
            cur.reclaims.append({
                "time": m.group("time"), "date": m.group("date"),
                "cid": kvs.get("cid", "?"), "bucket": kvs.get("bucket", "?"),
                "held_s": kvs.get("held", "?"),
            })
        elif "released cid" in low:
            cur.releases += 1
        elif "unknown hook" in low:
            cur.unknown_hooks[kvs.get("hook", skel)] += 1


# --------------------------------------------------------------------------- #
# Journal cross-check -- the only place D-02 is visible
# --------------------------------------------------------------------------- #
def check_journal(rep: Report, unit: str, lines: int) -> None:
    try:
        out = subprocess.run(
            ["journalctl", "-u", unit, "-n", str(lines), "--no-pager", "-o", "short-iso"],
            capture_output=True, text=True, timeout=30,
        )
    except FileNotFoundError:
        rep.warnings.append("journalctl absent (container?): D-02 evidence UNVERIFIED")
        return
    except subprocess.TimeoutExpired:
        rep.warnings.append("journalctl timed out: D-02 evidence UNVERIFIED")
        return
    rep.journal_checked = True
    if out.returncode not in (0, 1):
        rep.warnings.append(
            f"journalctl rc={out.returncode} (needs sudo?): D-02 UNVERIFIED -- "
            f"re-run 'sudo journalctl -u {unit} -p err' and pass --file"
        )
        return
    for ln in out.stdout.splitlines():
        if "Failed to start" in ln and unit in ln:
            rep.journal_failures.append(ln.strip()[:160])
        if any(s in ln for s in ("Read-only file system", "Errno 30", "Out of memory",
                                 "oom-kill", "Killed process", "Errno 12")):
            rep.journal_failures.append("MEM/EROFS: " + ln.strip()[:160])


def history_sizing(rep: Report, live: Optional[Generation],
                   hist_gens: List[Generation]) -> None:
    """F-16 RESOLVED: size from HISTORY, labelled as history, never as a verdict.

    F-11 made the live file authoritative. Its consequence, recorded as F-16, is
    that a freshly rotated guard.log carries no traffic, so C8/D-17 sizing is
    permanently unprovable on a quiet box. The archive DOES carry samples.

    The rule that keeps F-11 intact: history may INFORM, never DECIDE. A finding
    is a verdict (exit 1), so this emits a WARNING and a separate JSON block only.
    Nothing here can change the exit code or a live number.

    Selection is DERIVED: candidates are history generations that actually carry
    slow-OK samples; one whose (cap, acquire_timeout, max_hold) world equals the
    live world is preferred, because sizing a DIFFERENT configuration answers a
    different question. Match or mismatch is printed either way, so a mismatch
    is visible rather than silent.
    """
    cand = [g for g in hist_gens if g.slow_latencies]
    if not cand:
        return
    def world(g: Generation):
        return (g.cap, g.acquire_timeout, g.max_hold)
    same = [g for g in cand if live is not None and world(g) == world(live)]
    g = (same or cand)[-1]
    p = g.percentiles()
    cap = g.cap or 14
    rounds = max(1, (30 + cap - 1) // max(1, cap))
    est = rounds * p["p95"]
    acq = live.acquire_timeout if live is not None else None
    under = bool(acq and est > acq)
    rep.history_sizing = {
        "source": "HISTORY", "generation_index": g.index, "started_at": g.time,
        "guard_log": g.log_path, "world_matches_live": bool(same),
        "world": list(world(g)), "cap": cap, "burst": 30, "rounds": rounds,
        "n": p["n"], "p50": p["p50"], "p95": p["p95"], "p99": p["p99"],
        "max": p["max"], "estimated_wait_s": round(est, 1),
        "live_acquire_timeout_s": acq, "undersized_vs_history": under,
        "candidates_with_samples": len(cand),
    }
    rep.warnings.append(
        f"F-16 HISTORY-DERIVED SIZING (NOT a live verdict): newest history "
        f"generation #{g.index} with samples (n={p['n']}, p95={p['p95']}s, "
        f"p99={p['p99']}s, cap={cap}) whose world "
        f"{'MATCHES' if same else 'DIFFERS FROM'} live implies a burst-30 wait of "
        f"~{est:.0f}s ({rounds} rounds x p95). Live acquire_timeout={acq}s => "
        f"{'UNDERSIZED' if under else 'headroom OK'}. {len(cand)} history "
        f"generation(s) carry samples. This is evidence about a PAST "
        f"configuration; only live traffic can make it a verdict."
    )


# --------------------------------------------------------------------------- #
# Verdict
# --------------------------------------------------------------------------- #
def verdict(rep: Report, gens: List[Generation], hold_margin: float,
            hist_gens: Optional[List[Generation]] = None) -> None:
    """F-11: `gens` is the LIVE list only.

    `hist_gens` is accepted so D-03 can say 'other configs have run here', so
    D-18 can speak about the log format rather than one file, and so D-21 can
    report live evidence with history as CONTEXT. It may never supply a verdict,
    and nothing below reads it except a counter that labels its own output.
    """
    live = gens[-1] if gens else None
    hist_gens = hist_gens or []
    rep.hold_margin_used = hold_margin

    # ---- D-19: secrets, always fatal, always first --------------------- #
    for path, hits in sorted(rep.secret_real.items()):
        kinds = Counter(h.split(":")[0] for h in hits)
        rep.findings.append(
            f"SECRET-IN-LOG {path}: {len(hits)} real key occurrence(s) {dict(kinds)}; "
            f"prefixes: {sorted(set(hits))[:8]}"
        )
    if rep.secret_placeholder:
        # Reported so the operator can SEE that placeholders were seen and
        # deliberately not alarmed -- that transparency is what keeps 🔴 meaningful.
        rep.warnings.append(
            f"placeholders detected and NOT flagged as leaks: {dict(rep.secret_placeholder)}"
        )

    # ---- D-02 visibility ----------------------------------------------- #
    if rep.journal_failures:
        rep.findings.append(
            f"D-02/JOURNAL incidents ({len(rep.journal_failures)}): "
            + " | ".join(rep.journal_failures[-6:])
        )
    if not rep.journal_checked:
        rep.warnings.append("journal not checked (--journal): guard.log cannot record its own import failure")

    # ---- coverage honesty ---------------------------------------------- #
    for gap in rep.coverage_gaps:
        rep.findings.append(f"COVERAGE GAP {gap}")
    if rep.truncated_files:
        rep.warnings.append(f"bounded read in effect: {rep.truncated_files}")
    if rep.skipped:
        rep.warnings.append(
            f"{len(rep.skipped)} non-log artifact(s) NOT parsed (backups/source): "
            f"{[os.path.basename(s) for s in rep.skipped][:6]}"
        )

    if live is None:
        if rep.history:
            # F-11 / X19: absence must not read as health. History files parsed
            # fine, so a naive reader sees generations, a non-empty report, and
            # concludes the guard is healthy. It is not; we simply cannot see it.
            rep.findings.append(
                f"NO LIVE GENERATION: repo/guard.log yielded no 'module loaded' line, but "
                f"{len(rep.history)} history file(s) did "
                f"{[os.path.basename(h) for h in rep.history]}. Whatever is true of the "
                f"archive is NOT true of the running process. Likely the service was "
                f"stopped, or the log rotated and the guard has not been imported since. "
                f"No capacity, hold-margin or bucket verdict is available this run."
            )
        else:
            rep.findings.append("no 'module loaded' line: the guard was never imported -> C5 unmet")
        return

    # ---- D-21: bucket keying (F-13, and live-only counting) ------------- #
    # v2.0 tested  if "key" not in rep.bucket_kinds  -- but the guard names key
    # buckets key1..key6 with NO colon, so b.split(":")[0] yields "key3" and the
    # literal "key" is never a member. The negation was always true and every
    # alias bucket printed "... 0 key-buckets" while key3/key4 sat in the same
    # Counter. Match on PREFIX, and count LIVE generations only: rep.bucket_kinds
    # accumulates across live and history, so using it here would put archived
    # traffic under a heading about the running process -- F-11 in a new place.
    def kinds_of(gl: List[Generation]) -> Counter:
        c: Counter = Counter()
        for g in gl:
            for b, n in g.buckets_new.items():
                c[b.split(":", 1)[0] if ":" in b else b] += n
        return c

    lk = kinds_of(gens)
    hk = kinds_of(hist_gens)
    rep.bucket_kinds_live = dict(lk)
    key_kinds = {k: n for k, n in lk.items() if k.startswith("key")}
    n_key = sum(key_kinds.values())
    n_alias = lk.get("alias", 0)
    n_unres = lk.get("UNRESOLVABLE", 0)
    if n_alias and not n_key:
        rep.findings.append(
            f"D-21 CONFIRMED (live): {n_alias} alias-buckets, 0 key-buckets -- no "
            f"key* kind observed at all in the live generation. The documented "
            f"'cap=14 per key' is structurally false: buckets are per ALIAS, so a "
            f"12-deployment alias is throttled to 14 while fleet capacity is "
            f"6x14=84. Safe against the 16-wall, but it converts spare capacity "
            f"into queueing pressure on ACQUIRE_TIMEOUT. Fix: resolve the key "
            f"POST-router."
        )
    elif n_alias and n_key:
        rep.findings.append(
            f"D-21 PARTIAL (live): mixed bucketing -- {n_alias} alias-buckets, "
            f"{n_key} key-bucket(s) {key_kinds}, {n_unres} unresolvable. The guard "
            f"keys on the API key when it can and falls back to the ALIAS when it "
            f"cannot (async_pre_call_hook runs before the router selects a "
            f"deployment, so the key is frequently unknowable there). Per-key cap "
            f"is therefore CONDITIONALLY enforced and the alias fallback is "
            f"UNBOUNDED by the documented design: a 12-deployment alias can reach "
            f"14 in flight against one key while five other keys sit idle. Not "
            f"'structurally false' -- 'enforced only on the resolved path'. Fix: "
            f"resolve the key post-router (retry / post-call hooks) so the "
            f"fallback bucket is a key bucket too, or bound the alias bucket "
            f"separately and say which."
        )
    elif not n_alias and not n_key and hk:
        # Honest absence: the live generation has carried no traffic yet (a
        # freshly rotated guard.log holds only 'module loaded'). Say so, show the
        # historical shape as CONTEXT, and do not dress it as a verdict.
        rep.warnings.append(
            f"D-21 NOT ASSESSABLE from live traffic: 0 buckets in the live "
            f"generation. History shows {dict(hk)} -- which is why v2.0's "
            f"'CONFIRMED' was F-13 plus F-11 stacked: a constructed false positive "
            f"reading archived traffic. Re-run after the box has served requests."
        )
    if live.unresolvable:
        rep.findings.append(
            f"D-21 RESOLVER FAILING in live generation: {dict(live.unresolvable)} "
            f"(async_pre_call_hook cannot observe the router's key selection)"
        )

    # ---- D-07: F-1 corrected. One append. No conditional expression. --- #
    drift = live.drift_taxonomy()
    if drift and not live.exceptions:
        rep.warnings.append(
            f"D-07 RECLASSIFY: live generation has {sum(drift.values())} 'failure' "
            f"line(s) across {len(drift)} template(s) {drift} but ZERO exceptions "
            f"=> _drift() tripwire telemetry, not request failures. "
            f"myclaude_doctor.sh must report drift=, not guard-failures=."
        )
    if live.exceptions:
        rep.findings.append(f"EXCEPTIONS in live generation: {dict(live.exceptions)}")
    if live.unknown_hooks:
        rep.warnings.append(
            f"litellm probed hook(s) the guard does not implement: {dict(live.unknown_hooks)} "
            f"(harmless while hooks stay explicit; a __getattr__ net would hide this)"
        )

    # ---- C11 / C12 observability gaps ---------------------------------- #
    if not live.stream_samples:
        rep.warnings.append(
            "C11: no streaming telemetry in guard.log. The guard cannot currently "
            "prove a streamed request delivered >1 chunk. Add a stream_integrity "
            "line to async_post_call_streaming_iterator_hook."
        )
    if not live.think_samples:
        rep.warnings.append(
            "C12: no thinking/reasoning telemetry in guard.log. With "
            "drop_params: true on all 74 deployments, a rejected "
            "chat_template_kwargs/reasoning_budget degrades SILENTLY to HTTP 200 "
            "with no thinking. Remove drop_params and assert a reasoning carrier."
        )

    # ---- D-03: provenance soup (F-11: live and history, separately) ----- #
    # v2.0 counted worlds over one merged list, so the famous "7 worlds" was
    # mostly the ATTIC log's 1990s-style configs. Still informative -- other
    # configs HAVE run on this box -- but it must never be read as a statement
    # about the process. So: count both, label both, point authority at live.
    def world_of(g: Generation):
        return (g.cap, g.acquire_timeout, g.max_hold, g.rawmap, g.base)

    lw = Counter(world_of(g) for g in gens)
    hw = Counter(world_of(g) for g in hist_gens)
    if len(lw) > 1:
        rep.warnings.append(
            f"D-03 (LIVE): {len(gens)} imports in repo/guard.log produced "
            f"{len(lw)} distinct (cap,acquire_timeout,max_hold,rawmap,base) worlds: "
            f"{dict(lw.most_common(6))}. More than one world in the LIVE file means a "
            f"bare-python3 import (build_config.sh, doctor s3) ran after the service "
            f"and wrote module defaults into the serving log. Only generation "
            f"#{live.index} is authoritative, and only if it matches the unit env "
            f"(utils/live_forensics.sh performs that cross-check)."
        )
    if hw:
        rep.warnings.append(
            f"D-03 (HISTORY, context only -- NOT a verdict): {len(hist_gens)} "
            f"imports across {[os.path.basename(h) for h in rep.history]} produced "
            f"{len(hw)} worlds: {dict(hw.most_common(6))}. v2.0 merged these into "
            f"the live count, which is how F-11 masqueraded as a 7-world provenance "
            f"problem instead of a file-set problem."
        )
    if live.rawmap == 0:
        rep.findings.append("live generation imported with rawmap=0: .env unreadable -> key resolution impossible")
    for n in live.notes:
        rep.warnings.append(f"live generation note: {n}")

    # ---- C8 / D-03b / D-17: sizing from MEASUREMENT -------------------- #
    pct = live.percentiles()
    if pct:
        if live.max_hold and pct["p99"] > hold_margin * live.max_hold:
            rep.findings.append(
                f"FALSE-RECLAIM RISK (C8): p99 slow-OK {pct['p99']}s > "
                f"{hold_margin} x max_hold {live.max_hold}s. The sweeper has no "
                f"liveness check, so it would free a slot while the call is still "
                f"running => the guard OVER-ADMITS toward NVIDIA's 16-worker wall. "
                f"Raise MAX_HOLD above {int(pct['p99'] / hold_margin) + 1}s."
            )
        elif live.max_hold:
            rep.warnings.append(
                f"C8 headroom OK: p99 {pct['p99']}s vs {hold_margin} x max_hold "
                f"{live.max_hold}s = {round(hold_margin * live.max_hold, 1)}s"
            )
        if live.acquire_timeout:
            cap = live.cap or 14
            rounds = max(1, (30 + cap - 1) // max(1, cap))
            est = rounds * pct["p95"]
            if est > live.acquire_timeout:
                rep.warnings.append(
                    f"D-17 UNDERSIZED: acquire_timeout={live.acquire_timeout:.0f}s but a "
                    f"burst-30 arrival at cap={cap} needs ~{est:.0f}s "
                    f"({rounds} rounds x p95 {pct['p95']}s) => the guard emits its own "
                    f"503 under legal load. Set MYCLAUDE_ACQUIRE_TIMEOUT >= {int(est) + 30}"
                )
    else:
        # F-11 consequence, and the stale instruction is corrected here (see
        # F-16 in the header): v2.0 said "widen --tail-lines", which cannot help
        # a live file that holds 2 lines. Sizing from history is F-16, not fixed.
        rep.warnings.append(
            "C8 UNPROVEN: 0 slow-OK samples in the LIVE generation. After F-11 this "
            "is the normal state of a freshly rotated guard.log, not a data problem: "
            "widening --tail-lines cannot help a 2-line file. MAX_HOLD is therefore a "
            "DESIGN proof (2400s vs 3x600s worst-case vision hold) until the box has "
            "served real traffic. F-16 sizing from the archive follows below, "
            "labelled HISTORY; it informs and never decides."
        )
        history_sizing(rep, live, hist_gens)

    if live.reclaims:
        rep.findings.append(
            f"SLOT RECLAIMS in live generation ({len(live.reclaims)}): {live.reclaims}. "
            f"With max_hold={live.max_hold}s the historical 1222s/60s cases cannot recur, "
            f"so any reclaim here is a GENUINE leak -> run tests/probe_cancel.py."
        )

    # ---- D-18: dateless log (F-11: a property of the FORMAT, not one file) #
    if all(g.date is None for g in gens + hist_gens):
        rep.warnings.append(
            "D-18: guard.log timestamps carry NO DATE (fmt='%H:%M:%S'); generations "
            "are inferred from 'module loaded' boundaries only. Add %Y-%m-%d. "
            "This is also why F-11 could not be fixed by sorting: with no date, "
            "200+ imports across 5 days are time-ambiguous by construction."
        )
    if rep.unparsed:
        share = (100 * rep.unparsed // rep.total_lines) if rep.total_lines else 0
        rep.warnings.append(
            f"{rep.unparsed} line(s) did not match the guard grammar "
            f"({share}% of the {rep.total_lines} examined) -- foreign writes / "
            f"truncation / interleaved journald. Above ~20% this is a GRAMMAR "
            f"problem in this tool, not noise in the log: re-read a sample of the "
            f"unmatched lines before trusting any count derived from parsed ones.")


# --------------------------------------------------------------------------- #
# Render
# --------------------------------------------------------------------------- #
def render(rep: Report, gens: List[Generation], top: int) -> None:
    W = 100
    line = "=" * W
    print(line)
    print("MyClaude GUARD FORENSICS v2.1  (read-only; secrets reported as prefix only)")
    print(line)
    print(f"live logs     : {len(rep.files)}   <- the ONLY ones a verdict may use")
    for f in rep.files:
        try:
            print(f"   {f}  ({os.path.getsize(f)} bytes)")
        except OSError:
            print(f"   {f}  (size unknown)")
    if rep.history:
        print(f"history logs  : {len(rep.history)}   <- READ (secrets) but NOT live")
        for f in rep.history:
            print(f"   {f}")
        print(f"   history generations parsed: {rep.n_history_generations} "
              f"(F-11: kept in a separate list so gens[-1] cannot silently become "
              f"last-century's)")
    if rep.skipped:
        print(f"not parsed    : {len(rep.skipped)} non-log artifact(s): "
              f"{[os.path.basename(s) for s in rep.skipped][:8]}")
    share = (100 * rep.unparsed // rep.total_lines) if rep.total_lines else 0
    print(f"lines         : scanned={rep.scanned_lines} examined={rep.total_lines} "
          f"parsed={rep.parsed} unmatched={rep.unparsed} ({share}% of examined)")
    print("   (F-14: 'examined' == parsed + unparsed. v2.0 reported scanned and")
    print("    examined as one number, inflating 'total' ~2x and halving the")
    print("    apparent unmatched share. Compare against examined, never scanned.)")
    print(f"generations   : {len(gens)} imports of concurrency_guard IN THE LIVE FILE")
    print(f"hold margin   : {rep.hold_margin_used}")

    print(f"\n-- message heads (all files, top {top}) --")
    for k, n in rep.globals_.most_common(top):
        print(f"   {n:>5}  {k}")

    print(f"\n-- normalised templates (top {top}) --")
    print("   (this is what turns 396 unreadable 'failure code' lines into a taxonomy)")
    for k, n in rep.templates_all.most_common(top):
        print(f"   {n:>5}  {k[:W - 12]}")

    print("\n-- bucket kinds --")
    print("   LIVE (verdict source):", rep.bucket_kinds_live or "none yet")
    if not rep.bucket_kinds:
        print("   ALL FILES: (none observed)")
    for k, n in rep.bucket_kinds.most_common():
        if k == "alias":
            mark = "  <-- fallback bucket"
        elif k.startswith("key"):
            mark = "  <-- per-key bucket (documented design)"
        else:
            mark = ""
        print(f"   {n:>5}  {k}{mark}")
    print("   (F-13: v2.0 tested membership of the literal 'key', which the")
    print("    guard's key1..key6 naming never satisfies. The ALL FILES table is")
    print("    context; only the LIVE line above may drive D-21.)")

    print("\n-- secret-at-rest scan (D-19, accumulates across live AND history) --")
    if not rep.secret_real:
        print("   ✅ no REAL key material in any parsed log")
    for path, hits in sorted(rep.secret_real.items()):
        print(f"   🔴 {path}: {len(hits)} occurrence(s)")
        print(f"      prefixes: {sorted(set(hits))[:8]}")
    if rep.secret_placeholder:
        print(f"   ℹ️  placeholders seen and correctly NOT flagged: {dict(rep.secret_placeholder)}")

    print("\n-- per-generation table (LIVE file only) --")
    hdr = (f"   {'#':>3} {'started_at':<15} {'cap':>4} {'acq':>5} {'hold':>6} {'raw':>4} "
           f"{'base':<13} {'lines':>6} {'drift':>6} {'slow':>5} {'rel':>4} {'recl':>5} {'exc':>4}")
    print(hdr)
    for g in gens[-min(len(gens), 40):]:
        s = g.summary()
        print(f"   {g.index:>3} {g.time[:15]:<15} {str(s['cap'] or '-'):>4} "
              f"{(('%.0f' % g.acquire_timeout) if g.acquire_timeout else '-'):>5} "
              f"{(('%.0f' % g.max_hold) if g.max_hold else '-'):>6} "
              f"{str(s['rawmap'] if s['rawmap'] is not None else '-'):>4} "
              f"{(s['base'] or '-'):<13} {s['lines']:>6} "
              f"{sum(s['drift_taxonomy'].values()):>6} {len(g.slow_latencies):>5} "
              f"{s['releases']:>4} {len(g.reclaims):>5} "
              f"{sum(s['exceptions'].values()):>4}")
    if len(gens) > 40:
        print(f"   … {len(gens) - 40} earlier generation(s) omitted (use --json for all)")
    if rep.n_history_generations:
        print(f"   + {rep.n_history_generations} HISTORY generation(s) parsed but NOT tabulated "
              f"and NOT verdict-bearing (F-11)")

    live = gens[-1] if gens else None
    if live:
        s = live.summary()
        print(f"\n-- LIVE generation #{live.index} (started {live.time}; the only one that matters) --")
        print(f"   source file    : {rep.files[0] if rep.files else '(unknown)'}")
        print(f"   cap={s['cap']} acquire_timeout={s['acquire_timeout_s']}s "
              f"max_hold={s['max_hold_s']}s rawmap={s['rawmap']} base={s['base']}")
        print(f"   guard.log path : {s['guard_log']}")
        print(f"   levels         : {s['levels']}")
        print(f"   new buckets    : {s['new_buckets']}")
        print(f"   alias peaks    : {s['alias_peaks'] or 'none'}")
        print(f"   unresolvable   : {s['unresolvable_buckets'] or 'none'}")
        print(f"   releases       : {s['releases']}   reclaims: {s['reclaims'] or 'none'}")
        print(f"   exceptions     : {s['exceptions'] or 'none'}")
        print(f"   unknown hooks  : {s['unknown_hooks'] or 'none'}")
        print(f"   orphan lines   : {s['orphan_lines']}")
        if s["slow_latency"]:
            p = s["slow_latency"]
            print(f"   slow-OK latency: n={p['n']} mean={p['mean']}s p50={p['p50']}s "
                  f"p95={p['p95']}s p99={p['p99']}s max={p['max']}s")
            print(f"      -> sizes MYCLAUDE_ACQUIRE_TIMEOUT (D-17) and validates MAX_HOLD margin (C8)")
        else:
            print("   slow-OK latency: NO SAMPLES in the LIVE generation -> C8 unproven")
            print("      (F-11/F-16: normal for a freshly rotated log; widening --tail-lines")
            print("       cannot help. MAX_HOLD stands as a design proof until load arrives.)")
        if rep.history_sizing:
            h = rep.history_sizing
            print(f"\n-- F-16 HISTORY-DERIVED SIZING (context, NOT a live verdict) --")
            print(f"   source         : HISTORY generation #{h['generation_index']} "
                  f"started {h['started_at']}")
            print(f"   world          : {tuple(h['world'])}  "
                  f"{'MATCHES live' if h['world_matches_live'] else 'DIFFERS FROM live'}")
            print(f"   slow-OK        : n={h['n']} p50={h['p50']}s p95={h['p95']}s "
                  f"p99={h['p99']}s max={h['max']}s")
            print(f"   burst-30       : {h['rounds']} rounds x p95 {h['p95']}s "
                  f"= ~{h['estimated_wait_s']}s at cap={h['cap']}")
            print(f"   live acquire   : {h['live_acquire_timeout_s']}s => "
                  f"{'UNDERSIZED vs history' if h['undersized_vs_history'] else 'headroom OK vs history'}")
            print(f"   candidates     : {h['candidates_with_samples']} history generation(s) with samples")
            print("   Only live traffic can turn this into a verdict. It changes no exit code.")
        if s["drift_taxonomy"]:
            print(f"   drift taxonomy : {s['drift_taxonomy']}")
            print("   drift templates:")
            for k, v in live.kv.items():
                if k.startswith("failure_code:"):
                    for t, n in Counter(v).most_common(3):
                        print(f"      {k.split(':', 1)[1]:<24} x{n:<4} {t[:W - 36]}")

    print("\n-- journal cross-check (D-02 is invisible in guard.log) --")
    if rep.journal_checked:
        if rep.journal_failures:
            for f in rep.journal_failures[-10:]:
                print(f"   🔴 {f}")
        else:
            print("   ✅ no 'Failed to start' / OOM / EROFS in the window read")
    else:
        print("   ⚠️  not checked")

    print("\n" + line)
    if rep.findings:
        print(f"FINDINGS ({len(rep.findings)}) -- must act:")
        for f in rep.findings:
            print(f"  🔴 {f}")
    if rep.warnings:
        print(f"WARNINGS ({len(rep.warnings)}) -- should act:")
        for w in rep.warnings:
            print(f"  ⚠️  {w}")
    if not rep.findings and not rep.warnings:
        print("🟢 CLEAN: no secrets; live generation 0 drift / 0 reclaims / "
              "0 unresolvable / 0 exceptions")
    elif not rep.findings:
        print("🟡 NO BLOCKING FINDINGS (warnings only)")
    else:
        print("🔴 BLOCKING FINDINGS PRESENT")
    print(line)


# --------------------------------------------------------------------------- #
# main
# --------------------------------------------------------------------------- #
def main() -> int:
    ap = argparse.ArgumentParser(
        description="Interpret guard.log by generation; exit 1 on findings.")
    ap.add_argument("--repo", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument("--file", action="append", default=[], help="extra log file (repeatable; "
                    "F-11: lands in HISTORY, never live)")
    ap.add_argument("--top", type=int, default=20)
    ap.add_argument("--json", metavar="PATH", help="machine-readable report for doctor/CI")
    ap.add_argument("--journal", action="store_true", help="also read journald for D-02 evidence")
    ap.add_argument("--journal-lines", type=int, default=3000)
    ap.add_argument("--unit", default="myclaude")
    ap.add_argument("--hold-margin", type=float, default=0.8,
                    help="fraction of max_hold above which p99 is FALSE-RECLAIM RISK (F-2: honoured)")
    ap.add_argument("--tail-lines", type=int, default=0,
                    help="F-9: read only the last N lines per file (0 = whole file). "
                         "Use e.g. 20000 on a memory-constrained box.")
    ap.add_argument("--include-backups", action="store_true",
                    help="F-4: opt in to parsing *.bak / *.bak.* (off by default; "
                         "F-11: they join HISTORY, never live)")
    ap.add_argument("--fail-on-warning", action="store_true", help="CI strictness")
    ap.add_argument("--quiet", action="store_true", help="findings/warnings only")
    args = ap.parse_args()

    rep = Report()
    gens: List[Generation] = []
    hgens: List[Generation] = []
    live_logs, hist_logs, nonlogs = discover_files(
        args.repo, args.file, args.include_backups)
    rep.files, rep.history, rep.skipped = live_logs, hist_logs, nonlogs
    if not live_logs and not hist_logs:
        print(f"❌ no guard.log artifacts under {args.repo} (has the proxy ever started?)",
              file=sys.stderr)
        return 2

    def consume(paths: List[str], sink: List[Generation]) -> None:
        for path in paths:
            fh = open_maybe_gzip(path, rep)
            try:
                parse_stream(fh, path, rep, sink, args.tail_lines)
            finally:
                try:
                    fh.close()  # type: ignore[union-attr]
                except Exception:
                    pass

    # F-11: two lists. History is READ (secrets and coverage accumulate on rep
    # either way) but its generations can never reach gens[-1], which is what
    # verdict(), render() and every published 'live' number consult.
    consume(live_logs, gens)
    consume(hist_logs, hgens)
    rep.n_history_generations = len(hgens)
    if args.journal:
        check_journal(rep, args.unit, args.journal_lines)
    verdict(rep, gens, args.hold_margin, hgens)

    if not args.quiet:
        render(rep, gens, args.top)
    else:
        for f in rep.findings:
            print(f"🔴 {f}")
        for w in rep.warnings:
            print(f"⚠️  {w}")

    if args.json:
        doc = {
            "tool": "guard_forensics", "version": "2.1",
            "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "files": rep.files, "history_files": rep.history,
            "skipped_nonlogs": rep.skipped,
            "scanned_lines": rep.scanned_lines,
            "total_lines": rep.total_lines, "parsed": rep.parsed, "unparsed": rep.unparsed,
            "truncated_files": rep.truncated_files, "coverage_gaps": rep.coverage_gaps,
            "message_heads": dict(rep.globals_),
            "templates": dict(rep.templates_all.most_common(200)),
            "bucket_kinds": dict(rep.bucket_kinds),
            "bucket_kinds_live": dict(rep.bucket_kinds_live),
            "n_history_generations": rep.n_history_generations,
            "secret_real": {k: sorted(set(v)) for k, v in rep.secret_real.items()},
            "secret_placeholder": dict(rep.secret_placeholder),
            "hold_margin_used": rep.hold_margin_used,
            "history_sizing": rep.history_sizing,
            "generations": [g.summary() for g in gens],
            "live_generation_index": gens[-1].index if gens else None,
            "journal_checked": rep.journal_checked,
            "journal_failures": rep.journal_failures,
            "findings": rep.findings, "warnings": rep.warnings,
            "verdict": "FAIL" if rep.findings else ("WARN" if rep.warnings else "PASS"),
        }
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(doc, fh, indent=2, default=str)
        print(f"report -> {args.json}")

    if rep.findings:
        return 1
    if args.fail_on_warning and rep.warnings:
        return 3
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as exc:  # never let a forensic tool die on its subject
        print(f"❌ guard_forensics itself failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        print("   (the log is untouched; re-run with --file pointing at a copy)", file=sys.stderr)
        sys.exit(2)
