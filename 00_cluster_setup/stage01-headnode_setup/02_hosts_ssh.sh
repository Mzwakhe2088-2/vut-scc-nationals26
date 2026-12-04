#!/bin/bash
# 02-hosts-ssh.sh
# Stage 2 of 4: hostname check, /etc/hosts entries, admin SSH key.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
init_logging

stage "Checking the headnode hostname" "the scripts and Ansible expect this machine to be called headnode"
current_host="$(hostname -s)"
if [[ "$current_host" == "headnode" ]]; then
    ok "hostname is headnode"
else
    warn "hostname is '$current_host', expected 'headnode'. Fix with: sudo hostnamectl set-hostname headnode"
fi

stage "Writing cluster hosts to /etc/hosts" "name resolution for the cluster, with the correct head node IP"
for entry in "${HOST_ENTRIES[@]}"; do
    name="${entry##* }"
    # Remove any old line for this name (e.g. the earlier wrong 10.10.10.10 headnode), then add the correct one
    sed -i -E "/[[:space:]]${name}([[:space:]]|\$)/d" /etc/hosts
    ensure_line /etc/hosts "$entry"
done
run "Verifying name resolution" getent hosts headnode computenode01 computenode02

stage "Setting up the admin SSH key" "the key lives in the admin's home, which is shared over NFS, so every node gets the same login"
if [[ "$ADMIN_USER" == "root" ]]; then
    warn "Running as root directly, not via sudo from an admin account. The key will belong to root."
fi
SSH_DIR="${ADMIN_HOME}/.ssh"
KEY="${SSH_DIR}/id_ed25519"
AUTH="${SSH_DIR}/authorized_keys"
run "Creating $SSH_DIR" install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_GROUP" "$SSH_DIR"
if [[ -f "$KEY" ]]; then
    info "key already exists, keeping it: $KEY"
else
    run "Generating ed25519 key for $ADMIN_USER" sudo -u "$ADMIN_USER" ssh-keygen -t ed25519 -N "" -f "$KEY" -q
fi
PUB_KEY="$(cat "$KEY.pub")"
ensure_line "$AUTH" "$PUB_KEY"
chown "$ADMIN_USER:$ADMIN_GROUP" "$AUTH"
chmod 600 "$AUTH"
run "Restoring SELinux labels on $SSH_DIR (Rocky runs SELinux)" restorecon -R "$SSH_DIR"

ok "Stage 2 complete"   