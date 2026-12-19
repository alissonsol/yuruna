<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42370011-0231-4e74-92a9-2c8cee1d8a15
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna pool storage replication drain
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

# See https://yuruna.link/4213a0b3-0012

[CmdletBinding()]
param([string]$HostID = '')

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
# The level the process that started this one resolved (YURUNA_LOG_LEVEL).
Import-Module (Join-Path $PSScriptRoot 'Test.LogLevel.psm1') -DisableNameChecking
Use-LogLevelFromEnv
$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $PSCommandPath

# --- REGION: Fresh-process module imports
# Fresh-process imports: no -Force needed, so the global-module-eviction trap does
# not apply here. The auth extension is loaded via Import-Extension so the
# operator-configured active module is used (not a hard-coded default.psm1).
foreach ($m in @('Test.PoolStorage.psm1', 'Test.StateFile.psm1', 'Test.Config.psm1', 'Test.YurunaDirectory.psm1', 'Test.HostIdentity.psm1', 'Test.Log.psm1', 'Test.Extension.psm1')) {
    $p = Join-Path $here $m
    if (Test-Path -LiteralPath $p) { Import-Module $p -Global -ErrorAction SilentlyContinue }
}
if (Get-Command Import-Extension -ErrorAction SilentlyContinue) {
    try { $null = Import-Extension -Area 'authentication' -RequireSingle } catch { $null = $_ }
}

# --- REGION: Runtime + log dir gate
$runtimeDir = $env:YURUNA_RUNTIME_DIR
$logDir     = $env:YURUNA_LOG_DIR
if ([string]::IsNullOrWhiteSpace($runtimeDir) -or [string]::IsNullOrWhiteSpace($logDir)) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_3990610f59f48a37')
    return
}

# --- REGION: Host identity
if ([string]::IsNullOrWhiteSpace($HostID) -and (Get-Command Get-YurunaHostID -ErrorAction SilentlyContinue)) {
    try { $HostID = [string](Get-YurunaHostID) } catch { $null = $_ }
}
if ([string]::IsNullOrWhiteSpace($HostID)) { $HostID = 'unknown-host' }
if (-not (Test-Path -LiteralPath $runtimeDir)) { New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null }

# --- REGION: Run the worker
try {
    if (Get-Command Invoke-PoolStorageReplication -ErrorAction SilentlyContinue) {
        # Resolve the mode from config so a hand-run honors what the host is
        # configured for. The orchestrator owns the single-instance lock, so nothing
        # here has to (and a lock taken out here would deadlock against it).
        $moveLogs = $false
        $modeCfg = $null
        try {
            $modeCfg = Get-YurunaPoolStorageConfig
            if ($modeCfg) { $moveLogs = [bool]$modeCfg.MoveLogs }
        } catch { Write-Verbose "poolStorage drain: mode resolution failed: $($_.Exception.Message)" }
        # A lease for the run, so the share this run mounts is released when it
        # ends unless a runner cycle or the host service still uses it. The drain
        # mounts through its own checks, which report a failure in its ledger.
        $leased = $modeCfg -and (Enter-PoolStorageMount -Config $modeCfg -Holder 'drain' -RuntimeDir $runtimeDir -NoMount -Confirm:$false)
        try {
            $summary = Invoke-PoolStorageReplication -HostID $HostID -LogDir $logDir -RuntimeDir $runtimeDir `
                -MoveLogs:$moveLogs -SpaceCheck:$moveLogs -Confirm:$false
        } finally {
            if ($leased) { $null = Exit-PoolStorageMount -Config $modeCfg -Holder 'drain' -RuntimeDir $runtimeDir -Confirm:$false }
        }
        if ($summary) {
            $tail = if ($moveLogs) { " moved=$($summary.moved) deleted=$($summary.deleted) spaceShort=$($summary.spaceShort)" } else { '' }
            Write-Information ((Format-YurunaOperatorMessage -Key 'runner.operator_4f22b6f3e5bff59b' -Arguments @{ connectOk = "$($summary.connectOk)"; copied = "$($summary.copied)"; pending = "$($summary.pending)"; tail = "$tail"; error = "$($summary.error)" })) -InformationAction Continue
        }
    }
} catch {
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_458625e945938fdf' -Arguments @{ message = "$($_.Exception.Message)" })
}
