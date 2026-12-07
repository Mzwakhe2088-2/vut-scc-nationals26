#!/usr/bin/env bash
# ==============================================================================
# 3-Node Switchless HPE DL325 Gen11 HPC Cluster Setup Script
# Nodes:
#   - headnode  : 10.10.10.100/24 (WAN: ens1f1np1, 10GbE SFP+: ens21f0np0, ens21f1np1)
#   - compute01 : 10.10.10.101/24 (10GbE SFP+: ens21f0np0, ens21f1np1)
#   - compute02 : 10.10.10.102/24 (10GbE SFP+: ens21f0np0, ens21f1np1)
# Usage:
#   sudo ./setup_cluster.sh headnode
#   sudo ./setup_cluster.sh compute01
#   sudo ./setup_cluster.sh compute02
# ==============================================================================
set -euo pipefail

ROLE="${1:-}"
if [[ "$ROLE" != "headnode" && "$ROLE" != "compute01" && "$ROLE" != "compute02" ]]; then
    echo "Usage: sudo $0 <headnode|compute01|compute02>"
    exit 1
fi

if [[ $EUID -ne 0 ]]; then
    echo "[ERROR] Please run this script with sudo: sudo $0 $ROLE"
    exit 1
fi

HEAD_IP="10.10.10.100"
COMP1_IP="10.10.10.101"
COMP2_IP="10.10.10.102"
CLUSTER_CIDR="10.10.10.0/24"
SFP_NIC1="ens21f0np0"
SFP_NIC2="ens21f1np1"
ADMIN_USER="headnode"

echo "============================================================"
echo " Configuring $ROLE on Rocky Linux 9.8..."
echo "============================================================"

# 1. Hostname & /etc/hosts
hostnamectl set-hostname "$ROLE"

sed -i '/headnode/d;/compute01/d;/compute02/d' /etc/hosts
cat << EOF >> /etc/hosts
$HEAD_IP     headnode
$COMP1_IP    compute01
$COMP2_IP    compute02
EOF

# 2. Loop-Free Layer-2 Bridge (br0) with STP & Jumbo Frames (MTU 9000)
nmcli connection delete br0 br0-port1 br0-port2 link-c1 link-c2 cluster-net 2>/dev/null || true

if [[ "$ROLE" == "headnode" ]]; then
    nmcli connection add type bridge con-name br0 ifname br0 \
        ipv4.method manual ipv4.addresses "${HEAD_IP}/24" \
        bridge.stp yes bridge.priority 4096 802-3-ethernet.mtu 9000
elif [[ "$ROLE" == "compute01" ]]; then
    nmcli connection add type bridge con-name br0 ifname br0 \
        ipv4.method manual ipv4.addresses "${COMP1_IP}/24" \
        ipv4.gateway "$HEAD_IP" ipv4.dns "8.8.8.8" \
        bridge.stp yes bridge.priority 8192 802-3-ethernet.mtu 9000
elif [[ "$ROLE" == "compute02" ]]; then
    nmcli connection add type bridge con-name br0 ifname br0 \
        ipv4.method manual ipv4.addresses "${COMP2_IP}/24" \
        ipv4.gateway "$HEAD_IP" ipv4.dns "8.8.8.8" \
        bridge.stp yes bridge.priority 16384 802-3-ethernet.mtu 9000
fi

nmcli connection add type bridge-slave con-name br0-port1 ifname "$SFP_NIC1" master br0
nmcli connection add type bridge-slave con-name br0-port2 ifname "$SFP_NIC2" master br0
nmcli connection up br0

# 3. Enable CRB & Install Base/HPC Packages
dnf config-manager --set-enabled crb
dnf install -y firewalld chrony nfs-utils openssh-clients openmpi openmpi-devel \
    openblas-devel fftw-devel cmake hwloc numactl tuned iperf3

if [[ "$ROLE" == "headnode" ]]; then
    dnf groupinstall -y "Development Tools"
    dnf install -y gcc-gfortran git vim tmux wget curl tar net-tools bind-utils tcpdump lsof tree
fi

# 4. Stateful Firewall (firewalld)
systemctl enable --now firewalld
firewall-cmd --permanent --zone=trusted --add-interface=br0
if [[ "$ROLE" == "headnode" ]]; then
    firewall-cmd --permanent --zone=public --add-masquerade
fi
firewall-cmd --reload

# 5. Time Synchronization (chrony)
if [[ "$ROLE" == "headnode" ]]; then
    sed -i '/^allow /d' /etc/chrony.conf
    echo "allow $CLUSTER_CIDR" >> /etc/chrony.conf
    echo "local stratum 10" >> /etc/chrony.conf
    systemctl enable --now chronyd
    systemctl restart chronyd
else
    sed -i 's/^pool /#pool /g' /etc/chrony.conf
    sed -i '/^server /d' /etc/chrony.conf
    echo "server $HEAD_IP iburst" >> /etc/chrony.conf
    systemctl enable --now chronyd
    systemctl restart chronyd
fi

# 6. Shared Storage (NFS) & SELinux
setsebool -P use_nfs_home_dirs 1
mkdir -p /shared

if [[ "$ROLE" == "headnode" ]]; then
    chmod 777 /shared
    rm -f /etc/exports.d/*.exports
    mkdir -p /etc/exports.d
    cat << EOF > /etc/exports.d/cluster.exports
/home    ${CLUSTER_CIDR}(rw,sync,no_subtree_check,no_root_squash)
/shared  ${CLUSTER_CIDR}(rw,sync,no_subtree_check,no_root_squash)
EOF
    systemctl enable --now rpcbind nfs-server
    exportfs -arv

    # Generate passwordless SSH keypair for headnode user if missing
    USER_HOME=$(eval echo "~$ADMIN_USER")
    if [[ ! -f "${USER_HOME}/.ssh/id_ed25519" ]]; then
        sudo -u "$ADMIN_USER" ssh-keygen -t ed25519 -N "" -f "${USER_HOME}/.ssh/id_ed25519"
        cat "${USER_HOME}/.ssh/id_ed25519.pub" >> "${USER_HOME}/.ssh/authorized_keys"
        chmod 700 "${USER_HOME}/.ssh"
        chmod 600 "${USER_HOME}/.ssh/authorized_keys"
        chown -R "${ADMIN_USER}:${ADMIN_USER}" "${USER_HOME}/.ssh"
    fi
else
    # Ensure matching UID 1000 user exists on compute nodes
    id "$ADMIN_USER" &>/dev/null || useradd -o -u 1000 -m -G wheel "$ADMIN_USER"
    sed -i '/:\/home/d;/:\/shared/d' /etc/fstab
    cat << EOF >> /etc/fstab
${HEAD_IP}:/home    /home    nfs   defaults,_netdev   0 0
${HEAD_IP}:/shared  /shared  nfs   defaults,_netdev   0 0
EOF
    mount -a
fi

# 7. System-Wide OpenMPI Environment & CPU Performance Tuning
echo "module load mpi/openmpi-x86_64" > /etc/profile.d/openmpi.sh
systemctl enable --now tuned
tuned-adm profile throughput-performance

# 8. Create OpenMPI Hostfile on headnode
if [[ "$ROLE" == "headnode" ]]; then
    cat << 'EOF' > /shared/hostfile
headnode slots=8
compute01 slots=16
compute02 slots=16
EOF
    chown "${ADMIN_USER}:${ADMIN_USER}" /shared/hostfile
fi

echo "============================================================"
echo " $ROLE setup complete!"
echo "============================================================"
