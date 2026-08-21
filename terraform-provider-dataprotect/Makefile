BINARY   := terraform-provider-dataprotect
VERSION  ?= 2.5.3
DIST     := $(CURDIR)/dist
GOFMT    := gofmt -s

# All supported build targets
PLATFORMS := linux/amd64 linux/arm64 darwin/amd64 darwin/arm64

# CGO_ENABLED=0 is required for all targets.
# Without it, a build on a Linux host (e.g. Ubuntu 22.04 / glibc 2.34) produces
# a dynamically linked binary that crashes on RHEL 8 / glibc 2.28 with:
#   "Failed to read any lines from plugin's stdout"
# macOS cross-compiles are naturally static, but Linux host builds are not.
# -trimpath removes local build paths for reproducible binaries.
export CGO_ENABLED := 0

.PHONY: build test vet fmt install clean help

## build: cross-compile all platforms into dist/ (override VERSION from env or git tag)
build:
	@mkdir -p $(DIST)
	@for platform in $(PLATFORMS); do \
	  os=$$(echo $$platform | cut -d/ -f1); \
	  arch=$$(echo $$platform | cut -d/ -f2); \
	  out=$(DIST)/$(BINARY)_$${os}_$${arch}; \
	  echo "Building $${os}/$${arch} → $${out}"; \
	  GOOS=$${os} GOARCH=$${arch} go build -trimpath \
	    -ldflags "-X main.providerVersion=$(VERSION)" \
	    -o "$${out}" . ; \
	done
	@echo ""
	@echo "Binaries in $(DIST):"
	@ls -lh $(DIST)/

## test: run unit tests with race detection
test:
	go test -race -count=1 ./...

## vet: run go vet static analysis
vet:
	go vet ./...

## fmt: format source code in-place
fmt:
	$(GOFMT) -w .

## install: install provider binary for current platform (calls ../install-provider.sh)
install:
	@cd .. && bash install-provider.sh

## clean: remove compiled binaries in dist/
clean:
	rm -rf $(DIST)
	@echo "dist/ cleaned"

## help: show this help
help:
	@grep -E '^## ' $(MAKEFILE_LIST) | sed 's/## /  /'
