# Node Networking — Dual-NIC Deployment, Interface Groups, VIPs, and Inbound DNS

## Overview

This document describes the confirmed-working workflow for deploying IBM Storage
Defender Data Protect (Cohesity Virtual Edition) with two network interfaces per
node: a primary NIC (`bond0` / `ens256`) for cluster traffic and a secondary NIC
(`bond1` / `ens161`) for backup/replication traffic.

Interface groups, VIPs, and Inbound DNS zones are managed by the
`dataprotect_node_networking` Terraform resource in
[`cluster_init/node_networking.tf`](../defender_dp_vmware_cluster/cluster_init/node_networking.tf).

---

## Deployment Architecture

```
┌─────────────────────────────────────────────────────┐
│  Phase 1 — vm_deploy                                │
│  vsphere_virtual_machine × 3                        │
│    NIC1: bond0 / ens256 → dport-vlan3 (primary)     │
│    NIC2: bond1 / ens161 → dport-vlan7 (secondary)   │
│    OVA firstboot auto-creates bond0 and bond1       │
└───────────────────┬─────────────────────────────────┘
                    │  depends_on
┌───────────────────▼─────────────────────────────────┐
│  Phase 2 — cluster_init                             │
│  dataprotect_cluster                                │
│  dataprotect_node_networking × 2 (intf_group1/2)    │
└─────────────────────────────────────────────────────┘
```

**Key fact:** The Cohesity OVA already contains both `bond0` and `bond1` definitions.
The OVA firstboot script **auto-creates `bond1`** from `ens161` when the secondary NIC
is present at boot. No `POST /v2/network/bonds` is required — bonds cannot be created
via REST on a formed cluster anyway.

---

## VM Deployment (`vm_deploy/main.tf`)

### How NIC-to-portgroup mapping works (provider source confirmed)

When `clone.template_uuid` is a Content Library item, the vsphere provider calls
`MapNetworkDevices()` which reads the `ovf_mapping` attribute from **each `network_interface`
block** and builds `NetworkMappings{Key: ovf_mapping, Value: network_id}`. This is sent
to `DeployLibraryItem` (the vCenter REST `/api/` path).

**`ovf_network_map` in `clone {}` is irrelevant for this path** — it is only read by
the `ovf_deploy` resource (`d.Get("ovf_deploy.0.ovf_network_map")`). Setting it has
no effect when deploying from a Content Library item via `clone {}`.

The `ovf_mapping` value must match the OVA's `NetworkSection` network name exactly:
- `"DataNetwork"` → NIC1 (`ens256`) → `bond0` (primary)
- `"SecondaryNetwork"` → NIC2 (`ens161`) → `bond1` (secondary)

### Current configuration (all vCenter versions)

```hcl
# Primary NIC — ovf_mapping must match the OVA NetworkSection name exactly.
network_interface {
  network_id   = data.vsphere_network.frontend.id
  adapter_type = "vmxnet3"
  ovf_mapping  = "DataNetwork"
}

# Secondary NIC (only when enable_secondary_network = true)
dynamic "network_interface" {
  for_each = var.enable_secondary_network ? [1] : []
  content {
    network_id   = data.vsphere_network.secondary[0].id
    adapter_type = "vmxnet3"
    ovf_mapping  = "SecondaryNetwork"
  }
}

clone {
  template_uuid = data.vsphere_content_library_item.ova_item.id
  # ovf_network_map has no effect on the Content Library deploy path.
  ovf_network_map = {}
}

lifecycle {
  ignore_changes = [
    extra_config,       # guestinfo.ovfEnv: written once at clone, not re-applied
    clone,              # clone block only relevant at deploy time
    network_interface,  # prevent drift after OVA firstboot interface reconfiguration
  ]
}
```

### Why earlier workarounds failed

| Attempt | Why it failed |
|---|---|
| `ovf_network_map = {}` + 1 NIC block | `ovf_network_map` not read on Content Library path; 1 NIC block meant secondary NIC landed on wrong portgroup |
| Named `ovf_network_map = {"DataNetwork":…, "SecondaryNetwork":…}` | Same — `ovf_network_map` not read on this path at all; 2 NIC blocks with empty `ovf_mapping` still produced duplicate `Key:""` entries → HTTP 400 |
| `ovf_mapping` per NIC block | ✅ **This is the correct attribute** — read by `MapNetworkDevices()` → unique keys in `NetworkMappings` → HTTP 200 |

---

## Interface Groups (`cluster_init/node_networking.tf`)

### Resource: `dataprotect_node_networking`

One resource instance manages one **interface group** across all nodes. The current
deployment configures two groups:

| Resource | Group | Bond | Network | Role |
|---|---|---|---|---|
| `dataprotect_node_networking.intf_group1` | `intf_group1` | `bond0` | `10.33.3.0/24` | Primary |
| `dataprotect_node_networking.intf_group2` | `intf_group2` | `bond1` | `10.33.7.0/24` | Secondary |

**Important:** `intf_group1` is auto-created by the cluster formation process. The
provider adopts it via PUT — the Create operation is a no-op for this group. The
Delete is also a no-op (Cohesity does not allow deleting the primary interface group).

### Runtime confirmed facts

- Interface group endpoints require a **formed cluster**. Free (pre-cluster) nodes
  return HTTP 403 on these endpoints.
- Always declare `depends_on = [dataprotect_cluster.cluster]` on interface group resources.
- `PUT /v2/network/interface-groups/{name}` returns HTTP 500 "no changes made" when
  the config is already identical — the provider handles this as success (falls back to GET).
- **Do not hardcode `expected_mac`** in `node_networking.tf` — VMware assigns a new MAC
  on every fresh VM deploy. Leave `expected_mac` out entirely to skip MAC validation.

---

## VIPs and Inbound DNS

VIPs and Inbound DNS zones are configured inside the optional `cluster_vips` block
of each `dataprotect_node_networking` resource. This maps to
**Settings → Networking → VIPs** in the Cohesity UI.

### How it works

- A VIP (Virtual IP) is a shared IP address that floats across all nodes in an
  interface group. Clients connect to the VIP rather than individual node IPs.
- **Multiple VIPs** per interface group are supported — add multiple entries to `ips`.
  All VIPs in a group share a single `fqdn`/`hostname` (API limitation, see below).
- **Inbound DNS zones** tell the cluster which DNS zones it is authoritative for.
  External DNS servers delegate queries for those zones to the cluster VIP. This
  is the "Inbound DNS" section visible in the UI when you click a VIP row.

### API used — v1 only (CONFIRMED 7.4.x)

The provider uses the **v1 public API** for all VIP operations. The v2
`/network/vlans` endpoint returns HTTP 500 for VID-0 (native VLAN) writes on
Cohesity 7.4.x and is **not used**.

| Operation | Endpoint | Notes |
|---|---|---|
| Read VIP | `GET /irisservices/api/v1/public/vlans/{ifaceGroupName}` | Path accepts string name e.g. `intf_group1.0` |
| List all VIPs | `GET /irisservices/api/v1/public/vlans` | Returns array; all native VLANs have `"id":0` |
| Create or update | `PUT /irisservices/api/v1/public/vlans/0` | Upsert — works for both create and update |
| Clear VIPs | `PUT /irisservices/api/v1/public/vlans/0` with `ips:[]` | DELETE is forbidden — see below |

### Critical API constraints (confirmed live against 7.4.x)

| Constraint | Detail |
|---|---|
| **DELETE is forbidden for native VLANs** | `DELETE /public/vlans/0` returns `400 "Can't delete primary vlan tagged interface for vlan-id 0"` regardless of path or query params. The VLAN entry cannot be removed — only its IPs can be cleared via PUT. |
| **DNS zones must be cleared atomically with IPs** | Sending `ips:[]` while `dnsDelegationZones` still references removed VIPs returns `400 KValidationError: "VIP X is not configured on vlan interface..."`. Both must be zeroed in the **same PUT request**. |
| **`fqdn` is shared across all VIPs** | The API has a single `hostname` field per VLAN entry. All IPs in `ips` share one FQDN. The UI displays one row per VIP but they all have the same hostname. Per-VIP FQDNs are **not supported** by the API. |
| **All native VLANs return `"id":0`** | Every interface group's native VLAN has `id:0`. `DELETE /public/vlans/{id}` accepts int32 only, making `0` ambiguous across multiple groups. `?interface-group=` query param is required but even that returns 400 — DELETE simply does not work for VID-0. |
| **`dns_delegation_zones` order is non-deterministic** | The API may return zones in a different order each time. The provider uses `TypeSet` (not `TypeList`) with a hash keyed on zone `name` to prevent spurious drift. |

### Provider reconcile logic

The provider's `reconcileVIPs` function uses the following decision tree on every
Create and Update:

```
cluster_vips block absent       → ClearClusterVlanIPs: PUT ips:[], dnsDelegationZones:[]
cluster_vips.ips = []           → ClearClusterVlanIPs: PUT ips:[], dnsDelegationZones:[]
                                   (zones cleared atomically — avoids KValidationError)
cluster_vips.ips non-empty      → UpsertClusterVlan: PUT with full params
```

The Read function always reflects the live API state into Terraform state:
- **IPs present in live API** → sets `cluster_vips` block with live values
- **IPs empty in live API** → explicitly sets `cluster_vips = []` in state
  (never skipped — ensures Terraform detects out-of-band drift and re-applies)

### VIP field mapping

| `terraform.tfvars` field | API field | UI label | Description |
|---|---|---|---|
| `ips` | `ips` | VIP Address | Floating IP address(es). Multiple IPs share the same `fqdn`. Must be on the same subnet as node IPs. |
| `subnet` | `subnet.ip` + `subnet.netmaskBits` | Subnet | CIDR notation e.g. `10.33.7.0/24`. |
| `fqdn` | `hostname` | FQDN | Single hostname for all VIPs in this group. |
| `gateway` | `gateway` | Gateway | Default gateway for this subnet. |

### Inbound DNS zone field mapping

Each entry in `dns_delegation_zones` maps directly to one row in the
**Add Inbound DNS** dialog in the UI:

| `terraform.tfvars` field | API field | UI label | Description |
|---|---|---|---|
| `name` | `dnsZoneName` | Zone Name | The DNS zone the cluster serves (e.g. `backup.oslo.forum.ibm.com`). |
| `dns_zone_vips` | `dnsZoneVips` | DNS Server VIPs | The cluster VIP that answers DNS queries. Must be a VIP already in `ips`. |
| `dns_zone_resolved_vips` | `dnsZoneResolvedVips` | Resolved VIPs | The VIP(s) returned in DNS answers. Typically same as `dns_zone_vips`. |

### terraform.tfvars examples

```hcl
# Single VIP, no zones
intf_group1_vips = {
  ips                  = ["10.33.3.35"]
  subnet               = "10.33.3.0/24"
  fqdn                 = "10.33.3.30"
  gateway              = "10.33.3.1"
  dns_delegation_zones = []
}

# Multiple VIPs — all share the same fqdn (API limitation)
intf_group1_vips = {
  ips                  = ["10.33.3.35", "10.33.3.36"]
  subnet               = "10.33.3.0/24"
  fqdn                 = "10.33.3.30"
  gateway              = "10.33.3.1"
  dns_delegation_zones = []
}

# VIP with Inbound DNS zones
intf_group2_vips = {
  ips     = ["10.33.7.137"]
  subnet  = "10.33.7.0/24"
  fqdn    = "defender-cluster.oslo.forum.ibm.com"
  gateway = "10.33.7.1"
  dns_delegation_zones = [
    {
      name                   = "backup.oslo.forum.ibm.com"
      dns_zone_vips          = ["10.33.7.137"]
      dns_zone_resolved_vips = ["10.33.7.137"]
    },
    {
      name                   = "archive.oslo.forum.ibm.com"
      dns_zone_vips          = ["10.33.7.137"]
      dns_zone_resolved_vips = ["10.33.7.137"]
    }
  ]
}

# Disable VIPs entirely (clear IPs and zones atomically)
intf_group1_vips = {
  ips                  = []
  subnet               = "10.33.3.0/24"
  fqdn                 = "10.33.3.30"
  gateway              = "10.33.3.1"
  dns_delegation_zones = []   # zones are cleared together with IPs — no need to remove separately
}
```

### Constraints and behaviour

- You **do not** need to remove DNS delegation zones before removing VIPs. Setting
  `ips = []` clears both IPs and zones atomically in a single API call.
- `dns_zone_vips` must be a VIP already in `ips`. The API returns HTTP 400 if you
  reference a VIP from another interface group.
- All VIPs in a single `cluster_vips` block share one `fqdn`. If you need different
  hostnames for different VIP addresses, that requires separate VLAN entries (tagged
  VLANs with non-zero IDs) — not supported by this resource.
- To remove all zones but keep VIPs, set `dns_delegation_zones = []` and leave `ips`
  populated.

---

## Full Deployment Workflow

```bash
cd defender_dp_vmware_cluster

# Phase 1: deploy VMs (both NICs)
./deploy.sh vms

# Phase 2: form cluster + configure interface groups + VIPs
TF_VAR_admin_password=admin ./deploy.sh cluster

# After changing the admin password in the Cohesity UI:
TF_VAR_admin_password=<new-password> ./deploy.sh cluster
```

After a fresh deploy the interface state should be:

| Node IP | bond0 (intf_group1) | bond1 (intf_group2) |
|---|---|---|
| `10.33.3.30` | `10.33.3.30` (VIP: `10.33.3.35`) | `10.33.7.120` |
| `10.33.3.31` | `10.33.3.31` | `10.33.7.121` |
| `10.33.3.33` | `10.33.3.33` | `10.33.7.122` |

---

## Clearing Stale State Before a Fresh Redeploy

If `cluster_init/` state still references a destroyed cluster, clear it before
running `./deploy.sh cluster`:

```bash
cd defender_dp_vmware_cluster/cluster_init
terraform state rm dataprotect_node_networking.intf_group2[0]
terraform state rm dataprotect_node_networking.intf_group1
terraform state rm dataprotect_cluster.cluster
```

---

## API Surface

| Operation | Endpoint | Notes |
|---|---|---|
| Free-node discovery | `GET /v2/clusters/nodes/free` | Use unfiltered; `?ips=` excludes the connected node |
| Interface discovery | `GET /v2/network-interfaces?nodeId={id}` | `nodeId` required for per-node IP detail |
| List interface groups | `GET /v2/network/interface-groups` | Valid post-cluster only |
| Create interface group | `POST /v2/network/interface-groups` | Valid post-cluster only |
| Update interface group | `PUT /v2/network/interface-groups/{name}` | Returns 500 on no-op — handled as success |
| Delete interface group | `DELETE /v2/network/interface-groups/{name}` | `intf_group1` cannot be deleted |
| Get VIP entry | `GET /irisservices/api/v1/public/vlans/{ifaceGroupName}` | e.g. `intf_group1.0` — VID 0 = native VLAN |
| Create or update VIP | `PUT /irisservices/api/v1/public/vlans/0` | Upsert; body includes `ifaceGroupName` and `dnsDelegationZones` |
| Clear VIPs | `PUT /irisservices/api/v1/public/vlans/0` with `ips:[]` | Must also send `dnsDelegationZones:[]` in the same request |
| Delete VIP | ❌ **Not supported** | `DELETE /public/vlans/0` returns `400 "Can't delete primary vlan tagged interface"` |

---

## Known Limitations

### Bond operations are cluster-init only

The OVA bakes in `bond0` and `bond1`. The `POST /v2/network/bonds` endpoint is
documented as "only valid before the node joins a cluster." In practice, bonds
are auto-configured by the OVA firstboot script — no explicit bond creation is
needed or performed by this IaC project.

### intf_group1 cannot be deleted

Cohesity auto-creates `intf_group1` during cluster formation and does not allow
deleting it via REST. The `dataprotect_node_networking` Delete operation for
`intf_group1` is intentionally a no-op.

### Native VLAN (VID-0) entries cannot be deleted

`DELETE /public/vlans/0` is rejected with `400 "Can't delete primary vlan tagged
interface for vlan-id 0"`. The VLAN entry persists permanently; only its `ips` and
`dnsDelegationZones` can be cleared. The provider uses `PUT` with empty arrays for
the "remove VIPs" operation.

### v2 VLAN API is broken for native VLANs on 7.4.x

`PUT /v2/network/vlans/{name}` returns HTTP 500 for VID-0 (native VLAN) entries.
The provider uses `PUT /irisservices/api/v1/public/vlans/0` (v1 API) instead,
which works correctly for both create and update.

### Per-VIP FQDNs are not supported

The v1 VLAN API has a single `hostname` field per VLAN entry, shared across all IPs
in the `ips` array. The UI displays one row per VIP address but they all map to the
same hostname. If different VIP addresses require different FQDNs, separate VLAN
entries with distinct VLAN IDs are required — this is not supported by the current
`dataprotect_node_networking` resource.

### MAC addresses change on every fresh VM deploy

VMware assigns new MAC addresses when VMs are recreated. Do **not** hardcode
`expected_mac` values in `node_networking.tf` — they will cause the apply to fail
after any VM redeploy. Omit `expected_mac` entirely in automated deployments.

### Interface groups require a formed cluster

`GET/POST/PUT/DELETE /v2/network/interface-groups` all return HTTP 403 on free
(pre-cluster) nodes. Always apply `cluster_init/` after the cluster is formed.
