#!/usr/bin/env python3
"""utils/route_inspector.py -- READ-ONLY routing INSPECTOR. It does NOT route.

D-167: this tool was first written to attic/backend_router.py and NEVER SHIPPED.
attic/ is gitignored (.gitignore:78) and git cannot re-include a file whose
parent DIRECTORY is excluded, so `git add` refused it and the commit that
claimed to ship it staged three other files. attic is also the wrong home by
this repo's own contract: "retired code, kept for provenance, never on the live
path". A working tool belongs in utils/, tracked. The retired original stays in
attic, local-only, for provenance.

WHY AN INSPECTOR AND NOT A ROUTER -- three MEASURED defects in the original:
  1. It could not be instantiated AT ALL: ModelConfig(...) was called with
     reasoning_budget, a field the dataclass never declared -> TypeError, rc=1.
  2. FOURTEEN of its eighteen hardcoded model names are absent from config.yaml,
     retired by live POST (deepseek, starcoder, codestral, granite, gemma,
     mistral, yi-large, llama-vision, nemotron-4-340b, nano-3).
  3. Choosing a deployment is ALREADY done declaratively by
     router_settings.model_group_alias + fallbacks + simple-shuffle. A second
     router in Python is a second writer of one decision (the D-04/D-05 class).

So this derives its whole inventory from config.yaml, keeps the original
task-detection patterns (the one piece worth preserving), and reports which
EXISTING group a message would map to. No sockets, no credentials, no writes.

USAGE
  ./venv/bin/python utils/route_inspector.py --selfcheck
  ./venv/bin/python utils/route_inspector.py --list
  ./venv/bin/python utils/route_inspector.py "explain this chart" --image
"""
import argparse
import json
import os
import re
from dataclasses import dataclass, field
from typing import Dict, List

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG = os.path.join(REPO, "config.yaml")

CODING = "coding"
VISION = "vision"
VISION_REASONING = "vision_reasoning"
FAST_RESPONSE = "fast_response"
REASONING = "reasoning"
GENERAL = "general"
UNKNOWN = "unknown"

PATTERNS: Dict[str, List[str]] = {
    CODING: [
        r"(?i)\b(code|program|function|class|method|variable|loop|return|import|def|lambda)\b",
        r"(?i)\b(debug|fix|error|exception|bug|stack trace|traceback)\b",
        r"(?i)\b(algorithm|data structure|array|dict|tree|graph|sort|search)\b",
        r"(?i)\b(api|endpoint|rest|graphql|http|request|response|json|xml)\b",
        r"(?i)\b(sql|query|database|table|join|select|insert|update|delete)\b",
        r"(?i)\b(test|pytest|jest|testing|assert|mock|refactor|optimize)\b",
        r"(?i)\b(git|github|commit|branch|docker|kubernetes|deployment|ci/cd)\b",
        r"(?i)\b(html|css|javascript|typescript|python|java|rust|go|php|ruby|swift|kotlin)\b",
    ],
    VISION: [
        r"(?i)\b(image|photo|picture|img|visual|see|look|view|display)\b",
        r"(?i)\b(object|face|person|car|animal|scene|landscape|background)\b",
        r"(?i)\b(chart|graph|plot|diagram|figure|visualization|screenshot)\b",
        r"(?i)\b(ocr|read|extract|caption|describe|label)\b",
    ],
    VISION_REASONING: [
        r"(?i)\b(explain|why|how|reason|analyze|interpret|infer)\b.*\b(image|photo|chart|diagram)\b",
        r"(?i)\b(what is happening|what does this show|what can you see)\b",
        r"(?i)\b(trend|pattern|correlation|comparison)\b.*\b(data|chart|graph)\b",
    ],
    FAST_RESPONSE: [
        r"(?i)\b(quick|fast|instant|rapid|immediate|now)\b",
        r"(?i)\b(hello|hi|hey|thanks|thank you|goodbye|bye)\b",
        r"(?i)\b(define|meaning|what is|abbreviation|acronym)\b.*\?",
        r"(?i)\b(translate|translation|summary|summarize|brief|concise)\b",
    ],
    REASONING: [
        r"(?i)\b(solve|solution|calculate|compute|math|mathematics)\b",
        r"(?i)\b(logic|logical|deduce|infer|inference|reason|reasoning)\b",
        r"(?i)\b(step by step|step-by-step|walk through|show work)\b",
        r"(?i)\b(proof|prove|theorem|hypothesis|analyze|analysis|investigate)\b",
    ],
    GENERAL: [
        r"(?i)\b(batch|bulk|many|multiple|lots|large volume)\b",
        r"(?i)\b(transform|convert|aggregate|export|archive)\b",
    ],
}


@dataclass
class Group:
    """One model_group that EXISTS in config.yaml. Every field is derived."""
    name: str
    models: List[str] = field(default_factory=list)
    roles: List[str] = field(default_factory=list)
    specs: List[str] = field(default_factory=list)
    vision: bool = False
    deployments: int = 0


def load_groups(path: str = CONFIG) -> Dict[str, Group]:
    try:
        import yaml
    except ImportError:
        raise SystemExit("PyYAML absent -- run under ./venv/bin/python")
    if not os.path.isfile(path):
        raise SystemExit("config.yaml absent -- run ./build_config.sh first")
    doc = yaml.safe_load(open(path, encoding="utf-8")) or {}
    out: Dict[str, Group] = {}
    for m in doc.get("model_list") or []:
        name = m.get("model_name")
        if not name:
            continue
        g = out.setdefault(name, Group(name=name))
        lp = m.get("litellm_params") or {}
        mi = m.get("model_info") or {}
        mid = str(lp.get("model", ""))
        if mid and mid not in g.models:
            g.models.append(mid)
        role = mi.get("role")
        if role and role not in g.roles:
            g.roles.append(role)
        spec = mi.get("specialization")
        if spec and spec not in g.specs:
            g.specs.append(spec)
        g.vision = g.vision or bool(mi.get("supports_vision"))
        g.deployments += 1
    return out


def score(message: str, task: str) -> float:
    hits = sum(len(re.findall(p, message)) for p in PATTERNS.get(task, []))
    return hits / (len(message.split()) + 1)


def detect(message: str, image: bool = False) -> str:
    if image:
        return VISION_REASONING if score(message, VISION_REASONING) > score(message, VISION) * 0.7 else VISION
    scores = {t: score(message, t) for t in PATTERNS}
    best = max(scores, key=scores.get)
    return best if scores[best] > 0 else UNKNOWN


def candidates(groups: Dict[str, Group], task: str) -> List[str]:
    """DERIVED selection. A name can only be returned if it is in config.yaml."""
    def pick(pred):
        return sorted(n for n, g in groups.items() if pred(g))
    if task in (VISION, VISION_REASONING):
        return pick(lambda g: g.vision)
    if task == CODING:
        return pick(lambda g: "coding" in g.specs) or pick(lambda g: "router" in g.roles)
    if task == FAST_RESPONSE:
        return pick(lambda g: "fast_response" in g.specs)
    if task == REASONING:
        return pick(lambda g: "reasoning" in g.specs) or pick(lambda g: "router" in g.roles)
    return pick(lambda g: "router" in g.roles) or sorted(groups)


def plan(message: str, image: bool, groups: Dict[str, Group]) -> dict:
    task = detect(message, image)
    cands = candidates(groups, task)
    return {"task": task, "image": image, "candidates": cands,
            "suggested": cands[0] if cands else None,
            "note": "ADVISORY ONLY. LiteLLM routes via model_group_alias + fallbacks."}


def selfcheck() -> int:
    fails = 0

    def chk(label, got, want):
        nonlocal fails
        ok = got == want
        if not ok:
            fails += 1
        print("   %-6s %-42s got=%s want=%s" % ("OK" if ok else "FAIL", label, got, want))

    groups = load_groups()
    chk("inventory derived from config.yaml", len(groups) > 0, True)
    src = open(os.path.abspath(__file__), encoding="utf-8").read()
    chk("no hardcoded provider prefix", src.count("nvidia_" + "nim/"), 0)
    for task in (CODING, VISION, VISION_REASONING, FAST_RESPONSE, REASONING, GENERAL, UNKNOWN):
        c = candidates(groups, task)
        chk("%s candidates all live" % task, all(x in groups for x in c), True)
    p = plan("explain the trend in this chart", True, groups)
    chk("image -> a vision-capable group", bool(p["suggested"]) and groups[p["suggested"]].vision, True)
    chk("advisory, never a router", "ADVISORY" in p["note"], True)
    print("ROUTE_INSPECTOR_SELFCHECK=%s" % ("PASS" if fails == 0 else "FAIL"))
    return 0 if fails == 0 else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Read-only routing inspector (does not route)")
    ap.add_argument("message", nargs="?", default="")
    ap.add_argument("--image", action="store_true")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--selfcheck", action="store_true")
    a = ap.parse_args()
    if a.selfcheck:
        return selfcheck()
    groups = load_groups()
    if a.list:
        for n, g in sorted(groups.items()):
            print("%-42s deps=%-3d vision=%-5s roles=%s specs=%s"
                  % (n, g.deployments, g.vision, ",".join(g.roles) or "-", ",".join(g.specs) or "-"))
        return 0
    if not a.message:
        ap.print_usage()
        return 2
    print(json.dumps(plan(a.message, a.image, groups), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
