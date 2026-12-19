<#PSScriptInfo
.VERSION 2026.12.18
.GUID 428bdced-5d24-48a9-b128-714be1d253d9
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test caching-proxy-service port pester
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
    Guards that the caching-proxy-service exposed-port set is single-sourced through
    Get-CachingProxyServiceExposedPort, so the three callers cannot drift apart.
.DESCRIPTION
    The parent host-service port-map setup, the inner cycle-start gate, and
    Start-CacheVM's install list all pass the same TCP port set to
    Add-PortForwarding, which is clear-all-first on Windows -- so a port present in one
    list but dropped from another goes dark on the next map. The set now comes
    from one function; these tests pin its contents (fixed service ports plus
    the passed http/https ports) and assert no caller re-inlines the literal
    @(80, 3000, 9302, ...) set that the function replaced.

    The throw-based Assert-* helpers live in the file's BeforeAll, which is the
    scope Pester 5 shares with the It blocks; defining them at script scope
    instead makes every It fail on a missing command rather than on an
    assertion.
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
$script:repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

Import-Module (Join-Path $here 'Test.VMUtility.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue

}

Describe 'caching-proxy-service exposed-port set is single-sourced' {

    It 'exposes Get-CachingProxyServiceExposedPort' {
        Assert-True ($null -ne (Get-Command Get-CachingProxyServiceExposedPort -ErrorAction SilentlyContinue)) 'the helper must be exported'
    }

    It 'returns the fixed service ports (incl. 9400 pool-aggregator-service) plus the passed http/https ports' {
        $r = Get-CachingProxyServiceExposedPort -HttpPort 3128 -HttpsPort 3129
        Assert-Equal -Expected '80,3000,9302,9400,3128,3129' -Actual ($r -join ',')
    }

    It 'defaults the http/https ports to Get-CachingProxyServicePort' {
        $exp = @(80, 3000, 9302, 9400, (Get-CachingProxyServicePort -Scheme http), (Get-CachingProxyServicePort -Scheme https)) -join ','
        Assert-Equal -Expected $exp -Actual ((Get-CachingProxyServiceExposedPort) -join ',')
    }

    It 'no caller re-inlines the fixed @(80, 3000, 9302, ...) port set' {
        foreach ($rel in @('operate/service/Start-HostService.ps1', 'framework/runner/modules/Invoke-InnerRunner.ps1', 'framework/runner/modules/Test.InnerRunner.psm1', 'operate/service/Start-CacheVM.ps1')) {
            $t = Get-Content -Raw -LiteralPath (Join-Path $script:repo $rel)
            Assert-True (-not ($t -match '@\(80,\s*3000,\s*9302,')) "the inline exposed-port set reappeared in $rel -- route it through Get-CachingProxyServiceExposedPort"
        }
    }

    It 'every port-map gate checks the recorded cache VM name' {
        # An unbound -VMName falls back to the standalone literal name, which
        # names no VM on a host whose cache VM is named from its address; the
        # gate would then decide that port forwarders are needed.
        foreach ($rel in @('operate/service/Start-HostService.ps1', 'framework/runner/modules/Test.InnerRunner.psm1')) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:repo $rel), [ref]$null, [ref]$null)
            $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-CacheVMOnExternalNetwork' }, $true))
            Assert-True ($calls.Count -gt 0) "no Test-CacheVMOnExternalNetwork call found in $rel"
            foreach ($call in $calls) {
                $bound = @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'VMName' })
                Assert-True ($bound.Count -eq 1) "Test-CacheVMOnExternalNetwork at ${rel}:$($call.Extent.StartLineNumber) must pass -VMName (Get-CacheVMName)"
            }
        }
    }
}
