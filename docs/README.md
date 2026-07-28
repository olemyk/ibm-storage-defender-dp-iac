# Design Documents

Internal design and planning documents for the IBM Storage Defender Data Protect VMware IaC project.

These files capture the rationale behind architectural decisions and are committed so that
history is preserved. They are **not operational runbooks** — see the top-level
[`README.md`](../README.md) and [`ARCHITECTURE.md`](../ARCHITECTURE.md) for deployment
instructions.

| File | Description |
|------|-------------|
| [`cohesity-ve-provider-plan.md`](cohesity-ve-provider-plan.md) | Initial design for the custom `terraform-provider-dataprotect` Go provider — credential contexts, resource list, and architecture sketch |
| [`custom-provider-implementation-plan.md`](custom-provider-implementation-plan.md) | Detailed implementation plan: why the official `cohesity/cohesity` provider fails on-premises, scope boundary, and authentication strategy |
| [`disk-scale-plan.md`](disk-scale-plan.md) | Disk scaling design notes for multi-disk per-node layout |
| [`cluster_v2_api.yaml`](cluster_v2_api.yaml) | OpenAPI spec snapshot of the Cohesity v2 REST API used during provider development (`https://<node>/docs/api/v2-new`) |
