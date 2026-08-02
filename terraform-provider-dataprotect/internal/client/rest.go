package client

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// restClient is a thin HTTP client for the Cohesity v2 REST API.
type restClient struct {
	httpClient *http.Client
	baseURL    string
}

func newRestClient(host string, insecureSkipVerify bool) *restClient {
	return newRestClientWithTimeout(host, 30*time.Second, insecureSkipVerify)
}

// newRestClientWithTimeout creates a restClient with a custom HTTP timeout.
// Use for calls that are known to block server-side (e.g. POST /v2/clusters).
// insecureSkipVerify mirrors the provider-level allow_unverified_ssl setting;
// pass false in production, true only for self-signed cert lab environments.
func newRestClientWithTimeout(host string, timeout time.Duration, insecureSkipVerify bool) *restClient {
	transport := &http.Transport{
		TLSClientConfig: &tls.Config{InsecureSkipVerify: insecureSkipVerify}, //nolint:gosec — value is provider-controlled
	}
	return &restClient{
		httpClient: &http.Client{
			Transport: transport,
			Timeout:   timeout,
		},
		baseURL: fmt.Sprintf("https://%s/v2", host),
	}
}

// ────────────────────────────────────────────────────────────────────────────
// Auth
// ────────────────────────────────────────────────────────────────────────────

// AccessTokenRequest maps to CreateAccessTokenRequestParams in the OpenAPI spec.
type AccessTokenRequest struct {
	Username string `json:"username"`
	Password string `json:"password"`
	Domain   string `json:"domain"`
}

// AccessTokenResponse maps to AccessTokenResponse in the OpenAPI spec.
type AccessTokenResponse struct {
	AccessToken string `json:"accessToken"`
	TokenType   string `json:"tokenType"`
}

// APIAuthError is returned when authentication is permanently blocked —
// either the password has expired (KValidationError) or credentials are wrong.
// The caller should surface this immediately rather than retrying.
type APIAuthError struct {
	Message string
}

func (e *APIAuthError) Error() string { return e.Message }

// IsAuthError returns true when err is (or wraps) an *APIAuthError.
func IsAuthError(err error) bool {
	var ae *APIAuthError
	return errors.As(err, &ae)
}

// GetAccessToken calls POST /v2/access-tokens and returns a bearer token string
// ready to be set as the Authorization header value.
//
// Returns *APIAuthError for permanent auth failures (expired password, wrong
// credentials) — callers must not retry these.
func GetAccessToken(host, username, password, domain string, insecureSkipVerify bool) (string, error) {
	rc := newRestClient(host, insecureSkipVerify)
	reqBody := AccessTokenRequest{
		Username: username,
		Password: password,
		Domain:   domain,
	}
	var resp AccessTokenResponse
	if err := rc.doJSON(http.MethodPost, "/access-tokens", nil, reqBody, &resp); err != nil {
		// Cohesity returns 400/401/403 for auth failures. Inspect the body to
		// distinguish a permanent auth problem from a transient connection error.
		var apiErr *APIError
		if errors.As(err, &apiErr) {
			body := apiErr.Body
			if strings.Contains(body, "password has expired") ||
				strings.Contains(body, "Authentication failed") ||
				strings.Contains(body, "KValidationError") ||
				strings.Contains(body, "KAuthenticationError") {
				return "", &APIAuthError{
					Message: fmt.Sprintf("authentication failed on %s — %s\n"+
						"  If the password has expired, change it in the Cohesity UI:\n"+
						"  https://%s  →  Admin → Users → admin → Change Password\n"+
						"  Then update TF_VAR_admin_password and re-run.",
						host, body, host),
				}
			}
		}
		return "", fmt.Errorf("get access token: %w", err)
	}
	tokenType := resp.TokenType
	if tokenType == "" {
		tokenType = "Bearer"
	}
	return tokenType + " " + resp.AccessToken, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Cluster structs (subset of the Cluster OpenAPI definition)
// ────────────────────────────────────────────────────────────────────────────

// NetworkConfig holds network configuration fields nested under Cluster.
type NetworkConfig struct {
	VipHostName          string   `json:"vipHostName,omitempty"`
	VipList              []string `json:"vips,omitempty"`
	DNSServerIPs         []string `json:"dnsServerIps,omitempty"`
	DomainNames          []string `json:"domainNames,omitempty"`
	SubnetGateway        string   `json:"gateway,omitempty"`
	SubnetMask           string   `json:"subnetMask,omitempty"`
}

// AppsSubnet maps to SubnetDefinition in the OpenAPI spec.
type AppsSubnet struct {
	IP          string `json:"ip,omitempty"`
	NetmaskBits int32  `json:"netmaskBits,omitempty"`
	SubnetIP    string `json:"subnetIp,omitempty"`
	Description string `json:"description,omitempty"`
}

// Cluster maps to the Cluster definition in the OpenAPI spec.
// Only the fields needed by the provider are included.
//
// NOTE: The v2 API returns DNS server IPs in TWO places depending on cluster type:
//   - Clustered VE: inside networkConfig.dnsServerIps
//   - ROBO single-node VE: at the top-level dnsServerIps field only
// DomainNames similarly may appear at top-level AND inside networkConfig.
// Both are mapped here; callers should prefer top-level and fall back to NetworkConfig.
type Cluster struct {
	ID               int64          `json:"id,omitempty"`
	Name             string         `json:"name,omitempty"`
	NodeCount        int32          `json:"nodeCount,omitempty"`
	DNSServerIPs     []string       `json:"dnsServerIps,omitempty"`   // top-level (ROBO + clustered)
	DomainNames      []string       `json:"domainNames,omitempty"`    // top-level (ROBO + clustered)
	NtpServers       []string       `json:"ntpServers,omitempty"`
	CurrentOperation string         `json:"currentOperation,omitempty"`
	NetworkConfig    *NetworkConfig  `json:"networkConfig,omitempty"`
	AppsSubnet       *AppsSubnet    `json:"appsSubnet,omitempty"`
	SoftwareVersion  string         `json:"clusterSoftwareVersion,omitempty"`
}

// GetCluster calls GET /v2/clusters and returns the cluster configuration.
// Returns (nil, nil) when no cluster exists yet. This covers two cases:
//   - HTTP 404: standard "not found"
//   - HTTP 403 with "not part of a Cluster": an unclustered Cohesity node
//     returns 403 + KPrivilegeError before any cluster has been formed;
//     this is semantically identical to "no cluster" for callers.
func GetCluster(host, token string, insecureSkipVerify bool) (*Cluster, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var cluster Cluster
	err := rc.doJSON(http.MethodGet, "/clusters", &token, nil, &cluster)
	if isNotFound(err) || isNotClustered(err) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("get cluster: %w", err)
	}
	return &cluster, nil
}

// UpdateCluster calls PUT /v2/clusters and returns the updated cluster.
func UpdateCluster(host, token string, update Cluster, insecureSkipVerify bool) (*Cluster, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var result Cluster
	if err := rc.doJSON(http.MethodPut, "/clusters", &token, update, &result); err != nil {
		return nil, fmt.Errorf("update cluster: %w", err)
	}
	return &result, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Cluster status / state (for post-create polling)
// ────────────────────────────────────────────────────────────────────────────

// NodeStatusResult is a per-node entry in ClusterStatus.nodeStatuses.
// NodeStatusResult maps to NodeStatusResult in the OpenAPI spec.
// activeOperation values observed on 7.4.x:
//   "kNoActiveOperation" — node is idle / fully active
//   "kExpandCluster"     — NodeAddition in progress on this node
//   "kRemoveNode"        — removal in progress
type NodeStatusResult struct {
	ID              int64  `json:"id,omitempty"`
	IP              string `json:"ip,omitempty"`
	InCluster       bool   `json:"inCluster,omitempty"`
	ActiveOperation string `json:"activeOperation,omitempty"`
	Message         string `json:"message,omitempty"`
}

// ClusterStatus maps to ClusterStatus in the OpenAPI spec.
// currentOperation values observed on 7.4.x:
//   "None"          — cluster is idle (no operation in progress)
//   ""              — also idle (omitempty field absent in some responses)
//   "NodeAddition"  — expanding cluster with new node(s)
//   "NodeRemoval"   — ejecting a node
type ClusterStatus struct {
	ClusterID        int64              `json:"clusterId,omitempty"`
	Name             string             `json:"name,omitempty"`
	CurrentOperation string             `json:"currentOperation,omitempty"`
	SoftwareVersion  string             `json:"softwareVersion,omitempty"`
	NodeStatuses     []NodeStatusResult `json:"nodeStatuses,omitempty"`
}

// ClusterIsIdle returns true when the cluster has no active operation.
// The API returns "None" (not "") when idle on 7.4.x.
func ClusterIsIdle(s *ClusterStatus) bool {
	if s == nil {
		return false
	}
	op := s.CurrentOperation
	return op == "" || op == "None"
}

// GetClusterStatus calls GET /v2/clusters/status.
// Returns (nil, nil) when the cluster does not yet exist (HTTP 404).
func GetClusterStatus(host, token string, insecureSkipVerify bool) (*ClusterStatus, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var status ClusterStatus
	err := rc.doJSON(http.MethodGet, "/clusters/status", &token, nil, &status)
	if isNotFound(err) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("get cluster status: %w", err)
	}
	return &status, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Nodes (for building node_ip_map)
// ────────────────────────────────────────────────────────────────────────────

// Node maps to the Node definition in the OpenAPI spec.
type Node struct {
	ID int64  `json:"id,omitempty"`
	IP string `json:"ip,omitempty"`
}

// GetNodes calls GET /v2/clusters/nodes and returns the list of cluster nodes.
func GetNodes(host, token string, insecureSkipVerify bool) ([]Node, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var nodes []Node
	if err := rc.doJSON(http.MethodGet, "/clusters/nodes", &token, nil, &nodes); err != nil {
		return nil, fmt.Errorf("get nodes: %w", err)
	}
	return nodes, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Free nodes (discover node IDs before cluster create)
// ────────────────────────────────────────────────────────────────────────────

// FreeNodeInformation maps to the FreeNodeInformation definition in the OpenAPI
// spec. The spec comment notes that the legacy "ip" field returns IPs as a
// comma-separated string (incorrect); use the "ips" array and
// "primaryIPv4Address" instead.
type FreeNodeInformation struct {
	ID                int64    `json:"id,omitempty"`
	IPs               []string `json:"ips,omitempty"`
	PrimaryIPv4Address string  `json:"primaryIPv4Address,omitempty"`
}

// FreeNode is the normalised representation used by the provider after
// resolving the node's primary IPv4 address from FreeNodeInformation.
type FreeNode struct {
	ID int64
	IP string
}

// FreeNodesResponse maps to the FreeNodes definition in the OpenAPI spec.
// The response wrapper key is "nodes" (not "freeNodes").
type FreeNodesResponse struct {
	Nodes []FreeNodeInformation `json:"nodes,omitempty"`
}

// GetFreeNodes calls GET /v2/clusters/nodes/free with NO query filter and
// returns all free nodes visible on the network.
//
// The ?ips= filter is intentionally omitted: live testing showed that the API
// excludes the node being queried (connectedTo:true) from filtered responses,
// causing that node to never appear free even though it is. Fetching all nodes
// and matching client-side is both simpler and correct.
//
// The node's primary IPv4 address is resolved from PrimaryIPv4Address first,
// then ips[0] as a fallback (the legacy "ip" string field is deprecated).
func GetFreeNodes(host, token string, insecureSkipVerify bool) ([]FreeNode, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var resp FreeNodesResponse
	if err := rc.doJSON(http.MethodGet, "/clusters/nodes/free", &token, nil, &resp); err != nil {
		return nil, fmt.Errorf("get free nodes: %w", err)
	}

	result := make([]FreeNode, 0, len(resp.Nodes))
	for _, n := range resp.Nodes {
		ip := n.PrimaryIPv4Address
		if ip == "" && len(n.IPs) > 0 {
			ip = n.IPs[0]
		}
		if ip != "" && n.ID != 0 {
			result = append(result, FreeNode{ID: n.ID, IP: ip})
		}
	}
	return result, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Cluster create via REST
// ────────────────────────────────────────────────────────────────────────────

// NodeConfigParams maps to NodeConfigParams in the OpenAPI spec.
// Used in v2 ClusterCreateVirtualParams.nodeConfigs (multi-node clusters only).
// NOTE: IPMIIp is intentionally absent — the /v2/clusters nodeConfigs spec does
// not include it and strict deserialisers would reject unknown fields. For ROBO
// nodes use RoboNodeParam which carries ipmiIp as required by the v1 endpoint.
type NodeConfigParams struct {
	ID int64  `json:"id"`
	IP string `json:"ip"`
}

// ────────────────────────────────────────────────────────────────────────────
// ROBO (single-node Virtual Edition) cluster create — v1 internal API
//
// The ROBO OVA exposes POST /irisservices/api/v1/nexus/cluster/virtual_robo_create
// with a flat JSON schema (not the v2 nested networkConfig wrapper).
// Payload confirmed by intercepting the official UI wizard (DevTools) on 7.4.x:
//
//   {
//     "clusterName":              "defender-cluster",
//     "ntpServers":               ["pool.ntp.org"],
//     "dnsServers":               ["10.33.3.10"],
//     "domainNames":              ["oslo.forum.ibm.com"],
//     "clusterGateway":           "10.33.3.1",
//     "clusterSubnetCidrLen":     "255.255.255.0",   // dotted-decimal mask (NOT bits)
//     "enableSoftwareEncryption": true,
//     "enableHardwareEncryption": false,
//     "rotationalPolicy":         90,                // DEK rotation days
//     "nodes":                    [{"id":…,"ip":"10.33.3.30","ipmiIp":""}],
//     "clusterDomain":            "oslo.forum.ibm.com",
//     "nodeIp":                   "10.33.3.30",      // also required as top-level
//     "hostname":                 "defender-cluster.oslo.forum.ibm.com",
//     "appsSubnet":               "192.168.0.0",
//     "appsSubnetMask":           "255.255.0.0",
//     "vips":                     [],
//     "enableFipsMode":           true,
//     "ipPreference":             1                  // 1 = IPv4
//   }
//
// The v2 wrapper (POST /v2/clusters) routes ROBO requests to this same
// endpoint internally, but translates the schema in a way that leaves the
// node's connectedTo flag unresolved (always false), causing the
// "Required Number of Nodes not present" error regardless of payload.
// Calling the v1 endpoint directly bypasses this translation layer.
// ────────────────────────────────────────────────────────────────────────────

// RoboNodeParam is the node entry for the ROBO v1 create payload.
type RoboNodeParam struct {
	ID     int64  `json:"id"`
	IP     string `json:"ip"`
	IPMIIp string `json:"ipmiIp"`
}

// RoboCreateRequest is the flat payload for POST
// /irisservices/api/v1/nexus/cluster/virtual_robo_create.
// Field names and types confirmed from live UI capture on 7.4.x.
type RoboCreateRequest struct {
	ClusterName             string          `json:"clusterName"`
	NTPServers              []string        `json:"ntpServers"`
	DNSServers              []string        `json:"dnsServers"`
	DomainNames             []string        `json:"domainNames"`
	ClusterGateway          string          `json:"clusterGateway"`
	ClusterSubnetCidrLen    string          `json:"clusterSubnetCidrLen"` // dotted-decimal mask
	EnableSoftwareEncryption bool           `json:"enableSoftwareEncryption"`
	EnableHardwareEncryption bool           `json:"enableHardwareEncryption"`
	RotationalPolicy        int64           `json:"rotationalPolicy"`     // DEK rotation days
	Nodes                   []RoboNodeParam `json:"nodes"`
	ClusterDomain           string          `json:"clusterDomain"`
	NodeIP                  string          `json:"nodeIp"`
	Hostname                string          `json:"hostname"`
	AppsSubnet              string          `json:"appsSubnet"`
	AppsSubnetMask          string          `json:"appsSubnetMask"`
	VIPs                    []string        `json:"vips"`
	EnableFIPSMode          bool            `json:"enableFipsMode"`
	IPPreference            int             `json:"ipPreference"` // 1 = IPv4
}

// RoboCreateResponse is what virtual_robo_create returns on success.
// The endpoint returns HTTP 200 with an empty body or a minimal JSON object —
// the cluster ID must be fetched via GET /v2/clusters after polling completes.
type RoboCreateResponse struct {
	Message string `json:"message,omitempty"`
}

// CreateRoboCluster calls POST /irisservices/api/v1/nexus/cluster/virtual_robo_create.
// This is a blocking call — the server returns only after the cluster bringup
// is initiated (typically within a few seconds). The actual formation takes
// several minutes; poll GET /v2/clusters/status for completion.
func CreateRoboCluster(host, token string, req RoboCreateRequest, insecureSkipVerify bool) error {
	rc := newRestClientWithTimeout(host, 10*time.Minute, insecureSkipVerify)
	var result RoboCreateResponse
	// The v1 endpoint URL is not under /v2 — build manually.
	url := fmt.Sprintf("https://%s/irisservices/api/v1/nexus/cluster/virtual_robo_create", host)
	data, err := json.Marshal(req)
	if err != nil {
		return fmt.Errorf("marshal robo create request: %w", err)
	}
	httpReq, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(data))
	if err != nil {
		return fmt.Errorf("create robo http request: %w", err)
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "application/json")
	if token != "" {
		httpReq.Header.Set("Authorization", token)
	}
	resp, err := rc.httpClient.Do(httpReq)
	if err != nil {
		return fmt.Errorf("robo create POST: %w", err)
	}
	defer resp.Body.Close()
	respBody, _ := io.ReadAll(resp.Body)
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return &APIError{StatusCode: resp.StatusCode, Body: string(respBody)}
	}
	if len(respBody) > 0 {
		_ = json.Unmarshal(respBody, &result) // best-effort — empty body is fine
	}
	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Multi-node (Clustered Virtual Edition) cluster create — v2 API
// ────────────────────────────────────────────────────────────────────────────

// ClusterManualNetworkConfig maps to ClusterManualNetworkConfig.
type ClusterManualNetworkConfig struct {
	Gateway    string   `json:"gateway"`
	SubnetIP   string   `json:"subnetIp"`
	SubnetMask string   `json:"subnetMask"`
	DNSServers []string `json:"dnsServers"`
}

// ClusterCreateNetworkConfig maps to ClusterCreateNetworkConfig.
type ClusterCreateNetworkConfig struct {
	UseDHCP             bool                        `json:"useDhcp"`
	NTPServers          []string                    `json:"ntpServers"`
	DomainNames         []string                    `json:"domainNames"`
	VIPHostName         string                      `json:"vipHostName,omitempty"`
	VIPs                []string                    `json:"vips,omitempty"`
	ManualNetworkConfig *ClusterManualNetworkConfig `json:"manualNetworkConfig,omitempty"`
}

// EncryptionConfigurationParams maps to EncryptionConfigurationParams.
type EncryptionConfigurationParams struct {
	EnableSoftwareEncryption bool  `json:"enableSoftwareEncryption,omitempty"`
	RotationPeriodDays       int64 `json:"rotationPeriodDays,omitempty"`
}

// ClusterCreateVirtualParams maps to ClusterCreateVirtualParams.
type ClusterCreateVirtualParams struct {
	NodeConfigs []NodeConfigParams `json:"nodeConfigs,omitempty"`
	AppsSubnetIP           string                         `json:"appsSubnetIp,omitempty"`
	AppsSubnetMask         string                         `json:"appsSubnetMask,omitempty"`
	// MetadataFaultTolerance uses a pointer so that an explicit value of 0
	// (single-node tolerance) is serialised as "metadataFaultTolerance":0 rather
	// than being silently omitted by Go's omitempty zero-value rule (I-3).
	MetadataFaultTolerance *int32                         `json:"metadataFaultTolerance,omitempty"`
	EncryptionConfig       *EncryptionConfigurationParams `json:"encryptionConfig,omitempty"`
	TrustDomain            string                         `json:"trustDomain,omitempty"`
}

// CreateClusterRequest maps to CreateClusterParams.
//
// enableEncryption is always serialised as true regardless of the schema value.
// Live testing on 7.4.x confirmed the server rejects false with:
//   "enableEncryption in body is required"
// The field default in the spec is true and the server enforces it.
// Encryption key strength is controlled separately via virtualClusterParams.encryptionConfig.
type CreateClusterRequest struct {
	Name                 string                      `json:"name"`
	Type                 string                      `json:"type"` // "Virtual"
	EnableEncryption     bool                        `json:"enableEncryption"`
	NetworkConfig        ClusterCreateNetworkConfig  `json:"networkConfig"`
	VirtualClusterParams *ClusterCreateVirtualParams `json:"virtualClusterParams,omitempty"`
}

// CreateClusterResponse maps to DeployClusterResult (extends Cluster).
type CreateClusterResponse struct {
	ID           int64  `json:"id,omitempty"`
	Name         string `json:"name,omitempty"`
	HealthyNodes []struct {
		ID int64  `json:"id,omitempty"`
		IP string `json:"ip,omitempty"`
	} `json:"healthyNodes,omitempty"`
	UnhealthyNodes []struct {
		ID      int64  `json:"id,omitempty"`
		IP      string `json:"ip,omitempty"`
		Message string `json:"message,omitempty"`
	} `json:"unhealthyNodes,omitempty"`
	Message string `json:"message,omitempty"`
}

// CreateCluster calls POST /v2/clusters with type=Virtual and returns the
// deploy result. Used for multi-node (Clustered Virtual Edition) clusters.
// For single-node ROBO clusters use CreateRoboCluster instead.
func CreateCluster(host, token string, req CreateClusterRequest, insecureSkipVerify bool) (*CreateClusterResponse, error) {
	// POST /v2/clusters blocks until the cluster is fully initialised — this can
	// take several minutes on first bringup.  Use a 10-minute timeout instead of
	// the default 30-second polling timeout so the call is not cut prematurely.
	rc := newRestClientWithTimeout(host, 10*time.Minute, insecureSkipVerify)
	var result CreateClusterResponse
	if err := rc.doJSON(http.MethodPost, "/clusters", &token, req, &result); err != nil {
		return nil, fmt.Errorf("create cluster: %w", err)
	}
	return &result, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Linux password management
// ────────────────────────────────────────────────────────────────────────────

// UpdateLinuxPasswordRequest maps to UpdateLinuxPasswordRequest in the OpenAPI spec.
// PUT /v2/users/linux-password
//
// Set verifyPassword=true to validate the current password without changing it.
// Set newPassword to change the password (requires currentPassword for self-service).
// Requires CLUSTER_MODIFY privilege.
type UpdateLinuxPasswordRequest struct {
	Username        string `json:"username"`
	CurrentPassword string `json:"currentPassword,omitempty"`
	NewPassword     string `json:"newPassword,omitempty"`
	VerifyPassword  bool   `json:"verifyPassword,omitempty"`
}

// UpdateLinuxPassword calls PUT /v2/users/linux-password.
// Use this after cluster creation to rotate the admin/support passwords before
// Cohesity's forced-password-change flag blocks all subsequent API calls.
func UpdateLinuxPassword(host, token string, req UpdateLinuxPasswordRequest, insecureSkipVerify bool) error {
	rc := newRestClient(host, insecureSkipVerify)
	var resp struct {
		Message string `json:"message"`
	}
	if err := rc.doJSON(http.MethodPut, "/users/linux-password", &token, req, &resp); err != nil {
		return fmt.Errorf("update linux password for %q: %w", req.Username, err)
	}
	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Node removal
// ────────────────────────────────────────────────────────────────────────────

// NodeRemovalParams maps to NodeRemovalParams in the OpenAPI spec.
type NodeRemovalParams struct {
	Cancel          bool `json:"cancel"`
	IsOffline       bool `json:"isOffline,omitempty"`
	IsValidateOnly  bool `json:"isValidateOnly,omitempty"`
}

// PreCheckValidation maps to PreCheckValidation in the OpenAPI spec.
// Returned inside RemoveNodeResponse.ValidationChecks when IsValidateOnly=true.
type PreCheckValidation struct {
	Validation string `json:"validation,omitempty"`
	IsPassed   bool   `json:"isPassed"`
	Message    string `json:"message,omitempty"`
}

// RemoveNodeResponse maps to RemoveNode in the OpenAPI spec.
type RemoveNodeResponse struct {
	ID               int64                `json:"id,omitempty"`
	MarkedForRemoval bool                 `json:"markedForRemoval,omitempty"`
	ValidationChecks []PreCheckValidation `json:"validationChecks,omitempty"`
}

// MarkNodeRemoval calls POST /v2/nodes/{id}/remove.
// Set cancel=false to initiate removal, cancel=true to cancel an in-progress removal.
func MarkNodeRemoval(host, token string, nodeID int64, cancel bool, insecureSkipVerify bool) (*RemoveNodeResponse, error) {
	rc := newRestClient(host, insecureSkipVerify)
	path := fmt.Sprintf("/nodes/%d/remove", nodeID)
	params := NodeRemovalParams{Cancel: cancel}
	var result RemoveNodeResponse
	if err := rc.doJSON(http.MethodPost, path, &token, params, &result); err != nil {
		return nil, fmt.Errorf("mark node removal (id=%d, cancel=%v): %w", nodeID, cancel, err)
	}
	return &result, nil
}

// RunNodeRemovalPreCheck calls POST /v2/nodes/{id}/remove with isValidateOnly=true.
// It returns a non-nil error if any pre-check validation fails, with a human-readable
// summary of every failing check. Returns nil when all checks pass.
func RunNodeRemovalPreCheck(host, token string, nodeID int64, insecureSkipVerify bool) error {
	rc := newRestClient(host, insecureSkipVerify)
	path := fmt.Sprintf("/nodes/%d/remove", nodeID)
	params := NodeRemovalParams{IsValidateOnly: true}
	var result RemoveNodeResponse
	if err := rc.doJSON(http.MethodPost, path, &token, params, &result); err != nil {
		return fmt.Errorf("node removal pre-check (id=%d): %w", nodeID, err)
	}

	var failures []string
	for _, v := range result.ValidationChecks {
		if !v.IsPassed {
			msg := v.Validation
			if v.Message != "" {
				msg += ": " + v.Message
			}
			failures = append(failures, "  ✗ "+msg)
		}
	}
	if len(failures) > 0 {
		return fmt.Errorf("node removal pre-checks failed for node id=%d:\n%s",
			nodeID, strings.Join(failures, "\n"))
	}
	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// HTTP helper
// ────────────────────────────────────────────────────────────────────────────

// APIError represents a non-2xx HTTP response from the Cohesity API.
type APIError struct {
	StatusCode int
	Body       string
}

func (e *APIError) Error() string {
	return fmt.Sprintf("cohesity API error %d: %s", e.StatusCode, e.Body)
}

// isNotFound returns true when err is an *APIError with status 404.
func isNotFound(err error) bool {
	if err == nil {
		return false
	}
	if apiErr, ok := err.(*APIError); ok {
		return apiErr.StatusCode == http.StatusNotFound
	}
	return false
}

// isNotClustered returns true when err is the 403 KPrivilegeError that
// Cohesity returns from GET /v2/clusters on a node that has not yet been
// added to a cluster. This is "no cluster" for callers — not a real auth
// failure that should abort the operation.
func isNotClustered(err error) bool {
	if err == nil {
		return false
	}
	if apiErr, ok := err.(*APIError); ok {
		return apiErr.StatusCode == http.StatusForbidden &&
			strings.Contains(apiErr.Body, "not part of a Cluster")
	}
	return false
}

// doJSON performs an HTTP request with optional JSON body and decodes the
// response into out. token may be nil for unauthenticated endpoints.
func (rc *restClient) doJSON(method, path string, token *string, body, out interface{}) error {
	var reqBody io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return fmt.Errorf("marshal request: %w", err)
		}
		reqBody = bytes.NewReader(data)
	}

	url := rc.baseURL + path
	req, err := http.NewRequest(method, url, reqBody)
	if err != nil {
		return fmt.Errorf("create request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != nil && *token != "" {
		req.Header.Set("Authorization", *token)
	}

	resp, err := rc.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("http %s %s: %w", method, url, err)
	}
	defer resp.Body.Close()

	respBody, _ := io.ReadAll(resp.Body)

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return &APIError{StatusCode: resp.StatusCode, Body: string(respBody)}
	}

	if out != nil && len(respBody) > 0 {
		if err := json.Unmarshal(respBody, out); err != nil {
			return fmt.Errorf("decode response: %w", err)
		}
	}
	return nil
}
