package main

import (
	"github.com/hashicorp/terraform-plugin-sdk/v2/plugin"
	"github.com/ibm-storage-defender/terraform-provider-dataprotect/internal/provider"
)

// providerVersion is set at build time via ldflags:
//
//	go build -ldflags "-X main.providerVersion=2.4.0"
//
// build.sh injects the value automatically from its VERSION variable.
// When built without ldflags (e.g. `go run .` during development) the
// version falls back to "dev".
var providerVersion = "dev"

func main() {
	plugin.Serve(&plugin.ServeOpts{
		ProviderFunc: provider.New,
	})
}
