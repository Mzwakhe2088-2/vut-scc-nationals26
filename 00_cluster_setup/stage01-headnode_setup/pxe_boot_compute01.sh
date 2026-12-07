#!/usr/bin/env bash
# =============================================================================
#  pxe_boot_compute.sh  -  CyberOps, SCC Nationals 2026  (REAL cluster, v2)
#
#  Makes the head node PXE-boot the two diskless HPE DL325 Gen11 compute nodes
#  from the Warewulf image "rocky-9" (profile "default").
#
#  Head node network (from `ip -br a` / `bridge link`):
#    br0 = 10.10.10.100/24, bridges ens21f0np0 + ens21f1np1 (SFP+, one DAC to
#          each compute node).  WAN = ens1f1np1 (10.255.10.158/23) - untouched.
#
#  HOW TO RUN (as root on the head node)
#    Real MACs are built in below (compute01 34:d8:68:5a:50:f6, compute02 34:d8:68:5a:5d:0e).
#    Just run:  sudo bash pxe_boot_compute.sh   (args compute01=MAC still override)
#    B) You do NOT know the MACs  ->  discovery mode:
#         sudo bash pxe_boot_compute.sh
#       The script marks the nodes "discoverable", then asks you to power on
#       compute01, waits until Warewulf has learned its MAC, then asks for
#       compute02. Warewulf gives an unknown MAC to the next discoverable node
#       in name order, so power them on ONE AT A TIME, in order.
#    Re-running is safe; every step checks first.
#
#  WAREWULF 4.5 vs 4.6 (handled automatically)
#    4.5: wwctl container build / node set --container / stage=container
#    4.6: wwctl image build     / node set --image     / stage=image
#
#  GETTING A COMPUTE NODE'S MAC FROM iLO (use the SFP+ port cabled to the head)
#    1. Browse to that node's iLO IP and log in.
#    2. System Information -> Network tab -> "Physical Network Adapters".
#    3. Find the OCP 3.0 adapter (Broadcom BCM57412 10/25Gb SFP+). It lists
#       Port 1 and Port 2 with their MACs. The port that goes to the head node
#       is the one we need (the other port goes to the other compute node).
#       If unsure, give both and see which one PXE-boots: `journalctl -u dhcpd`.
#    Alternatives: on the node's boot screen the UEFI PXE line prints the MAC,
#    or RBSU (F9) -> System Configuration -> the BCM57412 port -> shows MAC.
#
#  BIOS (RBSU, F9) ON EACH COMPUTE NODE - needed or nothing will PXE:
#    - Network Options -> Network Boot: Enable on the OCP SFP+ port to the head
#    - Boot mode UEFI, "IPv4 PXE" for that port first in the UEFI boot order
#    - Server Security -> Secure Boot: DISABLED (Warewulf's iPXE is unsigned)
# =============================================================================
set -euo pipefail

# ----------------------------- SETTINGS --------------------------------------
HEAD_IP="10.10.10.100"
NETMASK="255.255.255.0"
NETWORK="10.10.10.0"
CLUSTER_IF="br0"                       # bridge over ens21f0np0 + ens21f1np1
IMAGE="rocky-9"
PROFILE="default"
NODE_NAMES=( "compute01"    "compute02" )
NODE_IPS=(   "10.10.10.101" "10.10.10.102" )
NODE_NETDEV="eth0"                     # NIC name inside the booted compute node
DYN_START="10.10.10.200"               # pool for not-yet-known machines
DYN_END="10.10.10.250"                 #   (must not include the node IPs)
DISCOVERY_TIMEOUT=900                  # seconds to wait for each node (15 min)
# -----------------------------------------------------------------------------

WWCONF=/etc/warewulf/warewulf.conf
TFTPROOT=/var/lib/tftpboot
say()  { echo -e "\n\033[1;34m==> $*\033[0m"; }
ok()   { echo -e "    \033[32mOK\033[0m   $*"; }
warn() { echo -e "    \033[33mWARN\033[0m $*"; }
die()  { echo -e "    \033[31mFAIL\033[0m $*"; exit 1; }
MAC_RE='^([0-9a-f]{2}:){5}[0-9a-f]{2}$'

# MAC Warewulf currently has for a node ("" if none)
node_mac() {
  wwctl node list -a "$1" 2>/dev/null | grep -i 'hwaddr' \
    | grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | head -1 | tr 'A-F' 'a-f' || true
}

# ------------------------------------------------- 0. read MACs from args
declare -A MAC=( [compute01]="34:d8:68:5a:50:f6" [compute02]="34:d8:68:5a:5d:0e" )   # real SFP+ MACs (tcpdump, 7 Dec); args override
for arg in "$@"; do
  name=${arg%%=*}; mac=$(echo "${arg#*=}" | tr 'A-F' 'a-f' | tr '-' ':')
  [[ " ${NODE_NAMES[*]} " == *" $name "* ]] || die "unknown node '$name' (expected: ${NODE_NAMES[*]})"
  [[ $mac =~ $MAC_RE ]] || die "'$mac' is not a MAC (format aa:bb:cc:dd:ee:ff)"
  MAC[$name]=$mac
done

# ---------------------------------------------------------- 1. checks
say "1. Pre-flight checks"
[[ $EUID -eq 0 ]] || die "run as root:  sudo bash $0 $*"
command -v wwctl >/dev/null || die "wwctl not found - is Warewulf installed?"

WW_VER=$(rpm -q --qf '%{VERSION}' warewulf 2>/dev/null || true)
[[ "$WW_VER" =~ ^[0-9] ]] || WW_VER=$(wwctl version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)
WW_MINOR=$(echo "${WW_VER:-4.5}" | cut -d. -f2)
if [[ "${WW_MINOR:-5}" -ge 6 ]]; then IMGCMD=image;     IMGFLAG=--image;     STAGE=image
else                                 IMGCMD=container; IMGFLAG=--container; STAGE=container; fi
ok "Warewulf ${WW_VER:-unknown} -> 'wwctl $IMGCMD', '$IMGFLAG'"

ip -4 addr show dev "$CLUSTER_IF" 2>/dev/null | grep -q "inet $HEAD_IP/" \
  || die "$CLUSTER_IF does not have $HEAD_IP (check: ip -br a)"
ok "$CLUSTER_IF has $HEAD_IP"
for p in $(ls /sys/class/net/$CLUSTER_IF/brif 2>/dev/null); do
  [[ "$(cat /sys/class/net/$p/operstate)" == up ]] && ok "bridge port $p is up" || warn "bridge port $p is DOWN (check DAC cable)"
done
# Spanning tree on br0 delays the first DHCP packets by ~30 s and PXE can time out
if [[ "$(cat /sys/class/net/$CLUSTER_IF/bridge/stp_state 2>/dev/null)" == 1 ]]; then
  nmcli con mod "$CLUSTER_IF" bridge.stp no 2>/dev/null || true
  echo 0 > /sys/class/net/$CLUSTER_IF/bridge/stp_state && ok "turned STP off on $CLUSTER_IF (PXE timeouts)"
fi

wwctl $IMGCMD list 2>/dev/null | grep -qw "$IMAGE" || die "image '$IMAGE' not found (wwctl $IMGCMD list)"
ok "image $IMAGE exists"

# --------------------------------------- 2. one DHCP server: Warewulf's dhcpd
say "2. Packages and DHCP server"
dnf -y -q install dhcp-server tftp-server nfs-utils curl >/dev/null 2>&1 \
  && ok "dhcp-server, tftp-server, nfs-utils present" || warn "dnf install failed (no internet?) - continuing"
# Warewulf's dhcpd template already does the two-step boot (TFTP iPXE -> HTTP)
# and picks the UEFI or BIOS iPXE. A second DHCP server would fight it.
if systemctl is-enabled -q dnsmasq 2>/dev/null || systemctl is-active -q dnsmasq; then
  systemctl disable --now dnsmasq && ok "stopped + disabled dnsmasq (only dhcpd may answer)"
fi

# ---------------------------------------------------- 3. warewulf.conf
say "3. Updating $WWCONF"
[[ -f "$WWCONF.orig" ]] || cp "$WWCONF" "$WWCONF.orig"
sed -i -E "s|^ipaddr:.*|ipaddr: $HEAD_IP|; s|^netmask:.*|netmask: $NETMASK|; s|^network:.*|network: $NETWORK|" "$WWCONF"
sed -i -E "s|^(\s*)range start:.*|\1range start: $DYN_START|; s|^(\s*)range end:.*|\1range end: $DYN_END|" "$WWCONF"
grep -q "^ipaddr: $HEAD_IP" "$WWCONF" || die "could not set ipaddr in $WWCONF - edit by hand"
grep -q 'path: /home' "$WWCONF" && ok "/home in NFS exports" || warn "/home missing under 'nfs: export paths' in $WWCONF"
grep -q 'path: /opt'  "$WWCONF" && ok "/opt in NFS exports"  || warn "/opt missing under 'nfs: export paths' in $WWCONF"
ok "head $HEAD_IP, pool $DYN_START-$DYN_END (original saved as $WWCONF.orig)"

# -------------------------------------------------------- 4. firewall
say "4. Firewall"
if systemctl is-active -q firewalld; then
  ZONE=$(firewall-cmd --get-zone-of-interface="$CLUSTER_IF" 2>/dev/null || true)
  [[ -n "$ZONE" ]] || { ZONE=public; firewall-cmd -q --permanent --zone=$ZONE --add-interface="$CLUSTER_IF"; }
  for s in dhcp tftp nfs mountd rpc-bind ssh; do firewall-cmd -q --permanent --zone="$ZONE" --add-service=$s; done
  firewall-cmd -q --permanent --zone="$ZONE" --add-port=9873/tcp
  firewall-cmd -q --reload
  ok "zone '$ZONE' ($CLUSTER_IF): dhcp tftp nfs mountd rpc-bind ssh 9873/tcp"
else ok "firewalld not running"; fi
[[ "$(getenforce 2>/dev/null)" == Enforcing ]] && warn "SELinux Enforcing - if TFTP/NFS fail, test with: setenforce 0"

# ----------------------------------------------------------- 5. nodes
say "4b. Starting warewulfd (wwctl node set needs it running)"
systemctl enable --now warewulfd || die "warewulfd will not start -> journalctl -u warewulfd -e"
sleep 2

say "5. Registering compute nodes"
for i in "${!NODE_NAMES[@]}"; do
  n=${NODE_NAMES[$i]}; ipa=${NODE_IPS[$i]}
  wwctl node list 2>/dev/null | awk '{print $1}' | grep -qx "$n" || { wwctl node add "$n" >/dev/null; ok "added $n"; }
  wwctl node set --yes "$n" --profile "$PROFILE" $IMGFLAG "$IMAGE" \
     --netname default --netdev "$NODE_NETDEV" --ipaddr "$ipa" --netmask "$NETMASK" >/dev/null
  if [[ -n "${MAC[$n]:-}" ]]; then
    wwctl node set --yes "$n" --netname default --hwaddr "${MAC[$n]}" --discoverable=false >/dev/null
    ok "$n  ip=$ipa  mac=${MAC[$n]} (given)"
  elif [[ -n "$(node_mac "$n")" ]]; then
    MAC[$n]=$(node_mac "$n"); ok "$n  ip=$ipa  mac=${MAC[$n]} (already known)"
  else
    wwctl node set --yes "$n" --discoverable=true >/dev/null
    ok "$n  ip=$ipa  mac=unknown -> discoverable"
  fi
done

# --------------------------------------- 6. kernel, image build, overlays
say "6. Kernel check, image build, overlays"
CHROOT=/var/lib/warewulf/chroots/$IMAGE/rootfs
if [[ -d $CHROOT ]] && ! ls $CHROOT/boot/vmlinuz-* $CHROOT/lib/modules/*/vmlinuz >/dev/null 2>&1; then
  die "image has NO kernel. Fix: wwctl $IMGCMD exec $IMAGE -- /usr/bin/dnf -y install kernel  ; then re-run"
fi
ok "kernel present in image"
wwctl $IMGCMD build "$IMAGE" && ok "image built"
wwctl overlay build          && ok "overlays built"

# ----------------------------------------------- 7. configure + services
say "7. Configuring dhcpd, tftp, nfs, hosts, ssh and starting warewulfd"
wwctl configure --all
systemctl enable --now warewulfd; systemctl restart warewulfd; sleep 2
systemctl enable --now tftp.socket >/dev/null 2>&1 || true
for s in warewulfd dhcpd nfs-server tftp.socket; do
  systemctl is-active -q $s && ok "$s running" || warn "$s NOT running -> journalctl -u $s -e"
done
exportfs -ra 2>/dev/null || true
ok "NFS exports: $(exportfs 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
for f in ipxe-snponly-x86_64.efi undionly.kpxe; do
  [[ -s $TFTPROOT/warewulf/$f ]] && ok "TFTP has warewulf/$f" || warn "missing $TFTPROOT/warewulf/$f -> wwctl configure tftp"
done

# ------------------------------------------- 8. discovery (only if needed)
NEED=0; for n in "${NODE_NAMES[@]}"; do [[ -n "${MAC[$n]:-}" ]] || NEED=1; done
if [[ $NEED == 1 ]]; then
  say "8. MAC discovery - power on nodes ONE AT A TIME"
  for n in "${NODE_NAMES[@]}"; do
    [[ -n "${MAC[$n]:-}" ]] && continue
    echo "    >>> Power on / reboot $n NOW (iLO: Power & Thermal -> Momentary Press, or Reset)."
    echo "        Waiting up to $((DISCOVERY_TIMEOUT/60)) min. Watching dhcpd for its MAC..."
    t=0
    until [[ -n "$(node_mac "$n")" ]]; do
      sleep 5; t=$((t+5))
      seen=$(journalctl -u dhcpd --since "-10s" 2>/dev/null | grep -oE 'DHCPDISCOVER from ([0-9a-f]{2}:){5}[0-9a-f]{2}' | tail -1 || true)
      [[ -n "$seen" ]] && echo "        dhcpd saw: $seen"
      (( t >= DISCOVERY_TIMEOUT )) && die "$n not discovered. Check RBSU network boot + Secure Boot, then re-run (or pass $n=MAC)."
    done
    MAC[$n]=$(node_mac "$n")
    wwctl node set --yes "$n" --discoverable=false >/dev/null
    ok "$n discovered: ${MAC[$n]}"
  done
  wwctl configure dhcp >/dev/null && wwctl overlay build >/dev/null
  systemctl restart dhcpd warewulfd
  ok "dhcpd now has fixed IPs for the discovered MACs"
  echo "    >>> Reboot the compute nodes once more so they come up with their fixed IPs."
else
  say "8. All MACs known - no discovery needed"
fi

# ------------------------------------------------------------- 9. verify
say "9. Testing what each node downloads"
for n in "${NODE_NAMES[@]}"; do
  hyp=${MAC[$n]//:/-}
  code=$(curl -s -o /tmp/ipxe_$n.txt -w '%{http_code}' "http://$HEAD_IP:9873/ipxe/$hyp" || true)
  [[ "$code" == 200 ]] && grep -q '#!ipxe' /tmp/ipxe_$n.txt && ok "$n iPXE script served" \
    || warn "$n iPXE script HTTP $code (wrong MAC? warewulfd down?)"
  code=000
  for st in "$STAGE" image container; do
    code=$(curl -s -o /dev/null -r 0-1023 --max-time 5 -w '%{http_code}' "http://$HEAD_IP:9873/provision/$hyp?stage=$st" || true)
    [[ "$code" =~ ^20 ]] && { ok "$n image download works (stage=$st, HTTP $code)"; break; }
  done
  [[ "$code" =~ ^20 ]] || warn "$n image download failed (HTTP $code) -> journalctl -u warewulfd -e"
done
wwctl node list -n 2>/dev/null || true

say "DONE"
cat <<MSG
    Watch a node boot:  journalctl -fu warewulfd   (you should see ipxe, kernel, $STAGE, system, runtime)
    Then:               ping ${NODE_IPS[0]} ; ssh ${NODE_NAMES[0]} ; ssh ${NODE_NAMES[1]}
    To record MACs:     wwctl node list -n
MSG
