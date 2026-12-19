<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e9ac75-3fda-482e-9c3e-944aff26fe2a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host pool config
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
    Copy another pool host's test.config.yml onto THIS host, converted for it.
.DESCRIPTION
    See https://yuruna.link/42010605-0085.
.PARAMETER ReferenceHost
    Network name or IP address of the pool host to copy the config from. Any
    host platform -- converting between them is the point.
.PARAMETER ReferencePort
    The reference host's service port: the host service of a pool host, or
    the Syzygy service of a Syzygy reference host. The per-host script's
    default applies when this is omitted.
.PARAMETER InternalAuthenticationKey
    Internal authentication key, used to fetch a missing vault credential from the
    reference host. The per-host script falls back to this host's own vault copy,
    then to a prompt. On a new host, use operate/lab/Register-LabHost.ps1 with the
    Lab token from the dashboard. If you cannot access the aggregator, use this
    parameter to supply the raw key for direct communication between hosts.
.PARAMETER SaveInternalAuthenticationKey
    Store -InternalAuthenticationKey in THIS host's vault as the internal-auth-key (via the
    Set-InternalAuthenticationKey provisioning) before syncing config, and bounce the host
    service so it takes effect immediately. This is the DEFAULT whenever
    -InternalAuthenticationKey is supplied and the host is joining the pool, so a joined host
    is reachable from the dashboard instead of accepting control only from
    loopback; the switch remains for explicitness.
.PARAMETER UseInternalAuthenticationKeyForThisRunOnly
    Use -InternalAuthenticationKey only for this run and do NOT store it. The host keeps
    loopback-only control. For a host that should not be remotely drivable.
.PARAMETER AllowStaleReference
    Copy from a reference host whose test.config.yml is behind THIS host's
    test.config.yml.template without asking. The sync compares the fetched config
    against the local template first and, when the reference is missing current
    keys, still spells retired ones, or carries keys the schema dropped, it lists
    the differences and asks before overwriting -- copying a half-migrated config
    lands keys silently defaulted here. Under -NonInteractive that check FAILS the
    run instead of prompting, so this switch is what an unattended sync passes once
    the drift is understood.
.PARAMETER NonInteractive
    Never prompt; skip anything needing operator input, with a warning.
.PARAMETER SkipValidation
    Skip the Test-RunnerConfig.ps1 run the per-host script finishes with.
.PARAMETER NoPool
    Sync the reference config but do NOT join the pool (drops the pool +
    networkStorage nodes: no NAS mount, no replication, no pool registration).
    Caching proxy + repository settings still come across, so cache reuse is
    unaffected. For disposable / self-verification hosts (e.g. example/nested.host).
.PARAMETER AcceptMirrorKey
    Enroll a changed Git mirror signing key without asking. The sync prints
    the previous and new fingerprints and asks before enrolling one; under
    -NonInteractive it fails instead, so an unattended join passes this switch
    once the fingerprints are verified.
.PARAMETER RequireReferenceCredential
    Do not accept a networkStorage vault entry the reference host did not supply.
    Without it, an entry already present here survives when nothing can be
    fetched -- right for a host repairing its config, wrong for one converting
    away from standalone, where that entry is the password this host minted for a
    share it used to serve itself. Passed by operate/pool/ConvertTo-PoolWorker.ps1, which
    fails the conversion on an unconverged user.
.PARAMETER RemainingArguments
    Anything not declared here is forwarded to the per-host script verbatim
    (-WhatIf among them), so a parameter added there needs no edit here.
.EXAMPLE
    pwsh operate/lab/Sync-HostConfiguration.ps1 -ReferenceHost 192.168.7.12
.EXAMPLE
    pwsh operate/lab/Sync-HostConfiguration.ps1 -ReferenceHost alius202607a1 -WhatIf
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingPlainTextForPassword', 'InternalAuthenticationKey',
    Justification = 'Forwarded as the plaintext vault stores it, to a per-host script that takes it the same way; only its HMAC proof crosses the wire.')]
# See https://yuruna.link/42010605-0084
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$ReferenceHost,

    # No default values here on purpose: only parameters the operator actually
    # passed are forwarded, so an omitted one reaches the per-host script as
    # omitted and ITS default applies. Restating those defaults here would be a
    # second place for them to drift.
    [Parameter()][int]$ReferencePort,
    [Parameter()][string]$InternalAuthenticationKey,
    [switch]$SaveInternalAuthenticationKey,
    [switch]$UseInternalAuthenticationKeyForThisRunOnly,
    [switch]$NonInteractive,
    [switch]$SkipValidation,
    [switch]$NoPool,
    [switch]$AllowStaleReference,
    [switch]$AcceptMirrorKey,
    [switch]$RequireReferenceCredential,

    [Parameter(ValueFromRemainingArguments)]
    [string[]]$RemainingArguments
)

$ErrorActionPreference = 'Stop'

# --- REGION: Log level from environment
# See https://yuruna.link/42162449-0004
# Honor the caller's logLevel, published as $env:YURUNA_LOG_LEVEL by whatever
# entry point started this script (install/Invoke-YurunaSetup.ps1).
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv

# --- REGION: Shared bootstrap
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'framework/automation/Yuruna.HostRedirect.psm1') -Force -DisableNameChecking

# --- REGION: Elevation check
# See https://yuruna.link/42010605-0083
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'framework/automation/Yuruna.Common.psm1') -Force -DisableNameChecking
$hostTarget = Resolve-YurunaHostScript -ScriptName 'Sync-HostConfiguration.ps1'
if ($hostTarget.RequiresElevation -and $IsWindows -and -not (Test-AdministratorAccess)) {
    throw ("$($hostTarget.RelativePath) requires Administrator, and this session is not elevated. " +
           "Re-run the same command from an elevated PowerShell (Start-Process pwsh -Verb RunAs).")
}

# --- REGION: Common-parameter relay
# See https://yuruna.link/42010605-0082
$extra = @()
if ($PSBoundParameters.ContainsKey('Verbose') -or $VerbosePreference -eq 'Continue') { $extra += '-Verbose' }
if ($PSBoundParameters.ContainsKey('WhatIf'))  { $extra += '-WhatIf' }

# --- REGION: Internal authentication key
# See https://yuruna.link/42010605-0081
$persistToken = -not $UseInternalAuthenticationKeyForThisRunOnly -and -not $NoPool -and
                ($SaveInternalAuthenticationKey -or -not [string]::IsNullOrEmpty($InternalAuthenticationKey))
if ($persistToken) {
    if ([string]::IsNullOrEmpty($InternalAuthenticationKey)) {
        throw "-SaveInternalAuthenticationKey requires -InternalAuthenticationKey (the internal authentication key to store in this host's vault)."
    }
    Import-Module (Join-Path $PSScriptRoot '../../framework/runner/extension/authentication/default.psm1') -Global -Force -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.HostConfigSync.psm1') -Global -Force -DisableNameChecking
    $tokenArgs = @{ InternalAuthenticationKey = $InternalAuthenticationKey; RestartHostService = $true }
    if ($PSBoundParameters.ContainsKey('WhatIf')) { $tokenArgs['WhatIf'] = $PSBoundParameters['WhatIf'] }
    $provision = Set-InternalAuthenticationKey @tokenArgs
    if (-not $WhatIfPreference -and -not $provision.ok) {
        throw "Internal authentication key provisioning failed (keyChanged=$($provision.keyChanged), verified=$($provision.verified))."
    }
}

# --- REGION: Delegate to the per-host script
$forwarded = @(ConvertTo-HostScriptArgument `
    -BoundParameters $PSBoundParameters `
    -RemainingArguments $RemainingArguments `
    -Exclude 'SaveInternalAuthenticationKey', 'UseInternalAuthenticationKeyForThisRunOnly', 'RemainingArguments' `
    -ExtraArgument $extra)

Invoke-YurunaHostScript -ScriptName 'Sync-HostConfiguration.ps1' -ArgumentList $forwarded

exit ([int]$LASTEXITCODE)
