#!/usr/bin/env bash
# govc_import_ova.sh — deploy a single Cohesity OVA node via govc.
#
# All inputs come from environment variables set by the Terraform null_resource
# local-exec block. This script is idempotent: if the VM already exists in
# vCenter it exits 0 immediately without re-uploading.
#
# Required env vars (set by Terraform):
#   GOVC_URL, GOVC_INSECURE, GOVC_DATACENTER
#   VM_NAME, OVA_PATH, DATASTORE, HOST, POOL, VM_FOLDER
#   DATA_IP, DATA_NETMASK, DATA_GATEWAY
#   SEC_ENABLED, SEC_IP, SEC_NETMASK, SEC_GATEWAY, SEC_NETWORK
#   FRONTEND_NETWORK

set -euo pipefail

###############################################################################
# Idempotency check — skip if the VM already exists
###############################################################################
EXISTING=$(govc find "/${GOVC_DATACENTER}/vm" -type m -name "${VM_NAME}" 2>/dev/null || true)
if [ -n "$EXISTING" ]; then
  echo "govc_import_ova: VM '${VM_NAME}' already exists at ${EXISTING} — skipping import."
  exit 0
fi

echo "govc_import_ova: Deploying '${VM_NAME}' from OVA..."

###############################################################################
# Build the per-node import spec JSON in a temp file
###############################################################################
SPEC_FILE=$(mktemp /tmp/cohesity-ova-spec-XXXXXX.json)
trap 'rm -f "$SPEC_FILE"' EXIT

python3 - <<PYEOF > "$SPEC_FILE"
import json, os

sec = os.environ.get('SEC_ENABLED','false') == 'true'

spec = {
    "DiskProvisioning": "thick",
    "IPAllocationPolicy": "fixedPolicy",
    "IPProtocol": "IPv4",
    "PropertyMapping": [
        {"Key": "dataIp",           "Value": os.environ['DATA_IP']},
        {"Key": "dataNetmask",      "Value": os.environ['DATA_NETMASK']},
        {"Key": "dataGateway",      "Value": os.environ['DATA_GATEWAY']},
        {"Key": "secondaryIp",      "Value": os.environ.get('SEC_IP','')      if sec else ""},
        {"Key": "secondaryNetmask", "Value": os.environ.get('SEC_NETMASK','') if sec else ""},
        {"Key": "secondaryGateway", "Value": os.environ.get('SEC_GATEWAY','') if sec else ""},
    ],
    "NetworkMapping": [
        {"Name": "DataNetwork",      "Network": os.environ['FRONTEND_NETWORK']},
        {"Name": "SecondaryNetwork", "Network": os.environ.get('SEC_NETWORK','') if sec else ""},
    ],
    "Annotation":     "Cohesity DataPlatform Virtual Edition",
    "MarkAsTemplate": False,
    "PowerOn":        False,
    "InjectOvfEnv":   True,
    "WaitForIP":      False,
    "Name":           os.environ['VM_NAME'],
}
print(json.dumps(spec, indent=2))
PYEOF

echo "govc_import_ova: Spec written to ${SPEC_FILE}"
cat "$SPEC_FILE"

###############################################################################
# Run govc import.ova
###############################################################################
FOLDER_ARG=""
if [ -n "${VM_FOLDER:-}" ]; then
  FOLDER_ARG="-folder=${VM_FOLDER}"
fi

govc import.ova \
  -dc="${GOVC_DATACENTER}" \
  -ds="${DATASTORE}" \
  -host="${HOST}" \
  -pool="${POOL}" \
  ${FOLDER_ARG} \
  -options="${SPEC_FILE}" \
  -name="${VM_NAME}" \
  "${OVA_PATH}"

echo "govc_import_ova: '${VM_NAME}' deployed successfully."
