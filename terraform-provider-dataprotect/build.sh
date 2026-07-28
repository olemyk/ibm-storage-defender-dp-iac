#!/usr/bin/env bash
# build.sh — Cross-compile terraform-provider-dataprotect for all supported platforms.
# Outputs binaries to dist/ with names matching the Terraform plugin path convention.
#
# Usage:
#   ./build.sh                # build all platforms
#   ./build.sh darwin arm64   # build a single platform

set -euo pipefail

BINARY="terraform-provider-dataprotect"
VERSION="1.0.0"
DIST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/dist"
mkdir -p "${DIST}"

build_one() {
  local os="$1"
  local arch="$2"
  local out="${DIST}/${BINARY}_${os}_${arch}"
  echo "Building ${os}/${arch} → ${out}"
  GOOS="${os}" GOARCH="${arch}" go build -o "${out}" .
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
