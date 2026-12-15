<#PSScriptInfo
.VERSION 2026.12.14
.GUID 426af937-d4d4-455e-a8ad-f831548a296b
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test automation preflight exitcode pester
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
    Guard: a deploy entrypoint that refuses to deploy must exit NON-ZERO.
.DESCRIPTION
    The Set-* entrypoints are launched from guest bash wrappers running under
    `set -euo pipefail`, so the PROCESS exit code is the only signal bash reads.
    A bare `return $false` at script scope leaves that code at 0 -- bash then
    treats a refused deploy as a successful one, the sequence marches on, and the
    real fault resurfaces steps later somewhere else entirely (an unreachable
    endpoint, a `kubectl wait` timeout) with none of the original diagnosis.

    Two guards can refuse before any work happens: the runtime preflight
    (Deploy-Workload) and the root resolution (all three). Both must exit 1.

    Behavioral: run each entrypoint against a project root that cannot resolve
    and assert the process exit code is non-zero and the refusal reason is
    printed at the default logLevel. Structural: assert the guards do not
    regress to `return $false`. Nothing here needs docker or a cluster.
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$repoRoot = (Resolve-Path (Join-Path -Path $here -ChildPath '..' -AdditionalChildPath '..')).Path
$script:autoDir  = Join-Path $repoRoot 'automation'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $script:autoDir 'Yuruna.Globalization.psm1') -Force -DisableNameChecking

}

Describe 'preflight-exit-code' {
    It 'a refused deploy exits non-zero (Deploy-Resource, Publish-Component, Deploy-Workload)' {
        # A project root that cannot resolve: every entrypoint must refuse here,
        # and refusing is only visible to `set -e` as a non-zero exit code. The
        # default logLevel 'Error' silences warnings, so a guard that does not
        # force its warning through refuses with no reason printed. Deploy-Workload
        # refuses at its runtime preflight first where the runtime is not ready.
        $refusalKeys = @{
            'Deploy-Resource'  = @('automation.operator_36db573bfe1ac885')
            'Publish-Component' = @('automation.operator_d040472089a90429')
            'Deploy-Workload'  = @('automation.operator_acfdc6c69e5739b9', 'automation.operator_19fa10611ea08e8b')
        }
        $base = New-YurunaTestTempDir -Prefix 'yuruna-no-such-root'
        try {
            $missingRoot = Join-Path $base 'project'
            foreach ($e in 'Deploy-Resource', 'Publish-Component', 'Deploy-Workload') {
                $script = Join-Path $script:autoDir "$e.ps1"
                $reasons = @($refusalKeys[$e] | ForEach-Object { Format-YurunaOperatorMessage -Key $_ })
                $out = & pwsh -NoProfile -File $script $missingRoot 'localhost' 2>&1 | Out-String
                Assert-True ($LASTEXITCODE -ne 0) `
                    "$e exited $LASTEXITCODE on a refused deploy; bash 'set -e' reads 0 as success and marches on"
                Assert-True (@($reasons | Where-Object { "$out".Contains($_) }).Count -gt 0) `
                    "$e refused without printing its reason at the default logLevel; output: [$out]"
            }
        } finally { Remove-YurunaTestTempDir $base }
    }
    It 'the refusal guards exit 1 rather than returning $false' {
        # `return $false` at script scope does NOT set the process exit code.
        foreach ($e in 'Deploy-Resource', 'Publish-Component', 'Deploy-Workload') {
            $src = Get-Content -LiteralPath (Join-Path $script:autoDir "$e.ps1") -Raw
            Assert-True (-not ($src -match '(?m)^\s*if \(-not \$roots\) \{ return \$false \}')) `
                "$e must not return `$false from the root guard -- that exits the process 0"
            Assert-True ($src -match '(?s)if \(-not \$roots\) \{[^}]*\bexit 1\b') `
                "$e root guard must exit 1"
        }
    }
    It 'Deploy-Workload exits 1 when the runtime pre-flight refuses' {
        $src = Get-Content -LiteralPath (Join-Path $script:autoDir 'Deploy-Workload.ps1') -Raw
        Assert-True ($src -match '(?s)if \(-not \$runtimeOk\) \{[^}]*\bexit 1\b') `
            'the runtime pre-flight guard must exit 1, not return $false'
    }
    It 'Deploy-Workload reads the pre-flight verdict as the LAST object, not the whole capture' {
        # Test-Runtime streams its docker images/containers tables to stdout on the
        # healthy path, so `& Test-Runtime.ps1` yields a collection. Testing the
        # collection for truthiness reads any nonempty table as a pass.
        $src = Get-Content -LiteralPath (Join-Path $script:autoDir 'Deploy-Workload.ps1') -Raw
        Assert-True ($src -match '\$runtimeOutput\[-1\]') `
            'the verdict must be taken from the last emitted object'
    }
    It 'Test-Runtime reports its problems on a stream the default logLevel cannot silence' {
        # logLevel 'Error' (the entrypoints' default) silences Information AND
        # Warning; a preflight that reported problems there printed nothing at all.
        $src = Get-Content -LiteralPath (Join-Path $script:autoDir 'Test-Runtime.ps1') -Raw
        Assert-True ($src -match '(?s)if \(\$problems\.Count -gt 0\) \{[^}]*Write-Error') `
            'the PROBLEMS FOUND report must reach the error stream'
    }
    It 'Test-Runtime rejects a tool that is present but not runnable' {
        # A zero-length file with the +x bit satisfies Get-Command and even runs as
        # an empty script under bash (exit 0, no output). The probe must treat "no
        # output" as "not usable", and must not let the execve failure escape raw.
        $src = Get-Content -LiteralPath (Join-Path $script:autoDir 'Test-Runtime.ps1') -Raw
        Assert-True ($src -match 'function Get-ToolProbeOutput') `
            'Test-Runtime must probe tools through the runnable-check helper'
        Assert-True ($src -match "Get-ToolProbeOutput -Name 'helm'") `
            'helm must be probed: every chart deployment shells out to it'
        Assert-True ($src -match "Get-ToolProbeOutput -Name 'mkcert'") `
            'mkcert must be probed through the same helper'
    }
}
