# Design Documents

Internal design and planning documents for the IBM Storage Defender Data Protect VMware IaC project.

These files capture the rationale behind architectural decisions and are committed so that
history is preserved. They are **not operational runbooks** — see the top-level
[`README.md`](../README.md) and [`ARCHITECTURE.md`](../ARCHITECTURE.md) for deployment
instructions.

## Operational References

| File | Description |
|------|-------------|
| [`node_networking.md`](node_networking.md) | Dual-NIC deployment, interface groups, VIP configuration, Inbound DNS zones, confirmed API constraints, and provider reconcile logic |
| [`ARCHITECTURE.md`](ARCHITECTURE.md) | Full deployment architecture, module separation, phase breakdown, scale operations, and disk layout reference |

## Design and Planning Documents

| File | Description |
|------|-------------|
| [`dataprotect-ve-provider-plan.md`](dataprotect-ve-provider-plan.md) | Initial design for the custom `terraform-provider-dataprotect` Go provider — credential contexts, resource list, and architecture sketch |
| [`custom-provider-implementation-plan.md`](custom-provider-implementation-plan.md) | Detailed implementation plan: why the official `cohesity/cohesity` provider fails on-premises, scope boundary, and authentication strategy |
| [`disk-scale-plan.md`](disk-scale-plan.md) | Disk scaling design notes for multi-disk per-node layout |
| [`interface-groups-provider-plan.md`](interface-groups-provider-plan.md) | Design plan for the `dataprotect_node_networking` resource — interface group adoption, VIP management, and Inbound DNS |
| [`go-dep-update-fix-plan.md`](go-dep-update-fix-plan.md) | Go dependency update notes and fix plan |

## API Reference Snapshots

| File | Description |
|------|-------------|
| [`cluster_v1_api.yaml`](cluster_v1_api.yaml) | OpenAPI spec snapshot of the Cohesity v1 public REST API — ground truth for VLAN/VIP endpoints (`/irisservices/api/v1/public/vlans`) |
| [`cluster_v2_api.yaml`](cluster_v2_api.yaml) | OpenAPI spec snapshot of the Cohesity v2 REST API — ground truth for cluster/node/disk endpoints (`https://<node>/docs/api/v2-new`) |
