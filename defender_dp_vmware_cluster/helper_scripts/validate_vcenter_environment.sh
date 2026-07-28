#!/usr/bin/env bash
# ==============================================================================
# IBM Storage Defender Data Protect — vCenter Pre-Flight Validation Script
# ==============================================================================
#
# PURPOSE
#   Validates that a target vCenter environment meets all requirements for
#   deploying the Cohesity Virtual Edition cluster before running Terraform.
#
#   Checks performed:
#     1.  Tool dependencies  (govc, nc, dig/nslookup, python3)
#     2.  vCenter connectivity and credential authentication
#     3.  Datacenter, compute cluster, datastore(s), host, network(s), VM folder
#     4.  Datastore free space  (>= disk_per_node x num_nodes)
#         Metadata disk minimum (>= 150 GiB — Cohesity cluster create requirement)
#         Data disk minimum     (>= 150 GiB — Cohesity cluster create requirement)
#     5.  ESXi host free memory (>= memory_mb x num_nodes)
#     6.  Compute cluster free vCPU capacity (>= num_cpus x num_nodes)
#     7.  Content Library and OVA item existence
#     8.  No duplicate VM names already present in vCenter
#     9.  Node IP addresses not already in use (ping)
#         Secondary node IPs not in use (when enable_secondary_network = true)
#         Cluster VIPs not in use (when cluster_vips is set)
#     10. Gateway reachability
#     11. DNS server reachability (TCP port 53) + test resolution of vCenter
#     12. Reverse DNS for each planned node IP
#     13. NTP server reachability (UDP/123 with ping fallback)
#     14. DNS resolution of vCenter hostname from this machine
#     15. Cluster hostname reachability (new key — vipHostName in Cohesity config)
#     16. apps_subnet / apps_subnet_mask present for clustered deployments
#     17. SSH reachability of node IPs (optional, --ssh-check)
#     18. vSwitch/dvSwitch port group promiscuous mode advisory
#
# USAGE
#   ./validate_vcenter_environment.sh --tfvars /path/to/terraform.tfvars
#   ./validate_vcenter_environment.sh --tfvars ../terraform.tfvars --ssh-check
#   ./validate_vcenter_environment.sh --help
#
#   The script reads all settings from the shared terraform.tfvars used by
#   both the vm_deploy and cluster_init modules. CLI flags override any value
#   loaded from the tfvars file.
#
# RETURN CODE
#   0 — all checks passed (warnings are OK)
#   1 — one or more checks FAILED
# ==============================================================================

set -uo pipefail   # NOTE: -e intentionally omitted — we handle errors ourselves

###############################################################################
# Colour helpers
###############################################################################
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

pass()  { printf "${GREEN}[PASS]${NC} %s\n" "$*"; (( PASS_COUNT++ )) || true; }
fail()  { printf "${RED}[FAIL]${NC} %s\n"  "$*"; (( FAIL_COUNT++ )) || true; }
warn()  { printf "${YELLOW}[WARN]${NC} %s\n" "$*"; (( WARN_COUNT++ )) || true; }
info()  { printf "${CYAN}[INFO]${NC} %s\n" "$*"; }
hdr()   { printf "\n${BOLD}${CYAN}=== %s ===${NC}\n" "$*"; }

PASS_COUNT=0; FAIL_COUNT=0; WARN_COUNT=0

###############################################################################
# Defaults
###############################################################################
VC_HOST=""; VC_USER=""; VC_PASS=""; VC_INSECURE=0
DATACENTER=""; CLUSTER=""; RESOURCE_POOL=""; DATASTORE_LIST=""
HOST_SYSTEM=""; FRONTEND_NETWORK=""
ENABLE_SECONDARY_NETWORK=0; SECONDARY_NETWORK=""
SECONDARY_NODE_IPS_RAW=""
CONTENT_LIBRARY=""; LIBRARY_ITEM=""
VM_FOLDER=""; PREFIX=""; NUM_NODES=3; NUM_CPUS=24; MEMORY_MB=65536
METADATA_DISK_GB=200; DATA_DISK_GB=200; BOOT_DISK_GB=250
METADATA_DISK_COUNT=1; DATA_DISK_COUNT=1
NODE_IPS_RAW=""; SUBNET_MASK=""; GATEWAY=""
DNS_SERVERS_RAW=""; NTP_SERVERS_RAW=""; DOMAIN_NAMES_RAW=""
CLUSTER_NAME=""; HOSTNAME=""
APPS_SUBNET=""; APPS_SUBNET_MASK=""
CLUSTER_VIPS_RAW=""
DEPLOYMENT_MODE="clustered"; SSH_CHECK=0; TFVARS_FILE=""

###############################################################################
# tfvars helpers — global scope so they can be used independently of
# parse_tfvars if the script is extended in future.
###############################################################################

# _tv FILE KEY: extract a single scalar value for a given key.
# Uses grep || true so a missing/commented key returns empty without aborting.
_tv() {
  local file="$1" key="$2"
  grep -E "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null \
    | tail -1 \
    | sed 's/[^=]*=//; s/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//; s/^"//; s/"$//' \
    || true
}

# _tvlist FILE KEY: extract a multi-line list value like: key = ["a", "b"]
# Returns comma-separated values with no spaces or quotes.
_tvlist() {
  local file="$1" key="$2"
  local in_block=0 result=""
  while IFS= read -r line; do
    if [[ $in_block -eq 0 ]]; then
      if echo "$line" | grep -qE "^[[:space:]]*${key}[[:space:]]*="; then
        in_block=1
      fi
    fi
    if [[ $in_block -eq 1 ]]; then
      local cleaned
      cleaned=$(echo "$line" | tr -d '[]"' | sed 's/[[:space:]]//g' | tr -d '\r')
      result="${result}${cleaned}"
      if echo "$line" | grep -q ']'; then
        break
      fi
    fi
  done < "$file"
  # Remove the key= prefix, strip leading/trailing commas
  echo "$result" | sed 's/^[^=]*=//; s/^,//; s/,$//'
}

###############################################################################
# tfvars parser
###############################################################################
parse_tfvars() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    warn "tfvars file not found: $file"
    return
  fi
  info "Parsing tfvars from $file"

  local val

  # --- vCenter connection ---
  val=$(_tv "$file" vsphere_server);              [[ -z "$VC_HOST"          && -n "$val" ]] && VC_HOST="$val"
  val=$(_tv "$file" vsphere_user);                [[ -z "$VC_USER"          && -n "$val" ]] && VC_USER="$val"
  val=$(_tv "$file" vsphere_password);            [[ -z "$VC_PASS"          && -n "$val" ]] && VC_PASS="$val"
  val=$(_tv "$file" vsphere_allow_unverified_ssl); [[ "$val" == "true" ]] && VC_INSECURE=1

  # --- VMware placement ---
  val=$(_tv "$file" datacenter);                  [[ -z "$DATACENTER"       && -n "$val" ]] && DATACENTER="$val"
  val=$(_tv "$file" cluster_compute_resource);    [[ -z "$CLUSTER"          && -n "$val" ]] && CLUSTER="$val"
  val=$(_tv "$file" resource_pool);               [[ -z "$RESOURCE_POOL"    && -n "$val" ]] && RESOURCE_POOL="$val"
  val=$(_tv "$file" host_system);                 [[ -z "$HOST_SYSTEM"      && -n "$val" ]] && HOST_SYSTEM="$val"
  val=$(_tv "$file" vm_folder);                   [[ -z "$VM_FOLDER"        && -n "$val" ]] && VM_FOLDER="$val"

  # --- Content Library ---
  val=$(_tv "$file" content_library_name);        [[ -z "$CONTENT_LIBRARY"  && -n "$val" ]] && CONTENT_LIBRARY="$val"
  val=$(_tv "$file" content_library_item_name);   [[ -z "$LIBRARY_ITEM"     && -n "$val" ]] && LIBRARY_ITEM="$val"

  # --- Deployment mode ---
  val=$(_tv "$file" deployment_mode);             [[ -n "$val" ]] && DEPLOYMENT_MODE="$val"

  # --- Node definition ---
  val=$(_tv "$file" resource_name_prefix);        [[ -z "$PREFIX"           && -n "$val" ]] && PREFIX="$val"
  val=$(_tv "$file" num_nodes);                   [[ -n "$val" ]] && NUM_NODES="$val"
  val=$(_tv "$file" num_cpus);                    [[ -n "$val" ]] && NUM_CPUS="$val"
  val=$(_tv "$file" memory_mb);                   [[ -n "$val" ]] && MEMORY_MB="$val"
  val=$(_tv "$file" subnet_mask);                 [[ -z "$SUBNET_MASK"      && -n "$val" ]] && SUBNET_MASK="$val"
  val=$(_tv "$file" gateway);                     [[ -z "$GATEWAY"          && -n "$val" ]] && GATEWAY="$val"

  # --- Extra disks ---
  val=$(_tv "$file" metadata_disk_size_gb);       [[ -n "$val" ]] && METADATA_DISK_GB="$val"
  val=$(_tv "$file" data_disk_size_gb);           [[ -n "$val" ]] && DATA_DISK_GB="$val"
  val=$(_tv "$file" metadata_disk_count);         [[ -n "$val" ]] && METADATA_DISK_COUNT="$val"
  val=$(_tv "$file" data_disk_count);             [[ -n "$val" ]] && DATA_DISK_COUNT="$val"

  # --- Networks ---
  val=$(_tv "$file" frontend_network);            [[ -z "$FRONTEND_NETWORK"      && -n "$val" ]] && FRONTEND_NETWORK="$val"
  val=$(_tv "$file" enable_secondary_network);    [[ "$val" == "true" ]] && ENABLE_SECONDARY_NETWORK=1
  val=$(_tv "$file" secondary_network);           [[ -z "$SECONDARY_NETWORK"     && -n "$val" ]] && SECONDARY_NETWORK="$val"

  # --- Cluster configuration (cluster_init) ---
  val=$(_tv "$file" cluster_name);                [[ -z "$CLUSTER_NAME"          && -n "$val" ]] && CLUSTER_NAME="$val"
  val=$(_tv "$file" hostname);                    [[ -z "$HOSTNAME"              && -n "$val" ]] && HOSTNAME="$val"
  val=$(_tv "$file" dns_server_ips);              [[ -z "$DNS_SERVERS_RAW"       && -n "$val" ]] && DNS_SERVERS_RAW="$val"
  val=$(_tv "$file" ntp_servers);                 [[ -z "$NTP_SERVERS_RAW"       && -n "$val" ]] && NTP_SERVERS_RAW="$val"
  val=$(_tv "$file" domain_names);                [[ -z "$DOMAIN_NAMES_RAW"      && -n "$val" ]] && DOMAIN_NAMES_RAW="$val"
  val=$(_tv "$file" apps_subnet);                 [[ -z "$APPS_SUBNET"           && -n "$val" ]] && APPS_SUBNET="$val"
  val=$(_tv "$file" apps_subnet_mask);            [[ -z "$APPS_SUBNET_MASK"      && -n "$val" ]] && APPS_SUBNET_MASK="$val"

  # --- Lists ---
  if [[ -z "$NODE_IPS_RAW" ]]; then
    NODE_IPS_RAW=$(_tvlist "$file" node_ips)
  fi
  if [[ -z "$DATASTORE_LIST" ]]; then
    DATASTORE_LIST=$(_tvlist "$file" datastore)
  fi
  if [[ -z "$SECONDARY_NODE_IPS_RAW" ]]; then
    SECONDARY_NODE_IPS_RAW=$(_tvlist "$file" secondary_node_ips)
  fi
  if [[ -z "$CLUSTER_VIPS_RAW" ]]; then
    CLUSTER_VIPS_RAW=$(_tvlist "$file" cluster_vips)
  fi

  info "  vcenter  = $VC_HOST"
  info "  nodes    = $NUM_NODES  ips = $NODE_IPS_RAW"
  info "  dslist   = $DATASTORE_LIST"
  [[ -n "$CLUSTER_NAME" ]] && info "  cluster  = $CLUSTER_NAME  hostname = $HOSTNAME"
}

###############################################################################
# Argument parsing
###############################################################################
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tfvars)                 TFVARS_FILE="$2";            shift 2 ;;
    --vcenter)                VC_HOST="$2";                shift 2 ;;
    --user)                   VC_USER="$2";                shift 2 ;;
    --password)               VC_PASS="$2";                shift 2 ;;
    --insecure)               VC_INSECURE=1;               shift 1 ;;
    --datacenter)             DATACENTER="$2";             shift 2 ;;
    --cluster)                CLUSTER="$2";                shift 2 ;;
    --resource-pool)          RESOURCE_POOL="$2";          shift 2 ;;
    --datastore)              DATASTORE_LIST="$2";         shift 2 ;;
    --host)                   HOST_SYSTEM="$2";            shift 2 ;;
    --frontend-network)       FRONTEND_NETWORK="$2";       shift 2 ;;
    --enable-secondary)       ENABLE_SECONDARY_NETWORK=1;  shift 1 ;;
    --secondary-network)      SECONDARY_NETWORK="$2";      shift 2 ;;
    --secondary-node-ips)     SECONDARY_NODE_IPS_RAW="$2"; shift 2 ;;
    --content-library)        CONTENT_LIBRARY="$2";        shift 2 ;;
    --library-item)           LIBRARY_ITEM="$2";           shift 2 ;;
    --vm-folder)              VM_FOLDER="$2";              shift 2 ;;
    --prefix)                 PREFIX="$2";                 shift 2 ;;
    --num-nodes)              NUM_NODES="$2";              shift 2 ;;
    --num-cpus)               NUM_CPUS="$2";               shift 2 ;;
    --memory-mb)              MEMORY_MB="$2";              shift 2 ;;
    --metadata-disk-gb)       METADATA_DISK_GB="$2";       shift 2 ;;
    --data-disk-gb)           DATA_DISK_GB="$2";           shift 2 ;;
    --boot-disk-gb)           BOOT_DISK_GB="$2";           shift 2 ;;
    --node-ips)               NODE_IPS_RAW="$2";           shift 2 ;;
    --subnet-mask)            SUBNET_MASK="$2";            shift 2 ;;
    --gateway)                GATEWAY="$2";                shift 2 ;;
    --dns-servers)            DNS_SERVERS_RAW="$2";        shift 2 ;;
    --ntp-servers)            NTP_SERVERS_RAW="$2";        shift 2 ;;
    --domain-names)           DOMAIN_NAMES_RAW="$2";       shift 2 ;;
    --cluster-name)           CLUSTER_NAME="$2";           shift 2 ;;
    --hostname)               HOSTNAME="$2";               shift 2 ;;
    --apps-subnet)            APPS_SUBNET="$2";            shift 2 ;;
    --apps-subnet-mask)       APPS_SUBNET_MASK="$2";       shift 2 ;;
    --cluster-vips)           CLUSTER_VIPS_RAW="$2";       shift 2 ;;
    --deployment-mode)        DEPLOYMENT_MODE="$2";        shift 2 ;;
    --ssh-check)              SSH_CHECK=1;                 shift 1 ;;
    --help|-h)
      sed -n '/^# PURPOSE/,/^# ===/{ /^# ===/d; s/^# //; s/^#$//; p }' "$0"
      exit 0 ;;
    *) printf "Unknown option: %s\nUse --help for usage.\n" "$1"; exit 1 ;;
  esac
done

# Load tfvars (CLI flags set above take precedence if already populated)
[[ -n "$TFVARS_FILE" ]] && parse_tfvars "$TFVARS_FILE"

###############################################################################
# Validate mandatory inputs
###############################################################################
MISSING=()
[[ -z "$VC_HOST"          ]] && MISSING+=("--vcenter         (vsphere_server in tfvars)")
[[ -z "$VC_USER"          ]] && MISSING+=("--user            (vsphere_user in tfvars)")
[[ -z "$VC_PASS"          ]] && MISSING+=("--password        (vsphere_password in tfvars)")
[[ -z "$DATACENTER"       ]] && MISSING+=("--datacenter      (datacenter in tfvars)")
[[ -z "$CLUSTER"          ]] && MISSING+=("--cluster         (cluster_compute_resource in tfvars)")
[[ -z "$HOST_SYSTEM"      ]] && MISSING+=("--host            (host_system in tfvars)")
[[ -z "$DATASTORE_LIST"   ]] && MISSING+=("--datastore       (datastore in tfvars)")
[[ -z "$FRONTEND_NETWORK" ]] && MISSING+=("--frontend-network (frontend_network in tfvars)")
[[ -z "$CONTENT_LIBRARY"  ]] && MISSING+=("--content-library (content_library_name in tfvars)")
[[ -z "$LIBRARY_ITEM"     ]] && MISSING+=("--library-item    (content_library_item_name in tfvars)")
[[ -z "$NODE_IPS_RAW"     ]] && MISSING+=("--node-ips        (node_ips in tfvars)")
[[ -z "$GATEWAY"          ]] && MISSING+=("--gateway         (gateway in tfvars)")
[[ -z "$DNS_SERVERS_RAW"  ]] && MISSING+=("--dns-servers     (dns_server_ips in tfvars)")
[[ -z "$NTP_SERVERS_RAW"  ]] && MISSING+=("--ntp-servers     (ntp_servers in tfvars)")

if [[ ${#MISSING[@]} -gt 0 ]]; then
  printf "${RED}ERROR: Missing required inputs:${NC}\n"
  for m in "${MISSING[@]}"; do printf "  - %s\n" "$m"; done
  printf "\nRun with --help for usage, or use --tfvars <path> to load from file.\n"
  exit 1
fi

###############################################################################
# Build govc environment
# Use separate GOVC_USERNAME / GOVC_PASSWORD variables instead of embedding
# credentials in the URL — prevents the password appearing in process lists,
# govc error messages, and shell history.
###############################################################################
export GOVC_URL="https://${VC_HOST}"
export GOVC_USERNAME="${VC_USER}"
export GOVC_PASSWORD="${VC_PASS}"
export GOVC_INSECURE="${VC_INSECURE}"
export GOVC_DATACENTER="${DATACENTER}"

# Split comma-separated inputs into arrays
IFS=',' read -r -a NODE_IPS         <<< "$NODE_IPS_RAW"
IFS=',' read -r -a DATASTORES       <<< "$DATASTORE_LIST"
IFS=',' read -r -a DNS_SERVERS      <<< "$DNS_SERVERS_RAW"
IFS=',' read -r -a NTP_SERVERS      <<< "$NTP_SERVERS_RAW"
IFS=',' read -r -a SECONDARY_NODE_IPS <<< "${SECONDARY_NODE_IPS_RAW:-}"
IFS=',' read -r -a CLUSTER_VIPS     <<< "${CLUSTER_VIPS_RAW:-}"

# Trim whitespace from each element
for i in "${!NODE_IPS[@]}";           do NODE_IPS[$i]="${NODE_IPS[$i]// /}";                   done
for i in "${!DATASTORES[@]}";         do DATASTORES[$i]="${DATASTORES[$i]// /}";               done
for i in "${!DNS_SERVERS[@]}";        do DNS_SERVERS[$i]="${DNS_SERVERS[$i]// /}";             done
for i in "${!NTP_SERVERS[@]}";        do NTP_SERVERS[$i]="${NTP_SERVERS[$i]// /}";             done
for i in "${!SECONDARY_NODE_IPS[@]}"; do SECONDARY_NODE_IPS[$i]="${SECONDARY_NODE_IPS[$i]// /}"; done
for i in "${!CLUSTER_VIPS[@]}";       do CLUSTER_VIPS[$i]="${CLUSTER_VIPS[$i]// /}";           done

# Disk space requirements
# clustered: boot + (metadata_count * metadata_gb) + (data_count * data_gb) per node
# robo:      boot only
if [[ "$DEPLOYMENT_MODE" == "clustered" ]]; then
  DISK_PER_NODE_GB=$(( BOOT_DISK_GB + (METADATA_DISK_COUNT * METADATA_DISK_GB) + (DATA_DISK_COUNT * DATA_DISK_GB) ))
else
  DISK_PER_NODE_GB="${BOOT_DISK_GB}"
fi
TOTAL_DISK_GB=$(( DISK_PER_NODE_GB * NUM_NODES ))
MEMORY_GIB=$(( MEMORY_MB / 1024 ))
TOTAL_MEMORY_GIB=$(( MEMORY_GIB * NUM_NODES ))
TOTAL_VCPUS=$(( NUM_CPUS * NUM_NODES ))

###############################################################################
# HEADER
###############################################################################
printf "\n"
printf "${BOLD}${CYAN}================================================================${NC}\n"
printf "${BOLD}${CYAN}  IBM Storage Defender Data Protect — vCenter Pre-Flight Check  ${NC}\n"
printf "${BOLD}${CYAN}================================================================${NC}\n\n"
info "vCenter         : ${VC_HOST}"
info "Datacenter      : ${DATACENTER}"
info "Cluster         : ${CLUSTER}"
info "ESXi Host       : ${HOST_SYSTEM}"
info "Datastores      : ${DATASTORE_LIST}"
info "Deployment mode : ${DEPLOYMENT_MODE}"
info "Nodes           : ${NUM_NODES} x ${NUM_CPUS} vCPU / ${MEMORY_GIB} GiB RAM each"
info "Node IPs        : $(echo "$NODE_IPS_RAW" | tr ',' ' ')"
[[ -n "$CLUSTER_NAME" ]] && info "Cluster name    : ${CLUSTER_NAME}  (hostname: ${HOSTNAME:-n/a})"
printf "\n"
info "Disk layout per node (${DEPLOYMENT_MODE}):"
info "  Boot disk        : ${BOOT_DISK_GB} GiB  (OVA root OS disk, thick-provisioned)"
if [[ "$DEPLOYMENT_MODE" == "clustered" ]]; then
  info "  Metadata disk(s) : ${METADATA_DISK_COUNT} x ${METADATA_DISK_GB} GiB  (Cohesity cluster metadata — Independent Persistent)"
  info "  Data disk(s)     : ${DATA_DISK_COUNT} x ${DATA_DISK_GB} GiB  (Cohesity backup data storage — Independent Persistent)"
  info "  Total per node   : ${DISK_PER_NODE_GB} GiB"
else
  info "  Total per node   : ${BOOT_DISK_GB} GiB  (ROBO mode — no extra disks added)"
fi
info "Total disk needed: ${TOTAL_DISK_GB} GiB across ${#DATASTORES[@]} datastore(s)"
printf "\n"

###############################################################################
# CHECK 1 — Tool dependencies
###############################################################################
hdr "1. Tool Dependencies"

check_cmd() {
  if command -v "$1" &>/dev/null; then
    pass "$1 found: $(command -v "$1")"
  else
    fail "$1 not found in PATH"
  fi
}
check_cmd govc
check_cmd nc
check_cmd python3
if command -v dig &>/dev/null; then
  pass "dig found: $(command -v dig)"
elif command -v nslookup &>/dev/null; then
  pass "nslookup found: $(command -v nslookup)"
else
  fail "Neither dig nor nslookup found — DNS checks will be incomplete"
fi
if [[ $SSH_CHECK -eq 1 ]]; then
  check_cmd ssh
fi

###############################################################################
# CHECK 2 — vCenter connectivity and authentication
###############################################################################
hdr "2. vCenter Connectivity & Authentication"

VC_ABOUT=$(govc about 2>&1 || true)
if echo "$VC_ABOUT" | grep -qi "version\|vcenter\|api"; then
  VC_VER=$(echo "$VC_ABOUT" | grep -i "version" | head -1 | sed 's/^[[:space:]]*//' || true)
  pass "Connected to vCenter: ${VC_VER:-OK}"
else
  fail "Cannot connect to vCenter at ${VC_HOST} — check credentials, network, SSL"
  printf "${RED}FATAL: Cannot reach vCenter. Subsequent checks may be unreliable.${NC}\n"
fi

###############################################################################
# CHECK 3 — VMware infrastructure objects
###############################################################################
hdr "3. VMware Infrastructure Objects"

# Datacenter
if govc datacenter.info "${DATACENTER}" &>/dev/null 2>&1; then
  pass "Datacenter exists: ${DATACENTER}"
else
  fail "Datacenter not found: ${DATACENTER}"
fi

# Compute cluster
CLUSTER_PATH="/${DATACENTER}/host/${CLUSTER}"
if govc cluster.usage "${CLUSTER_PATH}" &>/dev/null 2>&1; then
  pass "Compute cluster exists: ${CLUSTER}"
else
  fail "Compute cluster not found: ${CLUSTER}"
fi

# ESXi host
HOST_INFO=$(govc host.info "/${DATACENTER}/host/${CLUSTER}/${HOST_SYSTEM}" 2>/dev/null || true)
if [[ -n "$HOST_INFO" ]]; then
  pass "ESXi host found: ${HOST_SYSTEM}"
else
  fail "ESXi host not found: ${HOST_SYSTEM}"
fi

# Datastores
for DS in "${DATASTORES[@]}"; do
  [[ -z "$DS" ]] && continue
  if govc datastore.info "${DS}" &>/dev/null 2>&1; then
    pass "Datastore exists: ${DS}"
  else
    fail "Datastore not found: ${DS}"
  fi
done

# Helper: check a network by name — works for both standard port groups and
# dvPortGroups (govc network.info does not support dvPortGroups by name).
net_exists() {
  local name="$1"
  govc find "/${DATACENTER}" -type n -name "${name}" 2>/dev/null | grep -qF "${name}"
}

# Frontend network
if net_exists "${FRONTEND_NETWORK}"; then
  NET_PATH=$(govc find "/${DATACENTER}" -type n -name "${FRONTEND_NETWORK}" 2>/dev/null | head -1)
  pass "Frontend network exists: ${FRONTEND_NETWORK}  (${NET_PATH})"
else
  fail "Frontend network not found: ${FRONTEND_NETWORK}"
  info "  Available networks in datacenter:"
  govc find "/${DATACENTER}" -type n 2>/dev/null | sed 's/^/    /' || true
fi

# Secondary network (when enable_secondary_network = true)
if [[ $ENABLE_SECONDARY_NETWORK -eq 1 ]]; then
  if [[ -z "$SECONDARY_NETWORK" ]]; then
    fail "enable_secondary_network = true but secondary_network is not set"
  elif net_exists "${SECONDARY_NETWORK}"; then
    SEC_PATH=$(govc find "/${DATACENTER}" -type n -name "${SECONDARY_NETWORK}" 2>/dev/null | head -1)
    pass "Secondary network exists: ${SECONDARY_NETWORK}  (${SEC_PATH})"
  else
    fail "Secondary network not found: ${SECONDARY_NETWORK}"
  fi
else
  info "  Secondary network disabled (enable_secondary_network = false) — skipped"
fi

# VM folder (if specified)
if [[ -n "$VM_FOLDER" ]]; then
  FOLDER_INFO=$(govc folder.info "/${DATACENTER}/vm/${VM_FOLDER}" 2>/dev/null || true)
  if [[ -n "$FOLDER_INFO" ]]; then
    pass "VM folder exists: ${VM_FOLDER}"
  else
    warn "VM folder not found: ${VM_FOLDER} — Terraform will create it automatically"
  fi
fi

###############################################################################
# CHECK 4 — Datastore free space
###############################################################################
hdr "4. Datastore Free Space"

TOTAL_FREE_GIB=0
for DS in "${DATASTORES[@]}"; do
  [[ -z "$DS" ]] && continue
  DS_STATS=$(govc datastore.info "${DS}" 2>/dev/null || true)
  if [[ -z "$DS_STATS" ]]; then
    warn "Cannot read stats for datastore ${DS}"
    continue
  fi
  DS_FREE_RAW=$(echo "$DS_STATS" | grep -i "free"     | grep -oE '[0-9]+(\.[0-9]+)?' | head -1 || echo "0")
  DS_CAP_RAW=$(echo  "$DS_STATS" | grep -i "capacity" | grep -oE '[0-9]+(\.[0-9]+)?' | head -1 || echo "0")
  DS_FREE_GIB=$(printf "%.0f" "${DS_FREE_RAW:-0}")
  DS_CAP_GIB=$(printf  "%.0f" "${DS_CAP_RAW:-0}")
  info "  ${DS}: ${DS_FREE_GIB} GiB free / ${DS_CAP_GIB} GiB total"
  TOTAL_FREE_GIB=$(( TOTAL_FREE_GIB + DS_FREE_GIB ))
done

if [[ $TOTAL_FREE_GIB -ge $TOTAL_DISK_GB ]]; then
  pass "Datastore space: ${TOTAL_FREE_GIB} GiB free >= ${TOTAL_DISK_GB} GiB required (${NUM_NODES} nodes x ${DISK_PER_NODE_GB} GiB)"
else
  fail "Datastore space: only ${TOTAL_FREE_GIB} GiB free, need ${TOTAL_DISK_GB} GiB for ${NUM_NODES} nodes"
fi

# Metadata disk minimum — Cohesity cluster create enforces >= 150 GiB for metadata disks.
# Surface the error here so it is caught before a 15-25 minute deployment attempt.
if [[ "$DEPLOYMENT_MODE" == "clustered" ]]; then
  METADATA_MIN_GIB=150
  if [[ $METADATA_DISK_GB -ge $METADATA_MIN_GIB ]]; then
    pass "Metadata disk size: ${METADATA_DISK_GB} GiB >= ${METADATA_MIN_GIB} GiB (Cohesity minimum)"
  else
    fail "Metadata disk size: ${METADATA_DISK_GB} GiB < ${METADATA_MIN_GIB} GiB minimum enforced by Cohesity cluster create"
    info "  Set metadata_disk_size_gb >= 150 in terraform.tfvars (recommended: 200)"
  fi
  DATA_MIN_GIB=150
  if [[ $DATA_DISK_GB -ge $DATA_MIN_GIB ]]; then
    pass "Data disk size: ${DATA_DISK_GB} GiB >= ${DATA_MIN_GIB} GiB (Cohesity minimum)"
  else
    fail "Data disk size: ${DATA_DISK_GB} GiB < ${DATA_MIN_GIB} GiB minimum enforced by Cohesity cluster create"
    info "  Set data_disk_size_gb >= 150 in terraform.tfvars (recommended: 200)"
  fi
fi

###############################################################################
# CHECK 5 — ESXi host memory
###############################################################################
hdr "5. ESXi Host Memory"

HOST_MEM_INFO=$(govc host.info -json "/${DATACENTER}/host/${CLUSTER}/${HOST_SYSTEM}" 2>/dev/null || true)
if [[ -n "$HOST_MEM_INFO" ]] && command -v python3 &>/dev/null; then
  read -r HOST_MEM_TOTAL_GIB HOST_MEM_USED_GIB <<< "$(python3 -c "
import sys, json
try:
    d = json.loads(sys.stdin.read())
    h = d['hostSystems'][0]
    total = h['summary']['hardware']['memorySize']           # bytes
    used  = h['summary']['quickStats']['overallMemoryUsage'] # MiB
    print(total // (1024**3), used // 1024)
except Exception:
    print(0, 0)
" <<< "$HOST_MEM_INFO")"
  HOST_MEM_FREE_GIB=$(( HOST_MEM_TOTAL_GIB - HOST_MEM_USED_GIB ))
  info "  Host RAM: ${HOST_MEM_FREE_GIB} GiB free / ${HOST_MEM_TOTAL_GIB} GiB total (used: ${HOST_MEM_USED_GIB} GiB)"
  if [[ $HOST_MEM_FREE_GIB -ge $TOTAL_MEMORY_GIB ]]; then
    pass "Host memory: ${HOST_MEM_FREE_GIB} GiB free >= ${TOTAL_MEMORY_GIB} GiB required (${NUM_NODES} x ${MEMORY_GIB} GiB)"
  else
    fail "Host memory: ${HOST_MEM_FREE_GIB} GiB free < ${TOTAL_MEMORY_GIB} GiB needed — reduce memory_mb or use a larger host"
  fi
else
  warn "Could not retrieve host memory info for ${HOST_SYSTEM} (need python3)"
fi

###############################################################################
# CHECK 6 — Compute cluster vCPU capacity
###############################################################################
hdr "6. Compute Cluster CPU Capacity"

CLUSTER_USAGE=$(govc cluster.usage "${CLUSTER_PATH}" 2>/dev/null || true)
if [[ -n "$CLUSTER_USAGE" ]]; then
  # govc cluster.usage outputs lines like "CPU free:   341.2GHz" and "Memory free: 3.1TB"
  CPU_FREE_RAW=$(echo  "$CLUSTER_USAGE" | grep -i "cpu free"     | grep -oE '[0-9]+(\.[0-9]+)?' | head -1 || echo 0)
  CPU_CAP_RAW=$(echo   "$CLUSTER_USAGE" | grep -i "cpu capacity" | grep -oE '[0-9]+(\.[0-9]+)?' | head -1 || echo 0)
  CPU_FREE_UNIT=$(echo "$CLUSTER_USAGE" | grep -i "cpu free"     | grep -oE '[A-Za-z]+Hz'        | head -1 || echo GHz)
  MEM_FREE_RAW=$(echo  "$CLUSTER_USAGE" | grep -i "memory free"  | grep -oE '[0-9]+(\.[0-9]+)?' | head -1 || echo 0)
  MEM_FREE_UNIT=$(echo "$CLUSTER_USAGE" | grep -i "memory free"  | grep -oE '[A-Za-z]B'          | head -1 || echo TB)

  info "  Cluster CPU : ${CPU_FREE_RAW} ${CPU_FREE_UNIT} free of ${CPU_CAP_RAW} ${CPU_FREE_UNIT} total"
  info "  Cluster RAM : ${MEM_FREE_RAW} ${MEM_FREE_UNIT} free"
  info "  Required    : ~$((TOTAL_VCPUS * 2)) GHz estimate for ${TOTAL_VCPUS} vCPUs"

  CPU_OK=$(python3 -c "
free_raw=${CPU_FREE_RAW}; unit='${CPU_FREE_UNIT}'
free_ghz = free_raw * 1000 if unit == 'THz' else free_raw if unit == 'GHz' else free_raw / 1000
needed_ghz = ${TOTAL_VCPUS} * 2
print('yes' if free_ghz >= needed_ghz else 'no')
" 2>/dev/null || echo "unknown")

  if [[ "$CPU_OK" == "yes" ]]; then
    pass "Cluster CPU: ${CPU_FREE_RAW} ${CPU_FREE_UNIT} free >= estimated $((TOTAL_VCPUS * 2)) GHz for ${TOTAL_VCPUS} vCPUs"
  elif [[ "$CPU_OK" == "no" ]]; then
    warn "Cluster CPU may be tight: ${CPU_FREE_RAW} ${CPU_FREE_UNIT} free vs. ~$((TOTAL_VCPUS * 2)) GHz needed — verify manually"
  else
    warn "Could not compare CPU capacity — check manually: ${CPU_FREE_RAW} ${CPU_FREE_UNIT} free"
  fi
else
  warn "Cannot read cluster CPU usage for ${CLUSTER}"
fi

###############################################################################
# CHECK 7 — Content Library and OVA item
###############################################################################
hdr "7. Content Library"

LIB_INFO=$(govc library.info "${CONTENT_LIBRARY}" 2>/dev/null || true)
if [[ -n "$LIB_INFO" ]]; then
  pass "Content Library exists: ${CONTENT_LIBRARY}"
  ITEM_LIST=$(govc library.ls "/${CONTENT_LIBRARY}/" 2>/dev/null || true)
  if echo "$ITEM_LIST" | grep -qF "${LIBRARY_ITEM}"; then
    pass "Library item found: ${LIBRARY_ITEM}"
  else
    fail "Library item NOT found: ${LIBRARY_ITEM} in ${CONTENT_LIBRARY}"
    info "  Upload with: govc library.import ${CONTENT_LIBRARY} /path/to/cohesity.ova"
    info "  Available items:"
    echo "$ITEM_LIST" | sed 's/^/    /'
  fi
else
  fail "Content Library not found: ${CONTENT_LIBRARY}"
  info "  Create with: govc library.create ${CONTENT_LIBRARY}"
fi

###############################################################################
# CHECK 8 — VM name conflicts
###############################################################################
hdr "8. VM Name Conflicts"

if [[ -n "$PREFIX" ]]; then
  for (( i=1; i<=NUM_NODES; i++ )); do
    VM_NAME=$(printf "%s-node-%02d" "$PREFIX" "$i")
    EXISTING_VM=$(govc find "/${DATACENTER}/vm" -type m -name "${VM_NAME}" 2>/dev/null || true)
    if [[ -n "$EXISTING_VM" ]]; then
      fail "VM '${VM_NAME}' already exists: ${EXISTING_VM}"
    else
      pass "VM name available: ${VM_NAME}"
    fi
  done
else
  warn "resource_name_prefix not set — skipping VM name conflict check"
fi

###############################################################################
# CHECK 9 — IP address availability (ping)
###############################################################################
hdr "9. IP Address Availability (ping)"

info "  Primary node IPs:"
for IP in "${NODE_IPS[@]}"; do
  [[ -z "$IP" ]] && continue
  if ping -c 1 -W 1 "$IP" &>/dev/null 2>&1; then
    fail "IP ${IP} already responds to ping — may be in use by another host"
  else
    pass "IP ${IP} does not respond to ping — available"
  fi
done

# Secondary node IPs
if [[ $ENABLE_SECONDARY_NETWORK -eq 1 && ${#SECONDARY_NODE_IPS[@]} -gt 0 ]]; then
  info "  Secondary node IPs:"
  for IP in "${SECONDARY_NODE_IPS[@]}"; do
    [[ -z "$IP" ]] && continue
    if ping -c 1 -W 1 "$IP" &>/dev/null 2>&1; then
      fail "Secondary IP ${IP} already responds to ping — may be in use"
    else
      pass "Secondary IP ${IP} does not respond to ping — available"
    fi
  done
fi

# Cluster VIPs
if [[ ${#CLUSTER_VIPS[@]} -gt 0 ]]; then
  info "  Cluster VIPs:"
  for IP in "${CLUSTER_VIPS[@]}"; do
    [[ -z "$IP" ]] && continue
    if ping -c 1 -W 1 "$IP" &>/dev/null 2>&1; then
      fail "Cluster VIP ${IP} already responds to ping — it must be free before deployment"
    else
      pass "Cluster VIP ${IP} does not respond to ping — available"
    fi
  done
fi

###############################################################################
# CHECK 10 — Gateway reachability
###############################################################################
hdr "10. Gateway Reachability"

if [[ -n "$GATEWAY" ]]; then
  if ping -c 2 -W 2 "$GATEWAY" &>/dev/null 2>&1; then
    pass "Gateway ${GATEWAY} is reachable"
  else
    fail "Gateway ${GATEWAY} is NOT reachable"
  fi
fi

###############################################################################
# CHECK 11 — DNS server reachability
###############################################################################
hdr "11. DNS Server Reachability (TCP/53)"

for DNS in "${DNS_SERVERS[@]}"; do
  [[ -z "$DNS" ]] && continue
  if nc -z -w 3 "$DNS" 53 2>/dev/null; then
    pass "DNS ${DNS}: TCP/53 reachable"
    if command -v dig &>/dev/null; then
      RESOLVED=$(dig +short +timeout=3 @"$DNS" "$VC_HOST" A 2>/dev/null | head -1 || true)
      if [[ -n "$RESOLVED" ]]; then
        pass "DNS ${DNS}: resolves ${VC_HOST} -> ${RESOLVED}"
      else
        warn "DNS ${DNS}: could not resolve ${VC_HOST} — check forward DNS entries"
      fi
    fi
  else
    fail "DNS ${DNS}: TCP/53 NOT reachable — cluster DNS configuration will fail"
  fi
done

###############################################################################
# CHECK 12 — Reverse DNS for node IPs
###############################################################################
hdr "12. Reverse DNS for Node IPs"

for IP in "${NODE_IPS[@]}"; do
  [[ -z "$IP" ]] && continue
  PTR=""
  if command -v dig &>/dev/null; then
    PTR=$(dig +short +timeout=3 -x "$IP" 2>/dev/null | head -1 || true)
  elif command -v nslookup &>/dev/null; then
    PTR=$(nslookup "$IP" 2>/dev/null | grep -i "name" | head -1 || true)
  fi
  if [[ -n "$PTR" ]]; then
    pass "PTR ${IP} -> ${PTR}"
  else
    warn "No PTR record for ${IP} — not required but recommended for Cohesity DNS health checks"
  fi
done

###############################################################################
# CHECK 13 — NTP server reachability
###############################################################################
hdr "13. NTP Server Reachability (UDP/123)"

for NTP in "${NTP_SERVERS[@]}"; do
  [[ -z "$NTP" ]] && continue
  if nc -z -u -w 3 "$NTP" 123 2>/dev/null; then
    pass "NTP ${NTP}: UDP/123 reachable"
  elif ping -c 1 -W 2 "$NTP" &>/dev/null 2>&1; then
    warn "NTP ${NTP}: responds to ping but UDP/123 check inconclusive — verify NTP service is running"
  else
    fail "NTP ${NTP}: NOT reachable on UDP/123 — Cohesity cluster create will reject unreachable NTP servers"
  fi
done

###############################################################################
# CHECK 14 — vCenter DNS resolution (from this machine)
###############################################################################
hdr "14. vCenter Hostname DNS Resolution"

if [[ "$VC_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  info "vCenter specified as IP ${VC_HOST} — DNS check skipped"
else
  VC_RESOLVED=""
  if command -v dig &>/dev/null; then
    VC_RESOLVED=$(dig +short +timeout=5 "$VC_HOST" A 2>/dev/null | head -1 || true)
  elif command -v nslookup &>/dev/null; then
    VC_RESOLVED=$(nslookup "$VC_HOST" 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | tail -1 || true)
  fi
  if [[ -n "$VC_RESOLVED" ]]; then
    pass "vCenter ${VC_HOST} resolves to ${VC_RESOLVED}"
  else
    warn "vCenter hostname ${VC_HOST} did not resolve — check DNS or use an IP address"
  fi
fi

###############################################################################
# CHECK 15 — Cluster hostname (vipHostName) reachability
###############################################################################
hdr "15. Cluster Hostname / VIP Reachability"

if [[ -z "$HOSTNAME" ]]; then
  warn "hostname not set in tfvars — skipping cluster hostname check"
  info "  Set 'hostname' to node_ips[0] (pre-VIP) or the cluster VIP FQDN"
else
  # If HOSTNAME is an IP, just ping it; if it's a name, resolve first.
  if [[ "$HOSTNAME" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    info "  Cluster hostname is IP ${HOSTNAME} (node_ips[0]) — expected to be free before first deploy"
    # It should NOT respond yet (same logic as node IPs) unless re-checking an existing cluster.
    if ping -c 1 -W 1 "$HOSTNAME" &>/dev/null 2>&1; then
      warn "Cluster hostname ${HOSTNAME} already responds to ping — existing cluster or IP conflict"
    else
      pass "Cluster hostname ${HOSTNAME} does not respond — available for first deployment"
    fi
  else
    H_RESOLVED=""
    if command -v dig &>/dev/null; then
      H_RESOLVED=$(dig +short +timeout=5 "$HOSTNAME" A 2>/dev/null | head -1 || true)
    elif command -v nslookup &>/dev/null; then
      H_RESOLVED=$(nslookup "$HOSTNAME" 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | tail -1 || true)
    fi
    if [[ -n "$H_RESOLVED" ]]; then
      pass "Cluster hostname ${HOSTNAME} resolves to ${H_RESOLVED}"
    else
      warn "Cluster hostname ${HOSTNAME} did not resolve — add a DNS record pointing to the cluster VIP"
    fi
  fi
fi

###############################################################################
# CHECK 16 — apps_subnet / apps_subnet_mask (clustered mode)
###############################################################################
hdr "16. Apps Subnet (Internal Kubernetes Overlay)"

if [[ "$DEPLOYMENT_MODE" == "clustered" ]]; then
  if [[ -n "$APPS_SUBNET" && -n "$APPS_SUBNET_MASK" ]]; then
    pass "apps_subnet set: ${APPS_SUBNET} / ${APPS_SUBNET_MASK}"
    # Warn if apps_subnet overlaps with the node subnet (basic heuristic)
    APPS_FIRST_OCTET=$(echo "$APPS_SUBNET" | cut -d. -f1)
    NODE_FIRST_OCTET=$(echo "${NODE_IPS[0]:-0}" | cut -d. -f1)
    if [[ "$APPS_FIRST_OCTET" == "$NODE_FIRST_OCTET" ]]; then
      warn "apps_subnet ${APPS_SUBNET} may overlap with node network ${NODE_IPS[0]} — verify there is no conflict"
      warn "  Recommended: use an RFC 1918 range that does not overlap with your node or gateway subnet"
    fi
  elif [[ -n "$APPS_SUBNET" || -n "$APPS_SUBNET_MASK" ]]; then
    fail "apps_subnet and apps_subnet_mask must both be set or both be empty (got: subnet='${APPS_SUBNET}' mask='${APPS_SUBNET_MASK}')"
    info "  Both are required by POST /v2/clusters (Cohesity 7.4.x enforces this)"
  else
    warn "apps_subnet / apps_subnet_mask not set — required for Cohesity 7.4.x cluster create"
    info "  Set apps_subnet and apps_subnet_mask in terraform.tfvars"
    info "  Example: apps_subnet = \"192.168.0.0\"  apps_subnet_mask = \"255.255.0.0\""
  fi
else
  info "  ROBO deployment mode — apps_subnet not required"
fi

###############################################################################
# CHECK 17 — SSH / iris_cli (optional)
###############################################################################
if [[ $SSH_CHECK -eq 1 ]]; then
  hdr "17. SSH Reachability of Node IPs (post-boot)"
  for IP in "${NODE_IPS[@]}"; do
    [[ -z "$IP" ]] && continue
    if nc -z -w 5 "$IP" 22 2>/dev/null; then
      pass "SSH/22 reachable: ${IP}"
      # Note: cluster creation no longer uses SSH — the custom Terraform provider
      # calls the Cohesity REST API directly.  SSH is only needed for node scale-up.
      info "  Node ${IP} is SSH-reachable. REST-only cluster creation will work."
      info "  SSH is required only for node scale-up (iris_cli cluster add-nodes)."
    else
      warn "SSH/22 not reachable: ${IP} — expected if VMs not yet deployed or SSH is disabled"
      info "  To enable: Cohesity UI → Admin → Security → SSH Settings → Enable SSH"
    fi
  done
fi

###############################################################################
# CHECK 18 — vSwitch promiscuous mode advisory
###############################################################################
hdr "18. Port Group Promiscuous Mode"

PG_FULL_PATH=$(govc find "/${DATACENTER}" -type n -name "${FRONTEND_NETWORK}" 2>/dev/null | head -1 || true)
PROMISC=""
if [[ -n "$PG_FULL_PATH" ]] && command -v python3 &>/dev/null; then
  PG_JSON=$(govc dvs.portgroup.info -json "${PG_FULL_PATH}" 2>/dev/null || true)
  if [[ -n "$PG_JSON" ]]; then
    PROMISC=$(python3 -c "
import sys, json
try:
    d = json.loads(sys.stdin.read())
    for pg in (d if isinstance(d, list) else [d]):
        sp = pg.get('Config', {}).get('DefaultPortConfig', {}).get('SecurityPolicy', {})
        val = sp.get('AllowPromiscuous', {}).get('Value')
        if val is not None:
            print(str(val).lower())
            break
except Exception:
    pass
" <<< "$PG_JSON" 2>/dev/null || true)
  fi
fi

if [[ "$PROMISC" == "true" ]]; then
  pass "Promiscuous mode ENABLED on ${FRONTEND_NETWORK} — node discovery will work"
elif [[ "$PROMISC" == "false" ]]; then
  warn "Promiscuous mode is DISABLED on ${FRONTEND_NETWORK}"
  warn "  If only one node appears in the Cohesity cluster wizard, enable it:"
  warn "  vCenter → Networking → DSwitch → ${FRONTEND_NETWORK} → Edit → Security → Promiscuous Mode = Accept"
else
  warn "Could not determine promiscuous mode for ${FRONTEND_NETWORK} — verify manually in vCenter"
  warn "  Required for Cohesity node discovery: Promiscuous Mode = Accept"
fi

###############################################################################
# SUMMARY
###############################################################################
printf "\n"
printf "${BOLD}${CYAN}================================================================${NC}\n"
printf "${BOLD} Pre-Flight Summary${NC}\n"
printf "${BOLD}${CYAN}================================================================${NC}\n"
printf "  ${GREEN}PASS${NC}: %d\n" "$PASS_COUNT"
printf "  ${YELLOW}WARN${NC}: %d\n" "$WARN_COUNT"
printf "  ${RED}FAIL${NC}: %d\n"   "$FAIL_COUNT"
printf "\n"

if [[ $FAIL_COUNT -gt 0 ]]; then
  printf "${RED}${BOLD}RESULT: NOT READY — resolve all FAIL items before running terraform apply.${NC}\n\n"
  exit 1
elif [[ $WARN_COUNT -gt 0 ]]; then
  printf "${YELLOW}${BOLD}RESULT: READY WITH WARNINGS — review WARN items before proceeding.${NC}\n\n"
  exit 0
else
  printf "${GREEN}${BOLD}RESULT: ALL CHECKS PASSED — environment is ready for deployment.${NC}\n\n"
  exit 0
fi
