<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e44773-6606-4bbd-98b8-3b7ebd390f80
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host metrics sync pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -version 7

<#
.SYNOPSIS
    Verify live-monitor transaction rollback and preview without contacting a host.
#>
BeforeAll {
    # A candidate must answer --version: the Windows Store alias for python3 resolves
    # as an application yet exits 9009 without running anything.
    $script:Python = @('python3', 'python') | ForEach-Object {
            Get-Command $_ -CommandType Application -ErrorAction SilentlyContinue
        } | Where-Object {
            $version = & $_.Source --version 2>&1
            $LASTEXITCODE -eq 0 -and "$version" -match '^Python 3'
        } | Select-Object -First 1
    Import-Module (Join-Path $PSScriptRoot 'Test.HostSampling.psm1') -Force
}
Describe 'existing monitor update boundaries' {
    It 'validates atomic replacement, idempotence, and rollback against temporary configurations' -Tag 'Host:linux,macos' {
        if ($IsWindows) { Set-ItResult -Skipped -Because 'the sync script imports fcntl, which Python on Windows does not provide.'; return }
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'Python 3 is unavailable on this developer host.'; return }
        $result=Invoke-YurunaHostBoundedCommand -FilePath $script:Python.Source -ArgumentList @((Join-Path $PSScriptRoot '../../../operate/pool/test_sync_host_metrics.py'),'-v') -TimeoutSeconds 20
        $result.Status | Should -Be 'complete'
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'Ran 9 tests'
    }
    It 'previews an explicit proxy without SSH or remote changes' {
        $result=Invoke-YurunaHostBoundedCommand -FilePath (Get-Process -ID $PID).Path -ArgumentList @('-NoLogo','-NoProfile','-File',(Join-Path $PSScriptRoot '../../../operate/pool/Sync-PrometheusHostMetricFilter.ps1'),'-ProxyAddress','192.0.2.1','-WhatIf') -TimeoutSeconds 20
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'What if:.*pool-host Prometheus metric filter'
    }
    It 'resolves the proxy address from the entry point configuration path' {
        $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../../../operate/pool/Sync-PrometheusHostMetricFilter.ps1'))
        $start = $source.IndexOf('# --- REGION: Resolve the proxy address', [StringComparison]::Ordinal)
        $end = $source.IndexOf('# --- REGION: Validate the source', $start, [StringComparison]::Ordinal)
        # The probe keeps the script's depth below the checkout, so a path
        # relative to the script resolves as it does in place.
        $probe = Join-Path $TestDrive 'operate/pool/resolve-proxy-address.ps1'
        $config = Join-Path $TestDrive 'config/current/test.config.yml'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $probe))
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $config))
        [IO.File]::WriteAllText($config, "vmStart:`n  cachingProxyIPAddress: 192.0.2.7`n")
        # Plain-text rendering keeps escape sequences out of the probe's errors;
        # a failure message that carries one cannot be written to the NUnit report.
        $prelude = @'
param([string]$ConfigPath, [string]$ConfigurationModule)
$PSStyle.OutputRendering = 'PlainText'
$ErrorActionPreference = 'Stop'
Import-Module powershell-yaml -ErrorAction Stop
Import-Module $ConfigurationModule -DisableNameChecking
function Resolve-CachingProxyEndpoint { param($ConfigIP, $EnvIP) @{ EffectiveIP = $ConfigIP } }
function Read-CachingProxyState { @{ ipAddress = '' } }
$ProxyAddress = ''
$paths = @{ ConfigPath = $ConfigPath }

'@
        [IO.File]::WriteAllText($probe, $prelude + $source.Substring($start, $end - $start) + "Write-Output `"resolved=`$ProxyAddress`"`n")
        $result = Invoke-YurunaHostBoundedCommand -FilePath (Get-Process -ID $PID).Path -ArgumentList @('-NoLogo', '-NoProfile', '-File', $probe, '-ConfigPath', $config, '-ConfigurationModule', (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1')) -TimeoutSeconds 20
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'resolved=192\.0\.2\.7'
    }
}
