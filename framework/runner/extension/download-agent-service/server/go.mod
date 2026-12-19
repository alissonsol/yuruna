// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4230b6e3-3d62-4051-9890-a6fcd9edaf1b
module download-agent-service

go 1.26.0

toolchain go1.27.4

require (
	golang.org/x/sys v0.50.0
	yuruna.com/framework/runner/extension/extension-sdk v0.0.0
)

replace yuruna.com/framework/runner/extension/extension-sdk => ../extension-sdk
