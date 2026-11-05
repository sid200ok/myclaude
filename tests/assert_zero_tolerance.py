#!/usr/bin/env python3
# =============================================================================
# tests/assert_zero_tolerance.py -- MyClaude zero-tolerance gate.  v1.2.2
# Date: 2026-10-31
#
# v1.2.2 -- the fallback block is LOCATED and its shape is MEASURED.
#   v1.2.1 ran, parsed, and correctly REFUSED:
#     parser evidence: deployments=74 aliases=16 thinking_resolved=74/74
#                      thinking_true=74 drop_params=74 fallbacks@None src=0 targets=0
#     SELFCHK: 0 fallback sources parsed / fallbacks: block location unresolved
#   Five of six audited structures were proven to reach real data; the sixth
#   could not be found.  That refusal is the instrument working -- the first
#   gate in this repo that caught its own vacuous parse instead of printing a
#   confident wrong answer -- and the evidence it printed is what fixed it.
#   Changes:
#   (a) the two hardcoded candidate paths are gone, along with the dotted-path
#       helper they used.  locate_fallbacks() walks the tree and returns
#       (path, type, length, value) for every 'fallbacks' key; find_fallbacks()
#       screens by shape and requires exactly one well-formed hit.  A candidate
#       list is a general rule over an unbounded domain and fails toward "found
#       nothing"; a scan cannot go stale.  Per-deployment `fallbacks` (a list of
#       plain strings) is rejected WITH ITS SHAPE PRINTED, not silently skipped.
#   (b) the refusal now prints its findings before returning 4.  v1.2.1 computed
#       the fatal that names every path, stored it, and discarded it -- so the
#       gate that caught its own vacuity still left the operator guessing.
#   (c) every string-presence post-condition in the patcher is RETIRED, not
#       refined.  Five false-fires, one mechanism: string presence is not a
#       structural property.  Comments create no FunctionDef nodes; prose
#       creates substrings.  One AST check replaces all of them.
#   MEASURED, no longer inferred: drop_params=74==deployments=74 confirms
#   gen_scenes.py entry() hardcodes it for every deployment (correction 1), and
#   thinking_resolved=74/74 confirms assertion 9's key shape reaches the data
#   (correction 3) -- reading the nested extra_body form would have given 0/74,
#   which is the vacuous-pass signature assertion 9 itself names.  The fallback
#   block: 6 sources, 4 string targets each, under router_settings, owned by
#   config_base.yaml.  Expected: src=6, targets=7 distinct, 2 leaf workers,
#   ~6 STANDALONE warnings (scene 6's routers/workers, reachable only by
#   explicit alias selection -- by design, hence warning not violation).
#
# v1.2.1 -- v1.2 did not run. Unbalanced parens at line 662 (SyntaxError: '(' was
# never closed) in a three-line print() whose closing ')' sat inside a string
# literal. The wrapper's AST gate ran after the write and its `|| exit 1` never
# fired, so --selfcheck, --json and both readers ran against an unparseable file
# and cost three turns. Four changes, all mechanical rather than careful:
#   1. text containing ')' is never concatenated inside a call's parens (a1)
#   2. no list comprehension inside an f-string replacement field: 3.14 allows it
#      under PEP 701, the repo floor is 3.11, which does not (a2, a3)
#   3. ast.parse runs IN THE WRITER before the write. A file that does not parse
#      is never created. This is export_bundle.sh v1.5's --selftest rule, and I
#      failed to generalise it from shell to Python -- five incidents, same hole.
#   4. two findings reclassified after tracing the checks against config_base.yaml's
#      real fallback block: http==0 is TRANSPORT not "HTTP 0" (a6); an alias that
#      is neither source nor target is STANDALONE(warn) not ORPHAN(violation),
#      because scene 6's routers are legitimately client-facing (a7).
#
# WHAT THIS GATE IS FOR
#   The requirement it encodes: "all models must have streaming & thinking,
#   zero tolerance."  Two halves:
#     STATIC  -- offline, no quota.  Reads config.yaml, asserts the shape.
#     LIVE    -- every alias, stream:true, measures what actually arrives.
#
# WHY v1.0 WAS WRONG.  All four corrections are forced by this repo's own files,
# not by opinion; the citations are inline so a reader can check them.
#
#   1. 74 x "C12 SILENT-DROP: sets drop_params=True".
#      drop_params is NOT a per-deployment choice.  It is hardcoded in
#      models/gen_scenes.py entry(), the single f-string template that emits all
#      74 deployments:
#          f"top_p: 0.95, max_tokens: {max_tokens}, drop_params: true, num_retries: 3, "
#      So v1.0 measured one deliberate generator decision 74 times and reported
#      74 config defects.  Worse, its prescription ("Remove the key ... so a
#      rejection becomes a loud 4xx") is the change build_config.sh's own
#      measured comment warns against:
#          chat/+temp   stream=False  txt=0  think=65   stop=length
#          msgs/+system stream=False  txt=0  think=137  stop=max_tokens
#          probe_think_stream.py @ max_tokens=512 -> STARVED=0
#        "Starvation is therefore BUDGET-DEPENDENT ... Claude Code's auxiliary
#         calls (session auto-title, rename, context compaction) use SMALL
#         max_tokens.  Flipping thinking on without a headroom floor is exactly
#         the change that would regress the non-stream aux path that BUG A and
#         BUG C were fixed for."
#      Removing drop_params turns those small-budget aux calls into 4xx storms.
#      Demoted to a warning whose real control is the LIVE half -- text_chars
#      must actually arrive -- which is the thing v1.0 failed to assert.
#
#   2. 9 x "C12 BUDGET: ... is an omni/vl model without reasoning_budget".
#      entry() emits NO reasoning_budget key at all, so v1.0 demanded a key the
#      project's own template never produces.  Its matcher ("vl-" in mid) also
#      swept in nemotron-3.5-super-vl-120b-a12b, which legitimately takes no
#      budget.  Deleted outright, not narrowed: a check for a key that does not
#      exist in the schema cannot become correct by tightening its predicate.
#      Numeric headroom belongs to build_config.sh assertion 9 (see 3).
#
#   3. build_config.sh assertion 9 ALREADY owns this invariant, by name:
#        "9. THINKING DECLARED + BUDGET HEADROOM + NO FORCED STREAMING.
#         Makes 'all models have streaming and thinking' a build-time
#         invariant.  Key shape is THIS project's: chat_template_kwargs sits
#         DIRECTLY under litellm_params (gen_scenes.py entry()), NOT under
#         extra_body -- a check reading the nested form finds nothing and
#         passes vacuously."
#      So this gate MIRRORS assertion 9's resolution order exactly --
#         et = lp.get("enable_thinking", ctk.get("enable_thinking"))
#         think = lp.get("thinking")
#      -- and DEFERS the numeric headroom to it.  Two instruments implementing
#      one rule with two regexes is how the 118-violation false alarm happened,
#      and it is the same lesson as RETIRED / LIVE_ALLOW: derive from the
#      authority, never reimplement.  Consequently this gate no longer checks
#      retired models or the live allow-list.  build_config.sh --check and
#      doctor section 1 own those; a third copy could only disagree.
#
#   4. 16 x "FALLBACK: alias X has no fallbacks: entry".
#      v1.0 hand-rolled a regex over the fallbacks: block and never populated
#      its source map, so it fired on EVERY alias -- including the leaf workers
#      that are fallback TARGETS (myclaude-worker-*, the vision/coder/router
#      aliases scene 6 routes into).  Demanding a fallback on a leaf inverts the
#      graph and manufactures cycles.  v1.2 parses config.yaml with
#      yaml.safe_load -- the same loader build_config.sh uses -- and adds
#      --selfcheck, which REFUSES to report a pass when a parser found nothing.
#      A vacuous PASS is the most dangerous outcome a gate can produce (build_
#      config.sh's own phrase), and v1.0's 118 were that in reverse: 118
#      confident findings, 0 of them real.
#
# THE FALSE GREEN v1.0 PRINTED -- the reason this rewrite exists at all
#   v1.0's live half ended with
#       "every alias streamed incrementally and thought"          [PASS]
#   on 16/16 aliases whose finish_reason was `length`: every response truncated
#   by the probe's own max_tokens: 256, while doctor section 6 showed 4 cells
#   with txt=0.  v1.0's C12 condition was `think_chars == 0`, so a response
#   carrying 805 reasoning characters and ZERO answer characters passed.  A
#   false green in a zero-tolerance gate is worse than a false red: a false red
#   gets investigated, a false green gets shipped.  v1.2 asserts
#   text_chars > 0, with an explicit allowlist for the shapes where an empty
#   answer is CORRECT (finish_reason tool_calls / tool_use -- the payload is
#   the tool input, not prose).
#
# WHAT v1.2 ADDS THAT NO INSTRUMENT IN THIS REPO DOES
#   --aux-shape (default ON): a second probe per alias at a SMALL max_tokens,
#   reported as WARNINGS.  That is the exact shape Claude Code's auxiliary calls
#   use (session auto-title, rename, compaction), and it is the one starvation
#   regime build_config.sh's comment measured three times with three different
#   numbers (txt=0 think=60 / txt=0 think=64 / txt=2 think=52 for the same
#   chat/bare cell).  Three runs, three numbers, same shape: budget-dependent,
#   not deterministic.  So it is detected and reported, never asserted away --
#   and never a violation, because it is not a config defect.
#
# EXIT CODES
#   0  no violations
#   1  violations (printed, and in --json)
#   4  SELF-CHECK FAILED: the gate cannot vouch for its own parser.  Deliberately
#      distinct from 1 -- a gate that found nothing must not be allowed to print
#      PASS or FAIL at all.
# =============================================================================
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import sys
import time
import urllib.error
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

import yaml

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Mirrors build_config.sh assertion 9's key shape note verbatim: chat_template_
# kwargs sits DIRECTLY under litellm_params (gen_scenes.py entry()), NOT under
# extra_body.  A check reading the nested form finds nothing and passes vacuously.
REQUIRED_THINK_KEY = "chat_template_kwargs.enable_thinking"

# Deliberate generator decision, see header correction 1.  Warning, not violation.
BANNED_SILENT_DROP = "drop_params"

# Shapes where an empty answer is CORRECT: the payload is the tool input.
TOOL_FINISHES = frozenset({"tool_calls", "tool_use"})

# Where reasoning arrives.  Ordered; the first hit is reported as the carrier.
THINK_CARRIERS = ("reasoning", "reasoning_content", "thinking", "reasoning_text")

MIN_CHUNKS = 2          # >1 chunk is what "incremental" means; 1 is a buffered 200

# WHERE the fallbacks: block lives is a question, not a constant.
#
# v1.2.1 hardcoded two candidate paths and both were wrong.  Measured 2026-10-31:
#   config.yaml top-level keys = general_settings, litellm_settings, model_list,
#   router_settings;  router_settings keys = allowed_fails, cooldown_time,
#   FALLBACKS, num_retries, retry_after, routing_strategy, timeout;  and
#   router_settings.fallbacks is a list of 6 single-key maps, each value a
#   non-empty list of 4 strings.  config_base.yaml carries the identical block,
#   so the HEAD owns it and build_config.sh appends scenes 1-6 beneath.
#
# A candidate list is a general rule over an unbounded domain: it must be
# extended every time LiteLLM moves the key, and it fails toward "found
# nothing", which is indistinguishable from "the config has no routes".  So the
# block is located by scanning.  The same reasoning retired v1.2.1's
# version-token post-condition, which quantified over all text and therefore
# collided with prose in a docstring.
#
# Per-deployment `fallbacks` (a list of plain target strings) is a real LiteLLM
# feature.  It is NOT present in this repo -- the scan returned exactly one hit
# per file -- but it is screened out by shape in find_fallbacks() rather than
# assumed away, because an assumption that happens to hold is not a test.


def locate_fallbacks(node: Any, prefix: str = "") -> List[Tuple[str, str, int, Any]]:
    """Every (path, type_name, length, value) in the tree whose key is 'fallbacks'.

    Depth-first, deterministic, and it does NOT stop at the first hit: a config
    carrying the block in two places is exactly the ambiguity find_fallbacks()
    refuses to resolve by preference, and the operator needs to see both.

    The VALUE travels with the path so the caller never re-resolves a
    dotted-plus-indexed path like model_list[3].litellm_params.fallbacks.  That
    re-walk is where a second, subtler locator bug would have lived, and it buys
    nothing a tuple element cannot.

    Depth-bounded at 12: far beyond any real LiteLLM config (model_list ->
    litellm_params -> 2 levels) and far below CPython's recursion limit, so a
    self-referential YAML anchor cannot spin the scan forever.

    length == -1 means a scalar with no len(); length == 0 means the key exists
    but is empty -- a DIFFERENT finding from absence, which is why
    find_fallbacks() screens on shape rather than on truthiness.
    """
    hits: List[Tuple[str, str, int, Any]] = []

    def walk(n: Any, p: str, depth: int) -> None:
        if depth > 12:
            return
        if isinstance(n, dict):
            for k, v in n.items():
                kp = f"{p}.{k}" if p else str(k)
                if str(k) == "fallbacks":
                    try:
                        ln = len(v)
                    except TypeError:
                        ln = -1
                    hits.append((kp, type(v).__name__, ln, v))
                walk(v, kp, depth + 1)
        elif isinstance(n, list):
            for i, v in enumerate(n):
                walk(v, f"{p}[{i}]", depth + 1)

    walk(node, prefix, 0)
    return hits


def resolve_thinking(lp: Dict[str, Any]) -> Tuple[Any, Any]:
    """EXACTLY build_config.sh assertion 9's resolution order.

    Do not "improve" this.  If the authority and this gate disagree about where
    enable_thinking lives, the disagreement is a finding about the gate, not
    about the config -- and it is invisible unless the two are written to match.
    """
    ctk = lp.get("chat_template_kwargs")
    ctk = ctk if isinstance(ctk, dict) else {}
    et = lp.get("enable_thinking", ctk.get("enable_thinking"))
    think = lp.get("thinking")
    return et, think


def load_env_dotenv(path: str) -> Dict[str, str]:
    """Byte-for-byte the parser myclaude.sh uses (BOM strip, CR strip, quote
    peel, identifier guard).  Using the same parser is deliberate: if the loader
    is broken, this fails the same way the service does, and a gate that reads
    .env differently from the service is a gate that tests a config that
    does not exist."""
    out: Dict[str, str] = {}
    try:
        with open(path, "rb") as fh:
            raw = fh.read()
    except OSError:
        return out
    text = raw.decode("utf-8", "replace")
    if text.startswith("\ufeff"):
        text = text[1:]
    for line in text.splitlines():
        line = line.rstrip("\r")
        if not line or line.lstrip().startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k, v = k.strip(), v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
            out[k] = v
    return out


def find_fallbacks(cfg: Dict[str, Any]) -> Tuple[Dict[str, List[str]], Optional[str], List[str]]:
    """Locate and parse the fallbacks: block.

    Returns (src_map, where_it_lives, fatal_errors).  The repo's shape is a LIST
    OF SINGLE-KEY MAPS:
        fallbacks:
          - claude-opus-5: ["claude-opus-5-1m", "claude-sonnet-5", ...]
    Anything else is a fatal, not a guess: v1.0's hand-rolled regex guessed, and
    produced 16 confident findings that were all its own bug.
    """
    fatals: List[str] = []
    hits = locate_fallbacks(cfg)
    keys = ", ".join(sorted(cfg.keys()))
    if not hits:
        # ABSENCE, not misplacement -- a different finding, and one that points
        # at the assembly rather than at this gate: build_config.sh asserts
        # 'fallback targets exist', so a config.yaml with no block anywhere is
        # an assertion-9 failure that --check should already have caught.
        fatals.append(
            f"FALLBACK-PARSER: no key named 'fallbacks' NOT OBSERVED anywhere in "
            f"the tree. config.yaml top-level keys: [{keys}]. Check "
            f"build_config.sh's assembly, not this gate."
        )
        return {}, None, fatals

    def well_formed(v: Any) -> bool:
        """MEASURED 2026-10-31 against config.yaml and config_base.yaml alike:
        non-empty list of single-key maps whose one value is a non-empty list of
        str.  6 items, 4 string targets each.  Not a guess -- see header A."""
        if not isinstance(v, list) or not v:
            return False
        for it in v:
            if not isinstance(it, dict) or len(it) != 1:
                return False
            tg = next(iter(it.values()))
            if not isinstance(tg, list) or not tg or not all(isinstance(t, str) for t in tg):
                return False
        return True

    well = [(p, v) for p, _t, _n, v in hits if well_formed(v)]
    if len(well) > 1:
        # Unreachable in this repo (the scan returns exactly one hit per file),
        # kept because "unreachable today" is not the same as "impossible".
        fatals.append(
            f"FALLBACK-PARSER: {len(well)} well-formed fallbacks blocks at "
            f"{[p for p, _ in well]}; refusing to prefer one over the other. "
            f"Two blocks means two routers or a copy-paste, and either way the "
            f"effective graph is ambiguous."
        )
        return {}, None, fatals
    if not well:
        # Every hit was found and every one was rejected, WITH ITS SHAPE.  This
        # is the branch that turns "the gate parsed nothing" into a diagnosis:
        # present-but-empty (len=0), a list of plain strings (a per-deployment
        # fallback), a mapping instead of a list, or a multi-key item all
        # surface here distinctly instead of as one undifferentiated fatal.
        detail = "; ".join(f"{p} (type={t}, len={n})" for p, t, n, _ in hits)
        fatals.append(
            f"FALLBACK-PARSER: found {len(hits)} 'fallbacks' key(s) but NONE is a "
            f"non-empty list of single-key maps with list-of-str values: [{detail}]. "
            f"len=0 means present-but-empty; a list of plain strings is a "
            f"per-deployment fallback, not a router block. "
            f"config.yaml top-level keys: [{keys}]"
        )
        return {}, None, fatals

    where, val = well[0]

    src: Dict[str, List[str]] = {}
    for i, item in enumerate(val):
        if not isinstance(item, dict):
            fatals.append(
                f"FALLBACK-PARSER: {where}[{i}] is {type(item).__name__}, "
                f"expected a single-key map; got {repr(item)[:80]}"
            )
            return {}, where, fatals
        if len(item) != 1:
            fatals.append(
                f"FALLBACK-PARSER: {where}[{i}] has {len(item)} keys "
                f"({sorted(str(k) for k in item)}); a multi-key entry would be "
                f"silently mis-attributed, so this is fatal"
            )
            return {}, where, fatals
        alias, targets = next(iter(item.items()))
        if not isinstance(targets, list) or not all(isinstance(t, str) for t in targets):
            fatals.append(
                f"FALLBACK-PARSER: {where}[{i}] value for {alias!r} is "
                f"{type(targets).__name__}, expected list of str"
            )
            return {}, where, fatals
        if not targets:
            fatals.append(f"FALLBACK-PARSER: {where}[{i}] {alias!r} has an EMPTY target list")
            return {}, where, fatals
        src[str(alias)] = [str(t) for t in targets]
    return src, where, fatals


def static_audit(cfg: Dict[str, Any]) -> Tuple[List[str], List[str], Dict[str, Any]]:
    """Offline half.  Mirrors build_config.sh assertion 9; defers numeric
    headroom, retired models and the allow-list to their owners."""
    errs: List[str] = []
    warns: List[str] = []
    stats: Dict[str, Any] = {
        "deployments": 0, "aliases": 0, "thinking_resolved": 0, "thinking_true": 0,
        "drop_params": 0, "fb_sources": 0, "fb_targets": 0, "fallback_where": None,
    }

    ml = cfg.get("model_list") or []
    if not ml:
        return ["FATAL: model_list is empty -- nothing to serve"], warns, stats

    aliases: Dict[str, int] = {}
    for i, entry in enumerate(ml):
        alias = entry.get("model_name", f"<entry {i}>")
        aliases[alias] = aliases.get(alias, 0) + 1
        lp = entry.get("litellm_params") or {}
        mid = str(lp.get("model", ""))
        tag = f"[{i}] {alias} -> {mid}"
        stats["deployments"] += 1

        # -- thinking must be explicitly enabled (assertion 9's shape) -------- #
        et, think = resolve_thinking(lp)
        if et is not None or isinstance(think, dict):
            stats["thinking_resolved"] += 1
        if et is False:
            errs.append(
                f"THINKING-FALSE: {tag} sets enable_thinking=False -- violates the "
                f"streaming+thinking requirement (assertion 9 mirrors this check)"
            )
        elif et is None and not isinstance(think, dict):
            errs.append(
                f"THINKING-UNDECLARED: {tag} has no chat_template_kwargs.enable_thinking, "
                f"no top-level enable_thinking, and no thinking dict. Runtime-accidental "
                f"correctness is not a contract: it broke silently before."
            )
        elif et is True:
            stats["thinking_true"] += 1

        # -- drop_params: WARNING, with the reason it is not a violation ------ #
        if BANNED_SILENT_DROP in lp:
            stats["drop_params"] += 1
            warns.append(
                f"C12-SILENT-DROP(warn): {tag} sets {BANNED_SILENT_DROP}="
                f"{lp[BANNED_SILENT_DROP]!r}. A rejected chat_template_kwargs becomes a "
                f"silent 200. NOT a violation and NOT removable here: it is hardcoded in "
                f"gen_scenes.py entry() for all 74 deployments, and removing it 4xxs the "
                f"small-max_tokens aux calls build_config.sh's measurements say are the "
                f"fragile path. The control is the LIVE half: text_chars must arrive."
            )

    stats["aliases"] = len(aliases)

    # -- fallback graph, parsed with the authority's own loader --------------- #
    src, where, fatals = find_fallbacks(cfg)
    stats["fallback_where"] = where
    stats["fb_sources"] = len(src)
    if fatals:
        errs.extend(fatals)
    else:
        targets = {t for ts in src.values() for t in ts}
        stats["fb_targets"] = len(targets)
        known = set(aliases)
        for a, ts in sorted(src.items()):
            if a not in known:
                errs.append(f"FALLBACK-SOURCE-MISSING: {a} declares fallbacks but has no deployment")
            for t in ts:
                if t not in known:
                    errs.append(f"FALLBACK-DANGLING: {a} -> {t} has no deployment (typo or retired alias)")
        # Leaf workers are EXPECTED to have no outgoing fallback: they are the
        # bottoms of the chains.  v1.0 called all 16 of these a violation.
        leaves = sorted(targets - set(src))
        if leaves:
            warns.append(
                f"INFO: {len(leaves)} leaf worker alias(es) correctly have no outgoing "
                f"fallback (they are fallback TARGETS): {', '.join(leaves[:8])}"
                f"{' …' if len(leaves) > 8 else ''}"
            )
        # An alias that is neither client-facing nor a target is dead weight and
        # a routing bug waiting to happen.  This is the only fallback check that
        # can legitimately fire on this repo's shape.
        # WARNING, not violation. myclaude-router-ultra and myclaude-router-super
        # are exactly this shape: client-facing entry points scene 6 exposes,
        # reachable by neither edge. Promoting "unreachable in the graph" to a
        # violation would fire 2 false findings on legitimate design -- correction
        # 4 all over again at smaller scale. Intent is not derivable from a graph.
        for a in sorted(known):
            if a not in src and a not in targets:
                warns.append(
                    f"STANDALONE(warn): alias {a} is neither a fallback source nor a "
                    f"fallback target. Legitimate if it is a client-facing entry point; "
                    f"a routing oversight if it was meant to be reachable."
                )

    # -- cross-cutting policy (config_base.yaml's own remit) ------------------ #
    lts = cfg.get("litellm_settings") or {}
    flat: List[str] = []
    for key in ("callbacks", "success_callback", "error_callback"):
        v = lts.get(key)
        if isinstance(v, str):
            flat.append(v)
        elif isinstance(v, list):
            flat.extend(str(x) for x in v)
        elif isinstance(v, dict):
            for c in v.values():
                flat.extend(str(x) for x in c) if isinstance(c, list) else flat.append(str(c))
    if not any("guard" in f or "concurrency" in f or "myclaude" in f for f in flat):
        errs.append(f"C1 CALLBACK-MISSING: litellm_settings.callbacks={flat!r} names no guard")
    if lts.get("num_retries") is None:
        errs.append("RETRIES: litellm_settings.num_retries unset; per-deployment retries only")
    if lts.get("use_chat_completions_url_for_anthropic_messages") is not True:
        errs.append(
            "ANTHROPIC: use_chat_completions_url_for_anthropic_messages is not true "
            "(Claude Code speaks Anthropic wire format; NIM speaks OpenAI)"
        )
    return errs, warns, stats


def selfcheck(stats: Dict[str, Any]) -> List[str]:
    """Refuse to report when the parser found nothing.

    This is the function v1.0 did not have, and its absence is why 118 findings
    were trustworthy-looking and 0 were real.  Every check below asks the same
    question in a different way: did the parser actually reach the data?
    """
    bad: List[str] = []
    if stats["deployments"] == 0:
        bad.append("SELFCHK: 0 deployments parsed -- config.yaml unreadable or model_list empty")
    if stats["deployments"] and stats["thinking_resolved"] == 0:
        bad.append(
            f"SELFCHK: 0/{stats['deployments']} deployments resolved enable_thinking. "
            f"THE VACUOUS-PASS SIGNATURE: the key-shape assumption is wrong, so every "
            f"thinking check below would pass by finding nothing. assertion 9 names the "
            f"shape: chat_template_kwargs DIRECTLY under litellm_params."
        )
    if stats["thinking_resolved"] not in (0, stats["deployments"]):
        bad.append(
            f"SELFCHK: thinking resolved on {stats['thinking_resolved']}/"
            f"{stats['deployments']} deployments -- PARTIAL parse means shape drift"
        )
    if stats["fb_sources"] == 0 and not any("FALLBACK-PARSER" in b for b in bad):
        bad.append("SELFCHK: 0 fallback sources parsed -- the graph cannot be audited")
    if stats["fallback_where"] is None:
        bad.append("SELFCHK: fallbacks: block location unresolved")
    return bad


def sse_probe(url: str, key: str, alias: str, max_tokens: int,
              timeout: float) -> Dict[str, Any]:
    """One streaming request.  Line-at-a-time reading IS the test: a client that
    buffered the whole body could not tell a 200-with-incremental-delivery from a
    200-after-30s-freeze."""
    res: Dict[str, Any] = {
        "alias": alias, "max_tokens": max_tokens, "http": 0, "n_chunks": 0,
        "span_s": 0.0, "first_s": None, "done": False, "finish": None,
        "carriers": {}, "think_chars": 0, "text_chars": 0,
        "inline_think_tag": False, "err": None,
    }
    body = {
        "model": alias,
        "messages": [{"role": "user", "content": "Reply with exactly: OK"}],
        "max_tokens": max_tokens,
        "stream": True,
    }
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {key}"},
        method="POST",
    )
    t_open = time.monotonic()
    times: List[float] = []
    text_parts: List[str] = []
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            res["http"] = getattr(resp, "status", 200)
            for raw in resp:
                now = time.monotonic() - t_open
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                payload = line[5:].strip()
                if payload == "[DONE]":
                    res["done"] = True
                    times.append(now)
                    break
                times.append(now)
                res["n_chunks"] += 1
                if res["first_s"] is None:
                    res["first_s"] = round(now, 3)
                try:
                    obj = json.loads(payload)
                except json.JSONDecodeError:
                    continue
                before = res["think_chars"]
                for ch in (obj.get("choices") or []):
                    delta = ch.get("delta") or {}
                    fr = ch.get("finish_reason")
                    if fr:
                        res["finish"] = fr
                    for cand in THINK_CARRIERS:
                        v = delta.get(cand)
                        if isinstance(v, str) and v.strip():
                            res["carriers"][cand] = res["carriers"].get(cand, 0) + len(v)
                            res["think_chars"] += len(v)
                        elif isinstance(v, int) and v > 0:
                            res["carriers"][cand] = res["carriers"].get(cand, 0) + v
                    if isinstance(delta.get("content"), str):
                        text_parts.append(delta["content"])
                # Some NIM templates put reasoning at the top level, not in delta.
                # Guarded by `before` so a chunk carrying both is not double counted.
                if res["think_chars"] == before:
                    for cand in THINK_CARRIERS:
                        v = obj.get(cand)
                        if isinstance(v, str) and v.strip():
                            name = "top-level:" + cand
                            res["carriers"][name] = res["carriers"].get(name, 0) + len(v)
                            res["think_chars"] += len(v)
    except urllib.error.HTTPError as exc:
        res["http"] = exc.code
        try:
            res["err"] = f"HTTP {exc.code}: {exc.read().decode('utf-8', 'replace')[:200]}"
        except Exception:
            res["err"] = f"HTTP {exc.code}: {exc.reason}"
    except Exception as exc:
        res["err"] = f"{type(exc).__name__}: {exc}"
    res["span_s"] = round(times[-1] if times else (time.monotonic() - t_open), 3)
    txt = "".join(text_parts)
    res["text_chars"] = len(txt)
    if "<think>" in txt or "</think>" in txt:
        res["inline_think_tag"] = True
    return res


def judge(rows: List[Dict[str, Any]], aux: bool) -> Tuple[List[str], List[str]]:
    """Turn measurements into findings.  Violations are things a config change
    can fix; warnings are things that are true but not defects."""
    errs: List[str] = []
    warns: List[str] = []
    for r in rows:
        tag = f"{r['alias']} @ max_tokens={r['max_tokens']}"
        # http == 0 means no response AT ALL (connection refused, timeout, TLS,
        # DNS). Labelling that "HTTP on ...: 0" sends the operator hunting a
        # status code that does not exist. Three distinct failures, three
        # messages -- conflating them is what made doctor's guard-failures line
        # useless for six turns.
        if r["http"] == 0:
            errs.append(f"TRANSPORT on {tag}: {r['err'] or 'no response, no error recorded'}")
            continue
        if r["http"] != 200:
            errs.append(f"HTTP {r['http']} on {tag}: {r['err'] or ''}")
            continue
        if r["err"]:
            errs.append(f"POST-RESPONSE on {tag}: http=200 but {r['err']}")
            continue
        # -- C11: streaming must be INCREMENTAL, not merely 200 --------------- #
        if r["n_chunks"] < MIN_CHUNKS:
            errs.append(f"C11 NOT-INCREMENTAL on {tag}: {r['n_chunks']} chunk(s) -- "
                        f"a single buffered body is not a stream")
        if r["first_s"] is None:
            errs.append(f"C11 NO-FIRST-CHUNK on {tag}: no data: line arrived")
        if not r["done"]:
            errs.append(f"C11 NO-DONE on {tag}: stream never sent [DONE] "
                        f"(truncated by proxy_read_timeout, or the iterator hook leaked)")
        if r["finish"] is None and r["n_chunks"] > 0:
            errs.append(f"C11 NO-FINISH on {tag}: no finish_reason in any chunk")
        # -- C12: thinking must actually arrive ------------------------------- #
        if r["think_chars"] == 0 and not r["inline_think_tag"]:
            errs.append(f"C12 NO-THINKING on {tag}: 0 reasoning chars in the stream and "
                        f"no <think> block in the text. Carriers seen: "
                        f"{r['carriers'] or 'none'}.")
        # -- C13: THE ANSWER must arrive.  v1.0's false green lived here. ----- #
        if r["text_chars"] == 0 and r["finish"] not in TOOL_FINISHES:
            errs.append(
                f"C13 EMPTY-ANSWER on {tag}: {r['think_chars']} reasoning char(s) arrived "
                f"and 0 answer chars, finish={r['finish']!r}. This is the starvation shape "
                f"build_config.sh measured (txt=0 think=60..137 stop=length|max_tokens). "
                f"An HTTP 200 with an empty body is not a working assistant."
            )
        # -- warnings: true, measured, not a config defect -------------------- #
        if r["finish"] == "length" and r["text_chars"] > 0:
            warns.append(
                f"TRUNCATED(warn) on {tag}: finish=length -- the budget was consumed by "
                f"thinking + a partial answer ({r['think_chars']} think / {r['text_chars']} text). "
                f"Not a violation: max_tokens is a CLIENT parameter and the guard must not "
                f"mutate payloads (C2). It is the headroom signal assertion 9 bounds."
            )
        if aux and r["max_tokens"] < 1024 and r["text_chars"] == 0:
            warns.append(
                f"AUX-STARVED(warn) on {r['alias']}: at max_tokens={r['max_tokens']} the "
                f"answer is empty ({r['think_chars']} think chars). This IS Claude Code's "
                f"auxiliary-call shape (auto-title, rename, compaction). Cosmetic for "
                f"title/rename -- the session keeps a default title -- and worth watching "
                f"for compaction, which uses a large budget and is in the STARVED=0 regime."
            )
    return errs, warns


def live_audit(url: str, key: str, aliases: List[str], per_request: float,
               stagger: float, probe_mt: int, aux_mt: int, aux: bool) -> Tuple[List[Dict[str, Any]], List[str], List[str]]:
    rows: List[Dict[str, Any]] = []
    for a in aliases:
        rows.append(sse_probe(url, key, a, probe_mt, per_request))
        if stagger > 0:
            time.sleep(stagger)
    if aux:
        for a in aliases:
            rows.append(sse_probe(url, key, a, aux_mt, per_request))
            if stagger > 0:
                time.sleep(stagger)
    errs, warns = judge(rows, aux)
    return rows, errs, warns


def main() -> int:
    ap = argparse.ArgumentParser(description="MyClaude zero-tolerance gate v1.2.2")
    ap.add_argument("--config", default=os.path.join(REPO, "config.yaml"))
    ap.add_argument("--env", default=os.path.join(REPO, ".env"))
    ap.add_argument("--json", metavar="PATH")
    ap.add_argument("--live", action="store_true", help="spend quota: probe every alias")
    ap.add_argument("--via-nginx", action="store_true", help="probe the edge, not LiteLLM direct")
    ap.add_argument("--port", type=int, help="override the state-file port")
    ap.add_argument("--only", nargs="*", help="restrict the live probe to these aliases")
    ap.add_argument("--per-request", type=float, default=180.0)
    ap.add_argument("--stagger", type=float, default=1.5)
    ap.add_argument("--probe-max-tokens", type=int, default=2048,
                    help="budget for the C13 assertion. v1.0 used 256, which is the "
                         "starvation regime, then PASSED on the truncated result.")
    ap.add_argument("--aux-max-tokens", type=int, default=256,
                    help="budget for the aux-shape detector (Claude Code's real aux calls)")
    ap.add_argument("--no-aux-shape", dest="aux", action="store_false",
                    help="skip the small-budget probe (halves quota spend; loses the "
                         "only view of the aux starvation shape)")
    ap.add_argument("--selfcheck", action="store_true",
                    help="prove the parser reached the data, then exit")
    args = ap.parse_args()

    all_errs: List[str] = []
    all_warns: List[str] = []
    rows: List[Dict[str, Any]] = []
    stats: Dict[str, Any] = {}

    try:
        with open(args.config, "r", encoding="utf-8") as fh:
            cfg = yaml.safe_load(fh) or {}
    except OSError as exc:
        print(f" FATAL: cannot read {args.config}: {exc}", file=sys.stderr)
        return 4
    except yaml.YAMLError as exc:
        print(f" FATAL: {args.config} is not valid YAML: {exc}", file=sys.stderr)
        return 4

    print("── STATIC AUDIT (offline, no quota) ──")
    serr, swarn, stats = static_audit(cfg)
    all_errs.extend(serr)
    all_warns.extend(swarn)

    # -- the parser-evidence block. Printed ALWAYS, because a clean run with no
    #    evidence is indistinguishable from a vacuous one. --
    print(f" parser evidence: deployments={stats.get('deployments')} "
          f"aliases={stats.get('aliases')} "
          f"thinking_resolved={stats.get('thinking_resolved')}/{stats.get('deployments')} "
          f"thinking_true={stats.get('thinking_true')} "
          f"drop_params={stats.get('drop_params')} "
          f"fallbacks@{stats.get('fallback_where')} src={stats.get('fb_sources')} "
          f"targets={stats.get('fb_targets')}")

    chk = selfcheck(stats)
    if chk:
        # Print the FINDINGS before declining to certify.  v1.2.1 computed the
        # FALLBACK-PARSER fatal -- which names every path where the block lives
        # -- stored it in serr, and returned 4 without printing it.  The
        # instrument that caught its own vacuous parse still left the operator
        # guessing, and guessing is what cost four turns.
        #
        # Wording rule (X19): a missing line here means NOT OBSERVED, never
        # "resolved".  My own verification script last turn printed
        # "(no line: the locator resolved -- good)" about a file whose patch had
        # never landed.  An absence reported as health is the only misreporting
        # direction that ends an investigation early.
        diag = [e for e in serr if "FALLBACK-PARSER" in e]
        for d in diag:
            print(f" 🔎 {d}")
        for c in chk:
            print(f" 🔴 {c}")
        print(" → the gate cannot vouch for its own parser; reporting nothing")
        return 4
    if args.selfcheck:
        print(" ✅ selfcheck: parser reached every structure it claims to audit")
        return 0

    for e in serr:
        print(f" 🔴 {e}")
    if serr:
        print(f" → {len(serr)} static violation(s)")
    else:
        print(" ✅ thinking declared on every deployment; fallback graph consistent; "
              "callback + anthropic translation + retries hold")
        print("    (retired models and the live allow-list are build_config.sh assertion "
              "list + doctor section 1's job -- see header correction 3)")

    if args.live:
        print("── LIVE AUDIT (every alias, stream:true) ──")
        env = load_env_dotenv(args.env)
        key = env.get("LITELLM_MASTER_KEY", "")
        if not key:
            all_errs.append(f"LIVE: LITELLM_MASTER_KEY missing/unreadable from {args.env} "
                            f"(len={len(key)}) -- cannot probe")
            print(f" 🔴 {all_errs[-1]}")
        else:
            print(f" using master key len={len(key)} (value never printed)")
            port = args.port
            if not port:
                state = os.path.join(REPO, ".nginx_port" if args.via_nginx else ".litellm_port")
                try:
                    port = int(open(state).read().strip())
                except (OSError, ValueError) as exc:
                    all_errs.append(f"LIVE: cannot read port from {state}: {exc}")
                    print(f" 🔴 {all_errs[-1]}")
            if port:
                url = f"http://127.0.0.1:{port}/v1/chat/completions"
                print(f" target: {url} ({'nginx edge' if args.via_nginx else 'LiteLLM direct'})")
                aliases: List[str] = []
                for e in (cfg.get("model_list") or []):
                    a = e.get("model_name")
                    if a and a not in aliases:
                        aliases.append(a)
                if args.only:
                    aliases = [a for a in aliases if a in set(args.only)]
                n = len(aliases) * (2 if args.aux else 1)
                print(f" aliases: {len(aliases)} -> {', '.join(aliases)}")
                # The tail is a VARIABLE, not a concatenation inside print()'s parens.
                # v1.2 shipped a three-line paren-arithmetric form here and ast rejected
                # it: the closing ')' lived inside the string literal, so both structural
                # parens dangled. Rule: text containing ')' is never concatenated inside a
                # call -- assemble it, then print one string.
                if args.aux:
                    tail = f" + {len(aliases)} aux @ {args.aux_max_tokens})"
                else:
                    tail = ", aux-shape skipped)"
                print(f" probes: {n} ({len(aliases)} @ max_tokens={args.probe_max_tokens}{tail}")
                lrows, lerr, lwarn = live_audit(
                    url, key, aliases, args.per_request, args.stagger,
                    args.probe_max_tokens, args.aux_max_tokens, args.aux)
                rows.extend(lrows)
                all_errs.extend(lerr)
                all_warns.extend(lwarn)
                hdr = (f"{'alias':<34}{'mt':>6}{'http':>5}{'chunks':>7}{'span_s':>8}"
                       f"{'first_s':>8}{'think':>7}{'text':>6}{'done':>6}{'fin':>11}")
                print("")
                print(hdr)
                for r in lrows:
                    print(f"{r['alias']:<34}{r['max_tokens']:>6}{r['http']:>5}"
                          f"{r['n_chunks']:>7}{r['span_s']:>8}{str(r['first_s']):>8}"
                          f"{r['think_chars']:>7}{r['text_chars']:>6}"
                          f"{'Y' if r['done'] else 'N':>6}{str(r['finish'] or '-')[:10]:>11}")
                for e in lerr:
                    print(f" 🔴 {e}")
                if not lerr:
                    print(" ✅ every alias streamed incrementally, thought, AND returned "
                          "a non-empty answer (or a tool call, where empty text is correct)")

    if all_warns:
        print("")
        print("── WARNINGS (true and measured; not config defects) ──")
        for w in all_warns:
            print(f" ⚠️  {w}")

    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump({
                "tool": "assert_zero_tolerance", "version": "1.2.2",
                "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "parser_evidence": stats, "violations": all_errs, "warnings": all_warns,
                "live_rows": rows,
                "verdict": "FAIL" if all_errs else "PASS",
            }, fh, indent=2, default=str)
        print(f"report -> {args.json}")

    print("")
    print("=" * 78)
    if all_errs:
        print(f"🔴 ZERO-TOLERANCE GATE: FAIL -- {len(all_errs)} violation(s)")
        print("=" * 78)
        return 1
    print("🟢 ZERO-TOLERANCE GATE: PASS -- streaming + thinking + non-empty answer, "
          "proven on every path tested")
    print("=" * 78)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as exc:  # never let a gate die on its subject
        print(f"❌ assert_zero_tolerance itself failed: {type(exc).__name__}: {exc}",
              file=sys.stderr)
        print("   (config.yaml is untouched; the gate is read-only against it)",
              file=sys.stderr)
        sys.exit(2)
