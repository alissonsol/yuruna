// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42150d6d-fc46-4f3b-9894-97358585a3ce

package hostinfo

import (
	"os"
	"strings"
)

// Hostname returns the machine's hostname for display beside a service's
// name, or "" when it cannot be read. A service VM's hostname is its VM name,
// so a lab with several service VMs of one kind shows which one a page is from.
// A fully qualified name keeps its first label, the VM name.
func Hostname() string {
	return readHostname(os.Hostname)
}

func readHostname(read func() (string, error)) string {
	name, err := read()
	if err != nil {
		return ""
	}
	name = strings.TrimSpace(name)
	if dot := strings.IndexByte(name, '.'); dot > 0 {
		name = name[:dot]
	}
	return name
}
