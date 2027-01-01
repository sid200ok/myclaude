#!/usr/bin/env python3
# =============================================================================
# utils/public_gate.py -- is this PUBLIC tree safe to stay published?
# Read-only. Stdlib only. Never prints a credential value.
#
# MEASURED CONTEXT: the repository is PUBLIC (gh repo view). An earlier era
# committed credential material. So the question is not "should we publish" but
# "are the LIVE keys the exposed ones". Rotation makes that material dead; this
# gate MEASURES it. The exact-value history scan is the check that matters.
#
# FOUR DEFECTS IN EARLIER VERSIONS, each named by a measurement.
#
#  (1) A DEAD CALL HUNG THE SCAN. `git cat-file --batch` reads object names from
#      STDIN. A bare call with no input waited forever -- the operator's Ctrl+C
#      traceback named that exact line. EVERY --batch call here passes inp=, and
#      every subprocess carries a timeout inside a wall-clock budget.
#
#  (2) AN EXIT CODE WAS READ AS A VERDICT. A FAIL printed, SIGINT landed, and the
#      caller reported rc=0. A security verdict must not be erasable by a signal.
#      Callers must REQUIRE the literal token PUBLIC_GATE=SAFE. INTERRUPTED,
#      TIMEOUT and BUDGET_EXCEEDED each print their own token and exit 3.
#
#  (3) A WORD LIST CANNOT CLASSIFY FIXTURES. .env.example ships tokens with NO
#      marker word (YOUR_KEY_HERE uses underscores, not hyphens), so a template
#      was reported as a leak. Classification is now STRUCTURAL as well:
#      distinct characters and a masked shape. A repeated-character fixture has
#      1-4 distinct chars; a real key has ~40. The shape is PRINTED, masked, so a
#      human can decide in one glance without ever seeing the value.
#
#  (4) THE HEURISTIC WAS A HARD FAIL. It is not. A tracked token is a FAIL only
#      when it EQUALS a live credential -- that is a real leak. Anything else
#      non-fixture is REVIEW, which is UNKNOWN, never a silent pass and never a
#      false block. Publication depends on the EXACT history check, which no
#      marker or shape can fool.
#
# WHY NOT `git log -S <key>`
#   That puts the credential in ARGV where `ps` can read it. Names go in on
#   STDIN; values stay in this process. --batch-all-objects also covers
#   UNREACHABLE objects, which a reflog walk would miss.
#   MEASURED census: 1292 blobs, 38 MiB, none over 8 MiB -- seconds, not minutes.
#
# EXIT 0 SAFE | 1 BLOCKED | 3 UNKNOWN / REVIEW / INTERRUPTED / TIMEOUT / BUDGET
# SELFTEST: python3 utils/public_gate.py --selftest  (includes a REAL scan)
# BUDGET:   MYCLAUDE_PUBLIC_GATE_BUDGET seconds, default 300
# =============================================================================
import hashlib, os, re, subprocess, sys, tempfile, time

MAX_BLOB = 8 * 1024 * 1024
CHUNK = 200
GIT_TIMEOUT = 120
BUDGET = float(os.environ.get("MYCLAUDE_PUBLIC_GATE_BUDGET", "300"))
START = time.monotonic()

WORDS = re.compile(
    r"placeholder|replace[-_]with|your[-_]|here|changeme|test|real|fake|dummy"
    r"|example|sample|x{3,}|not[-_]a[-_]key|invalid|todo|fill|insert|paste", re.I)
REAL = re.compile(r"^(?:nvapi-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9_-]{20,})$")
SHAPE = re.compile(rb"(nvapi-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9_-]{20,})")
FIXTURE_DISTINCT = 4
# D-154: the LIVE test must be NARROW. is_real() decides which .env values are
# scanned against git history, and it used fixture() -- whose word list matches
# test|real|here|example ANYWHERE in the value. A high-entropy LIVE key that
# happens to contain one of those substrings was classified as a fixture and
# NEVER SCANNED. The scan publication depends on must not be gateable by a
# heuristic. Templates are recognised by EXPLICIT markers plus the repeated-
# character structure; the broad word list stays in fixture(), which only
# drives the tracked-file REVIEW heuristic, where a false positive costs a
# glance rather than a missed leak.
NARROW = re.compile(r"placeholder|replace[-_]with|your[-_]key|changeme", re.I)


class Budget(Exception):
    pass


def left():
    return BUDGET - (time.monotonic() - START)


def git(*a, inp=None, timeout=None):
    """Bounded. --batch ALWAYS receives stdin; a bare call would hang."""
    if left() <= 0:
        raise Budget()
    t = min(timeout or GIT_TIMEOUT, max(1.0, left()))
    p = subprocess.run(["git"] + list(a), input=inp, capture_output=True, timeout=t)
    return p.returncode, p.stdout


def masked(tok):
    """Character-class shape. Reveals structure, never the value."""
    pre, _, rest = tok.partition("-")
    return pre + "-" + "".join(
        "X" if c.isupper() else ("x" if c.islower() else ("9" if c.isdigit() else c))
        for c in rest)


def fixture(tok):
    """STRUCTURAL first, words second. Returns a reason, or None."""
    if WORDS.search(tok):
        return "word-marker"
    rest = tok.partition("-")[2]
    d = len(set(rest))
    if d <= FIXTURE_DISTINCT:
        return "repeated-char(distinct=%d)" % d
    return None


def env_credentials(path=".env"):
    out = {}
    if not os.path.isfile(path):
        return out
    raw = open(path, "rb").read().decode("utf-8-sig", "replace")
    for line in raw.replace("\r\n", "\n").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k, v = k.strip(), v.strip().strip('"').strip("'")
        if k.startswith("NVIDIA_API_KEY_") or k == "LITELLM_MASTER_KEY":
            out[k] = v
    return out


def is_real(v):
    if not REAL.match(v):
        return False
    if NARROW.search(v):
        return False
    return len(set(v.partition("-")[2])) > FIXTURE_DISTINCT


def all_blobs():
    rc, out = git("cat-file", "--batch-all-objects",
                  "--batch-check=%(objectname) %(objecttype) %(objectsize)")
    if rc != 0:
        return None, 0
    keep, skipped = [], 0
    for line in out.decode("ascii", "replace").splitlines():
        p = line.split()
        if len(p) != 3 or p[1] != "blob":
            continue
        try:
            size = int(p[2])
        except ValueError:
            continue
        if size > MAX_BLOB:
            skipped += 1
            continue
        keep.append(p[0])
    return keep, skipped


def blob_hits(shas, needles, quiet=True):
    hits = {n: 0 for n in needles}
    total = len(shas)
    for i in range(0, total, CHUNK):
        if left() <= 0:
            raise Budget()
        part = shas[i:i + CHUNK]
        rc, buf = git("cat-file", "--batch", inp=("\n".join(part) + "\n").encode())
        if rc != 0:
            return None
        pos = 0
        while pos < len(buf):
            nl = buf.find(b"\n", pos)
            if nl < 0:
                break
            header = buf[pos:nl].decode("ascii", "replace").split()
            pos = nl + 1
            if len(header) != 3:
                continue
            try:
                size = int(header[2])
            except ValueError:
                continue
            body = buf[pos:pos + size]
            pos += size + 1
            for n in needles:
                if n in body:
                    hits[n] += 1
        if not quiet:
            print("      scanned %d/%d blobs  (%.0fs left)"
                  % (min(i + CHUNK, total), total, left()), flush=True)
    return hits


def main():
    fails = unknown = 0

    def ok(m):
        print("   OK      " + m, flush=True)

    def bad(m):
        nonlocal fails
        fails += 1
        print("   FAIL    " + m, flush=True)

    def unk(m):
        nonlocal unknown
        unknown += 1
        print("   REVIEW  " + m, flush=True)

    print("== public gate (read-only; no value is ever printed) ==", flush=True)

    rc, _ = git("check-ignore", ".env")
    ok(".env is gitignored") if rc == 0 else bad(".env is NOT gitignored")
    rc, _ = git("ls-files", "--error-unmatch", ".env")
    ok(".env is not tracked") if rc != 0 else bad(".env IS TRACKED")

    if os.path.isfile(".env"):
        mode = oct(os.stat(".env").st_mode & 0o777)
        ok(".env mode 600") if mode == "0o600" else bad(".env mode " + mode)
    else:
        unk(".env absent -- live credentials cannot be compared to history")

    creds = env_credentials()
    live = {k: v for k, v in creds.items() if is_real(v)}
    liveset = {v.encode() for v in live.values()}
    print("   live credential slots: %d (names only: %s)"
          % (len(live), ", ".join(sorted(live)) or "none"), flush=True)

    rc, out = git("ls-files")
    files = [f for f in out.decode("utf-8", "replace").splitlines() if f]
    baks = [f for f in files if ".env.bak" in f]
    bad(".env backup tracked: " + ", ".join(baks)) if baks else ok("no .env backup tracked")

    leaks, reviews, fixtures = [], [], 0
    for f in files:
        if not os.path.isfile(f):
            continue
        try:
            data = open(f, "rb").read()
        except OSError:
            continue
        for m in SHAPE.finditer(data):
            raw = m.group(1)
            tok = raw.decode("ascii", "replace")
            where = "%s:%d" % (f, data[:m.start()].count(b"\n") + 1)
            sha8 = hashlib.sha256(raw).hexdigest()[:8]
            if raw in liveset:
                leaks.append("%s sha8=%s EQUALS A LIVE CREDENTIAL" % (where, sha8))
                continue
            why = fixture(tok)
            if why:
                fixtures += 1
                continue
            reviews.append("%s len=%d distinct=%d sha8=%s %s"
                           % (where, len(tok), len(set(tok.partition("-")[2])),
                              sha8, masked(tok)))
    if leaks:
        bad("LIVE credential found in tracked file(s):")
        for x in leaks:
            print("      " + x, flush=True)
    else:
        ok("no tracked token equals a live credential (%d fixture(s) recognised)" % fixtures)
    if reviews:
        unk("%d non-fixture token(s) need a human glance (masked shape below):" % len(reviews))
        for x in reviews[:20]:
            print("      " + x, flush=True)

    if not live:
        unk("no LIVE credential readable -- history comparison not possible")
    else:
        shas, skipped = all_blobs()
        if shas is None:
            unk("cannot enumerate git objects")
        else:
            print("   streaming %d blob(s), skipped_over_8MiB=%d"
                  % (len(shas), skipped), flush=True)
            hits = blob_hits(shas, liveset, quiet=False)
            if hits is None:
                unk("cannot stream git blobs")
            else:
                total = sum(hits.values())
                for k in sorted(live):
                    print("      %-22s blobs_in_history=%d"
                          % (k, hits.get(live[k].encode(), 0)), flush=True)
                if total == 0:
                    ok("NO live credential in ANY git object -- rotation verified")
                else:
                    bad("%d blob(s) contain a LIVE credential. The repo is PUBLIC: "
                        "rotate first, then re-run." % total)
                if skipped:
                    unk("%d blob(s) over 8 MiB were not scanned" % skipped)

    for f in ("LICENSE", "NOTICE"):
        ok(f + " present") if os.path.isfile(f) else bad(f + " missing")

    rc, out = git("status", "--porcelain")
    s = out.decode("utf-8", "replace").strip()
    ok("tree clean") if not s else bad("tree dirty: " + s.replace("\n", "; ")[:160])
    rc, out = git("rev-list", "--count", "origin/master..HEAD")
    n = out.decode("utf-8", "replace").strip()
    ok("fully pushed") if rc == 0 and n == "0" else bad("unpushed commits: " + (n or "UNKNOWN"))

    print("PUBLIC_GATE=%s" % ("BLOCKED" if fails else ("UNKNOWN" if unknown else "SAFE")),
          flush=True)
    return 1 if fails else (3 if unknown else 0)



# ---------------------------------------------------------------------------
# --exposure : LOCAL credential exposure (the gap the git gate cannot see).
# main() answers "is the PUBLIC tree safe". It does NOT answer "did a live key
# leave this box by another route": shell history, a paste into a chat, an
# uploaded transcript. MEASURED GAP: two live-shaped nvapi- tokens were typed
# into curl argv in a session transcript; the git scan reported SAFE (0 blobs)
# and a history-only scan reported EXPOSURE=NO, because neither read the
# transcript. A gate that cannot see the route is decoration (F-3).
#
# Prints SLOT NAMES, sha8 fingerprints and COUNTS. Never a value, never a
# masked shape of a live key. .env itself and 0600 backups under the state dir
# are EXPECTED holders, not exposure -- classified separately.
#
# EXIT 0 NONE | 1 CRITICAL (live key in a non-.env, non-backup file)
#      3 REVIEW (only non-live credential-shaped tokens) | 2 usage
# USAGE: public_gate.py --exposure [PATH ...]   extra paths = transcript exports
SKIP_DIRS = {".git", "venv", "vendor", "ext", "paperclip", "hallmark",
             "__pycache__", "attic", "github-mcp-server", "node_modules"}
MAX_SCAN = 4 * 1024 * 1024


def exposure(extra=()):
    creds = env_credentials()
    live = {v.encode(): k for k, v in creds.items() if v}
    if not live:
        print("EXPOSURE=UNKNOWN (no .env credentials readable)", flush=True)
        return 3
    state = os.path.realpath(os.environ.get(
        "MYCLAUDE_STATE_DIR", os.path.expanduser("~/.local/state/myclaude")))
    envpath = os.path.realpath(".env")

    paths, seen = [], set()

    def add(p):
        try:
            rp = os.path.realpath(p)
        except OSError:
            return
        if rp in seen or not os.path.isfile(rp):
            return
        seen.add(rp)
        paths.append(rp)

    for h in ("~/.bash_history", "~/.zsh_history", "~/.python_history",
              "~/.local/share/fish/fish_history", "~/.mysql_history"):
        add(os.path.expanduser(h))
    for e in extra:
        add(e)
    for root, dirs, files in os.walk("."):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS and not d.startswith(".")]
        for f in files:
            add(os.path.join(root, f))

    crit, expected, other = {}, {}, 0
    for p in paths:
        try:
            if os.path.getsize(p) > MAX_SCAN:
                continue
            data = open(p, "rb").read()
        except OSError:
            continue
        rel = os.path.relpath(p)
        for m in SHAPE.finditer(data):
            tok = m.group(1)
            if tok in live:
                slot = live[tok]
                sha8 = hashlib.sha256(tok).hexdigest()[:8]
                is_env = (p == envpath)
                is_bak = os.path.realpath(os.path.dirname(p)).startswith(state)
                bucket = expected if (is_env or is_bak) else crit
                e = bucket.setdefault(slot, {"n": 0, "sha8": sha8, "files": []})
                e["n"] += 1
                if rel not in e["files"]:
                    e["files"].append(rel)
            elif fixture(tok.decode("ascii", "replace")) is None:
                other += 1

    print("== local exposure (slot names + sha8 only; no value printed) ==", flush=True)
    print("   files scanned: %d   live slots: %d" % (len(paths), len(live)), flush=True)
    for slot in sorted(expected):
        e = expected[slot]
        print("   EXPECTED %-22s n=%d sha8=%s  (.env / 0600 backup)"
              % (slot, e["n"], e["sha8"]), flush=True)
    for slot in sorted(crit):
        e = crit[slot]
        print("   CRITICAL %-22s n=%d sha8=%s" % (slot, e["n"], e["sha8"]), flush=True)
        for f in e["files"][:6]:
            print("        in: %s" % f, flush=True)
    if other:
        print("   REVIEW   %d non-live credential-shaped token(s) -- not this box's keys"
              % other, flush=True)
    print("   NOT COVERED: a chat transcript held only by a third party. If a live", flush=True)
    print("   key was pasted there, treat it as compromised regardless of this scan.", flush=True)
    if crit:
        print("EXPOSURE=CRITICAL", flush=True)
        return 1
    if other:
        print("EXPOSURE=REVIEW", flush=True)
        return 3
    print("EXPOSURE=NONE", flush=True)
    return 0

def selftest():
    f = 0

    def chk(label, got, want):
        nonlocal f
        good = got == want
        if not good:
            f += 1
        print("   %-6s %-38s got=%s want=%s" % ("OK" if good else "FAIL", label, got, want))

    print("== public gate selftest ==", flush=True)
    chk("hyphen placeholder is fixture", fixture("nvapi-placeholder-replace-with-your-key-1") is not None, True)
    chk("UNDERSCORE template is fixture", fixture("nvapi-YOUR_KEY_HERE_12345678") is not None, True)
    chk("repeated-X fixture recognised", fixture("nvapi-" + "X" * 20) is not None, True)
    chk("TEST fixture recognised", fixture("nvapi-TESTTESTTESTTESTTESTTEST") is not None, True)
    chk("live-shaped is NOT fixture", fixture("nvapi-" + "Qw7xR2mK9pL4vN8sT3jH6bY5cZ1aD0eF") is None, True)
    chk("live-shaped is_real", is_real("nvapi-" + "Qw7xR2mK9pL4vN8sT3jH6bY5cZ1aD0eF"), True)
    chk("short token is NOT real", is_real("nvapi-short"), False)
    # D-154: a LIVE key must survive the live test even when it contains a
    # marker substring by chance, or the history scan silently skips it.
    chk("live with 'test' IS scanned",
        is_real("nvapi-Qw7xtestR2mK9pL4vN8sT3jH6bY5cZ1a"), True)
    chk("live with 'real' IS scanned",
        is_real("nvapi-Qw7xrealR2mK9pL4vN8sT3jH6bY5cZ1a"), True)
    chk("live with 'here' IS scanned",
        is_real("nvapi-Qw7xhereR2mK9pL4vN8sT3jH6bY5cZ1a"), True)
    chk("template still excluded",
        is_real("nvapi-placeholder-replace-with-your-key-1"), False)
    chk("repeated fixture still excluded",
        is_real("nvapi-TESTTESTTESTTESTTESTTEST"), False)
    chk("mask hides the value", "Qw7x" in masked("nvapi-" + "Qw7xR2mK9pL4vN8sT3jH6bY5cZ1aD0eF"), False)
    chk("mask keeps the prefix", masked("nvapi-Qw7xR2mK").startswith("nvapi-"), True)
    # D-155: structural, and it can fail. If a future edit plants a full
    # live-shaped literal in this file, the gate flags ITSELF and can never
    # print SAFE. Assert the source plants none. Fixture-shaped vectors are
    # allowed; a non-fixture one is the defect.
    own = open(os.path.abspath(__file__), "rb").read()
    planted = [m.group(1) for m in SHAPE.finditer(own)
               if fixture(m.group(1).decode("ascii", "replace")) is None]
    chk("own source plants no live-shaped literal", len(planted), 0)

    # BEHAVIOURAL: a real scan must COMPLETE. v1 hung here on a bare --batch.
    print("   -- behavioural: a real scan must finish, not hang --", flush=True)
    d = tempfile.mkdtemp(prefix="pgself.", dir="/tmp")
    cwd = os.getcwd()
    try:
        needle = ("nvapi-" + "Zz9" * 15).encode()
        subprocess.run(["git", "init", "-q", d], capture_output=True, timeout=30)
        open(os.path.join(d, "f.txt"), "wb").write(b"x\n" + needle + b"\n")
        subprocess.run(["git", "-C", d, "add", "-A"], capture_output=True, timeout=30)
        subprocess.run(["git", "-C", d, "-c", "user.email=a@b", "-c", "user.name=A",
                        "commit", "-qm", "i"], capture_output=True, timeout=30)
        os.chdir(d)
        shas, _ = all_blobs()
        hits = blob_hits(shas or [], {needle})
        chk("scan completed (no hang)", hits is not None, True)
        chk("planted needle found", (hits or {}).get(needle, 0) >= 1, True)
        absent = b"nvapi-" + b"Yy8" * 15
        chk("absent needle is zero",
            (blob_hits(shas or [], {absent}) or {}).get(absent, -1), 0)
    except Exception as e:
        chk("behavioural arm ran", "%s: %s" % (type(e).__name__, str(e)[:60]), "no exception")
    finally:
        os.chdir(cwd)
        subprocess.run(["rm", "-rf", "--", d], capture_output=True, timeout=30)
    print("PUBLIC_GATE_SELFTEST=%s" % ("PASS" if f == 0 else "FAIL"), flush=True)
    return 0 if f == 0 else 1


if __name__ == "__main__":
    try:
        if sys.argv[1:] and sys.argv[1] == "--selftest":
            raise SystemExit(selftest())
        if sys.argv[1:] and sys.argv[1] == "--exposure":
            raise SystemExit(exposure(sys.argv[2:]))
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("PUBLIC_GATE=INTERRUPTED", flush=True)
        raise SystemExit(3)
    except Budget:
        print("PUBLIC_GATE=BUDGET_EXCEEDED", flush=True)
        raise SystemExit(3)
    except subprocess.TimeoutExpired:
        print("PUBLIC_GATE=TIMEOUT", flush=True)
        raise SystemExit(3)
