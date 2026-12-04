#!/bin/bash
# headnode_install.sh -- run on the head node
# Usage: bash headnode_install.sh --mode gpu|cpu [options]
#   --nodes "n1 n2"        also run computenode_install.sh on these nodes (first failure stops the rest)
#   --keep-going           continue with the remaining nodes after a failure
#   --dry-run              show everything that would happen; change nothing
#   --yes                  don't ask for confirmation
#   --rollback             undo this node's recorded changes (add --nodes to roll those back too)
#   --force                continue past "partial earlier install" checks
#   --ignore-secure-boot   continue even though Secure Boot is on
#   --skip-build           don't (re)build llama.cpp
#   --portable             CPU build without head-specific instructions (assumes AVX2 everywhere)
#   --toolset N | --no-toolset      gcc-toolset version (default: newest) / use the system compiler
#   --cuda-host-compiler P  host compiler for nvcc (default /usr/bin/gcc)
#   --cuda-arch N          CUDA compute capability, e.g. 86
#   --proprietary          proprietary NVIDIA driver instead of the open modules
#   --allow-cpu-fallback   compute nodes without a GPU switch to cpu mode
#   --reboot               reboot nodes after a driver install (only if the run was clean)
#   --llama-dir PATH       llama.cpp source tree

LLAMA_DIR=/shared/llama-cpp/llama.cpp
SELF_DIR=$(dirname "$(realpath "$0")")
source "$SELF_DIR/install_lib.sh" || { echo "install_lib.sh must sit next to this script" >&2; exit 1; }

MODE=""; NODES=""; SKIP_BUILD=0; PORTABLE=0; CUDA_ARCH=""; TOOLSET=""; USE_TOOLSET=1
CUDA_HOST_CC=/usr/bin/gcc; FALLBACK=0; KEEP_GOING=0; DO_ROLLBACK=0; C_COMPILER=""; CXX_COMPILER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift ;;            --nodes) NODES="$2"; shift ;;
    --keep-going) KEEP_GOING=1 ;;          --dry-run) DRY_RUN=1 ;;
    --yes) ASSUME_YES=1 ;;                 --rollback) DO_ROLLBACK=1 ;;
    --force) FORCE=1 ;;                    --ignore-secure-boot) IGNORE_SB=1 ;;
    --skip-build) SKIP_BUILD=1 ;;          --portable) PORTABLE=1 ;;
    --toolset) TOOLSET="$2"; shift ;;      --no-toolset) USE_TOOLSET=0 ;;
    --cuda-host-compiler) CUDA_HOST_CC="$2"; shift ;;
    --cuda-arch) CUDA_ARCH="$2"; shift ;;  --proprietary) PROPRIETARY=1 ;;
    --allow-cpu-fallback) FALLBACK=1 ;;    --reboot) DO_REBOOT=1 ;;
    --llama-dir) LLAMA_DIR="$2"; shift ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

setup_logging headnode
trap on_exit EXIT
acquire_lock
detect_os

node_args() {   # flags forwarded to computenode_install.sh
  local a="--llama-dir $LLAMA_DIR --yes"
  [ -n "$MODE" ] && a+=" --mode $MODE"
  [ "$PROPRIETARY" -eq 1 ] && a+=" --proprietary"; [ "$FALLBACK" -eq 1 ] && a+=" --allow-cpu-fallback"
  [ "$DO_REBOOT" -eq 1 ] && a+=" --reboot";        [ "$FORCE" -eq 1 ] && a+=" --force"
  [ "$IGNORE_SB" -eq 1 ] && a+=" --ignore-secure-boot"; [ "$DRY_RUN" -eq 1 ] && a+=" --dry-run"
  echo "$a"
}
CN="$SELF_DIR/computenode_install.sh"

# ---------- rollback mode ----------
if [ "$DO_ROLLBACK" -eq 1 ]; then
  rollback
  for h in $NODES; do step "Rollback on $h"; ssh -t "$h" "bash $CN --rollback $(node_args)" || err "rollback failed on $h"; done
  [ "$HAD_ERR" -eq 0 ] || exit 1; exit 0
fi
case "$MODE" in gpu|cpu) ;; *) die "pass --mode gpu or --mode cpu" ;; esac

# ---------- pre-flight: read-only, nothing changes if this fails ----------
step "Pre-flight checks"
check_sudo
[ "$MODE" = gpu ] && check_disk / "$MIN_FREE_ROOT_GB_GPU" "root filesystem" || check_disk / "$MIN_FREE_ROOT_GB_CPU" "root filesystem"
[ -d "$LLAMA_DIR" ] && [ -w "$LLAMA_DIR" ] || die "$LLAMA_DIR missing or not writable"
[ -f "$LLAMA_DIR/CMakeLists.txt" ] || die "$LLAMA_DIR does not look like a llama.cpp source tree"
check_disk "$LLAMA_DIR" "$MIN_FREE_SHARED_GB" "shared storage"
ok "source tree OK (commit $(git -C "$LLAMA_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown))"
if [ "$MODE" = gpu ] && [ ! -f "/etc/yum.repos.d/cuda-$REPO.repo" ]; then
  check_net "$NV_BASE/$REPO/x86_64/cuda-$REPO.repo" && ok "NVIDIA repo reachable" || die "NVIDIA repo unreachable (internet access?)"
fi
if [ -n "$NODES" ]; then
  [ -r "$CN" ] || die "computenode_install.sh must sit next to this script"
  for h in $NODES; do
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$h" "test -r '$CN' && test -r '$SELF_DIR/install_lib.sh'" < /dev/null \
      && ok "$h reachable and can read the scripts" \
      || die "cannot ssh to $h without a password, or $h cannot see $SELF_DIR (shared storage?)"
  done
fi

echo; info "PLAN: mode=$MODE | llama.cpp=$LLAMA_DIR | nodes=${NODES:-none} | build=$([ $SKIP_BUILD -eq 1 ] && echo skip || echo yes) | dry-run=$DRY_RUN"
confirm "Proceed?"

# ---------- build tools ----------
step "Build tools"
must dnf_install dnf-plugins-core pciutils gcc gcc-c++ make cmake git

setup_toolset() {   # newer compiler + assembler (system 'as' can be too old for e.g. AVX-VNNI)
  step "Newer compiler toolchain (gcc-toolset)"
  [ "$USE_TOOLSET" -eq 1 ] || { info "disabled: using the system compiler"; return 0; }
  [ -n "$TOOLSET" ] || TOOLSET=$(dnf -q list 'gcc-toolset-[0-9]*' 2>/dev/null | grep -oE '^gcc-toolset-[0-9]+' | grep -oE '[0-9]+' | sort -n | tail -1)
  [ -n "$TOOLSET" ] || { warn "no gcc-toolset package found: using the system compiler"; return 0; }
  dnf_install "gcc-toolset-$TOOLSET-gcc" "gcc-toolset-$TOOLSET-gcc-c++" "gcc-toolset-$TOOLSET-binutils" \
    || { warn "gcc-toolset-$TOOLSET install failed: using the system compiler"; return 0; }
  [ -f "/opt/rh/gcc-toolset-$TOOLSET/enable" ] || { warn "toolset enable script missing: using the system compiler"; return 0; }
  source "/opt/rh/gcc-toolset-$TOOLSET/enable"
  C_COMPILER=$(command -v gcc); CXX_COMPILER=$(command -v g++)
  ok "toolchain: $(gcc --version | head -1) | $(as --version | head -1)"
}

# ---------- atomic build ----------
swap_symlink() {   # swap_symlink link target  (atomic; previous target recorded for rollback)
  local link="$1" target="$2" old=""
  [ -L "$link" ] && old=$(readlink "$link")
  if [ -e "$link" ] && [ ! -L "$link" ]; then
    old="$link.legacy-$TS"; run "keep existing directory $link as $old" mv "$link" "$old" || return 1
  fi
  run "stage $link -> $target" ln -sfn "$target" "$link.tmp.$$" || return 1
  run "activate $link" mv -T "$link.tmp.$$" "$link" || { rm -f "$link.tmp.$$"; return 1; }
  manifest_add symlink "$PWD/$link=$old"
  ok "$link -> $target (previous: ${old:-none})"
}

verify_build() {   # verify_build dir
  local b="$PWD/$1" main
  verify_binary "$b/bin/rpc-server" || return 1
  main=$(find "$b/bin" -maxdepth 1 -type f \( -name llama -o -name llama-cli -o -name llama-bench \) | head -1)
  [ -n "$main" ] || { err "no llama / llama-cli / llama-bench in $b/bin"; return 1; }
  verify_binary "$main" || return 1
  if [ "$MODE" = gpu ] && lspci | grep -qi nvidia; then
    LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-} timeout 30 "$main" --list-devices < /dev/null 2>&1 | grep -qi cuda \
      && ok "build sees a CUDA device" || warn "build lists no CUDA device (driver reboot pending?)"
  fi
}

prune_builds() {   # keep the active build plus the 2 newest older verified ones
  local active i=0 d; active=$(readlink "build-$MODE")
  while read -r d; do
    i=$((i+1)); [ "$i" -le 3 ] && continue
    [ "$d" = "$active" ] && continue
    [ -f "$d/.install-ok" ] && run "prune old build $d" rm -rf "$d"
  done < <(ls -1dt build-$MODE-2* 2>/dev/null)
}

build_llama() {
  step "Build llama.cpp ($MODE) in a fresh directory"
  acquire_shared_lock "$LLAMA_DIR"
  cd "$LLAMA_DIR" || die "cannot cd to $LLAMA_DIR"
  local new="build-$MODE-$TS" flags="-DGGML_RPC=ON" jobs mem
  [ -n "$C_COMPILER" ] && flags+=" -DCMAKE_C_COMPILER=$C_COMPILER -DCMAKE_CXX_COMPILER=$CXX_COMPILER"
  if [ "$MODE" = gpu ]; then
    export PATH=/usr/local/cuda/bin:$PATH
    [ "$DRY_RUN" -eq 1 ] || command -v nvcc >/dev/null || { err "nvcc not found"; return 1; }
    flags+=" -DGGML_CUDA=ON"
    [ -x "$CUDA_HOST_CC" ] && flags+=" -DCMAKE_CUDA_HOST_COMPILER=$CUDA_HOST_CC"
    [ -n "$CUDA_ARCH" ] || CUDA_ARCH=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1 | tr -d '. ')
    [ -n "$CUDA_ARCH" ] && flags+=" -DCMAKE_CUDA_ARCHITECTURES=$CUDA_ARCH"
  else
    flags+=" -DGGML_CUDA=OFF"
    [ "$PORTABLE" -eq 1 ] && flags+=" -DGGML_NATIVE=OFF -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON -DGGML_AVX_VNNI=OFF"
  fi
  # limit parallel jobs by free RAM (~2 GB per job is my estimate) so the build can't starve the node
  mem=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  jobs=$((mem/2)); [ "$jobs" -lt 1 ] && jobs=1; [ "$jobs" -gt "$(nproc)" ] && jobs=$(nproc)
  info "cmake flags: $flags | build dir: $new | parallel jobs: $jobs (${mem} GB RAM available)"

  run "cmake configure" cmake -B "$new" $flags || { err "configure failed; $LLAMA_DIR/$new kept for inspection, nothing live changed"; return 1; }
  if ! run "cmake build (low priority)" nice -n 10 cmake --build "$new" --config Release -j"$jobs"; then
    err "build failed; $LLAMA_DIR/$new kept for inspection, nothing live changed"
    [ "$MODE" = cpu ] && [ "$PORTABLE" -eq 0 ] && echo "  If the errors say 'unsupported instruction', retry with --portable." >&2
    return 1
  fi
  if [ "$DRY_RUN" -eq 1 ]; then info "[dry-run] would verify, then switch build-$MODE and build to the new directory"; return 0; fi
  verify_build "$new" || { err "new build failed verification; it was NOT activated"; return 1; }
  touch "$new/.install-ok"
  swap_symlink "build-$MODE" "$new" || return 1
  swap_symlink build "build-$MODE" || return 1
  prune_builds
  info "'llama' on PATH currently resolves to: $(command -v llama || echo 'not on PATH') (should be under $LLAMA_DIR/build/bin)"
}

# ---------- compute nodes: canary style ----------
push_nodes() {
  step "Compute nodes (via ssh)"
  local ok_n=() fail_n=() skipped=() h stop=0
  for h in $NODES; do
    if [ "$stop" -eq 1 ]; then skipped+=("$h"); continue; fi
    echo; info "--- $h ---"
    if ssh -t "$h" "bash $CN $(node_args)"; then ok_n+=("$h"); ok "$h finished"
    else
      fail_n+=("$h"); err "$h failed"
      [ "$KEEP_GOING" -eq 1 ] || { stop=1; warn "stopping: remaining nodes untouched (--keep-going to continue)"; }
    fi
  done
  echo; info "Compute nodes OK: ${ok_n[*]:-none} | FAILED: ${fail_n[*]:-none} | NOT RUN: ${skipped[*]:-none}"
  [ ${#fail_n[@]} -eq 0 ]
}

# ---------- run ----------
[ "$SKIP_BUILD" -eq 0 ] && must setup_toolset
if [ "$MODE" = gpu ]; then must nv_prereqs; must nv_driver; must nv_toolkit; fi
[ "$SKIP_BUILD" -eq 0 ] && must build_llama
[ -n "$NODES" ] && push_nodes
maybe_reboot
[ "$HAD_ERR" -eq 0 ] || exit 1
ok "Head node finished."