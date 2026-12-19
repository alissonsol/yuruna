<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4294865c-194b-42cf-97c1-6dee3c2b9aa4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host macos utm pool config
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
    Copies another pool host's test.config.yml onto this macOS UTM host.

.DESCRIPTION
    Copies and converts the reference host's configuration, preserving local
    secrets and populated mount paths. Reconciles host aliases and vault
    credentials, writes an atomic backup, and validates the result.
    See https://yuruna.link/428405a0-0011 for platform and elevation details.

.PARAMETER ReferenceHost
    Network name or IP address of the host to copy from. Any host platform
    (macos.utm / ubuntu.kvm / windows.hyper-v).

.PARAMETER ReferencePort
    The reference host's service port: the host service (8080, the default)
    of a pool host, or the Syzygy service (8081) of a Syzygy reference host.

.PARAMETER InternalAuthenticationKey
    The internal authentication key used to fetch missing vault credentials.
    Defaults to this host's own vault copy when configured; an interactive
    session prompts as the last resort.

.PARAMETER NonInteractive
    Never prompt; skip anything that would need operator input, with a
    warning.

.PARAMETER SkipValidation
    Skip the final operate/Test-RunnerConfig.ps1 run.

.PARAMETER NoPool
    Sync the reference config but do NOT join the pool: the pool + networkStorage
    nodes are dropped, so this host never mounts the NAS, replicates cycles, or
    registers in the pool set. The caching proxy + repository settings still come
    across (cache reuse is unaffected). For disposable / self-verification hosts.

.EXAMPLE
    ./Sync-HostConfiguration.ps1 -ReferenceHost 192.168.7.12
    ./Sync-HostConfiguration.ps1 -ReferenceHost alius202607a1 -WhatIf
    ./Sync-HostConfiguration.ps1 -ReferenceHost 192.168.7.12 -NoPool   # borrow config, don't join the pool
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingPlainTextForPassword', 'InternalAuthenticationKey',
    Justification = 'The internal authentication key is handled as the plaintext vault stores it; only its HMAC proof crosses the wire.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$ReferenceHost,

    [Parameter()][int]$ReferencePort = 8080,
    [Parameter()][string]$InternalAuthenticationKey = '',
    [switch]$NonInteractive,
    [switch]$SkipValidation,
    [switch]$NoPool,
    [switch]$AllowStaleReference,
    [switch]$AcceptMirrorKey,
    [switch]$RequireReferenceCredential
)

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'
# Sync-HostConfiguration narrates each decision (kept local path, added
# alias, stored credential) via Write-Information; without Continue the
# operator sees none of it.
$InformationPreference = 'Continue'

# --- REGION: Platform guard
if (-not $IsMacOS) {
    throw (Format-YurunaOperatorMessage -Key 'exceptions.host_75249e3feb95694e')
}

# --- REGION: Elevation announcement
# Announce conditional privileged writes without requesting unused credentials.
if (-not $NoPool -and -not $NonInteractive -and -not $WhatIfPreference) {
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_2866f93b528080e2')
}

# --- REGION: Initialize host setup
$RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
Import-Module (Join-Path $RepoRoot 'framework/automation/Yuruna.HostSetup.psm1') -Force
# Only the ShouldProcess switches may reach the bootstrap: its
# -BoundParameters is splatted onto the Install-* helpers, which reject
# this script's own parameters.
$bootstrapParams = @{}
foreach ($k in @('WhatIf', 'Confirm')) {
    if ($PSBoundParameters.ContainsKey($k)) { $bootstrapParams[$k] = $PSBoundParameters[$k] }
}
Initialize-HostSetupModule -RepoRoot $RepoRoot -BoundParameters $bootstrapParams

# --- REGION: Synchronize host configuration
Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.HostConfigSync.psm1') -Force -DisableNameChecking

Sync-HostConfiguration -ReferenceHost $ReferenceHost -ReferencePort $ReferencePort -RepoRoot $RepoRoot `
    -InternalAuthenticationKey $InternalAuthenticationKey -NonInteractive:$NonInteractive -SkipValidation:$SkipValidation -NoPool:$NoPool `
    -AllowStaleReference:$AllowStaleReference -AcceptMirrorKey:$AcceptMirrorKey -RequireReferenceCredential:$RequireReferenceCredential
