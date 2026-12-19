<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f8ff71-cc4f-4733-9053-e7da990ffeb4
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
    Provides the shared Ubuntu Server release image acquisition workflow.
#>

param(
    [switch]$daily,
    [Parameter(Mandatory)][ValidateSet('24', '26')][string]$Release,
    [Parameter(Mandatory)][string]$GuestScriptRoot,
    [string]$EnvironmentErrorKey
)

# --- REGION: Log level from environment
# Reuse the caller's log module so an in-process fetch preserves its state.
Import-Module (Join-Path $GuestScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $GuestScriptRoot '../../../automation/Yuruna.Common.psm1') -DisableNameChecking
$_logLevelMod = Join-Path $GuestScriptRoot '../../../runner/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }

# --- REGION: Failure records
# See https://yuruna.link/42820e91-000a
# Record named failures before they reach the runner.
Import-Module (Join-Path $GuestScriptRoot '../../modules/Yuruna.HostProvision.psm1') -DisableNameChecking

# --- REGION: Platform guard
if (-not $IsLinux) {
    Write-Error (Format-YurunaOperatorMessage -Key $EnvironmentErrorKey) -ErrorAction Continue
    exit 1
}

# --- REGION: Host architecture
$arch = (& uname -m).Trim()
switch ($arch) {
    'x86_64'  { $hostArch = 'amd64' }
    'aarch64' { $hostArch = 'arm64' }
    default {
        $message = Format-YurunaOperatorMessage -Key 'host.operator_fdfd0961eabd7db1' -Arguments @{ arch = "$arch" }
        Write-YurunaProvisionResult -Kind unsupported -Message $message
        Write-Error $message -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Resolve the image directory
$downloadDir = (Join-Path (Get-YurunaHostDataRoot) 'image/ubuntu.env')

# --- REGION: Import host modules
# The host wrapper supplies cache discovery to the shared image pipeline.
Import-Module -Name (Join-Path (Split-Path -Parent $GuestScriptRoot) 'modules/Yuruna.Host.psm1') -Force
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)) 'modules/Yuruna.UbuntuImage.psm1') -Force

# --- REGION: Download the base image
# See https://yuruna.link/42e220c4-0003
try {
    Save-UbuntuServerImage `
        -ReleaseCodename $(if ($Release -eq '26') { 'resolute' } else { 'noble' }) `
        -Arch $hostArch `
        -DownloadDir $downloadDir `
        -BaseImageName "host.ubuntu.kvm.guest.ubuntu.server.$Release" `
        -PreferDaily:$daily `
        -EmitProxyDiagnosticOnFailure
} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}

# --- REGION: Completion
# Clear a native discovery probe's stale exit code, including on cache hits.
exit 0
