#!/usr/bin/env bash
# ==============================================================================
# deploy_vm_govc.sh — Deploy a single Cohesity VM via govc library.deploy
#
# Called by Terraform null_resource provisioner. All parameters passed via
# environment variables. Returns VM UUID on stdout for Terraform capture.
#
# Exit codes:
#   0 — success (VM deployed or already exists)
#   1 — error
# ==============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------
if [[ -t 2 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  CYAN='\033[0;36m'; NC='\033[0m'
else
  RED="" GREEN="" YELLOW="" CYAN="" NC=""
fi

info() { printf "${CYAN}[INFO]${NC} %s\n" "$*" >&2; }
ok()   { printf "${GREEN}[OK]${NC}   %s\n" "$*" >&2; }
warn() { printf "${YELLOW}[WARN]${NC} %s\n" "$*" >&2; }
die()  { printf "${RED}[ERROR]${NC} %s\n" "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Read required environment variables
# ---------------------------------------------------------------------------
: "${NODE_INDEX:?NODE_INDEX not set}"
: "${NODE_NAME:?NODE_NAME not set}"
: "${NODE_IP:?NODE_IP not set}"
: "${SUBNET_MASK:?SUBNET_MASK not set}"
: "${GATEWAY:?GATEWAY not set}"
: "${FRONTEND_NETWORK:?FRONTEND_NETWORK not set}"
: "${VCENTER_SERVER:?VCENTER_SERVER not set}"
: "${VCENTER_USER:?VCENTER_USER not set}"
: "${VCENTER_PASSWORD:?VCENTER_PASSWORD not set}"
: "${DATACENTER:?DATACENTER not set}"
: "${DATASTORE:?DATASTORE not set}"
: "${HOST_SYSTEM:?HOST_SYSTEM not set}"
: "${RESOURCE_POOL:?RESOURCE_POOL not set}"
: "${CONTENT_LIBRARY:?CONTENT_LIBRARY not set}"
: "${LIBRARY_ITEM:?LIBRARY_ITEM not set}"

# Optional
VM_FOLDER="${VM_FOLDER:-}"
SECONDARY_ENABLED="${SECONDARY_ENABLED:-false}"
SECONDARY_NETWORK="${SECONDARY_NETWORK:-}"
SECONDARY_IP="${SECONDARY_IP:-}"
SECONDARY_MASK="${SECONDARY_MASK:-}"
SECONDARY_GW="${SECONDARY_GW:-}"
# GOVC_INSECURE_OVERRIDE — set to "1" to disable TLS verification for govc.
# Defaults to "0" (TLS verification enabled). Set to "1" only when the vCenter
# certificate is self-signed and cannot be trusted through the system CA store.
GOVC_INSECURE_OVERRIDE="${GOVC_INSECURE_OVERRIDE:-0}"

# ---------------------------------------------------------------------------
# Set govc environment
# ---------------------------------------------------------------------------
# Use separate GOVC_USERNAME / GOVC_PASSWORD instead of embedding the
# password in GOVC_URL, which would expose it in /proc/<pid>/environ.
export GOVC_URL="https://${VCENTER_SERVER}"
export GOVC_USERNAME="${VCENTER_USER}"
export GOVC_PASSWORD="${VCENTER_PASSWORD}"
export GOVC_INSECURE="${GOVC_INSECURE_OVERRIDE}"
export GOVC_DATACENTER="${DATACENTER}"

# ---------------------------------------------------------------------------
# Helper — extract UUID from govc vm.info JSON output
#
# Handles both old (uppercase keys: VirtualMachines[].Config.Uuid) and new
# (lowercase keys: virtualMachines[].config.uuid) govc JSON schemas.
# Writes UUID to stdout; returns empty string on failure.
# ---------------------------------------------------------------------------
get_vm_uuid() {
  local vm_name="$1"
  govc vm.info -dc="${DATACENTER}" -json "${vm_name}" 2>/dev/null | \
    python3 -c "
import sys, json
d = json.load(sys.stdin)
vms = d.get('VirtualMachines') or d.get('virtualMachines', [])
if not vms:
    raise SystemExit(1)
cfg = vms[0].get('Config') or vms[0].get('config', {})
uuid = cfg.get('Uuid') or cfg.get('uuid', '')
if not uuid:
    raise SystemExit(1)
print(uuid)
" 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# Helper — retrieve UUID with retry (newly deployed VMs may not be
# immediately visible to the API).
# ---------------------------------------------------------------------------
get_vm_uuid_with_retry() {
  local vm_name="$1"
  local max_retries="${2:-5}"
  local retry_delay="${3:-2}"
  local uuid=""

  for i in $(seq 1 "${max_retries}"); do
    uuid=$(get_vm_uuid "${vm_name}")
    if [[ -n "${uuid}" ]]; then
      echo "${uuid}"
      return 0
    fi
    if [[ "${i}" -lt "${max_retries}" ]]; then
      warn "UUID not available yet, retrying in ${retry_delay}s... (attempt ${i}/${max_retries})"
      sleep "${retry_delay}"
    fi
  done
  return 1
}

# ---------------------------------------------------------------------------
# Check if VM already exists (idempotent)
# ---------------------------------------------------------------------------
info "Checking if VM '${NODE_NAME}' already exists..."

EXISTING_PATH=""
# Capture both stdout and the exit code explicitly.
# If govc find returns non-zero (auth error, network failure, etc.) we must not
# silently fall through to the deploy block — doing so risks deploying a duplicate
# VM if the host is reachable but the query failed partway through.
FIND_EXIT=0
EXISTING_PATH=$(govc find "/${DATACENTER}/vm" -type m -name "${NODE_NAME}" 2>/dev/null) || FIND_EXIT=$?
if [[ ${FIND_EXIT} -ne 0 ]]; then
  warn "govc find failed (exit ${FIND_EXIT}) — cannot confirm whether '${NODE_NAME}' exists; aborting to prevent duplicate deploy"
  exit 1
fi
if [[ -n "${EXISTING_PATH}" ]]; then
  warn "VM '${NODE_NAME}' already exists at ${EXISTING_PATH} — skipping deploy"

  info "Retrieving UUID for existing VM '${NODE_NAME}'..."
  UUID=$(get_vm_uuid_with_retry "${NODE_NAME}") || \
    die "Failed to retrieve UUID for existing VM '${NODE_NAME}' after 5 attempts"

  ok "UUID: ${UUID}"
  echo "${UUID}"
  exit 0
fi

# ---------------------------------------------------------------------------
# Build import spec JSON
# ---------------------------------------------------------------------------
info "Building import spec for '${NODE_NAME}'..."

SPEC_FILE=$(mktemp /tmp/cohesity-ova-spec-${NODE_NAME}-XXXXXX.json)
DEPLOY_LOG="/tmp/govc-deploy-${NODE_NAME}.log"
# Clean up both the spec file and the deploy log on normal exit.
# The log is retained only when the deploy fails so the error message can
# point to it for post-mortem inspection.
trap 'rm -f "$SPEC_FILE" "$DEPLOY_LOG"' EXIT

python3 - <<PYEOF > "$SPEC_FILE"
import json, os

sec = os.environ.get('SECONDARY_ENABLED', 'false').lower() == 'true'

spec = {
    "DiskProvisioning": "thick",
    "IPAllocationPolicy": "fixedPolicy",
    "IPProtocol": "IPv4",
    "PropertyMapping": [
        {"Key": "dataIp",           "Value": os.environ['NODE_IP']},
        {"Key": "dataNetmask",      "Value": os.environ['SUBNET_MASK']},
        {"Key": "dataGateway",      "Value": os.environ['GATEWAY']},
        {"Key": "secondaryIp",      "Value": os.environ.get('SECONDARY_IP', '') if sec else ""},
        {"Key": "secondaryNetmask", "Value": os.environ.get('SECONDARY_MASK', '') if sec else ""},
        {"Key": "secondaryGateway", "Value": os.environ.get('SECONDARY_GW', '') if sec else ""},
    ],
    "NetworkMapping": [
        {"Name": "DataNetwork",      "Network": os.environ['FRONTEND_NETWORK']},
    ],
    "Annotation":     "IBM Storage Defender Data Protect — Cohesity Virtual Edition",
    "MarkAsTemplate": False,
    "PowerOn":        False,
    "InjectOvfEnv":   True,
    "WaitForIP":      False,
    "Name":           os.environ['NODE_NAME'],
}

# Add secondary network mapping only if enabled
if sec and os.environ.get('SECONDARY_NETWORK'):
    spec["NetworkMapping"].append({
        "Name": "SecondaryNetwork",
        "Network": os.environ['SECONDARY_NETWORK']
    })

print(json.dumps(spec, indent=2))
PYEOF

info "Import spec:"
cat "$SPEC_FILE" >&2

# ---------------------------------------------------------------------------
# Deploy via govc library.deploy
# ---------------------------------------------------------------------------
info "Deploying '${NODE_NAME}' from Content Library item '${LIBRARY_ITEM}'..."

FOLDER_ARG=""
[[ -n "${VM_FOLDER}" ]] && FOLDER_ARG="-folder=${VM_FOLDER}"

POOL_ARG=""
[[ -n "${RESOURCE_POOL}" ]] && POOL_ARG="-pool=${RESOURCE_POOL}"

# Deploy from Content Library
# shellcheck disable=SC2086
if ! govc library.deploy \
  -dc="${DATACENTER}" \
  -ds="${DATASTORE}" \
  -host="${HOST_SYSTEM}" \
  ${POOL_ARG} \
  ${FOLDER_ARG} \
  -options="${SPEC_FILE}" \
  "/${CONTENT_LIBRARY}/${LIBRARY_ITEM}" \
  "${NODE_NAME}" 2>&1 | tee "${DEPLOY_LOG}" >&2; then
  # Disable the EXIT trap so the log survives for post-mortem inspection.
  trap 'rm -f "$SPEC_FILE"' EXIT
  die "govc library.deploy failed for '${NODE_NAME}' — see ${DEPLOY_LOG}"
fi

ok "VM '${NODE_NAME}' deployed successfully"

# ---------------------------------------------------------------------------
# Retrieve and return UUID (with retry logic for newly deployed VMs)
# ---------------------------------------------------------------------------
info "Retrieving UUID for '${NODE_NAME}'..."

UUID=$(get_vm_uuid_with_retry "${NODE_NAME}") || \
  die "Failed to retrieve UUID for VM '${NODE_NAME}' after 5 attempts"

ok "UUID: ${UUID}"

# Return UUID on stdout for Terraform capture
echo "${UUID}"
exit 0
