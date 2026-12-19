<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42ad60ed-84b4-4a47-b987-ba4697aa06f2
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config host-service seed new-vm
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
    Every guest seed takes the host-service port from one place, and that
    place behaves the way the seeds assume it does.
.DESCRIPTION
    A New-GuestVM.ps1 bakes the host-service address into its guest seed, so
    every one of them had to answer the same question: which port. Each
    answered it in its own copy of default-8080-then-read-the-config, and the
    copies drifted along four axes -- the variable holding the result, the
    variable holding the path, whether the existence test honored
    -LiteralPath, and whether the file went through the configuration module or was
    parsed raw. The last one was the one with teeth: the raw readers bypassed
    the mtime-and-hash cache and re-parsed test.config.yml on every build.

    The rule here is that a guest builder does not read that config itself.
    Naming either the config path or the hostService key inside a New-GuestVM.ps1
    means a fifth copy has started, which is how the previous ones appeared.

    The behavior tests pin what the seeds depend on. A guest that cannot read
    the config still has to build -- it boots and self-heals its host
    coordinates -- so an absent or unparseable config yields the default port
    rather than an error. And Config comes back beside Port because the
    callers that need the port usually need the document too; returning only
    the port would have left them parsing the same file again, which is the
    duplication this removes rather than a smaller version of it.
#>

BeforeAll {
    $here     = Split-Path -Parent $PSCommandPath
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))

    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
    Import-Module (Join-Path $here 'Test.Config.psm1') -Force -DisableNameChecking

    $script:RepoRoot = $repoRoot
    $script:NewVMScripts = @(
        Get-ChildItem -Path (Join-Path $repoRoot 'framework/host') -Recurse -Filter 'New-GuestVM.ps1' |
            Sort-Object FullName)

    $script:SavedConfigEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_CONFIG_PATH'
    $env:YURUNA_CONFIG_PATH = $null
    $script:TempRoot = New-YurunaTestTempDir -Prefix 'yuruna-statusseed'
    $script:TempConfig = Get-YurunaConfigPath -ID test-config -RepoRoot $script:TempRoot -Default
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $script:TempConfig) -Force
}

AfterAll {
    Restore-YurunaTestEnvironment -Saved $script:SavedConfigEnvironment
    Remove-YurunaTestTempDir $script:TempRoot
}

Describe 'guest builders take the host-service port from one place' {
    It 'finds the guest New-GuestVM.ps1 set' {
        Assert-True ($script:NewVMScripts.Count -ge 20) `
            "expected the full guest set, found $($script:NewVMScripts.Count)"
    }

    It 'reads test.config.yml from no guest directly' {
        $offenders = [Collections.Generic.List[string]]::new()
        foreach ($s in $script:NewVMScripts) {
            $rel = $s.FullName.Substring($script:RepoRoot.Length + 1)
            $n = 0
            foreach ($line in (Get-Content -LiteralPath $s.FullName)) {
                $n++
                if ($line -match 'Get-YurunaHostServiceSeed') { continue }
                # '.hostService' is the config-key read; the -HostServiceIP /
                # -HostServicePort parameter names that pass the resolved values
                # on to the guest bootstrap are the point, not a second copy.
                if ($line -match '(?:test|config[/\\]current)[/\\]test\.config\.yml' -or $line -match '\.hostService') {
                    $offenders.Add("${rel}:${n}  $($line.Trim())")
                }
            }
        }
        Assert-True ($offenders.Count -eq 0) @"
these guests resolve the host-service config themselves instead of calling
Get-YurunaHostServiceSeed, so their port resolution can drift from every
other guest:
$($offenders -join "`n")
"@
    }

    It 'imports Test.Config.psm1 in every guest that calls the seed helper' {
        $missing = [Collections.Generic.List[string]]::new()
        foreach ($s in $script:NewVMScripts) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$null, [ref]$errors)
            if ($errors) { throw "$($s.FullName) does not parse: $($errors[0].Message)" }
            $calls = @($ast.FindAll({
                        param($n)
                        $n -is [System.Management.Automation.Language.CommandAst] -and
                        $n.GetCommandName() -eq 'Get-YurunaHostServiceSeed'
                    }, $true))
            if ($calls.Count -eq 0) { continue }
            $imports = @($ast.FindAll({
                        param($n)
                        $n -is [System.Management.Automation.Language.CommandAst] -and
                        $n.GetCommandName() -eq 'Import-Module' -and
                        $n.Extent.Text -like '*Test.Config.psm1*'
                    }, $true))
            if ($imports.Count -eq 0) {
                $missing.Add($s.FullName.Substring($script:RepoRoot.Length + 1))
            }
        }
        Assert-True ($missing.Count -eq 0) @"
these guests call Get-YurunaHostServiceSeed without importing the module
that defines it, which fails only when that guest is actually built:
$($missing -join "`n")
"@
    }

    It 'exports the seed helper from Test.Config.psm1' {
        Assert-NotNull (Get-Command -Name 'Get-YurunaHostServiceSeed' -ErrorAction SilentlyContinue) `
            'Get-YurunaHostServiceSeed is not exported from framework/runner/modules/Test.Config.psm1'
    }
}

Describe 'the seed helper answers what the guests ask it' {
    It 'takes the port from hostService.port when present' {
        Set-Content -LiteralPath $script:TempConfig -Value "hostService:`n  port: 9999`n"
        $r = Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot
        Assert-StringEqual '9999' $r.Port
    }

    It 'returns the parsed config beside the port' {
        Set-Content -LiteralPath $script:TempConfig -Value "hostService:`n  port: 9999`n"
        $r = Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot
        Assert-NotNull $r.Config 'callers needing pool storage and brand identity read this document'
    }

    It 'falls back to the default when the config omits hostService' {
        Set-Content -LiteralPath $script:TempConfig -Value "somethingElse:`n  x: 1`n"
        $r = Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot
        Assert-StringEqual '8080' $r.Port
    }

    It 'falls back to the default when the config does not parse' {
        Set-Content -LiteralPath $script:TempConfig -Value 'just: a: broken: [[['
        $r = Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot
        Assert-StringEqual '8080' $r.Port
        Assert-Null $r.Config
    }

    It 'falls back to the default when there is no config at all' {
        $bare = New-YurunaTestTempDir -Prefix 'yuruna-statusseed-bare'
        try {
            $r = Get-YurunaHostServiceSeed -RepoRoot $bare
            Assert-StringEqual '8080' $r.Port
            Assert-Null $r.Config 'a guest still builds and self-heals its host coordinates'
        } finally {
            Remove-YurunaTestTempDir $bare
        }
    }

    It 'honors an explicit default port' {
        $bare = New-YurunaTestTempDir -Prefix 'yuruna-statusseed-bare2'
        try {
            Assert-StringEqual '7070' (Get-YurunaHostServiceSeed -RepoRoot $bare -DefaultPort '7070').Port
        } finally {
            Remove-YurunaTestTempDir $bare
        }
    }

    It 'takes the Syzygy service port from syzygyService.port, never from hostService.port' {
        Set-Content -LiteralPath $script:TempConfig -Value "hostService:`n  port: 9999`nsyzygyService:`n  port: 9191`n"
        Assert-StringEqual '9191' (Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot -Service Syzygy).Port
        Assert-StringEqual '9999' (Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot).Port
    }

    It 'falls back to 8081 for the Syzygy service when the config omits it' {
        Set-Content -LiteralPath $script:TempConfig -Value "hostService:`n  port: 9999`n"
        Assert-StringEqual '8081' (Get-YurunaHostServiceSeed -RepoRoot $script:TempRoot -Service Syzygy).Port
    }
}
