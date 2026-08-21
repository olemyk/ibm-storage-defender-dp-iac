#!/usr/bin/env bash
# bootstrap.sh — IBM Storage Defender Data Protect — VMware IaC
#
# Gets everything needed to deploy on a fresh Linux machine.
# Downloads the repo ZIP from GitHub — one request, always in sync.
# No git required.
#
# Usage (one-liner):
#   curl -fsSL https://raw.githubusercontent.com/olemyk/ibm-storage-defender-dp-iac/main/bootstrap.sh | bash
#
# Or: download and inspect before running:
#   curl -fsSL https://raw.githubusercontent.com/olemyk/ibm-storage-defender-dp-iac/main/bootstrap.sh -o bootstrap.sh
#   chmod +x bootstrap.sh && ./bootstrap.sh
#
# Flags:
#   --skip-govc   Skip govc installation (use if already installed or not needed)
#
# What this script does:
#   1. Downloads the repo ZIP from GitHub (latest main branch)
#   2. Extracts install-provider.sh and defender_dp_vmware_cluster/ into the current directory
#   3. Installs govc (VMware CLI) to /usr/local/bin/govc — skipped if already present
#   4. Runs install-provider.sh to install the Terraform provider binary from GitHub Releases

set -euo pipefail

# ---------------------------------------------------------------------------
# Flags
# ---------------------------------------------------------------------------
SKIP_GOVC=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-govc) SKIP_GOVC=true; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

GITHUB_REPO="olemyk/ibm-storage-defender-dp-iac"
BRANCH="main"
ZIP_URL="https://github.com/${GITHUB_REPO}/archive/refs/heads/${BRANCH}.zip"
RELEASES_API="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
GOVC_RELEASES_API="https://api.github.com/repos/vmware/govmomi/releases/latest"
GOVC_INSTALL_DIR="/usr/local/bin"

# ---------------------------------------------------------------------------
# Colours (suppressed when not a tty)
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_BOLD=$'\033[1m'
  C_GREEN=$'\033[1;32m'
  C_CYAN=$'\033[1;36m'
  C_YELLOW=$'\033[1;33m'
  C_DIM=$'\033[2m'
  C_RESET=$'\033[0m'
else
  C_BOLD="" C_GREEN="" C_CYAN="" C_YELLOW="" C_DIM="" C_RESET=""
fi

info()    { echo "${C_CYAN}▶${C_RESET} $*"; }
success() { echo "${C_GREEN}✓${C_RESET} $*"; }
warn()    { echo "${C_YELLOW}⚠${C_RESET}  $*"; }
header()  { echo; echo "${C_BOLD}${C_CYAN}$*${C_RESET}"; echo; }

# ---------------------------------------------------------------------------
# Dependency check
# ---------------------------------------------------------------------------
check_deps() {
  local missing=()
  for cmd in curl unzip terraform; do
    command -v "${cmd}" &>/dev/null || missing+=("${cmd}")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing required tools: ${missing[*]}"
    echo
    echo "  Install on RHEL / Rocky / AlmaLinux:"
    echo "    # Add HashiCorp repo (download .repo directly — avoids dnf config-manager URL truncation bug)"
    echo "    curl -fsSL https://rpm.releases.hashicorp.com/RHEL/hashicorp.repo \\"
    echo "      -o /etc/yum.repos.d/hashicorp.repo"
    echo "    dnf install -y terraform unzip"
    echo "    # If you see a 404 on repomd.xml, remove any stale broken entry first:"
    echo "    #   rm -f /etc/yum.repos.d/hashicorp.rep   # broken entry (missing trailing 'o')"
    echo
    echo "  Install on Ubuntu / Debian:"
    echo "    apt-get install -y gnupg software-properties-common unzip"
    echo "    wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor \\"
    echo "      -o /usr/share/keyrings/hashicorp-archive-keyring.gpg"
    echo "    echo \"deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \\"
    echo "      https://apt.releases.hashicorp.com \$(lsb_release -cs) main\" \\"
    echo "      | tee /etc/apt/sources.list.d/hashicorp.list"
    echo "    apt-get update && apt-get install -y terraform"
    echo
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Resolve latest release tag (display only)
# ---------------------------------------------------------------------------
resolve_latest_tag() {
  curl -fsSL "${RELEASES_API}" 2>/dev/null \
    | grep '"tag_name"' | head -1 \
    | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p'
}

# ---------------------------------------------------------------------------
# Download repo ZIP and extract what we need
# ---------------------------------------------------------------------------
download_repo_zip() {
  local tmp zip inner_dir

  tmp="$(mktemp -d)"
  zip="${tmp}/repo.zip"

  echo "  ${C_DIM}${ZIP_URL}${C_RESET}"
  if ! curl -fsSL --retry 3 -o "${zip}" "${ZIP_URL}"; then
    rm -rf "${tmp}"
    warn "Failed to download repo ZIP from GitHub"
    return 1
  fi

  # GitHub ZIP contains a single top-level directory named <repo>-<branch>/
  # Write the listing to a file first — any pipeline from unzip causes SIGPIPE
  # when the reader closes early, and set -o pipefail turns that into a fatal error.
  unzip -Z1 "${zip}" > "${tmp}/listing.txt" 2>/dev/null
  inner_dir="$(head -1 "${tmp}/listing.txt" | cut -d/ -f1)"

  if [[ -z "${inner_dir}" ]]; then
    rm -rf "${tmp}"
    warn "Could not determine ZIP inner directory — ZIP may be corrupt"
    return 1
  fi

  # Extract the full ZIP into tmp/ — avoids glob quoting issues with old unzip 6.00
  # on RHEL where quoted wildcard patterns are not expanded reliably.
  unzip -q -o "${zip}" -d "${tmp}"

  # Copy install-provider.sh
  cp -a "${tmp}/${inner_dir}/install-provider.sh" ./install-provider.sh
  chmod +x ./install-provider.sh

  # Copy defender_dp_vmware_cluster/ — skip state/lock/cache files that should
  # never be overwritten on an existing working directory.
  rsync -a \
    --exclude='terraform.tfstate*' \
    --exclude='.terraform/' \
    --exclude='*.lock.hcl' \
    --exclude='tfplan' \
    --exclude='terraform.tfvars' \
    "${tmp}/${inner_dir}/defender_dp_vmware_cluster/" \
    ./defender_dp_vmware_cluster/

  # Make all scripts executable
  find ./defender_dp_vmware_cluster -name "*.sh" -exec chmod +x {} \;

  rm -rf "${tmp}"
  success "Repo extracted: install-provider.sh + defender_dp_vmware_cluster/"
}

# ---------------------------------------------------------------------------
# Install govc (VMware CLI — required for pre-flight validation)
# ---------------------------------------------------------------------------
install_govc() {
  local govc_os govc_arch govc_tag govc_url tmp

  govc_os="$(uname -s)"    # Linux | Darwin
  case "$(uname -m)" in
    x86_64)        govc_arch="x86_64" ;;
    aarch64|arm64) govc_arch="arm64"  ;;
    *)
      warn "govc: unsupported architecture $(uname -m) — skipping install"
      return 0
      ;;
  esac

  govc_tag="$(curl -fsSL "${GOVC_RELEASES_API}" 2>/dev/null \
    | grep '"tag_name"' | head -1 \
    | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p')"

  if [[ -z "${govc_tag}" ]]; then
    warn "govc: could not resolve latest release tag (offline?) — skipping"
    return 0
  fi

  govc_url="https://github.com/vmware/govmomi/releases/download/${govc_tag}/govc_${govc_os}_${govc_arch}.tar.gz"
  tmp="$(mktemp -d)"

  echo "  Downloading govc ${govc_tag} for ${govc_os}/${govc_arch}..."
  if curl -fsSL --retry 3 -o "${tmp}/govc.tar.gz" "${govc_url}" 2>/dev/null; then
    tar -xz -C "${tmp}" -f "${tmp}/govc.tar.gz" govc
    install -m 0755 "${tmp}/govc" "${GOVC_INSTALL_DIR}/govc"
    rm -rf "${tmp}"
    success "govc ${govc_tag} installed: ${GOVC_INSTALL_DIR}/govc"
  else
    rm -rf "${tmp}"
    warn "govc: download failed — install manually:"
    echo "    curl -Lo /tmp/govc.tar.gz \\"
    echo "      \"https://github.com/vmware/govmomi/releases/latest/download/govc_${govc_os}_${govc_arch}.tar.gz\""
    echo "    tar -xz -C /usr/local/bin -f /tmp/govc.tar.gz govc"
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
header "IBM Storage Defender Data Protect — Bootstrap"

check_deps

echo "${C_DIM}Repository: https://github.com/${GITHUB_REPO}${C_RESET}"
echo

LATEST_TAG="$(resolve_latest_tag 2>/dev/null || true)"
[[ -n "${LATEST_TAG}" ]] && echo "${C_DIM}Latest provider release: ${LATEST_TAG}${C_RESET}"
echo

info "Downloading project from GitHub (${BRANCH} branch)..."
download_repo_zip
echo

if [[ "${SKIP_GOVC}" == "true" ]]; then
  info "Skipping govc install (--skip-govc)"
elif command -v govc &>/dev/null; then
  GOVC_VER="$(govc version 2>/dev/null | awk '{print $NF}' || true)"
  success "govc already installed: $(command -v govc)${GOVC_VER:+ (${GOVC_VER})}"
else
  info "Installing govc (VMware CLI — needed for pre-flight validation)..."
  install_govc
fi

echo
info "Installing Terraform provider (from GitHub release ${LATEST_TAG:-latest})..."
bash install-provider.sh

# ---------------------------------------------------------------------------
# Next steps
# ---------------------------------------------------------------------------
echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "${C_BOLD}${C_GREEN}  Bootstrap complete!${C_RESET}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo
echo "${C_BOLD}Next steps:${C_RESET}"
echo
echo "  ${C_BOLD}1. Edit your variables file${C_RESET}"
echo "     cd defender_dp_vmware_cluster"
echo "     cp example.tfvars terraform.tfvars"
echo "     vi terraform.tfvars"
echo
echo "  ${C_BOLD}2. Set sensitive credentials (never stored in terraform.tfvars)${C_RESET}"
echo "     export TF_VAR_vsphere_password=\"YourVCenterPassword\""
echo "     # export TF_VAR_admin_password=\"admin\"          # default on fresh node"
echo "     # export TF_VAR_support_password=\"Pass14+Chars\" # scale-up only"
echo
echo "  ${C_BOLD}3. (Optional) Run pre-flight validation${C_RESET}"
echo "     ./helper_scripts/validate_vcenter_environment.sh --tfvars terraform.tfvars"
echo
echo "  ${C_BOLD}4. Deploy${C_RESET}"
echo "     ./deploy.sh"
echo
echo "${C_DIM}Full documentation: https://github.com/${GITHUB_REPO}#readme${C_RESET}"
echo
