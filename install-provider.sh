#!/usr/bin/env bash
# install-provider.sh — Install the terraform-provider-dataprotect binary into
# the local Terraform plugin cache so `terraform init` resolves it without
# internet access.
#
# Usage:
#   ./install-provider.sh                        # download latest release from GitHub, then install
#   ./install-provider.sh --version v1.2.0       # download a specific release tag
#   ./install-provider.sh --build                # rebuild binary from source, then install
#   ./install-provider.sh --local                # install from local dist/ (skip GitHub download)
#
# Download precedence (default):
#   1. GitHub Releases (latest tag, or --version <tag>)
#   2. Local dist/ binary (fallback when offline or no release published yet)
#
# After running this script, `terraform init` in cluster_init/ will succeed.

set -euo pipefail

PROVIDER_NAME="dataprotect"
PROVIDER_NAMESPACE="ibm-storage-defender"
BINARY_NAME="terraform-provider-${PROVIDER_NAME}"
GITHUB_REPO="olemyk/ibm-storage-defender-dp-iac"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROVIDER_DIR="${SCRIPT_DIR}/terraform-provider-dataprotect"
DIST_DIR="${PROVIDER_DIR}/dist"

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
BUILD=false
LOCAL=false
VERSION_FLAG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build)    BUILD=true;  shift ;;
    --local)    LOCAL=true;  shift ;;
    --version)  VERSION_FLAG="$2"; shift 2 ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      echo "Usage: $0 [--build] [--local] [--version <tag>]" >&2
      exit 1
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Detect OS and architecture
# ---------------------------------------------------------------------------
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
case "${ARCH}" in
  x86_64)        ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *)
    echo "ERROR: Unsupported architecture: ${ARCH}" >&2
    exit 1
    ;;
esac

PLATFORM="${OS}_${ARCH}"

# ---------------------------------------------------------------------------
# Derive provider version (used for the Terraform plugin install path)
# ---------------------------------------------------------------------------

# Strip leading 'v' from a semver tag (v1.2.0 → 1.2.0)
_strip_v() { echo "${1#v}"; }

# Detect version from local dist/ binary names (e.g. binary_1.1.0_linux_amd64 → 1.1.0)
_detect_local_version() {
  find "${DIST_DIR}" -maxdepth 1 -name "${BINARY_NAME}_*_*_*" 2>/dev/null \
    | head -1 \
    | sed -n "s|.*${BINARY_NAME}_\([0-9][0-9.]*\)_.*|\1|p"
}

# ---------------------------------------------------------------------------
# Optionally rebuild from source first (--build flag)
# ---------------------------------------------------------------------------
BINARY_LOCAL="${DIST_DIR}/${BINARY_NAME}_${PLATFORM}"

if [[ "${BUILD}" == "true" ]]; then
  echo "Building provider for ${PLATFORM}..."
  if ! command -v go &>/dev/null; then
    echo "ERROR: 'go' not found in PATH — cannot use --build on this machine." >&2
    echo "       Copy a pre-built binary to dist/ and use --local instead." >&2
    exit 1
  fi
  # Read VERSION from build.sh so the installed binary always carries the correct
  # version string. Falls back to "dev" if build.sh is missing or has no VERSION.
  # Use parameter expansion to strip the surrounding quotes from: VERSION="2.4.0"
  _raw=$(grep -m1 '^VERSION=' "${PROVIDER_DIR}/build.sh" 2>/dev/null | cut -d= -f2)
  PROVIDER_BUILD_VERSION="${_raw//\"/}"
  PROVIDER_BUILD_VERSION="${PROVIDER_BUILD_VERSION:-dev}"
  (set -euo pipefail; cd "${PROVIDER_DIR}" && \
    CGO_ENABLED=0 GOOS="${OS}" GOARCH="${ARCH}" go build \
      -trimpath \
      -ldflags "-X main.providerVersion=${PROVIDER_BUILD_VERSION}" \
      -o "${BINARY_LOCAL}" \
      .) || { echo "ERROR: go build failed." >&2; exit 1; }
  echo "Build complete: ${BINARY_LOCAL} (version ${PROVIDER_BUILD_VERSION})"
  LOCAL=true   # after a local build, install from dist/
fi

# ---------------------------------------------------------------------------
# Download from GitHub Releases (unless --build or --local)
# ---------------------------------------------------------------------------
DOWNLOADED_BINARY=""

download_from_release() {
  local tag="$1"
  local url="https://github.com/${GITHUB_REPO}/releases/download/${tag}/${BINARY_NAME}_${PLATFORM}"
  local dest="${DIST_DIR}/${BINARY_NAME}_${PLATFORM}.download"

  echo "Downloading ${BINARY_NAME}_${PLATFORM} from GitHub release ${tag}..."
  mkdir -p "${DIST_DIR}"
  if curl -fsSL --retry 3 -o "${dest}" "${url}" 2>/dev/null; then
    chmod +x "${dest}"
    mv "${dest}" "${BINARY_LOCAL}"
    echo "Download complete: ${BINARY_LOCAL}"
    DOWNLOADED_BINARY="${BINARY_LOCAL}"
    return 0
  else
    rm -f "${dest}"
    echo "WARNING: GitHub download failed (offline or release not yet published)." >&2
    echo "         Falling back to local dist/ binary." >&2
    return 1
  fi
}

resolve_latest_tag() {
  curl -fsSL "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" 2>/dev/null \
    | grep '"tag_name"' \
    | head -1 \
    | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p'
}

if [[ "${LOCAL}" == "false" ]]; then
  if [[ -n "${VERSION_FLAG}" ]]; then
    RELEASE_TAG="${VERSION_FLAG}"
    # Ensure tag starts with 'v'
    [[ "${RELEASE_TAG}" == v* ]] || RELEASE_TAG="v${RELEASE_TAG}"
  else
    echo "Resolving latest release tag from GitHub..."
    RELEASE_TAG="$(resolve_latest_tag)"
    if [[ -z "${RELEASE_TAG}" ]]; then
      echo "WARNING: Could not resolve latest release tag (no releases published yet or offline)." >&2
      echo "         Falling back to local dist/ binary." >&2
      LOCAL=true
    fi
  fi

  if [[ "${LOCAL}" == "false" ]]; then
    download_from_release "${RELEASE_TAG}" || LOCAL=true
  fi
fi

# ---------------------------------------------------------------------------
# Resolve final binary path and provider version
# ---------------------------------------------------------------------------
if [[ "${LOCAL}" == "true" ]]; then
  if [[ ! -f "${BINARY_LOCAL}" ]]; then
    echo "ERROR: Binary not found: ${BINARY_LOCAL}" >&2
    echo "Run with --build to compile it, or run ./terraform-provider-dataprotect/build.sh first." >&2
    exit 1
  fi
  BINARY="${BINARY_LOCAL}"
  # If --build was used, PROVIDER_BUILD_VERSION is already set to the correct
  # version. Otherwise fall back to reading it from build.sh directly.
  if [[ -n "${PROVIDER_BUILD_VERSION:-}" ]]; then
    PROVIDER_VERSION="${PROVIDER_BUILD_VERSION}"
  else
    _raw=$(grep -m1 '^VERSION=' "${PROVIDER_DIR}/build.sh" 2>/dev/null | cut -d= -f2)
    _ver="${_raw//\"/}"
    PROVIDER_VERSION="${_ver:-2.5.0}"
  fi
else
  BINARY="${BINARY_LOCAL}"
  PROVIDER_VERSION="$(_strip_v "${RELEASE_TAG}")"
fi

# ---------------------------------------------------------------------------
# Install into Terraform plugin cache
# ---------------------------------------------------------------------------
# Install path: ~/.terraform.d/plugins/registry.terraform.io/<namespace>/<type>/<version>/<os>_<arch>/
INSTALL_DIR="${HOME}/.terraform.d/plugins/registry.terraform.io/${PROVIDER_NAMESPACE}/${PROVIDER_NAME}/${PROVIDER_VERSION}/${PLATFORM}"
mkdir -p "${INSTALL_DIR}"
INSTALL_PATH="${INSTALL_DIR}/${BINARY_NAME}_v${PROVIDER_VERSION}"
cp "${BINARY}" "${INSTALL_PATH}"
chmod +x "${INSTALL_PATH}"

# Purge stale cached binaries and lock files so that `terraform init` always
# copies the freshly installed binary and recomputes checksums. Without this,
# a rebuilt binary causes a lock file checksum mismatch on the next init.
STALE_BINARY="${BINARY_NAME}_v${PROVIDER_VERSION}"
find "${SCRIPT_DIR}" -type f \
  -path "*/.terraform/providers/registry.terraform.io/${PROVIDER_NAMESPACE}/${PROVIDER_NAME}/${PROVIDER_VERSION}/${PLATFORM}/${STALE_BINARY}" \
  -delete 2>/dev/null || true
# Delete ALL lock files under the workspace so terraform init recomputes
# checksums from the freshly installed local binary. This is required whenever
# the binary is rebuilt locally — the h1: hash changes with every build.
find "${SCRIPT_DIR}" -name ".terraform.lock.hcl" -delete 2>/dev/null || true

echo ""
echo "✓ Provider installed: version ${PROVIDER_VERSION}"
echo "  ${INSTALL_PATH}"
echo ""
echo "Next steps:"
echo "  cd defender_dp_vmware_cluster/cluster_init"
echo "  terraform init"
echo "  terraform plan -var-file=../terraform.tfvars"
