package provider

import (
	"testing"

	"github.com/ibm-storage-defender/terraform-provider-dataprotect/internal/client"
)

// ── shouldNodeJoinContinue ───────────────────────────────────────────────────
// Extracts and tests the per-cycle decision logic used inside waitForNodeJoin:
// a node join is complete when the cluster is idle AND every wanted IP is
// present in the node list AND each wanted node's status shows
// inCluster=true + activeOperation="kNoActiveOperation".

func shouldNodeJoinComplete(wantIPs []string, nodes []client.Node, status *client.ClusterStatus) (bool, []string) {
	joined := make(map[string]bool, len(nodes))
	for _, n := range nodes {
		joined[n.IP] = true
	}
	for _, ip := range wantIPs {
		if !joined[ip] {
			return false, nil
		}
	}
	if !client.ClusterIsIdle(status) {
		return false, nil
	}
	nodeStatusByIP := make(map[string]client.NodeStatusResult, len(status.NodeStatuses))
	for _, ns := range status.NodeStatuses {
		nodeStatusByIP[ns.IP] = ns
	}
	var notReady []string
	for _, ip := range wantIPs {
		ns, ok := nodeStatusByIP[ip]
		if !ok || !ns.InCluster || ns.ActiveOperation != "kNoActiveOperation" {
			op := "absent from status"
			if ok {
				op = ns.ActiveOperation
			}
			notReady = append(notReady, ip+"("+op+")")
		}
	}
	return len(notReady) == 0, notReady
}

func TestShouldNodeJoinComplete(t *testing.T) {
	cases := []struct {
		name       string
		wantIPs    []string
		nodes      []client.Node
		status     *client.ClusterStatus
		wantDone   bool
		wantNotRdy int // expected len of notReady slice when done==false
	}{
		{
			name:    "all nodes active and cluster idle",
			wantIPs: []string{"10.0.0.1", "10.0.0.2"},
			nodes:   []client.Node{{ID: 1, IP: "10.0.0.1"}, {ID: 2, IP: "10.0.0.2"}},
			status: &client.ClusterStatus{
				CurrentOperation: "None",
				NodeStatuses: []client.NodeStatusResult{
					{IP: "10.0.0.1", InCluster: true, ActiveOperation: "kNoActiveOperation"},
					{IP: "10.0.0.2", InCluster: true, ActiveOperation: "kNoActiveOperation"},
				},
			},
			wantDone: true,
		},
		{
			name:    "node missing from node list",
			wantIPs: []string{"10.0.0.1", "10.0.0.2"},
			nodes:   []client.Node{{ID: 1, IP: "10.0.0.1"}},
			status: &client.ClusterStatus{
				CurrentOperation: "None",
				NodeStatuses: []client.NodeStatusResult{
					{IP: "10.0.0.1", InCluster: true, ActiveOperation: "kNoActiveOperation"},
				},
			},
			wantDone: false,
		},
		{
			name:    "cluster operation still running",
			wantIPs: []string{"10.0.0.1"},
			nodes:   []client.Node{{ID: 1, IP: "10.0.0.1"}},
			status: &client.ClusterStatus{
				CurrentOperation: "NodeAddition",
				NodeStatuses: []client.NodeStatusResult{
					{IP: "10.0.0.1", InCluster: true, ActiveOperation: "kNoActiveOperation"},
				},
			},
			wantDone: false,
		},
		{
			name:    "node not yet inCluster",
			wantIPs: []string{"10.0.0.1"},
			nodes:   []client.Node{{ID: 1, IP: "10.0.0.1"}},
			status: &client.ClusterStatus{
				CurrentOperation: "None",
				NodeStatuses: []client.NodeStatusResult{
					{IP: "10.0.0.1", InCluster: false, ActiveOperation: "kExpandCluster"},
				},
			},
			wantDone:   false,
			wantNotRdy: 1,
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			done, notReady := shouldNodeJoinComplete(c.wantIPs, c.nodes, c.status)
			if done != c.wantDone {
				t.Errorf("shouldNodeJoinComplete() done=%v; want %v (notReady=%v)", done, c.wantDone, notReady)
			}
			if !done && c.wantNotRdy > 0 && len(notReady) != c.wantNotRdy {
				t.Errorf("len(notReady)=%d; want %d", len(notReady), c.wantNotRdy)
			}
		})
	}
}

// ── shouldNodeRemovalComplete ─────────────────────────────────────────────────
// Tests the per-cycle exit logic for waitForNodeRemoval: the removal is
// complete when the cluster is idle AND the target node is confirmed absent
// from the node list (nodesErr == nil + nodePresent == false).

func shouldNodeRemovalComplete(status *client.ClusterStatus, nodePresent bool, nodesErr error) bool {
	return client.ClusterIsIdle(status) && !nodePresent && nodesErr == nil
}

func TestShouldNodeRemovalComplete(t *testing.T) {
	idle := &client.ClusterStatus{CurrentOperation: "None"}
	busy := &client.ClusterStatus{CurrentOperation: "NodeRemoval"}
	nodesAPIErr := &client.APIError{StatusCode: 500, Body: "internal error"}

	cases := []struct {
		name        string
		status      *client.ClusterStatus
		nodePresent bool
		nodesErr    error
		want        bool
	}{
		{"idle and node gone — done", idle, false, nil, true},
		{"idle but node still present — wait", idle, true, nil, false},
		{"cluster busy — wait", busy, false, nil, false},
		{"idle but GetNodes errored — wait (not short-circuit)", idle, true, nodesAPIErr, false},
		{"nil status — wait", nil, false, nil, false},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := shouldNodeRemovalComplete(c.status, c.nodePresent, c.nodesErr)
			if got != c.want {
				t.Errorf("shouldNodeRemovalComplete() = %v; want %v", got, c.want)
			}
		})
	}
}
