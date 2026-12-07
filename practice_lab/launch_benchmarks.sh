#!/usr/bin/env bash
# ==============================================================================
# CHPC Nationals 2026 - Cluster Launch & Benchmark Readiness Script
# Designed to be committed to GitHub and launched on headnode
# Usage:
#   chmod +x launch_benchmarks.sh
#   ./launch_benchmarks.sh --check       # Verify environment, nodes & paths
#   ./launch_benchmarks.sh --practice    # Practice run (192.168.10.x LAN)
#   ./launch_benchmarks.sh --cluster     # Cluster run (10.10.10.x LAN)
# ==============================================================================
set -uo pipefail

MODE="${1:---check}"
REPO_DIR="${REPO_DIR:-/shared/vut-scc-nationals26}"
WORK_BASE="/shared/chpc_runs"
BUILD_DIR="${WORK_BASE}/build"
LOG_DIR="${WORK_BASE}/logs"
RUN_DIR="${WORK_BASE}/runs"
VENV_DIR="${WORK_BASE}/opem_venv"

mkdir -p "$BUILD_DIR" "$LOG_DIR" "$RUN_DIR"
STAMP="$(date +%Y%m%d_%H%M%S)"
MASTER_LOG="${LOG_DIR}/launch_${MODE#--}_${STAMP}.log"
HOSTFILE="${WORK_BASE}/hostfile_${MODE#--}.txt"

log() {
    local line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$line" | tee -a "$MASTER_LOG"
}

run_step() {
    local name="$1"
    shift
    log ">>> [$name] $*"
    if "$@" >> "$MASTER_LOG" 2>&1; then
        log "<<< [$name] OK"
        return 0
    else
        local rc=$?
        log "<<< [$name] FAILED (rc=$rc)"
        return $rc
    fi
}

# Select static node IPs by mode:
#   --practice / --check -> 192.168.10.x practice LAN
#   --cluster            -> 10.10.10.x cluster LAN
declare -A NODE_IPS=()
if [[ "$MODE" == "--cluster" ]]; then
    NODE_IPS=(
        [headnode]="10.10.10.100"
        [compute01]="10.10.10.101"
        [compute02]="10.10.10.102"
    )
    NODES_ORDER=(headnode compute01 compute02)
else
    NODE_IPS=(
        [headnode]="192.168.10.1"
        [compute1]="192.168.10.101"
        [compute-node2]="192.168.10.102"
    )
    NODES_ORDER=(headnode compute1 compute-node2)
fi

log "========================================================================"
log " CHPC Nationals 2026 Launch Script | mode=$MODE | host=$(hostname)"
log "========================================================================"

# 1. Load OpenMPI & toolchain paths
if [[ -f /etc/profile.d/openmpi.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/openmpi.sh 2>/dev/null || true
fi
if command -v module >/dev/null 2>&1; then
    module load mpi/openmpi-x86_64 2>/dev/null || true
fi
export PATH="/usr/lib64/openmpi/bin:${PATH}"
export LD_LIBRARY_PATH="/usr/lib64/openmpi/lib:${LD_LIBRARY_PATH:-}"
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-4}"

run_step "toolchain" bash -c '
    which mpicc mpif90 mpirun gcc gfortran cmake make python3 2>&1 || true
    mpirun --version 2>&1 | head -n 2 || true
'

# 2. Check node reachability & build hostfile
: > "$HOSTFILE"
TOTAL_CORES=0

for n in "${NODES_ORDER[@]}"; do
    ip="${NODE_IPS[$n]}"
    if [[ "$n" == "headnode" ]]; then
        c=$(nproc 2>/dev/null || echo 4)
        echo "$ip slots=$c" >> "$HOSTFILE"
        TOTAL_CORES=$((TOTAL_CORES + c))
        log "$n ($ip): local cores=$c"
    else
        if ping -c 1 -W 2 "$ip" >/dev/null 2>&1 && ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new "$ip" "true" >/dev/null 2>&1; then
            c=$(ssh -o BatchMode=yes -o ConnectTimeout=4 "$ip" "nproc" 2>/dev/null || echo 4)
            echo "$ip slots=$c" >> "$HOSTFILE"
            TOTAL_CORES=$((TOTAL_CORES + c))
            log "$n ($ip): ssh ok cores=$c"
        else
            log "$n ($ip): unreachable (skipped)"
        fi
    fi
done
log "Hostfile written to $HOSTFILE (total_cores=$TOTAL_CORES)"

# 3. MPI smoke test across active hostfile
HELLO_C="${BUILD_DIR}/mpi_smoke.c"
HELLO_BIN="${BUILD_DIR}/mpi_smoke"
cat << 'CEOF' > "$HELLO_C"
#include <mpi.h>
#include <stdio.h>
#include <unistd.h>
int main(int argc, char** argv) {
    int rank = 0, size = 1;
    char host[256] = {0};
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    gethostname(host, sizeof(host));
    printf("[mpi_smoke] rank %d/%d on %s\n", rank, size, host);
    fflush(stdout);
    MPI_Finalize();
    return 0;
}
CEOF

if run_step "mpi-build" mpicc -O3 "$HELLO_C" -o "$HELLO_BIN"; then
    np=$(( TOTAL_CORES < 8 ? TOTAL_CORES : 8 ))
    [[ "$np" -lt 1 ]] && np=1
    run_step "mpi-run" mpirun --hostfile "$HOSTFILE" -np "$np" "$HELLO_BIN" || true
fi

# 4. Locate SPECFEM3D & OPEM (ECSim) directories and prepare OPEM venv
SPECFEM_FOUND=$(find /shared /opt /home -maxdepth 4 -iname "*specfem*" -type d 2>/dev/null | head -n 1 || true)
OPEM_FOUND=$(find /shared /opt /home -maxdepth 4 \( -iname "*opem*" -o -iname "*ecsim*" \) -type d 2>/dev/null | head -n 1 || true)
log "SPECFEM3D path : ${SPECFEM_FOUND:-<not found>}"
log "OPEM/ECSim path: ${OPEM_FOUND:-<not found>}"

if [[ "$MODE" != "--check" ]] && command -v python3 >/dev/null 2>&1; then
    if [[ ! -d "$VENV_DIR" ]]; then
        run_step "opem-venv" python3 -m venv "$VENV_DIR" || true
    fi
    if [[ -x "${VENV_DIR}/bin/pip" ]]; then
        run_step "opem-install" "${VENV_DIR}/bin/pip" install --upgrade pip opem || true
        run_step "opem-check" "${VENV_DIR}/bin/python" -c "import opem; print('opem ok:', getattr(opem, '__version__', 'installed'))" || true
    fi
fi

# 5. Run benchmark scripts found in REPO_DIR when in --practice or --cluster mode
if [[ "$MODE" != "--check" && -d "$REPO_DIR" ]]; then
    while IFS= read -r -d '' d; do
        bname=$(basename "$d")
        [[ "$bname" == "00_cluster_setup" || "$bname" == ".git" ]] && continue
        out_dir="${RUN_DIR}/${bname}_${STAMP}"
        mkdir -p "$out_dir"
        shopt -s nullglob
        scripts=("$d"/*.sh)
        shopt -u nullglob
        for sc in "${scripts[@]}"; do
            sbase=$(basename "$sc")
            case "$sbase" in
                *clean*|*uninstall*|*reset*|launch_benchmarks.sh) continue ;;
            esac
            chmod +x "$sc" 2>/dev/null || true
            run_step "$bname/$sbase" env                 BENCH_MODE="${MODE#--}"                 CLUSTER_HOSTFILE="$HOSTFILE"                 CLUSTER_CORES="$TOTAL_CORES"                 OMP_NUM_THREADS="$OMP_NUM_THREADS"                 OUT_DIR="$out_dir"                 bash -c "cd '$d' && '$sc'" || true
        done
    done < <(find "$REPO_DIR" -mindepth 1 -maxdepth 2 -type d -print0 | sort -z)
fi

log "========================================================================"
log " Completed ($MODE). Log: $MASTER_LOG"
log "========================================================================"
