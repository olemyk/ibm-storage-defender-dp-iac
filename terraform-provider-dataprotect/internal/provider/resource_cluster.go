package provider

import (
	"fmt"
	"log"
	"net"
	"sort"
	"strings"
	"time"

	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/schema"
	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/validation"
	"github.com/ibm-storage-defender/terraform-provider-dataprotect/internal/client"
)

const (
	// postCreatePollMax is how long to wait for the cluster to become active after create.
	postCreatePollMax = 2400
	postCreatePoll    = 30 * time.Second

	// initialTokenPollMax is how long to wait for the Cohesity REST API to become
	// reachable on a freshly deployed OVA node. Kept separate from freeNodePollMax
	// so the two sequential phases can be tuned independently.
	// 40 minutes: the ROBO OVA (cohesity-esx--7.4.0_xx) consistently takes 25–35 min
	// on first boot to start the iris service. The clustered OVA is faster (~15 min)
	// but we use the same (larger) timeout for both to avoid spurious failures.
	initialTokenPollMax = 2400

	// initialTokenPoll is the sleep interval between token-availability checks.
	// Separate from freeNodePoll so the two phases can be tuned independently.
	initialTokenPoll = 30 * time.Second

	// freeNodePollMax is how long to wait for all nodes to appear as free before create.
	// 40 minutes: consistent with initialTokenPollMax for ROBO OVA slow boot.
	freeNodePollMax = 2400
	freeNodePoll    = 30 * time.Second

	// nodeJoinPoll is the sleep interval between node-join status checks.
	nodeJoinPoll = 30 * time.Second

	// nodeRemovalPoll is the sleep interval between node-removal status checks.
	nodeRemovalPoll = 30 * time.Second

	// minCreateWait is the minimum time to wait after POST /v2/clusters before
	// declaring the create complete when the password has expired. Cohesity
	// cluster formation typically takes 12–15 minutes. We wait at least this
	// long so Terraform shows "Still creating…" rather than exiting immediately.
	minCreateWait = 12 * time.Minute

	// progressInterval is how often a progress line is emitted during long
	// polling loops. Terraform streams provider log output to the terminal in
	// real time alongside "Still creating…" heartbeats.
	progressInterval = 2 * time.Minute
)

// progress emits a timestamped [INFO] log line, but only once per
// progressInterval. Call it on every poll tick — it self-throttles.
func progress(start time.Time, last *time.Time, msg string) {
	now := time.Now()
	if now.Sub(*last) < progressInterval {
		return
	}
	*last = now
	elapsed := now.Sub(start).Round(time.Second)
	log.Printf("[INFO] [dataprotect] %s  (elapsed: %s)", msg, elapsed)
}

// resourceCluster returns the full schema.Resource for dataprotect_cluster.
func resourceCluster() *schema.Resource {
	return &schema.Resource{
		Create: resourceClusterCreate,
		Read:   resourceClusterRead,
		Update: resourceClusterUpdate,
		Delete: resourceClusterDelete,
		Importer: &schema.ResourceImporter{
			StateContext: schema.ImportStatePassthroughContext,
		},
		Schema: map[string]*schema.Schema{
			// ── Cluster identity ─────────────────────────────────────────
			"name": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Name of the cluster.",
			},
			"hostname": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "FQDN hostname for the cluster VIPs (vipHostName in networkConfig).",
			},
			// ── Node membership ──────────────────────────────────────────
			"node_ips": {
				Type:     schema.TypeList,
				Required: true,
				MinItems: 1,
				Elem:     &schema.Schema{Type: schema.TypeString},
				Description: "Ordered list of node IP addresses. " +
					"Adding IPs triggers node join (requires SSH to be enabled on the cluster — see docs). " +
					"Removing IPs triggers REST-based node removal.",
			},
			// ── Network ──────────────────────────────────────────────────
			"gateway": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Default gateway for the cluster network.",
			},
			"subnet_mask": {
				Type:        schema.TypeString,
				Required:    true,
				ForceNew:    true,
				Description: "Subnet mask in dotted decimal (e.g. 255.255.255.0).",
			},
			"dns_server_ips": {
				Type:        schema.TypeString,
				Required:    true,
				Description: "Comma-separated DNS server IPs.",
			},
			"ntp_servers": {
				Type:        schema.TypeString,
				Required:    true,
				Description: "Comma-separated NTP server IPs or hostnames.",
			},
			"domain_names": {
				Type:        schema.TypeString,
				Optional:    true,
				Description: "Comma-separated search domain names.",
			},
			// ── Apps (K8s overlay) ────────────────────────────────────────
			"apps_subnet": {
				Type:        schema.TypeString,
				Optional:    true,
				ForceNew:    true,
				Description: "Base address for the internal Kubernetes overlay network.",
			},
			"apps_subnet_mask": {
				Type:        schema.TypeString,
				Optional:    true,
				ForceNew:    true,
				Description: "Subnet mask for the Kubernetes overlay network.",
			},
			// ── VIPs ─────────────────────────────────────────────────────
			"vips": {
				Type:     schema.TypeList,
				Optional: true,
				Elem:     &schema.Schema{Type: schema.TypeString},
				Description: "Virtual IP addresses to assign at cluster creation.",
			},
			// ── Trust domain ─────────────────────────────────────────────
			"trust_domain": {
				Type:        schema.TypeString,
				Optional:    true,
				ForceNew:    true,
				Description: "FQDN trust domain.",
			},
			// ── Encryption ───────────────────────────────────────────────
			// Note: the Cohesity 7.4.x API always enforces enableEncryption=true
			// in the CreateClusterRequest body — the server rejects false with
			// "enableEncryption in body is required". This field controls whether
			// the encryptionConfig block is included in virtualClusterParams, which
			// determines the key rotation schedule. Setting enable_encryption=false
			// skips the encryptionConfig block (API default key settings apply).
			"enable_encryption": {
				Type:     schema.TypeBool,
				Optional: true,
				Default:  false,
				ForceNew: true,
				Description: "Include explicit encryptionConfig in virtualClusterParams. " +
					"The Cohesity API always enables encryption; this field controls whether " +
					"the key rotation schedule (encryption_rotation_days) is sent. " +
					"WARNING: encryption is irreversible once the cluster is created.",
			},
			"encryption_rotation_days": {
				Type:        schema.TypeInt,
				Optional:    true,
				Default:     90,
				Description: "DEK rotation interval in days. Only used when enable_encryption=true.",
			},
			// ── Deployment mode ───────────────────────────────────────────
			"deployment_mode": {
				Type:         schema.TypeString,
				Optional:     true,
				ForceNew:     true,
				Default:      "clustered",
				ValidateFunc: validation.StringInSlice([]string{"robo", "clustered"}, false),
				Description: "Deployment mode: \"robo\" for single-node Virtual Edition (calls v1 " +
					"virtual_robo_create directly), \"clustered\" for multi-node (calls POST /v2/clusters). " +
					"Must match deployment_mode in vm_deploy.",
			},
			// ── Metadata fault tolerance ─────────────────────────────────
			"metadata_fault_tolerance": {
				Type:        schema.TypeInt,
				Optional:    true,
				ForceNew:    true,
				Default:     -1, // -1 = let the API decide (based on node count)
				Description: "Metadata fault tolerance. -1 = auto (API default). 0 = single node. 1 = tolerate 1 failure (3+ nodes).",
			},
			// ── Node add SSH (post-cluster) ───────────────────────────────
			"support_password": {
				Type:      schema.TypeString,
				Optional:  true,
				Sensitive: true,
				Description: "SSH password for the 'support' user. Required only for node addition " +
					"(iris_cli cluster add-nodes). SSH must be enabled on the cluster first via the Cohesity UI. " +
					"Node removal uses REST and does not require this.",
			},
			// ── Computed ─────────────────────────────────────────────────
			"cluster_id": {
				Type:        schema.TypeString,
				Computed:    true,
				Description: "Cohesity cluster ID assigned at creation.",
			},
			"node_ip_map": {
				Type:        schema.TypeMap,
				Computed:    true,
				Elem:        &schema.Schema{Type: schema.TypeString},
				Description: "Map of Cohesity node ID (string) to IP address. Used for node removal.",
			},
			"current_node_ips": {
				Type:     schema.TypeList,
				Computed: true,
				Elem:     &schema.Schema{Type: schema.TypeString},
				Description: "Live IP addresses of all nodes currently in the cluster, " +
					"as reported by GET /v2/clusters/nodes. " +
					"Differs from node_ips (the desired list) when a scale operation is in progress.",
			},
			// status is set by the provider to signal that an operator action is
			// needed before Terraform can fully manage the cluster:
			//   "active"                   — cluster is up and authenticated normally
			//   "pending_password_change"  — cluster is up but the admin password has
			//                                expired; change it in the Cohesity UI,
			//                                then run: terraform refresh
			//                                or: terraform import dataprotect_cluster.cluster <id>
			"status": {
				Type:        schema.TypeString,
				Computed:    true,
				Description: "Provider-managed cluster lifecycle status. 'active' = normal. 'pending_password_change' = cluster is up but the admin password has expired; change it in the Cohesity UI then run terraform refresh.",
			},
		},
	}
}

// ────────────────────────────────────────────────────────────────────────────
// Create — pure REST, no SSH required
// ────────────────────────────────────────────────────────────────────────────

func resourceClusterCreate(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)

	// Step 1 — wait for the Cohesity REST API to become reachable on the first
	// node and obtain an access token. On a freshly deployed OVA the iris
	// service takes several minutes to start; we poll until it answers rather
	// than failing immediately on "connection refused".
	token, err := waitForInitialToken(pm)
	if err != nil {
		return fmt.Errorf("get access token for cluster create: %w", err)
	}

	// Step 1b — idempotency guard: check whether a cluster already exists on
	// this node before attempting POST /v2/clusters. The nodes may have been
	// clustered in a previous apply that lost its state (e.g. state file
	// deleted, partial failure before SetId). Adopting the existing cluster
	// avoids the 500 "Node is already part of cluster" error and makes Create
	// safe to re-run without a manual terraform import.
	existing, err := client.GetCluster(pm.NodeIP, token, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("pre-create cluster check: %w", err)
	}
	if existing != nil && existing.ID != 0 {
		clusterIDStr := fmt.Sprintf("%d", existing.ID)
		log.Printf("[INFO] [dataprotect] cluster %s (id=%s) already exists — adopting into state instead of creating",
			existing.Name, clusterIDStr)
		d.SetId(clusterIDStr)
		if err := d.Set("cluster_id", clusterIDStr); err != nil {
			return fmt.Errorf("setting cluster_id: %w", err)
		}
		return resourceClusterRead(d, meta)
	}

	// Step 2 — discover free node IDs by polling GET /v2/clusters/nodes/free.
	nodeIPs := schemaListToStrings(d, "node_ips")
	nodeConfigs, err := waitForFreeNodes(pm, nodeIPs)
	if err != nil {
		return fmt.Errorf("waiting for free nodes: %w", err)
	}

	// Step 3 — build and POST the cluster create request.
	// ROBO (single-node Virtual Edition) uses the v1 virtual_robo_create endpoint
	// directly; multi-node uses POST /v2/clusters.
	deploymentMode := d.Get("deployment_mode").(string)
	var postClusterID string

	if deploymentMode == "robo" {
		roboReq, err := buildRoboCreateRequest(d, nodeConfigs)
		if err != nil {
			return fmt.Errorf("building robo create request: %w", err)
		}
		if err := client.CreateRoboCluster(pm.NodeIP, token, roboReq, pm.AllowUnverifiedSSL); err != nil {
			return fmt.Errorf("POST virtual_robo_create failed: %w", err)
		}
		// virtual_robo_create returns immediately (no cluster ID in response).
		// Mark the resource as existing so Terraform persists the create even if
		// waitForClusterActive below fails (connectivity loss during the 25-35 min
		// boot window). The real cluster ID is set by waitForClusterActive.
		d.SetId("pending")
		postClusterID = "0"
	} else {
		req, err := buildCreateClusterRequest(d, nodeConfigs)
		if err != nil {
			return fmt.Errorf("building cluster create request: %w", err)
		}
		result, err := client.CreateCluster(pm.NodeIP, token, req, pm.AllowUnverifiedSSL)
		if err != nil {
			return fmt.Errorf("POST /v2/clusters failed: %w", err)
		}

		// Step 4 — set the resource ID immediately using the ID returned by POST
		// /v2/clusters. This must happen BEFORE any error return below so that
		// Terraform persists the cluster ID in state even if subsequent checks
		// fail (e.g. unhealthy nodes). Without this, a partial failure leaves the
		// real cluster orphaned from Terraform state, requiring manual import (H-3).
		postClusterID = fmt.Sprintf("%d", result.ID)
		if postClusterID != "0" {
			d.SetId(postClusterID)
			if err := d.Set("cluster_id", postClusterID); err != nil {
				return fmt.Errorf("setting cluster_id: %w", err)
			}
		}

		// Report unhealthy nodes.
		if len(result.UnhealthyNodes) > 0 {
			msgs := make([]string, len(result.UnhealthyNodes))
			for i, n := range result.UnhealthyNodes {
				msgs[i] = fmt.Sprintf("  node %s (id=%d): %s", n.IP, n.ID, n.Message)
			}
			return fmt.Errorf("cluster create rejected %d nodes:\n%s",
				len(result.UnhealthyNodes), strings.Join(msgs, "\n"))
		}
	}

	// Step 5 — poll GET /v2/clusters/status until the cluster is active.
	// waitForClusterActive keeps polling for up to postCreatePollMax seconds.
	// When the admin password has expired (Cohesity forces a mandatory change
	// after first cluster creation) it cannot obtain a token to check status,
	// but it keeps a time-based wait running so Terraform shows "Still creating"
	// until the cluster has had enough time to fully form (>10 min), then
	// returns successfully with status="pending_password_change".
	clusterID, authPending, err := waitForClusterActive(pm, postClusterID)
	if err != nil {
		return fmt.Errorf("cluster did not become active: %w", err)
	}

	d.SetId(clusterID)
	if err := d.Set("cluster_id", clusterID); err != nil {
		return fmt.Errorf("setting cluster_id: %w", err)
	}

	if authPending {
		if err := d.Set("status", "pending_password_change"); err != nil {
			return fmt.Errorf("setting status: %w", err)
		}
		return nil
	}

	if err := d.Set("status", "active"); err != nil {
		return fmt.Errorf("setting status: %w", err)
	}
	return resourceClusterRead(d, meta)
}

// waitForInitialToken polls POST /v2/access-tokens until it returns a token.
// This is needed because a freshly deployed OVA takes several minutes for the
// iris service to start — the very first connection attempt will get
// "connection refused" on port 443. For a fresh deployment admin_password
// should be the factory default "admin".
//
// Permanent auth errors abort immediately.
// Transient connection errors are retried until initialTokenPollMax seconds.
func waitForInitialToken(pm *ProviderMeta) (string, error) {
	start := time.Now()
	lastProgress := time.Time{}
	deadline := start.Add(time.Duration(initialTokenPollMax) * time.Second)
	for time.Now().Before(deadline) {
		token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
		if err == nil {
			return token, nil
		}
		// Permanent auth failure — abort immediately, no point retrying.
		if client.IsAuthError(err) {
			return "", err
		}
		// Transient (connection refused, timeout, TLS not ready yet) — keep waiting.
		progress(start, &lastProgress,
			fmt.Sprintf("waiting for Cohesity API to become reachable on %s — %s", pm.NodeIP, err))
		time.Sleep(initialTokenPoll)
	}
	return "", fmt.Errorf(
		"Cohesity API on %s did not become reachable within %d seconds — "+
			"check that the OVA VM is powered on and port 443 is accessible from this host",
		pm.NodeIP, freeNodePollMax)
}

// waitForFreeNodes polls GET /v2/clusters/nodes/free until all desired IPs
// appear as free nodes and returns the NodeConfigParams list for the create
// request. Returns an error if not all IPs appear within freeNodePollMax seconds.
//
// Diagnostic detail is preserved throughout: the last API error and the last
// set of missing IPs are both included in the timeout error message so the
// operator can tell whether the API was unreachable or the nodes were visible
// but not yet reporting as free.
func waitForFreeNodes(pm *ProviderMeta, desiredIPs []string) ([]client.NodeConfigParams, error) {
	// Re-fetch a fresh token so this phase has its own valid credential.
	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		return nil, fmt.Errorf("get access token for free-node poll: %w", err)
	}

	ipSet := make(map[string]bool, len(desiredIPs))
	for _, ip := range desiredIPs {
		ipSet[ip] = true
	}

	var lastErr error
	var lastMissing []string
	start := time.Now()
	lastProgress := time.Time{} // zero → first tick always prints

	deadline := start.Add(time.Duration(freeNodePollMax) * time.Second)
	for time.Now().Before(deadline) {
		freeNodes, err := client.GetFreeNodes(pm.NodeIP, token, pm.AllowUnverifiedSSL)
		if err != nil {
			// REST not yet ready (node still booting) — retry, but keep the
			// error so we can surface it if we ultimately time out.
			lastErr = err
			progress(start, &lastProgress,
				fmt.Sprintf("waiting for node API to become reachable on %s — %s", pm.NodeIP, err))
			time.Sleep(freeNodePoll)
			continue
		}
		lastErr = nil // API is reachable

		found := make(map[string]int64, len(freeNodes))
		for _, n := range freeNodes {
			if ipSet[n.IP] {
				found[n.IP] = n.ID
			}
		}

		if len(found) == len(desiredIPs) {
			configs := make([]client.NodeConfigParams, 0, len(desiredIPs))
			for _, ip := range desiredIPs {
				configs = append(configs, client.NodeConfigParams{
					ID: found[ip],
					IP: ip,
				})
			}
			return configs, nil
		}

		lastMissing = []string{}
		for _, ip := range desiredIPs {
			if _, ok := found[ip]; !ok {
				lastMissing = append(lastMissing, ip)
			}
		}
		progress(start, &lastProgress,
			fmt.Sprintf("waiting for nodes to report as free — ready %d/%d, still waiting: %v",
				len(found), len(desiredIPs), lastMissing))
		time.Sleep(freeNodePoll)
	}

	// Build a diagnostic message that tells the operator exactly what went wrong.
	if lastErr != nil {
		return nil, fmt.Errorf(
			"nodes %v did not appear as free within %d seconds — "+
				"the API on %s was unreachable at timeout (last error: %w). "+
				"Check that the OVA VMs are powered on, the node IP addresses are correct, "+
				"and that port 443 is reachable from the Terraform host.",
			desiredIPs, freeNodePollMax, pm.NodeIP, lastErr)
	}
	return nil, fmt.Errorf(
		"nodes %v did not appear as free within %d seconds — "+
			"API was reachable but these nodes never reported as free: %v. "+
			"Possible causes: nodes are already part of a cluster (destroy VMs and re-deploy), "+
			"or iris is still initialising (wait and retry).",
		desiredIPs, freeNodePollMax, lastMissing)
}

// buildCreateClusterRequest assembles the POST /v2/clusters request body.
// Returns an error if any input field fails validation (e.g. invalid IP/mask).
func buildCreateClusterRequest(d *schema.ResourceData, nodeConfigs []client.NodeConfigParams) (client.CreateClusterRequest, error) {
	// Parse comma-separated strings into lists.
	dnsServers := splitComma(d.Get("dns_server_ips").(string))
	ntpServers := splitComma(d.Get("ntp_servers").(string))
	domainNames := splitComma(d.Get("domain_names").(string))

	// Derive the network base address (subnetIp) from the first node IP + mask.
	// e.g. 10.33.3.30 & 255.255.255.0 → 10.33.3.0
	// Uses net.ParseIP for correct, validated parsing (M-5).
	firstNodeIP := d.Get("node_ips").([]interface{})[0].(string)
	subnetIP, err := subnetAddress(firstNodeIP, d.Get("subnet_mask").(string))
	if err != nil {
		return client.CreateClusterRequest{}, fmt.Errorf("computing subnetIp: %w", err)
	}

	netCfg := client.ClusterCreateNetworkConfig{
		UseDHCP:     false,
		NTPServers:  ntpServers,
		DomainNames: domainNames,
		VIPHostName: d.Get("hostname").(string),
		ManualNetworkConfig: &client.ClusterManualNetworkConfig{
			Gateway:    d.Get("gateway").(string),
			SubnetIP:   subnetIP,
			SubnetMask: d.Get("subnet_mask").(string),
			DNSServers: dnsServers,
		},
	}

	if vips := schemaListToStrings(d, "vips"); len(vips) > 0 {
		netCfg.VIPs = vips
	}

	virtualParams := &client.ClusterCreateVirtualParams{
		NodeConfigs: nodeConfigs,
	}
	if v := d.Get("apps_subnet").(string); v != "" {
		virtualParams.AppsSubnetIP = v
	}
	if v := d.Get("apps_subnet_mask").(string); v != "" {
		virtualParams.AppsSubnetMask = v
	}
	if v := d.Get("metadata_fault_tolerance").(int); v >= 0 {
		// Use a pointer so that v==0 (single-node tolerance) is serialised as
		// "metadataFaultTolerance":0 rather than omitted by omitempty (I-3).
		n := int32(v)
		virtualParams.MetadataFaultTolerance = &n
	}
	if v := d.Get("trust_domain").(string); v != "" {
		virtualParams.TrustDomain = v
	}
	if d.Get("enable_encryption").(bool) {
		virtualParams.EncryptionConfig = &client.EncryptionConfigurationParams{
			EnableSoftwareEncryption: true,
			RotationPeriodDays:       int64(d.Get("encryption_rotation_days").(int)),
		}
	}

	return client.CreateClusterRequest{
		Name: d.Get("name").(string),
		Type: "Virtual",
		// The 7.4.x API server rejects enableEncryption:false and treats the
		// field as required:true. Always send true; encryption strength is
		// controlled separately via virtualClusterParams.encryptionConfig.
		EnableEncryption:     true,
		NetworkConfig:        netCfg,
		VirtualClusterParams: virtualParams,
	}, nil
}

// buildRoboCreateRequest assembles the payload for POST
// /irisservices/api/v1/nexus/cluster/virtual_robo_create.
// Schema confirmed from live UI capture on Cohesity 7.4.x ROBO OVA.
func buildRoboCreateRequest(d *schema.ResourceData, nodeConfigs []client.NodeConfigParams) (client.RoboCreateRequest, error) {
	dnsServers := splitComma(d.Get("dns_server_ips").(string))
	ntpServers := splitComma(d.Get("ntp_servers").(string))
	domainNames := splitComma(d.Get("domain_names").(string))
	firstNodeIP := d.Get("node_ips").([]interface{})[0].(string)

	// Build nodes list — ROBO always has exactly one node.
	nodes := make([]client.RoboNodeParam, 0, len(nodeConfigs))
	for _, n := range nodeConfigs {
		nodes = append(nodes, client.RoboNodeParam{
			ID:     n.ID,
			IP:     n.IP,
			IPMIIp: "",
		})
	}

	// Derive hostname: use the explicit hostname field if it looks like an FQDN,
	// otherwise synthesise one from cluster name + first domain name.
	hostname := d.Get("hostname").(string)
	if hostname == firstNodeIP || !strings.Contains(hostname, ".") {
		// hostname is a bare IP or a single label — build an FQDN.
		clusterName := d.Get("name").(string)
		if len(domainNames) > 0 {
			hostname = clusterName + "." + domainNames[0]
		} else {
			hostname = clusterName + ".local"
		}
	}

	// apps subnet — parse "192.168.0.0/16" or separate base + mask fields.
	appsSubnet := d.Get("apps_subnet").(string)
	appsSubnetMask := d.Get("apps_subnet_mask").(string)

	// clusterDomain is the first domain name (or empty if none provided).
	clusterDomain := ""
	if len(domainNames) > 0 {
		clusterDomain = domainNames[0]
	}

	rotationDays := int64(d.Get("encryption_rotation_days").(int))

	return client.RoboCreateRequest{
		ClusterName:              d.Get("name").(string),
		NTPServers:               ntpServers,
		DNSServers:               dnsServers,
		DomainNames:              domainNames,
		ClusterGateway:           d.Get("gateway").(string),
		ClusterSubnetCidrLen:     d.Get("subnet_mask").(string), // dotted-decimal mask
		EnableSoftwareEncryption: true,                           // always required
		EnableHardwareEncryption: false,
		RotationalPolicy:         rotationDays,
		Nodes:                    nodes,
		ClusterDomain:            clusterDomain,
		NodeIP:                   firstNodeIP,
		Hostname:                 hostname,
		AppsSubnet:               appsSubnet,
		AppsSubnetMask:           appsSubnetMask,
		VIPs:                     []string{},
		EnableFIPSMode:           true,
		IPPreference:             1, // 1 = IPv4
	}, nil
}

// waitForClusterActive polls GET /v2/clusters/status until currentOperation is
// empty (idle), then returns (clusterID, authPending, error).
//
// postClusterID is the ID returned by POST /v2/clusters and is used as the
// cluster ID when authPending=true (status endpoint is unreachable but the
// cluster definitely exists — the POST succeeded).
//
// Password-expired path: Cohesity sets forcePasswordChange=true on the admin
// account immediately when POST /v2/clusters is processed. There is no REST
// path to clear this flag without a browser UI session. When GetAccessToken
// returns KValidationError the function cannot poll status, but it keeps
// sleeping until minCreateWait has elapsed from the time it was called. This
// ensures Terraform shows "Still creating…" heartbeats for the full formation
// period rather than exiting after 3 seconds, and the operator knows that
// the cluster is still forming when the apply finishes.
//
// Token handling: a fresh token is obtained before every status check.
// Cohesity tokens expire after ~30 minutes; re-fetching per cycle ensures
// long-running creates never hit a stale-token failure.
//
// The ClusterStatus.currentOperation enum uses CamelCase strings ("Create",
// "NodeAddition", "NodeRemoval", …). An idle cluster returns empty string or
// absent field. Legacy "kNone"/"None" values are guarded here for safety.
func waitForClusterActive(pm *ProviderMeta, postClusterID string) (clusterID string, authPending bool, err error) {
	start := time.Now()
	lastProgress := time.Time{} // zero → first tick always prints
	deadline := start.Add(time.Duration(postCreatePollMax) * time.Second)
	minWaitDeadline := start.Add(minCreateWait)
	var lastOp string

	for time.Now().Before(deadline) {
		var token string
		token, err = client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
		if err != nil {
			if client.IsAuthError(err) {
				// Cohesity's forcePasswordChange flag is blocking token creation.
				// We cannot poll status — but we must not exit immediately because
				// the cluster is still forming. Keep sleeping until minCreateWait
				// has elapsed so Terraform shows the expected "Still creating…"
				// heartbeats for the full bringup period.
				remaining := time.Until(minWaitDeadline)
				if remaining > 0 {
					progress(start, &lastProgress,
						fmt.Sprintf("cluster bringup continuing on %s — waiting for formation to complete (~%d min remaining)",
							pm.NodeIP, int(remaining.Minutes())+1))
					time.Sleep(postCreatePoll)
					continue
				}
				// minCreateWait elapsed — return with authPending so the caller
				// can surface the manual password-change instructions.
				return postClusterID, true, nil
			}
			// Transient network/TLS error — node is mid-bringup. Keep waiting.
			progress(start, &lastProgress,
				fmt.Sprintf("cluster bringup in progress — cannot reach %s (%s)", pm.NodeIP, err))
			time.Sleep(postCreatePoll)
			err = nil
			continue
		}

		status, err := client.GetClusterStatus(pm.NodeIP, token, pm.AllowUnverifiedSSL)
		if err != nil {
			progress(start, &lastProgress,
				fmt.Sprintf("cluster bringup in progress — waiting for API on %s (%s)", pm.NodeIP, err))
			time.Sleep(postCreatePoll)
			continue
		}
		if status == nil {
			progress(start, &lastProgress,
				fmt.Sprintf("cluster bringup in progress — status not yet available on %s", pm.NodeIP))
			time.Sleep(postCreatePoll)
			continue
		}

		lastOp = status.CurrentOperation
		// Require both a non-empty cluster name AND a non-zero cluster ID.
		// A pre-cluster or mid-bringup node can return name="" / id=0 with
		// currentOperation="" — that would be a false-positive idle signal.
		// Both fields are only fully populated once formation is complete.
		// ClusterIsIdle handles both "" and "None" (7.4.x returns "None").
		clusterIsActive := status.Name != "" &&
			status.ClusterID != 0 &&
			client.ClusterIsIdle(status)
		if clusterIsActive {
			return fmt.Sprintf("%d", status.ClusterID), false, nil
		}

		opMsg := "bringup in progress"
		if lastOp != "" {
			opMsg = fmt.Sprintf("operation: %s", lastOp)
		} else if status.Name == "" || status.ClusterID == 0 {
			opMsg = "waiting for cluster to form"
		}
		progress(start, &lastProgress,
			fmt.Sprintf("cluster %q — %s", status.Name, opMsg))
		time.Sleep(postCreatePoll)
	}
	if lastOp != "" {
		return "", false, fmt.Errorf("cluster not active after %d seconds — still running operation: %q", postCreatePollMax, lastOp)
	}
	return "", false, fmt.Errorf("cluster did not become active after %d seconds", postCreatePollMax)
}

// ────────────────────────────────────────────────────────────────────────────
// Read
// ────────────────────────────────────────────────────────────────────────────

func resourceClusterRead(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)

	token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
	if err != nil {
		if client.IsAuthError(err) {
			// Password still expired — leave state as-is, set status so the
			// operator knows what's needed. Don't fail: the resource exists.
			if setErr := d.Set("status", "pending_password_change"); setErr != nil {
				return fmt.Errorf("setting status: %w", setErr)
			}
			log.Printf("[WARN] [dataprotect] Cannot read cluster state — admin password has expired. "+
				"Change the password at https://%s then run: terraform refresh",
				pm.NodeIP)
			return nil
		}
		return fmt.Errorf("get access token: %w", err)
	}

	cluster, err := client.GetCluster(pm.NodeIP, token, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("get cluster: %w", err)
	}
	if cluster == nil {
		d.SetId("")
		return nil
	}

	if err := d.Set("cluster_id", fmt.Sprintf("%d", cluster.ID)); err != nil {
		return fmt.Errorf("setting cluster_id: %w", err)
	}
	if err := d.Set("name", cluster.Name); err != nil {
		return fmt.Errorf("setting name: %w", err)
	}
	// dns_server_ips: ROBO returns DNS at top-level dnsServerIps only;
	// clustered VE may return it inside networkConfig. Prefer top-level,
	// fall back to networkConfig.dnsServerIps so both modes work correctly.
	dnsIPs := cluster.DNSServerIPs
	if len(dnsIPs) == 0 && cluster.NetworkConfig != nil {
		dnsIPs = cluster.NetworkConfig.DNSServerIPs
	}
	if len(dnsIPs) > 0 {
		if err := d.Set("dns_server_ips", strings.Join(dnsIPs, ",")); err != nil {
			return fmt.Errorf("setting dns_server_ips: %w", err)
		}
	}

	// domain_names: same pattern — top-level first, then networkConfig.
	domainNames := cluster.DomainNames
	if len(domainNames) == 0 && cluster.NetworkConfig != nil {
		domainNames = cluster.NetworkConfig.DomainNames
	}
	if len(domainNames) > 0 {
		if err := d.Set("domain_names", strings.Join(domainNames, ",")); err != nil {
			return fmt.Errorf("setting domain_names: %w", err)
		}
	}

	// Build node_ip_map and populate current_node_ips from /v2/clusters/nodes.
	// node_ips (the user-declared desired list) is intentionally NOT updated
	// here — overwriting it would erase the plan diff that drives scale-up/down
	// updates (M-1). current_node_ips is the computed read-only view of live
	// cluster membership.
	nodes, err := client.GetNodes(pm.NodeIP, token, pm.AllowUnverifiedSSL)
	if err != nil {
		return fmt.Errorf("get nodes: %w", err)
	}

	nodeIPMap := make(map[string]string, len(nodes))
	currentIPs := make([]string, 0, len(nodes))
	for _, n := range nodes {
		nodeIDStr := fmt.Sprintf("%d", n.ID)
		nodeIPMap[nodeIDStr] = n.IP
		currentIPs = append(currentIPs, n.IP)
	}
	if err := d.Set("node_ip_map", nodeIPMap); err != nil {
		return fmt.Errorf("setting node_ip_map: %w", err)
	}
	if err := d.Set("current_node_ips", currentIPs); err != nil {
		return fmt.Errorf("setting current_node_ips: %w", err)
	}
	// node_ips is the user-declared desired list — not set here.

	// Sync vips from the live cluster networkConfig so that terraform plan
	// detects out-of-band changes and does not silently mask drift.
	if cluster.NetworkConfig != nil && len(cluster.NetworkConfig.VipList) > 0 {
		vipIface := make([]interface{}, len(cluster.NetworkConfig.VipList))
		for i, v := range cluster.NetworkConfig.VipList {
			vipIface[i] = v
		}
		if err := d.Set("vips", vipIface); err != nil {
			return fmt.Errorf("setting vips: %w", err)
		}
	}

	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Update
// ────────────────────────────────────────────────────────────────────────────

func resourceClusterUpdate(d *schema.ResourceData, meta interface{}) error {
	pm := meta.(*ProviderMeta)

	// ── Cluster settings update (DNS / NTP / domain names) ───────────────────
	// PUT /v2/clusters is called whenever any of these fields change in tfvars.
	// Without this, changes to dns_server_ips / ntp_servers / domain_names
	// produce a plan diff that is silently ignored (L-3).
	settingsFields := []string{"dns_server_ips", "ntp_servers", "domain_names"}
	settingsChanged := false
	for _, f := range settingsFields {
		if d.HasChange(f) {
			settingsChanged = true
			break
		}
	}
	if settingsChanged {
		token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
		if err != nil {
			return fmt.Errorf("get access token for settings update: %w", err)
		}
		update := client.Cluster{
			DNSServerIPs: splitComma(d.Get("dns_server_ips").(string)),
			NtpServers:   splitComma(d.Get("ntp_servers").(string)),
			DomainNames:  splitComma(d.Get("domain_names").(string)),
		}
		if _, err := client.UpdateCluster(pm.NodeIP, token, update, pm.AllowUnverifiedSSL); err != nil {
			return fmt.Errorf("updating cluster settings: %w", err)
		}
	}

	// ── Node membership changes ───────────────────────────────────────────────
	if d.HasChange("node_ips") {
		token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
		if err != nil {
			return fmt.Errorf("get access token for update: %w", err)
		}

		oldRaw, newRaw := d.GetChange("node_ips")
		oldIPs := toStringSet(oldRaw.([]interface{}))
		newIPs := toStringSet(newRaw.([]interface{}))

		// IPs to add — sorted for deterministic ordering across runs.
		var toAdd []string
		for ip := range newIPs {
			if !oldIPs[ip] {
				toAdd = append(toAdd, ip)
			}
		}
		sort.Strings(toAdd)

		// IPs to remove — sorted for deterministic ordering across runs.
		var toRemove []string
		for ip := range oldIPs {
			if !newIPs[ip] {
				toRemove = append(toRemove, ip)
			}
		}
		sort.Strings(toRemove)

		// Node addition — requires SSH (iris_cli cluster add-nodes).
		// SSH is disabled by default post-cluster creation on 7.4.x.
		// The operator must enable SSH first via the Cohesity UI:
		//   Admin → Security → SSH Settings → Enable SSH
		if len(toAdd) > 0 {
			supportPass := d.Get("support_password").(string)
			if supportPass == "" {
				return fmt.Errorf(
					"node addition requires support_password and SSH to be enabled on the cluster. " +
						"Enable SSH in the Cohesity UI (Admin → Security → SSH Settings) then set " +
						"support_password in your Terraform configuration and re-apply.")
			}
			if err := client.RunIrisAddNodes(pm.NodeIP, "support", supportPass, pm.AdminPassword, toAdd); err != nil {
				return fmt.Errorf("add nodes %v: %w", toAdd, err)
			}
			// iris_cli cluster add-nodes submits the request and returns immediately.
			// Poll GET /v2/clusters/nodes until every newly added IP appears,
			// confirming the cluster has fully registered the new member(s).
			if err := waitForNodeJoin(pm, toAdd); err != nil {
				return fmt.Errorf("waiting for nodes %v to join: %w", toAdd, err)
			}
		}

		// Node removal — pure REST, no SSH needed.
		// Each node is ejected one at a time and we wait for the cluster to
		// confirm the removal is complete before proceeding. This prevents the
		// VM from being destroyed while Cohesity is still migrating data off it.
		if len(toRemove) > 0 {
			nodeIPMap := d.Get("node_ip_map").(map[string]interface{})
			ipToNodeID := make(map[string]string, len(nodeIPMap))
			for nodeIDStr, ipIface := range nodeIPMap {
				ipToNodeID[ipIface.(string)] = nodeIDStr
			}
			for _, ip := range toRemove {
				nodeIDStr, ok := ipToNodeID[ip]
				if !ok {
					return fmt.Errorf("cannot find node ID for IP %s in node_ip_map; run terraform refresh first", ip)
				}
				var nodeID int64
				if n, err := fmt.Sscanf(nodeIDStr, "%d", &nodeID); n != 1 || err != nil {
					return fmt.Errorf("invalid node ID %q for IP %s in node_ip_map: %w", nodeIDStr, ip, err)
				}

				// Run pre-check validations before committing to removal.
				// This calls POST /v2/nodes/{id}/remove with isValidateOnly=true and
				// surfaces any failures (space, quorum, partition checks) immediately
				// rather than letting a doomed removal run for hours before timing out.
				log.Printf("[INFO] [dataprotect] Running node removal pre-checks for %s (id=%d)", ip, nodeID)
				if err := client.RunNodeRemovalPreCheck(pm.NodeIP, token, nodeID, pm.AllowUnverifiedSSL); err != nil {
					return fmt.Errorf("node %s (id=%d) pre-check: %w\n\n"+
						"Resolve the issues above before re-running terraform apply.\n"+
						"The node has NOT been marked for removal.", ip, nodeID, err)
				}
				log.Printf("[INFO] [dataprotect] Pre-checks passed for node %s (id=%d) — initiating removal", ip, nodeID)

				if _, err := client.MarkNodeRemoval(pm.NodeIP, token, nodeID, false, pm.AllowUnverifiedSSL); err != nil {
					return fmt.Errorf("mark node removal for IP %s (id=%d): %w", ip, nodeID, err)
				}
				// Wait for the cluster to finish removing the node before
				// returning. The caller (deploy.sh remove-node) destroys the VM
				// immediately after this function returns, so we must not exit
				// until Cohesity confirms the node is fully ejected.
				// Pass pm so the poller can re-fetch tokens (removal can take >30 min).
				if err := waitForNodeRemoval(pm, ip, nodeID); err != nil {
					return fmt.Errorf("waiting for node removal of IP %s (id=%d): %w", ip, nodeID, err)
				}
			}
		}
	}

	return resourceClusterRead(d, meta)
}

// ────────────────────────────────────────────────────────────────────────────
// Node join wait
// ────────────────────────────────────────────────────────────────────────────

// nodeJoinPollMax is how long to wait for a new node to fully join.
// iris_cli cluster add-nodes is asynchronous; the cluster runs a NodeAddition
// operation that typically completes within 10–20 minutes on 7.4.x.
const nodeJoinPollMax = 45 * 60 // 45 minutes in seconds

// waitForNodeJoin polls until:
//  1. All IPs in wantIPs appear in GET /v2/clusters/nodes, AND
//  2. GET /v2/clusters/status currentOperation is no longer "NodeAddition"
//
// Both conditions must hold simultaneously. A node appears in the node list
// while the join is still in progress (status "Inactive"), but the UI only
// shows it as "Active" once currentOperation clears. Waiting for the operation
// to finish ensures resourceClusterRead will see the node as fully joined.
func waitForNodeJoin(pm *ProviderMeta, wantIPs []string) error {
	want := make(map[string]bool, len(wantIPs))
	for _, ip := range wantIPs {
		want[ip] = true
	}

	start := time.Now()
	lastProgress := time.Time{}
	deadline := start.Add(time.Duration(nodeJoinPollMax) * time.Second)

	for time.Now().Before(deadline) {
		token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
		if err != nil {
			progress(start, &lastProgress,
				fmt.Sprintf("node join — cannot authenticate to %s (%s)", pm.NodeIP, err))
			time.Sleep(nodeJoinPoll)
			continue
		}

		// Phase 1: confirm all new IPs are present in the node list.
		nodes, err := client.GetNodes(pm.NodeIP, token, pm.AllowUnverifiedSSL)
		if err != nil {
			progress(start, &lastProgress,
				fmt.Sprintf("node join — waiting for node list (%s)", err))
			time.Sleep(nodeJoinPoll)
			continue
		}
		joined := make(map[string]bool, len(nodes))
		for _, n := range nodes {
			joined[n.IP] = true
		}
		allPresent := true
		for ip := range want {
			if !joined[ip] {
				allPresent = false
				break
			}
		}
		if !allPresent {
			progress(start, &lastProgress,
				fmt.Sprintf("waiting for nodes %v to appear in cluster node list", wantIPs))
			time.Sleep(nodeJoinPoll)
			continue
		}

		// Phase 2: use GET /v2/clusters/status to confirm the new nodes are
		// fully active. Two signals from the live API (7.4.x):
		//   • ClusterStatus.currentOperation == "None" (idle)
		//   • NodeStatusResult.activeOperation == "kNoActiveOperation" per node
		//   • NodeStatusResult.inCluster == true per node
		// All three must hold for every wanted IP before we declare success.
		status, err := client.GetClusterStatus(pm.NodeIP, token, pm.AllowUnverifiedSSL)
		if err != nil {
			progress(start, &lastProgress,
				fmt.Sprintf("node join — waiting for cluster status (%s)", err))
			time.Sleep(nodeJoinPoll)
			continue
		}

		if !client.ClusterIsIdle(status) {
			progress(start, &lastProgress,
				fmt.Sprintf("nodes %v present — cluster operation in progress: %s",
					wantIPs, status.CurrentOperation))
			time.Sleep(nodeJoinPoll)
			continue
		}

		// Build a map of ip → NodeStatusResult for the wanted nodes.
		nodeStatusByIP := make(map[string]client.NodeStatusResult, len(status.NodeStatuses))
		for _, ns := range status.NodeStatuses {
			nodeStatusByIP[ns.IP] = ns
		}

		allActive := true
		var notReady []string
		for ip := range want {
			ns, ok := nodeStatusByIP[ip]
			if !ok || !ns.InCluster || ns.ActiveOperation != "kNoActiveOperation" {
				allActive = false
				op := "absent from status"
				if ok {
					op = fmt.Sprintf("inCluster=%v activeOperation=%s", ns.InCluster, ns.ActiveOperation)
				}
				notReady = append(notReady, fmt.Sprintf("%s(%s)", ip, op))
			}
		}

		if !allActive {
			progress(start, &lastProgress,
				fmt.Sprintf("waiting for nodes to become active: %v", notReady))
			time.Sleep(nodeJoinPoll)
			continue
		}

		log.Printf("[INFO] [dataprotect] Nodes %v are active and cluster is idle (elapsed: %s)",
			wantIPs, time.Since(start).Round(time.Second))
		return nil
	}

	return fmt.Errorf("nodes %v did not fully join the cluster within %d seconds", wantIPs, nodeJoinPollMax)
}

// ────────────────────────────────────────────────────────────────────────────
// Node removal wait
// ────────────────────────────────────────────────────────────────────────────

// nodeRemovalPollMax is how long to wait for a node to be fully ejected.
// Node removal migrates data off the node first; on a lightly loaded cluster
// this typically takes 5–30 minutes, but can take longer on large datasets.
// 3 hours is a safe upper bound that avoids a premature VM destroy.
const nodeRemovalPollMax = 3 * 60 * 60 // 3 hours in seconds

// waitForNodeRemoval polls GET /v2/clusters/status until currentOperation is
// no longer "NodeRemoval", meaning the cluster has fully ejected the node and
// it is safe to destroy the underlying VM.
//
// Two signals are used in combination:
//  1. ClusterStatus.currentOperation — becomes "" (idle) when ejection is done.
//  2. GET /v2/clusters/nodes — the node disappears from the list entirely.
//
// Both must be consistent before returning. If the node is gone from the nodes
// list but currentOperation is still "NodeRemoval" we keep waiting (another
// node may still be draining). If both are clear, the VM can be destroyed.
func waitForNodeRemoval(pm *ProviderMeta, nodeIP string, nodeID int64) error {
	start := time.Now()
	lastProgress := time.Time{}
	deadline := start.Add(time.Duration(nodeRemovalPollMax) * time.Second)

	for time.Now().Before(deadline) {
		// Re-fetch token on every cycle — node removal can take longer than
		// the ~30 minute token lifetime.
		token, err := client.GetAccessToken(pm.NodeIP, pm.AdminUsername, pm.AdminPassword, pm.AdminDomain, pm.AllowUnverifiedSSL)
		if err != nil {
			progress(start, &lastProgress,
				fmt.Sprintf("node %s removal — cannot authenticate to %s (%s)", nodeIP, pm.NodeIP, err))
			time.Sleep(nodeRemovalPoll)
			continue
		}

		status, err := client.GetClusterStatus(pm.NodeIP, token, pm.AllowUnverifiedSSL)
		if err != nil {
			progress(start, &lastProgress,
				fmt.Sprintf("node %s removal — waiting for cluster status (%s)", nodeIP, err))
			time.Sleep(nodeRemovalPoll)
			continue
		}

		currentOp := ""
		if status != nil {
			currentOp = status.CurrentOperation
		}

		// Check whether the target node still appears in the cluster node list.
		// If GetNodes fails, we fall back to currentOperation alone — the node
		// list check is a belt-and-suspenders guard; currentOperation clearing
		// is the authoritative signal that the cluster finished the ejection.
		nodes, nodesErr := client.GetNodes(pm.NodeIP, token, pm.AllowUnverifiedSSL)
		nodePresent := true // assume present until we can confirm otherwise
		if nodesErr == nil {
			nodePresent = false
			for _, n := range nodes {
				if n.ID == nodeID {
					nodePresent = true
					break
				}
			}
		}

		// Progress message every progressInterval.
		opLabel := currentOp
		if opLabel == "" || opLabel == "None" {
			opLabel = "idle"
		}
		if nodePresent {
			progress(start, &lastProgress,
				fmt.Sprintf("node %s (id=%d) — removal in progress (cluster operation: %q)",
					nodeIP, nodeID, opLabel))
		} else if currentOp == "NodeRemoval" {
			progress(start, &lastProgress,
				fmt.Sprintf("node %s ejected from node list — cluster operation still %q",
					nodeIP, currentOp))
		}

		// Exit conditions — ClusterIsIdle handles both "" and "None" (7.4.x).
		//   1. Cluster is idle AND node is gone from node list → definitive completion.
		//   2. Cluster is idle AND node list unavailable (GetNodes error) → log a
		//      warning and keep waiting; do not short-circuit on a transient API error.
		if client.ClusterIsIdle(status) && !nodePresent && nodesErr == nil {
			log.Printf("[INFO] [dataprotect] Node %s (id=%d) fully ejected from cluster — safe to destroy VM",
				nodeIP, nodeID)
			return nil
		}

		time.Sleep(nodeRemovalPoll)
	}

	return fmt.Errorf(
		"node %s (id=%d) was not fully removed within %d seconds — "+
			"check the Cohesity UI (Cluster → Nodes) for removal status. "+
			"The VM has NOT been destroyed.",
		nodeIP, nodeID, nodeRemovalPollMax)
}

// ────────────────────────────────────────────────────────────────────────────
// Delete
// ────────────────────────────────────────────────────────────────────────────

func resourceClusterDelete(d *schema.ResourceData, meta interface{}) error {
	// Cohesity clusters cannot be safely destroyed via API in a supported way.
	// This removes the resource from Terraform state only.
	// To fully decommission: destroy VMs via vm_deploy after this.
	d.SetId("")
	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Helpers
// ────────────────────────────────────────────────────────────────────────────

func schemaListToStrings(d *schema.ResourceData, key string) []string {
	raw := d.Get(key).([]interface{})
	result := make([]string, len(raw))
	for i, v := range raw {
		result[i] = v.(string)
	}
	return result
}

func toStringSet(items []interface{}) map[string]bool {
	s := make(map[string]bool, len(items))
	for _, v := range items {
		s[v.(string)] = true
	}
	return s
}

func splitComma(s string) []string {
	if s == "" {
		return nil
	}
	parts := strings.Split(s, ",")
	result := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			result = append(result, trimmed)
		}
	}
	return result
}

// subnetAddress computes the network base address from an IPv4 address and mask.
// e.g. subnetAddress("10.33.3.30", "255.255.255.0") → ("10.33.3.0", nil)
//
// Uses net.ParseIP for correct, validated parsing so that invalid inputs (bad
// octets, hostnames, IPv6 addresses) return an error rather than a silently
// wrong subnet (M-5).
func subnetAddress(ip, mask string) (string, error) {
	parsedIP := net.ParseIP(ip)
	if parsedIP == nil {
		return "", fmt.Errorf("invalid node IP %q: not a valid IP address", ip)
	}
	parsedIP = parsedIP.To4()
	if parsedIP == nil {
		return "", fmt.Errorf("invalid node IP %q: not an IPv4 address", ip)
	}

	parsedMask := net.ParseIP(mask)
	if parsedMask == nil {
		return "", fmt.Errorf("invalid subnet_mask %q: not a valid IP address", mask)
	}
	parsedMask = parsedMask.To4()
	if parsedMask == nil {
		return "", fmt.Errorf("invalid subnet_mask %q: not an IPv4 address", mask)
	}

	network := make(net.IP, 4)
	for i := 0; i < 4; i++ {
		network[i] = parsedIP[i] & parsedMask[i]
	}
	return network.String(), nil
}
