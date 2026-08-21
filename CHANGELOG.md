# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

---

## [2.5.3] — 2025-08-21

### Fixed

#### Provider build — `CGO_ENABLED=0` enforced in `Makefile` and `build.sh`

The GitHub Actions release workflow (`make build`) ran on Ubuntu (glibc 2.34) without
`CGO_ENABLED=0`, producing a **dynamically linked** binary. This binary failed on
RHEL 8 / glibc 2.28 with:

```
Failed to read any lines from plugin's stdout
```

Fixed by setting `export CGO_ENABLED := 0` in the Makefile and `CGO_ENABLED=0` in
`build.sh` and `install-provider.sh --build`. All four platform binaries are now
fully **statically linked** — no glibc dependency, runs on any Linux distribution.

`-trimpath` also added to all build paths to produce reproducible binaries.

#### `install-provider.sh --build` — fails fast when `go` is not in PATH

Previously, if `go` was not installed on the target machine, the `go build` subshell
exited silently and the script fell through to `--local`, installing whatever stale
binary was already in `dist/` without any error message.

Now emits a clear error and exits immediately:
```
ERROR: 'go' not found in PATH — cannot use --build on this machine.
       Copy a pre-built binary to dist/ and use --local instead.
```

#### `bootstrap.sh` — switched from per-file downloads to single repo ZIP

Previously downloaded 19 individual files via `raw.githubusercontent.com`. Any new
file added to the repo required a manual update to `bootstrap.sh`.

Now downloads the repo as a single ZIP (`/archive/refs/heads/main.zip`) — one request,
always in sync with `main`. Extracts `install-provider.sh` and `defender_dp_vmware_cluster/`
into the current directory, skipping state files and provider caches.

#### `bootstrap.sh` — govc installed automatically

`govc` is now downloaded and installed to `/usr/local/bin/govc` during bootstrap.
Without `govc`, all vCenter object lookups in the pre-flight validation script fail
with `[FAIL] govc not found in PATH`. Pass `--skip-govc` to skip.

#### README — RHEL 8 Terraform install instructions fixed

`dnf config-manager --add-repo <URL>` truncates the `.repo` suffix, creating a broken
repo entry (`hashicorp.rep`) that returns 404 on `repomd.xml`. Fixed to download the
`.repo` file directly with `curl`:
```bash
curl -fsSL https://rpm.releases.hashicorp.com/RHEL/hashicorp.repo \
  -o /etc/yum.repos.d/hashicorp.repo
dnf install -y terraform unzip
```

#### CI — `peter-evans/create-pull-request` upgraded from `v6` to `v7`

`v6` targets Node.js 20 which is deprecated on GitHub Actions runners (forced to Node 24).
Updated to `v7` which natively targets Node.js 24.

---

## [2.5.2] — 2025-08-18

### Added

#### Provider — `dataprotect_static_route` resource (`resource_static_route.go`)

New resource that manages static routes on the cluster via `POST /v2/network/routes`.
One Terraform resource instance = one static route. All fields are `ForceNew` to match
the Cohesity UI behaviour (Add / Delete only — no Edit action exists).

| Attribute | Type | Notes |
|-----------|------|-------|
| `interface_group` | Required | Interface group name, e.g. `"intf_group1"` |
| `destination_network` | Required | CIDR notation, e.g. `"0.0.0.0/0"` |
| `next_hop` | Required | Gateway IP address |
| `description` | Optional | Written once at creation; changing it alone does **not** trigger destroy+recreate (see below) |
| `route_id` | Computed | Server-assigned ID; mirrors `id` for visibility in state |

**Adopt-or-create:** if `POST /network/routes` returns `500 Route already exists` (e.g. the
default gateway created at cluster formation), the provider finds the existing route by
`interfaceGroup` + `destinationNetwork` and adopts its server-assigned ID into state — no
error, no cluster change.

**Protected-delete:** if `DELETE /network/routes/{id}` returns `500 Removal of IPv4 default
route is not allowed`, the provider removes the route from Terraform state only — the route
remains on the cluster.

**Description drift:** the API omits `description` for routes that have none. The Read
function only syncs `description` from the API when the API returns a non-empty value,
preventing a ForceNew destroy+recreate loop on every apply when the route has no description.

#### `cluster_init/static_routes.tf` — static route resource block

`for_each` resource block iterating `var.static_routes`. Routes are keyed by
`"<interface_group>:<destination_network>"` so each route is tracked independently.

#### `cluster_init/variables.tf` — `static_routes` variable

Typed `list(object)` variable for static route declarations. Defaults to `[]`
(no routes managed). Added as a pass-through stub in `vm_deploy/variables.tf` to
suppress "undeclared variable" warnings when using the shared `terraform.tfvars`.

#### `terraform.tfvars` — `static_routes` example block

Commented example showing two routes (one per interface group).

### Fixed

#### Provider — `UpsertClusterVlan` stale-version retry (`rest.go`)

When `intf_group1` and `intf_group2` VIP configuration runs in parallel during a fresh
deploy, both `PUT /public/vlans/0` calls read the same cluster config version and the
second loses the optimistic-lock race with `500 KClusterConfigServiceError: stale version`.

Fixed by wrapping the PUT in a retry loop (up to 3 attempts, `3s × attempt` backoff).
A retry re-reads the updated version from the server and succeeds on the next attempt.

#### Provider — `resourceNodeNetworkingDelete` rejects undeletable interface groups (`resource_node_networking.go`)

The API refuses to delete interface groups that carry a live static node IP (the
secondary-NIC address assigned at cluster formation):
`"intf_group2 cannot be modified. Unconfigure static IP on bond1 on node X first."`

These groups (like `intf_group1`'s "system default" refusal) are cluster-lifetime objects
removed automatically when the cluster is destroyed. The provider now silently removes
them from Terraform state on either error, matching the existing behaviour for `intf_group1`.

---

## [2.5.1] — 2025-08-17

### Changed

#### Dependency upgrades — `go.mod`

Bumped all direct and indirect Go module dependencies to their latest available
versions. No provider schema, resource, or API behaviour changes.

| Module | Old | New |
|--------|-----|-----|
| `hashicorp/terraform-plugin-sdk/v2` | v2.34.0 | v2.40.1 |
| `hashicorp/terraform-plugin-log` | v0.9.0 | v0.11.0 |
| `hashicorp/terraform-plugin-go` | v0.23.0 | v0.31.0 |
| `hashicorp/go-plugin` | v1.6.0 | v1.8.0 |
| `hashicorp/hcl/v2` | v2.20.1 | v2.24.0 |
| `hashicorp/terraform-registry-address` | v0.2.3 | v0.5.0 |
| `hashicorp/terraform-svchost` | v0.1.1 | v0.2.1 |
| `hashicorp/go-hclog` | v1.5.0 | v1.6.3 |
| `hashicorp/go-version` | v1.6.0 | v1.9.0 |
| `hashicorp/yamux` | v0.1.1 | v0.1.2 |
| `hashicorp/go-cty` | v1.4.1 (pseudo) | v1.5.0 |
| `zclconf/go-cty` | v1.14.4 | v1.19.0 |
| `google.golang.org/grpc` | v1.63.2 | v1.83.0 |
| `google.golang.org/protobuf` | v1.34.0 | v1.36.12 |
| `golang.org/x/crypto` | v0.54.0 | v0.55.0 |
| `golang.org/x/net` | v0.56.0 | v0.58.0 |
| `golang.org/x/mod` | v0.37.0 | v0.40.0 |
| `golang.org/x/tools` | v0.47.0 | v0.49.0 |
| `fatih/color` | v1.16.0 | v1.19.0 |
| `agext/levenshtein` | v1.2.2 | v1.2.3 |
| `mattn/go-colorable` | v0.1.13 | v0.1.15 |
| `mattn/go-isatty` | v0.0.20 | v0.0.24 |
| `oklog/run` | v1.0.0 | v1.2.0 |

---

## [2.5.0] — 2025-08-17

### Added

#### Provider — `dataprotect_node_networking` resource (`resource_node_networking.go`)

New Terraform resource that manages Cohesity cluster **interface groups** via the v2 REST
API. Enables full programmatic control over post-cluster network configuration including
bonding mode, VIPs, and Inbound DNS delegation zones.

**Resource model:** one `dataprotect_node_networking` = one interface group spanning all
cluster nodes. Matches the actual API shape: `InterfaceGroupParams.nodeInterfaceParams[]`.

- `intf_group1` (primary — `bond0` / `ens256`): auto-created by the cluster on formation;
  resource adopts it via `PUT` rather than `POST` to avoid "already belongs to interface
  group" 500 errors.
- `intf_group2` (secondary — `bond1` / `ens161`): created with `POST` when
  `enable_secondary_network = true`; requires a secondary NIC provisioned in `vm_deploy`.
- **Cluster VIPs** — optional `cluster_vips` block per group; manages native VLAN 0
  via `PUT /irisservices/api/v1/public/vlans/0`. Supports `fqdn`, IP list, subnet CIDR,
  gateway, and Inbound DNS delegation zones.
- **Inbound DNS delegation zones** — `dns_delegation_zones` block inside `cluster_vips`;
  zone name and VIP list per zone. Uses `TypeSet` with FNV hash for stable ordering.
- MAC address validation via `GET /v2/network-interfaces?nodeId=`.
- Node ID resolution from IP addresses via `GET /v2/clusters/nodes`.
- `depends_on dataprotect_cluster` enforced — interface group endpoints return HTTP 403
  on free (pre-cluster) nodes.

**New REST client functions added to `client/rest.go`:**
`GetNetworkInterfaces`, `GetInterfaceGroups`, `CreateInterfaceGroup`,
`UpdateInterfaceGroup`, `DeleteInterfaceGroup`, `GetClusterVlan`, `UpsertClusterVlan`,
`ClearClusterVlanIPs`, `CreateBond`.

**New types added to `client/rest.go`:**
`NetworkInterfaceInfo`, `NodeInterfacesResponse`, `ClusterInterfacesResponse`,
`NodeInterfaceParams`, `BondInterfaceNetworkParams`, `InterfaceGroupNetworkParams`,
`InterfaceGroupParams`, `InterfaceGroup`, `InterfaceGroupsResponse`,
`ClusterVlanParams`, `DnsDelegationZone`.

Registered in `provider.go` alongside `dataprotect_cluster`.

---

#### `cluster_init/node_networking.tf` — interface group configuration

New Terraform configuration file in the `cluster_init` module:

- `dataprotect_node_networking.intf_group1` — manages the primary bond (`bond0`). Adopted
  via PUT on first apply; subsequent applies are idempotent (`terraform plan = No changes`).
- `dataprotect_node_networking.intf_group2` — manages the secondary bond (`bond1`). Only
  created when `enable_secondary_network = true`; uses `count` to conditionally include it.
- Both resources support optional `cluster_vips` and `dns_delegation_zones` dynamic blocks.
- New pass-through `cluster_init` variables: `cluster_vips`, `intf_group1_vips`,
  `intf_group2_vips`, `enable_secondary_network`.

---

#### `vm_deploy/scripts/deploy_vm_govc.sh` — govc-based OVA deployment

New script for deploying a single Cohesity node OVA via `govc library.deploy`:

- **Idempotent** — checks whether the VM already exists by name before deploying; exits
  cleanly if the VM is already present (safe to re-run on partial failures).
- Generates an OVF import spec JSON with `PropertyMapping` entries for `dataIp`,
  `dataNetmask`, `dataGateway`, and secondary IPs when `enable_secondary_network = true`.
- Handles `NetworkMapping` for both the primary port group and the secondary port group.
- Supports placement options: VM folder, resource pool, datastore.
- Retrieves the VM UUID after deploy with retry logic (newly provisioned VMs may not be
  immediately visible in the vCenter inventory).
- Invoked by a `null_resource` local-exec provisioner in `vm_deploy/main.tf`.

---

#### `vm_deploy/scripts/get_vm_uuid.sh` — VM UUID lookup via govc

New external data source script:

- Reads JSON from stdin: `vm_name`, `datacenter`, `vcenter_server`, `vcenter_user`,
  `vcenter_password`, `insecure`.
- Sets govc environment variables and queries `govc vm.info -json`.
- Handles both old (uppercase: `VirtualMachines`, `Config`) and new (lowercase:
  `virtualMachines`, `config`) govc JSON output schemas for cross-version compatibility.
- Returns `{ "uuid": "...", "vm_path": "..." }` on stdout for Terraform `external` data
  source consumption.
- Invoked in `vm_deploy/main.tf` to supply the VM UUID to dependent resources.

---

#### `docs/node_networking.md` — dual-NIC deployment reference guide

New documentation covering the complete dual-NIC workflow:

- Phase 1 (`vm_deploy`) and Phase 2 (`cluster_init`) networking architecture with ASCII
  diagram.
- Confirmed API constraints: `DELETE` forbidden on native VLANs (VID-0); DNS zones and IPs
  must be cleared atomically; `fqdn` shared across all VIPs in a group (API limitation);
  `dns_delegation_zones` order non-deterministic (TypeSet with name hash).
- MAC address behaviour on fresh VM re-deploy (`expected_mac` intentionally omitted).
- Interface group 403 behaviour on free nodes before cluster formation.
- Full list of API endpoints used and their semantics.

---

### Changed

#### `vm_deploy/main.tf` — extended for govc-based deploy and dual-NIC support

- `deploy_vm_govc.sh` invoked via `null_resource` local-exec provisioner for OVA
  deployment; replaces the native vsphere provider `clone`-from-content-library path for
  property injection.
- `get_vm_uuid.sh` wired up as an `external` data source to retrieve VM UUID after deploy.
- `ova_item_name` local: ROBO mode falls back to the clustered OVA item name when no
  dedicated ROBO OVA item is supplied.
- Secondary NIC (`ovf_mapping = "SecondaryNetwork"`) attached conditionally via
  `dynamic "network_interface"` block when `enable_secondary_network = true`.
- Disk layout extended: Controller 1 (units 16+) for metadata disks, Controller 2
  (units 32+) for data disks.
- Lifecycle `ignore_changes` hardened to cover `network_interface` for add-node idempotency.

---

#### `vm_deploy/variables.tf` — new variables for secondary network and disk sizing

New variables added:

- `enable_secondary_network` (bool, default `false`) — gates secondary NIC and bond
  creation.
- `secondary_network` — vSphere port group for secondary NIC.
- `secondary_node_ips` — list of IPs for secondary interfaces, one per node.
- `secondary_subnet_mask`, `secondary_gateway` — secondary interface network config.
- `boot_disk_size_gb` (min 100 GiB, default 250 GiB).
- `metadata_disk_count` (1–4, default 1), `metadata_disk_size_gb` (150–1024 GiB,
  default 256 GiB).
- `data_disk_count` (1–8, default 1), `data_disk_size_gb` (150–8192 GiB, default 512 GiB).

---

#### `cluster_init/variables.tf` — new VIP and networking pass-through variables

- `cluster_vips` — optional list of cluster-level VIP IPs for the primary interface group.
- `intf_group1_vips` — VIP configuration block for `intf_group1` (fqdn, ips, subnet,
  gateway, dns_delegation_zones).
- `intf_group2_vips` — VIP configuration block for `intf_group2`.
- `enable_secondary_network` — controls whether `intf_group2` is created.

---

#### `deploy.sh` — hardening and correctness fixes

- `tfvars_get_node_ips` re-implemented using a whole-file DOTALL regex (Python 3) to
  correctly handle both single-line and multi-line `node_ips = [...]` forms. The previous
  line-by-line approach failed to exit the loop on single-line blocks where the opening
  and closing bracket were on the same line.
- `tfvars_add_node` and `tfvars_remove_node` updated to use the same DOTALL whole-file
  pattern, fixing add/remove failures on single-line `node_ips` declarations.
- `run_cluster` changed from `terraform init -upgrade` to `terraform init` to prevent
  re-downloading the locally installed `dataprotect` provider binary and overwriting it
  with a release that may be missing newly added resources.
- `wait_for_node_reachable` polls `GET /v2/clusters/nodes/free` (HTTPS) every 30 s; used
  for both the full-deploy boot wait and the `add-node` new-node readiness check.
- `remove-node` error path now prints manual cancellation instructions for stuck removals,
  including exact `curl` commands to cancel via the REST API.
- `force-destroy-vms` now removes `dataprotect_node_networking` state entries (if present)
  before running `vm_deploy destroy`.

---

#### `docs/ARCHITECTURE.md` — updated to reflect 2.5.0 changes

- Mermaid deployment flowchart updated to show the govc-based OVA deploy path.
- Dual-NIC Phase 1 / Phase 2 sections added.
- `deploy.sh` modes table updated with all current modes.
- `ARCHITECTURE.md` at repository root removed; canonical copy is `docs/ARCHITECTURE.md`.

---

#### `example.tfvars` — updated with secondary network and VIP examples

- Added commented-out secondary network example block.
- Added `intf_group1_vips` example with FQDN, IPs, subnet, and gateway.
- Disk sizing defaults documented inline.


## [2.4.0] — 2025-07-15

### Added

#### ROBO / Single-Node Virtual Edition cluster support

Full end-to-end support for deploying and managing **ROBO (Remote Office/Branch Office)**
single-node Virtual Edition clusters on VMware. Validated on firmware
`7.4_release-20260326_e7bbc9e1` — `terraform plan = No changes` after adoption.

**Provider — new `deployment_mode` schema field (`resource_cluster.go`)**

- `deployment_mode = "robo"` routes cluster creation to the v1 API endpoint
  `POST /irisservices/api/v1/nexus/cluster/virtual_robo_create` directly,
  bypassing the v2 translation layer that leaves `connectedTo = false` for ROBO nodes.
- `deployment_mode = "clustered"` (default) retains existing `POST /v2/clusters` behaviour.
- `ForceNew: true` — switching modes requires a full cluster replacement.
- `ValidateFunc` rejects values other than `"robo"` or `"clustered"` at plan time.

**Provider — `buildRoboCreateRequest` (`resource_cluster.go`)**

Assembles the flat v1 JSON payload confirmed by live UI DevTools capture on 7.4.x:
`clusterName`, `ntpServers`, `dnsServers`, `domainNames`, `clusterGateway`,
`clusterSubnetCidrLen` (dotted-decimal mask), `enableSoftwareEncryption`,
`enableHardwareEncryption`, `rotationalPolicy`, `nodes`, `clusterDomain`, `nodeIp`,
`hostname`, `appsSubnet`, `appsSubnetMask`, `vips`, `enableFipsMode`, `ipPreference`.

Hostname synthesis: if `hostname` equals `node_ips[0]` or contains no `.`,
an FQDN is built from `cluster_name + "." + domain_names[0]` (or `.local` fallback).

**Provider — `CreateRoboCluster` (`client/rest.go`)**

New exported client function that POSTs to the v1 endpoint with a 10-minute HTTP
timeout, captures the response body on non-2xx status, and handles the empty-body
success case (`virtual_robo_create` returns HTTP 200 with no JSON on success).

New types: `RoboNodeParam`, `RoboCreateRequest`, `RoboCreateResponse`.

**Provider — ROBO orphan protection (`resource_cluster.go`)**

`d.SetId("pending")` is set immediately after `CreateRoboCluster` returns without
error. This ensures the resource is persisted in Terraform state even if
`waitForClusterActive` is interrupted during the 25–35 minute OVA boot window.
The real cluster ID overwrites the sentinel once polling completes.

**Provider — DNS response location fix (`resource_cluster.go`, `client/rest.go`)**

`GET /v2/clusters` on a ROBO cluster returns DNS server IPs at the **top-level**
`dnsServerIps` field; clustered VE returns them inside `networkConfig.dnsServerIps`.
`resourceClusterRead` now prefers top-level and falls back to `networkConfig`, so
both modes produce `terraform plan = No changes` without manual state surgery.

`Cluster` struct updated with comments documenting both response locations.

**Provider — polling timeouts increased to 40 minutes**

All three `PollMax` constants (`initialTokenPollMax`, `freeNodePollMax`,
`postCreatePollMax`) raised from 1200 s (20 min) to 2400 s (40 min).
The ROBO OVA consistently takes 25–35 minutes on first boot to start the iris
service; the clustered OVA is faster (~15 min) but uses the same larger timeout
to avoid spurious failures.

**Terraform — OVA selection logic (`vm_deploy/main.tf`)**

New `ova_item_name` local selects the correct OVA per deployment mode:
1. If `deployment_mode = "robo"` and `robo_content_library_item_name` is set → use ROBO OVA.
2. Otherwise → fall back to `content_library_item_name` (clustered editions).

This is critical: the ROBO OVA (`cohesity-esx-7.4_xx.ova`, IBM PA part M12KLEN)
registers its node in the internal ROBO free-node cache at firstboot. The clustered
OVA does not, causing `virtual_robo_create` to fail with
`"Error Required Number of Nodes not present"`.

**Terraform — disk layout covers ROBO (`vm_deploy/main.tf`)**

`needs_extra_disks` local now covers both `"clustered"` and `"robo"` modes.
ROBO single-node VMs receive the full metadata + data disk set (same SCSI
controller layout as clustered). The obsolete `is_clustered` local removed.

**Terraform — new variables**

| Variable | Module | Description |
|---|---|---|
| `robo_content_library_item_name` | `vm_deploy` | Content Library item for the ROBO OVA (M12KLEN) |
| `dataprotect_allow_unverified_ssl` | `cluster_init` | Pass-through to provider `allow_unverified_ssl` |
| `metadata_fault_tolerance` | `vm_deploy` | Pass-through stub (suppresses undeclared-variable warning) |
| `deployment_mode` | `cluster_init` | Deployment mode with `validation` block; default `"clustered"` |

`allow_unverified_ssl` in `cluster_init/main.tf` is now wired from
`var.dataprotect_allow_unverified_ssl` instead of being hardcoded.

**Terraform — `cluster_init/outputs.tf` first-login guide**

`next_steps` output expanded to a 9-step first-login guide covering:
EULA acceptance → Manage on Cluster → Skip licensing → mandatory password
change → `export TF_VAR_admin_password` → `terraform apply` adoption →
idempotency verify.

**Reference files**

- `defender_dp_vmware_cluster/robo.example.tfvars` — full ROBO reference config
  with official sizing from `SetupGuideVirtualEditionVMware.pdf`, OVA part numbers,
  disk constraints, and all required cluster parameters.
- `docs/robo-single-node-cluster-plan.md` — complete root-cause analysis,
  confirmed v1 API payload, OVA part number table, gotchas, and validated
  end-to-end deployment workflow.

#### `validate_vcenter_environment.sh` — disk and subnet checks apply to all modes

Removed the `if [[ "$DEPLOYMENT_MODE" == "clustered" ]]` guards around disk space,
metadata/data disk minimum size checks, and `apps_subnet` validation. Both
`"clustered"` and `"robo"` modes now run the full set of checks — ROBO also
attaches metadata and data disks and requires `apps_subnet`.

### Fixed

#### Provider — ROBO orphan-state risk eliminated
`d.SetId("pending")` is set before `waitForClusterActive` in the ROBO create path
so that a connectivity failure during the 40-minute polling window does not leave
the real cluster orphaned from Terraform state.

#### Provider — `deployment_mode` validated at plan time
`ValidateFunc: validation.StringInSlice(...)` added to the schema field. Previously
an invalid value silently fell through to the clustered branch at runtime.

#### Provider — `NodeConfigParams.IPMIIp` removed
`IPMIIp` was added to `NodeConfigParams` (used for `/v2/clusters` nodeConfigs)
but is not in the v2 spec — strict JSON deserialisers could reject it. The field
belongs only in `RoboNodeParam` where the v1 endpoint explicitly requires it.

#### Security — `dataprotect_allow_unverified_ssl` default restored to `false`
The variable default had been flipped to `true` as a ROBO convenience. This
reintroduced the MITM vulnerability fixed in v2.1.0 (Finding 1). Default is
reverted to `false`; ROBO and lab operators set `true` explicitly in their
`robo.example.tfvars` or `terraform.tfvars`.

#### Hygiene — dead `is_clustered` local removed from `vm_deploy/main.tf`
The local was superseded by `needs_extra_disks` but never deleted.

#### Hygiene — stale `deployment_mode` description corrected in `vm_deploy/variables.tf`
Description previously read `"robo" — No extra disks` which contradicted the
implementation (ROBO attaches the same disk set as clustered).

---

## [2.3.0] — 2025-07-19

### Added

#### `deploy.sh` — `add-node` and `remove-node` operational modes

Two new `deploy.sh` modes automate the full scale-up and scale-down lifecycle without
requiring the operator to manually edit `terraform.tfvars` or chain commands.

**`./deploy.sh add-node <IP>`**

Handles the complete scale-up sequence in one command:

1. Adds the IP to `node_ips` in `terraform.tfvars` (increments `num_nodes` automatically)
2. Deploys the new VM via `vm_deploy`
3. Waits `BOOT_WAIT_SECONDS` (default 600 s) for firstboot
4. Runs `cluster_init` — provider SSH-joins the node via `iris_cli cluster add-nodes`
5. Makes a `.bak` backup of `terraform.tfvars` before editing

Requires: `TF_VAR_vsphere_password`, `TF_VAR_support_password`

> **⚠ SSH disclaimer:** `add-node` uses SSH with the `support` OS user
> (`iris_cli cluster add-nodes`). The `support_password` variable **must be explicitly SET**.
> Before running `add-node`, set the support user's Linux Shell Password in the Cohesity UI:
> **Settings → Access Management → Support tab → Linux Shell Password → Update Password**.
> The provider uses `golang.org/x/crypto/ssh` internally (no `sshpass` binary needed).

**`./deploy.sh remove-node <IP>`**

Handles the complete scale-down sequence in one command:

1. Removes the IP from `node_ips` in `terraform.tfvars` (decrements `num_nodes` automatically)
2. Runs `cluster_init` — provider calls `POST /v2/nodes/{id}/remove` pre-checks, then ejects
   the node and polls `GET /v2/clusters/status` until the drain is complete
3. Destroys the VM via `vm_deploy` only after Cohesity confirms the node is fully ejected
4. Restores `terraform.tfvars` from the `.bak` backup if any step fails

Requires: `TF_VAR_vsphere_password`

> **⚠ Known bug — Node Removal hangs on tested version (7.4_release-20260326_e7bbc9e1)**
>
> `POST /v2/nodes/{id}/remove` via the REST API is used for node removal, but
> `GET /v2/clusters/status` may never clear `currentOperation` from `"NodeRemoval"` to idle
> in the current tested version. The Cohesity API accepts the removal request and the UI may
> show the node as "Removing", but the completion signal (`currentOperation == ""`) is never
> returned, causing the provider's `waitForNodeRemoval` polling loop to block until the 3-hour
> `nodeRemovalPollMax` timeout expires.
>
> **Workaround:** Cancel the in-progress removal via the REST API:
> ```bash
> TOKEN=$(curl -sk -X POST https://<node-ip>/v2/access-tokens \
>   -H 'Content-Type: application/json' \
>   -d '{"username":"admin","password":"<pass>","domain":"LOCAL"}' \
>   | python3 -c 'import sys,json; print(json.load(sys.stdin)["accessToken"])')
> curl -sk -X POST "https://<node-ip>/v2/nodes/<node-id>/remove" \
>   -H "Authorization: Bearer $TOKEN" \
>   -H 'Content-Type: application/json' \
>   -d '{"cancel":true}'
> ```
> Then restore `terraform.tfvars.bak` and retry, or use `./deploy.sh force-destroy-vms`
> if the cluster is unrecoverable.

#### `deploy.sh` — `force-destroy-vms` emergency mode

New emergency destroy mode for when the Cohesity cluster is down or completely unrecoverable:

1. Runs `terraform state rm dataprotect_cluster.cluster` on `cluster_init` — **no API calls
   are made to the cluster** (avoids blocking on a dead provider endpoint)
2. Runs `terraform destroy` on `vm_deploy` to delete all node VMs in vSphere
3. Requires double confirmation (`YES` + `DESTROY`) before executing

Use this when `./deploy.sh destroy` hangs or errors because the cluster is unreachable.
**Do not use on a healthy cluster — data is not drained first.**

#### Node removal pre-checks — `POST /v2/nodes/{id}/remove` with `isValidateOnly: true`

Before committing to a node removal, the provider now calls `POST /v2/nodes/{id}/remove`
with `isValidateOnly: true`. This surfaces space, quorum, and partition check failures
immediately (within seconds) rather than letting a doomed removal run for hours before timing
out. If any pre-check fails, the operation is aborted and the node is **not** marked for removal.

**New client function:** `RunNodeRemovalPreCheck` in `internal/client/rest.go` —
`POST /v2/nodes/{id}/remove` wrapper with `IsValidateOnly: true`; parses
`RemoveNodeResponse.ValidationChecks` and surfaces failures with human-readable messages.

#### `deploy.sh` — `tfvars_add_node` / `tfvars_remove_node` helpers

Python-based in-place `terraform.tfvars` editors that add or remove a node IP from the
`node_ips` block and adjust `num_nodes` atomically. Makes a `.bak` before every edit so
`remove-node` can restore on failure. Uses Python instead of `sed`/`awk` for correct
handling of multi-line HCL array blocks on both macOS and Linux.

### Known Issues

#### Node Removal hangs on firmware 7.4_release-20260326_e7bbc9e1

`POST /v2/nodes/{id}/remove` is accepted by the API but `GET /v2/clusters/status`
`currentOperation` never clears from `"NodeRemoval"` to idle. The `waitForNodeRemoval`
polling loop will run until the 3-hour `nodeRemovalPollMax` timeout. This is a **REST API
bug in the tested firmware version** — it is not a provider defect.

Status: **open** — no workaround at the API level. Cancel and retry as described above.

---

## [2.2.3] — 2025-07-18

### Added

#### `PUT /v2/users/linux-password` — automatic admin password rotation after cluster creation

**Background:** Cohesity sets `forcePasswordChange=true` on the `admin` account immediately
after the first cluster is formed. Every subsequent `POST /v2/access-tokens` call returns
`KValidationError: "The password has expired"` until the password is changed. Previously this
required a manual browser step before Terraform could do anything further.

**Fix:** On the **first successful token** obtained during the `waitForClusterActive` polling
loop, the provider now calls `PUT /v2/users/linux-password` with:

```json
{ "username": "admin", "currentPassword": "admin", "newPassword": "<TF_VAR_admin_password>" }
```

This clears the `forcePasswordChange` flag and the subsequent status polling proceeds normally.
The rotation is skipped when `TF_VAR_admin_password == "admin"` (no-op, not recommended for
production). If the rotation call fails (e.g. the default password was already changed), a
warning is logged and the existing `authPending` / `status=pending_password_change` fallback
handles the situation gracefully.

**Effective create flow:**

```
Step 1  waitForInitialToken     — wait for iris to answer on :443      (≤ 20 min)
Step 2  waitForFreeNodes        — all nodes report as free             (≤ 20 min)
Step 3  POST /v2/clusters       — submit cluster creation
Step 4  waitForClusterActive:
          first token success   → PUT /v2/users/linux-password (once)
          subsequent cycles     → GET /v2/clusters/status until idle   (≤ 30 min)
```

**New client function:** [`UpdateLinuxPassword`](terraform-provider-dataprotect/internal/client/rest.go) —
`PUT /v2/users/linux-password` wrapper with full `UpdateLinuxPasswordRequest` struct matching the
OpenAPI spec. Can also be used standalone to validate a password (`verifyPassword: true`).

### Fixed

#### `install-provider.sh` — stale `.terraform/providers` cache cleared automatically

After each install, the script now `find`-deletes the cached provider binary from all
`.terraform/providers/` directories under the repo so `terraform init` always picks up the
freshly built binary.

---

## [2.2.2] — 2025-07-18

### Fixed

#### `resourceClusterCreate` Step 1 — initial token fetch fails fast on fresh OVA

**Symptom:** Running `./deploy.sh cluster` (or `terraform apply`) immediately after `./deploy.sh vms`
produced:

```
Error: get access token for cluster create: … dial tcp 10.33.3.30:443: connect: connection refused
```

The iris service on a freshly deployed Cohesity OVA takes several minutes to start after the VM
boots. The original code called `GetAccessToken` once and failed immediately on the first
"connection refused". The deploy script's built-in `BOOT_WAIT_SECONDS` (default 600 s) is skipped
when running `cluster` mode directly, and even in `full` mode the wait may not be long enough on
slow vSphere storage.

**Fix:** Replaced the single `GetAccessToken` call with a new `waitForInitialToken` helper that
retries on transient connection errors (connection refused, timeout, TLS not ready) with the same
30 s poll interval and 1200 s deadline used by `waitForFreeNodes`. Permanent auth errors
(`*APIAuthError` — expired password, wrong credentials) still abort immediately.

**Effective retry sequence after `vms` deploy:**

```
Step 1  waitForInitialToken     — retries until iris answers on :443   (up to 20 min)
Step 2  waitForFreeNodes        — retries until all nodes show as free  (up to 20 min)
Step 3  POST /v2/clusters       — single call (nodes are ready at this point)
Step 4  waitForClusterActive    — polls until currentOperation is idle  (up to 30 min)
```

---

## [2.2.1] — 2025-07-18

### Fixed

#### `waitForClusterActive` — token expiry + auth-error abort

Two related failures in the post-create polling loop:

| Bug | Symptom | Fix |
|-----|---------|-----|
| Stale token | Access token obtained before `POST /v2/clusters` expired after ~30 min; every subsequent status poll silently failed auth and retried until `postCreatePollMax` (1800s) | `waitForClusterActive` now accepts `*ProviderMeta` and re-fetches a fresh token at the start of every poll cycle |
| Auth errors treated as transient | Expired/wrong password (`KValidationError`) was indistinguishable from a network error; Terraform retried for hours with zero progress | `GetAccessToken` wraps permanent credential failures in `*APIAuthError`; `waitForClusterActive` calls `client.IsAuthError()` and returns immediately with a message directing the operator to change the password in the Cohesity UI and then run `terraform import` |

**Net result:** a cluster that is up but has an expired `admin` password now causes Terraform to abort within one 30-second poll cycle instead of timing out 30 minutes later.

---

## [2.2.0] — 2025-07-17

Iterative hardening of the `dataprotect` provider based on live deployment testing against a
4-node cluster running firmware `7.4_release-20260326_e7bbc9e1` on vSphere 8.

### Fixed

#### `GET /v2/clusters/nodes/free` — three bugs eliminated

| Bug | Symptom | Fix |
|-----|---------|-----|
| Wrong JSON key | Response decoded to empty list every poll; `waitForFreeNodes` always timed out | `FreeNodesResponse.FreeNodes` → `FreeNodesResponse.Nodes` (spec field is `nodes`) |
| Wrong node IP field | IP never matched even when response was non-empty | Replaced `json:"ip"` with `primaryIPv4Address` + `ips[]` fallback per `FreeNodeInformation` spec |
| `?ips=` filter excluded queried node | Server omits `connectedTo:true` node from filtered results; 3 of 4 nodes perpetually "missing" | Removed filter entirely; fetch all free nodes, match client-side |

#### `POST /v2/clusters` — `enableEncryption` rejected as `false`

The 7.4.x firmware treats `enableEncryption` as a required field and rejects `false` with
`"enableEncryption in body is required"`. The provider now always sends `true` — the field value is
a firmware constraint, not a user choice. Encryption key behaviour is still controlled via
`virtualClusterParams.encryptionConfig`.

#### `waitForClusterActive` — nil/error handling

Errors returned by `GetClusterStatus` were silently swallowed (fell through without sleep or retry).
Now separately handled: errors → retry with progress message; nil status → retry with progress message.

### Added

#### `deploy.sh` — 5 operation modes

`deploy.sh` now accepts an optional first argument:

| Mode | Command | What it does |
|------|---------|--------------|
| full *(default)* | `./deploy.sh` | vm_deploy → boot wait → cluster_init |
| vms | `./deploy.sh vms` | Phase 1 only: deploy VMs via vSphere |
| cluster | `./deploy.sh cluster` | Phase 2 only: run cluster_init (no vSphere credential needed) |
| destroy | `./deploy.sh destroy` | Safe reverse-order teardown: cluster state first, then VMs. Requires `YES` confirmation |
| destroy-vms | `./deploy.sh destroy-vms` | Destroy VMs only. Requires `YES` confirmation |

A tfvars file can be passed as the second argument: `./deploy.sh cluster my-env.tfvars`

#### `waitForFreeNodes` — progress messages and better timeouts

- Timeout increased from 600 s → 1200 s (20 min) — OVA boot + iris startup on slow storage consistently takes 12–15 min
- `progress()` helper: writes a timestamped line to `os.Stderr` every 2 minutes during both polling loops; Terraform streams provider stderr in real time, so messages appear alongside "Still creating…" heartbeats
- Phase 1 (API unreachable): message includes the last connection error
- Phase 2 (API reachable, nodes not free): message shows `ready N/total, still waiting: [IPs]`

#### `waitForClusterActive` — operation name in progress and timeout messages

- Progress message now includes `ClusterStatus.currentOperation` value (e.g. `operation: Create`)
- Timeout error message now includes last operation name for faster diagnosis

#### Bob skill — `.bob/skills/dataprotect-iac/SKILL.md`

A workspace-scoped Bob skill providing instant context on the project architecture, live debugging
commands, known firmware quirks, and workflow guidance. Activates automatically when asking
questions about the cluster deployment.

### Changed

- `cluster_init/variables.tf`: removed `ssh_password` variable (no longer needed for create); added `metadata_fault_tolerance`; `support_password` now Optional with `default = ""`
- `cluster_init/main.tf`: removed `ssh_host`, `ssh_password`, `ssh_wait_max_seconds` resource attributes; added `metadata_fault_tolerance`; `support_password` moved to end with "scale-up only" annotation
- `terraform.tfvars` / `example.tfvars`: removed `TF_VAR_ssh_password` references; updated `hostname` comment to reference REST API
- `README.md`: updated for REST-only create, corrected variable reference (removed `ssh_password`, added `metadata_fault_tolerance`), added `deploy.sh` modes section, added three new troubleshooting entries, corrected pre-flight script path to `_legacy_cluster_create/`
- `ARCHITECTURE.md`: cluster_init phase description updated to reflect REST create
- All 4 pre-built provider binaries rebuilt

### REST API surface confirmed on 7.4.x

| Operation | Method | Endpoint | Notes |
|-----------|--------|----------|-------|
| Auth token | POST | `/v2/access-tokens` | |
| **Create cluster** | **POST** | **`/v2/clusters`** | `enableEncryption` must be `true` on 7.4.x |
| Read cluster | GET | `/v2/clusters` | |
| Update cluster | PUT | `/v2/clusters` | DNS, NTP, domains |
| Poll status | GET | `/v2/clusters/status` | `currentOperation` is CamelCase string |
| List nodes | GET | `/v2/clusters/nodes` | |
| **List free nodes** | **GET** | **`/v2/clusters/nodes/free`** | No `?ips=` filter — use unfiltered |
| Remove node | POST | `/v2/nodes/{id}/remove` | REST — no SSH |

---


## [2.1.0] — 2025-07-15

Replaces the official `cohesity/cohesity` provider with a custom
`ibm-storage-defender/dataprotect` provider that uses `iris_cli cluster create` — the correct
on-premises VMware Virtual Edition command. The NGCE provider used `iris_cli cloud-create` which
fails on-premises with `"This is not a cloud node"`.

### Breaking changes

- `cluster_init/versions.tf` now requires `ibm-storage-defender/dataprotect ~> 1.0`
  instead of `cohesity/cohesity ~> 2.1`
- `cohesity_ngce_cluster` resource replaced by `dataprotect_cluster`
- Provider credentials changed:
  - Removed: `cohesity_node_ip`, `cohesity_username`, `cohesity_password`, `cohesity_support_password`
  - Added: `ssh_password` (default `Cohe$1ty`), `support_password` (required), `admin_password` (default `admin`)
- `metadata_fault_tolerance` and `add_apps` variables removed (NGCE-only; not valid for on-premises VE)
- `cluster_create/` renamed to `_legacy_cluster_create/` and marked deprecated

### Added

#### Custom provider: `terraform-provider-dataprotect`

- New Go Terraform provider at `terraform-provider-dataprotect/` with source path
  `ibm-storage-defender/dataprotect`
- **`dataprotect_cluster`** resource with full CRUD + Import lifecycle:
  - **Create**: SSH to node-01 as `cohesity/Cohe$1ty`; polls `iris_cli cluster status` until
    `"is not part of a cluster"`; runs `iris_cli cluster create` with correct on-premises
    parameters; polls REST `GET /v2/clusters/status` until `currentOperation` is absent/idle;
    stores cluster ID in Terraform state
  - **Read**: REST `GET /v2/clusters` + `GET /v2/clusters/nodes`; populates `cluster_id` and
    `node_ip_map`; on HTTP 404 removes resource from state (triggers re-create on next plan)
  - **Update (node add)**: SSH as `support/<support_password>`; runs
    `iris_cli cluster add-nodes node-ips=<ip1,ip2,...>` (multiple IPs batched in one call)
  - **Update (node remove)**: REST `POST /v2/nodes/{id}/remove` with `{cancel: false}`; nodeId
    from `node_ip_map` in state — **no SSH required for node removal**
  - **Delete**: removes resource from Terraform state only (clusters cannot be safely destroyed
    via API; destroy VMs via `vm_deploy` after running `terraform destroy` on `cluster_init`)
  - **Import**: `terraform import dataprotect_cluster.cluster <node-ip>`
- No `sshpass` dependency — SSH handled by `golang.org/x/crypto/ssh` inside the provider binary
- Two new bug-fixes vs v1.0 `locals.tf`:
  - `enable-software-encryption=true` (was `enable_encryption=true` — wrong flag name)
  - `rotation-period-days=N` (was `encryption-rotation-days=N` — wrong flag name)
- `vips` parameter supported at cluster creation time (no post-create step needed)
- Pre-built binaries in `terraform-provider-dataprotect/dist/` for `linux_amd64`, `linux_arm64`,
  `darwin_amd64`, `darwin_arm64`
- `terraform-provider-dataprotect/build.sh` for cross-compilation
- `install-provider.sh` — installs the correct platform binary into `~/.terraform.d/plugins/`

#### REST API surface (from `cluster_v2_api.yaml`)

All REST operations verified against the live cluster OpenAPI spec at `https://10.33.3.30/docs/api/v2-new`:

| Operation | Method | Endpoint |
|-----------|--------|----------|
| Authentication | POST | `/v2/access-tokens` |
| Read cluster config | GET | `/v2/clusters` |
| Update cluster config | PUT | `/v2/clusters` |
| Poll cluster status | GET | `/v2/clusters/status` |
| List nodes (node_ip_map) | GET | `/v2/clusters/nodes` |
| Remove node | POST | `/v2/nodes/{id}/remove` |

### Removed

- `cohesity/cohesity` provider dependency (`cohesity_ngce_cluster` resource)
- `metadata_fault_tolerance` variable (NGCE-only attribute)
- `add_apps` variable (NGCE-only attribute)

---


## [2.0.0] — 2025-07-14

Major architectural revision. The single monolithic Terraform module is replaced by two
independent modules driven by a single shared `terraform.tfvars`.

### Breaking changes

- Directory layout changed: `cluster_create/` is superseded by `vm_deploy/` and `cluster_init/`
  (the old `cluster_create/` directory is retained for reference but is no longer the active module)
- `issue_cluster_create_cmd`, `post_boot_wait`, `cluster_fqdn`, `cluster_vips`,
  `enable_encryption`, `encryption_rotation_days` variables removed from the active modules
- `sshpass` is no longer a required dependency

### Added

#### Two-module structure

- **`vm_deploy/`** — vSphere-only module. Deploys node VMs from a Content Library OVA.
  Unchanged VM deployment logic; `vsphere_virtual_machine`, disk layout, OVF env injection
  all preserved from v1.0.0.
- **`cluster_init/`** — cohesity-provider-only module. Creates and manages the Cohesity
  cluster using the official `cohesity/cohesity ~> 2.1` Terraform provider.
  - Uses `cohesity_ngce_cluster` resource with proper CRUD lifecycle
  - Cluster ID stored in Terraform state; drift-detected via `/v2/clusters` REST API on every plan
  - Node add/remove (`terraform apply` with updated `node_ips`) handled natively by the provider
  - Requires `cohesity_support_password` (min 14 chars, complexity enforced by provider)
- **`example.tfvars`** (top-level) — single shared variable file consumed by both modules.
  Terraform silently ignores keys not declared in the active module, so one file drives both.
- **`deploy.sh`** — convenience shell wrapper that runs `vm_deploy` then `cluster_init` in the
  correct order with an appropriate boot-wait between phases.
- Scale-up / scale-down documented with explicit safe ordering: `vm_deploy` first for scale-up;
  `cluster_init` first for scale-down (eject before destroy).

### Removed

- `null_resource.post_boot_commands` — SSH polling loop using `sshpass`
- `null_resource.execute_cluster_create_command` — SSH `iris_cli cluster create` invocation
- `null_resource.print_cluster_create_command` — manual command echo
- `sshpass` binary dependency
- `issue_cluster_create_cmd`, `post_boot_wait`, `cluster_fqdn`, `cluster_vips`,
  `enable_encryption`, `encryption_rotation_days` variables

### Why

The previous `null_resource` + `sshpass` approach had two fundamental problems:
1. `sshpass` exposed the default node password in shell process arguments
2. `null_resource` triggers record intent, not achieved state — a partially failed cluster
   create would leave the resource marked as "created" with no recovery path in Terraform

The `cohesity_ngce_cluster` resource stores the cluster ID in Terraform state and reads live
cluster state via the Cohesity REST API on every `terraform plan`, providing proper idempotency.
The two-module split enforces the correct sequencing for scale operations: VM deployment and
cluster lifecycle are independent concerns with independent state files.

---


## [1.0.0] — 2025-07-10

> **Note:** `metadata_disk_size_gb` default raised from 32 GiB to 200 GiB.
> `iris_cli cluster create` enforces a minimum of 150 GiB for the SSD/metadata disk.
> A `validation` block now rejects values below 150 GiB at `terraform plan` time.

Initial public release of the IBM Storage Defender Data Protect VMware IaC project.

### Tested on

| Component | Version |
|-----------|---------|
| VMware vSphere | 8.0 |
| IBM Storage Defender Data Protect (Cohesity) | 7.4.0 |
| Terraform | ≥ 1.3 |
| VMware vSphere Terraform Provider | 2.16.1 |

### Added

#### Terraform module — `defender_dp_vmware_cluster/cluster_create/`

- **OVF/OVA deployment from vCenter Content Library** — VMs are cloned directly
  from a Content Library item via `vsphere_virtual_machine` (`ovf_deploy` block),
  eliminating the need to run `govc` for every node.
- **OVF environment injection** — per-node network settings (IP, netmask, gateway)
  are injected via `guestinfo.ovfEnv` so the Data Protect firstboot script
  configures networking correctly when deploying from a library clone.
- **Deployment modes** — `clustered` (1-, 3-, 4-node and scale-up) and `robo`
  (one or more ROBO access nodes) are selectable via a single `deployment_mode`
  variable.
- **Automated cluster creation** — when `issue_cluster_create_cmd = true`
  (default), Terraform waits for node readiness and issues the `iris_cli cluster
  create` command over SSH using `sshpass`. Falls back to printing the full manual
  command when disabled.
- **Round-robin datastore assignment** — the `datastore` variable accepts 1 to
  `num_nodes` entries; nodes are assigned to datastores by index modulo list
  length, supporting shared, split, and per-node datastore layouts.
- **Optional VM folder** — `vm_folder` variable causes Terraform to create the
  folder via `vsphere_folder` and place all node VMs inside it.
- **Optional secondary (backend) network** — `enable_secondary_network` attaches
  a second NIC to every node and injects secondary IP settings via OVF environment.
- **Extra disks (clustered mode)** — each clustered node gets one metadata disk
  (default 200 GiB, SCSI unit 15+) and one data disk (default 200 GiB, SCSI
  unit 30+), placed on a separate SCSI controller from the OVA boot disk.
  ROBO nodes receive no extra disks.
- **Resource name prefix validation** — `resource_name_prefix` is validated to
  be 1–30 characters, lowercase alphanumeric + hyphens, start with a letter, and
  not end with a hyphen.
- **Encryption support** — optional software encryption (`enable_encryption`) with
  configurable key rotation period (`encryption_rotation_days`).
- **VIP support** — optional `cluster_vips` list passed to `iris_cli cluster
  create`.
- **Provider pinning** — `vmware/vsphere ~> 2.12` and `hashicorp/null ~> 3.2`
  pinned in `versions.tf`; Terraform `>= 1.3` required.

#### Scripts

- **`cluster_create/scripts/govc_import_ova.sh`** — idempotent per-node OVA
  import helper driven by environment variables from a Terraform `null_resource`
  local-exec block. Skips reimport if the VM already exists.
- **`cluster_create/scripts/validate_vcenter_environment.sh`** — pre-flight
  validation script (16 checks: tool dependencies, vCenter auth, datacenter /
  cluster / host / datastore / network / folder existence, datastore space,
  host memory, vCPU capacity, Content Library item, VM name conflicts, node IP
  availability, gateway, DNS, reverse DNS, NTP, vSwitch promiscuous mode, and
  optional post-boot SSH / `iris_cli` readiness check).

#### Configuration

- **`cluster_create/example.tfvars`** — annotated variable reference file covering
  all inputs for both clustered and ROBO deployments.

#### Documentation

- **`README.md`** — full deployment guide covering prerequisites, OVA download
  with `aria2c`, Content Library upload with `govc`, pre-flight validation,
  variable reference, Terraform run instructions, post-deployment first-login
  steps, and a troubleshooting section with 9 common failure scenarios.
- **`cluster_create/scripts/PREFLIGHT.md`** — standalone reference for the
  validation script, listing all 16 checks, usage options (auto-parse tfvars,
  explicit flags, override individual values, SSH check), exit codes, and
  expected output examples.
- **`vmware-data-protect-plan.md`** — internal design plan documenting the
  architecture decisions, scope, and implementation approach.

---

[2.5.3]: https://github.com/olemyk/ibm-storage-defender-dp-iac/releases/tag/v2.5.3
[2.5.2]: https://github.com/olemyk/ibm-storage-defender-dp-iac/releases/tag/v2.5.2
[2.5.1]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.5.1
[2.5.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.5.0
[2.4.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.4.0
[2.3.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.3.0
[2.2.3]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.2.3
[2.2.2]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.2.2
[2.2.1]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.2.1
[2.2.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.2.0
[2.1.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.1.0
[2.0.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v2.0.0
[1.0.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v1.0.0
