package client

import (
	"errors"
	"fmt"
	"net"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	sshPort           = "22"
	pollInterval      = 30 * time.Second
	defaultMaxWaitSec = 1800 // 30 minutes
)

// SSHAuthError is returned when the SSH connection is refused at the auth layer.
// This is a permanent failure — retrying with the same password will not help.
type SSHAuthError struct {
	Host string
	Err  error
}

func (e *SSHAuthError) Error() string {
	return fmt.Sprintf("ssh auth failed on %s: %v", e.Host, e.Err)
}

func (e *SSHAuthError) Unwrap() error { return e.Err }

// SSHClient wraps a golang.org/x/crypto/ssh client connection.
// No sshpass binary is used — password authentication is handled in-process.
type SSHClient struct {
	client *ssh.Client
	host   string
}

// NewSSHClient opens an SSH connection to host:22 with password authentication.
// Uses InsecureIgnoreHostKey — acceptable for freshly deployed OVA nodes where
// the host key is unknown and changing the check would require TOFU logic.
// Returns *SSHAuthError when the password is rejected (auth failure).
func NewSSHClient(host, user, password string) (*SSHClient, error) {
	config := &ssh.ClientConfig{
		User: user,
		Auth: []ssh.AuthMethod{
			ssh.Password(password),
		},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(), //nolint:gosec
		Timeout:         15 * time.Second,
	}
	addr := net.JoinHostPort(host, sshPort)
	client, err := ssh.Dial("tcp", addr, config)
	if err != nil {
		// Distinguish auth failures from transient connect errors.
		// Auth failures contain "unable to authenticate" or "ssh: handshake failed".
		errStr := err.Error()
		if strings.Contains(errStr, "unable to authenticate") ||
			strings.Contains(errStr, "no supported methods remain") ||
			strings.Contains(errStr, "permission denied") {
			return nil, &SSHAuthError{Host: host, Err: err}
		}
		return nil, fmt.Errorf("ssh dial %s: %w", addr, err)
	}
	return &SSHClient{client: client, host: host}, nil
}

// Close releases the underlying SSH connection.
func (c *SSHClient) Close() {
	if c.client != nil {
		c.client.Close()
	}
}

// RunCommand opens a new SSH session, executes cmd, and returns combined
// stdout+stderr output. A new session is used per command because SSH sessions
// are single-use.
func (c *SSHClient) RunCommand(cmd string) (string, error) {
	session, err := c.client.NewSession()
	if err != nil {
		return "", fmt.Errorf("new ssh session: %w", err)
	}
	defer session.Close()

	out, err := session.CombinedOutput(cmd)
	return string(out), err
}

// irisCliCmd prepends the iris_cli global auth flags that are required on every
// invocation to suppress the interactive password prompt.
// adminPassword is the Cohesity cluster admin password (used by iris_cli for its
// own internal auth). Before cluster creation this is "admin"; after creation it
// is whatever the operator has set as admin_password.
//
// Security note: iris_cli does not support reading the password from stdin or a
// file on this version — the password must be passed as a CLI argument. The SSH
// session itself is encrypted; the exposure is limited to the remote node's
// process table for the duration of the call.
func irisCliCmd(subcommand, adminPassword string) string {
	return fmt.Sprintf(
		"iris_cli --v=10 --username=admin --password=%q"+
			" --skip_password_prompt=true --skip_force_password_change=true %s",
		adminPassword,
		subcommand,
	)
}

// WaitForIris polls iris_cli cluster status every 30 seconds until the node
// reports it is ready for cluster creation ("is not part of a cluster").
//
// Four phases during a normal boot sequence:
//  1. SSH connect fails (connection refused) — iris not yet started; retry
//  2. SSH auth fails (*SSHAuthError)         — wrong password; fail immediately
//  3. iris_cli output contains "is not part of a cluster" — ready for create
//  4. iris_cli output contains cluster name / CLUSTER ID  — already clustered;
//     treat as ready so RunIrisCreate can detect the idempotent "already exists"
//
// maxWaitSecs controls the overall timeout. Pass 0 to use defaultMaxWaitSec.
func WaitForIris(host, user, password string, maxWaitSecs int) error {
	if maxWaitSecs <= 0 {
		maxWaitSecs = defaultMaxWaitSec
	}
	deadline := time.Now().Add(time.Duration(maxWaitSecs) * time.Second)

	for time.Now().Before(deadline) {
		client, err := NewSSHClient(host, user, password)
		if err != nil {
			// Auth failure is permanent — surface immediately instead of looping.
			var authErr *SSHAuthError
			if errors.As(err, &authErr) {
				return fmt.Errorf("SSH auth rejected on %s for user '%s': "+
					"check ssh_password variable. "+
					"If this node was previously clustered the cohesity user password may have changed: %w",
					host, user, err)
			}
			// Transient connect error — node still booting; retry.
			time.Sleep(pollInterval)
			continue
		}

		out, err := client.RunCommand(irisCliCmd("cluster status", password))
		client.Close()

		if err != nil {
			// iris_cli not ready yet; retry.
			time.Sleep(pollInterval)
			continue
		}

		if strings.Contains(out, "is not part of a cluster") {
			return nil // node ready for cluster create
		}

		// Node already has a cluster (CLUSTER ID present in output).
		// This happens when VMs are destroyed but persistent disks survive.
		// Return successfully so RunIrisCreate can handle it idempotently.
		if strings.Contains(out, "CLUSTER ID") || strings.Contains(out, "CLUSTER NAME") {
			return nil
		}

		time.Sleep(pollInterval)
	}
	return fmt.Errorf("iris not ready on %s after %d seconds", host, maxWaitSecs)
}

// RunIrisCreate executes iris_cli cluster create on a pre-cluster node and
// retries up to maxRetries times with retryWait between attempts.
//
// A new SSH connection is opened on every attempt so that a dropped session
// (connection reset, EOF mid-command) does not silently produce empty output
// that would be misread as a retry-worthy failure (M-3).
//
// Success: output matches one of the known success patterns.
// Idempotent: output contains "already exists" or "already part" → success.
func RunIrisCreate(host, user, password, clusterCmd string, maxRetries int, retryWait time.Duration) error {
	for attempt := 1; attempt <= maxRetries; attempt++ {
		c, err := NewSSHClient(host, user, password)
		if err != nil {
			if attempt < maxRetries {
				time.Sleep(retryWait)
				continue
			}
			return fmt.Errorf("ssh connect for cluster create (attempt %d): %w", attempt, err)
		}

		out, runErr := c.RunCommand(irisCliCmd(clusterCmd, password))
		c.Close()
		outLower := strings.ToLower(out)

		// Idempotency: already created is a success.
		if strings.Contains(outLower, "already exists") || strings.Contains(outLower, "already part") {
			return nil
		}
		// Success patterns from v1.0 main.tf (verified against 7.4.x).
		if strings.Contains(outLower, "success") ||
			strings.Contains(outLower, "created") ||
			strings.Contains(outLower, "cluster create initiated") ||
			strings.Contains(outLower, "createcluster") {
			return nil
		}

		// If the SSH session itself failed (EOF, connection reset), the output
		// may be empty or partial — do not treat it as an iris_cli failure.
		// Log the session error and retry with a fresh connection.
		if runErr != nil {
			if attempt < maxRetries {
				time.Sleep(retryWait)
				continue
			}
			return fmt.Errorf("iris_cli session error on attempt %d of %d: %w (output: %s)",
				attempt, maxRetries, runErr, out)
		}

		if attempt < maxRetries {
			time.Sleep(retryWait)
		}
	}
	return fmt.Errorf("iris_cli cluster create failed after %d attempts on %s", maxRetries, host)
}

// RunIrisAddNodes executes iris_cli cluster add-nodes on a post-cluster node.
// nodeIPs is a comma-separated list of IPs to add in one call.
// adminPassword is the Cohesity admin password (used by iris_cli for its internal auth);
// this differs from the SSH password after the initial cluster setup.
func RunIrisAddNodes(host, user, password, adminPassword string, nodeIPs []string) error {
	client, err := NewSSHClient(host, user, password)
	if err != nil {
		return fmt.Errorf("ssh connect for add-nodes: %w", err)
	}
	defer client.Close()

	cmd := fmt.Sprintf("cluster add-nodes node-ips=%s", strings.Join(nodeIPs, ","))
	out, err := client.RunCommand(irisCliCmd(cmd, adminPassword))
	outLower := strings.ToLower(out)
	if err != nil {
		// iris_cli exits 1 with "already part of the cluster" when the node was
		// previously added but state wasn't updated — treat as idempotent success.
		if strings.Contains(outLower, "already part of the cluster") {
			return nil
		}
		return fmt.Errorf("iris_cli cluster add-nodes: %w (output: %s)", err, out)
	}
	if strings.Contains(outLower, "error") && !strings.Contains(outLower, "success") {
		return fmt.Errorf("iris_cli cluster add-nodes reported error: %s", out)
	}
	return nil
}
