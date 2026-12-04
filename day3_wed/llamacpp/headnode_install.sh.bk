#!/bin/bash
# headnode_install.sh -- run on the head node
# Usage: bash headnode_install.sh --mode gpu|cpu [options]
#   --nodes "computenode01 computenode02"        also run computenode_install.sh on these nodes over ssh
#   --skip-build                                 don't (re)build llama.cpp
#   --portable                                   CPU build without head-specific CPU instructions
#                                                (assumes every node has AVX2; slower than a native build)
#   --toolset N                                  use gcc-toolset-N (default: newest available)
#   --no-toolset                                 don't use gcc-toolset, use the system compiler
#   --cuda-host-compiler P                       host compiler for nvcc (default: /usr/bin/gcc)
#   --cuda-arch N                                CUDA compute capability, e.g. 86 (useful if the head has no GPU)
#   --proprietary                                proprietary NVIDIA driver instead of the open kernel modules
#   --allow-cpu-fallback                         passed to compute nodes: nodes without a GPU switch to cpu mode
#   --reboot                                     reboot nodes after a driver install
#   --llama-dir PATH                             llama.cpp source tree
set -u

LLAMA_DIR=/shared/llama-cpp/llama.cpp     # EDIT if your source tree is elsewhere
MODE=""; NODES=""; SKIP_BUILD=0; PORTABLE=0; CUDA_ARCH=""
PROPRIETARY=0; FALLBACK=0; REBOOT=0
TOOLSET=""; USE_TOOLSET=1; CUDA_HOST_CC=/usr/bin/gcc
C_COMPILER=""; CXX_COMPILER=""

die() { echo "ERROR: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)               MODE="$2"; shift ;;
    --nodes)              NODES="$2"; shift ;;
    --skip-build)         SKIP_BUILD=1 ;;
    --portable)           PORTABLE=1 ;;
    --toolset)            TOOLSET="$2"; shift ;;
    --no-toolset)         USE_TOOLSET=0 ;;
    --cuda-host-compiler) CUDA_HOST_CC="$2"; shift ;;
    --cuda-arch)          CUDA_ARCH="$2"; shift ;;
    --proprietary)        PROPRIETARY=1 ;;
    --allow-cpu-fallback) FALLBACK=1 ;;
    --reboot)             REBOOT=1 ;;
    --llama-dir)          LLAMA_DIR="$2"; shift ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done
case "$MODE" in gpu|cpu) ;; *) die "pass --mode gpu or --mode cpu" ;; esac

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
NEED_REBOOT=0

# ---------- OS ----------
. /etc/os-release
MAJOR=${VERSION_ID%%.*}
case "$ID" in rocky|rhel|almalinux) ;; *) die "unsupported OS: $ID" ;; esac
case "$MAJOR" in 8|9|10) ;; *) die "unsupported version: $VERSION_ID" ;; esac
[ "$(uname -m)" = x86_64 ] || die "x86_64 only"
REPO=rhel$MAJOR
echo "Head node: $PRETTY_NAME | mode: $MODE | llama.cpp: $LLAMA_DIR"

# ---------- common build prerequisites ----------
install_build_tools() {
  $SUDO dnf install -y dnf-plugins-core pciutils gcc gcc-c++ make cmake git \
    || die "build tools install failed"
}

# Newer compiler + assembler. The system 'as' on Rocky can be too old for instructions
# like AVX-VNNI (vpdpbusd), which a -march=native build on a modern CPU will emit.
setup_toolset() {
  [ "$USE_TOOLSET" -eq 1 ] || { echo "gcc-toolset disabled: using the system compiler."; return 0; }
  if [ -z "$TOOLSET" ]; then
    TOOLSET=$(dnf -q list 'gcc-toolset-[0-9]*' 2>/dev/null \
              | grep -oE '^gcc-toolset-[0-9]+\.' | grep -oE '[0-9]+' | sort -n | tail -1)
  fi
  if [ -z "$TOOLSET" ]; then
    echo "No gcc-toolset package found: using the system compiler."; return 0
  fi
  $SUDO dnf install -y "gcc-toolset-$TOOLSET-gcc" "gcc-toolset-$TOOLSET-gcc-c++" \
                       "gcc-toolset-$TOOLSET-binutils" \
    || { echo "WARNING: could not install gcc-toolset-$TOOLSET: using the system compiler."; return 0; }
  [ -f "/opt/rh/gcc-toolset-$TOOLSET/enable" ] \
    || { echo "WARNING: /opt/rh/gcc-toolset-$TOOLSET/enable missing: using the system compiler."; return 0; }
  set +u; source "/opt/rh/gcc-toolset-$TOOLSET/enable"; set -u   # its enable script isn't set -u safe
  C_COMPILER=$(command -v gcc); CXX_COMPILER=$(command -v g++)
  echo "Toolchain: $(gcc --version | head -1) | $(as --version | head -1)"
}

# ---------- GPU-only pieces ----------
nvidia_repo() {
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
}

head_driver() {   # only if the head actually has an NVIDIA GPU
  if ! lspci | grep -qi nvidia; then echo "Head has no NVIDIA GPU: skipping driver (toolkit is enough to build)."; return; fi
  if nvidia-smi -L >/dev/null 2>&1; then echo "Head driver already working."; return; fi
  if [ "$PROPRIETARY" -eq 1 ]; then STREAM=latest-dkms; KMOD=kmod-nvidia-latest-dkms
  else STREAM=open-dkms; KMOD=kmod-nvidia-open-dkms; fi
  [ "$MAJOR" != 10 ] && $SUDO dnf module enable -y "nvidia-driver:$STREAM"
  $SUDO dnf install -y nvidia-driver-cuda "$KMOD" || die "driver install failed"
  NEED_REBOOT=1
}

install_toolkit() {
  $SUDO dnf install -y cuda-toolkit || die "cuda-toolkit install failed"
  $SUDO tee /etc/profile.d/cuda.sh >/dev/null <<'EOF'
export PATH=/usr/local/cuda/bin:$PATH
export LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}
EOF
}

# ---------- build ----------
build_llama() {
  cd "$LLAMA_DIR" || die "llama.cpp source not found at $LLAMA_DIR"
  BUILD=build-$MODE
  FLAGS="-DGGML_RPC=ON"
  [ -n "$C_COMPILER" ] && FLAGS+=" -DCMAKE_C_COMPILER=$C_COMPILER -DCMAKE_CXX_COMPILER=$CXX_COMPILER"

  if [ "$MODE" = gpu ]; then
    export PATH=/usr/local/cuda/bin:$PATH
    command -v nvcc >/dev/null || die "nvcc not found (toolkit install failed?)"
    FLAGS+=" -DGGML_CUDA=ON"
    # nvcc only accepts host compilers up to a certain version, so keep it on the system gcc
    # even when the CPU code is compiled with the newer toolset
    [ -x "$CUDA_HOST_CC" ] && FLAGS+=" -DCMAKE_CUDA_HOST_COMPILER=$CUDA_HOST_CC"
    if [ -z "$CUDA_ARCH" ]; then
      CUDA_ARCH=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1 | tr -d '. ')
    fi
    [ -n "$CUDA_ARCH" ] && FLAGS+=" -DCMAKE_CUDA_ARCHITECTURES=$CUDA_ARCH"
  else
    FLAGS+=" -DGGML_CUDA=OFF"
    [ "$PORTABLE" -eq 1 ] && \
      FLAGS+=" -DGGML_NATIVE=OFF -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON -DGGML_AVX_VNNI=OFF"
  fi

  echo "cmake flags: $FLAGS"
  rm -rf "$BUILD"
  cmake -B "$BUILD" $FLAGS || die "cmake configure failed"
  if ! cmake --build "$BUILD" --config Release -j"$(nproc)"; then
    if [ "$MODE" = cpu ] && [ "$PORTABLE" -eq 0 ]; then
      echo "Hint: if the errors mention 'unsupported instruction', retry with --portable" >&2
      echo "      (or install a newer gcc-toolset and drop --no-toolset)." >&2
    fi
    die "build failed"
  fi

  # 'build' becomes a symlink to the most recently built mode; the old dir is kept
  if [ -e build ] && [ ! -L build ]; then
    OLD=build-prev; [ -e "$OLD" ] && OLD=build-prev-$(date +%Y%m%d%H%M%S)
    mv build "$OLD" && echo "Old build kept as $OLD"
  fi
  ln -sfn "$BUILD" build
  echo "build -> $BUILD   (switch later with: ln -sfn build-cpu build  or  build-gpu)"

  echo "== devices seen by this build =="
  BIN=$(find "$BUILD/bin" -maxdepth 1 -type f \( -name llama -o -name llama-cli \) | head -1)
  [ -n "$BIN" ] && "$BIN" --list-devices < /dev/null
  echo "Your 'llama' command currently resolves to: $(command -v llama || echo 'not on PATH')"
  echo "It should live under $LLAMA_DIR/build/bin, otherwise benchmarks use a different build."
}

# ---------- compute nodes ----------
push_nodes() {
  CN="$(dirname "$(realpath "$0")")/computenode_install.sh"
  [ -f "$CN" ] || die "computenode_install.sh must sit next to this script (on shared storage)"
  ARGS="--mode $MODE --llama-dir $LLAMA_DIR"
  [ "$PROPRIETARY" -eq 1 ] && ARGS+=" --proprietary"
  [ "$FALLBACK" -eq 1 ]    && ARGS+=" --allow-cpu-fallback"
  [ "$REBOOT" -eq 1 ]      && ARGS+=" --reboot"
  OK=(); FAIL=()
  for h in $NODES; do
    echo; echo "=== $h ==="
    if ssh -t "$h" "bash $CN $ARGS"; then OK+=("$h"); else FAIL+=("$h"); fi
  done
  echo; echo "Compute nodes OK:     ${OK[*]:-none}"
  echo "Compute nodes FAILED: ${FAIL[*]:-none}"
}

# ---------- run ----------
install_build_tools
[ "$SKIP_BUILD" -eq 0 ] && setup_toolset
if [ "$MODE" = gpu ]; then nvidia_repo; head_driver; install_toolkit; fi
[ "$SKIP_BUILD" -eq 0 ] && build_llama
[ -n "$NODES" ] && push_nodes

if [ "$NEED_REBOOT" -eq 1 ]; then
  echo ">>> Head driver installed: reboot required before nvidia-smi works."
  [ "$REBOOT" -eq 1 ] && { echo "Rebooting in 5s..."; sleep 5; $SUDO reboot; }
fi