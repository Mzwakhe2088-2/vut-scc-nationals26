#!/bin/bash
# install_lib.sh -- shared helpers for headnode_install.sh / computenode_install.sh (source it, don't run it)

DRY_RUN=0; FORCE=0; ASSUME_YES=0; IGNORE_SB=0; PROPRIETARY=0; DO_REBOOT=0
NEED_REBOOT=0; REBOOT_SAFE=1; HAD_ERR=0; STEP_N=0
RESULTS=(); SHARED_LOCK=""; LOG_FILE=""
HOST=$(hostname -s); TS=$(date +%Y%m%d_%H%M%S)
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
NV_BASE=https://developer.download.nvidia.com/compute/cuda/repos
# rough free-space requirements in GB (my estimates: edit if they don't suit your nodes)
MIN_FREE_ROOT_GB_GPU=${MIN_FREE_ROOT_GB_GPU:-12}
MIN_FREE_ROOT_GB_CPU=${MIN_FREE_ROOT_GB_CPU:-3}
MIN_FREE_SHARED_GB=${MIN_FREE_SHARED_GB:-5}

# ---------- logging ----------
log()  { printf '%s [%s] %s\n' "$(date +%H:%M:%S)" "$HOST" "$*"; }
info() { log "..   $*"; }
ok()   { log "OK   $*"; }
warn() { log "WARN $*" >&2; }
err()  { HAD_ERR=1; log "FAIL $*" >&2; }
die()  { err "$*"; exit 1; }
step() { STEP_N=$((STEP_N+1)); echo; log "===== Step $STEP_N: $* ====="; }
must() { "$@" || exit 1; }

init_dirs() {   # needs LLAMA_DIR
  LLAMA_ROOT=$(dirname "$LLAMA_DIR")
  LOG_DIR=${LOG_DIR:-$LLAMA_ROOT/logs}; STATE_DIR=${STATE_DIR:-$LLAMA_ROOT/install-state}
  mkdir -p "$LOG_DIR" "$STATE_DIR" 2>/dev/null || {
    LOG_DIR=$HOME/llama-install-logs; STATE_DIR=$HOME/llama-install-state
    mkdir -p "$LOG_DIR" "$STATE_DIR" || { echo "cannot create log/state dirs" >&2; exit 1; }
  }
  MANIFEST="$STATE_DIR/$HOST.manifest"
}
setup_logging() {   # $1 = script name
  init_dirs
  LOG_FILE="$LOG_DIR/$1-$HOST-$TS.log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  info "Log file: $LOG_FILE"
}

# ---------- exit handling ----------
on_exit() {
  local rc=$?
  release_shared_lock
  echo
  if [ $rc -ne 0 ]; then
    log "STOPPED (exit $rc) during step $STEP_N."
    echo "  Safe to re-run: finished steps are detected and skipped."
    echo "  A new build only goes live after it passes verification, so the previous one is untouched."
    [ -n "$LOG_FILE" ] && echo "  Log: $LOG_FILE"
  fi
  if [ ${#RESULTS[@]} -gt 0 ]; then echo "  Verification summary:"; printf '    %s\n' "${RESULTS[@]}"; fi
  [ "$DRY_RUN" -eq 1 ] && echo "  (dry run: nothing was changed)"
  sleep 0.5   # let the log writer flush
}

# ---------- locks ----------
acquire_lock() {   # one install at a time per node
  exec 9>/tmp/llama-install.lock || die "cannot create /tmp/llama-install.lock"
  flock -n 9 || die "another install is already running on $HOST"
}
acquire_shared_lock() {   # one build at a time on the shared tree (mkdir is atomic, even on NFS)
  [ "$DRY_RUN" -eq 1 ] && return 0
  local d="$1/.install.lock"
  if mkdir "$d" 2>/dev/null; then echo "$HOST pid $$ $(date)" > "$d/owner"; SHARED_LOCK="$d"
  else die "shared lock held by: $(cat "$d/owner" 2>/dev/null). If nothing is running, remove it with: rm -r $d"; fi
}
release_shared_lock() { [ -n "$SHARED_LOCK" ] && rm -rf "$SHARED_LOCK"; SHARED_LOCK=""; }

# ---------- command wrappers ----------
run() {   # run "description" cmd args...   (mutating: logged, honours --dry-run)
  local desc="$1" rc; shift
  if [ "$DRY_RUN" -eq 1 ]; then info "[dry-run] $desc: $*"; return 0; fi
  info "$desc"; info "  \$ $*"
  "$@"; rc=$?
  if [ $rc -eq 0 ]; then ok "$desc"; else err "$desc (exit $rc)"; fi
  return $rc
}
check() {   # check "name" cmd...   (read-only verification, recorded for the final summary)
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then RESULTS+=("PASS  $name"); ok "check: $name"; return 0; fi
  RESULTS+=("FAIL  $name"); warn "check failed: $name"; return 1
}
confirm() {
  if [ "$DRY_RUN" -eq 1 ] || [ "$ASSUME_YES" -eq 1 ]; then return 0; fi
  [ -t 0 ] || die "not a terminal: pass --yes to proceed non-interactively"
  local a; read -rp "$1 [y/N] " a
  [[ $a =~ ^[Yy] ]] || { info "Cancelled. Nothing was changed."; exit 0; }
}

# ---------- change manifest (used by --rollback) ----------
manifest_add() { [ "$DRY_RUN" -eq 1 ] && return 0; echo "$(date +%F_%T)|$1|$2" >> "$MANIFEST"; }

write_file() {   # write_file /path < content   (skips if identical, backs up if different)
  local path="$1" tmp; tmp=$(mktemp); cat > "$tmp"
  if [ -f "$path" ] && cmp -s "$tmp" "$path"; then ok "$path already up to date"; rm -f "$tmp"; return 0; fi
  if [ "$DRY_RUN" -eq 1 ]; then info "[dry-run] would write $path"; rm -f "$tmp"; return 0; fi
  if [ -f "$path" ]; then
    $SUDO cp -p "$path" "$path.bak-$TS" && { info "backup: $path.bak-$TS"; manifest_add backup "$path.bak-$TS|$path"; }
  fi
  if $SUDO install -m 0644 "$tmp" "$path"; then ok "wrote $path"; manifest_add file "$path"; rm -f "$tmp"
  else err "could not write $path"; rm -f "$tmp"; return 1; fi
}

dnf_install() {   # skips installed packages, runs a transaction test first, records new packages
  local need=() p out
  for p in "$@"; do rpm -q "$p" >/dev/null 2>&1 || need+=("$p"); done
  if [ ${#need[@]} -eq 0 ]; then ok "already installed: $*"; return 0; fi
  if [ "$DRY_RUN" -eq 0 ]; then
    info "transaction test for: ${need[*]}"
    out=$($SUDO dnf install -y --setopt=tsflags=test "${need[@]}" 2>&1) \
      || { err "dnf transaction test failed for: ${need[*]}"; echo "$out" | tail -15; return 1; }
  fi
  run "dnf install ${need[*]}" $SUDO dnf install -y "${need[@]}" || return 1
  for p in "${need[@]}"; do manifest_add pkg "$p"; done
}
enable_repo() {   # enable_repo crb|powertools (only records it if we changed it)
  if dnf repolist --enabled 2>/dev/null | awk '{print $1}' | grep -qx "$1"; then ok "repo $1 already enabled"; return 0; fi
  run "enable repo $1" $SUDO dnf config-manager --set-enabled "$1" || return 1
  manifest_add repo-enabled "$1"
}

# ---------- pre-flight helpers (read-only) ----------
detect_os() {
  . /etc/os-release
  MAJOR=${VERSION_ID%%.*}
  case "$ID" in rocky|rhel|almalinux) ;; *) die "unsupported OS: $ID" ;; esac
  case "$MAJOR" in 8|9|10) ;; *) die "unsupported version: $VERSION_ID" ;; esac
  [ "$(uname -m)" = x86_64 ] || die "x86_64 only"
  REPO=rhel$MAJOR
  ok "OS: $PRETTY_NAME -> NVIDIA repo $REPO/x86_64"
}
check_sudo() {
  [ -z "$SUDO" ] && { ok "running as root"; return 0; }
  if sudo -n true 2>/dev/null; then ok "sudo works without a password"; return 0; fi
  [ "$DRY_RUN" -eq 1 ] && { warn "sudo needs a password (dry run continues)"; return 0; }
  info "sudo needs your password:"; sudo -v || die "sudo is not available for this user"
}
check_disk() {   # check_disk path min_gb label
  local f; f=$(df -Pk "$1" 2>/dev/null | awk 'NR==2{printf "%d", $4/1048576}')
  [ -n "$f" ] || die "$3: cannot read free space of $1"
  [ "$f" -ge "$2" ] || die "$3: only ${f} GB free on $1, need ${2} GB (see MIN_FREE_* in install_lib.sh)"
  ok "$3: ${f} GB free on $1 (need $2)"
}
check_net() { curl -sfI --max-time 15 "$1" >/dev/null 2>&1; }
secure_boot_enabled() { command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "enabled"; }

# ---------- NVIDIA (shared by head and compute nodes) ----------
nv_prereqs() {
  step "Kernel headers, EPEL and the NVIDIA repo"
  local pkgs repofile="/etc/yum.repos.d/cuda-$REPO.repo"
  if [ "$MAJOR" = 8 ]; then enable_repo powertools || return 1; pkgs=("kernel-devel-$(uname -r)" kernel-headers)
  else enable_repo crb || return 1; pkgs=(kernel-devel-matched kernel-headers); fi
  dnf_install "${pkgs[@]}" || return 1
  dnf_install epel-release || return 1
  if [ -f "$repofile" ]; then ok "NVIDIA repo already present"
  else
    check_net "$NV_BASE/$REPO/x86_64/cuda-$REPO.repo" || { err "cannot reach NVIDIA's repo (internet access?)"; return 1; }
    run "add NVIDIA repo" $SUDO dnf config-manager --add-repo "$NV_BASE/$REPO/x86_64/cuda-$REPO.repo" || return 1
    manifest_add file "$repofile"
  fi
  run "refresh repo metadata" $SUDO dnf clean expire-cache
}

nv_driver() {
  step "NVIDIA driver"
  if ! lspci | grep -qi nvidia; then info "No NVIDIA GPU on this node: driver step skipped."; return 0; fi
  if nvidia-smi -L >/dev/null 2>&1; then ok "driver already working: $(nvidia-smi -L | head -1)"; return 0; fi
  local have; have=$(rpm -qa | grep -iE '^(nvidia|kmod-nvidia)' | tr '\n' ' ')
  if [ -n "$have" ] && [ "$FORCE" -ne 1 ]; then
    err "NVIDIA packages are installed but nvidia-smi fails: $have"
    echo "  Looks like a partial earlier install or a pending reboot. Reboot and re-run, or inspect:"
    echo "    dkms status ; journalctl -k | grep -i nvidia      (--force overrides this check)"
    return 1
  fi
  if secure_boot_enabled && [ "$IGNORE_SB" -ne 1 ]; then
    err "Secure Boot is enabled: unsigned NVIDIA kernel modules will not load."
    echo "  Sign the modules or disable Secure Boot, then re-run (--ignore-secure-boot overrides)."
    return 1
  fi
  local stream=open-dkms kmod=kmod-nvidia-open-dkms
  [ "$PROPRIETARY" -eq 1 ] && { stream=latest-dkms; kmod=kmod-nvidia-latest-dkms; }
  if [ "$MAJOR" != 10 ]; then
    if dnf module list --enabled 2>/dev/null | grep -q '^nvidia-driver'; then ok "module nvidia-driver already enabled"
    else
      run "enable module nvidia-driver:$stream" $SUDO dnf module enable -y "nvidia-driver:$stream" || return 1
      manifest_add module nvidia-driver
    fi
  fi
  dnf_install nvidia-driver-cuda "$kmod" || return 1
  if [ "$DRY_RUN" -eq 0 ]; then
    if command -v dkms >/dev/null 2>&1 && dkms status 2>/dev/null | grep -i nvidia | grep -qi installed; then
      ok "NVIDIA DKMS module built"
    else
      warn "could not confirm the DKMS module built for $(uname -r); automatic reboot disabled. dkms status:"
      dkms status 2>&1 | sed 's/^/      /'; REBOOT_SAFE=0
    fi
  fi
  NEED_REBOOT=1
}

nv_toolkit() {
  step "CUDA toolkit"
  dnf_install cuda-toolkit || return 1
  write_file /etc/profile.d/cuda.sh <<'EOF' || return 1
export PATH=/usr/local/cuda/bin:$PATH
export LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}
EOF
  export PATH=/usr/local/cuda/bin:$PATH
  [ "$DRY_RUN" -eq 1 ] || check "nvcc available" nvcc --version
}

# ---------- binary verification ----------
verify_binary() {
  local bin="$1" rc missing
  [ -x "$bin" ] || { err "missing: $bin"; return 1; }
  missing=$(LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-} ldd "$bin" 2>&1 | grep "not found")
  [ -n "$missing" ] && { err "missing libraries for $bin:"; echo "$missing"; return 1; }
  LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-} timeout 20 "$bin" --help >/dev/null 2>&1; rc=$?
  case $rc in
    126|127|132|134|139) err "$bin crashed (exit $rc; 132 = CPU instruction this node lacks: rebuild with --portable)"; return 1 ;;
  esac
  ok "$bin runs (exit $rc)"
}

# ---------- reboot ----------
maybe_reboot() {
  [ "$NEED_REBOOT" -eq 1 ] || return 0
  warn "$HOST needs a reboot before nvidia-smi works."
  if [ "$DO_REBOOT" -eq 1 ] && [ "$REBOOT_SAFE" -eq 1 ] && [ "$HAD_ERR" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
    warn "rebooting in 15s (Ctrl-C to cancel)"; sleep 15; $SUDO reboot
  else
    info "Not rebooting automatically (needs --reboot, a clean run, and a confirmed DKMS build)."
  fi
}

# ---------- rollback: undoes what this node's manifest recorded ----------
rollback() {
  step "Roll back changes recorded for $HOST"
  [ -f "$MANIFEST" ] || { info "No manifest ($MANIFEST): nothing to roll back."; return 0; }
  info "Recorded changes, oldest first:"; sed 's/^/    /' "$MANIFEST"
  confirm "Undo these config changes? (packages are listed at the end, never removed automatically)"
  local ts type detail pkgs=() bak orig path old
  while IFS='|' read -r ts type detail; do          # newest first
    case "$type" in
      file)         run "remove $detail" $SUDO rm -f "$detail" ;;
      backup)       bak=${detail%%|*}; orig=${detail#*|}; run "restore $orig" $SUDO cp -p "$bak" "$orig" ;;
      repo-enabled) run "disable repo $detail" $SUDO dnf config-manager --set-disabled "$detail" ;;
      module)       run "reset module $detail" $SUDO dnf module reset -y "$detail" ;;
      symlink)      path=${detail%%=*}; old=${detail#*=}
                    if [ -n "$old" ]; then run "restore $path -> $old" ln -sfn "$old" "$path"
                    else run "remove $path" rm -f "$path"; fi ;;
      pkg)          pkgs+=("$detail") ;;
    esac
  done < <(tac "$MANIFEST")
  [ "$DRY_RUN" -eq 0 ] && mv "$MANIFEST" "$MANIFEST.rolled-back-$TS"
  if [ ${#pkgs[@]} -gt 0 ]; then
    echo; info "Packages this script installed (NOT removed). To remove them yourself, review, then run:"
    echo "    sudo dnf remove ${pkgs[*]}"
  fi
}