#!/bin/bash
# multinode_bench.sh -- run on the head node
# Same layout as single_node_bench.sh, but the model is split across the head + N workers (RPC).

WORKERS=(computenode01 computenode02)                 # EDIT: worker hostnames (head = this machine)
PORT=50052
BIN=/shared/llama-cpp/llama.cpp/build/bin
MODEL=$(find -L /shared/llama-cpp/models -name "*.gguf" -size +100M 2>/dev/null \
        | grep -v mmproj | head -1)
[ -z "$MODEL" ] && { echo "No model found." >&2; exit 1; }
echo "Using model: $MODEL"

THREADS=$(lscpu -p=Core,Socket | grep -v '^#' | sort -u | wc -l)   # head physical cores
GPU_FLAGS=""        # head-only baseline: set to "-ngl 99" only if the head has a GPU build
OUT=results/multi-$(date +%Y%m%d_%H%M%S)
mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1                   # everything printed also goes to run.log
echo "Threads: $THREADS | workers: ${WORKERS[*]} | output: $OUT"

# ---------- workers ----------
stop_workers() {
  for h in "${WORKERS[@]}"; do ssh "$h" "pkill -f rpc-server" < /dev/null 2>/dev/null; done
  sleep 2
}
trap stop_workers EXIT                                 # workers are stopped even on Ctrl-C

start_workers() {                                      # $1 = how many workers to start
  stop_workers
  for h in "${WORKERS[@]:0:$1}"; do
    wt=$(ssh "$h" "lscpu -p=Core,Socket | grep -v '^#' | sort -u | wc -l" < /dev/null)
    ssh "$h" "export LD_LIBRARY_PATH=/usr/local/cuda/lib64:\${LD_LIBRARY_PATH:-}; \
              nohup $BIN/rpc-server -H 0.0.0.0 -p $PORT -t $wt > /tmp/rpc-server.log 2>&1 &" < /dev/null
  done
  for h in "${WORKERS[@]:0:$1}"; do
    for i in $(seq 30); do timeout 1 bash -c "</dev/tcp/$h/$PORT" 2>/dev/null && break; sleep 1; done
    timeout 1 bash -c "</dev/tcp/$h/$PORT" 2>/dev/null || {
      echo "Worker $h not listening on $PORT. Its log:" >&2
      ssh "$h" "tail -20 /tmp/rpc-server.log" < /dev/null >&2; exit 1; }
  done
}

rpc_list() {                                           # $1 = number of workers -> "node1:50052,node2:50052"
  local s=""; for h in "${WORKERS[@]:0:$1}"; do s+="$h:$PORT,"; done; echo "${s%,}"
}

# 1) Smoke test: head + 1 worker, tiny run, 300s limit (weights are sent over the network)
echo "== smoke test =="
start_workers 1
timeout 300 $BIN/llama-bench -m "$MODEL" -ngl 99 -t $THREADS --rpc "$(rpc_list 1)" \
  -p 32 -n 16 -r 1 -o md < /dev/null | tee "$OUT/smoke.md"
[ "${PIPESTATUS[0]}" -ne 0 ] && { echo "Smoke test failed or timed out." >&2; exit 1; }

# 2) Full benchmark: head alone (baseline), then head + 1, head + 2, ... workers
echo "== full benchmark =="
for W in $(seq 0 ${#WORKERS[@]}); do
  echo "-- head + $W worker(s)"
  if [ "$W" -eq 0 ]; then
    stop_workers
    timeout 1800 $BIN/llama-bench -m "$MODEL" $GPU_FLAGS -t $THREADS \
      -p 128,512 -n 64,128 -r 3 -o csv < /dev/null > "$OUT/bench_w0.csv" 2> "$OUT/bench_w0.err"
  else
    start_workers $W
    timeout 1800 $BIN/llama-bench -m "$MODEL" -ngl 99 -t $THREADS --rpc "$(rpc_list $W)" \
      -p 128,512 -n 64,128 -r 3 -o csv < /dev/null > "$OUT/bench_w$W.csv" 2> "$OUT/bench_w$W.err"
  fi
  echo "exit code: $?" | tee "$OUT/status_w$W.txt"
done

# 3) Readable summary (printed and saved)
python3 - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import csv, glob, os, sys
out = sys.argv[1]
data = {}
for f in sorted(glob.glob(os.path.join(out, "bench_w*.csv"))):
    w = int(os.path.basename(f)[7:-4])
    try:
        for r in csv.DictReader(open(f)):
            kind = "prompt" if int(r["n_gen"]) == 0 else "generate"
            size = r["n_prompt"] if kind == "prompt" else r["n_gen"]
            data.setdefault(w, []).append((kind, size, float(r["avg_ts"]), float(r["stddev_ts"])))
    except Exception as e:
        print(f"w{w}: could not parse ({e})")

for w in sorted(data):                                  # same line format as the single-node script
    print(f"\nhead + {w} worker(s)")
    for kind, size, avg, sd in data[w]:
        print(f"{kind:>8} {size:>5} tokens: {avg:8.2f} t/s  (±{sd:.2f})")

ws = sorted(data)                                       # side-by-side comparison
keys = []
for w in ws:
    for k, s, _, _ in data[w]:
        if (k, s) not in keys: keys.append((k, s))
print("\n" + f"{'test (t/s)':>14} " + " ".join(f"{'w'+str(w):>9}" for w in ws))
for k, s in keys:
    cells = [next((a for kk, ss, a, _ in data[w] if (kk, ss) == (k, s)), float("nan")) for w in ws]
    print(f"{k + ' ' + s:>14} " + " ".join(f"{c:9.2f}" for c in cells))
EOF

sleep 1    # let the log writer flush before the shell exits