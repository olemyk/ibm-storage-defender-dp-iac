# ⚠ DEPRECATED — Do Not Use

This directory is **archived for reference only** and must not be used for new deployments.

## Why it is deprecated

| Issue | Detail |
|-------|--------|
| **`sshpass` dependency** | The cluster creation scripts use `sshpass` to pass SSH passwords on the command line. This exposes credentials in the process argument list (visible via `ps`, shell history, and system logs). `sshpass` has multiple known CVEs and is explicitly flagged as insecure by security teams. |
| **Weak idempotency** | Cluster creation is driven by `null_resource` with trigger-based re-run detection. This is not true Terraform state — a partial failure leaves the resource marked as "created" with no recovery path. Terraform has no persistent memory of what was actually achieved. |
| **Single monolithic module** | VM deployment and cluster initialisation are merged into one module, making it impossible to enforce the correct scale-down ordering (eject node from cluster before destroying VM). |

## What replaced it

The active modules are:

| Module | Purpose |
|--------|---------|
| [`../vm_deploy/`](../vm_deploy/) | Deploys node VMs from vCenter Content Library OVA — vSphere only |
| [`../cluster_init/`](../cluster_init/) | Creates and manages the Cohesity cluster — custom `dataprotect` provider |

The `dataprotect` Terraform provider (`ibm-storage-defender/dataprotect`) replaces all SSH
scripting with a proper Go-based provider that:
- Uses `golang.org/x/crypto/ssh` directly — no `sshpass` binary required
- Stores cluster state in Terraform's state file (cluster ID, node map)
- Detects drift on every `terraform plan` via the Cohesity REST API
- Enforces correct node add/remove ordering

## Do not run Terraform from this directory

```
❌  terraform init    (do not run)
❌  terraform plan    (do not run)
❌  terraform apply   (do not run)
```

Refer to the top-level [`README.md`](../../README.md) for the current deployment procedure.
