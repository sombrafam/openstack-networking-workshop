# Lab 7 — Multi-Node OVN: One Topology, Two Chassis

| | |
|---|---|
| **Tier** | 3 – OVN |
| **Duration** | ~1 hour (presentation + guided walkthrough) |
| **Prerequisites** | Labs 1–6 completed; a Linux machine with LXD and KVM, ~5 GB of free RAM |
| **Builds on** | Lab 6 — OVN Routers, DHCP & Security Groups |
| **Scope** | The Lab 6 topology, split across two chassis: built by a script, explored live |

---

## 1. Objective

At the end of Lab 6 you had something Neutron could have built: two networks,
a router, DHCP, and security groups. But it all ran on **one chassis**. The
encapsulation IP was `127.0.0.1`, no tunnel was ever built, and "distributed"
was a promise you could not test.

This lab spreads that **same topology** across two hosts. Building two
hypervisors by hand takes longer than a session, so a script creates them for
you: two LXD VMs, `host-a` and `host-b`, with OVN installed, the Lab 6 logical
topology loaded, and half of the workloads running on each host. **Not one
row of the Northbound DB differs from Lab 6.**

The session is a **guided, live walkthrough** of that environment. We trace
packets and break things together.

By the end of this lab you will be able to:

**Part A — Tour of a multi-node deployment**

- Identify what runs on a control node and what runs on a chassis.
- Show how a chassis finds the Southbound DB and registers itself.
- Explain how OVN built the Geneve tunnel mesh with no manual configuration,
  and break it on purpose.

**Part B — Moving workloads**

- Live-migrate a namespace between chassis under traffic, and watch its
  `Port_Binding` move.
- Show that the logical topology, DHCP, and security groups didn't change.

**Part C — Following packets across hosts**

- Decode a Geneve header and map its VNI and option to Southbound tunnel keys.
- Show that routing happens on the **source** chassis.
- Explain where the 1442-byte MTU from Lab 6 comes from, and watch it matter.
- Show which chassis runs each piece: DHCP, `from-lport` ACLs, `to-lport` ACLs.

---

## 2. Background & Concepts

### 2.1 Central and chassis roles

Until now one host did everything. With two hosts, the roles split:

| Component | host-a | host-b | In OpenStack |
|-----------|--------|--------|--------------|
| `ovn-central` (NB DB, `ovn-northd`, SB DB) | ✅ | — | control nodes (a 3-member Raft cluster) |
| `ovn-host` (`ovn-controller`) | ✅ | ✅ | every compute node, plus gateway nodes |
| `openvswitch-switch` (`br-int`) | ✅ | ✅ | every compute node |

host-a is both the control plane and a chassis. host-b is a pure chassis: it
never sees the Northbound DB, only the Southbound DB.

### 2.2 Opening the control plane

In Labs 5 and 6, every OVN client talked over **Unix sockets**
(`/var/run/ovn/ovnsb_db.sock`). host-b can't reach a file on host-a, so the
databases must also listen on **TCP**:

```bash
ovn-nbctl set-connection ptcp:6641:<host-a-ip>
ovn-sbctl set-connection ptcp:6642:<host-a-ip>
```

`set-connection` writes a row in each database's `Connection` table, and
`ovsdb-server` reads its listeners from that table. Because the setting lives
in the database itself, it survives restarts and reboots.

| Port | Database | Who connects |
|------|----------|--------------|
| 6641 | Northbound | `ovn-northd`, the CMS (Neutron), you with `ovn-nbctl --db` |
| 6642 | Southbound | `ovn-northd`, **every `ovn-controller`** |

Each chassis is then told where to find the Southbound DB and how to reach it
over the overlay, all through `external-ids` on its local OVS:

| `external-ids` key | Meaning | Lab 6 value on host-a | Lab 7 value on host-a |
|---|---|---|---|
| `ovn-remote` | Southbound DB location | `unix:/var/run/ovn/ovnsb_db.sock` | unchanged — host-a is local |
| `ovn-encap-type` | tunnel protocol | `geneve` | `geneve` |
| `ovn-encap-ip` | **this chassis's tunnel endpoint** | `127.0.0.1` | host-a's underlay IP |

`ovn-encap-ip` is the address other chassis use as `remote_ip`. While host-a
said "reach me at `127.0.0.1`", that was harmless because no one else was
listening. With two chassis, it would point host-b's tunnel at **host-b
itself**.

> **Production note:** the charmed deployment you saw in class listens on
> `ssl:…:6642` with certificates from Vault, not `ptcp`. Plain TCP is fine for
> a lab, but never for a real cloud: anyone who can write to the Southbound DB
> controls every chassis.

### 2.3 Chassis registration and the automatic tunnel mesh

When `ovn-controller` starts on a chassis, it:

1. **Creates `br-int`** if it doesn't exist (with `fail_mode: secure`). You
   don't create it on host-b.
2. **Registers** a row in the Southbound `Chassis` table (plus an `Encap` row
   with its `ovn-encap-ip`).
3. **Watches** the `Chassis` table. For every *other* chassis it creates a
   Geneve port on `br-int` named `ovn-<chassis-id-prefix>-0`, with
   `remote_ip` set to that chassis's encap IP.

```
  Lab 4 (by hand)                          Lab 7 (OVN)
  ───────────────                          ───────────
  ovs-vsctl add-port br-int vxlan0 \       ovn-controller on each host:
    type=vxlan options:remote_ip=<peer> \    Port ovn-<peer>-0
    options:key=100                            type: geneve
                                               options: {key=flow, remote_ip=<peer>}
  one fixed VNI for the whole bridge       VNI chosen per packet ("key=flow")
  you add one port per peer                OVN adds one port per peer, automatically
```

`key=flow` answers a question from Lab 4: the VNI isn't fixed on the port; each
OpenFlow rule that outputs to the tunnel sets it (`set_field:…->tun_id`). With
N chassis OVN builds a full mesh of N×(N−1)/2 tunnels, so 20 hypervisors means
190 tunnels, and nobody types any of them.

### 2.4 Port binding *is* location

The Northbound DB says **what** exists: `ls1-port-b` is on `ls1` with MAC
`aa:bb:cc:00:00:02` and IP `192.168.100.20`. It says nothing about **where**.

Location lives in the Southbound `Port_Binding.chassis` column, and the only
thing that sets it is an `ovn-controller` finding an interface whose
`external-ids:iface-id` names that logical port:

```
  host-a: veth-b-ovs  iface-id=ls1-port-b   ──►  Port_Binding ls1-port-b  chassis=A
                     (deleted)
  host-b: veth-b-ovs  iface-id=ls1-port-b   ──►  Port_Binding ls1-port-b  chassis=B
```

Moving a workload is therefore just **unplugging on one host and plugging in
on another with the same `iface-id`**. The MAC, IP, DHCP options, port groups,
and ACLs are all attached to the logical port, so they move with it for free.
This is what Nova live migration does: Neutron updates the port's
`binding:host_id`, the TAP device appears on the new compute node with the same
`iface-id`, and `ovn-controller` there claims the binding.

### 2.5 What Geneve carries for OVN

In Lab 4, VXLAN carried one thing: a 24-bit VNI that identified the whole
segment. OVN needs more. When a packet arrives on the remote chassis, that
chassis must know which **logical datapath** it belongs to, which **logical
port** it came from (for ACLs and `inport` matches), and which logical port it
is **going to**. Geneve's extensible options make room for that:

```
 ┌──────────────┬────────────┬──────────────────┬──────────────────────────────────┬──────────────────┐
 │  outer IPv4  │ outer UDP  │  Geneve header   │ OVN option                       │ inner Ethernet   │
 │ src/dst =    │ dst 6081   │ VNI = logical    │ class 0x0102, type 0x80          │ frame, exactly   │
 │ encap IPs    │            │ datapath key     │ [ingress port | egress port] keys│ as the namespace │
 │ 20 B         │ 8 B        │ 8 B              │ 8 B                              │ sent it (14 B +) │
 └──────────────┴────────────┴──────────────────┴──────────────────────────────────┴──────────────────┘
       │                               │                      │
       ▼                               ▼                      ▼
   underlay routing          Datapath_Binding         Port_Binding.tunnel_key
                             .tunnel_key              (15-bit ingress, 16-bit egress)
```

| On the wire | OpenFlow field (Lab 5) | Southbound source |
|---|---|---|
| VNI | `metadata` | `Datapath_Binding.tunnel_key` |
| option: ingress port | `reg14` | `Port_Binding.tunnel_key` of the `inport` |
| option: egress port | `reg15` | `Port_Binding.tunnel_key` of the `outport` |

These are the same three encodings you learned in Lab 5, now serialized into a
packet header so they survive the trip between hosts.

### 2.6 Which chassis runs which stage

OVN's pipeline is split between the two ends of a tunnel:

```
  SOURCE chassis (where the packet enters br-int)            DESTINATION chassis
  ─────────────────────────────────────────────────          ───────────────────
  ls1 ingress  ── from-lport ACLs, DHCP, ARP responder
     │ (routed?)
  lr1 ingress + egress  ── TTL--, MAC rewrite, ARP resolve
     │
  ls2 ingress  ── L2 lookup decides the outport
     │
     └─── outport is remote ──► Geneve (VNI=ls2, egress=port) ──► ls2 egress
                                                                 ── to-lport ACLs
                                                                 ── deliver to veth
```

Consequences you'll verify:

- **Routing happens on the source chassis.** The router has no home. A packet
  from host-a to host-b is routed on host-a, then tunnelled with the
  *destination* switch's VNI.
- **Two workloads on the same chassis never touch the tunnel**, even across a
  router.
- **`from-lport` ACLs run at the source; `to-lport` ACLs at the destination.**
  A packet dropped by a `to-lport` ACL still crosses the tunnel first.
- **Conntrack entries exist on both chassis**, one in each port's zone.
- **Answers OVN generates itself** (DHCP OFFER/ACK, ARP replies, ICMP replies
  from the router) are produced on the chassis where the request entered.

### 2.7 Overhead and MTU

Lab 6 pushed `mtu=1442` over DHCP. Here is where that number comes from, for
an IPv4 underlay with a 1500-byte MTU:

```
  outer IPv4 20  +  UDP 8  +  Geneve 8  +  OVN option 8  +  inner Ethernet 14  =  58 bytes
  1500 − 58 = 1442  ← largest inner IP packet that fits in one underlay frame
```

A namespace that believes its MTU is 1500 will send packets the underlay can't
carry once they're encapsulated. On a single chassis that never mattered,
because nothing was encapsulated.

### 2.8 The Neutron mapping

| What you'll do | OpenStack equivalent |
|---|---|
| host-a with `ovn-central` | control nodes running the `ovn-central` charm |
| host-b with `ovn-host` only | a compute node (`nova-compute` + `ovn-chassis`) |
| `set-connection ptcp:6642:…` | `ovn-central` listening on `ssl:…:6642` |
| `ovn-remote` / `ovn-encap-ip` | set by the `ovn-chassis` charm on every compute node |
| Geneve port `ovn-<id>-0` | created by `ovn-controller`, never by Neutron |
| Rebinding `ls1-port-b` on host-b | `openstack server migrate --live-migration` |
| `Port_Binding.chassis` | the port's `binding:host_id` |
| DHCP answered on host-b | why ML2/OVN needs no DHCP agent on network nodes |
| `mtu=1442` | network MTU = underlay MTU − 58 (`global_physnet_mtu`) |

---

## 3. Architecture Diagram

**For comparison — the end state of Lab 6, on one host:**

```
                        ┌────────────────── lr1 ──────────────────┐
                        │  lr1-ls1                      lr1-ls2   │
                        │  192.168.100.1          192.168.200.1   │
                        └─────┬───────────────────────────┬───────┘
 ┌───── ls1  192.168.100.0/24 ┴──────┐   ┌──── ls2  192.168.200.0/24 ┴─────┐
 │   ls1-port-a       ls1-port-b     │   │   ls2-port-c       ls2-port-d   │
 └───────┬────────────────┬──────────┘   └───────┬────────────────┬────────┘
    ┌────▼─────┐     ┌────▼─────┐           ┌────▼─────┐     ┌────▼─────┐
    │   ns-a   │     │   ns-b   │           │   ns-c   │     │   ns-d   │
    │   web    │     │  admin   │           │    db    │     │  web #2  │
    └──────────┘     └──────────┘           └──────────┘     └──────────┘

   Everything on one br-int, on host-a.  ovn-encap-ip = 127.0.0.1.  No tunnels.
   Port groups: pg_drop {a,b,c,d}   pg_web {a,d}   pg_admin {b}   pg_db {c}
```

**What the script builds — the control plane:**

```
     host-a (VM ovnlab-a) — 10.77.0.11           host-b (VM ovnlab-b) — 10.77.0.12
 ┌──────────────────────────────────────┐   ┌──────────────────────────────────┐
 │  NB DB  ──►  ovn-northd  ──►  SB DB  │   │                                  │
 │  :6641                       :6642 ◄─┼───┼──────── ovn-controller           │
 │                               ▲      │TCP│               │                  │
 │            unix socket        │      │   │               ▼                  │
 │            ovn-controller ────┘      │   │           br-int (auto)          │
 │                  │                   │   │                                  │
 │                  ▼                   │   │                                  │
 │                br-int                │   │                                  │
 └──────────────────────────────────────┘   └──────────────────────────────────┘
```

**What the script builds — the data plane:**

```
     host-a (VM ovnlab-a) — 10.77.0.11           host-b (VM ovnlab-b) — 10.77.0.12
 ┌──────────────────────────────────────┐   ┌──────────────────────────────────────┐
 │  ┌──────────┐        ┌──────────┐    │   │  ┌──────────┐        ┌──────────┐    │
 │  │   ns-a   │        │   ns-c   │    │   │  │   ns-b   │        │   ns-d   │    │
 │  │ web  .10 │        │ db   .30 │    │   │  │admin .20 │        │web#2 .100│    │
 │  └────┬─────┘        └────┬─────┘    │   │  └────┬─────┘        └────┬─────┘    │
 │   veth-a-ovs          veth-c-ovs     │   │   veth-b-ovs          veth-d-ovs     │
 │  ┌────┴───────────────────┴───────┐  │   │  ┌────┴───────────────────┴───────┐  │
 │  │             br-int             │  │   │  │             br-int             │  │
 │  │                    ovn-<B>-0 ──┼──┼───┼──┼── ovn-<A>-0                    │  │
 │  └────────────────────────────────┘  │   │  └────────────────────────────────┘  │
 └──────────────────────────────────────┘   └──────────────────────────────────────┘
                     Geneve over the underlay: UDP 6081, A ⇄ B
```

**The logical view is identical to Lab 6** — not one Northbound row changes:

```
                         lr1
           192.168.100.1  │  192.168.200.1
               ┌──────────┴──────────┐
              ls1                   ls2
           ┌───┴───┐             ┌───┴───┐
         ns-a     ns-b         ns-c     ns-d
        (host-a) (host-b)     (host-a) (host-b)
```

### Addressing

| Namespace | Role | MAC | Logical port | IP | Lab 6 host | Lab 7 host |
|-----------|------|-----|--------------|----|------------|------------|
| `ns-a` | web | `aa:bb:cc:00:00:01` | `ls1-port-a` | 192.168.100.10 | A | **A** |
| `ns-b` | admin | `aa:bb:cc:00:00:02` | `ls1-port-b` | 192.168.100.20 | A | **B** |
| `ns-c` | db | `aa:bb:cc:00:00:03` | `ls2-port-c` | 192.168.200.30 | A | **A** |
| `ns-d` | web #2 | `aa:bb:cc:00:00:04` | `ls2-port-d` | dynamic (OVN IPAM) | A | **B** |

| Host | LXD VM | Underlay IP | Packages | Role |
|------|--------|-------------|----------|------|
| host-a | `ovnlab-a` | 10.77.0.11 | `ovn-central`, `ovn-host` | control plane + chassis |
| host-b | `ovnlab-b` | 10.77.0.12 | `ovn-host` | chassis |

The underlay is the LXD bridge `ovnlab0` (`10.77.0.0/24`), standing in for
the physical network between hypervisors.

---

## 4. Setting Up the Environment

### 4.1 One command

On your laptop (not inside a VM), run:

```bash
curl -fsSL https://raw.githubusercontent.com/canonical/openstack-networking-workshop/main/labs/lab07-multi-node-ovn/env/ovnlab.sh | bash
```

or, from a checkout of this repository:

```bash
./labs/lab07-multi-node-ovn/env/ovnlab.sh up
```

The first run downloads the Ubuntu VM image (~600 MB) and the OVN packages,
which takes about 2–5 minutes depending on your connection. The image is kept 
in LXD's local store, so later runs skip the download. Running it again is
safe; it only creates what's missing.

**Requirements:** LXD (`sudo snap install lxd && sudo lxd init --auto`), your
user in the `lxd` group, and `/dev/kvm`. The two hosts are real **VMs**, not
containers, because each one needs its own kernel: its own OVS datapath, its
own conntrack table, and its own Geneve device.

When it finishes you'll see both chassis, their port bindings, and the
addresses each namespace got from DHCP.

### 4.2 What the script built

Everything the script does is something you did by hand in Labs 3–6, plus the
few multi-node settings from §2. Read `env/ovnlab.sh` to see each command.

Inside the VMs you'll find:

| Path | Purpose |
|------|---------|
| `/usr/local/sbin/ovnlab-topology` | the Lab 6 Northbound commands, run once on host-a |
| `/usr/local/sbin/ovnlab-ns` | `plug`, `unplug`, `list` namespaces on this chassis |
| `/etc/ovnlab/endpoints` | which namespaces live on this chassis |
| `ovnlab-endpoints.service` | re-plugs those namespaces at boot (VMs survive a restart) |
| `/etc/profile.d/ovnlab.sh` | sets `$HOST_A_IP`, `$HOST_B_IP`, `$UNDERLAY_IF` |

Listeners are already running for the security-group tests: `ns-a` on TCP 22,
80 and 443, `ns-c` on 5432, and `ns-d` on 80.

### 4.3 Working with the environment

Open one terminal per host. You are `root` inside the VMs, so `sudo` is
optional:

```bash
lxc exec ovnlab-a -- bash -l          # host-a: OVN central + chassis (ns-a, ns-c)
lxc exec ovnlab-b -- bash -l          # host-b: chassis (ns-b, ns-d)
```

From the laptop, the same script also drives the environment:

| Command | What it does |
|---------|--------------|
| `ovnlab.sh status` | chassis, bindings and namespace addresses |
| `ovnlab.sh shell a` / `shell b` | root shell on host-a / host-b |
| `ovnlab.sh migrate <ns> <a\|b>` | move a namespace to a host (`migrate b a` moves `ns-b` to host-a) |
| `ovnlab.sh check` | run the connectivity and security-group checks (10 probes) |
| `ovnlab.sh down` | delete both VMs and the bridge |

Run `ovnlab.sh check` now. Every line should be ✓.

---

## 5. Walkthrough — Part A: Tour of a Multi-Node Deployment

Each step names the host to run on. Questions are discussion points for the
session.

### Step 1 — Who Runs What

On **both hosts**:

```bash
hostname
systemctl is-active ovn-northd ovn-ovsdb-server-nb ovn-ovsdb-server-sb ovn-controller
ps -eo args | grep -E '^(ovn|ovsdb)' | cut -c1-90
ls /var/run/ovn/
```

On **host-b**:

```bash
ovs-vsctl get bridge br-int fail_mode
ovs-vsctl get bridge br-int external-ids
```

**Observe:**
- host-a runs `ovn-northd`, two OVN `ovsdb-server`s (`ovnnb_db.db` and
  `ovnsb_db.db`), and `ovn-controller`. host-b runs only `ovn-controller`,
  plus OVS's own `ovsdb-server`.
- host-b has no `ovnnb_db.sock` or `ovnsb_db.sock`.
- The script never created `br-int` on host-b, yet it exists with
  `fail_mode: secure`.
- `br-int`'s `external-ids` list `ct-zone-<port>=N` entries: the per-port
  conntrack zones from Lab 6, chosen by each chassis for its own ports.


**Questions:**
- Who created `br-int` on host-b?
- Why does host-b never need the Northbound DB?
- `ls1-port-b` has a conntrack zone on host-b. Does host-a also have one for
  it? Why not?

### Step 2 — How a Chassis Finds the Control Plane

On **host-a**:

```bash
ss -ltn | grep -E ':664[12]'
ovn-nbctl get-connection
ovn-sbctl get-connection
ovn-sbctl list Connection
ovs-vsctl get open . external-ids
```

On **host-b**:

```bash
ovs-vsctl get open . external-ids
ss -tn | grep 6642
```

**Observe:**
- host-a listens on `10.77.0.11:6641` and `:6642`. That setting is a row in
  the database's own `Connection` table, not a config file.
- host-a's `ovn-remote` is still the Unix socket. host-b's is
  `tcp:10.77.0.11:6642`, with an established TCP session.
- Each host's `ovn-encap-ip` is its own underlay address.

**Questions:**
- Why does only host-b need the TCP endpoint?
- If you rebooted host-a, why would the listeners come back without anyone
  re-running `set-connection`?
- What would a production deployment use instead of `ptcp`, and why?

### Step 3 — The Tunnel Mesh, and How to Break It

On **both hosts**:

```bash
ovs-vsctl show
```

On **host-a**:

```bash
ovn-sbctl list Chassis | grep -E '^(name|hostname|encaps)'
ovn-sbctl list Encap
```

**Observe:**
- Each `br-int` has one `ovn-<id>-0` port, `type: geneve`, with `remote_ip` set
  to the **other** host and `key=flow`.
- `<id>` is the start of the peer's chassis name (its OVS `system-id`).

**Break it on purpose.** Lab 6 left host-a's encap IP at `127.0.0.1`. Here's
what that would have done. On **host-a**:

```bash
ovs-vsctl set open . external-ids:ovn-encap-ip=127.0.0.1
```

On **host-b**:

```bash
ovs-vsctl --columns=name,options find interface type=geneve
ip netns exec ns-b ping -c2 -W1 192.168.100.10
```

Then repair it on **host-a**, and run the same two commands on host-b again:

```bash
ovs-vsctl set open . external-ids:ovn-encap-ip=$HOST_A_IP
```

**Observe:** host-b's tunnel follows within seconds, first to
`remote_ip="127.0.0.1"` (pointing at itself), so `ns-b` → `ns-a` fails, then
back to `10.77.0.11`, and the ping works again.

**Questions:**
- In Lab 4 you created `vxlan0` on both ends by hand. Who created these ports,
  and from which table did it read the peer's address?
- `key=flow` means the port has no fixed VNI. What sets the VNI on each packet?
  (You'll see it in Step 6.)
- Which daemon on host-b noticed host-a's change, and through which database?
- With 20 hypervisors, how many tunnel ports does each host have? How many in
  total?

---

## 6. Walkthrough — Part B: Moving Workloads

### Step 4 — Live-Migrate `ns-a`

You'll move the web server `ns-a` from host-a to host-b while a client keeps
talking to it.

Take a snapshot of everything that shouldn't change. On **host-a**:

```bash
{ ovn-nbctl show
  for g in pg_drop pg_web pg_admin pg_db; do ovn-nbctl acl-list $g; done
  ovn-nbctl list DHCP_Options; } > ~/nb-before.txt
```

Keep this running in one host-a terminal:

```bash
watch -n1 "ovn-sbctl show | grep -E 'hostname|Port_Binding'; echo; ovn-nbctl lsp-get-up ls1-port-a"
```

In a second host-a terminal, ping `ns-a` from `ns-c`. `ns-c` stays on host-a
for the whole step:

```bash
ip netns exec ns-c ping -O 192.168.100.10
```

Now move `ns-a` to host-b by hand: unplug it from host-a, then plug it into
host-b. This is exactly what `ovnlab.sh migrate a b` does for you, one command
at a time.

**Unplug** from **host-a** (in a third terminal):

```bash
# Stop the processes in the namespace (dhclient, the nc listeners), then delete it
ip netns pids ns-a | xargs -r kill
ip netns delete ns-a

# Remove the OVS end of the veth. This is the moment ovn-controller on
# host-a releases the Port_Binding for ls1-port-a.
ovs-vsctl --if-exists del-port br-int veth-a-ovs
ip link del veth-a-ovs 2>/dev/null || true
rm -f /run/dhclient-ns-a.pid

# Stop host-a from re-plugging ns-a at boot
sed -i 's/\ba\b//' /etc/ovnlab/endpoints
```

**Plug** into **host-b**:

```bash
# A fresh namespace and veth pair, with the same MAC as before
ip netns add ns-a
ip netns exec ns-a ip link set lo up
ip link add veth-a type veth peer name veth-a-ovs
ip link set veth-a netns ns-a
ip netns exec ns-a ip link set veth-a address aa:bb:cc:00:00:01
ip netns exec ns-a ip link set veth-a up

# Attach it to br-int with the same iface-id. This is the moment
# ovn-controller on host-b claims ls1-port-a.
ovs-vsctl add-port br-int veth-a-ovs \
  -- set interface veth-a-ovs external-ids:iface-id=ls1-port-a
ip link set veth-a-ovs up

# Get the address from OVN's DHCP, and restart the web server's listeners
ip netns exec ns-a dhclient -nw -cf /etc/ovnlab/dhclient.conf \
  -pf /run/dhclient-ns-a.pid -lf /var/lib/dhcp/dhclient-ns-a.leases veth-a
for p in 22 80 443; do
  ip netns exec ns-a setsid nc -lk $p </dev/null >/dev/null 2>&1 &
done

# Make host-b re-plug ns-a at boot
echo "$(cat /etc/ovnlab/endpoints) a" > /etc/ovnlab/endpoints
```

**Observe:**
- In the `watch`, `Port_Binding ls1-port-a` disappears from host-a,
  `lsp-get-up` briefly says `down`, then the binding appears under host-b and
  the port is `up` again.
- The ping misses one or two replies (`no answer yet`), then carries on. The
  replies now take longer, because they cross the tunnel.

On **host-b**:

```bash
ip netns exec ns-a ip -br addr show veth-a
```

On **host-a**:

```bash
{ ovn-nbctl show
  for g in pg_drop pg_web pg_admin pg_db; do ovn-nbctl acl-list $g; done
  ovn-nbctl list DHCP_Options; } | diff ~/nb-before.txt - && echo "NB UNCHANGED"
```

`ns-a` got the same IP from DHCP on its new host, and the NB DB is
unchanged.

That's the whole migration: delete the namespace and `veth-a-ovs` on the old
host, then create a new one on the new host with the same MAC and
`iface-id=ls1-port-a`. Nothing else. Compare with
`sed -n '/^teardown()/,/^unplug()/p' /usr/local/sbin/ovnlab-ns`, which the
`ovnlab.sh migrate` command runs.

Move it back with `ovnlab.sh migrate a a` from the laptop (or repeat the
unplug on host-b and the plug on host-a), and watch the ping again.

**Questions:**
- Which `ovn-controller` claimed the port on the new host, and how did it know
  it was allowed to?
- `ns-a` kept its IP. From which NB column did OVN take it?
- The `ns-c` → `ns-a` TTL stayed at 63 on both hosts. Why didn't moving to
  another host add a hop?
- What would happen if *both* hosts had an interface with
  `iface-id=ls1-port-a` at the same time? (Try it, and watch
  `/var/log/ovn/ovn-controller.log` on both hosts.)
- Map this to a Nova live migration: what does Nova do, what does Neutron do,
  and what does `ovn-controller` do?

---

## 7. Walkthrough — Part C: Following Packets Across Hosts

### Step 5 — Read the Geneve Header

First, collect the keys you expect to see. On **host-a**:

```bash
for d in ls1 ls2 lr1; do
  echo "$d: $(ovn-sbctl --bare --columns=tunnel_key find Datapath_Binding external_ids:name=$d)"
done
ovn-sbctl --columns=logical_port,tunnel_key list Port_Binding
```

Start a capture on **host-a**'s underlay:

```bash
tcpdump -nvvi $UNDERLAY_IF udp port 6081
```

On **host-b**, ping `ns-a` from `ns-b`:

```bash
ip netns exec ns-b ping -c2 192.168.100.30
```

You'll see packets like:

```
10.77.0.12.31616 > 10.77.0.11.6081: Geneve, Flags [C], vni 0x1,
    options [class Open Virtual Networking (OVN) (0x102) type 0x80(C) len 8 data 00020001]
  IP 192.168.100.20 > 192.168.100.10: ICMP echo request, id 3749, seq 1, length 64
```

Decode it:

| Field | Value | Meaning |
|---|---|---|
| outer IPs | host-b → host-a | the two `ovn-encap-ip`s |
| `vni 0x1` | 1 | `ls1`'s `Datapath_Binding.tunnel_key` |
| `data 0002 0001` | ingress `0x0002`, egress `0x0001` | `ls1-port-b` → `ls1-port-a` |

Now find the same thing from inside OVS on **host-b**:

```bash
ovs-appctl ofproto/trace br-int \
  in_port=veth-b-ovs,icmp,icmp_type=8,dl_src=aa:bb:cc:00:00:02,dl_dst=aa:bb:cc:00:00:01,nw_src=192.168.100.20,nw_dst=192.168.100.10,nw_ttl=64 \
  | grep -E 'tun_id|tun_metadata|Datapath actions'
```

The last `Datapath actions:` line shows the complete encapsulation instruction:
`set(tunnel(tun_id=0x1,dst=<host-a>,…,geneve({class=0x102,type=0x80,len=4,0x20001})…))`.

**Questions:**
- Map each part of the `Datapath actions` line back to a field in the
  captured packet.
- In Lab 5 you learned `metadata`, `reg14` and `reg15`. Which of them became
  the VNI, and which became the Geneve option?
- `tcpdump` reports `bad udp cksum` on the outer header, yet the ping works.
  Are the packets broken? (Hint: where does `tcpdump` capture relative to
  checksum offload on the virtio NIC?)
- VXLAN in Lab 4 had only a VNI. What would OVN lose if it could carry only
  the datapath, and not the ports?
- Leave the capture running for a while without pinging. You may see packets
  with an egress key of `0x8000` or higher. What kind of destination is that?

### Step 6 — Where Does Routing Happen?

Keep the capture running on **host-a**. On **host-a**, ping `ns-d` (host-b)
from `ns-a`, which crosses `lr1`:

```bash
ip netns exec ns-a ping -c2 192.168.200.100
```

**Verify in the capture:**
- The **request** (`192.168.100.10 → 192.168.200.100`) carries `ls2`'s VNI, not
  `ls1`'s. Its ingress key is `ls2-lr1`'s, and its egress key is
  `ls2-port-d`'s.
- The **reply** carries `ls1`'s VNI, with ingress `ls1-lr1` and egress
  `ls1-port-a`.

Now capture on **host-b**'s underlay instead, and ping between two
namespaces that are both on host-b but on **different** networks:

```bash
tcpdump -ni $UNDERLAY_IF udp port 6081                # on host-b
ip netns exec ns-b ping -c3 192.168.200.100           # on host-b, in another terminal
```

**Verify:**
- The ping works, with `ttl=63` (it was routed).
- **No** Geneve packets for it appear on the underlay. (A stray IPv6 router
  solicitation from another namespace doesn't count.)

**Questions:**
- The request was already inside `ls2` when it left host-a. Which chassis ran
  `lr1`? Which chassis ran it for the reply?
- `ns-b` → `ns-d` was routed without touching the tunnel. Where is `lr1`?
- Compare with Lab 1–2 style routing, where a router is a namespace on one
  host. How many hops through the underlay would `ns-b` → `ns-d` take if
  `lr1` were a namespace on host-a?
- This is what Neutron calls **DVR** (distributed virtual routing). With
  ML2/OVN, which east-west traffic ever needs a network node?

### Step 7 — The MTU, For Real This Time

On **host-b**, find the largest ping that fits:

```bash
ip link show $UNDERLAY_IF | grep -o 'mtu [0-9]*'
ip netns exec ns-b ping -c2 -M do -s 1414 192.168.100.10
ip netns exec ns-b ping -c1 -M do -s 1415 192.168.100.10
```

`-M do` sets Don't Fragment, and `-s` is the ICMP payload size: 1414 + 8 (ICMP)
+ 20 (IP) = 1442.

Now pretend DHCP never told the namespaces about the overlay. Set both ends to
1500 and send a full-size packet:

```bash
ip netns exec ns-b ip link set veth-b mtu 1500                  # host-b
ip netns exec ns-a ip link set veth-a mtu 1500                  # host-a
ip netns exec ns-b ping -c3 -M do -s 1472 192.168.100.10        # host-b
```

**Verify:**
- 1414 works; 1415 fails locally with `message too long, mtu=1442`.
- At MTU 1500, the 1472-byte ping (a 1500-byte IP packet) fails with
  `Frag needed and DF set (mtu = 1442)`.

Restore the MTU DHCP gave you:

```bash
ip netns exec ns-b ip link set veth-b mtu 1442                  # host-b
ip netns exec ns-a ip link set veth-a mtu 1442                  # host-a
```

**Questions:**
- Add up the 58 bytes using the capture from Step 6. (The captured outer IP
  `length` was 142 for an 84-byte inner IP packet.)
- The "Frag needed" message claims to come from `192.168.100.10`. Did `ns-a`
  send it? Who did, and on which host?
- Why did this never show up in Lab 6, even though `mtu=1442` was already
  there?
- In OpenStack, what happens to a VM whose image ignores the DHCP MTU option?
  Which symptoms would a user report? (Hint: small pings work, SSH logs in,
  then `scp` hangs.)

### Step 8 — Services and Security Follow the Port

**DHCP is answered locally.** On **host-b**, capture the underlay and the
namespace port at the same time while `ns-b` renews its lease:

```bash
tcpdump -ni $UNDERLAY_IF udp port 6081                 # terminal 1, host-b
tcpdump -eni veth-b-ovs port 67 or port 68             # terminal 2, host-b
ip netns exec ns-b dhclient -r \
  -pf /run/dhclient-ns-b.pid -lf /var/lib/dhcp/dhclient-ns-b.leases veth-b
ip netns exec ns-b dhclient -1 \
  -pf /run/dhclient-ns-b.pid -lf /var/lib/dhcp/dhclient-ns-b.leases veth-b
```

**Verify:** the full DHCP exchange appears on `veth-b-ovs`, sourced from
`aa:bb:cc:00:01:01` / `192.168.100.1`, and **nothing** appears on the underlay.

**Security groups still hold.** The listeners are already running (§4.2).
This is the Lab 6 test table, now with every pair noted by host. Run
`ovnlab.sh check` from the laptop, or probe any row by hand:

| From | To | Port | Hosts | Expected |
|------|----|------|-------|----------|
| `ns-b` | `ns-a` | 22 | B → A | ✅ admin → web SSH |
| `ns-c` | `ns-a` | 22 | A → A | ❌ not an admin |
| `ns-c` | `ns-a` | 80 | A → A | ✅ HTTP from anyone |
| `ns-b` | `ns-a` | 443 | B → A | ❌ default deny |
| `ns-a` | `ns-c` | 5432 | A → A | ✅ web → db |
| `ns-d` | `ns-c` | 5432 | B → A | ✅ web #2 → db (remote group) |
| `ns-b` | `ns-c` | 5432 | B → A | ❌ not a web server |
| `ns-b` | `ns-d` | 80 | B → B | ✅ HTTP from anyone |

```bash
ip netns exec <src-ns> nc -zv -w2 <dst-ip> <port>
```

**Where does the state live?** After `ns-d` → `ns-c:5432`, run on **both**
hosts:

```bash
conntrack -L 2>/dev/null | grep dport=5432
```

**Where is the drop?** Capture on **host-a**'s underlay while `ns-b` (host-b)
tries the database:

```bash
tcpdump -ni $UNDERLAY_IF udp port 6081                 # host-a
ip netns exec ns-b nc -zv -w2 192.168.200.30 5432      # host-b
```

**Verify:**
- Every row matches the table.
- The `ns-d` → `ns-c` connection appears in conntrack on **both** hosts, in
  different `zone=` values.
- The blocked SYN (and its retransmissions) **does** arrive at host-a over the
  tunnel before it's dropped.

**Questions:**
- Which host generated the DHCP ACK? Why must the `server_mac` be the router
  port's MAC rather than any particular host's?
- `pg_db`'s rule is a `to-lport` ACL. On which chassis was the
  `ns-b` → `ns-c` SYN dropped, and why did it have to cross the tunnel first?
- Which ACLs ran on host-b for that SYN, and which on host-a?
- Why does each host keep its **own** conntrack entry for the same
  connection? What would break if only one of them tracked it?
- Nobody edited a port group or ACL for this lab, yet `ns-d` reaches the
  database from another host. What made that work?

---

## 8. Key Commands Reference

**The lab environment** (run on the laptop)

| Command | Description |
|---------|-------------|
| `ovnlab.sh up` | Create both VMs and the full topology |
| `ovnlab.sh status` | Chassis, bindings and namespace addresses |
| `ovnlab.sh shell <a\|b>` | Root shell on host-a / host-b |
| `ovnlab.sh migrate <ns> <a\|b>` | Move a namespace to a host |
| `ovnlab.sh check` | Connectivity and security-group checks |
| `ovnlab.sh down` | Delete the VMs and the bridge |

**Control plane**

| Command | Description |
|---------|-------------|
| `ovn-nbctl set-connection ptcp:6641:<ip>` | Northbound DB listens on TCP (stored in the DB) |
| `ovn-sbctl set-connection ptcp:6642:<ip>` | Southbound DB listens on TCP |
| `ovn-sbctl get-connection` / `del-connection` | Show / remove the listener |
| `ovs-vsctl set open . external-ids:ovn-remote=tcp:<ip>:6642` | Point a chassis at the Southbound DB |
| `ovs-vsctl set open . external-ids:ovn-encap-ip=<ip>` | This chassis's tunnel endpoint |
| `ovn-sbctl list Chassis` / `list Encap` | Registered chassis and their tunnel IPs |
| `ovn-trace --db tcp:<ip>:6642 ...` | Run `ovn-trace` from a host without a local SB DB |

**Bindings and migration**

| Command | Description |
|---------|-------------|
| `ovn-sbctl show` | Chassis, and the ports bound to each |
| `ovn-sbctl --columns=logical_port,chassis,tunnel_key list Port_Binding` | Where each port lives, and its key |
| `ovn-nbctl lsp-get-up <lsp>` | Is the port bound anywhere? |
| `ovnlab-ns plug\|unplug\|list` | (inside a VM) plug or remove namespaces on this chassis |

**Tunnels**

| Command | Description |
|---------|-------------|
| `ovs-vsctl show` | Shows the `ovn-<id>-0` Geneve ports |
| `ovn-sbctl --bare --columns=tunnel_key find Datapath_Binding external_ids:name=<ls>` | VNI of a logical datapath |
| `tcpdump -nvvi <underlay-if> udp port 6081` | Decode Geneve, including the OVN option |
| `ovs-appctl ofproto/trace br-int in_port=<port>,<flow>` | Show the `set(tunnel(...))` action |
| `ip netns exec <ns> ping -M do -s <size> <ip>` | Probe the path MTU |

---

## 9. Review Questions

1. Which OVN components run on host-a, and which on host-b? Which database
   does host-b's `ovn-controller` connect to, and why never the other one?
2. Why did `ovn-encap-ip=127.0.0.1` have to change before adding host-b? What
   would have broken?
3. Who creates the Geneve ports between chassis, and what does `key=flow`
   mean?
4. Explain why moving `ns-a` to host-b didn't change a single Northbound row.
   Which Southbound column changed, and who wrote it?
5. Decode `vni 0x2 … data 00020003`. Which datapath, which ingress port, and
   which egress port?
6. A packet from `ns-a` (host-a) to `ns-d` (host-b) leaves host-a with `ls2`'s
   VNI. What does that prove about where `lr1` runs?
7. Why did `ns-b` → `ns-d` produce no tunnel traffic, even though it crossed
   a router?
8. Where do the 58 bytes of overhead come from? What MTU would you push for a
   9000-byte underlay?
9. Which chassis answers a DHCP DISCOVER from `ns-b`? Why does that make OVN
   DHCP scale with the number of hypervisors?
10. A `to-lport` ACL drops a packet. On which chassis? Did the packet cross
    the tunnel first?
11. Map a Nova live migration onto what you saw in Step 4. What does Nova
    do, what does Neutron do, and what does `ovn-controller` do?

---

## 10. What's Next

You've now seen the whole east-west story: one logical topology, any number
of chassis, a Geneve mesh nobody configured by hand, routing and security
groups executed at the edges, and DHCP answered wherever the VM lives.

There is one thing every packet in this lab had in common: it **never left the
overlay**. `ns-a` can reach `ns-d`, but nothing can reach the outside world,
and the outside world can't reach them.

**Lab 8** connects the overlay to a physical network. You'll add a provider
network, a **gateway chassis** for the router, **SNAT** for outbound traffic,
**floating IPs** with `dnat_and_snat`, and make the gateway **highly
available** across both hosts.

The remaining native services, **OVN DNS** and the **metadata** data path
(`localport` + `169.254.169.254`), are covered in a later lab. You've already
seen a preview: a metadata port is a `localport`, the one kind of port that is
never tunnelled.

### Suggested Further Learning

- [ ] Read the "Tunnel Encapsulations" and "Life Cycle of a VIF" sections of
      `man 7 ovn-architecture`.
- [ ] On a real OpenStack cloud, run `ovn-sbctl show` and count chassis and
      tunnel ports. Then live-migrate an instance and watch its
      `Port_Binding` change chassis.
- [ ] Open a capture from this lab in Wireshark. Its Geneve dissector decodes
      the OVN option too.

### Tearing Down

If you are not continuing straight to Lab 8, remove everything from the
laptop:

```bash
./labs/lab07-multi-node-ovn/env/ovnlab.sh down
```

---

*Lab 7 — OpenStack Networking Workshop*
