package provider

import (
	"fmt"
	"log"

	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/schema"
	client "github.com/ibm-storage-defender/terraform-provider-dataprotect/internal/client"
)

// resourceStaticRoute returns the schema.Resource for dataprotect_static_route.
//
// All user-facing fields are ForceNew — the Cohesity UI and API provide no
// in-place update for static routes (only Add and Delete). Any change to any
// field will cause Terraform to destroy the existing route and create a new one.
func resourceStaticRoute() *schema.Resource {
	return &schema.Resource{
		Create: resourceStaticRouteCreate,
		Read:   resourceStaticRouteRead,
		Delete: resourceStaticRouteDelete,
		Importer: &schema.ResourceImporter{
			StateContext: schema.ImportStatePassthroughContext,
		},
		Schema: map[string]*schema.Schema{
			"interface_group": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Name of the interface group the route is associated with (e.g. \"intf_group1\").",
			},
			"destination_network": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Destination network in CIDR notation (e.g. \"0.0.0.0/0\").",
			},
			"next_hop": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Next-hop gateway IP address for this route.",
			},
			"description": {
				Type:     schema.TypeString,
				Optional: true,
				ForceNew: true,
				Description: "Optional description for the static route. " +
					"Note: changing this value will NOT trigger a destroy and recreate — " +
					"the description is only written to the cluster on creation and is not " +
					"re-evaluated on subsequent applies. To change a description, taint " +
					"the resource manually.",
			},
			"mtu": {
				Type:        schema.TypeInt,
				Optional:    true,
				ForceNew:    true,
				Description: "Optional MTU override for this route.",
			},
			"route_id": {
				Type:        schema.TypeString,
				Computed:    true,
				Description: "Server-assigned unique identifier for this route. Matches the Terraform resource ID.",
			},
		},
	}
}

func resourceStaticRouteCreate(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("static route create: get token: %w", err)
	}

	params := client.StaticRoute{
		InterfaceGroup:     d.Get("interface_group").(string),
		DestinationNetwork: d.Get("destination_network").(string),
		NextHop:            d.Get("next_hop").(string),
		Description:        d.Get("description").(string),
	}
	if v, ok := d.GetOk("mtu"); ok {
		mtu := int64(v.(int))
		params.MTU = &mtu
	}

	log.Printf("[INFO] [dataprotect] static_route: creating route dst=%q via=%q on %q",
		params.DestinationNetwork, params.NextHop, params.InterfaceGroup)

	result, err := client.AddStaticRoute(pm.NodeIP, token, params, pm.AllowUnverifiedSSL)
	if err != nil {
		if !client.IsRouteAlreadyExists(err) {
			return fmt.Errorf("static route create: %w", err)
		}
		// Route already exists on the cluster (e.g. default gateway created at cluster
		// formation). Adopt it into Terraform state rather than failing.
		log.Printf("[INFO] [dataprotect] static_route: route dst=%q on %q already exists — adopting",
			params.DestinationNetwork, params.InterfaceGroup)
		result, err = client.FindStaticRoute(pm.NodeIP, token, params.InterfaceGroup, params.DestinationNetwork, pm.AllowUnverifiedSSL)
		if err != nil {
			return fmt.Errorf("static route create: adopt lookup: %w", err)
		}
		if result == nil {
			return fmt.Errorf("static route create: route already exists but could not be found in list (interfaceGroup=%q destinationNetwork=%q)",
				params.InterfaceGroup, params.DestinationNetwork)
		}
	}

	d.SetId(result.ID)
	if err := d.Set("route_id", result.ID); err != nil {
		return fmt.Errorf("static route create: set route_id: %w", err)
	}

	return resourceStaticRouteRead(d, meta)
}

func resourceStaticRouteRead(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)
	routeID := d.Id()

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		log.Printf("[WARN] [dataprotect] static_route Read: cannot authenticate — preserving existing state: %v", err)
		return nil
	}

	route, err := client.GetStaticRoute(pm.NodeIP, token, routeID, pm.AllowUnverifiedSSL)
	if err != nil {
		log.Printf("[WARN] [dataprotect] static_route Read: list routes failed — preserving existing state: %v", err)
		return nil
	}
	if route == nil {
		log.Printf("[WARN] [dataprotect] static_route Read: route %q not found — removing from state", routeID)
		d.SetId("")
		return nil
	}

	_ = d.Set("interface_group", route.InterfaceGroup)
	_ = d.Set("destination_network", route.DestinationNetwork)
	_ = d.Set("next_hop", route.NextHop)
	_ = d.Set("route_id", route.ID)
	// description and mtu are user-managed optional fields. The API omits them
	// when not set, returning "" / nil. Only sync them when the API returns a
	// non-empty value — otherwise we would overwrite the user's desired config
	// with "" every Read, causing spurious ForceNew drift on every apply.
	if route.Description != "" {
		_ = d.Set("description", route.Description)
	}
	if route.MTU != nil {
		_ = d.Set("mtu", int(*route.MTU))
	}

	return nil
}

func resourceStaticRouteDelete(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)
	routeID := d.Id()

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		log.Printf("[WARN] [dataprotect] static_route Delete: cannot authenticate — removing from state: %v", err)
		d.SetId("")
		return nil
	}

	log.Printf("[INFO] [dataprotect] static_route: deleting route %q", routeID)
	if err := client.DeleteStaticRoute(pm.NodeIP, token, routeID, pm.AllowUnverifiedSSL); err != nil {
		if client.IsRouteProtected(err) {
			// The cluster refuses to delete this route (e.g. the IPv4 default gateway
			// when ip-preference=1). Remove it from state so Terraform stops managing it.
			log.Printf("[WARN] [dataprotect] static_route: route %q cannot be deleted by the cluster — removing from state only: %v", routeID, err)
			d.SetId("")
			return nil
		}
		return fmt.Errorf("static route delete: %w", err)
	}

	d.SetId("")
	return nil
}
