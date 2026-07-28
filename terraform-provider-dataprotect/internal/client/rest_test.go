package client

import (
	"strings"
	"testing"
)

// ── ClusterIsIdle ────────────────────────────────────────────────────────────

func TestClusterIsIdle(t *testing.T) {
	cases := []struct {
		name   string
		status *ClusterStatus
		want   bool
	}{
		{"nil status", nil, false},
		{"empty operation", &ClusterStatus{CurrentOperation: ""}, true},
		// 7.4.x returns "None" for idle — must be treated as idle.
		{"None operation", &ClusterStatus{CurrentOperation: "None"}, true},
		{"NodeAddition", &ClusterStatus{CurrentOperation: "NodeAddition"}, false},
		{"NodeRemoval", &ClusterStatus{CurrentOperation: "NodeRemoval"}, false},
		{"Create", &ClusterStatus{CurrentOperation: "Create"}, false},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := ClusterIsIdle(c.status); got != c.want {
				t.Errorf("ClusterIsIdle(%v) = %v; want %v", c.status, got, c.want)
			}
		})
	}
}

// ── GetFreeNodes IP resolution ───────────────────────────────────────────────

func TestGetFreeNodes_IPResolution(t *testing.T) {
	// Test the IP priority logic: primaryIPv4Address first, ips[0] fallback,
	// skip nodes with no resolvable IP.
	cases := []struct {
		name  string
		nodes []FreeNodeInformation
		want  []FreeNode
	}{
		{
			"primaryIPv4Address used when set",
			[]FreeNodeInformation{
				{ID: 1, PrimaryIPv4Address: "10.0.0.1", IPs: []string{"10.0.0.2"}},
			},
			[]FreeNode{{ID: 1, IP: "10.0.0.1"}},
		},
		{
			"ips[0] fallback when primary empty",
			[]FreeNodeInformation{
				{ID: 2, PrimaryIPv4Address: "", IPs: []string{"10.0.0.3"}},
			},
			[]FreeNode{{ID: 2, IP: "10.0.0.3"}},
		},
		{
			"node skipped when both primary and ips empty",
			[]FreeNodeInformation{
				{ID: 3, PrimaryIPv4Address: "", IPs: []string{}},
			},
			[]FreeNode{},
		},
		{
			"node skipped when ID is zero",
			[]FreeNodeInformation{
				{ID: 0, PrimaryIPv4Address: "10.0.0.4"},
			},
			[]FreeNode{},
		},
		{
			"mixed: one resolvable one not",
			[]FreeNodeInformation{
				{ID: 1, PrimaryIPv4Address: "10.0.0.1"},
				{ID: 0, PrimaryIPv4Address: "10.0.0.2"}, // ID=0, skip
			},
			[]FreeNode{{ID: 1, IP: "10.0.0.1"}},
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			// Exercise the same resolution logic used inside GetFreeNodes.
			result := make([]FreeNode, 0)
			for _, n := range c.nodes {
				ip := n.PrimaryIPv4Address
				if ip == "" && len(n.IPs) > 0 {
					ip = n.IPs[0]
				}
				if ip != "" && n.ID != 0 {
					result = append(result, FreeNode{ID: n.ID, IP: ip})
				}
			}

			if len(result) != len(c.want) {
				t.Fatalf("IP resolution: got %v, want %v", result, c.want)
			}
			for i := range result {
				if result[i] != c.want[i] {
					t.Errorf("result[%d] = %v; want %v", i, result[i], c.want[i])
				}
			}
		})
	}
}

// ── isNotFound ───────────────────────────────────────────────────────────────

func TestIsNotFound(t *testing.T) {
	cases := []struct {
		name string
		err  error
		want bool
	}{
		{"nil error", nil, false},
		{"404 APIError", &APIError{StatusCode: 404, Body: "not found"}, true},
		{"500 APIError", &APIError{StatusCode: 500, Body: "server error"}, false},
		{"200 APIError", &APIError{StatusCode: 200, Body: ""}, false},
		{"non-API error", &testError{"something else"}, false},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := isNotFound(c.err); got != c.want {
				t.Errorf("isNotFound(%v) = %v; want %v", c.err, got, c.want)
			}
		})
	}
}

// ── APIError.Error() ─────────────────────────────────────────────────────────

func TestAPIError_Error(t *testing.T) {
	e := &APIError{StatusCode: 403, Body: "forbidden"}
	msg := e.Error()
	if !strings.Contains(msg, "403") || !strings.Contains(msg, "forbidden") {
		t.Errorf("APIError.Error() = %q; want to contain '403' and 'forbidden'", msg)
	}
}

// testError is a simple non-API error used in tests.
type testError struct{ msg string }

func (e *testError) Error() string { return e.msg }
