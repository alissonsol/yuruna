// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42150d6d-fc46-4f3b-9894-97358585a3ce

package hostinfo

import (
	"os"
	"strings"
)

// HostName returns the machine's host name for display beside a service's
// name, or "" when it cannot be read. A service VM's host name is its VM name,
// so a lab with several service VMs of one kind shows which one a page is from.
// A fully qualified name keeps its first label, the VM name.
func HostName() string {
	return hostName(os.Hostname)
}

func hostName(read func() (string, error)) string {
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
