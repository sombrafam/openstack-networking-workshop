# Lab 6 — OVN Routers, DHCP & Security Groups

| | |
|---|---|
| **Tier** | 3 – OVN |
| **Duration** | ~2 hours |
| **Prerequisites** | Labs 1–5 completed; Lab 5 topology still up |
| **Builds on** | Lab 5 — OVN Basics |
| **Scope** | Two logical switches joined by a logical router, on Host A |

---

## 1. Objective

At the end of Lab 5 you had **one logical switch** (`ls1`) with three
namespaces on it, every address typed by hand, and no security at all. This
lab grows that topology into something Neutron could have rendered:

- A **second network**, joined to the first by a **logical router**.
- Addresses handed out by **OVN-native DHCP** instead of `ip addr add`.
- **Security groups**, built from OVN **Port Groups** and **ACLs**.

By the end of this lab you will be able to:

**Part A — Routing**

- Create a second logical switch and move an existing port onto it.
- Create a **logical router**, attach it to both switches, and route between
  them with no namespace, no `sysctl`, and no iptables.
- Read the router pipeline and trace a routed packet with `ovn-trace`.

**Part B — DHCP**

- Replace the hardcoded namespace IPs with **OVN-native DHCPv4**.
- Push the default gateway and MTU to the client over DHCP.
- Let OVN own the IPAM with **dynamic** addresses.

**Part C — ACLs & Port Groups**

- Explain why ACLs attached to a **switch** do40 not model security groups.
- Build the Neutron security-group model: a **default-deny** port group, one
  **port group per security group**, and **stateful** (`allow-related`) ACLs.
- Use the auto-generated `$pg_<name>_ip4` address sets as **remote groups**.
- Map every construct to its **Neutron / `openstack` CLI** equivalent.

---

## 2. Background & Concepts

### 2.1 From one network to two

In Lab 5, `ls1` was a pure L2 segment — exactly the `br-int` from Lab 3, just
programmed by OVN. Every namespace sat in `192.168.100.0/24` and talked to
its neighbours directly by MAC.

A real tenant has **several** networks: a web tier, a database tier, a
management network. Hosts on different networks need a **router** between
them. In this lab you will:

```
 Lab 5:   ns-a ─┐                Lab 6:   ns-a ─┐                      ┌─ ns-c
          ns-b ─┼── ls1                   ns-b ─┼── ls1 ── lr1 ── ls2 ─┼─ ns-d
          ns-c ─┘                               ┘                      ┘
```

`ns-c` **moves** from `ls1` to the new `ls2` — without touching a single veth
or OVS port — and a brand-new `ns-d` joins `ls2` without you ever typing its
IP.

### 2.2 Logical routers

A **logical router** is, like a logical switch, just a row in the Northbound
DB. It has **logical router ports** (LRPs), each with a MAC and an IP/prefix:

```
                          lr1
              ┌────────────┴────────────┐
           lr1-ls1                   lr1-ls2
  aa:bb:cc:00:01:01            aa:bb:cc:00:01:02
   192.168.100.1/24             192.168.200.1/24
              │                         │
           ls1-lr1                   ls2-lr1        ← LSPs of type "router"
              │                         │
             ls1                       ls2
```

A router port is plugged into a switch through a **patch pair**: a logical
switch port of `type=router` whose `router-port` option names the LRP. There
is no veth and no OVS port behind it — it exists only in the pipeline.

Key properties:

- **Distributed.** Every chassis runs the full router pipeline locally. A
  packet from `ns-a` to `ns-c` is routed on the *source* chassis, in OVS,
  without ever visiting a "network node". (On one host you can't see the
  difference yet — Lab 7 makes it visible.)
- **No kernel routing.** No namespace, no `ip_forward`, no iptables. The
  `lr_in_*` / `lr_out_*` stages do TTL decrement, MAC rewrite, and next-hop
  ARP resolution as OpenFlow actions.
- **The router answers for its own IPs.** ARP and ICMP echo for
  `192.168.100.1` are answered by flows — that's why the gateway "pings"
  even though no process owns that address.

### 2.3 OVN-native DHCP — no `dnsmasq` on the data path

In Lab 5 every address lived in **two places**: once in the namespace
(`ip addr add`) and once in OVN (`lsp-set-addresses`). A cloud cannot work that
way — a VM boots from a generic image and has no idea what its IP should be.
The network must **tell** it. That's DHCP.

Legacy ML2/OVS Neutron ran a **`dnsmasq` per network**, inside a
`qdhcp-<net>` namespace on a network node. OVN does it differently — DHCP is
a **logical flow**:

```
  ┌────────────────────────────────────────────────────────────┐
  │ DHCP_Options row (NB DB):                                  │
  │   cidr    = 192.168.100.0/24                               │
  │   options = server_id, server_mac, router, lease_time, mtu │
  └───────────────────────────┬────────────────────────────────┘
                              │ attached to each port via
                              │ lsp-set-dhcpv4-options
                              ▼
  ovn-northd compiles it into "ls_in_dhcp_options/ls_in_dhcp_response" logical flows.
  The DISCOVER is punted to the LOCAL ovn-controller, which builds
  the OFFER and injects it straight back into br-int.
```

The DHCP server is **distributed**: every chassis answers for its own ports.
There is no `qdhcp` namespace and no `dnsmasq`.

| Option | Meaning | Neutron source |
|--------|---------|----------------|
| `server_id` | IP the OFFER comes from (usually the gateway) | subnet `gateway_ip` |
| `server_mac` | MAC the OFFER comes from (usually the router port MAC) | router interface MAC |
| `router` | Default gateway pushed to the client | subnet `gateway_ip` |
| `lease_time` | Lease duration in seconds | `dhcp_lease_duration` |
| `mtu` | Interface MTU — overlay-aware | network `mtu` |

> **The IP itself is not in `DHCP_Options`.** OVN offers each port the address
> already recorded in its `addresses` column. `DHCP_Options` only says *how* to
> answer; the port says *what* to answer.

### 2.4 Dynamic addressing — OVN as the IPAM

Instead of `"<mac> <ip>"`, a port can be set to:

```bash
ovn-nbctl lsp-set-addresses ls2-port-d "aa:bb:cc:00:00:04 dynamic"
```

OVN then allocates a free IP from the switch's `other_config:subnet` (skipping
`other_config:exclude_ips`) and stores it in the port's `dynamic_addresses`
column. Combined with DHCP, the namespace never sees a typed IP at all.

> In OpenStack, **Neutron** is the IPAM authority — it picks the IP and writes
> it into the port's `addresses` as a static `"<mac> <ip>"`. OVN's `dynamic`
> mode is the same idea, owned by OVN instead.

### 2.5 ACLs: switches vs. port groups

In Lab 4 you wrote ACLs by hand as OpenFlow `drop` rules. OVN lets you
express the same intent declaratively with **ACLs**:

```
acl-add <entity> <direction> <priority> '<match>' <action>
```

| Field | Values |
|-------|--------|
| `entity` | a **logical switch** *or* a **port group** |
| `direction` | `from-lport` = leaving the VM (match `inport`) · `to-lport` = arriving at the VM (match `outport`) |
| `priority` | 0–32767, highest wins |
| `action` | `allow-related`, `allow`, `allow-stateless`, `drop`, `reject` |

An ACL attached to a **switch** applies to **every** port on it. That's the
wrong shape for security groups: two VMs on the *same* network routinely have
*different* security groups (a web server and its bastion), and one security
group routinely spans *several* networks (web servers on two subnets).

A **Port Group** fixes that. It's a named set of logical switch ports — on any
switch — and ACLs attached to it apply **only to its members**:

```
  Port_Group "pg_web"  → { ls1-port-a, ls2-port-d }        ← members
      │
      │  outport == @pg_web && tcp.dst == 80 → allow-related ← rules
      ▼
  enforced on ls1-port-a AND ls2-port-d, nothing else
```

Every port group also gets **auto-maintained address sets**, generated by
`ovn-northd` into the Southbound DB:

| Reference in a match | Contains | Use it for |
|----------------------|----------|------------|
| `@pg_web` | the member **ports** | `inport == @pg_web` / `outport == @pg_web` |
| `$pg_web_ip4` / `$pg_web_ip6` | the member **IP addresses** | `ip4.src == $pg_web_ip4` — a *remote group* |

> **Naming:** use underscores, not hyphens, in port group names. The name is
> reused in match expressions like `$pg_web_ip4`, where a `-` is not a valid
> identifier character. Neutron uses `pg_<sg_uuid_with_underscores>` for the
> same reason.

### 2.6 OVN is default-*allow* — Neutron makes it default-*deny*

If **no** ACL matches a packet, OVN **forwards it**. Adding an `allow` rule to
a port group does *not* implicitly drop everything else.

A security group, on the other hand, denies everything that isn't explicitly
allowed. Neutron bridges the gap with one extra port group:

| Port group | Members | ACLs | Priority |
|------------|---------|------|----------|
| `neutron_pg_drop` | **every** port with port security | `drop` in both directions | 1001 |
| `pg_<sg_uuid>` | ports in that security group | one `allow-related` per SG rule | 1002 |

Rules at 1002 beat the drop at 1001; anything that matches no rule falls
through to the drop. You will build exactly this, with `pg_drop` in place of
`neutron_pg_drop`.

### 2.7 Stateful ACLs and conntrack

`allow-related` sends the packet through the kernel **connection tracker**
(`conntrack`) and commits the connection. Replies — and related ICMP errors —
are then allowed automatically, even if no rule matches them:

```
  ns-a ──SYN──►  from-lport allow-related → ct(commit)  (zone of ns-a)
  ns-a ◄─SYN/ACK─ to-lport: ct_state=+est → allowed, no rule needed
```

In `br-int` you'll see `ct(...)`, `ct_state` matches and `ct(commit)` actions —
**the same conntrack** iptables uses, driven by OVS flows instead of iptables
rules. OVN gives each logical port its **own conntrack zone**.

| Action | Meaning |
|--------|---------|
| `allow-related` | permit + track; replies/related traffic auto-allowed |
| `allow` | permit; tracked if the datapath has any stateful ACLs, otherwise stateless |
| `allow-stateless` | permit, explicitly bypass conntrack |
| `drop` | silently discard |
| `reject` | discard + send TCP RST / ICMP unreachable |

### 2.8 The Neutron mapping

| What you'll build | Neutron / OpenStack equivalent |
|-------------------|--------------------------------|
| Second logical switch `ls2` | `openstack network create` + `subnet create` |
| Logical router `lr1` | `openstack router create` |
| LRP + `type=router` LSP pair | `openstack router add subnet` |
| `DHCP_Options` + `lsp-set-dhcpv4-options` | subnet with `--dhcp` (the default) |
| `router` DHCP option | subnet `--gateway` |
| `mtu` DHCP option | network MTU (overlay-adjusted) |
| `dynamic` addresses | Neutron IPAM picking an IP on `port create` |
| `pg_drop` + `drop` ACLs at 1001 | `neutron_pg_drop` — the implicit deny-all |
| Port Group `pg_web` | a security group (its *members*) |
| ACL on `pg_web` at 1002 | a security group **rule** |
| `from-lport` / `to-lport` | `--egress` / `--ingress` |
| `ip4.src == $pg_admin_ip4` | `--remote-group admin` |
| `allow-related` + `ct()` | stateful security group semantics |

---

## 3. Architecture Diagram

**Starting point — the end-state of Lab 5:**

```
 ┌──────────────────────── ls1  192.168.100.0/24 ─────────────────────────┐
 │    ls1-port-a              ls1-port-b              ls1-port-c          │
 └────────┬───────────────────────┬───────────────────────┬───────────────┘
          │                       │                       │
     ┌────▼─────┐            ┌────▼─────┐            ┌────▼─────┐
     │   ns-a   │            │   ns-b   │            │   ns-c   │
     │   .10    │            │   .20    │            │   .30    │
     └──────────┘            └──────────┘            └──────────┘
        static IPs, no gateway, no ACLs
```

**Target state:**

```
                        ┌────────────────── lr1 ──────────────────┐
                        │  lr1-ls1                      lr1-ls2   │
                        │  192.168.100.1          192.168.200.1   │
                        └─────┬───────────────────────────┬───────┘
                              │ ls1-lr1 (router)          │ ls2-lr1 (router)
 ┌───── ls1  192.168.100.0/24 ┴──────┐   ┌──── ls2  192.168.200.0/24 ┴─────┐
 │   ls1-port-a       ls1-port-b     │   │   ls2-port-c       ls2-port-d   │
 │   DHCP: d1         DHCP: d1       │   │   DHCP: d2         DHCP: d2     │
 └───────┬────────────────┬──────────┘   └───────┬────────────────┬────────┘
         │                │                      │                │
    ┌────▼─────┐     ┌────▼─────┐           ┌────▼─────┐     ┌────▼─────┐
    │   ns-a   │     │   ns-b   │           │   ns-c   │     │   ns-d   │
    │   web    │     │  admin   │           │    db    │     │  web #2  │
    │   .10    │     │   .20    │           │   .30    │     │ dynamic  │
    └──────────┘     └──────────┘           └──────────┘     └──────────┘

   Port groups:  pg_drop  = { a, b, c, d }   default deny (1001)
                 pg_web   = { a, (d) }       80 from any, 22 from pg_admin, icmp
                 pg_admin = { b }            egress only
                 pg_db    = { c }            5432 from pg_web
```

Physically, everything is still the single `br-int` from Lab 3, plus one new
veth pair for `ns-d`.

### Addressing

| Namespace | Role | MAC | Logical port | Switch | IP (how it's assigned) |
|-----------|------|-----|--------------|--------|------------------------|
| `ns-a` | web | `aa:bb:cc:00:00:01` | `ls1-port-a` | `ls1` | 192.168.100.10 (static in OVN, DHCP in ns) |
| `ns-b` | admin | `aa:bb:cc:00:00:02` | `ls1-port-b` | `ls1` | 192.168.100.20 (static in OVN, DHCP in ns) |
| `ns-c` | db | `aa:bb:cc:00:00:03` | `ls2-port-c` | `ls2` | 192.168.200.30 (static in OVN, DHCP in ns) |
| `ns-d` | web #2 | `aa:bb:cc:00:00:04` | `ls2-port-d` | `ls2` | chosen by OVN IPAM, DHCP in ns |
| — | gateway | `aa:bb:cc:00:01:01` | `lr1-ls1` | `lr1` | 192.168.100.1/24 |
| — | gateway | `aa:bb:cc:00:01:02` | `lr1-ls2` | `lr1` | 192.168.200.1/24 |

---

## 4. Exercises — Part A: Routing

All commands require **root** or **sudo** privileges.

### Exercise 0 — Confirm the Starting Point

Lab 6 continues directly from Lab 5. Verify the topology is intact:

```bash
sudo ovn-nbctl show
sudo ovn-sbctl show
sudo ip netns exec ns-a ping -c2 192.168.100.30
```

**Expected:** one switch `ls1` with ports `ls1-port-a/b/c`, all three bound
to your chassis, and the ping succeeds.

If you cleaned up after Lab 5, rebuild it using `lab05-solution.md` in this
folder before continuing.

Install the client-side tools used in this lab:

```bash
sudo apt install -y isc-dhcp-client netcat-openbsd conntrack tcpdump
```

### Exercise 1 — Add a Second Network and Move `ns-c` Onto It

Create `ls2` for the `192.168.200.0/24` subnet:

```bash
sudo ovn-nbctl ls-add ls2
```

Now move `ns-c` from `ls1` to `ls2`. Nothing physical changes — the veth stays
on `br-int`. You delete the old logical port, create a new one on `ls2`, and
re-point the OVS interface's `iface-id` at it. Run each step separately and
check the binding state before moving on:

```bash
# 1. Delete the old logical port
sudo ovn-nbctl lsp-del ls1-port-c
sudo ovn-sbctl show
sudo ovs-vsctl get interface veth-c-ovs external-ids:iface-id

# 2. Create the new one on ls2
sudo ovn-nbctl lsp-add ls2 ls2-port-c
sudo ovn-nbctl lsp-set-addresses ls2-port-c "aa:bb:cc:00:00:03 192.168.200.30"
sudo ovn-sbctl show
sudo ovn-nbctl lsp-get-up ls2-port-c

# 3. Re-point the interface at it
sudo ovs-vsctl set interface veth-c-ovs external-ids:iface-id=ls2-port-c
sudo ovn-sbctl show
sudo ovn-nbctl lsp-get-up ls2-port-c
```

Re-address the namespace to match (for the last time by hand — DHCP takes
over in Part B):

```bash
sudo ip netns exec ns-c ip addr flush dev veth-c
sudo ip netns exec ns-c ip addr add 192.168.200.30/24 dev veth-c
```

**Verify:**
- `ovn-nbctl show` lists two switches; `ls2-port-c` is on `ls2`.
- `ovn-sbctl show` still shows the port bound to your chassis — under its new
  name.

```bash
sudo ip netns exec ns-a ping -c2 -W1 192.168.100.30
sudo ip netns exec ns-c ping -c2 -W1 192.168.100.10
```

**Questions:**
- The first ping fails silently; the second fails immediately with
  `Network is unreachable`. Explain each failure — which one is OVN's
  doing, and which is the namespace's own routing table?
- After step 1, `veth-c-ovs` still carries `iface-id=ls1-port-c`, but that
  port no longer exists. What did `ovn-controller` do with the interface?
  (You saw the same thing in Lab 5, Exercise 4.)
- Between steps 1 and 3, the veth link stayed up the whole time. What would a
  VM attached to it have experienced? Would it get any error?
- In OpenStack terms, what did you just do?

### Exercise 2 — Connect the Networks with a Logical Router

Create `lr1` and attach it to `ls1`. Each attachment is two objects: a
**router port** on `lr1`, and a matching **switch port** of type `router` on
the switch.

```bash
sudo ovn-nbctl lr-add lr1

# lr1 <-> ls1
sudo ovn-nbctl lrp-add lr1 lr1-ls1 aa:bb:cc:00:01:01 192.168.100.1/24
sudo ovn-nbctl lsp-add ls1 ls1-lr1
sudo ovn-nbctl lsp-set-type ls1-lr1 router
sudo ovn-nbctl lsp-set-addresses ls1-lr1 router
sudo ovn-nbctl lsp-set-options ls1-lr1 router-port=lr1-ls1


```

Now attach `lr1` to `ls2` yourself, using `aa:bb:cc:00:01:02` and
`192.168.200.1/24`. Name the ports `lr1-ls2` and `ls2-lr1`.

```bash
# lr1 <-> ls2
sudo ovn-nbctl lrp-add lr1 lr1-ls2 aa:bb:cc:00:01:02 192.168.200.1/24
sudo ovn-nbctl lsp-add ls2 ls2-lr2
sudo ovn-nbctl lsp-set-type ls2-lr2 router
sudo ovn-nbctl lsp-set-addresses ls2-lr2 router
sudo ovn-nbctl lsp-set-options ls2-lr2 router-port=lr1-ls2

```


**Verify:**
- `ovn-nbctl show` displays `lr1` with two ports, and each switch has a
  `type: router` port.
- `ovn-sbctl show` does **not** list the router ports under your chassis.

Ping the gateway, then the other subnet:

```bash
sudo ip netns exec ns-a ping -c2 192.168.100.1
sudo ip netns exec ns-a ping -c2 192.168.200.30
```

The gateway answers; the other subnet doesn't. Give each namespace a default
route (this is the last thing you'll type by hand — DHCP replaces it in
Exercise 4):

```bash
sudo ip netns exec ns-a ip route add default via 192.168.100.1
sudo ip netns exec ns-b ip route add default via 192.168.100.1
sudo ip netns exec ns-c ip route add default via 192.168.200.1
```

```bash
sudo ip netns exec ns-a ping -c2 192.168.200.30
sudo ip netns exec ns-c ping -c2 192.168.100.20
```

**Questions:**
- Look at the `ttl=` in each ping reply. Why is it 64 within a switch, 63
  across the router, and 254 from the gateway itself?
- No process owns `192.168.100.1`. Who answered the ARP request and the ICMP
  echo?
- Why don't router ports appear as bound in `ovn-sbctl show`? Where does the
  router "run"?
- Check `ip netns list` and `sysctl net.ipv4.ip_forward` on the host. Compare
  with how a router would have been built using the tools from Labs 1–2.

### Exercise 3 — Read the Router Pipeline

Apply what you learned in Lab 5, Exercise 5, to the router.

List the router stages in order:

```bash
sudo ovn-sbctl lflow-list lr1 | grep -oP 'table=\s*\d+\s*\(\K[a-z_]+' | uniq
```

Trace a routed packet at the logical level:

```bash
sudo ovn-trace --minimal ls1 '
  inport == "ls1-port-a" &&
  eth.src == aa:bb:cc:00:00:01 && eth.dst == aa:bb:cc:00:01:01 &&
  ip4.src == 192.168.100.10 && ip4.dst == 192.168.200.30 &&
  ip.ttl == 64 && icmp4'
```

Then run it again without `--minimal` and follow the packet through
`ls1` → `lr1` → `ls2`.

**Questions:**
- What four things does the minimal trace say happen to the packet? Which
  of them would a pure L2 switch never do?
- Find the `lr_in_ip_routing` flows for `lr1`. Where did those routes come
  from — you never ran a `route add` on the router.
- The packet was addressed to the router's MAC (`eth.dst`). How did `ns-a`
  learn it?
- Find `lr_in_arp_resolve`. How does the router know `ns-c`'s MAC without
  ever sending an ARP request?
- How many datapaths does the full trace cross? On a multi-chassis
  deployment, on *which* chassis would all of them execute?

---

## 5. Exercises — Part B: DHCP

### Exercise 4 — OVN-Native DHCP on `ls1`

Create a `DHCP_Options` row describing the `192.168.100.0/24` DHCP server, and
attach it to the two ports on `ls1`. The server identity is the router port —
its IP and its MAC:

```bash
D1=$(sudo ovn-nbctl create DHCP_Options cidr=192.168.100.0/24)
sudo ovn-nbctl dhcp-options-set-options $D1 \
  server_id=192.168.100.1 server_mac=aa:bb:cc:00:01:01 \
  router=192.168.100.1 lease_time=3600 mtu=1442
sudo ovn-nbctl dhcp-options-get-options $D1

sudo ovn-nbctl lsp-set-dhcpv4-options ls1-port-a $D1
sudo ovn-nbctl lsp-set-dhcpv4-options ls1-port-b $D1
```

> **MTU `1442`?** Geneve adds 58 bytes to every packet crossing the underlay
> (IPv4). A guest that sends 1500-byte packets would need fragmentation on
> every cross-host hop. Neutron computes the same value for its networks.

> Keep `$D1` handy, or recover it with `ovn-nbctl dhcp-options-list`.

Now remove everything you typed into `ns-a` and let DHCP provide it:

```bash
sudo ip netns exec ns-a ip addr flush dev veth-a
sudo ip netns exec ns-a ip route flush default
sudo ip netns exec ns-a dhclient -v -1 \
  -pf /run/dhclient-ns-a.pid -lf /var/lib/dhcp/dhclient-ns-a.leases veth-a
```

> The `-pf` / `-lf` flags give each namespace its own pid and lease file, so
> the `dhclient` instances in different namespaces don't trample each other.

Repeat for `ns-b` (with its own `-pf` / `-lf` files).

```bash
sudo ip netns exec ns-b ip addr flush dev veth-b
sudo ip netns exec ns-b ip route flush default
sudo ip netns exec ns-b dhclient -v -1 \
  -pf /run/dhclient-ns-b.pid -lf /var/lib/dhcp/dhclient-ns-b.leases veth-b
```

**Verify:**
- `dhclient` logs `DHCPOFFER of 192.168.100.10 from 192.168.100.1`.
- `ip netns exec ns-a ip addr show veth-a` shows `192.168.100.10/24` **and**
  `mtu 1442`.
- `ip netns exec ns-a ip route` shows `default via 192.168.100.1` — pushed by
  the `router` option, not typed by you.
- `ovn-sbctl lflow-list ls1 | grep put_dhcp_opts` shows the compiled DHCP
  flows.

Watch the handshake. In one terminal:

```bash
sudo tcpdump -eni veth-a-ovs port 67 or port 68
```

In another, release and re-request the lease:

```bash
sudo ip netns exec ns-a dhclient -r \
  -pf /run/dhclient-ns-a.pid -lf /var/lib/dhcp/dhclient-ns-a.leases veth-a
sudo ip netns exec ns-a dhclient -1 \
  -pf /run/dhclient-ns-a.pid -lf /var/lib/dhcp/dhclient-ns-a.be cremating.leases veth-a
```

**Questions:**
- Is there a DHCP server process anywhere? (`ps aux | grep -E 'dnsmasq|dhcpd'`)
  Then where did the OFFER come from?
- Which source MAC and IP does the OFFER carry in `tcpdump`? Why is it
  important that they match the router port?
- The `DHCP_Options` row contains no host addresses. How did OVN know to offer
  `.10` to `ns-a` and `.20` to `ns-b`?
- `ns-c` sits on `ls2`, which has no DHCP options yet. What happens if you run
  `dhclient` there now?

### Exercise 5 — DHCP on `ls2`, and a Port OVN Addresses For You

**Part 1 — DHCP for `ns-c`.** Create a second `DHCP_Options` row (`D2`) for
`192.168.200.0/24`, using `lr1-ls2` as the server identity, attach it to
`ls2-port-c`, and move `ns-c` to DHCP exactly as you did for `ns-a`.

```bash
D2=$(sudo ovn-nbctl create DHCP_Options cidr=192.168.200.0/24)
sudo ovn-nbctl dhcp-options-set-options $D2 \
  server_id=192.168.200.1 server_mac=aa:bb:cc:00:01:02 \
  router=192.168.200.1 lease_time=3600 mtu=1442
sudo ovn-nbctl dhcp-options-get-options $D2

sudo ovn-nbctl lsp-set-dhcpv4-options ls2-port-c $D2
sudo ovn-nbctl lsp-set-dhcpv4-options ls2-port-d $D2
```


**Part 2 — Let OVN pick the address.** Give `ls2` an IPAM range, reserving
`.1`–`.99` for the gateway and static ports:

```bash
sudo ovn-nbctl set Logical_Switch ls2 \
  other_config:subnet=192.168.200.0/24 \
  other_config:exclude_ips=192.168.200.1..192.168.200.99
```

Create the logical port for a new namespace `ns-d`, with a fixed MAC but a
**dynamic** IP:

```bash
sudo ovn-nbctl lsp-add ls2 ls2-port-d
sudo ovn-nbctl lsp-set-addresses ls2-port-d "aa:bb:cc:00:00:04 dynamic"
sudo ovn-nbctl lsp-set-dhcpv4-options ls2-port-d $D2
sudo ovn-nbctl get Logical_Switch_Port ls2-port-d dynamic_addresses
```

Now "boot" `ns-d`. Build it the way you built `ns-a` in Lab 3, but this time
**do not add an IP or a route** — only plug it in and run DHCP:

```bash
sudo ip netns add ns-d
sudo ip netns exec ns-d ip link set lo up
sudo ip link add veth-d type veth peer name veth-d-ovs
sudo ip link set veth-d netns ns-d
sudo ip netns exec ns-d ip link set veth-d address aa:bb:cc:00:00:04
sudo ip netns exec ns-d ip link set veth-d up
sudo ovs-vsctl add-port br-int veth-d-ovs
sudo ovs-vsctl set interface veth-d-ovs external-ids:iface-id=ls2-port-d
sudo ip link set veth-d-ovs up

sudo ip netns exec ns-d dhclient -v -1 \
  -pf /run/dhclient-ns-d.pid -lf /var/lib/dhcp/dhclient-ns-d.leases veth-d
```

**Verify:**
- `dynamic_addresses` shows an IP **outside** the excluded range.
- `ns-d` received exactly that IP, plus a default route via `192.168.200.1`.
- Full connectivity, without a single hand-typed address on the `ls2` side:

```bash
sudo ip netns exec ns-d ping -c2 192.168.100.10
sudo ip netns exec ns-a ping -c2 192.168.200.30
```

**Questions:**
- `ls2-port-c` has a static address and `ls2-port-d` a dynamic one. Run
  `ovn-nbctl list Logical_Switch_Port ls2-port-c` and compare the
  `dynamic_addresses` column of both ports.
- Why does `dynamic` still need `other_config:subnet`? What happens to
  `dynamic_addresses` if you remove it?
- In OpenStack, which component plays the role of `other_config:subnet` +
  `dynamic`, and what does it write into OVN instead?

---

## 6. Exercises — Part C: ACLs & Port Groups

For the rest of the lab, treat the namespaces as a small application:

| Namespace | Role | Should accept |
|-----------|------|---------------|
| `ns-a` | web server | TCP 80 from anyone, TCP 22 from admins, ICMP |
| `ns-b` | admin / bastion | nothing inbound |
| `ns-c` | database | TCP 5432 from web servers only |
| `ns-d` | (joins the web tier in Exercise 9) | — |

Start some listeners to test against (leave them running):

```bash
for p in 22 80 443; do sudo ip netns exec ns-a nc -lk $p >/dev/null & done
sudo ip netns exec ns-c nc -lk 5432 >/dev/null &
```

Probe a port with:

```bash
sudo ip netns exec <src-ns> nc -zv -w2 <dst-ip> <port>
```

### Exercise 6 — An ACL on a Switch (and Why It's the Wrong Shape)

Block ICMP coming from the `ls2` subnet — attached to `ls1`:

```bash
sudo ovn-nbctl acl-add ls1 to-lport 1000 'ip4.src == 192.168.200.0/24 && icmp4' drop
sudo ovn-nbctl acl-list ls1
```

**Verify:**
- `ns-c` can no longer ping `ns-a` **or** `ns-b`.
- `ns-c` can still ping `ns-d`.
- Can `ns-a` ping `ns-c`? Predict first, then try it.

Now try to write a single switch ACL that blocks `ns-c` from pinging `ns-a`
but **not** `ns-b`, without using either IP address in the match. Then try
to write one rule that protects both web servers, `ns-a` (on `ls1`) and
`ns-d` (on `ls2`).

Remove the switch ACL before continuing:

```bash
sudo ovn-nbctl acl-del ls1
```

**Questions:**
- Why can't `ns-a` ping `ns-c`, when the ACL only mentions traffic *from*
  `ls2`? What would have to change for the reply to be let through?
- Why did you need to hardcode an address, or attach the same rule to two
  switches? What changes if `ns-a`'s IP changes?
- Compare with Lab 4, Exercise 2, where you wrote a drop rule directly as an
  OpenFlow flow. What did OVN take care of for you this time?

### Exercise 7 — Default Deny: the Drop Port Group

Recreate what Neutron calls `neutron_pg_drop`: one port group containing
every "VM" port, with a `drop` in each direction at priority **1001**.

```bash
sudo ovn-nbctl pg-add pg_drop ls1-port-a ls1-port-b ls2-port-c ls2-port-d
sudo ovn-nbctl acl-add pg_drop from-lport 1001 'inport == @pg_drop && ip' drop
sudo ovn-nbctl acl-add pg_drop to-lport   1001 'outport == @pg_drop && ip' drop
```

**Verify:**
- No namespace can reach any other, nor even ping its gateway.
- ARP still works: `ip netns exec ns-a ip neigh` keeps resolving
  `192.168.100.1` (watch it with `arping` or `ip neigh flush` + ping).

Release and re-request `ns-a`'s DHCP lease (use `timeout 10` in front of
`dhclient` so it gives up). It fails, and `ns-a` is left with no address.

**Questions:**
- Why did ARP survive but DHCP did not? Look at the match: `ip`.
- DHCP was blocked on the **request**, not the reply. Find the
  priority-34000 flows in `ovn-sbctl lflow-list ls1 | grep 34000`. What does
  OVN allow automatically, and why only in that direction?
- Remove `ls2-port-d` from `pg_drop` (`pg-set-ports`) and test again from
  `ns-d`. What does that tell you about OVN's behaviour when no ACL matches?

### Exercise 8 — Security Groups as Port Groups

Create one port group per security group:

```bash
sudo ovn-nbctl pg-add pg_web   ls1-port-a
sudo ovn-nbctl pg-add pg_admin ls1-port-b
sudo ovn-nbctl pg-add pg_db    ls2-port-c
```

Give every group the same **egress** rule as a default Neutron security group
— allow everything out, statefully:

```bash
for g in pg_web pg_admin pg_db; do
  sudo ovn-nbctl acl-add $g from-lport 1002 "inport == @$g && ip4" allow-related
done
```

Now the **ingress** rules for the web tier:

```bash
sudo ovn-nbctl acl-add pg_web to-lport 1002 \
  'outport == @pg_web && ip4 && tcp.dst == 80' allow-related
sudo ovn-nbctl acl-add pg_web to-lport 1002 \
  'outport == @pg_web && ip4 && ip4.src == $pg_admin_ip4 && tcp.dst == 22' allow-related
sudo ovn-nbctl acl-add pg_web to-lport 1002 \
  'outport == @pg_web && ip4 && icmp4' allow-related
```

Write the database rule yourself: allow TCP 5432 to `pg_db`, **only** from
members of `pg_web`. Do not use an IP address.

Make sure `ls2-port-d` is back in `pg_drop` (it is not in any security group
yet), then re-run DHCP in `ns-a` — it should now succeed.

**Verify — fill in the table:**

| From | To | Port | Expected |
|------|----|------|----------|
| `ns-b` | `ns-a` | 22 | ✅ admin → web SSH |
| `ns-c` | `ns-a` | 22 | ❌ not an admin |
| `ns-c` | `ns-a` | 80 | ✅ HTTP from anyone |
| `ns-b` | `ns-a` | 443 | ❌ default deny |
| `ns-b` | `ns-a` | ICMP | ✅ |
| `ns-a` | `ns-c` | 5432 | ✅ web → db |
| `ns-b` | `ns-c` | 5432 | ❌ not a web server |
| `ns-d` | anything | any | ❌ no security group |

```bash
sudo ovn-nbctl list Port_Group
sudo ovn-sbctl list Address_Set
```

**Questions:**
- The admin rule says `ip4.src == $pg_admin_ip4`. Find that address set. In
  which database does it live, and who wrote it?
- `ns-a` and `ns-b` are on the same switch but behave completely
  differently. What made that impossible in Exercise 6?
- Why did DHCP start working again?
- `ns-b` → `ns-a` on 443 times out. Which ACL matched it?

### Exercise 9 — Statefulness and Remote Groups

**Part 1 — prove the ACLs are stateful.** `ns-a` → `ns-c:5432` works. But the
reply travels *into* `ns-a`, and `pg_web` has no ingress rule for traffic
from port 5432. Look at why:

```bash
sudo ip netns exec ns-a nc -zv -w2 192.168.200.30 5432
sudo conntrack -L | grep 5432
sudo ovs-ofctl dump-flows br-int | grep -E 'ct_state|ct\(' | head
```

Now make the web tier's egress rule **stateless**, and try again:

```bash
sudo ovn-nbctl acl-del pg_web from-lport 1002 'inport == @pg_web && ip4'
sudo ovn-nbctl acl-add pg_web from-lport 1002 'inport == @pg_web && ip4' allow-stateless
sudo ip netns exec ns-a nc -zv -w2 192.168.200.30 5432
```

Restore it to `allow-related` before continuing.

**Part 2 — add a member, change no rules.** Scale out the web tier by adding
`ns-d` to `pg_web`:

```bash
sudo ovn-nbctl pg-set-ports pg_web ls1-port-a ls2-port-d
sudo ovn-sbctl get Address_Set pg_web_ip4 addresses
```

**Verify:**
- `$pg_web_ip4` now includes `ns-d`'s **dynamic** address — you never typed
  it anywhere.
- `ns-d` → `ns-c:5432` now succeeds, and `ns-b` → `ns-d:80` too (start a
  listener in `ns-d` first). You did not add or edit a single ACL.

**Questions:**
- `conntrack -L` shows the same connection more than once, in different
  `zone=` values. Why does OVN give each logical port its own zone?
- Which `ct_state` flags (`+new`, `+est`, `+rel`, `+inv`, `+trk`) let the
  reply back in? Find them in the `dump-flows` output.
- Why did the stateless egress rule break the connection, even though the
  database side was unchanged?
- `ns-d` is on a different switch from `ns-a`. Why didn't that matter?

### Exercise 10 — `drop` vs `reject`, and Back to OpenStack

Change the default ingress deny from `drop` to `reject`:

```bash
sudo ovn-nbctl acl-del pg_drop to-lport 1001 'outport == @pg_drop && ip'
sudo ovn-nbctl acl-add pg_drop to-lport 1001 'outport == @pg_drop && ip' reject
sudo ip netns exec ns-b nc -zv -w2 192.168.100.10 443
```

**Verify:**
- With `drop`: `nc` waits and times out.
- With `reject`: `nc` fails immediately with `Connection refused`.

Restore the `drop` (which is what Neutron uses), then inspect what everything
compiled into:

```bash
sudo ovn-nbctl acl-list pg_web
sudo ovn-sbctl lflow-list ls1 | grep -E 'ls_(in|out)_acl' | head -30
sudo ovs-ofctl dump-flows br-int | grep -c 'ct('
```

**Map it to OpenStack** — fill in the right-hand column from memory:

| What you did | `openstack` equivalent |
|---|---|
| `ovn-nbctl ls-add ls2` | |
| `ovn-nbctl lr-add lr1` | |
| `lrp-add` + `type=router` LSP | |
| `create DHCP_Options` + `lsp-set-dhcpv4-options` | |
| `pg-add pg_web ls1-port-a` | |
| `acl-add pg_web to-lport 1002 '... tcp.dst == 80' allow-related` | |
| `ip4.src == $pg_admin_ip4` | |
| `from-lport ... allow-related` | |
| `pg_drop` with `drop` at 1001 | |
| `pg-set-ports pg_web ls1-port-a ls2-port-d` | |

---

## 7. Key Commands Reference

**Routing**

| Command | Description |
|---------|-------------|
| `ovn-nbctl lr-add <router>` | Create a logical router |
| `ovn-nbctl lrp-add <router> <lrp> <mac> <ip/prefix>` | Add a router port |
| `ovn-nbctl lsp-set-type <lsp> router` | Make a switch port the router's peer |
| `ovn-nbctl lsp-set-addresses <lsp> router` | Inherit addresses from the router port |
| `ovn-nbctl lsp-set-options <lsp> router-port=<lrp>` | Patch switch port ↔ router port |
| `ovn-nbctl lr-route-list <router>` | Show static routes |
| `ovn-trace [--minimal] <ls> '<match>'` | Trace a packet through logical datapaths |

**DHCP & IPAM**

| Command | Description |
|---------|-------------|
| `ovn-nbctl create DHCP_Options cidr=<cidr>` | Describe a DHCP server (prints its UUID) |
| `ovn-nbctl dhcp-options-set-options <uuid> <key>=<value>...` | Set server options |
| `ovn-nbctl dhcp-options-get-options <uuid>` | Show server options |
| `ovn-nbctl dhcp-options-list` | List DHCP servers |
| `ovn-nbctl lsp-set-dhcpv4-options <lsp> <uuid>` | Serve DHCP to a port |
| `ovn-nbctl set Logical_Switch <ls> other_config:subnet=<cidr>` | Define the IPAM range |
| `ovn-nbctl set Logical_Switch <ls> other_config:exclude_ips=<a>..<b>` | Reserve addresses |
| `ovn-nbctl lsp-set-addresses <lsp> "<mac> dynamic"` | Let OVN pick the IP |
| `ovn-nbctl get Logical_Switch_Port <lsp> dynamic_addresses` | See what OVN picked |
| `dhclient -1 -pf <pid> -lf <leases> <iface>` | Request a lease (one attempt) |
| `dhclient -r -pf <pid> -lf <leases> <iface>` | Release a lease |

**ACLs & port groups**

| Command | Description |
|---------|-------------|
| `ovn-nbctl pg-add <pg> [ports...]` | Create a port group |
| `ovn-nbctl pg-set-ports <pg> <ports...>` | Replace a port group's members |
| `ovn-nbctl pg-del <pg>` | Delete a port group (and its ACLs) |
| `ovn-nbctl acl-add <ls\|pg> <dir> <prio> '<match>' <action>` | Add an ACL |
| `ovn-nbctl acl-del <ls\|pg> [<dir> [<prio> '<match>']]` | Remove ACLs |
| `ovn-nbctl acl-list <ls\|pg>` | List ACLs |
| `ovn-sbctl list Address_Set` | Auto-generated `pg_*_ip4` / `pg_*_ip6` sets |
| `@<pg>` / `$<pg>_ip4` in a match | Member ports / member IPs |
| `conntrack -L` | Tracked connections (one zone per logical port) |

---

## 8. Review Questions

1. A logical router port and its peer `type=router` switch port: what does
   each one represent, and why are both needed?
2. Why is the TTL of a routed ping 63, but 254 when pinging the gateway?
3. Where is an OVN logical router "executed"? Why doesn't it appear in
   `ovn-sbctl show`, and why does that make it distributed?
4. Where does an OVN DHCP OFFER physically originate? Why is there no
   `dnsmasq` or `qdhcp` namespace?
5. `DHCP_Options` holds no per-host data. Where does the offered IP come
   from — in the static case, and in the `dynamic` case?
6. Why does OVN push a smaller MTU (1442) over DHCP?
7. Give two reasons ACLs attached to a logical switch cannot represent
   OpenStack security groups.
8. OVN forwards packets that match no ACL. How does Neutron turn that into
   "deny by default", and at which priorities?
9. In Exercise 7, why did the default-drop break DHCP for `ns-a`, and which
   rule in Exercise 8 fixed it?
10. Explain the difference between `@pg_web` and `$pg_web_ip4`. Which one is a
    Neutron "remote group"?
11. Explain `allow-related` vs `allow-stateless` using what happened to the
    `ns-a` → `ns-c:5432` connection in Exercise 9.
12. Map `openstack security group rule create --ingress --protocol tcp
    --dst-port 22 --remote-group admin web` to the exact OVN port group,
    direction, priority, match and action.

---

## 9. What's Next

You now have two networks, a router, DHCP, and real security groups — the
core of what Neutron builds for every tenant. But it all still runs on **one
chassis**: the router was "distributed" across a single host, the Geneve
`mtu` you pushed over DHCP never met a tunnel, and every conntrack zone lived
on the same kernel.

**Lab 7** adds a **second chassis**. You'll watch OVN build a real Geneve
overlay, see the router, DHCP server and security groups follow each port to
whichever host it lands on — without changing a single NB row.

The remaining native services — **OVN DNS** and the **metadata** data-path
(`localport` + `169.254.169.254`) that cloud-init depends on — are covered in
a later lab.

### Suggested Further Learning

- [ ] Read the `Logical_Router`, `DHCP_Options`, `ACL` and `Port_Group`
      sections of `man 5 ovn-nb`.
- [ ] On a real OpenStack cloud, run `ovn-nbctl list Port_Group` and find
      `neutron_pg_drop` and the group for your default security group.
- [ ] Add logging to an ACL (`ovn-nbctl --log --severity=info acl-add ...`)
      and watch the verdicts in `ovn-controller.log`.

---

*Lab 6 — OpenStack Networking Workshop*
