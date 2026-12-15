<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42d53dec-e62b-43b1-9917-a2b7d056b852
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Start the Syzygy service: the reference host's HTTP service for joining
    hosts and service VMs.
.DESCRIPTION
    Runs Start-HostService.ps1 -Role Syzygy. The Syzygy service listens on
    syzygyService.port (8081 when unset) and serves only what a joining host
    or a service VM build reads from the Syzygy reference host: /livecheck,
    /syzygy.json, the framework archives and their digest, the Git mirror
    seed, the CA certificate, the joining-host configuration routes and the
    service registration. It is not a pool host: it publishes no runner
    state, so the Yuruna hosts dashboard never lists the Syzygy host. Its state
    lives in <runtime>/syzygy-service/, apart from a host service on 8080.
.PARAMETER Port
    TCP port to listen on. Defaults to syzygyService.port in test.config.yml,
    or 8081 if not configured.
.PARAMETER Restart
    Stop a running Syzygy service before starting a new one.
#>

[CmdletBinding()]
param(
    [int]$Port = 0,
    [switch]$Restart
)

# --- REGION: Dispatch the service operation
& (Join-Path $PSScriptRoot 'Start-HostService.ps1') -Role Syzygy -Port $Port -Restart:$Restart
