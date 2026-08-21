package provider

// resource_node_networking.go — dataprotect_node_networking
//
// Manages Cohesity cluster interface groups via the REST API.
//
// RUNTIME FINDINGS (confirmed against Cohesity 7.4.x):
//
//  1. Interface-group endpoints (GET/POST/PUT/DELETE /v2/network/interface-groups)
//     return 403 "This node is not part of a Cluster" on ALL free (pre-cluster)
//     nodes. These operations require a formed cluster.
//
//  2. The cluster auto-creates a default interface group ("intf_group1") during
//     formation that spans ALL nodes at once — each group's nodeInterfaceParams
//     contains one entry per cluster node. A single group object manages the
//     same-named interface across every node in one API call.
//
//  3. Creating a new group whose interface name is already assigned to an existing
//     group returns 500 "already belong to interface group". The resource must
//     adopt (PUT) existing groups rather than always POST-ing.
//
// RESOURCE MODEL:
//   One dataprotect_node_networking resource = one interface group.
//   The group spans all nodes listed in node_interfaces (one entry per node).
//   This matches the actual API shape: InterfaceGroupParams.nodeInterfaceParams[]
//
// WORKFLOW:
//   1. dataprotect_cluster — form the cluster first
//   2. dataprotect_node_networking — create/adopt/update interface groups
//      (depends_on dataprotect_cluster)
//
// API surface (all require a formed cluster):
//   GET    /v2/network/interface-groups         — list / adopt existing groups
//   POST   /v2/network/interface-groups         — create a new group
//   PUT    /v2/network/interface-groups/{name}  — update an existing group
//   DELETE /v2/network/interface-groups/{name}  — delete a group
//   GET    /v2/network-interfaces               — MAC validation
//   GET    /v2/clusters/nodes                   — resolve node IDs from IPs

import (
	"fmt"
	"hash/fnv"
	"log"
	"strings"

	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/schema"
	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/validation"
	"github.com/ibm-storage-defender/terraform-provider-dataprotect/internal/client"
)

// resourceNodeNetworking returns the schema.Resource for dataprotect_node_networking.
// One resource instance = one interface group (which spans all listed nodes).
func resourceNodeNetworking() *schema.Resource {
	return &schema.Resource{
		Create: resourceNodeNetworkingCreate,
		Read:   resourceNodeNetworkingRead,
		Update: resourceNodeNetworkingUpdate,
		Delete: resourceNodeNetworkingDelete,
		Importer: &schema.ResourceImporter{
			StateContext: schema.ImportStatePassthroughContext,
		},
		Schema: map[string]*schema.Schema{

			// ── Interface group identity ──────────────────────────────────────
			"name": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Name of the interface group (e.g. \"intf_group1\"). ForceNew — changing name requires destroy+create.",
			},
			"type": {
				Type:         schema.TypeString,
				Required:     true,
				ValidateFunc: validation.StringInSlice([]string{"Bond", "Loopback"}, false),
				Description:  "Interface group type: \"Bond\" or \"Loopback\".",
			},

			// ── Per-node interface assignments ────────────────────────────────
			// node_interfaces declares which interface on each node belongs to
			// this group. Maps to InterfaceGroupParams.nodeInterfaceParams[].
			// The cluster auto-creates groups spanning all nodes — declare all
			// nodes here to match the live API shape and avoid drift.
			"node_interfaces": {
				Type:     schema.TypeList,
				Required: true,
				MinItems: 1,
				Description: "Per-node interface assignments for this group. " +
					"One entry per cluster node. Maps to NodeInterfaceParams in the API.",
				Elem: &schema.Resource{
					Schema: map[string]*schema.Schema{
						// node_ip identifies the node. Resolved to node_id via GET /v2/clusters/nodes.
						// Note: the API never returns node IPs, so this field cannot be recovered
						// during Read. After "terraform import" node_ip will be blank in state until
						// the next "terraform apply", which re-resolves and stores it.
						"node_ip": {
							Type:     schema.TypeString,
							Required: true,
							Description: "IP address of the cluster node. " +
								"Not returned by the API: blank after terraform import until next apply.",
						},
						// interface_name is the bond or physical interface on that node.
						"interface_name": {
							Type:        schema.TypeString,
							Required:    true,
							Description: "Name of the interface (e.g. \"bond0\") on this node to assign to the group.",
						},
						// expected_mac is optional — if set, validated against the live
						// MAC address from GET /v2/network-interfaces before any writes.
						"expected_mac": {
							Type:     schema.TypeString,
							Optional: true,
							Default:  "",
							Description: "Optional expected MAC address for this interface (lower-case colon format). " +
								"Validated before apply. Leave empty to skip MAC check.",
						},
						// node_id is resolved at apply time and stored for idempotency.
						"node_id": {
							Type:        schema.TypeString,
							Computed:    true,
							Description: "Cohesity node ID resolved from GET /v2/clusters/nodes.",
						},
					},
				},
			},

			// ── Optional network params ───────────────────────────────────────
			"mtu": {
				Type:        schema.TypeInt,
				Optional:    true,
				Computed:    true,
				Description: "MTU for this interface group. If unset, the cluster default (1500) is used and Terraform will not manage it.",
			},
			"bonding_mode": {
				Type:     schema.TypeString,
				Optional: true,
				Computed: true,
				ValidateFunc: validation.StringInSlice(
					[]string{"", "ActiveBackup", "802_3ad"}, false),
				Description: "Bonding mode: \"ActiveBackup\" or \"802_3ad\". Only used when type=\"Bond\".",
			},

			// ── Optional VIPs for this interface group ────────────────────────
			// When set, a native VLAN entry (vlan_id=0) is created/updated via
			// PUT /irisservices/api/v1/public/vlans/0.
			// This maps to the "VIPs" tab in Settings → Networking in the UI.
			"cluster_vips": {
				Type:     schema.TypeList,
				Optional: true,
				MaxItems: 1,
				Description: "Optional VIP configuration for this interface group. " +
					"Creates/updates the native VLAN entry via the v1 public VLAN API.",
				Elem: &schema.Resource{
					Schema: map[string]*schema.Schema{
						"ips": {
							Type:     schema.TypeList,
							Required: true,
							MinItems: 1,
							Elem:     &schema.Schema{Type: schema.TypeString},
							Description: "List of VIP addresses to assign to this interface group " +
								"(e.g. [\"10.33.3.35\"]).",
						},
						"subnet": {
							Type:        schema.TypeString,
							Required:    true,
							Description: "Subnet in CIDR notation (e.g. \"10.33.3.0/24\").",
						},
						"fqdn": {
							Type:        schema.TypeString,
							Optional:    true,
							Default:     "",
							Description: "FQDN for this VIP entry (must be resolvable in DNS).",
						},
						"gateway": {
							Type:        schema.TypeString,
							Optional:    true,
							Default:     "",
							Description: "Subnet gateway for this VIP entry.",
						},
						// dns_delegation_zones — optional Inbound DNS configuration.
						// Maps to "Inbound DNS" in Settings → Networking → VIPs.
						// Each zone entry routes DNS queries for a zone through the cluster VIPs.
						//
						// TypeSet (not TypeList): the API returns zones in an arbitrary server-defined
						// order that may differ from the config order on every refresh. Using TypeSet
						// with a hash keyed on the zone name makes the comparison order-independent,
						// preventing perpetual drift when the same zones are present but in a
						// different sequence.
						"dns_delegation_zones": {
							Type:     schema.TypeSet,
							Optional: true,
							Description: "Optional inbound DNS delegation zones for this VIP entry. " +
								"Maps to the 'Inbound DNS' section in Settings → Networking → VIPs.",
							Set: dnsDelegationZoneHash,
							Elem: &schema.Resource{
								Schema: map[string]*schema.Schema{
									"name": {
										Type:        schema.TypeString,
										Required:    true,
										Description: "DNS zone name (e.g. \"backup.example.local\").",
									},
									"dns_zone_vips": {
										Type:     schema.TypeList,
										Optional: true,
										Elem:     &schema.Schema{Type: schema.TypeString},
										Description: "VIPs that act as DNS servers for this zone.",
									},
									"dns_zone_resolved_vips": {
										Type:     schema.TypeList,
										Optional: true,
										Elem:     &schema.Schema{Type: schema.TypeString},
										Description: "VIPs to which DNS queries for this zone are resolved.",
									},
								},
							},
						},
					},
				},
			},

			// ── Computed ─────────────────────────────────────────────────────
			"group_id": {
				Type:        schema.TypeInt,
				Computed:    true,
				Description: "Server-assigned interface group ID.",
			},
		},
	}
}

// ────────────────────────────────────────────────────────────────────────────
// Create — adopt existing group or create new one
// ────────────────────────────────────────────────────────────────────────────

func resourceNodeNetworkingCreate(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)
	groupName := d.Get("name").(string)

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("node networking create: get token: %w", err)
	}

	// Resolve all node IDs and validate MACs before touching the API.
	nodeIPs, err := resolveAndValidateNodes(d, pm, token)
	if err != nil {
		return fmt.Errorf("node networking create: %w", err)
	}

	// Store resolved node_ids back into state.
	if err := setNodeIDs(d, nodeIPs); err != nil {
		return fmt.Errorf("node networking create: store node_ids: %w", err)
	}

	// Build the params with all node entries.
	params := expandGroupParams(d, nodeIPs)

	// Check whether the group already exists (created automatically by the cluster).
	existing, err := findInterfaceGroup(pm.NodeIP, groupName, token, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("node networking create: lookup existing group %q: %w", groupName, err)
	}

	var result *client.InterfaceGroup
	if existing != nil {
		// Group already exists — adopt it via PUT.
		log.Printf("[INFO] [dataprotect] node_networking: group %q already exists (id=%d) — adopting via PUT", groupName, existing.ID)
		result, err = client.UpdateInterfaceGroup(pm.NodeIP, token, groupName, params, pm.AllowUnverifiedSSL)
		if err != nil {
			return fmt.Errorf("node networking create: adopt group %q via PUT: %w", groupName, err)
		}
	} else {
		log.Printf("[INFO] [dataprotect] node_networking: creating new group %q", groupName)
		result, err = client.CreateInterfaceGroup(pm.NodeIP, token, params, pm.AllowUnverifiedSSL)
		if err != nil {
			return fmt.Errorf("node networking create: POST group %q: %w", groupName, err)
		}
	}

	d.SetId(groupName)
	if err := d.Set("group_id", int(result.ID)); err != nil {
		return fmt.Errorf("node networking create: set group_id: %w", err)
	}

	// Reconcile VIPs — create or update the native VLAN (vlan_id=0) for this group.
	if err := reconcileVIPs(d, pm, token, groupName); err != nil {
		return fmt.Errorf("node networking create: VIPs: %w", err)
	}

	return resourceNodeNetworkingRead(d, meta)
}

// ────────────────────────────────────────────────────────────────────────────
// Read
// ────────────────────────────────────────────────────────────────────────────

func resourceNodeNetworkingRead(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)
	groupName := d.Id()

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		// Authentication may fail transiently during a refresh when the cluster is
		// unreachable (e.g. mid-upgrade or network partition). Returning nil keeps
		// the existing state rather than forcing a destroy, which matches standard
		// Terraform provider convention for Read. A persistent misconfiguration
		// will surface as a repeated WARN in every plan until resolved.
		log.Printf("[WARN] [dataprotect] node_networking Read: cannot authenticate (%s) — preserving existing state", err)
		return nil
	}

	existing, err := findInterfaceGroup(pm.NodeIP, groupName, token, pm.AllowUnverifiedSSL)
	if err != nil {
		log.Printf("[WARN] [dataprotect] node_networking Read: cannot find group %q (%s)", groupName, err)
		return nil
	}
	if existing == nil {
		// Group was deleted outside Terraform — remove from state.
		log.Printf("[WARN] [dataprotect] node_networking Read: group %q not found — removing from state", groupName)
		d.SetId("")
		return nil
	}

	if err := d.Set("group_id", int(existing.ID)); err != nil {
		return fmt.Errorf("node networking read: set group_id: %w", err)
	}
	if err := d.Set("type", existing.Type); err != nil {
		return fmt.Errorf("node networking read: set type: %w", err)
	}

	// Sync mtu and bonding_mode from the live API response.
	// Both fields are Optional+Computed: Terraform will only plan a change
	// if the user explicitly sets a value in config that differs from the API.
	if existing.NetworkParams != nil {
		if existing.NetworkParams.MTU != nil {
			if err := d.Set("mtu", int(*existing.NetworkParams.MTU)); err != nil {
				return fmt.Errorf("node networking read: set mtu: %w", err)
			}
		}
		if existing.NetworkParams.BondInterfaceParams != nil {
			if err := d.Set("bonding_mode", existing.NetworkParams.BondInterfaceParams.BondingMode); err != nil {
				return fmt.Errorf("node networking read: set bonding_mode: %w", err)
			}
		}
	}

	// Sync node_interfaces back so that computed node_id fields are populated
	// after a terraform import and so that interface_name drift is detectable.
	// We merge the live NodeInterfaceParams into the existing state list so
	// that node_ip (which the API does not return) is preserved.
	rawList := d.Get("node_interfaces").([]interface{})
	// Build a nodeID → ip lookup from the current state.
	nodeIDToIP := make(map[int64]string, len(rawList))
	for _, item := range rawList {
		m := item.(map[string]interface{})
		if idStr, ok := m["node_id"].(string); ok && idStr != "" {
			var nid int64
			if _, scanErr := fmt.Sscanf(idStr, "%d", &nid); scanErr == nil {
				nodeIDToIP[nid] = m["node_ip"].(string)
			}
		}
	}
	synced := make([]interface{}, 0, len(existing.NodeInterfaceParams))
	for _, np := range existing.NodeInterfaceParams {
		entry := map[string]interface{}{
			"node_id":        fmt.Sprintf("%d", np.NodeID),
			"interface_name": np.InterfaceName,
			"node_ip":        nodeIDToIP[np.NodeID], // empty string if not in state yet
			"expected_mac":   "",                    // never returned by the API
		}
		synced = append(synced, entry)
	}
	if len(synced) > 0 {
		if err := d.Set("node_interfaces", synced); err != nil {
			return fmt.Errorf("node networking read: set node_interfaces: %w", err)
		}
	}

	// Sync cluster_vips from the live VLAN entry for this group (vlan_id=0).
	//
	// Always set cluster_vips in state to reflect the live API — even when IPs
	// are empty. This ensures Terraform detects drift when IPs are cleared
	// out-of-band (e.g. manual curl) while state still has them.
	// Only omit the block entirely when the VLAN entry doesn't exist (404).
	vlan := groupName + ".0"
	liveVlan, err := client.GetClusterVlan(pm.NodeIP, token, vlan, pm.AllowUnverifiedSSL)
	if err != nil {
		log.Printf("[WARN] [dataprotect] node_networking Read: cannot read VIPs for %q (%s)", vlan, err)
	} else if liveVlan != nil {
		ipsIface := make([]interface{}, len(liveVlan.IPs))
		for i, ip := range liveVlan.IPs {
			ipsIface[i] = ip
		}
		// Expand dns_delegation_zones from the live API response into a []interface{}
		// suitable for d.Set on a TypeSet attribute. The Set hash function
		// (dnsDelegationZoneHash) deduplicates by zone name so order doesn't matter.
		zonesIface := make([]interface{}, len(liveVlan.DNSDelegationZones))
		for i, z := range liveVlan.DNSDelegationZones {
			vips := make([]interface{}, len(z.DNSZoneVIPs))
			for j, v := range z.DNSZoneVIPs {
				vips[j] = v
			}
			resolved := make([]interface{}, len(z.DNSZoneResolvedVIPs))
			for j, v := range z.DNSZoneResolvedVIPs {
				resolved[j] = v
			}
			zonesIface[i] = map[string]interface{}{
				"name":                   z.Name,
				"dns_zone_vips":          vips,
				"dns_zone_resolved_vips": resolved,
			}
		}
		if len(ipsIface) > 0 {
			// VIPs present — set the full block so plan shows current live values.
			entry := map[string]interface{}{
				"ips":                  ipsIface,
				"subnet":               liveVlan.Subnet,
				"fqdn":                 liveVlan.FQDN,
				"gateway":              liveVlan.Gateway,
				"dns_delegation_zones": zonesIface,
			}
			if err := d.Set("cluster_vips", []interface{}{entry}); err != nil {
				return fmt.Errorf("node networking read: set cluster_vips: %w", err)
			}
		} else {
			// VLAN exists but IPs are empty — clear state so plan detects drift
			// if config has IPs that need to be applied.
			if err := d.Set("cluster_vips", []interface{}{}); err != nil {
				return fmt.Errorf("node networking read: clear cluster_vips: %w", err)
			}
		}
	}

	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Update
// ────────────────────────────────────────────────────────────────────────────

func resourceNodeNetworkingUpdate(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)
	groupName := d.Get("name").(string)

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("node networking update: get token: %w", err)
	}

	nodeIPs, err := resolveAndValidateNodes(d, pm, token)
	if err != nil {
		return fmt.Errorf("node networking update: %w", err)
	}
	if err := setNodeIDs(d, nodeIPs); err != nil {
		return fmt.Errorf("node networking update: store node_ids: %w", err)
	}

	params := expandGroupParams(d, nodeIPs)
	log.Printf("[INFO] [dataprotect] node_networking: updating group %q", groupName)
	result, err := client.UpdateInterfaceGroup(pm.NodeIP, token, groupName, params, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("node networking update: PUT group %q: %w", groupName, err)
	}
	if err := d.Set("group_id", int(result.ID)); err != nil {
		return fmt.Errorf("node networking update: set group_id: %w", err)
	}

	// Reconcile VIPs — create, update, or remove the native VLAN for this group.
	if err := reconcileVIPs(d, pm, token, groupName); err != nil {
		return fmt.Errorf("node networking update: VIPs: %w", err)
	}

	return resourceNodeNetworkingRead(d, meta)
}

// ────────────────────────────────────────────────────────────────────────────
// Delete
// ────────────────────────────────────────────────────────────────────────────

func resourceNodeNetworkingDelete(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)
	groupName := d.Get("name").(string)

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		// Authentication failure during destroy is treated as a silent remove-from-state.
		// If the cluster is already gone (e.g. destroyed before networking resources),
		// forcing an error here would leave orphaned state entries that block re-deploy.
		// The WARN is logged so operators can identify persistent misconfiguration.
		log.Printf("[WARN] [dataprotect] node_networking Delete: cannot authenticate (%s) — removing from state without API call", err)
		d.SetId("")
		return nil
	}

	log.Printf("[INFO] [dataprotect] node_networking: deleting group %q", groupName)
	if err := client.DeleteInterfaceGroup(pm.NodeIP, token, groupName, pm.AllowUnverifiedSSL); err != nil {
		if client.IsNotFound(err) {
			log.Printf("[WARN] [dataprotect] node_networking: group %q already gone", groupName)
			d.SetId("")
			return nil
		}
		// The Cohesity API refuses deletion of interface groups that were created
		// at cluster formation and are still in use:
		//   - "intf_group1 is the system default interface group. Cannot delete it."
		//   - "intf_group2 cannot be modified. Unconfigure static IP on bond1 on node X first."
		// Both are cluster-lifetime objects — they are removed automatically when
		// the cluster itself is destroyed. Remove from state only.
		if strings.Contains(err.Error(), "system default interface group") ||
			strings.Contains(err.Error(), "Unconfigure static IP") {
			log.Printf("[WARN] [dataprotect] node_networking: group %q cannot be deleted by the cluster — removing from state only (will be removed with the cluster)", groupName)
			d.SetId("")
			return nil
		}
		return fmt.Errorf("node networking delete: DELETE group %q: %w", groupName, err)
	}
	d.SetId("")
	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Helpers — VIP reconciliation
// ────────────────────────────────────────────────────────────────────────────

// reconcileVIPs creates, updates, or removes VIPs on the native VLAN (vlan_id=0)
// for this interface group based on the current cluster_vips block in state.
//   - cluster_vips absent       → ClearClusterVlanIPs (ips+zones → [])
//   - cluster_vips.ips is []    → ClearClusterVlanIPs (ips+zones → [])
//                                 Zones must be cleared atomically with IPs:
//                                 the server rejects zones referencing removed VIPs.
//   - cluster_vips.ips non-empty → UpsertClusterVlan (create or update)
func reconcileVIPs(d *schema.ResourceData, pm *ProviderMeta, token, groupName string) error {
	vlan := groupName + ".0"
	raw := d.Get("cluster_vips").([]interface{})

	if len(raw) == 0 {
		// cluster_vips block absent entirely — clear VIPs+zones.
		log.Printf("[INFO] [dataprotect] node_networking: no cluster_vips — clearing VIPs for %q", vlan)
		return client.ClearClusterVlanIPs(pm.NodeIP, token, vlan, pm.AllowUnverifiedSSL)
	}

	m := raw[0].(map[string]interface{})
	rawIPs := m["ips"].([]interface{})
	ips := make([]string, len(rawIPs))
	for i, v := range rawIPs {
		ips[i] = v.(string)
	}

	if len(ips) == 0 {
		// cluster_vips block present but ips is empty — treat as "remove VIPs".
		// Must use ClearClusterVlanIPs (not UpsertClusterVlan) so that any
		// dns_delegation_zones still in the block are cleared atomically:
		// the server rejects zones that reference a VIP being removed.
		log.Printf("[INFO] [dataprotect] node_networking: cluster_vips.ips empty — clearing VIPs+zones for %q", vlan)
		return client.ClearClusterVlanIPs(pm.NodeIP, token, vlan, pm.AllowUnverifiedSSL)
	}

	// Expand optional dns_delegation_zones from state.
	// dns_delegation_zones is a TypeSet — call .List() to get the []interface{} slice.
	var zones []client.DnsDelegationZone
	if rawSet, ok := m["dns_delegation_zones"].(*schema.Set); ok && rawSet.Len() > 0 {
		rawZones := rawSet.List()
		zones = make([]client.DnsDelegationZone, 0, len(rawZones))
		for _, rz := range rawZones {
			zm := rz.(map[string]interface{})
			zone := client.DnsDelegationZone{Name: zm["name"].(string)}
			if rawVIPs, ok := zm["dns_zone_vips"].([]interface{}); ok {
				zone.DNSZoneVIPs = make([]string, len(rawVIPs))
				for i, v := range rawVIPs {
					zone.DNSZoneVIPs[i] = v.(string)
				}
			}
			if rawResolved, ok := zm["dns_zone_resolved_vips"].([]interface{}); ok {
				zone.DNSZoneResolvedVIPs = make([]string, len(rawResolved))
				for i, v := range rawResolved {
					zone.DNSZoneResolvedVIPs[i] = v.(string)
				}
			}
			zones = append(zones, zone)
		}
	}

	vlanParams := client.ClusterVlanParams{
		VlanInterfaceGroupName: vlan,
		IPs:                    ips,
		Subnet:                 m["subnet"].(string),
		FQDN:                   m["fqdn"].(string),
		Gateway:                m["gateway"].(string),
		DNSDelegationZones:     zones,
	}

	// v1 PUT /public/vlans/0 handles both create and update atomically.
	log.Printf("[INFO] [dataprotect] node_networking: upserting VLAN %q with VIPs %v zones=%d", vlan, ips, len(zones))
	_, err := client.UpsertClusterVlan(pm.NodeIP, token, vlanParams, pm.AllowUnverifiedSSL)
	return err
}

// ────────────────────────────────────────────────────────────────────────────
// Helpers — node resolution + MAC validation
// ────────────────────────────────────────────────────────────────────────────

// nodeIPtoID maps IP → node ID, populated by resolveAndValidateNodes.
type nodeIPtoID map[string]int64

// resolveAndValidateNodes resolves each node_ip to its Cohesity node ID via
// GET /v2/clusters/nodes, then validates any declared expected_mac values
// against live interface data. Returns a map of IP → node ID.
func resolveAndValidateNodes(d *schema.ResourceData, pm *ProviderMeta, token string) (nodeIPtoID, error) {
	// Resolve all cluster node IDs in one call.
	clusterNodes, err := client.GetNodes(pm.NodeIP, token, pm.AllowUnverifiedSSL)
	if err != nil {
		return nil, fmt.Errorf("GET /v2/clusters/nodes: %w", err)
	}
	nodeIDByIP := make(map[string]int64, len(clusterNodes))
	for _, n := range clusterNodes {
		nodeIDByIP[n.IP] = n.ID
	}

	niList := d.Get("node_interfaces").([]interface{})
	result := make(nodeIPtoID, len(niList))

	// Collect all nodes that need MAC validation in one interface-discovery call.
	type macCheck struct {
		ifaceName   string
		expectedMAC string
		nodeID      int64
	}
	var macChecks []macCheck

	for _, raw := range niList {
		m := raw.(map[string]interface{})
		ip := m["node_ip"].(string)
		nid, ok := nodeIDByIP[ip]
		if !ok {
			seen := make([]string, 0, len(nodeIDByIP))
			for k := range nodeIDByIP {
				seen = append(seen, k)
			}
			return nil, fmt.Errorf("node %s not found in cluster node list (visible: %v)", ip, seen)
		}
		result[ip] = nid

		if mac := m["expected_mac"].(string); mac != "" {
			macChecks = append(macChecks, macCheck{
				ifaceName:   m["interface_name"].(string),
				expectedMAC: strings.ToLower(mac),
				nodeID:      nid,
			})
		}
	}

	// Run MAC checks — one GET /v2/network-interfaces call covers all nodes
	// when the cluster is formed (response includes all nodes).
	if len(macChecks) > 0 {
		ifaces, err := client.GetNetworkInterfaces(pm.NodeIP, 0, token, pm.AllowUnverifiedSSL)
		if err != nil {
			return nil, fmt.Errorf("GET /v2/network-interfaces for MAC validation: %w", err)
		}
		// Build nodeID+ifaceName → MAC lookup.
		type ifaceKey struct {
			nodeID    int64
			ifaceName string
		}
		macByKey := make(map[ifaceKey]string, len(ifaces))
		for _, iface := range ifaces {
			macByKey[ifaceKey{nodeID: iface.NodeID, ifaceName: iface.Name}] = strings.ToLower(iface.MACAddress)
		}

		var errs []string
		for _, chk := range macChecks {
			live, ok := macByKey[ifaceKey{nodeID: chk.nodeID, ifaceName: chk.ifaceName}]
			if !ok {
				errs = append(errs, fmt.Sprintf("  interface %q not found on node id=%d", chk.ifaceName, chk.nodeID))
				continue
			}
			if live != chk.expectedMAC {
				errs = append(errs, fmt.Sprintf(
					"  interface %q (node id=%d): expected MAC %q but live MAC is %q",
					chk.ifaceName, chk.nodeID, chk.expectedMAC, live,
				))
			}
		}
		if len(errs) > 0 {
			return nil, fmt.Errorf("MAC validation failures:\n%s", strings.Join(errs, "\n"))
		}
	}

	return result, nil
}

// setNodeIDs writes the resolved node_id back into the node_interfaces list in state.
func setNodeIDs(d *schema.ResourceData, ids nodeIPtoID) error {
	raw := d.Get("node_interfaces").([]interface{})
	for _, item := range raw {
		m := item.(map[string]interface{})
		ip := m["node_ip"].(string)
		if nid, ok := ids[ip]; ok {
			m["node_id"] = fmt.Sprintf("%d", nid)
		}
	}
	return d.Set("node_interfaces", raw)
}

// ────────────────────────────────────────────────────────────────────────────
// Helpers — expand
// ────────────────────────────────────────────────────────────────────────────

// expandGroupParams builds the InterfaceGroupParams for this resource,
// assembling one NodeInterfaceParams entry per node.
func expandGroupParams(d *schema.ResourceData, ids nodeIPtoID) client.InterfaceGroupParams {
	niList := d.Get("node_interfaces").([]interface{})
	nodeParams := make([]client.NodeInterfaceParams, 0, len(niList))
	for _, raw := range niList {
		m := raw.(map[string]interface{})
		ip := m["node_ip"].(string)
		nodeParams = append(nodeParams, client.NodeInterfaceParams{
			NodeID:        ids[ip],
			InterfaceName: m["interface_name"].(string),
		})
	}

	params := client.InterfaceGroupParams{
		Name:                d.Get("name").(string),
		Type:                d.Get("type").(string),
		NodeInterfaceParams: nodeParams,
	}

	// Only include NetworkParams fields that the user explicitly set in config.
	// mtu and bonding_mode are Optional+Computed — d.Get() returns the API value
	// even when the user left them unset. Use GetRawConfig() to distinguish
	// "user set this" from "Terraform populated from API during Read".
	rawCfg := d.GetRawConfig()
	mtuCfgNull := rawCfg.IsNull() || rawCfg.GetAttr("mtu").IsNull()
	bondCfgNull := rawCfg.IsNull() || rawCfg.GetAttr("bonding_mode").IsNull()

	mtu := d.Get("mtu").(int)
	bondMode := d.Get("bonding_mode").(string)
	if (!mtuCfgNull && mtu != 0) || (!bondCfgNull && bondMode != "") {
		np := &client.InterfaceGroupNetworkParams{}
		if !mtuCfgNull && mtu != 0 {
			mtuVal := int32(mtu)
			np.MTU = &mtuVal
		}
		if !bondCfgNull && bondMode != "" {
			np.BondInterfaceParams = &client.BondInterfaceNetworkParams{BondingMode: bondMode}
		}
		params.NetworkParams = np
	}
	return params
}

// ────────────────────────────────────────────────────────────────────────────
// Helpers — API lookup
// ────────────────────────────────────────────────────────────────────────────

// findInterfaceGroup returns the named group from the cluster, or nil if not found.
func findInterfaceGroup(clusterHost, name, token string, insecureSkipVerify bool) (*client.InterfaceGroup, error) {
	groups, err := client.GetInterfaceGroups(clusterHost, token, insecureSkipVerify)
	if err != nil {
		return nil, err
	}
	for i := range groups {
		if groups[i].Name == name {
			return &groups[i], nil
		}
	}
	return nil, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Helpers — TypeSet hash functions
// ────────────────────────────────────────────────────────────────────────────

// dnsDelegationZoneHash computes a stable hash for a dns_delegation_zones set
// element using the zone name as the unique key.
//
// The API returns zones in an arbitrary server-defined order that may differ
// from the config order on every Read. By keying the hash on name only, two
// zone entries with the same name are treated as identical regardless of
// position — preventing perpetual "archive ↔ backup" drift in terraform plan.
func dnsDelegationZoneHash(v interface{}) int {
	m := v.(map[string]interface{})
	name, _ := m["name"].(string)
	h := fnv.New32a()
	_, _ = h.Write([]byte(name))
	return int(h.Sum32())
}
