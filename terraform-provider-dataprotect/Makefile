BINARY   := terraform-provider-dataprotect
VERSION  ?= 1.0.0
DIST     := $(CURDIR)/dist
GOFMT    := gofmt -s

# All supported build targets
PLATFORMS := linux/amd64 linux/arm64 darwin/amd64 darwin/arm64

.PHONY: build test vet fmt install clean help

## build: cross-compile all platforms into dist/ (override VERSION from env or git tag)
build:
	@mkdir -p $(DIST)
	@for platform in $(PLATFORMS); do \
	  os=$$(echo $$platform | cut -d/ -f1); \
	  arch=$$(echo $$platform | cut -d/ -f2); \
	  out=$(DIST)/$(BINARY)_$${os}_$${arch}; \
	  echo "Building $${os}/$${arch} → $${out}"; \
	  GOOS=$${os} GOARCH=$${arch} go build -o "$${out}" . ; \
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
