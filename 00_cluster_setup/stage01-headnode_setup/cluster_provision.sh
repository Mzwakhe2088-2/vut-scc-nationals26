#!/usr/bin/env bash
# 05-warewulf-provision.sh
# Installs Warewulf 4 on the headnode, builds a Rocky node image, and
# registers compute nodes so they PXE boot and provision from it.
# Run as root on the headnode.

set -euo pipefail
source "$(dirname "$0")/common.sh"

# ---- Config (edit these) ---------------------------------------------------
WW_VERSION="4.5.8"                 # verify the latest release before running
EL_VERSION="el9"                   # match your Rocky major version
HEAD_IP="10.10.10.100"
NETMASK="255.255.255.0"
NETWORK="10.10.10.0"
DHCP_START="10.10.10.103"          # only used for unknown nodes
DHCP_END="10.10.10.105"
IMAGE_NAME="rocky-9"
IMAGE_SOURCE="docker://docker.io/rockylinux/rockylinux:9"
NET_DEV="eth0"                     # interface name inside the node

# name:ip:mac  (fill in the real MACs, or export NODE_MACS before running)
NODES=(
  "node01:10.10.10.101:${NODE01_MAC:?set NODE01_MAC}"
  "node02:10.10.10.102:${NODE02_MAC:?set NODE02_MAC}"
)

# Warewulf 4.6 renamed "container" to "image"; detect which one we have.
ww_img() { if wwctl --help 2>&1 | grep -qw image; then echo image; else echo container; fi; }

# ---- Stage 1: install ------------------------------------------------------
stage "Install Warewulf ${WW_VERSION}"
run dnf install -y dhcp-server tftp-server nfs-utils ipxe-bootimgs-x86 skopeo
if ! rpm -q warewulf &>/dev/null; then
  run dnf install -y \
    "https://github.com/warewulf/warewulf/releases/download/v${WW_VERSION}/warewulf-${WW_VERSION}-1.${EL_VERSION}.x86_64.rpm"
fi

# ---- Stage 2: configure ----------------------------------------------------
stage "Write /etc/warewulf/warewulf.conf"
[ -f /etc/warewulf/warewulf.conf.orig ] || cp /etc/warewulf/warewulf.conf /etc/warewulf/warewulf.conf.orig
cat > /etc/warewulf/warewulf.conf <<EOF
ipaddr: ${HEAD_IP}
netmask: ${NETMASK}
network: ${NETWORK}
warewulf:
  port: 9873
  secure: false
  update interval: 60
  autobuild overlays: true
  host overlay: true
  syslog: false
dhcp:
  enabled: true
  range start: ${DHCP_START}
  range end: ${DHCP_END}
  systemd name: dhcpd
tftp:
  enabled: true
  systemd name: tftp
nfs:
  enabled: false          # /home is already exported by the NFS stage
EOF

stage "Firewall and SELinux"
if systemctl is-active --quiet firewalld; then
  for s in dhcp tftp http ssh; do run firewall-cmd --permanent --add-service="$s"; done
  run firewall-cmd --permanent --add-port=9873/tcp
  run firewall-cmd --reload
fi

# Warewulf's boot services have trouble under enforcing SELinux
run setenforce 0 || true
run sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config

stage "Configure and start services"
run wwctl configure --all
run systemctl enable --now warewulfd

# ---- Stage 3: node image ---------------------------------------------------
KIND="$(ww_img)"
stage "Import ${IMAGE_NAME} (${KIND})"
if ! wwctl "$KIND" list 2>/dev/null | grep -qw "$IMAGE_NAME"; then
  run wwctl "$KIND" import "$IMAGE_SOURCE" "$IMAGE_NAME"
fi

stage "Install kernel and base packages into the image"
# A stateless node needs a kernel inside the image to boot from
run wwctl "$KIND" exec "$IMAGE_NAME" /bin/sh -c \
  "dnf install -y kernel kernel-modules NetworkManager openssh-server nfs-utils chrony"
# Add munge/slurm client packages here once your RPM stage has built them

run wwctl "$KIND" build "$IMAGE_NAME"

# ---- Stage 4: nodes --------------------------------------------------------
stage "Root SSH key for node access"
[ -f /root/.ssh/id_ed25519 ] || run ssh-keygen -t ed25519 -N "" -f /root/.ssh/id_ed25519

stage "Set default profile"
run wwctl profile set default -y \
  --"$KIND" "$IMAGE_NAME" \
  --netmask "$NETMASK" \
  --netdev "$NET_DEV"

stage "Register nodes"
for entry in "${NODES[@]}"; do
  IFS=: read -r name ip mac <<<"$entry"
  # MACs contain colons, so re-join the tail
  mac="${entry#*:*:}"
  if wwctl node list "$name" &>/dev/null; then
    echo "  ${name} exists, updating"
    run wwctl node set "$name" -y --ipaddr "$ip" --hwaddr "$mac" --netdev "$NET_DEV"
  else
    run wwctl node add "$name" --ipaddr "$ip" --hwaddr "$mac" --netdev "$NET_DEV"
  fi
done

# ---- Stage 5: overlays and verify -----------------------------------------
stage "Build overlays and refresh DHCP/hosts"
run wwctl overlay build
run wwctl configure --all

stage "Verify"
wwctl node list --all
echo
echo "Power on the compute nodes with PXE as first boot device."
echo "Watch progress: journalctl -fu warewulfd"