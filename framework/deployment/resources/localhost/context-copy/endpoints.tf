# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 42e4af3e-6b05-4c65-bcaa-39c39b9036ec
# Reference: https://registry.terraform.io/providers/hashicorp/external/latest/docs/data-sources/data_source
# The external programs derive everything from local DNS APIs; they read
# neither argv nor stdin, so query is the empty object the provider still
# requires on stdin.
data "external" "originalIp" {
  program = [
    "pwsh",
    "./Get-LocalIPv4Address.ps1",
  ]

  query = {}
}

data "external" "hostname" {
  program = [
    "pwsh",
    "./Get-LocalIPv4AddressAsHostname.ps1",
  ]

  query = {}
}

locals {
  # frontend and cluster addresses are the same host address on localhost.
  host_ip = data.external.originalIp.result.ip_address
}

output "frontendIP" {
  value = local.host_ip
}

output "clusterIP" {
  value = local.host_ip
}

output "hostname" {
  value = data.external.hostname.result.hostname
}
