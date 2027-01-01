#!/usr/bin/env bash
# =============================================================================
# utils/nginx_lint.sh -- render the nginx config each writer EMITS and lint it
# with nginx itself. Read-only against the repo; writes only inside a scratch.
#
# WHY THIS FILE EXISTS
#   An allowlist patch once inserted `location / { return 404; }` INSIDE the
#   admin regex block in myclaude.sh, because the patcher anchored on the line
#   containing the regex -- which is the OPENING BRACE of a multi-line block.
#   nginx rejects a prefix location nested in a regex location:
#     [emerg] location "/" is outside location "^/(admin|config|keys|spend|ui)"
#   THREE checks passed over that invalid artefact:
#     1. brace balance -- unchanged, because the inserted line is self-balanced.
#        Balance proves COUNT, not STRUCTURE; it is blind to nesting.
#     2. bash -n -- the config lives inside a heredoc the shell never parses.
#     3. a grep for the directive's PRESENCE, never its PLACEMENT.
#   For a config generator the only meaningful gate is to RENDER the output and
#   LINT IT WITH THE TARGET PARSER. That is what this does.
#
# BOTH heredocs are extracted, not just the server block. LIMIT_EOF carries the
# map + limit_req_zone whose KEY is load-bearing (D-05): Claude Code sends
# x-api-key, and a zone keyed on $http_authorization alone is silently skipped.
# Synthesising a substitute zone would lint placement while leaving the real
# contract untested.
#
# v2 (2026-12-31), two changes earned by a MEASURED failure:
#   L-1 DISCOVERY NO LONGER REQUIRES THE WORD `cat`. The old pattern was
#       r'cat\s*<<-?\s*[\'"]?DELIM[\'"]?\b'. It matches `cat << LIMIT_EOF | tee`
#       but MISSES `sudo tee FILE <<LIMIT_EOF` and `cat > FILE <<LIMIT_EOF`
#       (both proven in a sandbox). A writer that legitimately changes its
#       redirection shape then reports "opener count 0" -- a defect in the
#       READER, reported as a defect in the WRITER. Discovery now keys on the
#       heredoc OPERATOR + DELIMITER anywhere on the line. The exactly-one
#       requirement is UNCHANGED, so this cannot pass vacuously.
#   L-2 A FAILED DISCOVERY MUST SHOW WHAT IT READ. "opener count 0" named a
#       number and nothing else, so the operator could not tell whether the
#       writer changed shape or the file was mangled. This is the same
#       discarded-diagnosis class as D-136/D-141. On any discovery failure the
#       tool now prints the heredoc operators it DID find (bounded), so the
#       cause is visible in one run instead of another turn.
#
# EXIT CODES
#   0 every writer renders and lints clean
#   1 a writer failed to render, left variables unexpanded, or nginx rejected it
#   2 usage
#   3 nginx absent -- NOT OBSERVED, never reported as clean
#
# SAFETY
#   Never touches /etc, never reloads nginx, never runs the installer. The
#   scratch is created with TMPDIR=/tmp so a foreign TMPDIR cannot redirect it.
# =============================================================================
set -uo pipefail

REPO="${MYCLAUDE_REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}"
WRITERS=("install.sh" "myclaude.sh")

case "${1:-}" in
  -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} /^[[:space:]]*$/{print;next} {exit}' "$0"; exit 0 ;;
  "") : ;;
  *) printf 'unknown arg: %s\n' "$1" >&2; exit 2 ;;
esac

command -v nginx >/dev/null 2>&1 || {
  printf 'NOT OBSERVED: nginx is absent, so no config can be linted.\n' >&2
  printf 'Install nginx, or run this on a host where install.sh has run.\n' >&2
  exit 3
}

PY="$REPO/venv/bin/python"
[ -x "$PY" ] || PY="$(type -P python3 2>/dev/null || echo /usr/bin/python3)"

TMPDIR=/tmp "$PY" - "$REPO" "${WRITERS[@]}" <<'PYLINT'
import os, re, socket, subprocess, sys, tempfile

repo = sys.argv[1]
writers = sys.argv[2:]

def freeport():
    """Kernel-assigned, so the lint never collides with a live listener."""
    s = socket.socket(); s.bind(("", 0)); p = s.getsockname()[1]; s.close()
    return p

def heredoc(lines, delim):
    """Return the body of the DELIM heredoc, or (None, reason).

    L-1: keyed on the OPERATOR + DELIMITER, not on the word `cat`. Accepts
    `cat << D`, `cat <<D`, `cat <<'D'`, `cat <<-D`, `tee F <<D`, `cat > F <<D`.
    Still requires EXACTLY ONE opener and a terminator line.
    """
    rx = re.compile(r'<<-?\s*[\'"]?' + re.escape(delim) + r'[\'"]?(\s|$|\|)')
    op = [i for i, l in enumerate(lines) if rx.search(l)]
    if len(op) != 1:
        return None, "opener count %d" % len(op)
    end = next((j for j in range(op[0] + 1, len(lines))
                if lines[j].strip() == delim), None)
    if end is None:
        return None, "no terminator"
    return "\n".join(lines[op[0] + 1:end]), None

def show_operators(lines, name):
    """L-2: print what the reader actually saw. Bounded, never silent."""
    hits = [(i + 1, l.strip()) for i, l in enumerate(lines) if "<<" in l]
    if not hits:
        print("       %s contains NO '<<' heredoc operator at all" % name)
        return
    print("       heredoc operators found in %s (first 8):" % name)
    for n, l in hits[:8]:
        print("         %5d: %s" % (n, l[:150]))

# I-15: WRITER PARITY. install.sh's own comment claimed the two nginx blocks
# "MUST stay byte-identical"; nothing enforced it and they DIVERGED (30r/m
# burst10 vs 240r/m burst60). Comments and formatting differ BY DESIGN (one
# writer uses a quoted heredoc), so compare DIRECTIVES, not bytes.
# Negative control proven: burst=10 and rate=30 are both detected.
rendered = {}


def _directives(body, np_=40001, bp_=40002):
    s = body.replace("\\$", "$")
    for k, v in (("${NGINX_PORT}", np_), ("$NGINX_PORT", np_),
                 ("${LITELLM_PORT}", bp_), ("$LITELLM_PORT", bp_)):
        s = s.replace(k, str(v))
    s = re.sub(r"(?m)#.*$", "", s)
    s = re.sub(r"\s+", " ", s)
    return [t.strip() for t in re.split(r"[;{}]", s) if t.strip()]
T = tempfile.mkdtemp(dir="/tmp")
ok = True
try:
    for name in writers:
        path = os.path.join(repo, name)
        if not os.path.isfile(path):
            print("  SKIP %s: absent" % name); continue
        lines = open(path, encoding="utf-8").read().splitlines()

        server, e1 = heredoc(lines, "NGINX_EOF")
        limit,  e2 = heredoc(lines, "LIMIT_EOF")
        if e1 or e2:
            print("  FAIL %s: NGINX_EOF=%s LIMIT_EOF=%s"
                  % (name, e1 or "ok", e2 or "ok")); ok = False
            show_operators(lines, name)
            continue

        # An UNQUOTED heredoc escapes \$ so the shell emits a literal $.
        # install.sh quotes LIMIT_EOF (no escapes); myclaude.sh does not.
        # Unescaping is a no-op on the quoted form, so one rule covers both.
        server = server.replace("\\$", "$")
        limit  = limit.replace("\\$", "$")

        rendered[name] = (limit, server)   # I-15: pre-substitution bodies
        np_, bp_ = freeport(), freeport()
        for k, v in (("${NGINX_PORT}", np_), ("$NGINX_PORT", np_),
                     ("${LITELLM_PORT}", bp_), ("$LITELLM_PORT", bp_)):
            server = server.replace(k, str(v))
            limit  = limit.replace(k, str(v))

        # D-82: shell vars are UPPERCASE; nginx's own are lowercase.
        # The previous pattern was [A-Za-z_][A-Za-z0-9_]* and it flagged
        # $host, $remote_addr, $scheme, $proxy_add_x_forwarded_for,
        # $http_x_api_key, $http_authorization and $myclaude_client_key as
        # "unexpanded". Those are nginx RUNTIME variables: nginx evaluates
        # them per request and they MUST appear literally in the output.
        # The writer only expands SHELL variables, which are UPPERCASE here
        # (NGINX_PORT, LITELLM_PORT). The ad-hoc harness used [A-Z_]+ and
        # passed; widening it to both cases is what introduced the FAIL.
        left = sorted(set(re.findall(r'\$\{?[A-Z_][A-Z0-9_]*\}?',
                                     server + limit)))
        if left:
            print("  FAIL %s: unexpanded SHELL variables %s" % (name, left))
            ok = False; continue

        # Absence is only half the check. Prove nginx's runtime variables
        # SURVIVED the \$ unescaping, so an over-eager substitution cannot
        # pass by stripping them. This is a named CONTRACT, independent of
        # the regex above -- not a restatement of it.
        need_srv = ["$host", "$remote_addr", "$scheme",
                    "$proxy_add_x_forwarded_for"]
        need_lim = ["$http_x_api_key", "$myclaude_client_key"]
        gone = [v for v in need_srv if v not in server]
        gone += [v for v in need_lim if v not in limit]
        if gone:
            print("  FAIL %s: nginx runtime variables LOST %s" % (name, gone))
            ok = False; continue
        print("  OK   %s: shell vars expanded, nginx runtime vars intact" % name)

        # Every writable path nginx touches during -t is inside the scratch,
        # so an unprivileged run cannot fail on /run/nginx.pid or /var/log.
        conf = (
            "worker_processes 1;\n"
            "events { worker_connections 16; }\n"
            "http {\n"
            "  access_log off;\n"
            "  client_body_temp_path %s/cb;\n"
            "  proxy_temp_path %s/px;\n"
            "  fastcgi_temp_path %s/fc;\n"
            "  uwsgi_temp_path %s/uw;\n"
            "  scgi_temp_path %s/sc;\n" % (T, T, T, T, T)
            + limit + "\n" + server + "\n}\n"
        )
        f = os.path.join(T, name.replace(".sh", "") + ".conf")
        open(f, "w", encoding="utf-8").write(conf)

        r = subprocess.run(
            ["nginx", "-t", "-g", "pid %s/n.pid; error_log %s/n.err;" % (T, T),
             "-c", f], capture_output=True, text=True)
        good = r.returncode == 0
        ok = ok and good
        print("  %s %-12s nginx -t rc=%s" % ("OK  " if good else "FAIL", name,
                                             r.returncode))
        for l in (r.stdout + r.stderr).splitlines():
            if l.strip():
                print("       " + l)
finally:
    subprocess.run(["rm", "-rf", "--", T])

# I-15: the parity verdict. Only compare writers that actually rendered.
if len(rendered) >= 2:
    _names = sorted(rendered)
    _base = _directives(rendered[_names[0]][0]) + _directives(rendered[_names[0]][1])
    for _n in _names[1:]:
        _cmp = _directives(rendered[_n][0]) + _directives(rendered[_n][1])
        if _cmp == _base:
            print("  OK   writer parity: %s == %s (%d directives)"
                  % (_n, _names[0], len(_base)))
        else:
            ok = False
            print("  FAIL writer parity: %s != %s" % (_n, _names[0]))
            for _d in _base:
                if _d not in _cmp:
                    print("       only in %s: %s" % (_names[0], _d))
            for _d in _cmp:
                if _d not in _base:
                    print("       only in %s: %s" % (_n, _d))
elif rendered:
    print("  SKIP writer parity: only one writer rendered")
print("RENDER_LINT=%s" % ("PASS" if ok else "FAIL"))
sys.exit(0 if ok else 1)
PYLINT
