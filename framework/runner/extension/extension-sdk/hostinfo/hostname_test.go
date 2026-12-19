// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42470f5c-e6f0-498f-9497-fa7a04d7bf48

package hostinfo

import (
	"errors"
	"testing"
)

func TestHostnameKeepsTheVMName(t *testing.T) {
	cases := []struct {
		read string
		want string
	}{
		{"yuruna-stash-159", "yuruna-stash-159"},
		{" yuruna-pool-control-7\n", "yuruna-pool-control-7"},
		{"yuruna-download-agent-1a2b.lab.example", "yuruna-download-agent-1a2b"},
		{"", ""},
	}
	for _, c := range cases {
		got := readHostname(func() (string, error) { return c.read, nil })
		if got != c.want {
			t.Errorf("readHostname(%q) = %q, want %q", c.read, got, c.want)
		}
	}
}

func TestHostnameIsEmptyWhenUnreadable(t *testing.T) {
	got := readHostname(func() (string, error) { return "ignored", errors.New("no hostname") })
	if got != "" {
		t.Errorf("readHostname on a read error = %q, want empty", got)
	}
}
