# Custom Terraform Provider Plan: `terraform-provider-dataprotect`

## Overview

Build a custom Terraform provider in Go for **IBM Storage Defender Data Protect (Cohesity VMware
Virtual Edition)** — the on-premises variant that uses `iris_cli cluster create` (not the NGCE
`cloud-create` command used by the official `cohesity_ngce_cluster` resource, which fails with
"This is not a cloud node" because NGCE = Next Generation Cloud Edition, a different product).

The provider lives inside this repo under `terraform-provider-dataprotect/`, is compiled to a
binary, and is distributed via a local filesystem mirror so users don't need Go installed.

**Provider source path:** `ibm-storage-defender/dataprotect`

**Two resources:**
- `dataprotect_cluster` — full CRUD lifecycle for a VMware virtual edition cluster
- `dataprotect_cluster_vip` — manages VIP assignment on an existing cluster

**SSH credentials (confirmed from live cluster):**
- Pre-cluster create: `cohesity` / `Cohe$1ty` — used only during initial `cluster create` via `iris_cli`
- Post-cluster: `support` / `<support_password>` — OS user after cluster forms; hostname changes to `restricted-<cluster-name>-...`
- REST API: `admin` / `admin` — application credentials for `/v2/access-token`

These are three separate credential contexts. The provider uses all three:
- `cohesity` SSH → only for `iris_cli cluster create` (pre-cluster state)
- `support` SSH → for `iris_cli cluster add-nodes` / `node rm` (post-cluster state)
- `admin` REST → for Read, Update (VIPs, DNS, NTP), Delete (state-only)

**Authentication strategy (chosen by user):**
- Create: SSH `cohesity/Cohe$1ty` → `iris_cli cluster create ...`
- Update (nodes): SSH `support/<password>` → `iris_cli cluster add-nodes` / `node rm`
- Read / Update (config) / Delete: REST API `admin/<password>` → `GET/PUT /v2/clusters`

---

## Architecture

```
terraform-provider-dataprotect/
├── main.go                          # provider entry point
├── go.mod / go.sum
├── internal/
│   ├── provider/
│   │   └── provider.go              # provider schema + configure
│   ├── resource_cluster.go          # dataprotect_cluster CRUD
│   ├── resource_cluster_vip.go      # dataprotect_cluster_vip CRUD
│   └── client/
│       ├── ssh.go                   # SSH client (golang.org/x/crypto/ssh)
│       └── rest.go                  # REST client (net/http, JSON)
├── dist/                            # pre-built binaries (committed)
│   └── terraform-provider-dataprotect_<os>_<arch>
└── README.md

defender_dp_vmware_cluster/
└── cluster_init/
    ├── versions.tf    # updated: ibm-storage-defender/dataprotect local mirror
    ├── variables.tf   # updated: ssh_password, admin_password, node_ips, cluster params
    ├── main.tf        # updated: dataprotect_cluster + dataprotect_cluster_vip resources
    └── outputs.tf     # updated: cluster_id, node_ip_map
```

---

## REST API Surface (from Cohesity provider source)

| Operation | Transport | Endpoint / Command | Notes |
|-----------|-----------|---------------------|-------|
| Get token | REST POST | `/v2/access-token` | → `{accessToken}` bearer |
| Read cluster | REST GET | `/v2/clusters` | drift detection on every plan |
| Update config | REST PUT | `/v2/clusters` | name, DNS, NTP, gateway, VIPs |
| Cluster create | SSH `cohesity/Cohe$1ty` | `iris_cli cluster create ...` | pre-cluster only |
| Cluster status | SSH `cohesity/Cohe$1ty` | `iris_cli cluster status` | polling during Create |
| Node add | SSH `support/<support_pwd>` | `iris_cli cluster add-nodes node-ips=...` | ✅ confirmed — SSH only, no REST equivalent |
| Node remove | SSH `support/<support_pwd>` | `iris_cli node rm id=<nodeId>` | nodeId from Read state — SSH only, no REST equivalent |

---

## Sub-Tasks

---

### Sub-Task 1 — Go module scaffold

**Intent:** Create the Go project skeleton with the correct module path, dependencies, and build
toolchain. No provider logic yet — just a compilable empty provider binary.

**Expected Outcomes:**
- `go build ./...` produces a binary at `dist/terraform-provider-cohesity-ve`
- `go test ./...` runs (no tests yet, but does not error)
- `go.mod` pins `github.com/hashicorp/terraform-plugin-sdk/v2 v2.x` and `golang.org/x/crypto`

**Todo List:**
1. Create `terraform-provider-cohesity-ve/` directory
2. Write `go.mod` with module `github.com/ibm-storage-defender/terraform-provider-cohesity-ve`
3. Write `main.go` — minimal provider entry point calling `plugin.Serve`
4. Write `internal/provider/provider.go` — empty provider with schema stubs
5. Run `go mod tidy` to resolve dependencies
6. Run `go build -o dist/terraform-provider-cohesity-ve_$(go env GOOS)_$(go env GOARCH) .`

**Relevant Context:**
- Pattern: same SDK used by official provider (`github.com/hashicorp/terraform-plugin-sdk/v2`)
- SSH library: `golang.org/x/crypto/ssh` (already used in official provider's `ssh_client.go`)
- REST client: `net/http` + `encoding/json` only — no additional HTTP client library needed

**Status:** `[ ] pending`

---

### Sub-Task 2 — REST client (`internal/client/rest.go`)

**Intent:** Implement the Cohesity REST client that handles token auth and the cluster read/update
operations. Used by Read, Update, and Delete lifecycle methods.

**Expected Outcomes:**
- `GetAccessToken(host, username, password, domain) (string, error)` — POST `/v2/access-token`
- `GetCluster(host, token string) (*ClusterInfo, error)` — GET `/v2/clusters`
- `UpdateCluster(host, token string, update ClusterUpdate) error` — PUT `/v2/clusters`
- All functions accept `insecureSkipVerify bool` for self-signed cert environments
- Unit-testable with a mock HTTP server

**Todo List:**
1. Write `internal/client/rest.go` with the three functions above
2. Define `ClusterInfo` struct (id, name, nodeIps, networkConfig.vipHostName,
   networkConfig.manualNetworkConfig.gateway, subnetMask, dnsServers, ntpServers, domainNames)
3. Define `ClusterUpdate` struct (subset of ClusterInfo for mutation)
4. Handle HTTP errors as typed errors that the resource can act on (404 = cluster not found = destroy)
5. Write `internal/client/rest_test.go` with mock server tests for each function

**Relevant Context:**
- Auth pattern copied from official provider's `http_client_v2.go` (fetched above)
- Token endpoint: `POST /v2/access-token` body `{username, password, domain}`
- Response field: `accessToken` string → used as `Authorization: Bearer <token>`
- TLS skip: `&tls.Config{InsecureSkipVerify: true}` in `http.Transport`

**Status:** `[ ] pending`

---

### Sub-Task 3 — SSH client (`internal/client/ssh.go`)

**Intent:** Implement the SSH client that executes `iris_cli` commands on the Cohesity node.
Used only during Create (cluster create + polling) and Update (node add/remove).

**Expected Outcomes:**
- `NewSSHClient(host, user, password string) (*SSHClient, error)` — connects on port 22
- `RunCommand(cmd string) (string, error)` — executes a command, returns combined stdout+stderr
- `WaitForIris(maxWaitSeconds int) error` — polls `iris_cli cluster status` until "not part of a cluster"
- No `sshpass` dependency — uses `golang.org/x/crypto/ssh` password auth only

**Todo List:**
1. Write `internal/client/ssh.go` copying the pattern from the official provider's `ssh_client.go`
   (fetched above) but adapted for our interface
2. Implement `WaitForIris` polling loop (30s interval, configurable max)
3. Implement `RunCommand` with combined stdout+stderr capture

**Relevant Context:**
- Official provider `ssh_client.go` structure already fetched — use same `ssh.ClientConfig` pattern
- `ssh.InsecureIgnoreHostKey()` used for HostKeyCallback (acceptable for this use case)
- Password is the default OVA password `Cohe$1ty` for the `cohesity` user

**Status:** `[ ] pending`

---

### Sub-Task 4 — `cohesity_ve_cluster` resource

**Intent:** Implement the main cluster resource with full CRUD. This is the core of the provider.

**Expected Outcomes:**
- `Create`: SSHs to node-01, polls for iris ready, runs `iris_cli cluster create ...`,
  polls until cluster active, stores cluster ID in state
- `Read`: calls `GET /v2/clusters` via REST, updates state with live values
- `Update`: handles node_ips list changes (add → `iris_cli cluster add-nodes`,
  remove → `iris_cli node rm id=<nodeId>`; reads nodeId from state `node_ip_map`)
- `Delete`: documented as manual-only (clusters cannot be safely deleted via API);
  resource is removed from state only
- `Import`: accepts cluster IP, calls Read to populate state

**Resource schema attributes:**
| Attribute | Type | Required | Computed | Notes |
|-----------|------|----------|----------|-------|
| `node_ips` | list(string) | yes | no | triggers add/remove on change |
| `ssh_host` | string | yes | no | node-01 IP for SSH during create |
| `ssh_password` | string | yes | no | sensitive, default `Cohe$1ty` |
| `admin_password` | string | no | no | sensitive, default `admin` |
| `name` | string | yes | no | cluster name |
| `gateway` | string | yes | no | |
| `subnet_mask` | string | yes | no | |
| `dns_server_ips` | string | yes | no | comma-separated |
| `ntp_servers` | string | yes | no | comma-separated |
| `domain_names` | string | yes | no | comma-separated |
| `apps_subnet` | string | no | no | |
| `apps_subnet_mask` | string | no | no | |
| `enable_encryption` | bool | no | no | default false |
| `encryption_rotation_days` | number | no | no | default 90 |
| `cluster_id` | string | no | yes | set by Create, used as resource ID |
| `node_ip_map` | list(object) | no | yes | node_id → node_ips, set by Read |

**Todo List:**
1. Write `internal/resource_ve_cluster.go` with all 5 lifecycle functions
2. Implement Create with SSH + iris_cli polling (uses Sub-Task 3 SSH client)
3. Implement Read using REST client (Sub-Task 2), handle 404 gracefully
4. Implement Update with diff on node_ips — call add-nodes or node rm as needed
5. Implement Delete as state-only removal with a warning log
6. Implement Importer using Read
7. Register resource in `provider.go`

**Relevant Context:**
- Correct iris_cli create command: `iris_cli cluster create name=... node-ips=... hostname=...
  subnet-gateway=... subnet-mask=... dns-server-ips=... ntp-servers=... domain-names=...
  apps-subnet=... apps-subnet-mask=...` (no `cloud-create`, no `cluster-size=nextGen`)
- node add: `iris_cli cluster add-nodes node-ips=<ip>` (verify this command on live node)
- node remove: `iris_cli node rm id=<nodeId>` (nodeId comes from node_ip_map in state)
- Poll pattern for create: run `iris_cli cluster status`, check for blank `CLUSTER ACTIVE OPERATION`

**Status:** `[ ] pending`

---

### Sub-Task 5 — `cohesity_ve_cluster_vip` resource

**Intent:** Manage VIP assignment on an existing cluster. VIPs are set post-creation via the
REST API (`PUT /v2/clusters` with updated vips array).

**Expected Outcomes:**
- `Create`: calls `PUT /v2/clusters` to set vips list
- `Read`: calls `GET /v2/clusters`, reads vips from `networkConfig.vipHostName`
- `Update`: calls `PUT /v2/clusters` with new vips list
- `Delete`: calls `PUT /v2/clusters` with empty vips list

**Resource schema attributes:**
| Attribute | Type | Required | Notes |
|-----------|------|----------|-------|
| `cluster_node_ip` | string | yes | REST API target (any live node) |
| `admin_password` | string | yes | sensitive |
| `vips` | list(string) | yes | VIP addresses to assign |
| `cluster_id` | string | yes | ties this resource to the cluster |

**Todo List:**
1. Write `internal/resource_ve_cluster_vip.go`
2. Implement CRUD using REST client from Sub-Task 2
3. Register resource in `provider.go`

**Relevant Context:**
- Depends on cluster being fully created (use `depends_on` in cluster_init/main.tf)
- REST `PUT /v2/clusters` body needs the full cluster struct with vips updated

**Status:** `[ ] pending`

---

### Sub-Task 6 — Local filesystem mirror + cluster_init wiring

**Intent:** Configure Terraform to find the local provider binary via a filesystem mirror, and
update `cluster_init/` to use the new resources instead of `cohesity_ngce_cluster`.

**Expected Outcomes:**
- `terraform init` in `cluster_init/` downloads the provider from `~/.terraform.d/plugins/`
- `cohesity_ve_cluster` and `cohesity_ve_cluster_vip` resources resolve correctly
- `terraform plan` produces a valid plan using the new provider
- `example.tfvars` and `terraform.tfvars` updated with new variable names

**Todo List:**
1. Write `install-provider.sh` — copies built binary to
   `~/.terraform.d/plugins/registry.terraform.io/ibm-storage-defender/cohesity-ve/<version>/<os>_<arch>/`
2. Update `cluster_init/versions.tf`:
   ```hcl
   source  = "ibm-storage-defender/cohesity-ve"
   version = "~> 1.0"
   ```
   Add `dev_overrides` block or filesystem mirror instructions in README
3. Rewrite `cluster_init/main.tf` with `cohesity_ve_cluster` + `cohesity_ve_cluster_vip`
4. Rewrite `cluster_init/variables.tf` with the correct variable set
5. Update `terraform.tfvars` — add `ssh_password`, `admin_password`, remove cohesity_* vars

**Relevant Context:**
- Terraform local provider path:
  `~/.terraform.d/plugins/registry.terraform.io/<namespace>/<type>/<version>/<os>_<arch>/terraform-provider-<type>`
- `dev_overrides` in `~/.terraformrc` is the simplest approach for development

**Status:** `[ ] pending`

---

### Sub-Task 7 — Pre-built binaries + documentation

**Intent:** Compile binaries for common platforms and commit them to the repo so users with no Go
toolchain can use the provider. Update README and CHANGELOG.

**Expected Outcomes:**
- Binaries at `terraform-provider-cohesity-ve/dist/` for:
  - `linux_amd64`, `linux_arm64`, `darwin_arm64`, `darwin_amd64`
- `install-provider.sh` auto-detects OS/arch and installs the correct binary
- README updated with provider section, variable reference, scale procedures
- CHANGELOG entry for v2.1.0

**Todo List:**
1. Build all four platform binaries via `GOOS=... GOARCH=... go build`
2. Commit binaries to `terraform-provider-dataprotect/dist/`
3. Update `install-provider.sh` to detect platform and copy correct binary
4. Update `README.md` — replace cohesity_ngce_cluster references with cohesity_ve_cluster
5. Add CHANGELOG entry

**Status:** `[ ] pending`

---

## Open Questions / Decisions Needed Before Implementation

1. **iris_cli node add command** — the correct command for adding a node to an existing VMware VE
   cluster needs to be verified on the live node before writing the Update logic:
   ```bash
   iris_cli cluster --help | grep -i add
   iris_cli cluster add-nodes --help
   ```

2. **Provider namespace** — using `ibm-storage-defender/cohesity-ve` as the local registry path.
   Confirm this is acceptable or if a different namespace is preferred.

3. **Delete behaviour** — Cohesity clusters cannot be destroyed via `iris_cli` in a supported way.
   The resource `Delete` will log a warning and remove the resource from state only. Users must
   destroy VMs via `vm_deploy` to fully decommission. Confirm this is acceptable.
