#!/bin/bash
# 01-headnode-base.sh
# Stage 1 of 4: packages, firewall, chrony time server, NFS export of /home.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
init_logging

stage "Installing base packages" "chrony keeps clocks in sync, nfs-utils shares /home, firewalld controls access"
run "Refreshing package metadata" dnf -y makecache
run "Installing chrony, nfs-utils and firewalld" dnf -y install chrony nfs-utils firewalld

stage "Configuring firewalld" "trust the cluster subnet, keep SSH and the NFS/NTP services open"
run "Starting firewalld" systemctl enable --now firewalld
run "Trusting cluster subnet $CLUSTER_NET" firewall-cmd --permanent --zone=trusted --add-source="$CLUSTER_NET"
for svc in ssh ntp nfs rpc-bind mountd ; do
    run "Allowing service: $svc" firewall-cmd --permanent --add-service="$svc"
done
run "Reloading firewall rules" firewall-cmd --reload

stage "Configuring chrony as the cluster time server" "compute nodes take time from the headnode so logs and Slurm job timing agree"
CHRONY_CONF=/etc/chrony.conf
run "Enabling and starting chronyd" systemctl enable --now chronyd
ensure_line "$CHRONY_CONF" "allow $CLUSTER_NET"
# Keeps serving time to the cluster even when there is no internet upstream
ensure_line "$CHRONY_CONF" "local stratum 10"
run "Restarting chronyd to apply config" systemctl restart chronyd
sleep 2
tracking=$(chronyc tracking 2>&1 || true)
echo "$tracking"
if grep -q "Leap status *: Normal" <<< "$tracking"; then
    ok "clock is synchronized"
else
    warn "clock is not synchronized yet. Normal if there is no upstream NTP reachable; the cluster will still use local time."
fi

stage "Exporting /home over NFS" "shared home directories mean the same users and files on every node"
EXPORT_FILE=/etc/exports.d/home.exports
EXPORT_LINE="/home ${CLUSTER_NET}(rw,sync,no_subtree_check,root_squash)"
run "Creating /etc/exports.d" mkdir -p /etc/exports.d
info "Writing $EXPORT_FILE: $EXPORT_LINE"
printf '%s\n' "$EXPORT_LINE" > "$EXPORT_FILE"
run "Enabling NFS server" systemctl enable --now nfs-server
run "Applying exports" exportfs -ar
run "Showing active exports" exportfs -v

ok "Stage 1 complete"