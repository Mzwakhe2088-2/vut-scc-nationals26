computenode_install.sh#!/bin/bash
# computenode_install.sh -- run ON a compute node (normally started by headnode_install.sh)
# Usage: bash computenode_install.sh [--mode auto|gpu|cpu] [options]
#   --mode auto            gpu if an NVIDIA GPU is present, otherwise cpu (default)
#   --allow-cpu-fallback   in gpu mode, switch to cpu on nodes without a GPU instead of failing
#   --proprietary          proprietary NVIDIA driver instead of open kernel modules
#   --reboot               reboot after a driver install
#   --llama-dir PATH       llama.cpp source tree (shared storage)
set -u

LLAMA_DIR=/shared/llama-cpp/llama.cpp
MODE=auto; PROPRIETARY=0; REBOOT=0; FALLBACK=0
die() { echo "ERROR ($(hostname -s)): $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)               MODE="$2"; shift ;;
    --llama-dir)          LLAMA_DIR="$2"; shift ;;
    --proprietary)        PROPRIETARY=1 ;;
    --allow-cpu-fallback) FALLBACK=1 ;;
    --reboot)             REBOOT=1 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
NEED_REBOOT=0

. /etc/os-release
MAJOR=${VERSION_ID%%.*}
case "$ID" in rocky|rhel|almalinux) ;; *) die "unsupported OS: $ID" ;; esac
case "$MAJOR" in 8|9|10) ;; *) die "unsupported version: $VERSION_ID" ;; esac
[ "$(uname -m)" = x86_64 ] || die "x86_64 only"
REPO=rhel$MAJOR

$SUDO dnf install -y dnf-plugins-core pciutils libgomp || die "base packages failed"
HAS_GPU=0; lspci | grep -qi nvidia && HAS_GPU=1

# ---------- resolve mode ----------
case "$MODE" in
  auto) if [ $HAS_GPU -eq 1 ]; then MODE=gpu; else MODE=cpu; fi ;;
  gpu)  if [ $HAS_GPU -eq 0 ]; then
          if [ $FALLBACK -eq 1 ]; then echo "No NVIDIA GPU here: falling back to cpu mode."; MODE=cpu
          else die "no NVIDIA GPU found (rerun with --allow-cpu-fallback to use the CPU)"; fi
        fi ;;
  cpu)  ;;
  *)    die "--mode must be auto, gpu or cpu" ;;
esac
echo "Node $(hostname -s) | $PRETTY_NAME | mode: $MODE"

# ---------- GPU setup ----------
setup_gpu() {
  if [ "$MAJOR" = 8 ]; then
    $SUDO dnf config-manager --set-enabled powertools
    $SUDO dnf install -y "kernel-devel-$(uname -r)" kernel-headers
  else
    $SUDO dnf config-manager --set-enabled crb
    $SUDO dnf install -y kernel-devel-matched kernel-headers
  fi
  $SUDO dnf install -y epel-release
  if [ ! -f "/etc/yum.repos.d/cuda-$REPO.repo" ]; then
    $SUDO dnf config-manager --add-repo \
      "https://developer.download.nvidia.com/compute/cuda/repos/$REPO/x86_64/cuda-$REPO.repo" \
      || die "could not add NVIDIA repo (internet access?)"
  fi
  $SUDO dnf clean expire-cache

  if nvidia-smi -L >/dev/null 2>&1; then
    echo "Driver already working:"; nvidia-smi -L
  else
    if [ "$PROPRIETARY" -eq 1 ]; then STREAM=latest-dkms; KMOD=kmod-nvidia-latest-dkms
    else STREAM=open-dkms; KMOD=kmod-nvidia-open-dkms; fi
    [ "$MAJOR" != 10 ] && $SUDO dnf module enable -y "nvidia-driver:$STREAM"
    $SUDO dnf install -y nvidia-driver-cuda "$KMOD" || die "driver install failed"
    NEED_REBOOT=1
  fi

  # the shared CUDA build loads libcudart/libcublas from /usr/local/cuda on this node
  $SUDO dnf install -y cuda-toolkit || die "cuda-toolkit install failed"
  $SUDO tee /etc/profile.d/cuda.sh >/dev/null <<'EOF'
export PATH=/usr/local/cuda/bin:$PATH
export LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}
EOF
}

# ---------- verify the shared build runs on this node ----------
verify() {
  RPC="$LLAMA_DIR/build-$MODE/bin/rpc-server"
  if [ ! -x "$RPC" ]; then
    echo "WARNING: $RPC missing. Run headnode_install.sh --mode $MODE --skip-nodes first."; return
  fi
  MISSING=$(LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-} ldd "$RPC" 2>&1 | grep "not found")
  if [ -n "$MISSING" ]; then echo "MISSING LIBRARIES:"; echo "$MISSING"
  else echo "rpc-server libraries OK"; fi
  LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-} "$RPC" --help >/dev/null 2>&1
  RC=$?
  [ $RC -eq 132 ] && echo "WARNING: illegal instruction: the build uses CPU features this node lacks. Rebuild the head with --portable."
  [ $RC -eq 127 ] && echo "WARNING: rpc-server could not start (missing libraries above)."
}

[ "$MODE" = gpu ] && setup_gpu
verify

# record which build this node should use (read by the benchmark script)
MODEDIR="$(dirname "$LLAMA_DIR")/node-modes"
mkdir -p "$MODEDIR" 2>/dev/null && echo "$MODE" > "$MODEDIR/$(hostname -s).mode" || true

if [ $NEED_REBOOT -eq 1 ]; then
  echo ">>> Driver installed on $(hostname -s): reboot required before nvidia-smi works."
  [ $REBOOT -eq 1 ] && { echo "Rebooting in 5s..."; sleep 5; $SUDO reboot; }
fi
echo "Node $(hostname -s) done (mode: $MODE)."