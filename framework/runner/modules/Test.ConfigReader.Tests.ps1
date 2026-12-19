<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42306286-6637-4762-aa48-42757ab30e79
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config validator cache snapshot pester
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
    The generic YAML cache keeps case-distinct paths separate and limits
    retained entries. Registered configuration readers use the current
    configuration and template even when a retired snapshot remains.
.DESCRIPTION
    Behavioral tests cover cache lookup, FIFO eviction, direct document
    reads and fail-soft schema validation. AST guards pin the cache bound
    and the validator's use of the shared YAML reader.
#>

BeforeAll {
$here         = Split-Path -Parent $PSCommandPath
$configMod    = Join-Path $here 'Test.Config.psm1'
$script:validatorMod = Join-Path $here 'Test.ConfigValidator.psm1'
Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module $configMod -Force
if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
    Import-Module powershell-yaml -ErrorAction SilentlyContinue
}

# --- REGION: https://yuruna.link/42d69dfa-0015
function Get-FileAst {
    param([string]$Path)
    return Get-YurunaTestFileAst -Path $Path
}
function Get-CommandInvokeCount {
    param($Ast, [string]$Name)
    return (Get-YurunaTestCommandCallCount -Ast $Ast -CommandName $Name)
}
function Get-BoundComparisonCount {
    # A real "-gt" comparison node whose left is the order-list Count and right is the cap,
    # so a match in a comment or string literal cannot satisfy it.
    param($Ast)
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.BinaryExpressionAst] -and
        $n.Operator -eq [System.Management.Automation.Language.TokenKind]::Igt -and
        $n.Left.Extent.Text -like '*TestConfigCacheOrder*Count*' -and
        $n.Right.Extent.Text -like '*TestConfigCacheMax*'
    }, $true)).Count
}

}

Describe 'Read-TestConfig cache is case-sensitive (Ordinal) and FIFO-bounded' {
    It 'keys the cache with an Ordinal comparer (case-distinct paths do not collide)' {
        # The default @{} literal is case-insensitive: 'x' and 'X' would collapse to one
        # slot, which on a case-sensitive file system is two different files.
        $count = & (Get-Module Test.Config) {
            Clear-TestConfigCache -Confirm:$false
            try {
                $script:TestConfigCache['x'] = 1
                $script:TestConfigCache['X'] = 2
                $script:TestConfigCache.Count
            } finally { Clear-TestConfigCache -Confirm:$false }
        }
        $count | Should -Be 2
    }

    It 'evicts the oldest entries first (FIFO) and holds the cache at the cap' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $root = New-YurunaTestTempDir -Prefix 'cfgc-fifo'
        try {
            # Point the snapshot writes at the disposable dir too, so the whole run cleans up.
            $env:YURUNA_RUNTIME_DIR = $root
            $max = & (Get-Module Test.Config) { $script:TestConfigCacheMax }
            & (Get-Module Test.Config) { Clear-TestConfigCache -Confirm:$false }
            $paths = New-Object System.Collections.Generic.List[string]
            for ($i = 0; $i -lt ($max + 2); $i++) {
                $f = Join-Path $root ("c$i.yml")
                Set-Content -LiteralPath $f -Value "k: $i" -Encoding utf8
                $paths.Add((Resolve-Path -LiteralPath $f).Path)
                Read-TestConfig -Path $f | Out-Null
            }
            $state = & (Get-Module Test.Config) {
                [pscustomobject]@{
                    Count      = $script:TestConfigCache.Count
                    OrderCount = $script:TestConfigCacheOrder.Count
                    Keys       = @($script:TestConfigCache.Keys)
                    OrderFront = $script:TestConfigCacheOrder[0]
                }
            }
            $state.Count      | Should -Be $max
            $state.OrderCount | Should -Be $max
            $state.Keys | Should -Not -Contain $paths[0]   # oldest evicted
            $state.Keys | Should -Not -Contain $paths[1]
            $state.Keys | Should -Contain $paths[$paths.Count - 1]   # newest survives
            $state.OrderFront | Should -Be $paths[2]        # front is now the third-inserted
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            & (Get-Module Test.Config) { Clear-TestConfigCache -Confirm:$false }
            Remove-YurunaTestTempDir $root
        }
    }

    It 'bounds the cache with a real order.Count -gt max comparison node' {
        (Get-BoundComparisonCount -Ast (Get-FileAst $configMod)) | Should -BeGreaterOrEqual 1
    }
}

# A half-saved edit made the outer runner read no configuration at all, so
# its decisions fell back to defaults -- automatic recovery off among them.
Describe 'A reader that keeps the last configuration that parsed' {
    BeforeEach {
        & (Get-Module Test.Config) { Initialize-TestConfigCacheStore }
        $script:LastGoodPath = Join-Path $TestDrive ('cfg-' + [guid]::NewGuid().ToString('N') + '.yml')
        Set-Content -LiteralPath $script:LastGoodPath -Value "cycle:`n  automaticRepair:`n    enabled: true" -Encoding utf8
    }
    It 'returns the last good parse over a file that no longer parses, and warns once per broken content' {
        $good = Read-TestConfig -Path $script:LastGoodPath -NoCache -LastGoodOnError
        Assert-True ([bool]$good.cycle.automaticRepair.enabled) 'fixture sanity: the good file parses'
        Set-Content -LiteralPath $script:LastGoodPath -Value "cycle: [unclosed" -Encoding utf8
        $warnings = @()
        $kept = Read-TestConfig -Path $script:LastGoodPath -NoCache -LastGoodOnError -WarningVariable +warnings -WarningAction SilentlyContinue
        Assert-True ([bool]$kept.cycle.automaticRepair.enabled) 'the decision keeps the last good value'
        $again = Read-TestConfig -Path $script:LastGoodPath -NoCache -LastGoodOnError -WarningVariable +warnings -WarningAction SilentlyContinue
        Assert-True ([bool]$again.cycle.automaticRepair.enabled) 'and keeps it on the next read'
        Assert-Equal -Expected 1 -Actual @($warnings).Count -Because 'one warning per broken content'
        Assert-True ($null -eq (Read-TestConfig -Path $script:LastGoodPath -NoCache)) 'a reader that did not ask still gets $null'
    }
    It 'keeps it over a root that is not a mapping, and gives $null with no good parse to fall back on' {
        $null = Read-TestConfig -Path $script:LastGoodPath -NoCache -LastGoodOnError
        Set-Content -LiteralPath $script:LastGoodPath -Value "- a list, not a mapping" -Encoding utf8
        Assert-True ([bool](Read-TestConfig -Path $script:LastGoodPath -NoCache -LastGoodOnError -WarningAction SilentlyContinue).cycle.automaticRepair.enabled) 'a list root keeps the last good parse'
        $fresh = Join-Path $TestDrive ('cfg-' + [guid]::NewGuid().ToString('N') + '.yml')
        Set-Content -LiteralPath $fresh -Value "cycle: [unclosed" -Encoding utf8
        Assert-True ($null -eq (Read-TestConfig -Path $fresh -NoCache -LastGoodOnError -WarningAction SilentlyContinue)) 'nothing parsed before: $null'
    }
}

Describe 'Current configuration reads ignore retired snapshot envelopes' {
    BeforeAll {
        Import-Module (Join-Path $here '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
    }
    BeforeEach {
        $script:SavedConfigEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_CONFIG_PATH', 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_CONFIG_PATH = $null
        $script:DocumentRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:CurrentPath = Get-YurunaConfigPath -ID test-config -RepoRoot $script:DocumentRoot
        $script:TemplatePath = Get-YurunaConfigPath -ID test-config -RepoRoot $script:DocumentRoot -Template
        $env:YURUNA_RUNTIME_DIR = Join-Path $script:DocumentRoot 'data/runtime'
        $null = [IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
        $script:OldSnapshot = Join-Path $env:YURUNA_RUNTIME_DIR '.test.config.snapshot.remnant.json'
        $script:OldSnapshotText = @{
            sourcePath = $script:CurrentPath
            publisherPid = 1
            config = @{ repositories = @{ projectUrl = 'file:///retired/project' }; cycle = @{}; hostService = @{} }
        } | ConvertTo-Json -Depth 5 -Compress
        [IO.File]::WriteAllText($script:OldSnapshot, $script:OldSnapshotText)
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedConfigEnvironment
    }

    It 'reads the current document through <Reader> without using or rewriting the envelope' -ForEach @(
        @{ Reader = 'Get-YurunaConfigDocument' }
        @{ Reader = 'Get-YurunaConfigContent' }
        @{ Reader = 'Get-YurunaConfigValue' }
    ) {
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:CurrentPath))
        [IO.File]::WriteAllText($script:CurrentPath, 'repositories: { projectUrl: file:///operator/project }')
        $arguments = @{ Id = 'test-config'; RepoRoot = $script:DocumentRoot }
        $url = switch ($Reader) {
            'Get-YurunaConfigDocument' { (Get-YurunaConfigDocument @arguments).Content.repositories.projectUrl }
            'Get-YurunaConfigContent' { (Get-YurunaConfigContent @arguments -ThrowOnError).repositories.projectUrl }
            'Get-YurunaConfigValue' { (Get-YurunaConfigValue @arguments -Key 'repositories.projectUrl').Value }
        }
        $url | Should -BeExactly 'file:///operator/project'
        [IO.File]::ReadAllText($script:OldSnapshot) | Should -BeExactly $script:OldSnapshotText
        @([IO.Directory]::GetFiles($env:YURUNA_RUNTIME_DIR)).Count | Should -Be 1
    }

    It 'returns no current configuration when only a retired envelope exists' {
        Get-YurunaConfigContent -ID test-config -RepoRoot $script:DocumentRoot | Should -BeNullOrEmpty
        [IO.File]::Exists($script:CurrentPath) | Should -BeFalse
        [IO.File]::ReadAllText($script:OldSnapshot) | Should -BeExactly $script:OldSnapshotText
    }

    It 'returns the template for an absent document when a retired envelope remains' {
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:TemplatePath))
        [IO.File]::WriteAllText($script:TemplatePath, 'repositories: { projectUrl: file:///template/project }')
        $document = Get-YurunaConfigDocument -ID test-config -RepoRoot $script:DocumentRoot
        $document.Exists | Should -BeFalse
        $document.Revision | Should -BeExactly 'absent'
        $document.Content.repositories.projectUrl | Should -BeExactly 'file:///template/project'
        [IO.File]::Exists($script:CurrentPath) | Should -BeFalse
    }
}

Describe 'Test-AgainstSchema parses through the hardened Read-TestConfig' {
    It 'resolves Read-TestConfig when only Test.ConfigValidator is imported (self-loads Test.Config)' {
        Get-Module Test.Config, Test.ConfigValidator, Test.Output, Test.HostGit | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module $script:validatorMod -Force
        (Get-Command Read-TestConfig -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It 'invokes Read-TestConfig from the validator module (no separate parse path)' {
        (Get-CommandInvokeCount -Ast (Get-FileAst $script:validatorMod) -Name 'Read-TestConfig') | Should -BeGreaterOrEqual 1
    }
}

Describe 'Test-AgainstSchema names a nested schema violation' {
    BeforeAll { Import-Module $script:validatorMod -Force }
    It 'reports where a property three levels down breaks the schema' {
        $root = New-YurunaTestTempDir -Prefix 'cfgc-nested'
        try {
            $yaml = Join-Path $root 'nested.yml'
            Set-Content -LiteralPath $yaml -Encoding utf8 -Value "outer:`n  middle:`n    inner:`n      keep: x`n      extra: y"
            $schema = Join-Path $root 'schema.yml'
            Set-Content -LiteralPath $schema -Encoding utf8 -Value ("type: object`nproperties:`n  outer:`n    type: object`n    properties:`n      middle:`n        type: object`n" +
                "        properties:`n          inner:`n            type: object`n            additionalProperties: false`n            properties:`n              keep:`n                type: string")
            Mock -ModuleName Test.ConfigValidator Write-Fail { }
            Mock -ModuleName Test.ConfigValidator Write-Pass { }
            Test-AgainstSchema -Label 'x' -YamlPath $yaml -SchemaPath $schema
            Should -Invoke -ModuleName Test.ConfigValidator Write-Pass -Times 0 -Exactly
            Should -Invoke -ModuleName Test.ConfigValidator Write-Fail -Times 1 -Exactly -ParameterFilter { $Message -match '/outer/middle/inner' }
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'Test-AgainstSchema keeps its fail-soft contract through the reader swap' {
    BeforeAll { Import-Module $script:validatorMod -Force }
    It 'returns without throwing when the YAML file is missing' {
        { Test-AgainstSchema -Label 'x' -YamlPath 'C:\does\not\exist-cfgc.yml' -SchemaPath 'C:\does\not\exist-schema.yml' } |
            Should -Not -Throw
    }
    It 'does not let a non-mapping root escape (Read-TestConfig -ThrowOnError is caught)' {
        $root = New-YurunaTestTempDir -Prefix 'cfgc-bad'
        try {
            $bad    = Join-Path $root 'scalar.yml';  Set-Content -LiteralPath $bad    -Value 'just-a-scalar-string' -Encoding utf8
            $schema = Join-Path $root 'schema.yml';  Set-Content -LiteralPath $schema -Value "type: object"          -Encoding utf8
            { Test-AgainstSchema -Label 'x' -YamlPath $bad -SchemaPath $schema } | Should -Not -Throw
        } finally { Remove-YurunaTestTempDir $root }
    }
}


Describe 'Test-RunnerConfig reports secret states without credential values' {
    BeforeAll {
        $script:SecretCheckRoot = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
        Import-Module (Join-Path $script:SecretCheckRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:SecretCheckRoot 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
        $definition = Get-YurunaTestFunctionAst -Path (Join-Path $script:SecretCheckRoot 'operate/Test-RunnerConfig.ps1') `
            -FunctionName 'Get-ConfigSecretForValidation'
        . ([scriptblock]::Create($definition.Extent.Text))

        function Write-InstallerWarning {
            param([string]$Message)
            $script:SecretWarnings.Add($Message)
        }
    }

    It 'warns for a retired GitHub literal on the first validation and masks the rename receipt' {
        $RepoRoot = New-YurunaTestTempDir -Prefix 'config-retired-secret-validation'
        $ConfigPath = Join-Path $RepoRoot 'config/current/test.config.yml'
        $TemplatePath = Join-Path $RepoRoot 'config/template/test.config.yml.template'
        try {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $ConfigPath), (Split-Path -Parent $TemplatePath) -Force
            [IO.File]::WriteAllText($TemplatePath, "repositories:`n  gitHubToken: ''`n")
            $stored = [guid]::NewGuid().ToString('N')
            $original = "repositories:`n  GH_TOKEN: $stored`n"
            [IO.File]::WriteAllText($ConfigPath, $original)
            $script:SecretWarnings = [Collections.Generic.List[string]]::new()
            function Write-Section { }
            function Write-Pass { }
            function Write-Info { }
            function Write-Fail { throw 'Reconciliation failed.' }

            $ast = Get-FileAst (Join-Path $script:SecretCheckRoot 'operate/Test-RunnerConfig.ps1')
            $steps = @($ast.EndBlock.Statements | Where-Object {
                $_.Extent.Text -match 'Get-ConfigSecretForValidation -ID test-config|Update-YurunaConfigDocument -ID test-config'
            })
            $steps.Count | Should -Be 2
            $reports = @( & ([scriptblock]::Create($steps.Extent.Text -join "`n")) 3>&1 )
            $script:SecretWarnings.Count | Should -Be 1
            $script:SecretWarnings[0] | Should -BeLike '*repositories.gitHubToken*github-token*'
            ($script:SecretWarnings[0].Contains($stored)) | Should -BeFalse
            $reports.Count | Should -Be 1
            $reports[0].Message | Should -BeLike '*repositories.GH_TOKEN: <set> -> repositories.gitHubToken: <set>*'
            ($reports[0].Message.Contains($stored)) | Should -BeFalse

            $saved = Get-YurunaConfigDocument -ID test-config -RepoRoot $RepoRoot -Path $ConfigPath
            ($saved.Content.repositories.gitHubToken -ceq $stored) | Should -BeTrue
        } finally { Remove-YurunaTestTempDir $RepoRoot }
    }

    It 'warns for a literal, invalid or missing reference and resolves an existing Resend key' {
        $root = New-YurunaTestTempDir -Prefix 'config-secret-validation'
        $path = Join-Path $root 'config/current/transports.yml'
        $vault = Join-Path $root 'vault/current/vault.yml'
        try {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path), (Split-Path -Parent $vault), `
                (Join-Path $root 'framework/runner/extension/authentication'), (Join-Path $root 'config/template') -Force
            [IO.File]::WriteAllText((Join-Path $root 'config/template/authentication.config.yml.template'), 'active: default')
            [IO.File]::WriteAllText($vault, "users:`n  stored-entry:`n    password: re_validation-fixture`n")
            $script:SecretWarnings = [Collections.Generic.List[string]]::new()

            foreach ($case in @(
                @{ Stored = "''"; State = 'unset'; WarningEntry = ''; Value = $null }
                @{ Stored = 're_inline-fixture'; State = 'literal'; WarningEntry = 'resend-api-key'; Value = 're_inline-fixture' }
                @{ Stored = 'vault:missing-entry'; State = 'dangling'; WarningEntry = 'missing-entry'; Value = $null }
                @{ Stored = "'vault:invalid entry'"; State = 'invalid'; WarningEntry = 'resend-api-key'; Value = $null }
                @{ Stored = '[wrong, shape]'; State = 'invalid'; WarningEntry = 'resend-api-key'; Value = $null }
                @{ Stored = 'vault:stored-entry'; State = 'set'; WarningEntry = ''; Value = 're_validation-fixture' }
            )) {
                $script:SecretWarnings.Clear()
                [IO.File]::WriteAllText($path, "transports:`n  resend:`n    apiKey: $($case.Stored)`n")
                $secret = Get-ConfigSecretForValidation -ID transports -Key 'transports.resend.apiKey' -RepoRoot $root -Path $path
                $secret.State | Should -BeExactly $case.State
                Assert-Equal $case.Value $secret.Value
                if ($case.WarningEntry) {
                    $script:SecretWarnings.Count | Should -Be 1
                    $script:SecretWarnings[0] | Should -BeLike "*transports.resend.apiKey*Set-Password*"
                    $script:SecretWarnings[0] | Should -BeLike "*$($case.WarningEntry)*"
                    $script:SecretWarnings[0] | Should -Not -Match 're_inline-fixture|re_validation-fixture|invalid entry'
                } else {
                    $script:SecretWarnings.Count | Should -Be 0
                }
            }

            [IO.File]::WriteAllText($vault, 'users: [re_corrupt-fixture')
            $script:SecretWarnings.Clear()
            Get-ConfigSecretForValidation -ID transports -Key 'transports.resend.apiKey' -RepoRoot $root -Path $path |
                Should -BeNullOrEmpty
            $script:SecretWarnings.Count | Should -Be 1
            $script:SecretWarnings[0] | Should -BeLike '*transports.resend.apiKey*'
            $script:SecretWarnings[0] | Should -Not -Match 're_corrupt-fixture'

            $manifest = Join-Path $root 'config/current/authentication.config.yml'
            [IO.File]::WriteAllText($manifest, 'active: alternative')
            { Get-YurunaConfigValue -ID transports -Key 'transports.resend.apiKey' -RepoRoot $root -Path $path -ResolveSecret } |
                Should -Throw '*config-secret-resolver-unavailable*'
        } finally { Remove-YurunaTestTempDir $root }
    }
}
