#!/usr/bin/env bash
# build.sh — Cross-compile terraform-provider-dataprotect for all supported platforms.
# Outputs binaries to dist/ with names matching the Terraform plugin path convention.
#
# Usage:
#   ./build.sh                # build all platforms
#   ./build.sh darwin arm64   # build a single platform
#
# CGO_ENABLED=0 is required for all targets:
#   - Produces fully static binaries with no glibc dependency.
#   - Without this, building on a Linux host (e.g. Ubuntu 22.04 with glibc 2.34)
#     produces a dynamically linked binary that fails on RHEL 8 (glibc 2.28).
#   - Cross-compiling from macOS is naturally static, but Linux host builds are not.

set -euo pipefail

BINARY="terraform-provider-dataprotect"
VERSION="2.5.3"
DIST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/dist"
mkdir -p "${DIST}"

# Build-time version is injected via ldflags into the provider binary so that
# the version is queryable and install-provider.sh version detection works.
# The variable path must match the declaration in main.go: main.providerVersion.
# -trimpath removes local build paths from the binary (reproducible builds).
LDFLAGS="-X main.providerVersion=${VERSION}"

build_one() {
  local os="$1"
  local arch="$2"
  local out="${DIST}/${BINARY}_${os}_${arch}"
  echo "Building ${os}/${arch} → ${out}"
  CGO_ENABLED=0 GOOS="${os}" GOARCH="${arch}" go build \
    -trimpath \
    -ldflags "${LDFLAGS}" \
    -o "${out}" .
  echo "  ✓ $(du -sh "${out}" | cut -f1)"
}

if [[ $# -eq 2 ]]; then
  build_one "$1" "$2"
else
  build_one linux  amd64
  build_one linux  arm64
  build_one darwin amd64
  build_one darwin arm64
fi

echo ""
echo "Binaries in ${DIST}:"
ls -lh "${DIST}/"
