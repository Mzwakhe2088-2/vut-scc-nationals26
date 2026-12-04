#!/bin/bash
# computenode_install.sh -- run ON a compute node (normally started by headnode_install.sh)
# Usage: bash computenode_install.sh [--mode auto|gpu|cpu] [options]
#   --allow-cpu-fallback  in gpu mode, switch to cpu on a node without a GPU
#   --dry-run  --yes  --force  --ignore-secure-boot  --proprietary  --reboot  --rollback  --llama-dir PATH

LLAMA_DIR=/shared/llama-cpp/llama.cpp
SELF_DIR=$(dirname "$(realpath "$0")")
source "$SELF_DIR/install_lib.sh" || { echo "install_lib.sh must sit next to this script" >&2; exit 1; }

MODE=auto; FALLBACK=0; DO_ROLLBACK=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift ;;           --llama-dir) LLAMA_DIR="$2"; shift ;;
    --allow-cpu-fallback) FALLBACK=1 ;;   --proprietary) PROPRIETARY=1 ;;
    --reboot) DO_REBOOT=1 ;;              --force) FORCE=1 ;;
    --ignore-secure-boot) IGNORE_SB=1 ;;  --dry-run) DRY_RUN=1 ;;
    --yes) ASSUME_YES=1 ;;                --rollback) DO_ROLLBACK=1 ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

setup_logging computenode
trap on_exit EXIT
acquire_lock
detect_os
[ "$DO_ROLLBACK" -eq 1 ] && { check_sudo; rollback; exit 0; }

step "Pre-flight"
check_sudo
[ -d "$LLAMA_DIR" ] && [ -r "$LLAMA_DIR" ] || die "cannot read $LLAMA_DIR (is shared storage mounted on this node?)"

step "Base packages"
must dnf_install dnf-plugins-core pciutils libgomp

step "Resolve mode and check the shared build"
HAS_GPU=0; lspci 2>/dev/null | grep -qi nvidia && HAS_GPU=1
case "$MODE" in
  auto) if [ $HAS_GPU -eq 1 ]; then MODE=gpu; else MODE=cpu; fi ;;
  gpu)  if [ $HAS_GPU -eq 0 ]; then
          if [ "$FALLBACK" -eq 1 ]; then warn "no NVIDIA GPU here: falling back to cpu mode"; MODE=cpu
          else die "no NVIDIA GPU found (use --allow-cpu-fallback to run in cpu mode)"; fi
        fi ;;
  cpu)  ;;
  *)    die "--mode must be auto, gpu or cpu" ;;
esac
ok "mode: $MODE"
RPC="$LLAMA_DIR/build-$MODE/bin/rpc-server"
if [ ! -x "$RPC" ] && [ "$FORCE" -ne 1 ]; then
  die "$RPC not found: run headnode_install.sh --mode $MODE first (or --force to set up this node anyway)"
fi
if [ "$MODE" = gpu ]; then check_disk / "$MIN_FREE_ROOT_GB_GPU" "root filesystem"; else check_disk / "$MIN_FREE_ROOT_GB_CPU" "root filesystem"; fi

if [ "$MODE" = gpu ]; then must nv_prereqs; must nv_driver; must nv_toolkit; fi

step "Verify the shared build runs on this node"
verify_binary "$RPC" || true
if [ "$MODE" = gpu ]; then
  if [ "$NEED_REBOOT" -eq 1 ]; then info "nvidia-smi check skipped until the reboot"
  elif [ "$DRY_RUN" -eq 0 ]; then check "nvidia-smi works" nvidia-smi -L; fi
fi

step "Record this node's mode"
if [ "$HAD_ERR" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then       # only after everything succeeded
  d="$LLAMA_ROOT/node-modes"; f="$d/$HOST.mode"
  mkdir -p "$d" && echo "$MODE" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f" && { ok "recorded: $f = $MODE"; manifest_add file "$f"; } \
    || warn "could not write $f"
else info "not recorded (errors above, or dry run)"; fi

maybe_reboot
[ "$HAD_ERR" -eq 0 ] || exit 1
ok "Node $HOST finished (mode: $MODE)."