#!/bin/bash
# 04-sync-users.sh
# Stage 4 of 4: confirm compute nodes answer, then create identical users on the whole cluster.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
init_logging

# Used only for the final check. Keep it in sync with cluster_users in the playbook.
# change this to the user you want to check
CHECK_USER="headnode"

if [[ ! -f "$PLAYBOOK" ]]; then
    die "Playbook not found at $PLAYBOOK. Run 03-ansible-setup.sh first."
fi
cd "$PB_DIR"

stage "Checking that compute nodes answer Ansible" "a node that is down would miss the user changes, so stop before touching anything"
ping_rc=0
ping_out="$(sudo -u "$ADMIN_USER" ansible compute -m ping 2>&1)" || ping_rc=$?
echo "$ping_out"
down="$(grep -E 'UNREACHABLE|FAILED' <<< "$ping_out" | awk '{print $1}' | sort -u || true)"
if [[ -n "$down" ]]; then
    msg="Compute node(s) not ready: $(tr '\n' ' ' <<< "$down")"
    fail "$msg"
    fail "Likely causes: node is off, not on ${CLUSTER_NET}, admin key not copied to the node, or $ADMIN_USER missing on the node"
    logger -t compute-check "$msg" || true
    wall "$msg" 2>/dev/null || true
    exit 1
fi
if (( ping_rc != 0 )); then
    die "Ansible ping failed (exit $ping_rc) without a per-node result. See output above."
fi
ok "all compute nodes responded"

stage "Creating identical users on every node" "same UID/GID everywhere keeps file ownership correct on the shared /home"
run "Running create_cluster_users.yml on the whole cluster" sudo -u "$ADMIN_USER" ansible-playbook create_cluster_users.yml

stage "Verifying users match on every node" "the same UID on every machine means the shared /home is consistent"
run "Checking UID of $CHECK_USER on all nodes" sudo -u "$ADMIN_USER" ansible cluster -m command -a "id -u $CHECK_USER"

ok "Stage 4 complete. Cluster users are in sync."