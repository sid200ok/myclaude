#!/usr/bin/env bash
# =============================================================================
# utils/curl_catalog.sh -- per-key model catalog driven by CURL. SQLite record.
#
# EVERY HTTP call is curl. Keys are read from .env in-process and passed to curl
# on STDIN via --config -, so they appear in neither argv nor stdout nor the DB.
# python3 is used ONLY to render the vision fixture and to write/read SQLite.
#
# WHY 1024 TOKENS. MEASURED on thinkingmachines/inkling-2-mini: max_tokens=64
# returned 503, max_tokens=512 returned 200 with 43 answer chars and 284
# reasoning chars. A 64-token budget is consumed by reasoning, so content is
# empty and the model gets labelled broken by the probe's own parameter.
#
# MODEL-CARD CHECKS, PER KIND -- not one global "usable" flag:
#   chat    answers with content
#   stream  yields content; TTFB is curl's time_starttransfer, total time_total
#   think   reasons AND answers (reasoning_content and content both non-zero)
#   vision  reads a FRESH unguessable number back EXACTLY
# Many listed ids are embeddings/guards/retrieval: a chat probe against them
# fails CORRECTLY, and that is recorded as a category, not a defect.
#
# VERBS
#   list                 GET /v1/models on every key -> curl_listing
#   test KEY MODEL       all kinds for one pair       -> curl_probe
#   probe-all [KEY]      chat every listed pair, then deepen the chat-OK ones
#                        (CC_BUDGET seconds, default 3600; unreached counted)
#   sweep [KEY]          deepen chat-OK pairs only (no chat phase)
#   show                 the tables, with RUNNING until finished_utc is set
#
# EXIT 0 done | 1 refused | 2 usage | 3 unknown
# =============================================================================
set -uo pipefail
REPO="${MYCLAUDE_DIR:-${MYCLAUDE_INSTALL_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}}"
ST="${MYCLAUDE_STATE_DIR:-$HOME/.local/state/myclaude}"
DB="$ST/model-catalog.db"
PY="$REPO/venv/bin/python"
API="https://integrate.api.nvidia.com/v1"
T="$(TMPDIR=/tmp mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
mkdir -p "$ST"; chmod 700 "$ST"
[ -x "$PY" ] || { echo "curl_catalog: venv python absent: $PY" >&2; exit 1; }
[ -f "$REPO/.env" ] || { echo "curl_catalog: .env absent" >&2; exit 1; }

_key(){ sed -n "s/^NVIDIA_API_KEY_$1=//p" "$REPO/.env" | head -1 | tr -d '"'\''' ; }
# HTTP is curl. The key rides STDIN, never argv.
_curl(){ local n="$1"; shift
  printf 'header = "Authorization: Bearer %s"\n' "$(_key "$n")" \
    | curl -sS --config - "$@"; }

_db(){ env -u VIRTUAL_ENV -u PYTHONPATH PYTHONNOUSERSITE=1 "$PY" - "$DB" "$@" <<'PYEOF'
import json,os,sqlite3,sys,time
db=sys.argv[1]; op=sys.argv[2]; a=sys.argv[3:]
cx=sqlite3.connect(db)
cx.executescript("""
CREATE TABLE IF NOT EXISTS curl_run(run_id INTEGER PRIMARY KEY AUTOINCREMENT,
  started_utc TEXT, finished_utc TEXT, scope TEXT, keys INTEGER,
  not_reached INTEGER DEFAULT 0);
CREATE TABLE IF NOT EXISTS curl_listing(run_id INTEGER, key INTEGER, model TEXT,
  model_type TEXT, PRIMARY KEY(run_id,key,model));
CREATE TABLE IF NOT EXISTS curl_latency(run_id INTEGER, key INTEGER, model TEXT,
  http INTEGER, ttfb REAL, ttf_reasoning REAL, ttf_content REAL, total REAL,
  answer_chars INTEGER, reasoning_chars INTEGER, verdict TEXT,
  PRIMARY KEY(run_id,key,model));
CREATE TABLE IF NOT EXISTS curl_probe(run_id INTEGER, key INTEGER, model TEXT,
  kind TEXT, http INTEGER, ttfb REAL, total REAL, answer_chars INTEGER,
  reasoning_chars INTEGER, verdict TEXT, PRIMARY KEY(run_id,key,model,kind));
""")
# D-221: an existing DB predates not_reached. ALTER is idempotent via try.
try: cx.execute("ALTER TABLE curl_run ADD COLUMN not_reached INTEGER DEFAULT 0")
except Exception: pass
now=time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime())
if op=="newrun":
    c=cx.execute("INSERT INTO curl_run(started_utc,scope,keys) VALUES(?,?,?)",(now,a[0],int(a[1])))
    cx.commit(); print(c.lastrowid)
elif op=="finish":
    cx.execute("UPDATE curl_run SET finished_utc=?, not_reached=? WHERE run_id=?",
               (now,int(a[1]) if len(a)>1 else 0,int(a[0]))); cx.commit(); print("ok")
elif op=="listing":
    rid=int(a[0]); k=int(a[1]); recs=json.load(open(a[2])).get("data",[])
    cx.executemany("INSERT OR REPLACE INTO curl_listing VALUES(?,?,?,?)",
                   [(rid,k,m["id"],m.get("model_type") or "") for m in recs])
    cx.commit(); print(len(recs))
elif op=="latency":
    cx.execute("INSERT OR REPLACE INTO curl_latency VALUES(?,?,?,?,?,?,?,?,?,?,?)",
               (int(a[0]),int(a[1]),a[2],int(a[3]),float(a[4]),float(a[5]),
                float(a[6]),float(a[7]),int(a[8]),int(a[9]),a[10]))
    cx.commit(); print("ok")
elif op=="transport":
    rid=cx.execute("SELECT MAX(run_id) FROM curl_run WHERE scope='probe-all'").fetchone()[0]
    if not rid: sys.exit(0)
    q="SELECT DISTINCT key,model FROM curl_probe WHERE run_id=? AND verdict='TRANSPORT'"; args=[rid]
    if a and a[0]: q+=" AND key=?"; args.append(int(a[0]))
    for k,m in cx.execute(q+" ORDER BY key,model",args): print("%d\t%s"%(k,m))
elif op=="probe":
    cx.execute("INSERT OR REPLACE INTO curl_probe VALUES(?,?,?,?,?,?,?,?,?,?)",
               (int(a[0]),int(a[1]),a[2],a[3],int(a[4]),float(a[5]),float(a[6]),
                int(a[7]),int(a[8]),a[9]))
    cx.commit(); print("ok")
elif op=="pairs":
    rid=cx.execute("SELECT MAX(run_id) FROM curl_listing").fetchone()[0]
    if not rid: sys.exit(0)
    q="SELECT key,model FROM curl_listing WHERE run_id=?"; args=[rid]
    if a and a[0]: q+=" AND key=?"; args.append(int(a[0]))
    for k,m in cx.execute(q+" ORDER BY key,model",args): print("%d\t%s"%(k,m))
elif op=="chatok":
    key=a[0] if len(a)>0 and a[0] else ""
    rid=a[1] if len(a)>1 and a[1] else ""
    q="SELECT DISTINCT key,model FROM curl_probe WHERE kind='chat' AND verdict='OK'"
    if rid: q+=" AND run_id="+str(int(rid))
    if key: q+=" AND key="+str(int(key))
    for k,m in cx.execute(q+" ORDER BY key,model"): print("%d\t%s"%(k,m))
elif op=="show":
    print("   -- RUNS (RUNNING until finished_utc is set) --")
    for r in cx.execute("SELECT run_id,started_utc,COALESCE(finished_utc,'RUNNING'),scope,keys,COALESCE(not_reached,0) FROM curl_run ORDER BY run_id"):
        n=cx.execute("SELECT COUNT(*) FROM curl_probe WHERE run_id=?",(r[0],)).fetchone()[0]
        l=cx.execute("SELECT COUNT(*) FROM curl_listing WHERE run_id=?",(r[0],)).fetchone()[0]
        print("   run=%s start=%s finish=%s scope=%s keys=%s not_reached=%s listings=%d probes=%d"%(*r,l,n))
    print("   -- LISTINGS per key (newest run) --")
    for r in cx.execute("SELECT key,COUNT(*) FROM curl_listing WHERE run_id=(SELECT MAX(run_id) FROM curl_listing) GROUP BY key ORDER BY key"):
        print("   key%s lists %d model(s)"%r)
    print("   -- PROBES by kind/verdict --")
    for r in cx.execute("SELECT kind,verdict,COUNT(*) FROM curl_probe GROUP BY kind,verdict ORDER BY kind,verdict"):
        print("   %-7s %-16s %s"%r)
    print("   -- FASTEST STREAMS (content-bearing, by TTFB) --")
    for r in cx.execute("SELECT model,MIN(ttfb),AVG(total) FROM curl_probe WHERE kind='stream' AND verdict='OK' GROUP BY model ORDER BY MIN(ttfb) LIMIT 8"):
        print("   %-46s ttfb=%.2fs total=%.2fs"%(r[0].split("/")[-1],r[1],r[2]))
    print("   -- THINK: reasons AND answers --")
    for r in cx.execute("SELECT model,MAX(reasoning_chars),MAX(answer_chars) FROM curl_probe WHERE kind='think' AND verdict='OK' GROUP BY model"):
        print("   %-46s reasoning=%d answer=%d"%(r[0].split("/")[-1],r[1],r[2]))
    print("   -- VISION confirmed --")
    for r in cx.execute("SELECT DISTINCT model FROM curl_probe WHERE kind='vision' AND verdict='OK'"):
        print("   %s"%r[0])
cx.close()
PYEOF
}

# One kind. Writes one curl_probe row. Prints one line.
_probe(){
  local rid="$1" k="$2" m="$3" kind="$4" mt=1024 body expect=""
  # D-222: a fresh body per probe. The fixed $T/b was REUSED, so on a timeout
  # curl wrote nothing and the classifier read the PREVIOUS model's response.
  # MEASURED: inkling OK ans=2 rea=165, then inkling-2-small and glm both
  # http=000 ans=2 rea=165 -- and minimax/kimi/bolt inherited MODEL-NOT-FOUND
  # from gemma. Verdicts and counts crossed between models.
  local out; out="$(mktemp "$T/body.XXXXXX")"
  # D-222: chat gets the SAME budget as every other kind. 64 tokens are
  # consumed by reasoning on a thinking model: measured lightning rea=188..227
  # with ans=0, so six EMPTY-ANSWER rows were this parameter, not the model.
  mt="${CC_MAXTOK:-1024}"
  if [ "$kind" = vision ]; then
    expect="$(env -u VIRTUAL_ENV -u PYTHONPATH "$PY" - "$T/img.json" <<'PYV'
import base64,io,json,random,sys
from PIL import Image,ImageDraw,ImageFont
n=random.randint(100000,999999)
f=ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",64)
im=Image.new("RGB",(520,140),"white"); ImageDraw.Draw(im).text((24,34),str(n),font=f,fill="black")
b=io.BytesIO(); im.save(b,format="PNG")
url="data:image/png;base64,"+base64.b64encode(b.getvalue()).decode()
json.dump({"model":sys.argv[2] if len(sys.argv)>2 else "","max_tokens":1024,
  "messages":[{"role":"user","content":[
    {"type":"text","text":"Read the number in this image. Reply with the digits only."},
    {"type":"image_url","image_url":{"url":url}}]}]},open(sys.argv[1],"w"))
print(n)
PYV
)" || { echo "   vision fixture failed"; return 1; }
    env -u VIRTUAL_ENV -u PYTHONPATH "$PY" -c "
import json,sys
d=json.load(open('$T/img.json')); d['model']='$m'
json.dump(d,open('$T/img.json','w'))"
    body="@$T/img.json"
  else
    cat > "$T/req.json" <<JEOF
{"model":"$m","max_tokens":$mt,"messages":[{"role":"user","content":"What is 7 plus 5? Answer briefly."}]$( [ "$kind" = stream ] && echo ',"stream":true' )$( [ "$kind" = think ] && echo ',"chat_template_kwargs":{"enable_thinking":true}' )}
JEOF
    body="@$T/req.json"
  fi
  local w
  : > "$out"
  w="$(_curl "$k" --max-time "${CC_TIMEOUT:-25}" -o "$out" \
        -w '%{http_code} %{time_starttransfer} %{time_total}' \
        -H 'Content-Type: application/json' -X POST "$API/chat/completions" -d "$body")" || w="000 0 0"
  local http ttfb total; read -r http ttfb total <<< "$w"
  local res
  res="$(env -u VIRTUAL_ENV -u PYTHONPATH "$PY" - "$out" "$kind" "$http" "$expect" <<'PYC'
import json,sys
p,kind,http,expect=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]
# D-222: http=000 means NO response arrived. Parsing any file then is reading
# something else. Zero the counts and return TRANSPORT without touching bytes.
if http=="000":
    print("0 0 TRANSPORT"); raise SystemExit(0)
raw=open(p,encoding="utf-8",errors="replace").read()
ans=rea=0
if kind=="stream":
    for line in raw.split("\n"):
        if not line.startswith("data:"): continue
        if line.strip()=="data: [DONE]": break
        try: d=json.loads(line[5:])
        except Exception: continue
        dl=(d.get("choices") or [{}])[0].get("delta",{})
        ans+=len(dl.get("content") or ""); rea+=len(dl.get("reasoning_content") or "")
else:
    try:
        m=(json.loads(raw).get("choices") or [{}])[0].get("message",{})
        ans=len(m.get("content") or ""); rea=len(m.get("reasoning_content") or "")
        txt=m.get("content") or ""
    except Exception: txt=""
if http!="200":
    if "Not found for account" in raw: v="MODEL-NOT-FOUND"
    elif "safety screening" in raw or "classifier timed out" in raw: v="SAFETY"
    elif http in ("401","403"): v="AUTH"
    elif http=="429": v="RATE"
    elif http=="000": v="TRANSPORT"
    else: v="OTHER-"+http
elif "multimodal processing is not enabled" in raw:
    # D-223: a SERVING-LAYER capability, not a transient error. MEASURED body:
    # "Received multimodal data but multimodal processing is not enabled."
    # lightning and laguna are text-only here; retrying cannot change it.
    v="NOT-MULTIMODAL"
elif kind=="vision":
    v="OK" if "".join(c for c in txt if c.isdigit())==expect and expect else "VISION-WRONG"
elif kind=="think":
    v="OK" if rea>0 and ans>0 else ("NO-REASONING" if rea==0 else "NO-ANSWER")
elif kind=="stream":
    v="OK" if ans>0 else ("REASONING-ONLY" if rea>0 else "STREAM-EMPTY")
else:
    v="OK" if ans>0 else "EMPTY-ANSWER"
print("%d %d %s"%(ans,rea,v))
PYC
)"
  rm -f -- "$out"
  local ans rea verdict; read -r ans rea verdict <<< "$res"
  _db probe "$rid" "$k" "$m" "$kind" "$http" "$ttfb" "$total" "$ans" "$rea" "$verdict" >/dev/null
  printf '   key%s %-44s %-7s http=%-4s ttfb=%-6s ans=%-5s rea=%-5s %s\n' \
    "$k" "${m##*/}" "$kind" "$http" "$ttfb" "$ans" "$rea" "$verdict"
}

case "${1:-}" in
  list)
    N=$(grep -c '^NVIDIA_API_KEY_[0-9]*=' "$REPO/.env" || true)
    RID="$(_db newrun list "$N")"
    echo "== curl_catalog list (run $RID) =="
    for k in $(seq 1 "$N"); do
      [ -n "$(_key "$k")" ] || { echo "   key$k absent"; continue; }
      H="$(_curl "$k" --max-time 40 -o "$T/l.$k" -w '%{http_code}' "$API/models")"
      if [ "$H" = 200 ]; then
        C="$(_db listing "$RID" "$k" "$T/l.$k")"
        printf '   key%s HTTP 200  %s models recorded\n' "$k" "$C"
      else printf '   key%s HTTP %s -- cannot enumerate\n' "$k" "$H"; fi
    done
    _db finish "$RID" >/dev/null; echo "CURL_CATALOG=LISTED" ;;
  test)
    [ $# -ge 3 ] || { echo "usage: curl_catalog.sh test KEY MODEL" >&2; exit 2; }
    RID="$(_db newrun test 1)"
    echo "== curl_catalog test key$2 $3 (run $RID) =="
    for kind in chat stream think vision; do _probe "$RID" "$2" "$3" "$kind"; done
    _db finish "$RID" >/dev/null; echo "CURL_CATALOG=TESTED" ;;
  sweep)
    RID="$(_db newrun sweep 0)"; n=0
    echo "== curl_catalog sweep (run $RID) =="
    while IFS=$'\t' read -r k m; do
      [ -n "${m:-}" ] || continue
      for kind in stream think vision; do _probe "$RID" "$k" "$m" "$kind"; done
      n=$((n+1))
    done < <(_db chatok "${2:-}")
    _db finish "$RID" >/dev/null
    echo "   pairs swept: $n"; echo "CURL_CATALOG=SWEPT" ;;
  probe-all)
    # D-221: probe-all has a CHAT phase. sweep only DEEPENS pairs already proven
    # by chat, and nothing produced those rows, so a full sweep covered ONE pair.
    # Phase 1 chats every listed pair; phase 2 deepens only what answered. A
    # wall-clock budget caps the run and unreached cells are counted, not dropped.
    N=$(grep -c '^NVIDIA_API_KEY_[0-9]*=' "$REPO/.env" || true)
    RID="$(_db newrun probe-all "$N")"
    # D-222: phase 1 ate the WHOLE budget (3610s of 3600) so phase 2 ran zero
    # probes. Reserve a share for the deeper phase, and check the deadline
    # against the SHARE, not the total.
    BUD="${CC_BUDGET:-3600}"; T0=$(date +%s); LEFT=0; NC=0; ND=0
    P1=$(( BUD * ${CC_PHASE1_PCT:-60} / 100 ))
    echo "   budget=${BUD}s phase1-share=${P1}s per-call=${CC_TIMEOUT:-25}s"
    echo "== curl_catalog probe-all (run $RID, budget ${BUD}s) =="
    echo "   phase 1: chat on every listed pair"
    while IFS=$'\t' read -r k m; do
      [ -n "${m:-}" ] || continue
      if [ $(( $(date +%s) - T0 )) -ge "$P1" ]; then LEFT=$((LEFT+1)); continue; fi
      _probe "$RID" "$k" "$m" chat; NC=$((NC+1))
    done < <(_db pairs "${2:-}")
    echo "   phase 1 done: chat=$NC not-reached=$LEFT"
    echo "   phase 2: stream/think/vision on THIS run's chat-OK pairs"
    while IFS=$'\t' read -r k m; do
      [ -n "${m:-}" ] || continue
      for kind in stream think vision; do
        if [ $(( $(date +%s) - T0 )) -ge "$BUD" ]; then LEFT=$((LEFT+1)); continue; fi
        _probe "$RID" "$k" "$m" "$kind"; ND=$((ND+1))
      done
    done < <(_db chatok "${2:-}" "$RID")
    _db finish "$RID" "$LEFT" >/dev/null
    echo "   chat=$NC deeper=$ND not-reached=$LEFT elapsed=$(( $(date +%s) - T0 ))s"
    echo "CURL_CATALOG=PROBED" ;;
  card)
    # D-222: the PROVIDER'S OWN example payload, per model card. A generic ping
    # cannot exercise a tool-calling model or an image model. Keys ride STDIN.
    [ $# -ge 3 ] || { echo "usage: curl_catalog.sh card KEY MODEL" >&2; exit 2; }
    K="$2"; M="$3"; RID="$(_db newrun card 1)"
    echo "== curl_catalog card key$K $M (run $RID) =="
    case "$M" in
      minimaxai/minimax-m3.1-flash)
        cat > "$T/card.json" <<'J1'
{"model":"minimaxai/minimax-m3.1-flash","max_tokens":16384,"seed":0,"stream":true,
 "temperature":1,"top_p":0.95,
 "messages":[{"role":"user","content":[
   {"type":"text","text":"What is in this image?"},
   {"type":"image_url","image_url":{"url":"https://assets.ngc.nvidia.com/products/api-catalog/phi-3-5-vision/example1b.jpg"}}]}]}
J1
        ;;
      moonshotai/kimi-k3.1-pro)
        cat > "$T/card.json" <<'J2'
{"model":"moonshotai/kimi-k3.1-pro","max_tokens":16384,"seed":0,"stream":true,
 "reasoning_effort":"low",
 "messages":[{"role":"user","content":[
   {"type":"text","text":"What is in this image?"},
   {"type":"image_url","image_url":{"url":"https://assets.ngc.nvidia.com/products/api-catalog/phi-3-5-vision/example1b.jpg"}}]}]}
J2
        ;;
      z-ai/glm-5.3-flash)
        cat > "$T/card.json" <<'J3'
{"model":"z-ai/glm-5.3-flash","max_tokens":1024,"stream":true,"temperature":0.5,
 "top_p":1,"stop":null,"frequency_penalty":0,"presence_penalty":0,"seed":0,
 "messages":[{"role":"system","content":"You are a helpful assistant."},
             {"role":"user","content":"Which number is larger, 9.11 or 9.8?"}],
 "tools":[{"type":"function","function":{"name":"name_a_color",
   "description":"Returns color names for a given color_hex.",
   "parameters":{"type":"object","properties":{"color_hex":{"type":"string",
     "description":"A hexadecimal color value as a string."}},"required":["color_hex"]}}}]}
J3
        ;;
      *) echo "   no provider card recorded for $M -- use test KEY MODEL" >&2
         _db finish "$RID" 0 >/dev/null; exit 2 ;;
    esac
    CO="$(mktemp "$T/cardout.XXXXXX")"
    W="$(_curl "$K" --max-time "${CC_CARD_TIMEOUT:-180}" -o "$CO" \
          -w '%{http_code} %{time_starttransfer} %{time_total}' \
          -H 'Content-Type: application/json' -X POST "$API/chat/completions" \
          -d "@$T/card.json")" || W="000 0 0"
    read -r H TB TT <<< "$W"
    RES="$(env -u VIRTUAL_ENV -u PYTHONPATH "$PY" - "$CO" "$H" <<'PYC'
import json,sys
p,http=sys.argv[1],sys.argv[2]
if http=="000":
    print("0 0 0 TRANSPORT"); raise SystemExit(0)
raw=open(p,encoding="utf-8",errors="replace").read()
ans=rea=tools=0
for line in raw.split("\n"):
    if not line.startswith("data:"): continue
    if line.strip()=="data: [DONE]": break
    try: d=json.loads(line[5:])
    except Exception: continue
    dl=(d.get("choices") or [{}])[0].get("delta",{})
    ans+=len(dl.get("content") or ""); rea+=len(dl.get("reasoning_content") or "")
    tools+=len(dl.get("tool_calls") or [])
if http!="200":
    v=("MODEL-NOT-FOUND" if "Not found for account" in raw else
       "SAFETY" if ("safety screening" in raw or "classifier timed out" in raw) else
       "AUTH" if http in ("401","403") else "RATE" if http=="429" else "OTHER-"+http)
else:
    v="OK" if (ans or tools) else ("REASONING-ONLY" if rea else "EMPTY")
print("%d %d %d %s"%(ans,rea,tools,v))
PYC
)"
    read -r A2 R2 TC V <<< "$RES"
    _db probe "$RID" "$K" "$M" card "$H" "$TB" "$TT" "$A2" "$R2" "$V" >/dev/null
    printf '   key%s %-38s card http=%-4s ttfb=%-8s ans=%-5s rea=%-5s tools=%-3s %s\n' \
      "$K" "${M##*/}" "$H" "$TB" "$A2" "$R2" "$TC" "$V"
    rm -f -- "$CO"
    _db finish "$RID" 0 >/dev/null; echo "CURL_CATALOG=CARD" ;;
  latency)
    # D-223: Recv-only content marker. The previous parser searched the WHOLE
    # trace, so '"content":"' matched the OUTBOUND request body and reported
    # content 173s BEFORE the first byte -- an impossible number. Only lines
    # inside a '<= Recv data' block are inbound.
    [ $# -ge 3 ] || { echo "usage: curl_catalog.sh latency KEY MODEL" >&2; exit 2; }
    K="$2"; M="$3"; RID="$(_db newrun latency 1)"
    echo "== curl_catalog latency key$K $M (run $RID) =="
    cat > "$T/lat.json" <<JEOF
{"model":"$M","max_tokens":1024,"stream":true,"temperature":0.5,"top_p":1,
 "chat_template_kwargs":{"enable_thinking":true},
 "messages":[{"role":"user","content":"What is 17 multiplied by 23? Answer briefly."}]}
JEOF
    LO="$(mktemp "$T/lat.XXXXXX")"; TR="$(mktemp "$T/tr.XXXXXX")"
    W="$(_curl "$K" -N --max-time "${CC_LAT_TIMEOUT:-300}" \
          --trace-time --trace-ascii "$TR" -o "$LO" \
          -w '%{http_code} %{time_starttransfer} %{time_total}' \
          -H 'Content-Type: application/json' -H 'Accept: text/event-stream' \
          -X POST "$API/chat/completions" -d "@$T/lat.json")" || W="000 0 0"
    read -r H TB TT <<< "$W"
    R2="$(env -u VIRTUAL_ENV -u PYTHONPATH "$PY" - "$LO" "$TR" "$H" <<'PYL'
import json,re,sys
p,tr,http=sys.argv[1],sys.argv[2],sys.argv[3]
def sec(t):
    h,m,s=t.split(":"); return int(h)*3600+int(m)*60+float(s)
lines=open(tr,encoding="utf-8",errors="replace").read().split("\n")
st=[(sec(m.group(1)),i) for i,l in enumerate(lines)
    if (m:=re.match(r'^(\d\d:\d\d:\d\d\.\d+)',l))]
t0=st[0][0] if st else 0.0
recv=rea=cont=None; inrecv=False; ts=t0
for l in lines:
    m=re.match(r'^(\d\d:\d\d:\d\d\.\d+)\s+(.*)$',l)
    if m:
        ts=sec(m.group(1)); inrecv = "<= Recv data" in m.group(2)
        if inrecv and recv is None: recv=ts
        continue
    if not inrecv: continue
    if rea is None and '"reasoning_content":"' in l and '"reasoning_content":""' not in l: rea=ts
    if cont is None and '"content":"' in l and '"content":""' not in l: cont=ts
a=r=0
raw=open(p,encoding="utf-8",errors="replace").read()
for l in raw.split("\n"):
    if not l.startswith("data:") or l.strip()=="data: [DONE]": continue
    try: d=json.loads(l[5:])
    except Exception: continue
    dl=(d.get("choices") or [{}])[0].get("delta",{})
    a+=len(dl.get("content") or ""); r+=len(dl.get("reasoning_content") or "")
f=lambda x: round(x-t0,3) if x is not None else -1.0
v=("TRANSPORT" if http=="000" else "OK" if http=="200" and (a or r) else "OTHER-"+http)
print("%.3f %.3f %.3f %d %d %s"%(f(recv),f(rea),f(cont),a,r,v))
PYL
)"
    read -r FB FR FC AC RC V <<< "$R2"
    _db latency "$RID" "$K" "$M" "$H" "$FB" "$FR" "$FC" "$TT" "$AC" "$RC" "$V" >/dev/null
    printf '   key%s %-30s http=%-4s ttfb=%-9s ttf_reason=%-9s ttf_content=%-9s total=%-9s ans=%-5s rea=%-5s %s\n' \
      "$K" "${M##*/}" "$H" "$FB" "$FR" "$FC" "$TT" "$AC" "$RC" "$V"
    env -u VIRTUAL_ENV -u PYTHONPATH "$PY" -c "
import sys
fb,fc=float(sys.argv[1]),float(sys.argv[2])
print('   ORDER SANE (content >= first byte) : %s'%(fc<0 or fb<0 or fc>=fb))" "$FB" "$FC"
    rm -f -- "$LO" "$TR"
    _db finish "$RID" 0 >/dev/null; echo "CURL_CATALOG=LATENCY" ;;
  slow)
    # D-223: a 20s cap labels a WORKING model TRANSPORT. MEASURED: glm answers at
    # 173s and qwen at 111s -- above qwen's own prior max of 51.6s, so a 2x-max
    # derived cap would have timed out a call that succeeds. Re-probe only the
    # TRANSPORT cells, at a long cap, bounded, and record which tier answered.
    RID="$(_db newrun slow 0)"; T0=$(date +%s); N=0; LEFT=0
    BUD="${CC_BUDGET:-3600}"
    echo "== curl_catalog slow (run $RID, per-call ${CC_SLOW_TIMEOUT:-240}s, budget ${BUD}s) =="
    while IFS=$'\t' read -r k m; do
      [ -n "${m:-}" ] || continue
      if [ $(( $(date +%s) - T0 )) -ge "$BUD" ]; then LEFT=$((LEFT+1)); continue; fi
      CC_TIMEOUT="${CC_SLOW_TIMEOUT:-240}" _probe "$RID" "$k" "$m" chat; N=$((N+1))
    done < <(_db transport "${2:-}")
    _db finish "$RID" "$LEFT" >/dev/null
    echo "   re-probed=$N not-reached=$LEFT elapsed=$(( $(date +%s) - T0 ))s"
    echo "CURL_CATALOG=SLOW" ;;
  show) _db show ;;
  -h|--help) awk 'NR==1{next} /^[[:space:]]*#/{print;next} {exit}' "$0"; exit 0 ;;
  *) echo "usage: curl_catalog.sh {list|latency KEY MODEL|slow [KEY]|probe-all [KEY]|test KEY MODEL|card KEY MODEL|sweep [KEY]|show}" >&2; exit 2 ;;
esac
