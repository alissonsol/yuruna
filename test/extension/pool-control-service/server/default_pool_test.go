// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 420ff2c1-63c0-49f1-8d96-6f9891cd97b8

package main

import "testing"

func TestCheckedDefaultPoolIDKeepsOnlyPoolIDs(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"", ""},
		{"syzygy-macos-159", "syzygy-macos-159"},
		{"syzygy-windows-1a2b", "syzygy-windows-1a2b"},
		{"default", "default"},
		{"Syzygy-macos-159", ""},
		{"-syzygy", ""},
		{"pool/../x", ""},
		{"syzygy macos", ""},
	}
	for _, c := range cases {
		if got := checkedDefaultPoolID(c.in); got != c.want {
			t.Errorf("checkedDefaultPoolID(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}
