<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42c9e2b4-6f1a-4d7e-9a3b-5e8d2f7c1a60
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test dependency advisory supply-chain pester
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
# Pester supplies Describe/It/Should here. Without it every one of those calls
# raises CommandNotFoundException, the engine keeps going, and the file reaches
# its end and exits 0 -- so a harness that shells this out records a PASS for a
# suite that executed no assertion at all.
if (-not (Get-Command -Name Describe -ErrorAction SilentlyContinue)) {
    Write-Error ("Pester is not available, so this suite cannot run. Install it with " +
                 "'Install-Module Pester -Scope CurrentUser', then re-run with " +
                 "Invoke-Pester -Path '$PSCommandPath'.")
    exit 1
}

<#
.SYNOPSIS
    The stash service must never import the unmaintained openpgp package.
.DESCRIPTION
    Advisory GO-2026-5932 applies to the openpgp package in golang.org/x/crypto.
    The stash service uses only the ssh package from this module. If a service
    imports openpgp, the vulnerability can affect that service. The test fails if
    it finds this import. The services share a module graph. Thus, the test checks
    each Go file in framework/runner/extension except files in vendor directories.

    Run `Invoke-Pester -Path
    framework/runner/modules/Test.UnreachableDependencyGuard.Tests.ps1`.
#>

BeforeAll {
    # framework/runner/modules/<this file> -> framework/runner/modules -> test -> repo root.
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath)))
    $script:ExtensionRoot = Join-Path $script:RepoRoot 'framework/runner/extension'
    $script:GoFiles = @(Get-ChildItem -LiteralPath $script:ExtensionRoot -Recurse -File -Filter '*.go' |
        Where-Object { $_.FullName -notmatch '[\\/]vendor[\\/]' })
    $script:Importers = @($script:GoFiles | Where-Object {
        (Get-Content -LiteralPath $_.FullName -Raw) -match '"golang\.org/x/crypto/openpgp(/[^"]*)?"'
    } | ForEach-Object { $_.FullName.Substring($script:RepoRoot.Length + 1) -replace '\\', '/' })
}

Describe 'the unmaintained openpgp package stays unimported (GO-2026-5932)' {
    It 'scans a non-trivial set of Go files, so an empty result cannot pass by accident' {
        $script:GoFiles.Count | Should -BeGreaterThan 100
    }
    It 'no Go file under framework/runner/extension imports golang.org/x/crypto/openpgp' {
        $script:Importers | Should -BeNullOrEmpty -Because 'openpgp is unmaintained and unsafe by design; an import makes its advisory reachable'
    }
    It 'the stash service still uses golang.org/x/crypto/ssh, so the module pin stays justified' {
        $ssh = Join-Path $script:RepoRoot 'framework/runner/extension/stash-service/server/internal/sshsrv/sshsrv.go'
        (Get-Content -LiteralPath $ssh -Raw) | Should -Match '"golang\.org/x/crypto/ssh"'
    }
}
