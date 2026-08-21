package client

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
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
// Pre-cluster networking — interface discovery
// ────────────────────────────────────────────────────────────────────────────

// NetworkInterfaceInfo is a minimal representation of a network interface as
// returned by GET /v2/network-interfaces → ClusterInterfaces → NodeInterfaces.
// NodeID is populated by GetNetworkInterfaces from the outer node wrapper so
// callers can do per-node MAC lookups without a separate node-ID parameter.
type NetworkInterfaceInfo struct {
	Name       string `json:"name"`
	MACAddress string `json:"macAddress"`
	Type       string `json:"type"` // Physical, Bond, Bridge, Group, Vlan, …
	IsUp       bool   `json:"isUp"`
	// NodeID is not a JSON field — populated by GetNetworkInterfaces from the
	// containing NodeInterfacesResponse.ID.
	NodeID int64 `json:"-"`
}

// NodeInterfacesResponse mirrors the NodeInterfaces definition in the API spec.
type NodeInterfacesResponse struct {
	ID         int64                  `json:"id,omitempty"`
	IP         string                 `json:"ip,omitempty"`
	Interfaces []NetworkInterfaceInfo `json:"interfaces,omitempty"`
}

// ClusterInterfacesResponse mirrors ClusterInterfaces from the API spec.
// When called against a free node the nodes array contains exactly one entry.
// When called against a formed cluster it contains all nodes.
type ClusterInterfacesResponse struct {
	Nodes []NodeInterfacesResponse `json:"nodes,omitempty"`
}

// GetNetworkInterfaces calls GET /v2/network-interfaces.
//
// When nodeID > 0, the ?nodeId= filter is added and only that node's interfaces
// are returned. When nodeID == 0, no filter is applied and all cluster nodes'
// interfaces are returned (used for cluster-wide MAC validation).
//
// Each returned NetworkInterfaceInfo has its NodeID field populated from the
// enclosing node record so callers can distinguish interfaces across nodes.
func GetNetworkInterfaces(host string, nodeID int64, token string, insecureSkipVerify bool) ([]NetworkInterfaceInfo, error) {
	rc := newRestClient(host, insecureSkipVerify)
	path := "/network-interfaces"
	if nodeID > 0 {
		path = fmt.Sprintf("/network-interfaces?nodeId=%d", nodeID)
	}
	var resp ClusterInterfacesResponse
	if err := rc.doJSON(http.MethodGet, path, &token, nil, &resp); err != nil {
		return nil, fmt.Errorf("GET /v2/network-interfaces: %w", err)
	}
	// Flatten all nodes into a single slice, stamping NodeID onto each interface.
	var all []NetworkInterfaceInfo
	for _, n := range resp.Nodes {
		for _, iface := range n.Interfaces {
			iface.NodeID = n.ID
			all = append(all, iface)
		}
	}
	return all, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Pre-cluster networking — bond creation
// ────────────────────────────────────────────────────────────────────────────

// CreateBondParams maps to CreateBondParams in the OpenAPI spec.
// POST /v2/network/bonds is only valid on a node that is NOT yet part of a cluster.
type CreateBondParams struct {
	Name   string   `json:"name"`
	Slaves []string `json:"slaves"`
}

// CreateBond calls POST /v2/network/bonds on the target host.
// Only valid on free (pre-cluster) nodes.
func CreateBond(host, token string, params CreateBondParams, insecureSkipVerify bool) (*CreateBondParams, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var result CreateBondParams
	if err := rc.doJSON(http.MethodPost, "/network/bonds", &token, params, &result); err != nil {
		return nil, fmt.Errorf("POST /v2/network/bonds: %w", err)
	}
	return &result, nil
}

// ────────────────────────────────────────────────────────────────────────────
// Pre-cluster networking — interface groups
// ────────────────────────────────────────────────────────────────────────────

// NodeInterfaceParams maps to NodeInterfaceParams in the OpenAPI spec.
// Used inside InterfaceGroupParams to specify which interface on which node
// should be assigned to the group.
type NodeInterfaceParams struct {
	NodeID        int64  `json:"nodeId"`
	InterfaceName string `json:"interfaceName,omitempty"`
}

// BondInterfaceNetworkParams maps to BondInterfaceNetworkParams in the OpenAPI spec.
// Controls the bonding mode for an interface group whose type is "Bond".
type BondInterfaceNetworkParams struct {
	BondingMode string `json:"bondingMode,omitempty"` // "ActiveBackup" | "802_3ad"
}

// InterfaceGroupNetworkParams maps to InterfaceGroupNetworkParams in the OpenAPI spec.
// Carries optional MTU and bond-mode settings for an interface group.
type InterfaceGroupNetworkParams struct {
	MTU                 *int32                      `json:"mtu,omitempty"`
	BondInterfaceParams *BondInterfaceNetworkParams `json:"bondInterfaceParams,omitempty"`
}

// InterfaceGroupParams maps to InterfaceGroupParams in the OpenAPI spec.
// Used as the body for POST /v2/network/interface-groups and
// PUT /v2/network/interface-groups/{name}.
type InterfaceGroupParams struct {
	Name                string                       `json:"name"`
	Type                string                       `json:"type"` // "Bond" | "Loopback"
	NodeInterfaceParams []NodeInterfaceParams        `json:"nodeInterfaceParams"`
	NetworkParams       *InterfaceGroupNetworkParams `json:"networkParams,omitempty"`
}

// InterfaceGroup extends InterfaceGroupParams with the server-assigned ID.
// Returned by POST and GET responses.
type InterfaceGroup struct {
	InterfaceGroupParams
	ID int32 `json:"id,omitempty"`
}

// InterfaceGroupsResponse maps to InterfaceGroups in the OpenAPI spec.
type InterfaceGroupsResponse struct {
	InterfaceGroups []InterfaceGroup `json:"interfaceGroups,omitempty"`
}

// GetInterfaceGroups calls GET /v2/network/interface-groups and returns all
// interface groups visible from the target host (node or cluster).
func GetInterfaceGroups(host, token string, insecureSkipVerify bool) ([]InterfaceGroup, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var resp InterfaceGroupsResponse
	if err := rc.doJSON(http.MethodGet, "/network/interface-groups", &token, nil, &resp); err != nil {
		return nil, fmt.Errorf("GET /v2/network/interface-groups: %w", err)
	}
	return resp.InterfaceGroups, nil
}

// CreateInterfaceGroup calls POST /v2/network/interface-groups.
// Returns the created InterfaceGroup (includes server-assigned id).
func CreateInterfaceGroup(host, token string, params InterfaceGroupParams, insecureSkipVerify bool) (*InterfaceGroup, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var result InterfaceGroup
	if err := rc.doJSON(http.MethodPost, "/network/interface-groups", &token, params, &result); err != nil {
		return nil, fmt.Errorf("POST /v2/network/interface-groups: %w", err)
	}
	return &result, nil
}

// UpdateInterfaceGroup calls PUT /v2/network/interface-groups/{name}.
// Returns the updated InterfaceGroup.
//
// The Cohesity API returns HTTP 500 with "no changes made" when the PUT body
// is identical to the existing group config. This is treated as success: the
// existing group is fetched and returned so the caller always gets a valid
// InterfaceGroup back.
func UpdateInterfaceGroup(host, token, name string, params InterfaceGroupParams, insecureSkipVerify bool) (*InterfaceGroup, error) {
	rc := newRestClient(host, insecureSkipVerify)
	path := fmt.Sprintf("/network/interface-groups/%s", name)
	var result InterfaceGroup
	if err := rc.doJSON(http.MethodPut, path, &token, params, &result); err != nil {
		// The API returns HTTP 500 with body "no changes made" when the desired
		// state already matches the live config. Treat this as a successful no-op
		// by returning the existing group fetched from the list endpoint.
		// We assert both the status code and the message to avoid swallowing
		// unrelated 500 errors that happen to contain the same phrase.
		var apiErr *APIError
		if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusInternalServerError &&
			strings.Contains(apiErr.Body, "no changes made") {
			groups, listErr := GetInterfaceGroups(host, token, insecureSkipVerify)
			if listErr != nil {
				return nil, fmt.Errorf("PUT /v2/network/interface-groups/%s (no-op fallback): %w", name, listErr)
			}
			for i := range groups {
				if groups[i].Name == name {
					return &groups[i], nil
				}
			}
		}
		return nil, fmt.Errorf("PUT /v2/network/interface-groups/%s: %w", name, err)
	}
	return &result, nil
}

// DeleteInterfaceGroup calls DELETE /v2/network/interface-groups/{name}.
// The API returns 204 No Content on success.
func DeleteInterfaceGroup(host, token, name string, insecureSkipVerify bool) error {
	rc := newRestClient(host, insecureSkipVerify)
	path := fmt.Sprintf("/network/interface-groups/%s", name)
	if err := rc.doJSON(http.MethodDelete, path, &token, nil, nil); err != nil {
		return fmt.Errorf("DELETE /v2/network/interface-groups/%s: %w", name, err)
	}
	return nil
}

// ────────────────────────────────────────────────────────────────────────────
// Interface-group VIPs — VLAN API  (native/untagged VLAN ID 0)
// ────────────────────────────────────────────────────────────────────────────

// ClusterVlanParams maps to CreateClusterVlanParams / ClusterVlanParams in the
// OpenAPI spec. Used for POST /network/vlans and PUT /network/vlans/{name}.
//
// vlanInterfaceGroupName format: "<interface_group_name>.<vlan_id>"
// For native (untagged) VIPs use vlan_id = 0, e.g. "intf_group1.0".
// ────────────────────────────────────────────────────────────────────────────
// VIP / VLAN management — v1 API
//
// CONFIRMED by Chrome DevTools capture + live testing (Cohesity 7.4.x):
//   The UI uses the v1 public API, not v2/network/vlans.
//   v2/network/vlans returns 500 KInternalError for PUT/POST on VID-0 entries.
//
//   UI flow:
//     1. GET  /irisservices/api/v1/public/vlans/{ifaceGroupName}   → check existence
//     2. PUT  /irisservices/api/v1/public/vlans/0                  → create OR update
//            body: { id:0, ifaceGroupName, ips, subnet:{ip,netmaskBits},
//                    gateway, hostname, addToClusterPartition:true,
//                    subnetV6:{}, dnsDelegationZones:[] }
//     3. "Remove" VIPs → PUT with ips:[] (same body, empty ips slice)
//            DELETE is NOT supported for native VLANs (vlan-id=0). The server
//            returns 400 "Can't delete primary vlan tagged interface for vlan-id 0"
//            regardless of path or query params. Clearing VIPs requires a PUT
//            with the same subnet/gateway/fqdn but ips:[]. See ClearClusterVlanIPs.
// ────────────────────────────────────────────────────────────────────────────

// DnsDelegationZone represents one Inbound DNS zone for a VLAN VIP entry.
// Maps to the "Inbound DNS" section in Settings → Networking → VIPs.
//   name              — DNS zone name (e.g. "backup.example.local")
//   dns_zone_vips     — VIPs that act as DNS servers for this zone
//   dns_zone_resolved_vips — VIPs to which zone queries are resolved
type DnsDelegationZone struct {
	Name                string   `json:"dnsZoneName"`
	DNSZoneVIPs         []string `json:"dnsZoneVips,omitempty"`
	DNSZoneResolvedVIPs []string `json:"dnsZoneResolvedVips,omitempty"`
}

// ClusterVlanParams is the Terraform-facing representation of a VLAN VIP entry.
// Fields map to the v1 public VLAN schema.
type ClusterVlanParams struct {
	// VlanInterfaceGroupName is the full interface-group VLAN name, e.g. "intf_group2.0".
	// Used as the resource identifier in Get/Delete; included in the PUT body.
	VlanInterfaceGroupName string              `json:"ifaceGroupName,omitempty"`
	// NumericID is the server-assigned integer id returned by GET /public/vlans/{name}.
	// Required for DELETE /public/vlans/{id} — the DELETE endpoint only accepts int32.
	NumericID              int                 `json:"-"`
	IPs                    []string            `json:"ips,omitempty"`
	Subnet                 string              `json:"-"` // CIDR string, e.g. "10.33.7.0/24" — split before sending
	FQDN                   string              `json:"hostname,omitempty"`
	Gateway                string              `json:"gateway,omitempty"`
	DNSDelegationZones     []DnsDelegationZone `json:"-"` // expanded by UpsertClusterVlan
}

// v1VlanSubnet is the subnet object the v1 API expects.
type v1VlanSubnet struct {
	IP          string `json:"ip"`
	NetmaskBits int    `json:"netmaskBits"`
}

// v1VlanBody is the full PUT body for the v1 VLAN endpoint.
type v1VlanBody struct {
	ID                    int                 `json:"id"` // always 0 for native VLAN
	IfaceGroupName        string              `json:"ifaceGroupName"`
	IPs                   []string            `json:"ips"`
	Subnet                v1VlanSubnet        `json:"subnet"`
	SubnetV6              struct{}            `json:"subnetV6"`
	Gateway               string              `json:"gateway,omitempty"`
	Hostname              string              `json:"hostname,omitempty"`
	DNSDelegationZones    []DnsDelegationZone `json:"dnsDelegationZones"`
	AddToClusterPartition bool                `json:"addToClusterPartition"`
}

// v1VlanResponse is the GET/PUT response shape from the v1 VLAN endpoint.
type v1VlanResponse struct {
	ID                 int                 `json:"id"`
	IfaceGroupName     string              `json:"ifaceGroupName"`
	IPs                []string            `json:"ips"`
	Subnet             v1VlanSubnet        `json:"subnet"`
	Gateway            string              `json:"gateway"`
	Hostname           string              `json:"hostname"`
	DNSDelegationZones []DnsDelegationZone `json:"dnsDelegationZones"`
}

// parseCIDR validates and splits a CIDR string like "10.33.7.0/24" into
// network IP and prefix length. Uses net.ParseCIDR so both the IP address
// and the prefix are validated; returns an error on malformed input.
func parseCIDR(cidr string) (string, int, error) {
	ip, ipNet, err := net.ParseCIDR(cidr)
	if err != nil {
		return "", 0, fmt.Errorf("invalid CIDR %q: %w", cidr, err)
	}
	_ = ip // ParseCIDR also validates the host address; we send the network IP
	bits, _ := ipNet.Mask.Size()
	return ipNet.IP.String(), bits, nil
}

// newV1RestClient returns a restClient whose baseURL points at the v1 public API.
// It cannot reuse newRestClientWithTimeout because that function always appends /v2.
func newV1RestClient(host string, insecureSkipVerify bool) *restClient {
	transport := &http.Transport{
		TLSClientConfig: &tls.Config{InsecureSkipVerify: insecureSkipVerify}, //nolint:gosec
	}
	return &restClient{
		httpClient: &http.Client{
			Transport: transport,
			Timeout:   30 * time.Second,
		},
		baseURL: fmt.Sprintf("https://%s/irisservices/api/v1", host),
	}
}

// GetClusterVlan calls GET /irisservices/api/v1/public/vlans/{ifaceGroupName}.
// Returns nil, nil when the VLAN does not exist (404).
func GetClusterVlan(host, token, vlanName string, insecureSkipVerify bool) (*ClusterVlanParams, error) {
	rc := newV1RestClient(host, insecureSkipVerify)
	path := fmt.Sprintf("/public/vlans/%s", vlanName)
	var resp v1VlanResponse
	if err := rc.doJSON(http.MethodGet, path, &token, nil, &resp); err != nil {
		if isNotFound(err) {
			return nil, nil
		}
		return nil, fmt.Errorf("GET v1/public/vlans/%s: %w", vlanName, err)
	}
	return &ClusterVlanParams{
		VlanInterfaceGroupName: resp.IfaceGroupName,
		NumericID:              resp.ID,
		IPs:                    resp.IPs,
		Subnet:                 fmt.Sprintf("%s/%d", resp.Subnet.IP, resp.Subnet.NetmaskBits),
		FQDN:                   resp.Hostname,
		Gateway:                resp.Gateway,
		DNSDelegationZones:     resp.DNSDelegationZones,
	}, nil
}

// isStaleVersion returns true when err is the 500 KClusterConfigServiceError that
// the v1 VLAN API returns under concurrent writes — two PUTs read the same config
// version, and the second one loses the optimistic-lock race.
func isStaleVersion(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) {
		return apiErr.StatusCode == http.StatusInternalServerError &&
			strings.Contains(apiErr.Body, "stale version")
	}
	return false
}

// UpsertClusterVlan creates or updates the native VLAN (VID 0) for an interface group
// using PUT /irisservices/api/v1/public/vlans/0 — the only v1 endpoint that works for
// both create and update regardless of whether the entry already exists.
//
// Retries up to 3 times with a short backoff on 500 "stale version" — this error
// occurs when two VLAN PUTs execute concurrently (e.g. intf_group1 and intf_group2
// both running in parallel during a fresh deploy). A retry re-reads the latest
// config version and succeeds.
func UpsertClusterVlan(host, token string, params ClusterVlanParams, insecureSkipVerify bool) (*ClusterVlanParams, error) {
	rc := newV1RestClient(host, insecureSkipVerify)

	netIP, bits, err := parseCIDR(params.Subnet)
	if err != nil {
		return nil, fmt.Errorf("UpsertClusterVlan: %w", err)
	}

	// Always send a non-nil slice so the API receives "dnsDelegationZones":[]
	// rather than null when no zones are configured.
	zones := params.DNSDelegationZones
	if zones == nil {
		zones = []DnsDelegationZone{}
	}

	body := v1VlanBody{
		ID:                    0,
		IfaceGroupName:        params.VlanInterfaceGroupName,
		IPs:                   params.IPs,
		Subnet:                v1VlanSubnet{IP: netIP, NetmaskBits: bits},
		SubnetV6:              struct{}{},
		Gateway:               params.Gateway,
		Hostname:              params.FQDN,
		DNSDelegationZones:    zones,
		AddToClusterPartition: true,
	}

	const maxRetries = 3
	for attempt := 1; attempt <= maxRetries; attempt++ {
		var resp v1VlanResponse
		putErr := rc.doJSON(http.MethodPut, "/public/vlans/0", &token, body, &resp)
		if putErr == nil {
			return &ClusterVlanParams{
				VlanInterfaceGroupName: resp.IfaceGroupName,
				IPs:                    resp.IPs,
				Subnet:                 fmt.Sprintf("%s/%d", resp.Subnet.IP, resp.Subnet.NetmaskBits),
				FQDN:                   resp.Hostname,
				Gateway:                resp.Gateway,
				DNSDelegationZones:     resp.DNSDelegationZones,
			}, nil
		}
		// 400 "No changes. Configuration is already up to date." — idempotent success.
		if isNoChanges(putErr) {
			log.Printf("[DEBUG] UpsertClusterVlan: %s already up to date", params.VlanInterfaceGroupName)
			return &params, nil
		}
		// 500 "stale version" — concurrent PUT lost the optimistic-lock race.
		// Wait briefly and retry so the next attempt uses the updated version.
		if isStaleVersion(putErr) && attempt < maxRetries {
			log.Printf("[WARN] UpsertClusterVlan: stale version for %s (attempt %d/%d) — retrying in %ds",
				params.VlanInterfaceGroupName, attempt, maxRetries, attempt*3)
			time.Sleep(time.Duration(attempt*3) * time.Second)
			continue
		}
		return nil, fmt.Errorf("PUT v1/public/vlans/0 (group=%s): %w", params.VlanInterfaceGroupName, putErr)
	}
	return nil, fmt.Errorf("PUT v1/public/vlans/0 (group=%s): exceeded %d retries", params.VlanInterfaceGroupName, maxRetries)
}

// ClearClusterVlanIPs removes all VIP addresses and DNS delegation zones from
// the native VLAN (vlan_id=0) for the given interface-group name.
//
// CONFIRMED (Cohesity 7.4.x live test): DELETE /public/vlans/0 returns
// 400 "Can't delete primary vlan tagged interface for vlan-id 0" — the server
// forbids deleting a native (VID=0) VLAN entry entirely. The correct approach
// is PUT with ips:[] and dnsDelegationZones:[].
//
// DNS delegation zones MUST be cleared in the same PUT as the IPs: the server
// validates that dns_zone_vips/dns_zone_resolved_vips entries are VIPs that
// exist on the VLAN. Sending zones that reference a VIP being removed returns
// 400 KValidationError ("VIP X is not configured on vlan interface...").
//
// Returns nil when the VLAN does not exist (GET 404 → already gone, no-op).
func ClearClusterVlanIPs(host, token, vlanName string, insecureSkipVerify bool) error {
	existing, err := GetClusterVlan(host, token, vlanName, insecureSkipVerify)
	if err != nil {
		return fmt.Errorf("ClearClusterVlanIPs: lookup %s: %w", vlanName, err)
	}
	if existing == nil {
		// No VLAN entry — nothing to clear.
		return nil
	}
	if len(existing.IPs) == 0 && len(existing.DNSDelegationZones) == 0 {
		// Already fully empty — idempotent no-op.
		log.Printf("[DEBUG] ClearClusterVlanIPs: %s already has no IPs or zones", vlanName)
		return nil
	}
	// PUT with ips:[] AND dnsDelegationZones:[] — must clear zones at the same
	// time as IPs since the server rejects zones that reference removed VIPs.
	cleared := ClusterVlanParams{
		VlanInterfaceGroupName: existing.VlanInterfaceGroupName,
		IPs:                    []string{},
		Subnet:                 existing.Subnet,
		FQDN:                   existing.FQDN,
		Gateway:                existing.Gateway,
		DNSDelegationZones:     []DnsDelegationZone{},
	}
	log.Printf("[INFO] ClearClusterVlanIPs: clearing VIPs+zones for %s (was ips=%v zones=%d)",
		vlanName, existing.IPs, len(existing.DNSDelegationZones))
	_, err = UpsertClusterVlan(host, token, cleared, insecureSkipVerify)
	return err
}

// ────────────────────────────────────────────────────────────────────────────
// Static Routes  (v2 /network/routes)
// ────────────────────────────────────────────────────────────────────────────

// StaticRoute maps to StaticRouteParams in the v2 OpenAPI spec.
// All fields except ID and MTU are required by the API on create.
type StaticRoute struct {
	ID                 string  `json:"id,omitempty"`
	InterfaceGroup     string  `json:"interfaceGroup"`
	DestinationNetwork string  `json:"destinationNetwork"`
	NextHop            string  `json:"nextHop"`
	Description        string  `json:"description,omitempty"`
	MTU                *int64  `json:"mtu,omitempty"`
}

// staticRoutes is the envelope returned by GET /network/routes.
type staticRoutes struct {
	Routes []StaticRoute `json:"routes"`
}

// ListStaticRoutes returns all static routes configured on the cluster.
func ListStaticRoutes(host, token string, insecureSkipVerify bool) ([]StaticRoute, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var resp staticRoutes
	if err := rc.doJSON(http.MethodGet, "/network/routes", &token, nil, &resp); err != nil {
		return nil, fmt.Errorf("list static routes: %w", err)
	}
	return resp.Routes, nil
}

// GetStaticRoute returns a single route by its server-assigned ID, or nil if not found.
func GetStaticRoute(host, token, routeID string, insecureSkipVerify bool) (*StaticRoute, error) {
	routes, err := ListStaticRoutes(host, token, insecureSkipVerify)
	if err != nil {
		return nil, err
	}
	for i := range routes {
		if routes[i].ID == routeID {
			return &routes[i], nil
		}
	}
	return nil, nil
}

// FindStaticRoute returns the route matching interfaceGroup + destinationNetwork, or nil.
// Used to adopt a pre-existing route (e.g. the default gateway created at cluster formation).
func FindStaticRoute(host, token, interfaceGroup, destinationNetwork string, insecureSkipVerify bool) (*StaticRoute, error) {
	routes, err := ListStaticRoutes(host, token, insecureSkipVerify)
	if err != nil {
		return nil, err
	}
	for i := range routes {
		if routes[i].InterfaceGroup == interfaceGroup && routes[i].DestinationNetwork == destinationNetwork {
			return &routes[i], nil
		}
	}
	return nil, nil
}

// IsRouteAlreadyExists returns true when err is the 500 KInternalError that
// Cohesity returns when POST /network/routes targets a route that already exists.
func IsRouteAlreadyExists(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) {
		return apiErr.StatusCode == http.StatusInternalServerError &&
			strings.Contains(apiErr.Body, "Route already exists")
	}
	return false
}

// IsRouteProtected returns true when err is the 500 KInternalError that
// Cohesity returns when attempting to delete a route the cluster refuses to
// remove (e.g. the IPv4 default gateway when ip-preference=1).
func IsRouteProtected(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) {
		return apiErr.StatusCode == http.StatusInternalServerError &&
			strings.Contains(apiErr.Body, "Removal of IPv4 default route is not allowed")
	}
	return false
}

// AddStaticRoute creates a new static route and returns the created route (including its ID).
func AddStaticRoute(host, token string, params StaticRoute, insecureSkipVerify bool) (*StaticRoute, error) {
	rc := newRestClient(host, insecureSkipVerify)
	var result StaticRoute
	if err := rc.doJSON(http.MethodPost, "/network/routes", &token, params, &result); err != nil {
		return nil, fmt.Errorf("add static route: %w", err)
	}
	return &result, nil
}

// DeleteStaticRoute removes a static route by its server-assigned ID.
// A 404 response is treated as success (already gone).
func DeleteStaticRoute(host, token, routeID string, insecureSkipVerify bool) error {
	rc := newRestClient(host, insecureSkipVerify)
	path := fmt.Sprintf("/network/routes/%s", routeID)
	if err := rc.doJSON(http.MethodDelete, path, &token, nil, nil); err != nil {
		if IsNotFound(err) {
			return nil
		}
		return fmt.Errorf("delete static route %q: %w", routeID, err)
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

// IsNotFound is the exported form of isNotFound for use by provider packages.
func IsNotFound(err error) bool { return isNotFound(err) }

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

// isNoChanges returns true when the v1 API responds with 400 "No changes.
// Configuration is already up to date." — this is a successful no-op.
func isNoChanges(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) {
		return apiErr.StatusCode == http.StatusBadRequest &&
			strings.Contains(apiErr.Body, "No changes")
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
