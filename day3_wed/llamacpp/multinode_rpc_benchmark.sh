#!/bin/bash
# multinode_rpc_bench.sh -- run on the head node
# One model split across the head + N workers via llama.cpp RPC.
# Each node uses the build matching its mode (build-gpu / build-cpu).
#
# Usage: bash multinode_rpc_bench.sh [--allow-cpu | --gpu-only] [--head-mode gpu|cpu]
#   --allow-cpu    in a mixed GPU/CPU cluster, continue without asking
#   --gpu-only     stop if any node would run in cpu mode
#   --head-mode    override the head node's mode (default: mode file, else auto-detect)
#   (an all-CPU cluster is treated as deliberate and runs without asking)

WORKERS=(computenode01 computenode02)                 # EDIT: worker hostnames (head = this machine)
PORT=50052
LLAMA_DIR=/shared/llama-cpp/llama.cpp       # EDIT if different
MODEDIR=/shared/llama-cpp/node-modes        # written by computenode_install.sh
MODEL_DIR=/shared/llama-cpp/models

POLICY=ask; HEAD_MODE=""
die() { echo "ERROR: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --allow-cpu)  POLICY=allow ;;
    --gpu-only)   POLICY=gpu-only ;;
    --head-mode)  HEAD_MODE="$2"; shift ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

MODEL=$(find -L "$MODEL_DIR" -name "*.gguf" -size +100M 2>/dev/null | grep -v mmproj | head -1)
[ -z "$MODEL" ] && die "No model found in $MODEL_DIR."
echo "Using model: $MODEL"

# ---------- resolve each node's mode ----------
ssh_q() { ssh -o BatchMode=yes "$@" < /dev/null; }     # quiet, never waits for input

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
  if [ -r "$f" ]; then
    WMODE[$h]=$(tr -d '[:space:]' < "$f")
  else
    if ssh_q "$h" "nvidia-smi -L" >/dev/null 2>&1; then WMODE[$h]=gpu; else WMODE[$h]=cpu; fi
    echo "WARNING: no mode file for $h; detected '${WMODE[$h]}' over ssh (run computenode_install.sh to record it)." >&2
  fi
  case "${WMODE[$h]}" in gpu|cpu) ;; *) die "bad mode for $h: ${WMODE[$h]}" ;; esac
  [ -x "$LLAMA_DIR/build-${WMODE[$h]}/bin/rpc-server" ] \
    || die "$LLAMA_DIR/build-${WMODE[$h]}/bin/rpc-server missing (build it: headnode_install.sh --mode ${WMODE[$h]})"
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
[ "$POLICY" = gpu-only ] && [ $NCPU -gt 0 ] && die "$NCPU node(s) are in cpu mode and --gpu-only was set."
if [ "$TAG" = mixed ] && [ "$POLICY" = ask ]; then
  if [ -t 0 ]; then
    read -rp "Mixed GPU/CPU cluster: results will be hard to compare. Continue? [y/N] " a
    [[ $a =~ ^[Yy] ]] || exit 1
  else
    die "mixed GPU/CPU cluster; rerun with --allow-cpu to continue non-interactively."
  fi
fi

# ---------- head node binaries ----------
HEAD_BIN="$LLAMA_DIR/build-$HEAD_MODE/bin"
export PATH="$HEAD_BIN:/usr/local/cuda/bin:$PATH"
export LD_LIBRARY_PATH="/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}"
if   [ -x "$HEAD_BIN/llama" ];       then BENCH=("$HEAD_BIN/llama" bench)
elif [ -x "$HEAD_BIN/llama-bench" ]; then BENCH=("$HEAD_BIN/llama-bench")
elif command -v llama >/dev/null;    then BENCH=(llama bench); echo "WARNING: using 'llama' from PATH, not build-$HEAD_MODE." >&2
else die "no llama / llama-bench in $HEAD_BIN"; fi
echo "Head bench command: ${BENCH[*]}"

HEAD_THREADS=$(lscpu -p=Core,Socket | grep -v '^#' | sort -u | wc -l)
NGL_RPC=99                         # layers must be offloaded for remote RPC devices to be used
HEAD_NGL=""; [ "$HEAD_MODE" = gpu ] && HEAD_NGL="-ngl 99"    # head-only baseline

OUT=results/rpc_${TAG}_$(date +%Y%m%d_%H%M%S)
mkdir -p "$OUT"
{ echo "tag: $TAG"; echo "head: $HEAD_MODE"; for h in "${WORKERS[@]}"; do echo "$h: ${WMODE[$h]}"; done; } > "$OUT/modes.txt"
echo "Output: $OUT"

# ---------- workers ----------
stop_workers() {
  for h in "${WORKERS[@]}"; do ssh_q "$h" "pkill -f rpc-server" 2>/dev/null; done
  sleep 2
}
trap stop_workers EXIT

start_workers() {                  # $1 = how many workers to start
  stop_workers
  for h in "${WORKERS[@]:0:$1}"; do
    m=${WMODE[$h]}
    bin="$LLAMA_DIR/build-$m/bin/rpc-server"
    tflag=""; [ "$m" = cpu ] && tflag="-t ${WTHREADS[$h]}"
    ssh_q "$h" "export LD_LIBRARY_PATH=/usr/local/cuda/lib64:\${LD_LIBRARY_PATH:-}; nohup $bin -H 0.0.0.0 -p $PORT $tflag > /tmp/rpc-server.log 2>&1 &"
  done
  for h in "${WORKERS[@]:0:$1}"; do
    for i in $(seq 30); do
      timeout 1 bash -c "</dev/tcp/$h/$PORT" 2>/dev/null && break
      sleep 1
    done
    timeout 1 bash -c "</dev/tcp/$h/$PORT" 2>/dev/null \
      || { echo "Worker $h (${WMODE[$h]}) not listening on $PORT. Log:" >&2; ssh_q "$h" "tail -20 /tmp/rpc-server.log" >&2; exit 1; }
    ssh_q "$h" "head -20 /tmp/rpc-server.log" > "$OUT/rpc_${h}.log" 2>/dev/null   # shows which device it picked
  done
}

rpc_list() {                       # $1 = number of workers
  local s=""
  for h in "${WORKERS[@]:0:$1}"; do s+="$h:$PORT,"; done
  echo "${s%,}"
}

# ---------- 1) smoke test ----------
echo "== smoke test (1 worker: ${WORKERS[0]}, ${WMODE[${WORKERS[0]}]}) =="
start_workers 1
timeout 300 "${BENCH[@]}" -m "$MODEL" -ngl $NGL_RPC -t $HEAD_THREADS --rpc "$(rpc_list 1)" \
  -p 32 -n 16 -r 1 -o md < /dev/null | tee "$OUT/smoke.md"
[ "${PIPESTATUS[0]}" -ne 0 ] && { echo "Smoke test failed or timed out." >&2; exit 1; }

# ---------- 2) scaling runs ----------
for W in $(seq 0 ${#WORKERS[@]}); do
  echo "== head ($HEAD_MODE) + $W worker(s) =="
  if [ "$W" -eq 0 ]; then
    stop_workers
    timeout 1800 "${BENCH[@]}" -m "$MODEL" $HEAD_NGL -t $HEAD_THREADS \
      -p 128,512 -n 64,128 -r 3 -o csv < /dev/null > "$OUT/w$W.csv" 2> "$OUT/w$W.err"
  else
    start_workers $W
    timeout 1800 "${BENCH[@]}" -m "$MODEL" -ngl $NGL_RPC -t $HEAD_THREADS --rpc "$(rpc_list $W)" \
      -p 128,512 -n 64,128 -r 3 -o csv < /dev/null > "$OUT/w$W.csv" 2> "$OUT/w$W.err"
  fi
  echo "exit code: $?" | tee "$OUT/w$W.status"
done

# ---------- 3) summary ----------
python3 - "$OUT" <<'EOF'
import csv, glob, sys, os
rows = {}
for f in sorted(glob.glob(os.path.join(sys.argv[1], "w*.csv"))):
    w = int(os.path.basename(f)[1:-4])
    try:
        for r in csv.DictReader(open(f)):
            kind = "pp" if int(r["n_gen"]) == 0 else "tg"
            size = r["n_prompt"] if kind == "pp" else r["n_gen"]
            rows.setdefault(f"{kind}{size}", {})[w] = float(r["avg_ts"])
    except Exception as e:
        print(f"w{w}: could not parse ({e})")
ws = sorted({w for d in rows.values() for w in d})
print(f"{'test':>8} " + " ".join(f"{'w'+str(w):>9}" for w in ws) + "   (tokens/sec)")
for t, d in rows.items():
    print(f"{t:>8} " + " ".join(f"{d.get(w, float('nan')):9.2f}" for w in ws))
EOF