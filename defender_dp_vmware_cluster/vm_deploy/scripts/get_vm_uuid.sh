#!/usr/bin/env bash
# ==============================================================================
# get_vm_uuid.sh — Retrieve VM UUID for Terraform external data source
#
# Reads JSON from stdin with vm_name, datacenter, vcenter_server, vcenter_user,
# vcenter_password, and insecure fields.
# Returns JSON with uuid and vm_path fields.
#
# Exit codes:
#   0 — success
#   1 — error
# ==============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Read input JSON from stdin
# ---------------------------------------------------------------------------
# Read each field individually with jq to avoid eval. jq -r outputs the raw
# string value; -e causes jq to exit non-zero when the field is null/missing,
# which surfaces misconfigured callers immediately.
INPUT=$(cat)

VM_NAME=$(echo "${INPUT}"       | jq -re '.vm_name')
DATACENTER=$(echo "${INPUT}"    | jq -re '.datacenter')
VCENTER_SERVER=$(echo "${INPUT}" | jq -re '.vcenter_server')
VCENTER_USER=$(echo "${INPUT}"  | jq -re '.vcenter_user')
VCENTER_PASSWORD=$(echo "${INPUT}" | jq -re '.vcenter_password')
# insecure defaults to "0" (TLS verification enabled) when not provided.
INSECURE=$(echo "${INPUT}" | jq -r '.insecure // "0"')

# ---------------------------------------------------------------------------
# Set govc environment
# ---------------------------------------------------------------------------
# Use separate GOVC_USERNAME / GOVC_PASSWORD instead of embedding the
# password in GOVC_URL, which would expose it in /proc/<pid>/environ.
export GOVC_URL="https://${VCENTER_SERVER}"
export GOVC_USERNAME="${VCENTER_USER}"
export GOVC_PASSWORD="${VCENTER_PASSWORD}"
export GOVC_INSECURE="${INSECURE}"
export GOVC_DATACENTER="${DATACENTER}"

# ---------------------------------------------------------------------------
# Helper — extract UUID and VM path from govc vm.info JSON
#
# Handles both old (uppercase keys: VirtualMachines[].Config) and new
# (lowercase keys: virtualMachines[].config) govc JSON schemas.
# ---------------------------------------------------------------------------
get_field() {
  local json="$1" field_upper="$2" field_lower="$3"
  echo "${json}" | python3 -c "
import sys, json
d = json.load(sys.stdin)
vms = d.get('VirtualMachines') or d.get('virtualMachines', [])
if not vms:
    raise SystemExit(1)
cfg = vms[0].get('Config') or vms[0].get('config', {})
print(cfg.get('${field_upper}') or cfg.get('${field_lower}', ''))
" 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# Get VM info
# ---------------------------------------------------------------------------
VM_INFO=$(govc vm.info -dc="${DATACENTER}" -json "${VM_NAME}" 2>/dev/null || echo "")

if [[ -z "${VM_INFO}" ]]; then
  echo "{\"error\":\"VM not found: ${VM_NAME}\"}" >&2
  exit 1
fi

UUID=$(get_field "${VM_INFO}" "Uuid" "uuid")
VM_PATH=$(get_field "${VM_INFO}" "VmPathName" "vmPathName")

if [[ -z "${UUID}" ]]; then
  echo "{\"error\":\"Failed to extract UUID for VM: ${VM_NAME}\"}" >&2
  exit 1
fi

# Return JSON for Terraform
jq -n \
  --arg uuid "$UUID" \
  --arg vm_path "$VM_PATH" \
  '{"uuid":$uuid,"vm_path":$vm_path}'
