#!/usr/bin/env bash
# =============================================================================
# deploy.sh — IBM Storage Defender Data Protect deployment helper
#
# Run  ./deploy.sh --help  for full usage information.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Colours (suppressed when not a tty)
# Use $'...' ANSI-C quoting so escape sequences are real bytes, not literals.
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_BOLD=$'\033[1m'
  C_CYAN=$'\033[1;36m'
  C_YELLOW=$'\033[1;33m'
  C_RED=$'\033[1;31m'
  C_GREEN=$'\033[1;32m'
  C_DIM=$'\033[2m'
  C_RESET=$'\033[0m'
else
  C_BOLD="" C_CYAN="" C_YELLOW="" C_RED="" C_GREEN="" C_DIM="" C_RESET=""
fi

# ---------------------------------------------------------------------------
# Help / usage
# ---------------------------------------------------------------------------
show_help() {
  cat <<EOF

${C_BOLD}${C_CYAN}IBM Storage Defender Data Protect — deploy.sh${C_RESET}
${C_DIM}Terraform deployment helper for Cohesity Virtual Edition on vSphere${C_RESET}

${C_BOLD}USAGE${C_RESET}
  ./deploy.sh [mode] [tfvars-file]
  ./deploy.sh add-node    <IP> [tfvars-file]
  ./deploy.sh remove-node <IP> [tfvars-file]
  ./deploy.sh --help

${C_BOLD}MODES${C_RESET}

  ${C_BOLD}(none)${C_RESET}
      Full deployment: vm_deploy → boot wait → cluster_init
      Deploys all node VMs, waits for firstboot, then creates/updates
      the Cohesity cluster via REST API.

  ${C_BOLD}vms${C_RESET}
      Phase 1 only — deploy or update node VMs in vSphere.
      Use when you want to separate VM provisioning from cluster init.

  ${C_BOLD}cluster${C_RESET}
      Phase 2 only — run cluster_init (create or update the Cohesity cluster).
      Use after VMs are already running.

  ${C_BOLD}add-node <IP>${C_RESET}
      Scale up by one node:
        1. Adds the IP to node_ips in terraform.tfvars
        2. Deploys the new VM via vm_deploy
        3. Waits for node firstboot (BOOT_WAIT_SECONDS, default 600)
        4. Calls iris_cli add-nodes via SSH (requires TF_VAR_support_password)

  ${C_BOLD}remove-node <IP>${C_RESET}
      Scale down by one node (cluster must be healthy):
        1. Removes the IP from node_ips in terraform.tfvars
        2. Runs node removal pre-checks (POST /v2/nodes/{id}/remove isValidateOnly)
        3. Ejects the node via REST (POST /v2/nodes/{id}/remove)
        4. Waits for Cohesity to confirm node is fully drained
        5. Destroys the VM in vSphere
      If pre-checks fail, the operation is aborted and tfvars are restored.

  ${C_BOLD}destroy${C_RESET}
      Tear down everything (requires confirmation):
        1. Removes cluster from Terraform state (cluster_init destroy)
        2. Destroys all node VMs in vSphere (vm_deploy destroy)
      ${C_YELLOW}⚠  Requires the Cohesity cluster to be reachable for step 1.${C_RESET}
      ${C_YELLOW}⚠  If the cluster is DOWN, use 'force-destroy-vms' instead.${C_RESET}

  ${C_BOLD}destroy-vms${C_RESET}
      Destroy VM infrastructure only (skips cluster_init).
      ${C_YELLOW}⚠  Use only after 'destroy' has already cleaned up cluster state,${C_RESET}
      ${C_YELLOW}   or in combination with a manual cluster teardown.${C_RESET}

  ${C_BOLD}force-destroy-vms${C_RESET}  ${C_RED}★ USE WHEN CLUSTER IS DOWN / UNREACHABLE${C_RESET}
      Emergency VM removal when the Cohesity cluster is offline:
        1. Removes cluster_init state from Terraform WITHOUT calling the API
           (terraform state rm — no API calls made)
        2. Destroys all node VMs in vSphere
      ${C_RED}⚠  SKIPS all Cohesity API calls — data is NOT drained first.${C_RESET}
      ${C_RED}⚠  Only use this when the cluster is confirmed down/unrecoverable.${C_RESET}
      ${C_RED}⚠  Requires double confirmation before executing.${C_RESET}

${C_BOLD}ARGUMENTS${C_RESET}

  tfvars-file   Path to a .tfvars file (default: terraform.tfvars in this directory).
                Can be relative (resolved from this script's directory) or absolute.

${C_BOLD}ENVIRONMENT VARIABLES${C_RESET}

  ${C_BOLD}TF_VAR_vsphere_password${C_RESET}    vSphere admin password.
                             Required for: (full), vms, add-node, remove-node,
                             destroy, destroy-vms, force-destroy-vms

  ${C_BOLD}TF_VAR_admin_password${C_RESET}      Cohesity REST API admin password.
                             Required for: (full), cluster, remove-node, destroy
                             Default: "admin" (factory OVA default — change immediately)

  ${C_BOLD}TF_VAR_support_password${C_RESET}    SSH 'support' user password.
                             Required for: add-node (iris_cli add-nodes over SSH)

  ${C_BOLD}BOOT_WAIT_SECONDS${C_RESET}          Seconds to wait after VM deploy before
                             calling cluster_init. Default: 600 (10 min).
                             Example: export BOOT_WAIT_SECONDS=300

${C_BOLD}EXAMPLES${C_RESET}

  # Full deploy using default terraform.tfvars
  ./deploy.sh

  # Full deploy using a custom tfvars file
  ./deploy.sh prod.tfvars

  # Deploy VMs only, then separately initialise the cluster
  ./deploy.sh vms
  ./deploy.sh cluster

  # Scale up: add a new node
  export TF_VAR_support_password="YourStrong@Pass"
  ./deploy.sh add-node 10.33.3.34

  # Scale down: gracefully remove a node (cluster must be healthy)
  ./deploy.sh remove-node 10.33.3.33

  # Tear down everything cleanly (cluster reachable)
  ./deploy.sh destroy

  # Emergency: cluster is DOWN — skip API, just delete VMs
  ./deploy.sh force-destroy-vms

  # Destroy VMs only (cluster state already removed)
  ./deploy.sh destroy-vms

${C_BOLD}WORKFLOW OVERVIEW${C_RESET}

  ┌─────────────────────────────────────────────────────────────┐
  │  Normal lifecycle                                           │
  │                                                             │
  │  Deploy:   ./deploy.sh        (or vms then cluster)         │
  │  Scale up: ./deploy.sh add-node <IP>                        │
  │  Scale dn: ./deploy.sh remove-node <IP>                     │
  │  Destroy:  ./deploy.sh destroy                              │
  │                                                             │
  │  Recovery (cluster unreachable / VM only):                  │
  │  Emergency:./deploy.sh force-destroy-vms                    │
  └─────────────────────────────────────────────────────────────┘

EOF
}

# ---------------------------------------------------------------------------
# Argument parsing — mode is optional first arg, tfvars optional second
# ---------------------------------------------------------------------------
MODE="full"
TFVARS_ARG=""
NODE_IP=""   # used by add-node / remove-node

if [[ $# -ge 1 ]]; then
  case "$1" in
    -h|--help|help)
      show_help
      exit 0
      ;;
    vms|cluster|destroy|destroy-vms|force-destroy-vms)
      MODE="$1"
      TFVARS_ARG="${2:-}"
      ;;
    add-node|remove-node)
      MODE="$1"
      if [[ $# -lt 2 ]]; then
        echo "ERROR: $1 requires an IP address argument."
        echo "  Usage: ./deploy.sh $1 <IP> [tfvars-file]"
        echo "  Run:   ./deploy.sh --help  for full usage."
        exit 1
      fi
      NODE_IP="$2"
      TFVARS_ARG="${3:-}"
      ;;
    *)
      # First arg is not a mode keyword — treat as tfvars file
      TFVARS_ARG="$1"
      ;;
  esac
fi

TFVARS_FILE="${TFVARS_ARG:-terraform.tfvars}"
if [[ "${TFVARS_FILE}" != /* ]]; then
  TFVARS_FILE="${SCRIPT_DIR}/${TFVARS_FILE}"
fi

# force-destroy-vms doesn't strictly need a tfvars for the state-rm step
# but does need it for vm_deploy destroy — only error if the file is missing
# for modes that actually use Terraform.
if [[ ! -f "${TFVARS_FILE}" ]]; then
  echo "ERROR: tfvars file not found: ${TFVARS_FILE}"
  echo "  Copy terraform.tfvars.example to terraform.tfvars and fill in your values."
  echo "  Run: ./deploy.sh --help  for full usage."
  exit 1
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
check_env_var() {
  if [[ -z "${!1:-}" ]]; then
    echo ""
    echo "${C_RED}ERROR: Required environment variable \$$1 is not set.${C_RESET}"
    echo "  Set it with:  export $1=\"your-value\""
    echo "  Run ./deploy.sh --help for all required variables per mode."
    echo ""
    exit 1
  fi
}

banner() {
  echo ""
  echo "============================================================"
  echo "  $*"
  echo "============================================================"
  echo "  mode   : ${MODE}"
  echo "  tfvars : ${TFVARS_FILE}"
  echo "============================================================"
  echo ""
}

phase_header() {
  echo ""
  echo "--- $* ---"
}

warn() {
  echo "${C_YELLOW}  ⚠  $*${C_RESET}"
}

error() {
  echo "${C_RED}  ✗  $*${C_RESET}"
}

ok() {
  echo "${C_GREEN}  ✓  $*${C_RESET}"
}

# ---------------------------------------------------------------------------
# wait_for_node_reachable <ip> <max_seconds>
#
# Actively polls HTTPS on the given node IP every 30 s until the node responds
# or the timeout elapses. Falls back to a warning and continues so cluster_init
# (which polls internally) can still succeed even if the node is slow to boot.
# ---------------------------------------------------------------------------
wait_for_node_reachable() {
  local node_ip="$1"
  local max_wait="${2:-600}"
  local elapsed=0

  echo ""
  echo "Waiting for node ${node_ip} to become reachable (max ${max_wait}s)..."
  echo "(Override with: export BOOT_WAIT_SECONDS=<seconds>)"

  while [[ $elapsed -lt $max_wait ]]; do
    if curl -sk --max-time 5 "https://${node_ip}/v2/clusters/nodes/free" > /dev/null 2>&1; then
      ok "Node ${node_ip} is reachable after ${elapsed}s"
      return 0
    fi
    sleep 30
    (( elapsed += 30 )) || true
    echo "  Waiting for ${node_ip} (${elapsed}s / ${max_wait}s)..."
  done

  warn "Node ${node_ip} did not respond within ${max_wait}s — proceeding anyway (cluster_init will retry internally)"
}

# ---------------------------------------------------------------------------
# tfvars editing helpers
#
# These functions edit terraform.tfvars in-place (with a .bak backup) so that
# the file stays in sync with what Terraform will apply next.
# Uses python3 for portable, correct HCL block editing instead of fragile
# platform-specific sed/awk patterns.
# ---------------------------------------------------------------------------

# tfvars_get_num_nodes: read the current num_nodes value from the tfvars file.
tfvars_get_num_nodes() {
  python3 - "${TFVARS_FILE}" <<'PYEOF'
import re, sys
for line in open(sys.argv[1]):
    m = re.match(r'^\s*num_nodes\s*=\s*(\d+)', line)
    if m:
        print(m.group(1)); break
PYEOF
}

# tfvars_get_node_ips: print one IP per line from the node_ips = [ ... ] block.
#
# Uses a whole-file regex so it correctly handles both multi-line and
# single-line forms, e.g.:
#   node_ips = ["10.0.0.1", "10.0.0.2"]          # single-line
#   node_ips = [\n  "10.0.0.1",\n  "10.0.0.2",\n] # multi-line
# The old line-by-line approach failed to break out of the loop on single-line
# blocks because the opening and closing bracket were on the same line (L-4).
tfvars_get_node_ips() {
  python3 - "${TFVARS_FILE}" <<'PYEOF'
import re, sys
content = open(sys.argv[1]).read()
m = re.search(r'node_ips\s*=\s*\[([^\]]*)\]', content, re.DOTALL)
if m:
    for ip in re.findall(r'"([\d.]+)"', m.group(1)):
        print(ip)
PYEOF
}

# tfvars_add_node <IP>: append IP to node_ips block and increment num_nodes.
# Makes a .bak backup first.
tfvars_add_node() {
  local new_ip="$1"
  cp "${TFVARS_FILE}" "${TFVARS_FILE}.bak"

  python3 - "${TFVARS_FILE}" "${new_ip}" <<'PYEOF'
import re, sys

path, new_ip = sys.argv[1], sys.argv[2]
content = open(path).read()

# Bump num_nodes
content = re.sub(
    r'^(\s*num_nodes\s*=\s*)(\d+)',
    lambda m: f"{m.group(1)}{int(m.group(2)) + 1}",
    content, count=1, flags=re.MULTILINE
)

# Insert new IP into node_ips = [ ... ] — handles both single-line and
# multi-line forms by operating on the whole file string with DOTALL.
#
# Strategy: find the node_ips block, locate the final closing ']' inside it,
# and insert the new entry immediately before that bracket.
def add_ip(m):
    block = m.group(0)          # entire "node_ips = [ ... ]"
    insert = f'  "{new_ip}",\n'
    # Find the last ] in the block and insert before it
    idx = block.rfind(']')
    # If the character before ] is already a newline, just prepend; otherwise
    # add a newline so the closing bracket is on its own line.
    if block[idx - 1] == '\n':
        return block[:idx] + insert + block[idx:]
    else:
        return block[:idx] + '\n' + insert + block[idx:]

content = re.sub(
    r'node_ips\s*=\s*\[[^\]]*\]',
    add_ip,
    content,
    count=1,
    flags=re.DOTALL
)

open(path, 'w').write(content)
PYEOF

  local old_n new_n
  new_n=$(tfvars_get_num_nodes)
  old_n=$(( new_n - 1 ))
  echo "  tfvars updated: num_nodes ${old_n} → ${new_n}, added IP ${new_ip}"
  echo "  Backup saved to: ${TFVARS_FILE}.bak"
}

# tfvars_remove_node <IP>: remove IP from node_ips block and decrement num_nodes.
# Makes a .bak backup first.
#
# Uses a whole-file DOTALL regex (same approach as tfvars_add_node) so it
# correctly handles both multi-line and single-line node_ips forms:
#   node_ips = ["10.0.0.1", "10.0.0.2"]          # single-line
#   node_ips = [\n  "10.0.0.1",\n  "10.0.0.2",\n] # multi-line
tfvars_remove_node() {
  local old_ip="$1"
  cp "${TFVARS_FILE}" "${TFVARS_FILE}.bak"

  python3 - "${TFVARS_FILE}" "${old_ip}" <<'PYEOF'
import re, sys

path, old_ip = sys.argv[1], sys.argv[2]
content = open(path).read()

# Decrement num_nodes
content = re.sub(
    r'^(\s*num_nodes\s*=\s*)(\d+)',
    lambda m: f"{m.group(1)}{int(m.group(2)) - 1}",
    content, count=1, flags=re.MULTILINE
)

# Remove the IP from node_ips = [ ... ] — handles both single-line and
# multi-line forms by operating on the whole file string with DOTALL.
def remove_ip(m):
    block = m.group(0)  # entire "node_ips = [ ... ]"
    # Remove any line (with optional surrounding whitespace/comma) that
    # contains the quoted IP address.
    block = re.sub(r'\s*"' + re.escape(old_ip) + r'"\s*,?\n?', '', block)
    # Clean up a trailing comma left before the closing bracket
    block = re.sub(r',(\s*\])', r'\1', block)
    return block

content = re.sub(
    r'node_ips\s*=\s*\[[^\]]*\]',
    remove_ip,
    content,
    count=1,
    flags=re.DOTALL
)

open(path, 'w').write(content)
PYEOF

  local old_n new_n
  new_n=$(tfvars_get_num_nodes)
  old_n=$(( new_n + 1 ))
  echo "  tfvars updated: num_nodes ${old_n} → ${new_n}, removed IP ${old_ip}"
  echo "  Backup saved to: ${TFVARS_FILE}.bak"
}

# tfvars_restore: restore from the most recent .bak on error.
tfvars_restore() {
  if [[ -f "${TFVARS_FILE}.bak" ]]; then
    cp "${TFVARS_FILE}.bak" "${TFVARS_FILE}"
    echo "  Restored ${TFVARS_FILE} from backup."
  fi
}

# ---------------------------------------------------------------------------
# Mode: destroy — cluster_init first, then vm_deploy
# ---------------------------------------------------------------------------
run_destroy() {
  banner "IBM Storage Defender — DESTROY"
  warn "This will remove the Terraform-managed cluster state and VMs."
  warn "Data on the cluster will NOT be automatically removed."
  warn "Ensure no active backup jobs are running before proceeding."
  echo ""
  warn "If the Cohesity cluster is DOWN or unreachable, use:"
  warn "  ./deploy.sh force-destroy-vms"
  echo ""
  read -r -p "Type YES to confirm destroy: " CONFIRM
  if [[ "${CONFIRM}" != "YES" ]]; then
    echo "Aborted."
    exit 0
  fi

  phase_header "Destroy: cluster_init (removes cluster from Terraform state)"
  cd "${SCRIPT_DIR}/cluster_init"
  terraform init -upgrade
  terraform destroy -var-file="${TFVARS_FILE}" -auto-approve

  phase_header "Destroy: vm_deploy (removes node VMs from vSphere)"
  check_env_var TF_VAR_vsphere_password
  cd "${SCRIPT_DIR}/vm_deploy"
  terraform init -upgrade
  terraform destroy -var-file="${TFVARS_FILE}" -auto-approve

  echo ""
  echo "============================================================"
  ok "Destroy complete."
  echo "============================================================"
  echo ""
}

# ---------------------------------------------------------------------------
# Mode: destroy-vms — vm_deploy only
# ---------------------------------------------------------------------------
run_destroy_vms() {
  banner "IBM Storage Defender — DESTROY VMs only"
  warn "This destroys the node VMs only."
  warn "Run 'destroy' (full) first to cleanly remove the cluster, unless"
  warn "you have already done so manually or via force-destroy-vms."
  echo ""
  read -r -p "Type YES to confirm VM destroy: " CONFIRM
  if [[ "${CONFIRM}" != "YES" ]]; then
    echo "Aborted."
    exit 0
  fi

  check_env_var TF_VAR_vsphere_password
  phase_header "Destroy: vm_deploy"
  cd "${SCRIPT_DIR}/vm_deploy"
  terraform init -upgrade
  terraform destroy -var-file="${TFVARS_FILE}" -auto-approve

  echo ""
  echo "============================================================"
  ok "VM destroy complete."
  echo "============================================================"
  echo ""
}

# ---------------------------------------------------------------------------
# Mode: force-destroy-vms
#
# Emergency path for when the Cohesity cluster is down / unrecoverable.
#
# Steps:
#   1. Remove dataprotect_cluster.cluster from cluster_init Terraform state
#      WITHOUT making any API calls to the cluster (terraform state rm).
#      This unsticks Terraform so subsequent destroy won't try to contact
#      a dead cluster.
#   2. Run terraform destroy on vm_deploy to delete all node VMs in vSphere.
#
# This does NOT:
#   - Call any Cohesity REST API
#   - Drain data off nodes
#   - Wait for graceful shutdown
#
# ---------------------------------------------------------------------------
run_force_destroy_vms() {
  banner "IBM Storage Defender — FORCE DESTROY VMs  ★ EMERGENCY MODE ★"

  echo ""
  echo "${C_RED}${C_BOLD}  !! WARNING — DESTRUCTIVE OPERATION !!${C_RESET}"
  echo ""
  error "This mode is for emergency use ONLY when the Cohesity cluster is"
  error "confirmed DOWN, crashed, or completely unrecoverable."
  echo ""
  error "It will:"
  error "  1. Remove cluster_init Terraform state WITHOUT calling the Cohesity API"
  error "  2. Destroy ALL node VMs in vSphere immediately — no data drain"
  echo ""
  error "Any data on the cluster WILL BE LOST."
  error "Do NOT use this on a healthy/reachable cluster."
  echo ""
  warn "If the cluster is healthy, use:   ./deploy.sh destroy"
  warn "If you only want VMs removed:     ./deploy.sh destroy-vms"
  echo ""

  check_env_var TF_VAR_vsphere_password

  read -r -p "Are you sure the cluster is DOWN and unrecoverable? (type YES): " CONFIRM1
  if [[ "${CONFIRM1}" != "YES" ]]; then
    echo "Aborted."
    exit 0
  fi

  read -r -p "FINAL CONFIRMATION — destroy all VMs without data drain? (type DESTROY): " CONFIRM2
  if [[ "${CONFIRM2}" != "DESTROY" ]]; then
    echo "Aborted."
    exit 0
  fi

  # ------------------------------------------------------------------
  # Step 1 — Remove cluster_init state so terraform destroy on vm_deploy
  #          won't be blocked by a provider trying to contact the cluster.
  # ------------------------------------------------------------------
  phase_header "Step 1: Remove cluster_init state (no API calls)"
  cd "${SCRIPT_DIR}/cluster_init"
  terraform init -upgrade -input=false 2>&1 | grep -v "^$" || true

  # Check if the cluster resource exists in state at all.
  if terraform state list 2>/dev/null | grep -q "dataprotect_cluster"; then
    echo "  Found dataprotect_cluster.cluster in state — removing..."
    terraform state rm dataprotect_cluster.cluster
    ok "Cluster state entry removed. No API calls were made."
  else
    echo "  No dataprotect_cluster resource found in state (already clean)."
  fi

  # ------------------------------------------------------------------
  # Step 2 — Destroy all node VMs via vm_deploy
  # ------------------------------------------------------------------
  phase_header "Step 2: Destroy all node VMs in vSphere"
  cd "${SCRIPT_DIR}/vm_deploy"
  terraform init -upgrade
  terraform destroy -var-file="${TFVARS_FILE}" -auto-approve

  echo ""
  echo "============================================================"
  ok "Force VM destroy complete."
  echo ""
  warn "cluster_init state has been cleared. The cluster is gone."
  warn "To redeploy from scratch: ./deploy.sh"
  echo "============================================================"
  echo ""
}

# ---------------------------------------------------------------------------
# Phase 1 — VM Deployment
# ---------------------------------------------------------------------------
run_vms() {
  check_env_var TF_VAR_vsphere_password
  phase_header "Phase 1: VM Deployment (vm_deploy)"
  cd "${SCRIPT_DIR}/vm_deploy"
  terraform init -upgrade
  terraform plan  -var-file="${TFVARS_FILE}" -out=tfplan
  terraform apply tfplan
  echo ""
  echo "Phase 1 complete. Node VMs are deployed and booting."
}

# ---------------------------------------------------------------------------
# Phase 2 — Cluster Initialisation
# ---------------------------------------------------------------------------
run_cluster() {
  phase_header "Phase 2: Cluster Initialisation (cluster_init)"
  cd "${SCRIPT_DIR}/cluster_init"
  # Use terraform init without -upgrade so the locally installed provider binary
  # is used as-is. -upgrade would force a re-download from GitHub and overwrite
  # the locally built binary with a release that may be missing new resources.
  terraform init
  terraform plan  -var-file="${TFVARS_FILE}" -out=tfplan
  terraform apply tfplan
}

# ---------------------------------------------------------------------------
# Mode: add-node — scale up by one node
# ---------------------------------------------------------------------------
run_add_node() {
  local new_ip="${NODE_IP}"
  banner "IBM Storage Defender — ADD NODE ${new_ip}"

  # Prerequisites
  check_env_var TF_VAR_vsphere_password
  check_env_var TF_VAR_support_password

  # Validate IP not already present
  if tfvars_get_node_ips | grep -qF "${new_ip}"; then
    error "${new_ip} is already in node_ips in ${TFVARS_FILE}"
    echo "  Current nodes: $(tfvars_get_node_ips | tr '\n' ' ')"
    exit 1
  fi

  echo "Current cluster nodes: $(tfvars_get_node_ips | tr '\n' ' ')"
  echo "Adding node: ${new_ip}"
  echo ""

  # Step 1 — update tfvars
  phase_header "Step 1: Updating ${TFVARS_FILE}"
  tfvars_add_node "${new_ip}"
  echo ""
  echo "  Updated node_ips:"
  tfvars_get_node_ips | sed 's/^/    /'

  # Step 2 — deploy the new VM (vm_deploy detects the new entry and creates it)
  phase_header "Step 2: Deploy new VM via vm_deploy"
  run_vms

  # Step 3 — wait for new node to become API-reachable before cluster_init.
  wait_for_node_reachable "${new_ip}" "${BOOT_WAIT_SECONDS:-600}"

  # Step 4 — join node (cluster_init detects new IP, calls iris_cli add-nodes via SSH)
  phase_header "Step 4: Join node via cluster_init"
  run_cluster

  echo ""
  echo "============================================================"
  ok "Scale-up complete. Node ${new_ip} is joining the cluster."
  warn "Monitor progress in the Cohesity UI: Cluster → Nodes"
  echo "============================================================"
  echo ""
}

# ---------------------------------------------------------------------------
# Mode: remove-node — scale down by one node
# ---------------------------------------------------------------------------
run_remove_node() {
  local old_ip="${NODE_IP}"
  banner "IBM Storage Defender — REMOVE NODE ${old_ip}"

  warn "The node will be ejected from the Cohesity cluster first (REST API)."
  warn "Node removal pre-checks will run before any data drain starts."
  warn "If pre-checks fail, the operation is aborted and tfvars are restored."
  warn "Its VM will be destroyed in vSphere only after full data drain."
  warn "Ensure no data is pinned to this node before proceeding."
  echo ""
  warn "If the cluster is DOWN, use force-destroy-vms instead."
  echo ""

  # Validate IP is currently present
  if ! tfvars_get_node_ips | grep -qF "${old_ip}"; then
    error "${old_ip} is not in node_ips in ${TFVARS_FILE}"
    echo "  Current nodes: $(tfvars_get_node_ips | tr '\n' ' ')"
    exit 1
  fi

  local current_n
  current_n=$(tfvars_get_num_nodes)
  if [[ "${current_n}" -le 1 ]]; then
    error "Cannot remove the last node (num_nodes=${current_n})."
    echo "  Run './deploy.sh destroy' to tear down the whole cluster."
    exit 1
  fi

  echo "Current cluster nodes: $(tfvars_get_node_ips | tr '\n' ' ')"
  echo "Removing node: ${old_ip}"
  echo ""
  read -r -p "Type YES to confirm node removal: " CONFIRM
  if [[ "${CONFIRM}" != "YES" ]]; then
    echo "Aborted."
    exit 0
  fi

  # Step 1 — remove from tfvars BEFORE running cluster_init so the plan
  #           shows the node as removed and triggers REST ejection.
  phase_header "Step 1: Updating ${TFVARS_FILE}"
  tfvars_remove_node "${old_ip}"
  echo ""
  echo "  Updated node_ips:"
  tfvars_get_node_ips | sed 's/^/    /'

  # Step 2 — eject node via cluster_init (provider runs pre-checks, then
  #           calls POST /v2/nodes/{id}/remove and waits for full drain)
  phase_header "Step 2: Pre-check + Eject node from cluster via cluster_init"
  if ! run_cluster; then
    echo ""
    error "cluster_init apply failed — restoring tfvars backup."
    tfvars_restore
    echo ""
    echo "  Fix the issue and re-run: ./deploy.sh remove-node ${old_ip}"
    echo ""
    echo "  Common causes:"
    echo "    - Node removal pre-checks failed (cluster not healthy)"
    echo "    - FrequentProcessRestarts alert active (a service is crash-looping)"
    echo "    - SearchIndexShuffleNotProgressing (Librarian not ACKing removal)"
    echo "    - Removal timeout (cluster did not finish draining within 3 hours)"
    echo ""
    echo "  To cancel a stuck removal manually:"
    echo "    TOKEN=\$(curl -sk -X POST https://<node-ip>/v2/access-tokens \\"
    echo "      -H 'Content-Type: application/json' \\"
    echo "      -d '{\"username\":\"admin\",\"password\":\"<pass>\",\"domain\":\"LOCAL\"}' \\"
    echo "      | python3 -c 'import sys,json; print(json.load(sys.stdin)[\"accessToken\"])')"
    echo "    curl -sk -X POST \"https://<node-ip>/v2/nodes/<node-id>/remove\" \\"
    echo "      -H \"Authorization: Bearer \$TOKEN\" \\"
    echo "      -H 'Content-Type: application/json' \\"
    echo "      -d '{\"cancel\":true}'"
    exit 1
  fi

  # Step 3 — destroy the VM (vm_deploy detects removed entry and destroys it)
  phase_header "Step 3: Destroy VM via vm_deploy"
  check_env_var TF_VAR_vsphere_password
  run_vms

  echo ""
  echo "============================================================"
  ok "Scale-down complete. Node ${old_ip} has been removed."
  echo "============================================================"
  echo ""
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
case "${MODE}" in

  destroy)
    run_destroy
    ;;

  destroy-vms)
    run_destroy_vms
    ;;

  force-destroy-vms)
    run_force_destroy_vms
    ;;

  add-node)
    run_add_node
    ;;

  remove-node)
    run_remove_node
    ;;

  vms)
    banner "IBM Storage Defender — VM Deploy only"
    run_vms
    echo ""
    echo "============================================================"
    ok "VM deploy complete."
    warn "Run './deploy.sh cluster' once nodes have booted."
    echo "============================================================"
    echo ""
    ;;

  cluster)
    # cluster-only: support_password is optional (scale-up only)
    banner "IBM Storage Defender — Cluster Init only"
    run_cluster
    ;;

  full)
    check_env_var TF_VAR_vsphere_password
    banner "IBM Storage Defender Data Protect — Full Deployment"

    run_vms

    # Boot wait — poll HTTPS on node-01 until it is reachable; the provider
    # also polls internally so this just avoids very early connection errors.
    wait_for_node_reachable "$(tfvars_get_node_ips | head -1)" "${BOOT_WAIT_SECONDS:-600}"

    run_cluster
    ;;

esac
