package provider

import (
	"strings"
	"testing"
)

// ── subnetAddress ────────────────────────────────────────────────────────────

func TestSubnetAddress(t *testing.T) {
	cases := []struct {
		ip      string
		mask    string
		want    string
		wantErr string // substring expected in error message; "" means no error
	}{
		// Happy path — standard /24
		{"10.33.3.30", "255.255.255.0", "10.33.3.0", ""},
		// Happy path — /16
		{"192.168.1.5", "255.255.0.0", "192.168.0.0", ""},
		// Happy path — /8
		{"172.16.42.100", "255.0.0.0", "172.0.0.0", ""},
		// Happy path — host bit already zero
		{"10.0.0.0", "255.255.255.0", "10.0.0.0", ""},
		// Bad IP
		{"not-an-ip", "255.255.255.0", "", "invalid node IP"},
		// Empty IP
		{"", "255.255.255.0", "", "invalid node IP"},
		// Bad mask
		{"10.33.3.30", "not-a-mask", "", "invalid subnet_mask"},
		// Empty mask
		{"10.33.3.30", "", "", "invalid subnet_mask"},
		// IPv6 address as IP — must be rejected
		{"2001:db8::1", "255.255.255.0", "", "invalid node IP"},
		// IPv6 address as mask — must be rejected
		{"10.33.3.30", "ffff::", "", "invalid subnet_mask"},
	}

	for _, c := range cases {
		t.Run(c.ip+"/"+c.mask, func(t *testing.T) {
			got, err := subnetAddress(c.ip, c.mask)
			if c.wantErr != "" {
				if err == nil {
					t.Fatalf("subnetAddress(%q, %q): expected error containing %q, got nil",
						c.ip, c.mask, c.wantErr)
				}
				if !strings.Contains(err.Error(), c.wantErr) {
					t.Fatalf("subnetAddress(%q, %q): error %q does not contain %q",
						c.ip, c.mask, err.Error(), c.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("subnetAddress(%q, %q): unexpected error: %v", c.ip, c.mask, err)
			}
			if got != c.want {
				t.Fatalf("subnetAddress(%q, %q) = %q; want %q", c.ip, c.mask, got, c.want)
			}
		})
	}
}

// ── splitComma ───────────────────────────────────────────────────────────────

func TestSplitComma(t *testing.T) {
	cases := []struct {
		in   string
		want []string
	}{
		{"", nil},
		{"10.0.0.1", []string{"10.0.0.1"}},
		{"10.0.0.1,10.0.0.2", []string{"10.0.0.1", "10.0.0.2"}},
		// Whitespace around commas is trimmed.
		{" 10.0.0.1 , 10.0.0.2 ", []string{"10.0.0.1", "10.0.0.2"}},
		// Trailing comma produces no empty element.
		{"10.0.0.1,", []string{"10.0.0.1"}},
		// Leading comma produces no empty element.
		{",10.0.0.1", []string{"10.0.0.1"}},
		// Only commas/spaces — empty result.
		{" , , ", nil},
	}

	for _, c := range cases {
		got := splitComma(c.in)
		if len(got) != len(c.want) {
			t.Errorf("splitComma(%q): len=%d want %d (got %v)", c.in, len(got), len(c.want), got)
			continue
		}
		for i := range got {
			if got[i] != c.want[i] {
				t.Errorf("splitComma(%q)[%d] = %q; want %q", c.in, i, got[i], c.want[i])
			}
		}
	}
}

// ── schemaListToStrings ──────────────────────────────────────────────────────

func TestToStringSet(t *testing.T) {
	items := []interface{}{"a", "b", "c", "a"}
	got := toStringSet(items)
	for _, k := range []string{"a", "b", "c"} {
		if !got[k] {
			t.Errorf("toStringSet: expected key %q to be present", k)
		}
	}
	if len(got) != 3 {
		t.Errorf("toStringSet: expected 3 unique keys, got %d", len(got))
	}
}
