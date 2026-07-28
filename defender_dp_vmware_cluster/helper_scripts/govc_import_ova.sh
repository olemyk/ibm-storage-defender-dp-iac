#!/usr/bin/env bash
# ==============================================================================
# govc_import_ova.sh — Import a single Cohesity OVA node directly via govc.
# ==============================================================================
#
# NOTE — PREFERRED METHOD
#   The standard deployment path for IBM Storage Defender Data Protect is:
#
#     cd defender_dp_vmware_cluster
#     ./deploy.sh           # Phase 1 (vm_deploy) + Phase 2 (cluster_init)
#
#   vm_deploy uses the vSphere Content Library via the vsphere_virtual_machine
#   Terraform resource — no govc required at runtime.
#
#   Use THIS script only when you need to import the OVA manually outside of
#   Terraform, for example:
#     • Uploading to a Content Library item for the first time (see --mode import-library)
#     • One-off node re-deployment during troubleshooting
#     • Air-gapped environments where the Content Library sync is not available
#
# MODES
#   import-library   Upload an OVA file into a vCenter Content Library item
#                    (preferred — used once, then Terraform handles the rest).
#   deploy-vm        Deploy a single VM directly from a local OVA file via
#                    govc import.ova (idempotent — skips if VM already exists).
#
# USAGE
#   # Upload OVA to Content Library (run once before terraform apply):
#   ./govc_import_ova.sh import-library \
#       --vcenter    vcenter.example.com \
#       --user       administrator@vsphere.local \
#       --password   "YourPassword" \
#       --insecure \
#       --library    cohesity-ova-library \
#       --ova        /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
#
#   # Deploy a single VM directly (advanced / break-glass):
#   ./govc_import_ova.sh deploy-vm \
#       --vcenter    vcenter.example.com \
#       --user       administrator@vsphere.local \
#       --password   "YourPassword" \
#       --insecure \
#       --datacenter TEC \
#       --datastore  vmware_svc_cluster_fs900_3_2 \
#       --host       vmware01.oslo.forum.ibm.com \
#       --pool       "/TEC/host/ProdGen8/Resources" \
#       --folder     "IBM-Storage-Defender" \
#       --vm-name    dp-cluster-test-node-01 \
#       --ova        /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova \
#       --data-ip    10.33.3.30 \
#       --netmask    255.255.255.0 \
#       --gateway    10.33.3.1 \
#       --frontend-network dport-vlan3
#
#   # With secondary (backend) NIC:
#   ./govc_import_ova.sh deploy-vm ... \
#       --enable-secondary \
#       --sec-network  Backend-PG \
#       --sec-ip       10.0.10.30 \
#       --sec-netmask  255.255.255.0 \
#       --sec-gateway  10.0.10.1
#
# RETURN CODE
#   0 — success (or VM already exists / library item already present)
#   1 — error
# ==============================================================================

set -euo pipefail

###############################################################################
# Colour helpers
###############################################################################
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info() { printf "${CYAN}[INFO]${NC} %s\n"    "$*"; }
ok()   { printf "${GREEN}[OK]${NC}   %s\n"   "$*"; }
warn() { printf "${YELLOW}[WARN]${NC} %s\n"  "$*"; }
die()  { printf "${RED}[ERROR]${NC} %s\n" "$*" >&2; exit 1; }

###############################################################################
# Mode
###############################################################################
MODE="${1:-}"; shift || true
if [[ -z "$MODE" || "$MODE" == "--help" || "$MODE" == "-h" ]]; then
  sed -n '/^# NOTE/,/^# ==/{ /^# ==/d; s/^# //; s/^#$//; p }' "$0"
  exit 0
fi
if [[ "$MODE" != "import-library" && "$MODE" != "deploy-vm" ]]; then
  die "Unknown mode: '${MODE}'. Use 'import-library' or 'deploy-vm'."
fi

###############################################################################
# Defaults
###############################################################################
VC_HOST=""; VC_USER=""; VC_PASS=""; VC_INSECURE=0
DATACENTER=""; DATASTORE=""; HOST_SYSTEM=""; POOL=""
VM_FOLDER=""; VM_NAME=""
OVA_PATH=""; LIBRARY=""; LIBRARY_ITEM=""
DATA_IP=""; NETMASK=""; GATEWAY=""; FRONTEND_NETWORK=""
ENABLE_SECONDARY=0; SEC_NETWORK=""; SEC_IP=""; SEC_NETMASK=""; SEC_GATEWAY=""

###############################################################################
# Argument parsing
###############################################################################
while [[ $# -gt 0 ]]; do
  case "$1" in
    --vcenter)           VC_HOST="$2";          shift 2 ;;
    --user)              VC_USER="$2";           shift 2 ;;
    --password)          VC_PASS="$2";           shift 2 ;;
    --insecure)          VC_INSECURE=1;          shift 1 ;;
    --datacenter)        DATACENTER="$2";        shift 2 ;;
    --datastore)         DATASTORE="$2";         shift 2 ;;
    --host)              HOST_SYSTEM="$2";       shift 2 ;;
    --pool)              POOL="$2";              shift 2 ;;
    --folder)            VM_FOLDER="$2";         shift 2 ;;
    --vm-name)           VM_NAME="$2";           shift 2 ;;
    --ova)               OVA_PATH="$2";          shift 2 ;;
    --library)           LIBRARY="$2";           shift 2 ;;
    --library-item)      LIBRARY_ITEM="$2";      shift 2 ;;
    --data-ip)           DATA_IP="$2";           shift 2 ;;
    --netmask)           NETMASK="$2";           shift 2 ;;
    --gateway)           GATEWAY="$2";           shift 2 ;;
    --frontend-network)  FRONTEND_NETWORK="$2";  shift 2 ;;
    --enable-secondary)  ENABLE_SECONDARY=1;     shift 1 ;;
    --sec-network)       SEC_NETWORK="$2";       shift 2 ;;
    --sec-ip)            SEC_IP="$2";            shift 2 ;;
    --sec-netmask)       SEC_NETMASK="$2";       shift 2 ;;
    --sec-gateway)       SEC_GATEWAY="$2";       shift 2 ;;
    --help|-h)
      sed -n '/^# NOTE/,/^# ==/{ /^# ==/d; s/^# //; s/^#$//; p }' "$0"
      exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

###############################################################################
# Validate common required inputs
###############################################################################
[[ -z "$VC_HOST" ]]   && die "--vcenter is required"
[[ -z "$VC_USER" ]]   && die "--user is required"
[[ -z "$VC_PASS" ]]   && die "--password is required"
[[ -z "$OVA_PATH" ]]  && die "--ova is required"
[[ ! -f "$OVA_PATH" ]] && die "OVA file not found: ${OVA_PATH}"

###############################################################################
# Build govc environment
###############################################################################
export GOVC_URL="https://${VC_USER}:${VC_PASS}@${VC_HOST}"
export GOVC_INSECURE="${VC_INSECURE}"

###############################################################################
# MODE: import-library — upload OVA to a Content Library item
###############################################################################
if [[ "$MODE" == "import-library" ]]; then
  [[ -z "$LIBRARY" ]] && die "--library is required for import-library mode"

  info "Checking for Content Library: ${LIBRARY}"
  LIB_INFO=$(govc library.info "${LIBRARY}" 2>/dev/null || true)
  if [[ -z "$LIB_INFO" ]]; then
    info "Library '${LIBRARY}' not found — creating it..."
    govc library.create "${LIBRARY}"
    ok "Content Library created: ${LIBRARY}"
  else
    ok "Content Library exists: ${LIBRARY}"
  fi

  # Derive item name from OVA filename if not supplied
  if [[ -z "$LIBRARY_ITEM" ]]; then
    LIBRARY_ITEM=$(basename "${OVA_PATH}" .ova)
    info "No --library-item supplied — using filename: ${LIBRARY_ITEM}"
  fi

  # Check if item already exists
  ITEM_LIST=$(govc library.ls "/${LIBRARY}/" 2>/dev/null || true)
  if echo "$ITEM_LIST" | grep -qF "${LIBRARY_ITEM}"; then
    warn "Library item '${LIBRARY_ITEM}' already exists in '${LIBRARY}' — skipping import."
    warn "  Delete it first if you need to re-upload: govc library.rm /${LIBRARY}/${LIBRARY_ITEM}"
    exit 0
  fi

  info "Importing OVA into Content Library (this may take several minutes)..."
  info "  Library : ${LIBRARY}"
  info "  Item    : ${LIBRARY_ITEM}"
  info "  OVA     : ${OVA_PATH}"
  govc library.import "${LIBRARY}" "${OVA_PATH}"
  ok "OVA imported successfully as '${LIBRARY_ITEM}' in library '${LIBRARY}'."
  info ""
  info "Next step — deploy cluster nodes via Terraform:"
  info "  cd defender_dp_vmware_cluster"
  info "  ./deploy.sh"
  exit 0
fi

###############################################################################
# MODE: deploy-vm — deploy a single VM directly from a local OVA
###############################################################################
[[ -z "$DATACENTER"       ]] && die "--datacenter is required for deploy-vm mode"
[[ -z "$DATASTORE"        ]] && die "--datastore is required for deploy-vm mode"
[[ -z "$HOST_SYSTEM"      ]] && die "--host is required for deploy-vm mode"
[[ -z "$VM_NAME"          ]] && die "--vm-name is required for deploy-vm mode"
[[ -z "$DATA_IP"          ]] && die "--data-ip is required for deploy-vm mode"
[[ -z "$NETMASK"          ]] && die "--netmask is required for deploy-vm mode"
[[ -z "$GATEWAY"          ]] && die "--gateway is required for deploy-vm mode"
[[ -z "$FRONTEND_NETWORK" ]] && die "--frontend-network is required for deploy-vm mode"
if [[ $ENABLE_SECONDARY -eq 1 ]]; then
  [[ -z "$SEC_NETWORK" ]] && die "--sec-network is required when --enable-secondary is set"
  [[ -z "$SEC_IP"      ]] && die "--sec-ip is required when --enable-secondary is set"
  [[ -z "$SEC_NETMASK" ]] && die "--sec-netmask is required when --enable-secondary is set"
  [[ -z "$SEC_GATEWAY" ]] && die "--sec-gateway is required when --enable-secondary is set"
fi

export GOVC_DATACENTER="${DATACENTER}"

###############################################################################
# Idempotency check — skip if VM already exists
###############################################################################
EXISTING=$(govc find "/${DATACENTER}/vm" -type m -name "${VM_NAME}" 2>/dev/null || true)
if [[ -n "$EXISTING" ]]; then
  warn "VM '${VM_NAME}' already exists at ${EXISTING} — skipping import."
  exit 0
fi

info "Deploying '${VM_NAME}' from OVA..."
info "  Datastore : ${DATASTORE}"
info "  Host      : ${HOST_SYSTEM}"
info "  Data IP   : ${DATA_IP} / ${NETMASK} gw ${GATEWAY}"
[[ $ENABLE_SECONDARY -eq 1 ]] && info "  Sec IP    : ${SEC_IP} / ${SEC_NETMASK} gw ${SEC_GATEWAY}"

###############################################################################
# Build the per-node import spec JSON
###############################################################################
SPEC_FILE=$(mktemp /tmp/cohesity-ova-spec-XXXXXX.json)
trap 'rm -f "$SPEC_FILE"' EXIT

python3 - <<PYEOF > "$SPEC_FILE"
import json, os

sec = os.environ.get('_SEC_ENABLED', 'false') == 'true'

spec = {
    "DiskProvisioning": "thick",
    "IPAllocationPolicy": "fixedPolicy",
    "IPProtocol": "IPv4",
    "PropertyMapping": [
        {"Key": "dataIp",           "Value": os.environ['_DATA_IP']},
        {"Key": "dataNetmask",      "Value": os.environ['_NETMASK']},
        {"Key": "dataGateway",      "Value": os.environ['_GATEWAY']},
        {"Key": "secondaryIp",      "Value": os.environ.get('_SEC_IP',      '') if sec else ""},
        {"Key": "secondaryNetmask", "Value": os.environ.get('_SEC_NETMASK', '') if sec else ""},
        {"Key": "secondaryGateway", "Value": os.environ.get('_SEC_GATEWAY', '') if sec else ""},
    ],
    "NetworkMapping": [
        {"Name": "DataNetwork",      "Network": os.environ['_FRONTEND_NETWORK']},
        {"Name": "SecondaryNetwork", "Network": os.environ.get('_SEC_NETWORK', '') if sec else ""},
    ],
    "Annotation":     "IBM Storage Defender Data Protect — Cohesity Virtual Edition",
    "MarkAsTemplate": False,
    "PowerOn":        False,
    "InjectOvfEnv":   True,
    "WaitForIP":      False,
    "Name":           os.environ['_VM_NAME'],
}
print(json.dumps(spec, indent=2))
PYEOF

export _SEC_ENABLED=$([[ $ENABLE_SECONDARY -eq 1 ]] && echo "true" || echo "false")
export _DATA_IP="$DATA_IP"
export _NETMASK="$NETMASK"
export _GATEWAY="$GATEWAY"
export _FRONTEND_NETWORK="$FRONTEND_NETWORK"
export _SEC_NETWORK="$SEC_NETWORK"
export _SEC_IP="$SEC_IP"
export _SEC_NETMASK="$SEC_NETMASK"
export _SEC_GATEWAY="$SEC_GATEWAY"
export _VM_NAME="$VM_NAME"

info "Import spec:"
cat "$SPEC_FILE"

###############################################################################
# Run govc import.ova
###############################################################################
FOLDER_ARG=""
[[ -n "${VM_FOLDER:-}" ]] && FOLDER_ARG="-folder=${VM_FOLDER}"

POOL_ARG=""
[[ -n "${POOL:-}" ]] && POOL_ARG="-pool=${POOL}"

# shellcheck disable=SC2086
govc import.ova \
  -dc="${DATACENTER}" \
  -ds="${DATASTORE}" \
  -host="${HOST_SYSTEM}" \
  ${POOL_ARG} \
  ${FOLDER_ARG} \
  -options="${SPEC_FILE}" \
  -name="${VM_NAME}" \
  "${OVA_PATH}"

ok "'${VM_NAME}' deployed successfully."
info ""
info "The VM is powered off. Terraform (vm_deploy) will power it on and attach"
info "extra disks. If this was a manual break-glass deploy, power on with:"
info "  govc vm.power -on /${DATACENTER}/vm/${VM_FOLDER:-}/${VM_NAME}"
