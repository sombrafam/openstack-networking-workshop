#!/usr/bin/env bash
#
# ovnlab.sh — build the Lab 7 multi-node OVN environment in two LXD VMs.
#
#   One-liner:
#     curl -fsSL https://raw.githubusercontent.com/canonical/openstack-networking-workshop/main/labs/lab07-multi-node-ovn/env/ovnlab.sh | bash
#
#   From a checkout:
#     ./labs/lab07-multi-node-ovn/env/ovnlab.sh [up|status|shell|migrate|check|down]
#
# Result (the end state of Lab 7):
#
#   host-a (OVN central + chassis)          host-b (chassis)
#     ns-a  web     ls1  192.168.100.10       ns-b  admin   ls1  192.168.100.20
#     ns-c  db      ls2  192.168.200.30       ns-d  web #2  ls2  dynamic (OVN IPAM)
#
#   lr1 routes ls1 <-> ls2, OVN-native DHCP on both switches, and the Lab 6
#   security groups (pg_drop, pg_web, pg_admin, pg_db). Geneve between hosts.
#
# Settings (environment variables):
#   OVNLAB_PREFIX  instance name prefix         (default: ovnlab -> ovnlab-a, ovnlab-b)
#   OVNLAB_NET     LXD bridge to create/use     (default: ovnlab0)
#   OVNLAB_SUBNET  first three octets, /24      (default: 10.77.0)
#   OVNLAB_IMAGE   LXD image                    (default: ubuntu:24.04)
#   OVNLAB_CPU     vCPUs per VM                 (default: 2)
#   OVNLAB_MEM     memory per VM                (default: 2GiB)

set -euo pipefail

PREFIX=${OVNLAB_PREFIX:-ovnlab}
NET=${OVNLAB_NET:-ovnlab0}
SUBNET=${OVNLAB_SUBNET:-10.77.0}
IMAGE=${OVNLAB_IMAGE:-ubuntu:24.04}
CPU=${OVNLAB_CPU:-2}
MEM=${OVNLAB_MEM:-2GiB}

GW_IP=$SUBNET.1
HOST_A_IP=$SUBNET.11
HOST_B_IP=$SUBNET.12
VM_A=$PREFIX-a
VM_B=$PREFIX-b
SELF=${0##*/}
[ "$SELF" = bash ] && SELF=ovnlab.sh

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

vm_of() { case "$1" in a|A|host-a) echo "$VM_A" ;; b|B|host-b) echo "$VM_B" ;; *) die "unknown host '$1' (use a or b)" ;; esac; }
on()    { local vm=$1; shift; lxc exec "$vm" -- "$@" </dev/null; }
exists(){ lxc info "$1" >/dev/null 2>&1; }

###############################################################################
# Files installed inside the VMs
###############################################################################

# ovnlab-ns: plug/unplug the lab namespaces on the local chassis.
guest_ns_helper() {
cat <<'EOF'
#!/usr/bin/env bash
# ovnlab-ns — manage the lab namespaces on this chassis.
#   ovnlab-ns plug <a|b|c|d>...    create ns-X, plug veth-X-ovs into br-int, run DHCP
#   ovnlab-ns unplug <a|b|c|d>...  remove ns-X from this chassis
#   ovnlab-ns boot                 plug everything listed in /etc/ovnlab/endpoints
#   ovnlab-ns list                 namespaces on this chassis and their addresses
set -euo pipefail
declare -A LSP=([a]=ls1-port-a [b]=ls1-port-b [c]=ls2-port-c [d]=ls2-port-d)
declare -A MAC=([a]=aa:bb:cc:00:00:01 [b]=aa:bb:cc:00:00:02 [c]=aa:bb:cc:00:00:03 [d]=aa:bb:cc:00:00:04)
declare -A SVC=([a]="22 80 443" [b]="" [c]="5432" [d]="80")
STATE=/etc/ovnlab/endpoints

members() { tr ' ' '\n' < "$STATE" 2>/dev/null | grep -x '[abcd]' || true; }
remember() { { members; echo "$1"; } | sort -u | tr '\n' ' ' > "$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }
forget()   { members | grep -vx "$1" | tr '\n' ' ' > "$STATE.tmp" || true; mv "$STATE.tmp" "$STATE"; }

teardown() {
  local n=$1 ns=ns-$1
  if ip netns list | grep -qw "$ns"; then
    ip netns pids "$ns" | xargs -r kill 2>/dev/null || true
    ip netns delete "$ns"
  fi
  ovs-vsctl --if-exists del-port br-int "veth-$n-ovs"
  ip link del "veth-$n-ovs" 2>/dev/null || true
  rm -f "/run/dhclient-$ns.pid"
}

plug() {
  local n=$1 ns=ns-$1 in=veth-$1 out=veth-$1-ovs
  [ -n "${LSP[$n]:-}" ] || { echo "unknown namespace '$n'"; exit 1; }
  teardown "$n"
  ip netns add "$ns"
  ip netns exec "$ns" ip link set lo up
  ip link add "$in" type veth peer name "$out"
  ip link set "$in" netns "$ns"
  ip netns exec "$ns" ip link set "$in" address "${MAC[$n]}"
  ip netns exec "$ns" ip link set "$in" up
  ovs-vsctl add-port br-int "$out" -- set interface "$out" external-ids:iface-id="${LSP[$n]}"
  ip link set "$out" up
  ip netns exec "$ns" dhclient -nw -cf /etc/ovnlab/dhclient.conf \
    -pf "/run/dhclient-$ns.pid" -lf "/var/lib/dhcp/dhclient-$ns.leases" "$in"
  for p in ${SVC[$n]}; do
    ip netns exec "$ns" setsid nc -lk "$p" </dev/null >/dev/null 2>&1 &
  done
  remember "$n"
}

unplug() { teardown "$1"; forget "$1"; }

case "${1:-}" in
  plug)   shift; for n in "$@"; do plug "$n"; done ;;
  unplug) shift; for n in "$@"; do unplug "$n"; done ;;
  boot)   for n in $(members); do plug "$n"; done ;;
  list)   for ns in $(ip netns list | awk '{print $1}' | sort); do
            printf '%-5s %s\n' "$ns" "$(ip netns exec "$ns" ip -br -4 addr show | awk '/veth/{print $3}')"
          done ;;
  *)      sed -n '2,6p' "$0"; exit 1 ;;
esac
EOF
}

# ovnlab-topology: the Lab 6 logical topology, written once into the NB DB.
guest_topology() {
cat <<'EOF'
#!/usr/bin/env bash
# ovnlab-topology — create the Lab 6/7 logical topology in the Northbound DB.
set -euo pipefail
if ovn-nbctl --bare --columns=name find Logical_Switch name=ls1 | grep -q ls1; then
  echo "topology already present"; exit 0
fi

# Networks
ovn-nbctl ls-add ls1
ovn-nbctl ls-add ls2
ovn-nbctl lsp-add ls1 ls1-port-a -- lsp-set-addresses ls1-port-a "aa:bb:cc:00:00:01 192.168.100.10"
ovn-nbctl lsp-add ls1 ls1-port-b -- lsp-set-addresses ls1-port-b "aa:bb:cc:00:00:02 192.168.100.20"
ovn-nbctl lsp-add ls2 ls2-port-c -- lsp-set-addresses ls2-port-c "aa:bb:cc:00:00:03 192.168.200.30"
ovn-nbctl set Logical_Switch ls2 other_config:subnet=192.168.200.0/24 \
  other_config:exclude_ips=192.168.200.1..192.168.200.99
ovn-nbctl lsp-add ls2 ls2-port-d -- lsp-set-addresses ls2-port-d "aa:bb:cc:00:00:04 dynamic"

# Router
ovn-nbctl lr-add lr1
ovn-nbctl lrp-add lr1 lr1-ls1 aa:bb:cc:00:01:01 192.168.100.1/24
ovn-nbctl lsp-add ls1 ls1-lr1 -- lsp-set-type ls1-lr1 router \
  -- lsp-set-addresses ls1-lr1 router -- lsp-set-options ls1-lr1 router-port=lr1-ls1
ovn-nbctl lrp-add lr1 lr1-ls2 aa:bb:cc:00:01:02 192.168.200.1/24
ovn-nbctl lsp-add ls2 ls2-lr1 -- lsp-set-type ls2-lr1 router \
  -- lsp-set-addresses ls2-lr1 router -- lsp-set-options ls2-lr1 router-port=lr1-ls2

# DHCP
D1=$(ovn-nbctl create DHCP_Options cidr=192.168.100.0/24)
ovn-nbctl dhcp-options-set-options "$D1" server_id=192.168.100.1 server_mac=aa:bb:cc:00:01:01 \
  router=192.168.100.1 lease_time=3600 mtu=1442
D2=$(ovn-nbctl create DHCP_Options cidr=192.168.200.0/24)
ovn-nbctl dhcp-options-set-options "$D2" server_id=192.168.200.1 server_mac=aa:bb:cc:00:01:02 \
  router=192.168.200.1 lease_time=3600 mtu=1442
ovn-nbctl lsp-set-dhcpv4-options ls1-port-a "$D1"
ovn-nbctl lsp-set-dhcpv4-options ls1-port-b "$D1"
ovn-nbctl lsp-set-dhcpv4-options ls2-port-c "$D2"
ovn-nbctl lsp-set-dhcpv4-options ls2-port-d "$D2"

# Security groups
ovn-nbctl pg-add pg_drop ls1-port-a ls1-port-b ls2-port-c ls2-port-d
ovn-nbctl acl-add pg_drop from-lport 1001 'inport == @pg_drop && ip' drop
ovn-nbctl acl-add pg_drop to-lport   1001 'outport == @pg_drop && ip' drop
ovn-nbctl pg-add pg_web   ls1-port-a ls2-port-d
ovn-nbctl pg-add pg_admin ls1-port-b
ovn-nbctl pg-add pg_db    ls2-port-c
for g in pg_web pg_admin pg_db; do
  ovn-nbctl acl-add $g from-lport 1002 "inport == @$g && ip4" allow-related
done
ovn-nbctl acl-add pg_web to-lport 1002 'outport == @pg_web && ip4 && tcp.dst == 80' allow-related
ovn-nbctl acl-add pg_web to-lport 1002 'outport == @pg_web && ip4 && ip4.src == $pg_admin_ip4 && tcp.dst == 22' allow-related
ovn-nbctl acl-add pg_web to-lport 1002 'outport == @pg_web && ip4 && icmp4' allow-related
ovn-nbctl acl-add pg_db  to-lport 1002 'outport == @pg_db && ip4 && ip4.src == $pg_web_ip4 && tcp.dst == 5432' allow-related
echo "topology created"
EOF
}

guest_unit() {
cat <<'EOF'
[Unit]
Description=OVN lab namespaces on this chassis
After=network-online.target openvswitch-switch.service ovn-controller.service
Wants=network-online.target
Requires=openvswitch-switch.service ovn-controller.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ovnlab-ns boot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
}

guest_profile() {
cat <<EOF
# Lab 7 environment
export HOST_A_IP=$HOST_A_IP
export HOST_B_IP=$HOST_B_IP
export UNDERLAY_IF=\$(ip -o route get $GW_IP 2>/dev/null | grep -oP 'dev \K\S+')
EOF
}

guest_dhclient_conf() {
cat <<'EOF'
timeout 10;
retry 5;
request subnet-mask, broadcast-address, routers, interface-mtu;
EOF
}

b64() { base64 -w0; }

user_data() {
  local h=$1 ip packages runcmd endpoints
  if [ "$h" = a ]; then
    ip=$HOST_A_IP; endpoints="a c"
    packages="[openvswitch-switch, ovn-central, ovn-host, isc-dhcp-client, netcat-openbsd, conntrack, tcpdump]"
    runcmd=$(cat <<EOF
  - [systemctl, enable, --now, openvswitch-switch, ovn-central, ovn-controller]
  - [ovn-nbctl, set-connection, "ptcp:6641:$ip", --, set, connection, ., inactivity_probe=60000]
  - [ovn-sbctl, set-connection, "ptcp:6642:$ip", --, set, connection, ., inactivity_probe=60000]
  - [ovs-vsctl, set, open, ., "external-ids:ovn-remote=unix:/var/run/ovn/ovnsb_db.sock", external-ids:ovn-encap-type=geneve, "external-ids:ovn-encap-ip=$ip"]
  - [/usr/local/sbin/ovnlab-topology]
  - [systemctl, daemon-reload]
  - [systemctl, enable, --now, ovnlab-endpoints.service]
EOF
)
  else
    ip=$HOST_B_IP; endpoints="b d"
    packages="[openvswitch-switch, ovn-host, isc-dhcp-client, netcat-openbsd, conntrack, tcpdump]"
    runcmd=$(cat <<EOF
  - [systemctl, enable, --now, openvswitch-switch, ovn-controller]
  - [ovs-vsctl, set, open, ., "external-ids:ovn-remote=tcp:$HOST_A_IP:6642", external-ids:ovn-encap-type=geneve, "external-ids:ovn-encap-ip=$ip"]
  - [systemctl, daemon-reload]
  - [systemctl, enable, --now, ovnlab-endpoints.service]
EOF
)
  fi
cat <<EOF
#cloud-config
hostname: host-$h
package_update: true
packages: $packages
write_files:
  - path: /usr/local/sbin/ovnlab-ns
    permissions: '0755'
    encoding: b64
    content: $(guest_ns_helper | b64)
  - path: /usr/local/sbin/ovnlab-topology
    permissions: '0755'
    encoding: b64
    content: $(guest_topology | b64)
  - path: /etc/systemd/system/ovnlab-endpoints.service
    encoding: b64
    content: $(guest_unit | b64)
  - path: /etc/profile.d/ovnlab.sh
    encoding: b64
    content: $(guest_profile | b64)
  - path: /etc/ovnlab/dhclient.conf
    encoding: b64
    content: $(guest_dhclient_conf | b64)
  - path: /etc/ovnlab/endpoints
    content: "$endpoints"
runcmd:
$runcmd
EOF
}

###############################################################################
# Host-side commands
###############################################################################

preflight() {
  command -v lxc >/dev/null || die "LXD not found. Install it with: sudo snap install lxd && sudo lxd init --auto"
  lxc info >/dev/null 2>&1 || die "cannot talk to LXD. Is your user in the 'lxd' group? (sudo usermod -aG lxd \$USER; newgrp lxd)"
  [ -e /dev/kvm ] || die "/dev/kvm not found: LXD VMs need hardware virtualisation (enable VT-x/AMD-V, or nested virt)"
}

ensure_network() {
  if lxc network show "$NET" >/dev/null 2>&1; then
    ok "network $NET exists"
    return
  fi
  if ip -4 route | grep -q "^$SUBNET\.0/24"; then
    die "$SUBNET.0/24 is already in use on this host; pick another with OVNLAB_SUBNET=10.78.0"
  fi
  lxc network create "$NET" ipv4.address="$GW_IP/24" ipv4.nat=true ipv6.address=none >/dev/null
  ok "created network $NET ($SUBNET.0/24, NAT to the internet)"
}

create_vm() {
  local h=$1 vm ip
  vm=$(vm_of "$h"); [ "$h" = a ] && ip=$HOST_A_IP || ip=$HOST_B_IP
  if exists "$vm"; then ok "$vm exists"; return; fi
  spinner "creating $vm (the first VM unpacks the image)" \
    lxc init "$IMAGE" "$vm" --vm --network "$NET" \
      -c limits.cpu="$CPU" -c limits.memory="$MEM" \
      -c cloud-init.user-data="$(user_data "$h")"
  lxc config device set "$vm" eth0 ipv4.address="$ip"
  spinner "starting $vm" lxc start "$vm"
  ok "started $vm (host-$h, $ip)"
}

# Runs inside a VM; prints "<phase> <percent> <label>" for the progress bar.
PROBE='
st=$(cloud-init status 2>/dev/null | sed -n "s/^status: //p")
case "$st" in
  done)  echo "done 100 provisioned"; exit ;;
  error) echo "error 0 cloud-init failed"; exit ;;
esac
# apt output in the cloud-init log: "N newly installed", then one "Get:" per
# download and one "Setting up" per package.
set -- $(awk "/ newly installed/{t=\$3; g=1; next} g&&/^Get:/{d++} g&&/^Setting up /{s++} END{print t+0, d+0, s+0}" \
         /var/log/cloud-init-output.log 2>/dev/null)
t=${1:-0} d=${2:-0} s=${3:-0}
if [ "$t" -gt 0 ]; then
  [ "$s" -gt "$t" ] && s=$t
  [ "$d" -gt "$t" ] && d=$t
  if [ "$s" -ge "$t" ]; then echo "config 85 configuring OVN"
  elif [ "$s" -gt 0 ]; then echo "install $((50 + s * 30 / t)) installing packages $s/$t"
  else echo "download $((30 + d * 20 / t)) downloading packages $d/$t"; fi
  exit
fi
if pgrep -x apt-get >/dev/null; then echo "update 20 updating package index"; exit; fi
echo "init 12 cloud-init starting"
'

probe_vm() {  # -> "<phase> <percent> <label>"
  local out
  if ! out=$(lxc exec "$1" -- sh -c "$PROBE" </dev/null 2>/dev/null) || [ -z "$out" ]; then
    case "$(lxc list "^$1\$" -c s -f csv 2>/dev/null)" in
      RUNNING) echo "boot 5 booting" ;;
      "")      echo "gone 0 VM not found" ;;
      *)       echo "boot 0 starting VM" ;;
    esac
    return
  fi
  echo "$out"
}

SPIN='|/-\'
draw() {  # <percent|-> <text>   (%T in text becomes the elapsed time; "-" draws no bar)
  local pct=$1 text=$2 width=28 fill bar cols line e key="$1 $2"
  e=$(( $(date +%s) - START ))
  text=${text//%T/$(printf '%02d:%02d' $((e / 60)) $((e % 60)))}
  TICK=$(( (${TICK:-0} + 1) % 4 ))
  if [ "$pct" = - ]; then
    line="  ${SPIN:$TICK:1} $text"
  else
    fill=$((pct * width / 100))
    bar=$(printf '%*s' "$fill" '' | tr ' ' '#')$(printf '%*s' $((width - fill)) '' | tr ' ' '.')
    line=$(printf '%s [%s] %3d%%  %s' "${SPIN:$TICK:1}" "$bar" "$pct" "$text")
  fi
  if [ -t 1 ]; then
    cols=$(tput cols 2>/dev/null || echo 120)
    printf '\r\033[K%s' "${line:0:$((cols - 1))}"
  elif [ "$key" != "${LAST_KEY:-}" ]; then
    printf '%s\n' "$line"
  fi
  LAST_KEY=$key
}

clear_line() { [ -t 1 ] && printf '\r\033[K'; return 0; }

spinner() {  # <text> <command...> — run a command in the background with a spinner
  local text=$1 log pid rc=0; shift
  log=$(mktemp)
  START=$(date +%s)
  "$@" >"$log" 2>&1 </dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do draw - "$text  %T"; sleep 0.25; done
  wait "$pid" || rc=$?
  clear_line
  if [ "$rc" -ne 0 ]; then cat "$log" >&2; rm -f "$log"; die "failed: $*"; fi
  rm -f "$log"
}

ensure_image() {
  local info fp size log mon monpid pid rc=0 prog pct
  info=$(lxc image info "$IMAGE" --vm 2>/dev/null) || { warn "cannot query $IMAGE; LXD will fetch it when creating the VMs"; return; }
  fp=$(awk '/^Fingerprint:/{print $2}' <<< "$info")
  size=$(awk '/^Size:/{print $2}' <<< "$info")
  if lxc image info "local:${fp:0:12}" >/dev/null 2>&1; then
    ok "$IMAGE VM image already cached"; return
  fi
  log=$(mktemp); mon=$(mktemp)
  START=$(date +%s)
  # LXD reports download progress only as operation events, one JSON object per line.
  lxc monitor --type=operation --format=json >"$mon" 2>/dev/null &
  monpid=$!
  lxc image copy "$IMAGE" local: --vm >"$log" 2>&1 </dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    prog=$(grep -o '"download_progress":"[^"]*"' "$mon" | tail -1 | cut -d'"' -f4 || true)
    case "$prog" in
      rootfs*) pct=$(grep -o '[0-9]*%' <<< "$prog" | tr -d % || true) ;;
      *)       pct=0 ;;
    esac
    draw "${pct:-0}" "%T  downloading $IMAGE VM image ($size): ${prog:-connecting}"
    sleep 0.5
  done
  wait "$pid" || rc=$?
  kill "$monpid" 2>/dev/null || true
  clear_line
  if [ "$rc" -ne 0 ]; then cat "$log" >&2; rm -f "$log" "$mon"; die "image download failed"; fi
  rm -f "$log" "$mon"
  ok "downloaded $IMAGE VM image ($size) in $(( $(date +%s) - START ))s"
}

provision() {
  local elapsed pa pb la lb phase_a phase_b bound=0 addrs=0 ovn=0 pct text _
  START=$(date +%s)
  while :; do
    elapsed=$(( $(date +%s) - START ))
    read -r phase_a pa la <<< "$(probe_vm "$VM_A")"
    read -r phase_b pb lb <<< "$(probe_vm "$VM_B")"
    for x in "$VM_A:$phase_a" "$VM_B:$phase_b"; do
      case "${x#*:}" in
        error) [ -t 1 ] && echo
               die "cloud-init failed on ${x%%:*} — see: lxc exec ${x%%:*} -- tail -50 /var/log/cloud-init-output.log" ;;
        gone)  [ -t 1 ] && echo
               die "${x%%:*} no longer exists — run '$SELF up' again" ;;
      esac
    done
    if [ "$phase_a" = "done" ] && [ "$phase_b" = "done" ]; then
      bound=$(on "$VM_A" ovn-sbctl --bare --columns=chassis find Port_Binding 'type=""' 2>/dev/null | grep -c . || true)
      addrs=$( { on "$VM_A" ovnlab-ns list; on "$VM_B" ovnlab-ns list; } 2>/dev/null | grep -c '/24' || true)
      ovn=$(( (bound + addrs) * 100 / 8 ))
    fi
    pct=$(( (pa * 45 + pb * 45 + ovn * 10) / 100 ))
    if [ "$phase_a" = "done" ] && [ "$phase_b" = "done" ]; then
      text="%T  OVN: $bound/4 ports bound, $addrs/4 namespaces addressed"
    else
      text="%T  host-a: $la | host-b: $lb"
    fi
    draw "$pct" "$text"
    if [ "$bound" -ge 4 ] && [ "$addrs" -ge 4 ]; then
      [ -t 1 ] && echo
      elapsed=$(( $(date +%s) - START ))
      ok "both hosts provisioned, 4 ports bound, 4 namespaces addressed by DHCP ($((elapsed/60))m$((elapsed%60))s)"
      return
    fi
    if [ "$elapsed" -gt 1200 ]; then
      [ -t 1 ] && echo
      die "still not ready after 20 minutes — check: lxc exec $VM_A -- tail -50 /var/log/cloud-init-output.log"
    fi
    if [ -t 1 ]; then
      for _ in 1 2 3 4 5 6 7 8; do sleep 0.25; draw "$pct" "$text"; done
    else
      sleep 2
    fi
  done
}

cmd_up() {
  preflight
  say "Network"
  ensure_network
  say "Image"
  ensure_image
  say "Virtual machines"
  create_vm a
  create_vm b
  say "Provisioning (installing OVN and building the topology: ~1–2 min)"
  provision
  cmd_status
  cat <<EOF

Ready. Open a shell on each host:
  lxc exec $VM_A -- bash -l        # host-a: OVN central + chassis (ns-a, ns-c)
  lxc exec $VM_B -- bash -l        # host-b: chassis (ns-b, ns-d)

Inside the VMs, \$HOST_A_IP, \$HOST_B_IP and \$UNDERLAY_IF are already set.
EOF
}

cmd_status() {
  say "Instances"
  lxc list "$PREFIX-" -c n,s,4 -f compact
  exists "$VM_A" || return 0
  say "Chassis and bindings (host-a: ovn-sbctl show)"
  on "$VM_A" ovn-sbctl show | grep -E 'hostname|ip:|Port_Binding' | sed 's/^/  /'
  for vm in "$VM_A" "$VM_B"; do
    say "Namespaces on $vm"
    on "$vm" ovnlab-ns list 2>/dev/null | sed 's/^/  /'
  done
}

cmd_shell() {
  local vm; vm=$(vm_of "${1:-a}")
  exec lxc exec "$vm" -- bash -l
}

where_is() {
  if on "$VM_A" grep -qw "$1" /etc/ovnlab/endpoints; then echo a
  elif on "$VM_B" grep -qw "$1" /etc/ovnlab/endpoints; then echo b
  else echo none; fi
}

cmd_migrate() {
  local n=${1:-} to=${2:-} from
  [[ "$n" =~ ^[abcd]$ ]] && [[ "$to" =~ ^[ab]$ ]] || die "usage: $SELF migrate <a|b|c|d> <a|b>   e.g. '$SELF migrate b a' moves ns-b to host-a"
  from=$(where_is "$n")
  if [ "$from" = "$to" ]; then ok "ns-$n is already on host-$to"; return; fi
  say "Moving ns-$n: host-$from -> host-$to"
  if [ "$from" != none ]; then on "$(vm_of "$from")" ovnlab-ns unplug "$n"; ok "unplugged from host-$from"; fi
  on "$(vm_of "$to")" ovnlab-ns plug "$n"
  ok "plugged into host-$to"
  sleep 5
  on "$VM_A" ovn-sbctl show | grep -E 'hostname|Port_Binding' | sed 's/^/  /'
  on "$(vm_of "$to")" ovnlab-ns list | grep "ns-$n" | sed 's/^/  /'
}

cmd_check() {
  local pass=0 fail=0 ip_d
  ip_d=$(on "$VM_A" ovn-nbctl get Logical_Switch_Port ls2-port-d dynamic_addresses | tr -d '"' | awk '{print $2}')
  probe() {  # <expect ok|blocked> <ns> <dst> <port|icmp> <label>
    local expect=$1 n=$2 dst=$3 port=$4 label=$5 vm res
    vm=$(vm_of "$(where_is "$n")")
    if [ "$port" = icmp ]; then
      on "$vm" ip netns exec "ns-$n" ping -c1 -W2 "$dst" >/dev/null 2>&1 && res=ok || res=blocked
    else
      on "$vm" ip netns exec "ns-$n" nc -z -w2 "$dst" "$port" >/dev/null 2>&1 && res=ok || res=blocked
    fi
    if [ "$res" = "$expect" ]; then pass=$((pass+1)); ok "$label: $res"
    else fail=$((fail+1)); warn "$label: expected $expect, got $res"; fi
  }
  say "Connectivity and security groups"
  probe ok      b 192.168.100.10 icmp "ns-b -> ns-a  icmp   cross-host, same switch"
  probe ok      a "$ip_d"        icmp "ns-a -> ns-d  icmp   cross-host, routed"
  probe ok      b 192.168.100.10 22   "ns-b -> ns-a  :22    admin -> web ssh"
  probe blocked c 192.168.100.10 22   "ns-c -> ns-a  :22    not an admin"
  probe ok      c 192.168.100.10 80   "ns-c -> ns-a  :80    http from anyone"
  probe blocked b 192.168.100.10 443  "ns-b -> ns-a  :443   default deny"
  probe ok      a 192.168.200.30 5432 "ns-a -> ns-c  :5432  web -> db"
  probe ok      d 192.168.200.30 5432 "ns-d -> ns-c  :5432  web #2 -> db (remote group)"
  probe blocked b 192.168.200.30 5432 "ns-b -> ns-c  :5432  not a web server"
  probe ok      b "$ip_d"        80   "ns-b -> ns-d  :80    http from anyone"
  say "Result: $pass passed, $fail failed"
  [ "$fail" -eq 0 ]
}

cmd_down() {
  preflight
  local vm
  for vm in "$VM_A" "$VM_B"; do
    if exists "$vm"; then lxc delete -f "$vm"; ok "deleted $vm"; fi
  done
  if lxc network show "$NET" >/dev/null 2>&1; then
    if lxc network show "$NET" | grep -q '^used_by: \[\]'; then
      lxc network delete "$NET"; ok "deleted network $NET"
    else
      warn "network $NET is still used by other instances; left in place"
    fi
  fi
}

usage() {
cat <<EOF
Usage: $SELF <command>

  up                    create both VMs and the full Lab 7 topology (default)
  status                show chassis, port bindings and namespace addresses
  shell <a|b>           open a root shell on host-a or host-b
  migrate <ns> <a|b>    move a namespace to the other host, e.g. 'migrate b a'
  check                 run the connectivity and security-group checks
  down                  delete the VMs and the network
EOF
}

main() {
  local cmd=${1:-up}
  shift || true
  case "$cmd" in
    up)             cmd_up ;;
    status)         cmd_status ;;
    shell)          cmd_shell "$@" ;;
    migrate)        cmd_migrate "$@" ;;
    check)          cmd_check ;;
    down)           cmd_down ;;
    -h|--help|help) usage ;;
    *)              usage; exit 1 ;;
  esac
}

main "$@"
