#!/usr/bin/env python3
"""tests/probe_concurrency.py v3 -- evidence-grade load probe for MyClaude.

v2 -> v3: a bounded system MUST reject overflow. v2 called that a FAIL.
v3 asserts the CAPACITY CONTRACT instead: every non-200 must carry a capacity
signature, every 200 must have been admitted, and saturation is peak >= ceiling.
Per-key peaks come from busy= (exact), not 30s ticks (sampled, understates).
"""
from __future__ import annotations
import argparse, concurrent.futures as cf, json, re, subprocess, sys, time
import urllib.error, urllib.request
from collections import Counter
from pathlib import Path
REPO = Path(__file__).resolve().parent.parent
CAP_SIG = re.compile(r"saturated|queue full|rate.?limit|too many requests", re.I)

def read_env(direct=False):
    f = REPO / (".litellm_port" if direct else ".nginx_port")
    port = f.read_text().strip() if f.exists() else ""
    key = ""
    p = REPO / ".env"
    if p.exists():
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            m = re.match(r'\s*(?:export\s+)?LITELLM_MASTER_KEY\s*=\s*(.+?)\s*$', line)
            if m:
                key = m.group(1)
                if len(key) >= 2 and key[0] == key[-1] and key[0] in "\"'":
                    key = key[1:-1]
                break
    return port, key

def ceiling():
    """Authoritative, never time-windowed: unit env x keys.sh, then guard.log."""
    pcap = nk = qcap = None
    try:
        r = subprocess.run(["systemctl","show","myclaude","-p","Environment","--value"],
                           capture_output=True, text=True, timeout=15)
        m = re.search(r"MYCLAUDE_MAX_INFLIGHT=(\d+)", r.stdout or "")
        if m: pcap = int(m.group(1))
        q = re.search(r"MYCLAUDE_QUEUE_CAPACITY=(\d+)", r.stdout or "")
        if q: qcap = int(q.group(1))
    except Exception: pass
    try:
        k = subprocess.run(["bash", str(REPO/"utils"/"keys.sh"), "count"],
                           capture_output=True, text=True, timeout=15)
        v = (k.stdout or "").strip()
        if v.isdigit() and int(v) >= 1: nk = int(v)
    except Exception: pass
    g = REPO/"guard.log"
    if g.exists():
        txt = g.read_text(errors="replace")
        a = re.findall(r"guard: fifo queue armed \(global=(\d+), per-key=(\d+), keys=(\d+), max_waiters=(\d+)", txt)
        if a:
            G,P,N,Q = map(int, a[-1])
            pcap = pcap or P; nk = nk or N; qcap = qcap if qcap is not None else Q
    if pcap and nk:
        return pcap*nk, pcap, nk, qcap, "unit env x keys.sh (+armed line)"
    return None, pcap, nk, qcap, "incomplete"

def _sod(h,m,s): return int(h)*3600+int(m)*60+int(s)

def filter_since(text, hms):
    try:
        cut = _sod(*hms.split(":"))
    except Exception:
        return text
    out=[]
    for line in text.splitlines():
        t = re.match(r"^\[guard\] (\d{2}):(\d{2}):(\d{2})", line)
        if t and _sod(*t.groups()) >= cut: out.append(line)
    return "\n".join(out)

def evidence(mark_dt, mark_hms):
    try:
        r = subprocess.run(["sudo","-n","journalctl","-u","myclaude","--since",mark_dt,
                            "--no-pager","-o","cat"], capture_output=True, text=True, timeout=60)
        if r.returncode==0 and r.stdout.strip(): return r.stdout, "journal since %s"%mark_dt
    except Exception: pass
    g = REPO/"guard.log"
    if g.exists():
        t = filter_since(g.read_text(errors="replace"), mark_hms)
        if t: return t, "guard.log filtered >= %s (same-day)"%mark_hms
    return "", "none"

def parse(text):
    adm = re.findall(r"guard: admitted cid=(\S+).*?global_in_use=(\d+)", text)
    kl  = re.findall(r"guard: key=key\d+ resolved via [^\n]*", text)
    busy = {}
    for line in kl:
        k = re.search(r"key=(key\d+)", line); b = re.search(r"busy=(\d+)", line)
        if k and b: busy[k.group(1)] = max(busy.get(k.group(1),0), int(b.group(1)))
    st = re.findall(r"guard: stats global=(\d+)/(\d+) waiters=(\d+) held=(\d+) keys=(\S+)", text)
    sp = {}
    for _g,_c,_w,_h,ks in st:
        for pair in ks.split(","):
            if ":" in pair:
                k,v = pair.split(":",1)
                if v.isdigit(): sp[k]=max(sp.get(k,0),int(v))
    pg = [int(x) for x in re.findall(r"peak_global=(\d+)", text)]
    return dict(admitted=len(adm), peak_server=max((int(v) for _c,v in adm), default=None),
        per_key=dict(Counter(re.findall(r"guard: key=(key\d+) resolved via", text))),
        per_key_busy=busy, per_key_sampled=sp,
        method=dict(Counter(re.findall(r"guard: key=key\d+ resolved via (\S+)", text))),
        ordinal=dict(Counter(re.findall(r"\bn=(\d+)\s*$", "\n".join(kl), re.M))),
        call_type=dict(Counter(re.findall(r"call_type=(\S+)", text))),
        spill=len(re.findall(r"guard: spillover to", text)),
        qfull=len(re.findall(r"queue full", text)),
        qtime=len(re.findall(r"guard: queue timeout", text)),
        pcerr=len(re.findall(r"pre_call error", text)),
        dherr=len(re.findall(r"deployment hook error", text)),
        fallback=len(re.findall(r"[Ff]alling back|fallback", text)),
        stats_n=len(st), peak_global_lifetime=max(pg) if pg else None,
        keylines=kl, adm_lines=re.findall(r"guard: admitted cid=[^\n]*", text),
        stat_lines=re.findall(r"guard: stats [^\n]*", text))

def peak_spans(spans):
    ev=[]
    for a,b in spans: ev.append((a,1)); ev.append((b,-1))
    ev.sort(key=lambda x:(x[0],x[1])); cur=best=0
    for _t,d in ev: cur+=d; best=max(best,cur)
    return best

def selftest():
    fails=0
    def chk(l,g,w):
        nonlocal fails
        good=g==w
        if not good: fails+=1
        print("   %-4s %-42s got=%s want=%s"%("OK" if good else "FAIL",l,g,w))
    s=("[guard] 07:00:01 INFO guard: admitted cid=a provisional=alias:x global_in_use=1\n"
       "[guard] 07:00:01 INFO guard: key=key1 resolved via rawmap call_type=CallTypes.anthropic_messages cid=a busy=1 n=1\n"
       "[guard] 07:00:02 INFO guard: admitted cid=b provisional=alias:x global_in_use=96\n"
       "[guard] 07:00:02 INFO guard: key=key1 resolved via rawmap call_type=None cid=b busy=16 n=1\n"
       "[guard] 07:00:02 INFO guard: spillover to key2\n"
       "[guard] 07:00:20 INFO guard: stats global=96/96 waiters=24 held=96 keys=key1:16,key2:14 peak_global=96 peak_keys=key1:16,key2:14\n")
    e=parse(s)
    chk("admissions",e["admitted"],2)
    chk("server peak",e["peak_server"],96)
    chk("per-key busy EXACT (not sampled)",e["per_key_busy"],{"key1":16})
    chk("per-key sampled",e["per_key_sampled"],{"key1":16,"key2":14})
    chk("lifetime peak",e["peak_global_lifetime"],96)
    chk("ordinals",e["ordinal"],{"1":2})
    chk("enum call_type","CallTypes.anthropic_messages" in e["call_type"],True)
    chk("None call_type","None" in e["call_type"],True)
    chk("spillover",e["spill"],1)
    chk("capacity signature matches guard msg",bool(CAP_SIG.search("All keys saturated, queue full")),True)
    chk("capacity signature matches nginx 429",bool(CAP_SIG.search("429 Too Many Requests")),True)
    chk("signature rejects a real bug",bool(CAP_SIG.search("AttributeError: 'X' object")),False)
    old="[guard] 06:00:00 INFO guard: admitted cid=old provisional=alias:x global_in_use=7\n"
    kept=filter_since(old+s,"07:00:00")
    chk("time filter drops older","cid=old" in kept,False)
    chk("time filter keeps window","cid=a" in kept,True)
    chk("touching spans",peak_spans([(0.,1.),(1.,2.)]),1)
    chk("overlapping spans",peak_spans([(0.,2.),(1.,3.)]),2)
    print("PROBE_SELFTEST=%s"%("PASS" if fails==0 else "FAIL"))
    return 0 if fails==0 else 1

def main() -> int:
    ap=argparse.ArgumentParser()
    ap.add_argument("--selftest",action="store_true")
    ap.add_argument("--n",type=int,default=40)
    ap.add_argument("--alias",default="claude-haiku-5")
    ap.add_argument("--max-tokens",type=int,default=16)
    ap.add_argument("--timeout",type=float,default=180)
    ap.add_argument("--prompt",default="ping")
    ap.add_argument("--hold",action="store_true")
    ap.add_argument("--direct",action="store_true")
    ap.add_argument("--wait-stats",type=int,default=40)
    ap.add_argument("--require-saturation",action="store_true")
    a=ap.parse_args()
    if a.selftest: return selftest()
    prompt,mt=a.prompt,a.max_tokens
    if a.hold:
        prompt="Count from 1 to 400. Write one number per line, no commentary."; mt=max(mt,4096)
    port,key=read_env(a.direct)
    if not port or not key:
        print("FAIL: port or LITELLM_MASTER_KEY unavailable"); return 1
    url="http://127.0.0.1:%s/v1/messages"%port
    body=json.dumps({"model":a.alias,"max_tokens":mt,
                     "messages":[{"role":"user","content":prompt}]}).encode()
    op=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    gcap,pcap,nk,qcap,csrc=ceiling()
    mis=(gcap+qcap) if (gcap and qcap is not None) else None
    def one(_i):
        rq=urllib.request.Request(url,data=body,headers={"x-api-key":key,
            "content-type":"application/json","anthropic-version":"2023-06-01"})
        t0=time.time()
        try:
            with op.open(rq,timeout=a.timeout) as r:
                raw=r.read().decode("utf-8","replace"); code=r.getcode()
            model=""
            try: model=(json.loads(raw) or {}).get("model","")
            except Exception: pass
            return (code,t0,time.time(),model,"")
        except urllib.error.HTTPError as e:
            return (e.code,t0,time.time(),"",e.read().decode("utf-8","replace")[:200])
        except Exception as e:
            return (0,t0,time.time(),"",type(e).__name__)
    mdt=time.strftime("%Y-%m-%d %H:%M:%S"); mhms=time.strftime("%H:%M:%S")
    tier="BACKEND (nginx bypassed)" if a.direct else "EDGE (nginx rate-limited)"
    print("== load: n=%d alias=%s max_tokens=%d %s 127.0.0.1:%s =="%(a.n,a.alias,mt,tier,port))
    print("   ceiling         : global=%s per-key=%s keys=%s queue=%s max_in_system=%s [%s]"
          %(gcap,pcap,nk,qcap,mis,csrc))
    t0=time.time()
    with cf.ThreadPoolExecutor(max_workers=a.n) as ex: res=list(ex.map(one,range(a.n)))
    wall=time.time()-t0
    codes=Counter(r[0] for r in res); lat=sorted(r[2]-r[1] for r in res)
    models=Counter(r[3] for r in res if r[3])
    bad=[r for r in res if r[0]!=200]
    cap_rej=[r for r in bad if r[0] in (429,503) or CAP_SIG.search(r[4] or "")]
    print("   http codes      : %s"%dict(codes))
    print("   wall            : %.1fs  client span overlap: %d (UPPER BOUND)"%(wall,peak_spans([(r[1],r[2]) for r in res])))
    if lat: print("   latency p50/p95 : %.2fs / %.2fs"%(lat[len(lat)//2],lat[max(0,int(len(lat)*0.95)-1)]))
    print("   answering model : %s"%dict(models))
    for r in bad[:3]: print("   NON-200 %s: %s"%(r[0],(r[4] or "")[:160]))
    if a.wait_stats>0:
        dl=time.time()+a.wait_stats
        while time.time()<dl:
            t,_=evidence(mdt,mhms)
            if "guard: stats global=" in t: break
            time.sleep(2)
    else: time.sleep(2)
    text,src=evidence(mdt,mhms); e=parse(text)
    print("   evidence source : %s"%src)
    print("   guard admitted  : %d   HTTP200: %d"%(e["admitted"],codes.get(200,0)))
    print("   SERVER peak     : %s  (max global_in_use)"%e["peak_server"])
    print("   per-key totals  : %s"%e["per_key"])
    print("   per-key PEAK    : %s  (exact, from busy=)"%(e["per_key_busy"] or "guard predates HR-24"))
    print("   per-key sampled : %s  (30s ticks, understates)"%e["per_key_sampled"])
    print("   method / ordinal: %s / %s"%(e["method"],e["ordinal"]))
    print("   call_type       : %s"%e["call_type"])
    print("   spillover %d  queue-full-loglines %d  queue-timeout %d  fallback %d"
          %(e["spill"],e["qfull"],e["qtime"],e["fallback"]))
    print("   guard errors    : pre_call=%d deployment_hook=%d"%(e["pcerr"],e["dherr"]))
    for lab,ls in (("admitted",e["adm_lines"]),("key",e["keylines"]),("stats",e["stat_lines"])):
        for line in ls[:1]: print("     [%s] %s"%(lab,line.strip()))
    print("== verdict ==")
    ok=True
    if bad and len(cap_rej)!=len(bad):
        print("   FAIL: %d non-200 responses are NOT capacity rejections"%(len(bad)-len(cap_rej))); ok=False
    elif bad:
        print("   OK  : %d rejections, ALL capacity-signature (enforcement, not a defect)"%len(bad))
        if mis: print("        contract: max_in_system=%s; burst %d -> ~%d expected rejections"%(mis,a.n,max(0,a.n-mis)))
        if e["qfull"]>len(bad):
            print("        NOTE: %d 'queue full' log lines for %d rejections = LiteLLM retry/fallback"%(e["qfull"],len(bad)))
            print("              amplification. Set MYCLAUDE_REJECT_HTTP_STATUS=1 to return 429 and stop it.")
    else:
        print("   OK  : %d/%d HTTP 200"%(a.n,a.n))
    if e["pcerr"] or e["dherr"]:
        print("   FAIL: guard fail-open (%d/%d)"%(e["pcerr"],e["dherr"])); ok=False
    else: print("   OK  : zero guard fail-open errors")
    if e["admitted"]!=codes.get(200,0):
        print("   FAIL: guard admitted %d but %d answered 200 -- evidence incomplete"%(e["admitted"],codes.get(200,0))); ok=False
    else: print("   OK  : every 200 was admitted by the guard")
    if len(models)>1: print("   WARN: multiple models answered %s (fallback)"%dict(models))
    sat = bool(gcap and e["peak_server"] is not None and e["peak_server"]>=gcap)
    if sat: print("   EXERCISED       : global ceiling reached (peak %s >= %s)"%(e["peak_server"],gcap))
    if e["spill"]: print("   EXERCISED       : per-key spillover (%d)"%e["spill"])
    if not sat and not e["spill"]:
        msg=("   NOT EXERCISED   : peak %s vs ceiling %s. Use --hold --direct --alias claude-sonnet-5 and --n > %s."
             %(e["peak_server"],gcap,gcap))
        if a.require_saturation: print(msg.replace("NOT EXERCISED   ","FAIL (required) ")); ok=False
        else: print(msg)
    v="PASS" if ok else "FAIL"
    if ok: v="PASS (saturated)" if (sat or e["spill"]) else "PASS (limits not reached)"
    print("PROBE=%s"%v)
    return 0 if ok else 1

if __name__=="__main__":
    sys.exit(main())
