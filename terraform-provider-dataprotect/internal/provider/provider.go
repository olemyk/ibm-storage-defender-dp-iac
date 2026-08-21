package provider

import (
	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/schema"
)

// New returns a function that produces the provider. Called by plugin.Serve.
func New() *schema.Provider {
	return &schema.Provider{
		Schema: map[string]*schema.Schema{
			"cluster_node_ip": {
				Type:        schema.TypeString,
				Required:    true,
				DefaultFunc: schema.EnvDefaultFunc("DATAPROTECT_CLUSTER_NODE_IP", nil),
				Description: "IP address of any live cluster node. Used for REST API calls.",
			},
			"admin_username": {
				Type:        schema.TypeString,
				Optional:    true,
				Default:     "admin",
				DefaultFunc: schema.EnvDefaultFunc("DATAPROTECT_ADMIN_USERNAME", "admin"),
				Description: "REST API admin username. Defaults to \"admin\".",
			},
			"admin_password": {
				Type:        schema.TypeString,
				Required:    true,
				Sensitive:   true,
				DefaultFunc: schema.EnvDefaultFunc("DATAPROTECT_ADMIN_PASSWORD", nil),
				Description: "REST API admin password. " +
					"After cluster creation, change the factory default \"admin\" password in the " +
					"Cohesity UI, then update this value and run: terraform refresh.",
			},
			"admin_domain": {
				Type:        schema.TypeString,
				Optional:    true,
				Default:     "LOCAL",
				DefaultFunc: schema.EnvDefaultFunc("DATAPROTECT_ADMIN_DOMAIN", "LOCAL"),
				Description: "Auth domain for the admin user. Defaults to \"LOCAL\".",
			},
			// allow_unverified_ssl controls whether the Cohesity REST API TLS
			// certificate is verified. Defaults to false (verify). Set to true
			// only for lab/dev environments with self-signed certificates.
			"allow_unverified_ssl": {
				Type:        schema.TypeBool,
				Optional:    true,
				Default:     false,
				DefaultFunc: schema.EnvDefaultFunc("DATAPROTECT_ALLOW_UNVERIFIED_SSL", false),
				Description: "Set to true to skip TLS certificate verification for the Cohesity REST API. " +
					"Use only in lab/dev environments with self-signed certificates. Default: false.",
			},
		},
		ResourcesMap: map[string]*schema.Resource{
			"dataprotect_cluster":         resourceCluster(),
			"dataprotect_node_networking": resourceNodeNetworking(),
			"dataprotect_static_route":    resourceStaticRoute(),
		},
		ConfigureFunc: providerConfigure,
	}
}

// ProviderMeta is stored in the provider meta and passed to all resource funcs.
type ProviderMeta struct {
	NodeIP             string
	AdminUsername      string
	AdminPassword      string
	AdminDomain        string
	AllowUnverifiedSSL bool
}

func providerConfigure(d *schema.ResourceData) (interface{}, error) {
	return &ProviderMeta{
		NodeIP:             d.Get("cluster_node_ip").(string),
		AdminUsername:      d.Get("admin_username").(string),
		AdminPassword:      d.Get("admin_password").(string),
		AdminDomain:        d.Get("admin_domain").(string),
		AllowUnverifiedSSL: d.Get("allow_unverified_ssl").(bool),
	}, nil
}
