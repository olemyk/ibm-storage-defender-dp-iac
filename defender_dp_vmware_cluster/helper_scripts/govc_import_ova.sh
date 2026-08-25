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
# TFVARS SHORTCUT
#   Pass --tfvars <file> (or --tfvars ../terraform.tfvars) to load vCenter
#   connection details and deployment parameters from a Terraform tfvars file
#   instead of supplying every flag individually.  Any explicit flag supplied
#   alongside --tfvars takes precedence over the tfvars value.
#
#   Values read from tfvars:
#     vsphere_server          → --vcenter
#     vsphere_user            → --user
#     vsphere_password        → --password  (overridden by $TF_VAR_vsphere_password)
#     vsphere_allow_unverified_ssl = true → --insecure
#     content_library_name    → --library
#     content_library_item_name → --library-item
#     datacenter              → --datacenter
#     datastore[0]            → --datastore
#     host_system             → --host
#     resource_pool           → --pool
#     vm_folder               → --folder
#     node_ips[0]             → --data-ip     (first node IP)
#     subnet_mask             → --netmask
#     gateway                 → --gateway
#     frontend_network        → --frontend-network
#     enable_secondary_network= true → --enable-secondary
#     secondary_network       → --sec-network
#     secondary_node_ips[0]   → --sec-ip      (first secondary IP)
#     secondary_subnet_mask   → --sec-netmask
#     secondary_gateway       → --sec-gateway
#
# PASSWORD PRECEDENCE (highest → lowest)
#   1. $TF_VAR_vsphere_password environment variable
#   2. --password flag
#   3. vsphere_password in --tfvars file
#
# USAGE
#   # Upload OVA to Content Library using tfvars (password via env var):
#   export TF_VAR_vsphere_password="IBM2013ok!"
#   ./govc_import_ova.sh import-library \
#       --tfvars ../terraform.tfvars \
#       --ova    ../cohesity-esx-cluster-16-7.4.1_xx.ova
#
#   # Force re-upload even if the library item already exists:
#   ./govc_import_ova.sh import-library ... --force
#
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
TFVARS_FILE=""
VC_HOST=""; VC_USER=""; VC_PASS=""; VC_INSECURE=0
DATACENTER=""; DATASTORE=""; HOST_SYSTEM=""; POOL=""
VM_FOLDER=""; VM_NAME=""
OVA_PATH=""; LIBRARY=""; LIBRARY_ITEM=""
FORCE=0
DATA_IP=""; NETMASK=""; GATEWAY=""; FRONTEND_NETWORK=""
ENABLE_SECONDARY=0; SEC_NETWORK=""; SEC_IP=""; SEC_NETMASK=""; SEC_GATEWAY=""

###############################################################################
# Argument parsing
###############################################################################
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tfvars)            TFVARS_FILE="$2";      shift 2 ;;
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
    --force)             FORCE=1;                shift 1 ;;
    --help|-h)
      sed -n '/^# NOTE/,/^# ==/{ /^# ==/d; s/^# //; s/^#$//; p }' "$0"
      exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

###############################################################################
# Load tfvars — populate any variable that was not explicitly set via flags.
# Uses python3 to parse HCL-style key = "value" and key = true/false lines.
# Explicit flags always win; tfvars only fills in blanks.
###############################################################################
if [[ -n "$TFVARS_FILE" ]]; then
  [[ ! -f "$TFVARS_FILE" ]] && die "tfvars file not found: ${TFVARS_FILE}"
  info "Loading configuration from tfvars: ${TFVARS_FILE}"

  # Read all relevant values in one python3 pass, emit shell assignments.
  _TFVARS_SHELL=$(python3 - "${TFVARS_FILE}" <<'PYEOF'
import re, sys

def get_str(content, key):
    """Return first quoted string value for a simple key = "value" line."""
    m = re.search(r'^\s*' + re.escape(key) + r'\s*=\s*"([^"]*)"', content, re.MULTILINE)
    return m.group(1) if m else ""

def get_bool(content, key):
    """Return 'true' or 'false' for key = true/false."""
    m = re.search(r'^\s*' + re.escape(key) + r'\s*=\s*(true|false)', content, re.MULTILINE)
    return m.group(1) if m else ""

def get_list_first(content, key):
    """Return the first quoted string from a key = [ ... ] list."""
    m = re.search(r'^\s*' + re.escape(key) + r'\s*=\s*\[([^\]]*)\]', content, re.MULTILINE | re.DOTALL)
    if not m:
        return ""
    items = re.findall(r'"([^"]*)"', m.group(1))
    return items[0] if items else ""

content = open(sys.argv[1]).read()

print(f'_TF_VCENTER={repr(get_str(content, "vsphere_server"))}')
print(f'_TF_USER={repr(get_str(content, "vsphere_user"))}')
print(f'_TF_PASS={repr(get_str(content, "vsphere_password"))}')
print(f'_TF_INSECURE={repr(get_bool(content, "vsphere_allow_unverified_ssl"))}')
print(f'_TF_DATACENTER={repr(get_str(content, "datacenter"))}')
print(f'_TF_DATASTORE={repr(get_list_first(content, "datastore"))}')
print(f'_TF_HOST={repr(get_str(content, "host_system"))}')
print(f'_TF_POOL={repr(get_str(content, "resource_pool"))}')
print(f'_TF_FOLDER={repr(get_str(content, "vm_folder"))}')
print(f'_TF_LIBRARY={repr(get_str(content, "content_library_name"))}')
print(f'_TF_LIBRARY_ITEM={repr(get_str(content, "content_library_item_name"))}')
print(f'_TF_DATA_IP={repr(get_list_first(content, "node_ips"))}')
print(f'_TF_NETMASK={repr(get_str(content, "subnet_mask"))}')
print(f'_TF_GATEWAY={repr(get_str(content, "gateway"))}')
print(f'_TF_FRONTEND_NETWORK={repr(get_str(content, "frontend_network"))}')
print(f'_TF_ENABLE_SEC={repr(get_bool(content, "enable_secondary_network"))}')
print(f'_TF_SEC_NETWORK={repr(get_str(content, "secondary_network"))}')
print(f'_TF_SEC_IP={repr(get_list_first(content, "secondary_node_ips"))}')
print(f'_TF_SEC_NETMASK={repr(get_str(content, "secondary_subnet_mask"))}')
print(f'_TF_SEC_GATEWAY={repr(get_str(content, "secondary_gateway"))}')
PYEOF
)
  eval "$_TFVARS_SHELL"

  # Apply tfvars values only where explicit flags were not already given.
  [[ -z "$VC_HOST"          && -n "${_TF_VCENTER:-}"       ]] && VC_HOST="$_TF_VCENTER"
  [[ -z "$VC_USER"          && -n "${_TF_USER:-}"          ]] && VC_USER="$_TF_USER"
  [[ -z "$VC_PASS"          && -n "${_TF_PASS:-}"          ]] && VC_PASS="$_TF_PASS"
  [[ $VC_INSECURE -eq 0     && "${_TF_INSECURE:-}" == "true" ]] && VC_INSECURE=1
  [[ -z "$DATACENTER"       && -n "${_TF_DATACENTER:-}"    ]] && DATACENTER="$_TF_DATACENTER"
  [[ -z "$DATASTORE"        && -n "${_TF_DATASTORE:-}"     ]] && DATASTORE="$_TF_DATASTORE"
  [[ -z "$HOST_SYSTEM"      && -n "${_TF_HOST:-}"          ]] && HOST_SYSTEM="$_TF_HOST"
  [[ -z "$POOL"             && -n "${_TF_POOL:-}"          ]] && POOL="$_TF_POOL"
  [[ -z "$VM_FOLDER"        && -n "${_TF_FOLDER:-}"        ]] && VM_FOLDER="$_TF_FOLDER"
  [[ -z "$LIBRARY"          && -n "${_TF_LIBRARY:-}"       ]] && LIBRARY="$_TF_LIBRARY"
  [[ -z "$LIBRARY_ITEM"     && -n "${_TF_LIBRARY_ITEM:-}"  ]] && LIBRARY_ITEM="$_TF_LIBRARY_ITEM"
  [[ -z "$DATA_IP"          && -n "${_TF_DATA_IP:-}"       ]] && DATA_IP="$_TF_DATA_IP"
  [[ -z "$NETMASK"          && -n "${_TF_NETMASK:-}"       ]] && NETMASK="$_TF_NETMASK"
  [[ -z "$GATEWAY"          && -n "${_TF_GATEWAY:-}"       ]] && GATEWAY="$_TF_GATEWAY"
  [[ -z "$FRONTEND_NETWORK" && -n "${_TF_FRONTEND_NETWORK:-}" ]] && FRONTEND_NETWORK="$_TF_FRONTEND_NETWORK"
  [[ $ENABLE_SECONDARY -eq 0 && "${_TF_ENABLE_SEC:-}" == "true" ]] && ENABLE_SECONDARY=1
  [[ -z "$SEC_NETWORK"      && -n "${_TF_SEC_NETWORK:-}"   ]] && SEC_NETWORK="$_TF_SEC_NETWORK"
  [[ -z "$SEC_IP"           && -n "${_TF_SEC_IP:-}"        ]] && SEC_IP="$_TF_SEC_IP"
  [[ -z "$SEC_NETMASK"      && -n "${_TF_SEC_NETMASK:-}"   ]] && SEC_NETMASK="$_TF_SEC_NETMASK"
  [[ -z "$SEC_GATEWAY"      && -n "${_TF_SEC_GATEWAY:-}"   ]] && SEC_GATEWAY="$_TF_SEC_GATEWAY"
fi

###############################################################################
# Password precedence:
#   1. TF_VAR_vsphere_password (env var — never stored in tfvars)
#   2. --password flag
#   3. vsphere_password from --tfvars file (already set above as VC_PASS)
###############################################################################
if [[ -n "${TF_VAR_vsphere_password:-}" ]]; then
  VC_PASS="${TF_VAR_vsphere_password}"
  info "Using password from \$TF_VAR_vsphere_password"
fi

###############################################################################
# Validate common required inputs
###############################################################################
[[ -z "$VC_HOST" ]]   && die "--vcenter is required (or set vsphere_server in --tfvars)"
[[ -z "$VC_USER" ]]   && die "--user is required (or set vsphere_user in --tfvars)"
[[ -z "$VC_PASS" ]]   && die "Password is required: use --password, --tfvars, or export TF_VAR_vsphere_password"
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
  [[ -z "$LIBRARY" ]] && die "--library is required for import-library mode (or set content_library_name in --tfvars)"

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
    if [[ $FORCE -eq 1 ]]; then
      info "Library item '${LIBRARY_ITEM}' exists — --force set, deleting before re-upload..."
      govc library.rm "/${LIBRARY}/${LIBRARY_ITEM}"
      ok "Deleted '${LIBRARY_ITEM}' from '${LIBRARY}'."
    else
      warn "Library item '${LIBRARY_ITEM}' already exists in '${LIBRARY}' — skipping import."
      warn "  Re-upload with: $0 import-library ... --force"
      warn "  Delete manually: govc library.rm /${LIBRARY}/${LIBRARY_ITEM}"
      exit 0
    fi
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
[[ -z "$DATACENTER"       ]] && die "--datacenter is required for deploy-vm mode (or set datacenter in --tfvars)"
[[ -z "$DATASTORE"        ]] && die "--datastore is required for deploy-vm mode (or set datastore in --tfvars)"
[[ -z "$HOST_SYSTEM"      ]] && die "--host is required for deploy-vm mode (or set host_system in --tfvars)"
[[ -z "$VM_NAME"          ]] && die "--vm-name is required for deploy-vm mode"
[[ -z "$DATA_IP"          ]] && die "--data-ip is required for deploy-vm mode (or set node_ips in --tfvars)"
[[ -z "$NETMASK"          ]] && die "--netmask is required for deploy-vm mode (or set subnet_mask in --tfvars)"
[[ -z "$GATEWAY"          ]] && die "--gateway is required for deploy-vm mode (or set gateway in --tfvars)"
[[ -z "$FRONTEND_NETWORK" ]] && die "--frontend-network is required for deploy-vm mode (or set frontend_network in --tfvars)"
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
