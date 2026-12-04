#!/bin/bash
# multinode_bench.sh -- run on the head node
# One model split across the head + N workers via llama.cpp RPC, benchmarked two ways:
#   bench   : llama-bench (synthetic, repeatable)
#   prompts : llama-server + your prompts file (real end-to-end behaviour)
#
# Usage: bash multinode_bench.sh [--suite bench|prompts|both] [options]
#   --suite S      what to run (default: both)
#   --prompts F    prompts file, one per line (default: prompts.txt, created if missing)
#   --repeats N    passes over the prompts file (default 3)
#   --n-predict N  tokens to generate per prompt (default 128)
#   --allow-cpu    continue without asking in a mixed GPU/CPU cluster
#   --gpu-only     stop if any node would run in cpu mode
#   --head-mode M  override the head node's mode (gpu|cpu)

WORKERS=(node2 node3 node4)                 # EDIT: worker hostnames (head = this machine)
PORT=50052                                  # rpc-server port on workers
SERVER_PORT=8080                            # llama-server port on the head (localhost only)
LLAMA_DIR=/shared/llama-cpp/llama.cpp
MODEDIR=/shared/llama-cpp/node-modes
MODEL_DIR=/shared/llama-cpp/models
CTX=4096

SUITE=both; PROMPTS=prompts.txt; REPEATS=3; N_PREDICT=128; POLICY=ask; HEAD_MODE=""
die() { echo "ERROR: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --suite)      SUITE="$2"; shift ;;
    --prompts)    PROMPTS="$2"; shift ;;
    --repeats)    REPEATS="$2"; shift ;;
    --n-predict)  N_PREDICT="$2"; shift ;;
    --allow-cpu)  POLICY=allow ;;
    --gpu-only)   POLICY=gpu-only ;;
    --head-mode)  HEAD_MODE="$2"; shift ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done
RUN_BENCH=0; RUN_PROMPTS=0
case "$SUITE" in
  bench)   RUN_BENCH=1 ;;
  prompts) RUN_PROMPTS=1 ;;
  both)    RUN_BENCH=1; RUN_PROMPTS=1 ;;
  *) die "--suite must be bench, prompts or both" ;;
esac

MODEL=$(find -L "$MODEL_DIR" -name "*.gguf" -size +100M 2>/dev/null | grep -v mmproj | head -1)
[ -z "$MODEL" ] && die "No model found in $MODEL_DIR."
echo "Using model: $MODEL | suite: $SUITE"

if [ $RUN_PROMPTS -eq 1 ] && [ ! -f "$PROMPTS" ]; then
  cat > "$PROMPTS" <<'EOF'
Explain how a CPU cache works in simple terms.
Write a short Python function that checks whether a number is prime, and explain it.
Summarise the main differences between TCP and UDP.
Give three practical tips for writing readable shell scripts.
Describe what a job scheduler does on an HPC cluster.
EOF
  echo "Created default prompts file: $PROMPTS (one prompt per line, edit as you like)"
fi

# ---------- resolve each node's mode ----------
ssh_q() { ssh -o BatchMode=yes "$@" < /dev/null; }

if [ -z "$HEAD_MODE" ]; then
  f="$MODEDIR/$(hostname -s).mode"
  if [ -r "$f" ]; then HEAD_MODE=$(tr -d '[:space:]' < "$f")
  elif nvidia-smi -L >/dev/null 2>&1 && [ -d "$LLAMA_DIR/build-gpu/bin" ]; then HEAD_MODE=gpu
  else HEAD_MODE=cpu; fi
fi
case "$HEAD_MODE" in gpu|cpu) ;; *) die "bad head mode: $HEAD_MODE" ;; esac

declare -A WMODE WTHREADS
for h in "${WORKERS[@]}"; do
  f="$MODEDIR/${h%%.*}.mode"
  if [ -r "$f" ]; then WMODE[$h]=$(tr -d '[:space:]' < "$f")
  else
    if ssh_q "$h" "nvidia-smi -L" >/dev/null 2>&1; then WMODE[$h]=gpu; else WMODE[$h]=cpu; fi
    echo "WARNING: no mode file for $h; detected '${WMODE[$h]}' over ssh (run computenode_install.sh to record it)." >&2
  fi
  case "${WMODE[$h]}" in gpu|cpu) ;; *) die "bad mode for $h: ${WMODE[$h]}" ;; esac
  [ -x "$LLAMA_DIR/build-${WMODE[$h]}/bin/rpc-server" ] \
    || die "$LLAMA_DIR/build-${WMODE[$h]}/bin/rpc-server missing (headnode_install.sh --mode ${WMODE[$h]})"
  WTHREADS[$h]=$(ssh_q "$h" "lscpu -p=Core,Socket | grep -v '^#' | sort -u | wc -l")
done

# ---------- mixed / cpu policy ----------
NGPU=0; NCPU=0
[ "$HEAD_MODE" = gpu ] && NGPU=$((NGPU+1)) || NCPU=$((NCPU+1))
for h in "${WORKERS[@]}"; do [ "${WMODE[$h]}" = gpu ] && NGPU=$((NGPU+1)) || NCPU=$((NCPU+1)); done
if   [ $NCPU -eq 0 ]; then TAG=gpu
elif [ $NGPU -eq 0 ]; then TAG=cpu
else TAG=mixed; fi
echo "Node modes: head=$HEAD_MODE $(for h in "${WORKERS[@]}"; do printf '%s=%s ' "$h" "${WMODE[$h]}"; done)"
[ "$POLICY" = gpu-only ] && [ $NCPU -gt 0 ] && die "$NCPU node(s) in cpu mode and --gpu-only was set."
if [ "$TAG" = mixed ] && [ "$POLICY" = ask ]; then
  if [ -t 0 ]; then
    read -rp "Mixed GPU/CPU cluster: results are hard to compare. Continue? [y/N] " a
    [[ $a =~ ^[Yy] ]] || exit 1
  else die "mixed GPU/CPU cluster; rerun with --allow-cpu to continue non-interactively."; fi
fi

# ---------- head binaries ----------
HEAD_BIN="$LLAMA_DIR/build-$HEAD_MODE/bin"
export PATH="$HEAD_BIN:/usr/local/cuda/bin:$PATH"
export LD_LIBRARY_PATH="/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}"
if [ $RUN_BENCH -eq 1 ]; then
  if   [ -x "$HEAD_BIN/llama" ];       then BENCH=("$HEAD_BIN/llama" bench)
  elif [ -x "$HEAD_BIN/llama-bench" ]; then BENCH=("$HEAD_BIN/llama-bench")
  else die "no llama / llama-bench in $HEAD_BIN"; fi
  echo "Bench command:  ${BENCH[*]}"
fi
if [ $RUN_PROMPTS -eq 1 ]; then
  if   [ -x "$HEAD_BIN/llama-server" ]; then SERVER=("$HEAD_BIN/llama-server")
  elif [ -x "$HEAD_BIN/llama" ];        then SERVER=("$HEAD_BIN/llama" serve)
  else die "no llama-server / llama in $HEAD_BIN"; fi
  echo "Server command: ${SERVER[*]}"
fi

HEAD_THREADS=$(lscpu -p=Core,Socket | grep -v '^#' | sort -u | wc -l)
NGL_RPC=99                         # layers must be offloaded for remote RPC devices to be used
OUT=results/${SUITE}_${TAG}_$(date +%Y%m%d_%H%M%S)
mkdir -p "$OUT"
[ $RUN_PROMPTS -eq 1 ] && cp "$PROMPTS" "$OUT/prompts_used.txt"
{ echo "suite: $SUITE"; echo "tag: $TAG"; echo "head: $HEAD_MODE"; for h in "${WORKERS[@]}"; do echo "$h: ${WMODE[$h]}"; done; } > "$OUT/modes.txt"
echo "Output: $OUT"

# ---------- cleanup ----------
SERVER_PID=""
stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill -- -"$SERVER_PID" 2>/dev/null || kill "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
    SERVER_PID=""
  fi
}
stop_workers() {
  for h in "${WORKERS[@]}"; do ssh_q "$h" "pkill -f rpc-server" 2>/dev/null; done
  sleep 2
}
trap 'stop_server; stop_workers' EXIT

# ---------- workers ----------
start_workers() {                  # $1 = how many workers
  stop_workers
  for h in "${WORKERS[@]:0:$1}"; do
    m=${WMODE[$h]}; bin="$LLAMA_DIR/build-$m/bin/rpc-server"
    tflag=""; [ "$m" = cpu ] && tflag="-t ${WTHREADS[$h]}"
    ssh_q "$h" "export LD_LIBRARY_PATH=/usr/local/cuda/lib64:\${LD_LIBRARY_PATH:-}; nohup $bin -H 0.0.0.0 -p $PORT $tflag > /tmp/rpc-server.log 2>&1 &"
  done
  for h in "${WORKERS[@]:0:$1}"; do
    for i in $(seq 30); do timeout 1 bash -c "</dev/tcp/$h/$PORT" 2>/dev/null && break; sleep 1; done
    timeout 1 bash -c "</dev/tcp/$h/$PORT" 2>/dev/null \
      || { echo "Worker $h (${WMODE[$h]}) not listening on $PORT. Log:" >&2; ssh_q "$h" "tail -20 /tmp/rpc-server.log" >&2; exit 1; }
    ssh_q "$h" "head -20 /tmp/rpc-server.log" > "$OUT/rpc_${h}.log" 2>/dev/null   # shows which device it picked
  done
}
rpc_list() { local s=""; for h in "${WORKERS[@]:0:$1}"; do s+="$h:$PORT,"; done; echo "${s%,}"; }

dev_args() {                       # $1 = workers -> sets DEV (shared by bench and server)
  DEV=()
  if [ "$1" -eq 0 ]; then [ "$HEAD_MODE" = gpu ] && DEV=(-ngl 99)
  else DEV=(-ngl $NGL_RPC --rpc "$(rpc_list "$1")"); fi
}

# ---------- server + client (prompts suite) ----------
start_server() {                   # $1 = workers; returns 0 when healthy
  dev_args "$1"
  setsid "${SERVER[@]}" -m "$MODEL" -c $CTX -np 1 -t $HEAD_THREADS \
    --host 127.0.0.1 --port $SERVER_PORT "${DEV[@]}" > "$OUT/server_w$1.log" 2>&1 < /dev/null &
  SERVER_PID=$!
  for i in $(seq 900); do          # up to 15 min: weights are sent to workers at load
    kill -0 "$SERVER_PID" 2>/dev/null || { echo "Server exited early:" >&2; tail -20 "$OUT/server_w$1.log" >&2; SERVER_PID=""; return 1; }
    curl -sf "http://127.0.0.1:$SERVER_PORT/health" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "Server not healthy after 15 min." >&2; return 1
}

if [ $RUN_PROMPTS -eq 1 ]; then
cat > "$OUT/client.py" <<'EOF'
import json, sys, time, statistics, urllib.request
host, pfile, repeats, n_predict, out_jsonl, out_summary = sys.argv[1:7]
prompts = [l.strip() for l in open(pfile) if l.strip()]

def post(p):
    body = json.dumps({"prompt": p, "n_predict": int(n_predict), "temperature": 0.7,
                       "top_p": 0.8, "top_k": 20, "repeat_penalty": 1.05,
                       "cache_prompt": False}).encode()
    req = urllib.request.Request(f"http://{host}/completion", body, {"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=600) as r:
        d = json.load(r)
    return time.time() - t0, d

try:
    post(prompts[0])                            # warm-up, not recorded
except Exception as e:
    print(f"warm-up request failed: {e}"); sys.exit(1)

rows, errors = [], 0
with open(out_jsonl, "w") as f:
    for rep in range(int(repeats)):
        for i, p in enumerate(prompts):
            try:
                wall, d = post(p)
            except Exception as e:
                errors += 1; print(f"  request failed: {e}"); continue
            t = d.get("timings", {})
            row = {"prompt_idx": i, "rep": rep, "wall_s": round(wall, 3),
                   "prompt_n": t.get("prompt_n"), "predicted_n": t.get("predicted_n"),
                   "pp_tps": t.get("prompt_per_second"), "tg_tps": t.get("predicted_per_second")}
            f.write(json.dumps(row) + "\n"); rows.append(row)

def mean(k):
    v = [r[k] for r in rows if r.get(k) is not None]
    return statistics.mean(v) if v else float("nan")

s = {"requests": len(rows), "errors": errors, "pp_tps": mean("pp_tps"),
     "tg_tps": mean("tg_tps"), "latency_s": mean("wall_s")}
json.dump(s, open(out_summary, "w"))
print(f"  {s['requests']} ok, {errors} failed | pp {s['pp_tps']:.2f} t/s | tg {s['tg_tps']:.2f} t/s | latency {s['latency_s']:.1f}s")
EOF
fi

# ---------- smoke test (bench suite): head + 1 worker, tiny run ----------
if [ $RUN_BENCH -eq 1 ]; then
  echo "== smoke test (1 worker: ${WORKERS[0]}, ${WMODE[${WORKERS[0]}]}) =="
  start_workers 1
  timeout 300 "${BENCH[@]}" -m "$MODEL" -ngl $NGL_RPC -t $HEAD_THREADS --rpc "$(rpc_list 1)" \
    -p 32 -n 16 -r 1 -o md < /dev/null | tee "$OUT/smoke.md"
  [ "${PIPESTATUS[0]}" -ne 0 ] && die "Smoke test failed or timed out."
fi

# ---------- scaling runs ----------
for W in $(seq 0 ${#WORKERS[@]}); do
  echo "== head ($HEAD_MODE) + $W worker(s) =="
  if [ "$W" -eq 0 ]; then stop_workers; else start_workers "$W"; fi

  if [ $RUN_BENCH -eq 1 ]; then
    echo "-- llama-bench"
    dev_args "$W"
    timeout 1800 "${BENCH[@]}" -m "$MODEL" "${DEV[@]}" -t $HEAD_THREADS \
      -p 128,512 -n 64,128 -r 3 -o csv < /dev/null > "$OUT/bench_w$W.csv" 2> "$OUT/bench_w$W.err"
    echo "   exit code: $?" | tee "$OUT/bench_w$W.status"
  fi

  if [ $RUN_PROMPTS -eq 1 ]; then
    echo "-- prompts"
    if start_server "$W"; then
      python3 "$OUT/client.py" "127.0.0.1:$SERVER_PORT" "$PROMPTS" "$REPEATS" "$N_PREDICT" \
        "$OUT/prompts_w$W.jsonl" "$OUT/prompts_summary_w$W.json" || echo "   client failed for $W worker(s)"
    else
      echo "   server failed for $W worker(s), see $OUT/server_w$W.log"
    fi
    stop_server
  fi
done

# ---------- summary tables ----------
python3 - "$OUT" <<'EOF'
import csv, glob, json, os, sys
out = sys.argv[1]

rows = {}
for f in sorted(glob.glob(os.path.join(out, "bench_w*.csv"))):
    w = int(os.path.basename(f)[7:-4])
    try:
        for r in csv.DictReader(open(f)):
            kind = "pp" if int(r["n_gen"]) == 0 else "tg"
            size = r["n_prompt"] if kind == "pp" else r["n_gen"]
            rows.setdefault(f"{kind}{size}", {})[w] = float(r["avg_ts"])
    except Exception as e:
        print(f"bench w{w}: could not parse ({e})")
if rows:
    ws = sorted({w for d in rows.values() for w in d})
    print("\nllama-bench (tokens/sec)")
    print(f"{'test':>8} " + " ".join(f"{'w'+str(w):>9}" for w in ws))
    for t, d in rows.items():
        print(f"{t:>8} " + " ".join(f"{d.get(w, float('nan')):9.2f}" for w in ws))

ps = []
for f in sorted(glob.glob(os.path.join(out, "prompts_summary_w*.json"))):
    w = int(os.path.basename(f)[len("prompts_summary_w"):-5]); ps.append((w, json.load(open(f))))
if ps:
    print("\nreal prompts (llama-server)")
    print(f"{'workers':>8} {'pp t/s':>9} {'tg t/s':>9} {'latency s':>10} {'ok':>4} {'fail':>5}")
    for w, s in sorted(ps):
        print(f"{w:>8} {s['pp_tps']:9.2f} {s['tg_tps']:9.2f} {s['latency_s']:10.1f} {s['requests']:>4} {s['errors']:>5}")
EOF