<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42861ba7-21b4-45b8-96e4-6615fceded8a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test service vm build plan adopt outcome pester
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
    Pester coverage for the service VM bring-up pipeline: builder plans that
    run before teardown, the bounded build, adoption of a running guest, the
    one start outcome, and the host-side proof's previous daemon.
.DESCRIPTION
    Pre-teardown plans run from all twelve shipped builders with isolated
    state and injected platform services. Syntax-tree checks retain their
    refusing-input order. Shared state and switch helpers run against
    disposable files and injected probes, without changing the host.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.ServiceStartSource.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $here 'Test.ServiceGuest.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $here 'Test.ExtensionService.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.SeedMedia.psm1') -Force -DisableNameChecking

    function Get-BuilderCommand {
        param($Ast, [string[]]$Name)
        $wanted = $Name
        @($Ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in $wanted }, $true)) |
            Sort-Object { $_.Extent.StartOffset }
    }
    function New-StubBuilder {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Writes a disposable stub script under Pester TestDrive only.')]
        param([string]$Body)
        $path = Join-Path $TestDrive ("builder-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($path, "param([string]`$VMName, [switch]`$AllowPseudoLocale, [switch]`$PlanOnly)`n$Body`n")
        return $path
    }
    function New-IsolatedBuilderPlanFixture {
        <# .SYNOPSIS
            Run the shipped plan with injected platform services and observable fixture state.
        #>
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Writes an isolated builder copy and state under TestDrive only.')]
        param([string]$Builder, [string]$Case)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $state = Join-Path $root 'state'
        [void](New-Item -ItemType Directory -Path $state)
        if ($Case -ne 'absent') {
            foreach ($name in 'private-key', 'public-key', 'vault', 'users', 'cache-state') {
                [IO.File]::WriteAllText((Join-Path $state $name), "$Case fixture $name")
            }
        }
        $sourcePath = Join-Path $script:RepoRoot $Builder
        $source = Get-Content -Raw -LiteralPath $sourcePath
        $ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$null, [ref]$null)
        $bodyStart = $ast.ParamBlock.Extent.EndOffset
        $body = $source.Substring($bodyStart)
        # Native platform admission is supplied by the fixture: WindowsIdentity
        # is unavailable on Linux, and copied KVM plans also run on other hosts.
        # The production plan and its validation remain intact.
        foreach ($statement in @($ast.EndBlock.Statements | Where-Object {
                    $_ -is [Management.Automation.Language.IfStatementAst] -and
                    ($_.Clauses[0].Item1.Extent.Text -match 'WindowsIdentity' -or
                        $_.Clauses[0].Item1.Extent.Text -ceq '-not $IsLinux') } | Sort-Object { $_.Extent.StartOffset } -Descending)) {
            $offset = $statement.Extent.StartOffset - $bodyStart
            $body = $body.Remove($offset, $statement.Extent.Text.Length).Insert($offset, '# Native platform preflight supplied by the fixture.')
        }
        $prefix = @'
$script:FixtureState = '__STATE__'
$script:FixtureCase = '__CASE__'
function Write-FixtureMutation { param($Name); [IO.File]::WriteAllText((Join-Path $script:FixtureState $Name), 'unexpected plan mutation') }
function Import-Module {}
function Use-LogLevelFromEnv {
    [CmdletBinding()]param([switch]$NoTranscript)
    if (-not $NoTranscript) { Write-FixtureMutation 'transcript' }
}
function Format-YurunaOperatorMessage { param($Key, $Arguments); return $Key }
function Get-CimInstance { return [pscustomobject]@{ NumberOfCores = 8 } }
function Assert-HyperVEnabled { return $true }
function Test-Path { return $true }
function New-Item { Write-FixtureMutation 'directories' }
function getent { $global:LASTEXITCODE = 0 }
function setfacl { Write-FixtureMutation 'home-acl' }
function Grant-KvmStorageSearchAccess { Write-FixtureMutation 'storage-acl' }
function Import-Extension { return 'fixture-auth' }
function Resolve-ExtensionAreaDir { return 'fixture-auth' }
function Get-YurunaSshPublicKey {
    [CmdletBinding()]param([switch]$ReadOnly)
    if (-not $ReadOnly) { Write-FixtureMutation 'private-key'; Write-FixtureMutation 'public-key' }
    if ($ReadOnly -and $script:FixtureCase -eq 'absent') { return $null }
    return 'ssh-ed25519 fixture-key'
}
__PASSWORD_FUNCTION__
function Set-Password { Write-FixtureMutation 'vault'; Write-FixtureMutation 'users' }
function Read-CachingProxyState {
    [CmdletBinding()]param([switch]$ReadOnly)
    if (-not $ReadOnly) { Write-FixtureMutation 'cache-state' }
    if ($ReadOnly -and $script:FixtureCase -eq 'corrupt') { throw 'Fixture cache state is corrupt.' }
    if ($script:FixtureCase -in @('existing', 'unsupported proposed value')) { return @{ password = 'fixture-persisted-secret' } }
    return @{ password = '' }
}
function Save-CachingProxyState { Write-FixtureMutation 'cache-state' }
function Get-CachingProxyStatePath {
    [CmdletBinding()]param([switch]$ReadOnly)
    if (-not $ReadOnly) { Write-FixtureMutation 'directories' }
    return (Join-Path $script:FixtureState 'cache-state')
}
function Resolve-GuestHostBinding { return @{ NetworkName = 'default'; HostIp = '192.0.2.1' } }
function Resolve-UtmNetworkMode { return 'Shared' }
function Resolve-HyperVGuestSwitch {
    [CmdletBinding()]param([switch]$ReadOnly)
    if (-not $ReadOnly) { Write-FixtureMutation 'switch' }
    return 'fixture-switch'
}
function Get-GuestReachableHostIP { return '192.0.2.1' }
function Get-YurunaHostServiceSeed { return @{ Port = '8080'; Config = @{} } }
function Get-YurunaPoolSeedValue { Write-FixtureMutation 'host-id'; Write-FixtureMutation 'vault'; return @{} }
function Get-YurunaStashSeedValue { Write-FixtureMutation 'host-id'; Write-FixtureMutation 'vault'; return @{} }
function Resolve-SeedLanguageTag { return 'en-US' }
function Resolve-CachingProxyZotOverride { return @{} }
function Get-ServiceHostnameSeed { return '' }
function Write-SeedDegradation {}
'@
        $passwordFunction = if ($Case -eq 'unsupported provider') {
            @'
function Get-Password {
    [CmdletBinding()]param([string]$Username)
    Write-FixtureMutation 'vault'
    throw 'Mutating unsupported provider must never be called by a plan.'
}
'@
        } elseif ($Case -eq 'unsupported proposed value') {
            @'
function Get-Password {
    [CmdletBinding()]param([string]$Username, [switch]$ReadOnly)
    if (-not $ReadOnly) { Write-FixtureMutation 'vault' }
    return 'fixture-secret'
}
'@
        } else {
            @'
function Get-Password {
    [CmdletBinding()]param([string]$Username, [switch]$ReadOnly, [string]$ProposedSecret)
    if (-not $ReadOnly) { Write-FixtureMutation 'vault'; Write-FixtureMutation 'users' }
    if ($script:FixtureCase -eq 'corrupt') { throw 'Fixture vault is corrupt.' }
    if ($ReadOnly -and $script:FixtureCase -eq 'absent') { return $null }
    if ($PSBoundParameters.ContainsKey('ProposedSecret')) { return $ProposedSecret }
    return 'fixture-secret'
}
'@
        }
        $prefix = $prefix.Replace('__STATE__', $state.Replace("'", "''")).Replace('__CASE__', $Case).
            Replace('__PASSWORD_FUNCTION__', $passwordFunction)
        $path = Join-Path $root $Builder
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force)
        [IO.File]::WriteAllText($path, $ast.ParamBlock.Extent.Text + "`n" + $prefix + "`n" + $body)
        return @{ Path = $path; State = $state }
    }
}

Describe 'service VM builders resolve their plan before anything is torn down' {
    It '<Builder> checks every refusing input, then stops for -PlanOnly, before its teardown' -ForEach @(
        foreach ($platform in 'ubuntu.kvm', 'macos.utm', 'windows.hyper-v') {
            foreach ($service in 'caching-proxy-service', 'stash-service', 'pool-control-service', 'download-agent-service') {
                @{ Builder = "framework/host/$platform/guest.$service/New-GuestVM.ps1"; Platform = $platform; Service = $service }
            }
        }
    ) {
        $path = Join-Path $script:RepoRoot $Builder
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
        Assert-Equal -Expected 0 -Actual @($errors).Count -Because "$Builder parses"
        $param = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'PlanOnly' }
        Assert-True ($null -ne $param) "$Builder takes -PlanOnly"

        $teardownName = @{ 'ubuntu.kvm' = 'Remove-KvmDomainDefinition'; 'macos.utm' = 'Remove-UtmTestVM'; 'windows.hyper-v' = 'Remove-HyperVGuestDefinition' }[$Platform]
        $teardown = @(Get-BuilderCommand -Ast $ast -Name $teardownName)
        Assert-Equal -Expected 1 -Actual $teardown.Count -Because "$Builder tears the prior VM down once"
        $planExit = @($ast.FindAll({ param($n)
                    $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$PlanOnly' -and
                    $null -ne $n.Clauses[0].Item2.Find({ param($child) $child -is [Management.Automation.Language.ExitStatementAst] }, $true) }, $true))
        Assert-Equal -Expected 1 -Actual $planExit.Count -Because "$Builder has one -PlanOnly exit"
        Assert-True ($planExit[0].Clauses[0].Item2.Extent.Text -match 'exit 0') "$Builder exits 0 after an accepted plan"
        Assert-True ($planExit[0].Extent.EndOffset -lt $teardown[0].Extent.StartOffset) "$Builder stops for -PlanOnly before its teardown"

        $network = @{ 'ubuntu.kvm' = 'Resolve-GuestHostBinding'; 'macos.utm' = 'Resolve-UtmNetworkMode'; 'windows.hyper-v' = 'Resolve-HyperVGuestSwitch' }[$Platform]
        foreach ($inputCommand in 'Get-YurunaSshPublicKey', 'Get-Password', $network) {
            $calls = @(Get-BuilderCommand -Ast $ast -Name $inputCommand)
            Assert-True ($calls.Count -ge 1) "$Builder reads $inputCommand"
            Assert-True ($calls[0].Extent.EndOffset -lt $planExit[0].Extent.StartOffset) "$Builder reads $inputCommand in its plan"
        }
        $text = $ast.Extent.Text
        $templateCheck = $text.IndexOf("host.operator_9a1ef2a7551102d0")
        Assert-True ($templateCheck -gt 0 -and $templateCheck -lt $planExit[0].Extent.StartOffset) "$Builder checks its seed templates in its plan"
        $hostDegraded = $text.IndexOf("Write-SeedDegradation -VMName `$VMName -Name 'hostAddress'")
        Assert-True ($hostDegraded -gt 0 -and $hostDegraded -lt $planExit[0].Extent.StartOffset) "$Builder reports an empty host address in its plan"
        # A malformed vmStart.serviceHostnames entry refuses these three seeds. By
        # the time the builder renders, its Start has removed the cache VM or
        # withdrawn the service's advertisement, so the plan reads the names.
        if ($Service -ne 'pool-control-service') {
            $names = @(Get-BuilderCommand -Ast $ast -Name 'Get-ServiceHostnameSeed')
            Assert-True ($names.Count -ge 1) "$Builder reads the service hostnames"
            Assert-True ($names[0].Extent.EndOffset -lt $planExit[0].Extent.StartOffset) "$Builder reads the service hostnames in its plan"
        }

        # Every later step that can still refuse the build runs before teardown too.
        foreach ($prepare in 'Assert-YurunaBaseImage', 'New-CloudInitUserData', 'ConvertTo-CloudInitServiceSeed', 'Get-YurunaConfigServiceSeedMaterial', 'Get-YurunaProxyCA') {
            foreach ($call in @(Get-BuilderCommand -Ast $ast -Name $prepare)) {
                Assert-True ($call.Extent.EndOffset -lt $teardown[0].Extent.StartOffset) "$Builder runs $prepare before its teardown"
            }
        }
        if ($Service -ne 'caching-proxy-service') {
            $aggregator = $text.IndexOf("Write-SeedDegradation -VMName `$VMName -Name 'aggregatorUrl'")
            Assert-True ($aggregator -gt $planExit[0].Extent.EndOffset -and $aggregator -lt $teardown[0].Extent.StartOffset) "$Builder reports an unresolved aggregator before its teardown"
        }
        if ($Builder -eq 'framework/host/ubuntu.kvm/guest.caching-proxy-service/New-GuestVM.ps1') {
            $empty = $text.IndexOf("host.operator_a32e7c960a5619ec")
            Assert-True ($empty -gt 0 -and $empty -lt $planExit[0].Extent.StartOffset) 'the KVM proxy refuses an unresolved network in its plan'
        }
    }

    It '<Builder> refuses a malformed service hostname in its plan' -ForEach @(
        foreach ($platform in 'ubuntu.kvm', 'macos.utm', 'windows.hyper-v') {
            foreach ($service in 'caching-proxy-service', 'stash-service', 'download-agent-service') {
                @{ Builder = "framework/host/$platform/guest.$service/New-GuestVM.ps1" }
            }
        }
    ) {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $Builder), [ref]$null, [ref]$null)
        $names = @(Get-BuilderCommand -Ast $ast -Name 'Get-ServiceHostnameSeed')
        Assert-True ($names.Count -ge 1) "$Builder reads the service hostnames"
        # The builder's own statement, so a catch that swallowed the refusal fails here.
        $statement = $names[0]
        while ($statement.Parent -and $statement.Parent -isnot [Management.Automation.Language.NamedBlockAst]) { $statement = $statement.Parent }
        $module = Join-Path $script:RepoRoot 'framework/runner/modules/Test.ExtensionService.psm1'
        # The comma-joined form of the daemon's flag is one entry, and no name.
        $stub = New-StubBuilder ("`$ErrorActionPreference = 'Stop'`nImport-Module '$module' -DisableNameChecking`n" +
            "`$tc = [ordered]@{ vmStart = [ordered]@{ serviceHostnames = @('cache.lab,stash.lab') } }`n" +
            "$($statement.Extent.Text)`nexit 0")
        $plan = Invoke-ServiceGuestBuildCheck -BuilderPath $stub -VMName 'fixture-vm' 6>$null
        Assert-Equal -Expected $false -Actual $plan.Ok -Because "$Builder refuses the plan"
    }
}

Describe 'KVM service builders grant search access after the read-only plan' {
    It '<Builder> makes <ExpectedCalls> storage ACL calls when PlanOnly is <PlanOnly>' -ForEach @(
        foreach ($service in 'caching-proxy-service', 'stash-service', 'pool-control-service', 'download-agent-service') {
            foreach ($preview in $true, $false) {
                @{ Builder = "framework/host/ubuntu.kvm/guest.$service/New-GuestVM.ps1"; PlanOnly = $preview; ExpectedCalls = [int](-not $preview) }
            }
        }
    ) {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $Builder), [ref]$null, [ref]$null)
        $grants = @(Get-BuilderCommand -Ast $ast -Name 'Grant-KvmStorageSearchAccess')
        if ($PlanOnly) {
            $planExit = $ast.Find({ param($n)
                    $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$PlanOnly' -and
                    $null -ne $n.Clauses[0].Item2.Find({ param($child) $child -is [Management.Automation.Language.ExitStatementAst] }, $true)
                }, $true)
            $planExit | Should -Not -BeNullOrEmpty
            @($grants | Where-Object { $_.Extent.StartOffset -lt $planExit.Extent.EndOffset }) | Should -HaveCount $ExpectedCalls
        } else {
            $grants | Should -HaveCount $ExpectedCalls
            $vmDir = Join-Path $TestDrive 'data/vms/fixture'
            function Grant-KvmStorageSearchAccess {
                [CmdletBinding(SupportsShouldProcess)]
                param([string[]]$Directory)
                if ($PSCmdlet.ShouldProcess($Directory -join ', ')) { $Directory }
            }
            . ([scriptblock]::Create($grants[0].Extent.Text)) | Should -BeExactly $vmDir
        }
    }
}

Describe 'KVM storage uses only directory search access' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.KvmStorage.psm1') -Force -DisableNameChecking
        $script:KvmStorageModule = Get-Module Yuruna.KvmStorage
    }

    It 'walks ancestors once for both image and VM directories' {
        $fixtureRoot = Join-Path $TestDrive 'repo/data'
        $paths = @(Get-KvmStorageSearchDirectory -Directory @((Join-Path $fixtureRoot 'image'), (Join-Path $fixtureRoot 'vms')))
        $paths | Should -Contain (Join-Path $TestDrive 'repo')
        $paths | Should -Contain (Join-Path $fixtureRoot 'image')
        $paths | Should -Contain (Join-Path $fixtureRoot 'vms')
        @($paths -ceq $fixtureRoot) | Should -HaveCount 1
    }

    It '<Case>' -ForEach @(
        @{ Case = 'grants only search on a private directory'; Entry = ''; Mask = ''; Preview = $false; Expected = '-m' }
        @{ Case = 'keeps a mask that already permits search'; Entry = ''; Mask = 'rwx'; Preview = $false; Expected = '-n -m' }
        @{ Case = 'preserves an existing broader grant'; Entry = 'r-x'; Mask = 'r-x'; Preview = $false; Expected = '' }
        @{ Case = 'preserves an existing mask that denies search'; Entry = ''; Mask = 'rw-'; Preview = $false; Expected = '' }
        @{ Case = 'preserves the ACL when previewing'; Entry = ''; Mask = ''; Preview = $true; Expected = '' }
    ) {
        $folder = Join-Path $TestDrive 'private VM directory'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $calls = @(& $script:KvmStorageModule {
                param($FixturePath, $FixtureEntry, $FixtureMask, $Preview)
                $fixtureAcl = @(
                    if ($FixtureEntry) { "user:libvirt-qemu:$FixtureEntry" }
                    if ($FixtureMask) { "mask::$FixtureMask" }
                    'other::---'
                )
                function getent { $global:LASTEXITCODE = 0 }
                function getfacl {
                    $target = $args[-1]
                    $global:LASTEXITCODE = 0
                    if ($target -ceq $FixturePath) { $fixtureAcl } else { 'other::r-x' }
                }
                function setfacl {
                    $invocations.Add($args -join ' ')
                    $global:LASTEXITCODE = 0
                }
                function Get-YurunaCurrentOwnerID { @{ Resolved = $true; OwnerId = '1000' } }
                function Get-YurunaPathOwnerID { @{ Resolved = $true; OwnerId = '1000' } }
                $invocations = [Collections.Generic.List[string]]::new()
                Grant-KvmStorageSearchAccess -Directory $FixturePath -WhatIf:$Preview -WarningAction SilentlyContinue
                $invocations
            } $folder $Entry $Mask $Preview)
        if ($Expected) {
            $calls | Should -Be @("$Expected u:libvirt-qemu:--x $folder")
        } else {
            $calls | Should -HaveCount 0
        }
    }
}

Describe 'Read-only caching-proxy state validation' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -Force -DisableNameChecking
    }
    It 'preserves <Case> state while validating its password' -ForEach @(
        @{ Case = 'absent'; Expected = ''; Invalid = $false },
        @{ Case = 'existing'; Expected = 'fixture-secret'; Invalid = $false },
        @{ Case = 'corrupt'; Expected = ''; Invalid = $true },
        @{ Case = 'recoverable backup'; Expected = 'backup-secret'; Invalid = $false },
        @{ Case = 'legacy'; Expected = 'legacy-secret'; Invalid = $false },
        @{ Case = 'nonstring password'; Expected = ''; Invalid = $true }
    ) {
        $runtime = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $path = Join-Path $runtime 'yuruna-caching-proxy-service.yml'
        if ($Case -ne 'absent') {
            [void](New-Item -ItemType Directory -Path $runtime)
            $content = switch ($Case) {
                existing { "password: fixture-secret`nipAddress: 192.0.2.25`n" }
                legacy { "password: legacy-secret`nlegacyField: kept`n" }
                'nonstring password' { "password:`n  nested: invalid`n" }
                default { 'password: [' }
            }
            [IO.File]::WriteAllText($path, $content)
            if ($Case -eq 'recoverable backup') { [IO.File]::WriteAllText("$path.backup", "password: backup-secret`n") }
        }
        $before = @(Get-ChildItem -LiteralPath $runtime -File -ErrorAction SilentlyContinue | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            if ($Invalid) {
                $caught = $null
                try { $null = Read-CachingProxyState -ReadOnly -WarningAction SilentlyContinue } catch { $caught = $_ }
                $caught | Should -Not -BeNullOrEmpty
                $caught.Exception | Should -BeOfType ([IO.InvalidDataException])
            } else {
                (Read-CachingProxyState -ReadOnly -WarningAction SilentlyContinue).password | Should -Be $Expected
            }
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        $after = @(Get-ChildItem -LiteralPath $runtime -File -ErrorAction SilentlyContinue | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        $after | Should -Be $before
        (Test-Path -LiteralPath $runtime) | Should -Be ($Case -ne 'absent')
    }
    It 'retains normal state initialization and corrupt-file recovery' {
        $runtime = Join-Path $TestDrive 'normal-cache-state'
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $null = Read-CachingProxyState
            Test-Path -LiteralPath $runtime | Should -BeTrue
            $path = Join-Path $runtime 'yuruna-caching-proxy-service.yml'
            [IO.File]::WriteAllText($path, 'password: [')
            $null = Read-CachingProxyState -WarningAction SilentlyContinue
            Test-Path -LiteralPath $path | Should -BeFalse
            @(Get-ChildItem -LiteralPath $runtime -Filter '*.corrupt.*').Count | Should -Be 1
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
    It 'preserves existing state when the YAML parser is unavailable and ReadOnly is <Preview>' -ForEach @(
        @{ Preview = $true }, @{ Preview = $false }
    ) {
        $runtime = Join-Path $TestDrive "unavailable-parser-$Preview"
        [void](New-Item -ItemType Directory -Path $runtime)
        $path = Join-Path $runtime 'yuruna-caching-proxy-service.yml'
        [IO.File]::WriteAllText($path, "password: fixture-secret`n")
        [IO.File]::WriteAllText("$path.backup", "password: fixture-backup`n")
        $before = @(Get-ChildItem -LiteralPath $runtime -File | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        Mock -ModuleName Test.CachingProxy Get-Module { return $null } -ParameterFilter { $Name -contains 'powershell-yaml' }
        Mock -ModuleName Test.CachingProxy Import-Module { throw 'fixture parser unavailable' } -ParameterFilter { $Name -contains 'powershell-yaml' }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $caught = $null
            $result = $null
            $warnings = @()
            try {
                $result = Read-CachingProxyState -ReadOnly:$Preview -WarningVariable warnings -WarningAction SilentlyContinue
            } catch { $caught = $_ }
            if ($Preview) {
                $caught | Should -Not -BeNullOrEmpty
                $caught.Exception.Message | Should -Be 'fixture parser unavailable'
                $result | Should -BeNullOrEmpty
                @($warnings).Count | Should -Be 0
            } else {
                $caught | Should -BeNullOrEmpty
                $result.password | Should -Be ''
                @($warnings).Count | Should -Be 1
                [string]$warnings[0] | Should -Match 'fixture parser unavailable'
            }
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        $after = @(Get-ChildItem -LiteralPath $runtime -File | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        $after | Should -Be $before
    }
    It 'refuses an unanswered <Stage> existence probe instead of treating it as missing' -ForEach @(
        @{ Stage = 'primary' }, @{ Stage = 'backup' }
    ) {
        $runtime = Join-Path $TestDrive "denied-probe-$Stage"
        [void](New-Item -ItemType Directory -Path $runtime)
        $path = Join-Path $runtime 'yuruna-caching-proxy-service.yml'
        [IO.File]::WriteAllText($path, 'password: [')
        [IO.File]::WriteAllText("$path.backup", "password: fixture-backup`n")
        $before = @(Get-ChildItem -LiteralPath $runtime -File | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        Mock -ModuleName Test.CachingProxy Test-Path {
            param($LiteralPath)
            return Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath -ErrorAction Stop
        }
        if ($Stage -eq 'primary') {
            Mock -ModuleName Test.CachingProxy Test-Path {
                if ([string]$PesterBoundParameters.ErrorAction -eq 'Stop') { throw [UnauthorizedAccessException]::new('fixture access denied') }
                return $false
            } -ParameterFilter { $LiteralPath -like '*denied-probe-primary*' }
        } else {
            Mock -ModuleName Test.CachingProxy Test-Path {
                if ([string]$PesterBoundParameters.ErrorAction -eq 'Stop') { throw [UnauthorizedAccessException]::new('fixture access denied') }
                return $false
            } -ParameterFilter { $LiteralPath -like '*denied-probe-backup*' -and $LiteralPath -like '*.backup' }
        }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $caught = $null
            try { $null = Read-CachingProxyState -ReadOnly -ErrorAction Continue 2>$null } catch { $caught = $_ }
            $caught | Should -Not -BeNullOrEmpty
            $caught.Exception.Message | Should -Match 'fixture access denied'
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        $after = @(Get-ChildItem -LiteralPath $runtime -File | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        $after | Should -Be $before
    }
    It 'preserves inaccessible <Target> bytes and modes and refuses the state' -ForEach @(
        @{ Target = 'runtime' }, @{ Target = 'primary' }, @{ Target = 'backup' }
    ) {
        $runtime = Join-Path $TestDrive "denied-native-$Target"
        [void](New-Item -ItemType Directory -Path $runtime)
        $path = Join-Path $runtime 'yuruna-caching-proxy-service.yml'
        $content = if ($Target -eq 'backup') { 'password: [' } else { "password: fixture-secret`n" }
        [IO.File]::WriteAllText($path, $content)
        [IO.File]::WriteAllText("$path.backup", "password: fixture-backup`n")
        $hashes = @((Get-FileHash -LiteralPath $path).Hash, (Get-FileHash -LiteralPath "$path.backup").Hash)
        $nativePermission = -not $IsWindows -and [Environment]::UserName -ne 'root'
        if ($nativePermission) {
            [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]256)
            [IO.File]::SetUnixFileMode("$path.backup", [IO.UnixFileMode]256)
            $deniedPath = switch ($Target) { runtime { $runtime }; primary { $path }; backup { "$path.backup" } }
            $deniedMode = [IO.File]::GetUnixFileMode($deniedPath)
            [IO.File]::SetUnixFileMode($deniedPath, [IO.UnixFileMode]0)
        } else {
            if ($Target -eq 'runtime') {
                Mock -ModuleName Test.CachingProxy Test-Path {
                    if ([string]$PesterBoundParameters.ErrorAction -eq 'Stop') { throw [UnauthorizedAccessException]::new('fixture access denied') }
                    return $false
                } -ParameterFilter { $LiteralPath -like '*denied-native-runtime*' }
            } else {
                Mock -ModuleName Test.CachingProxy Get-Content {
                    param($LiteralPath)
                    return Microsoft.PowerShell.Management\Get-Content -LiteralPath $LiteralPath -Raw -ErrorAction Stop
                }
                if ($Target -eq 'primary') {
                    Mock -ModuleName Test.CachingProxy Get-Content {
                        if ([string]$PesterBoundParameters.ErrorAction -eq 'Stop') { throw [UnauthorizedAccessException]::new('fixture access denied') }
                        return $null
                    } -ParameterFilter { $LiteralPath -like '*denied-native-primary*' -and $LiteralPath -notlike '*.backup' }
                } else {
                    Mock -ModuleName Test.CachingProxy Get-Content {
                        if ([string]$PesterBoundParameters.ErrorAction -eq 'Stop') { throw [UnauthorizedAccessException]::new('fixture access denied') }
                        return $null
                    } -ParameterFilter { $LiteralPath -like '*denied-native-backup*' -and $LiteralPath -like '*.backup' }
                }
            }
        }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $caught = $null
            try { $null = Read-CachingProxyState -ReadOnly -ErrorAction Continue 2>$null } catch { $caught = $_ }
            $caught | Should -Not -BeNullOrEmpty
            if ($nativePermission) {
                [int][IO.File]::GetUnixFileMode($deniedPath) | Should -Be 0
                [string]$caught.CategoryInfo.Category | Should -Be 'PermissionDenied'
            } else { $caught.Exception.Message | Should -Match 'fixture access denied' }
        } finally {
            if ($nativePermission) { [IO.File]::SetUnixFileMode($deniedPath, $deniedMode) }
            Restore-YurunaTestEnvironment -Saved $saved
        }
        @((Get-FileHash -LiteralPath $path).Hash, (Get-FileHash -LiteralPath "$path.backup").Hash) | Should -Be $hashes
        if ($nativePermission) {
            [int][IO.File]::GetUnixFileMode($path) | Should -Be 256
            [int][IO.File]::GetUnixFileMode("$path.backup") | Should -Be 256
        }
    }
}

Describe 'A Hyper-V service plan can select a future switch without creating it' {
    It 'makes <ExpectedCalls> switch writes when ReadOnly is <Preview>' -ForEach @(
        @{ Preview = $true; ExpectedCalls = 0 }, @{ Preview = $false; ExpectedCalls = 1 }
    ) {
        foreach ($entry in @(
                @{ Path = 'framework/host/windows.hyper-v/modules/Import-CacheVMHelper.ps1'; Name = 'Initialize-YurunaExternalSwitch' },
                @{ Path = 'framework/host/windows.hyper-v/modules/Import-ServiceGuestHelper.ps1'; Name = 'Resolve-HyperVGuestSwitch' })) {
            $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $entry.Path), [ref]$null, [ref]$null)
            $name = $entry.Name
            $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $script:SwitchWrites = 0
        function Test-WindowsUplinkNotBridgeable { return $false }
        function Get-VMSwitch { return $null }
        function Get-WindowsDefaultIPv4Route { return @{ InterfaceIndex = 7 } }
        function Get-NetAdapter { return @{ InterfaceAlias = 'fixture-ethernet' } }
        function Test-YurunaAdapterUp { return $true }
        function Invoke-HyperVLifecycleCmdlet { $script:SwitchWrites++ }
        function Wait-ExternalSwitchHostIpv4 { return $true }
        function Format-YurunaOperatorMessage { param($Key); return $Key }
        $arguments = @{}
        if ($Preview) { $arguments.ReadOnly = $true }
        Resolve-HyperVGuestSwitch @arguments | Should -Be 'Yuruna-External'
        $script:SwitchWrites | Should -Be $ExpectedCalls
    }
}

Describe 'Every service builder validates its actual plan without changing durable inputs' {
    It '<Builder> preserves <Case> fixture state' -ForEach @(
        foreach ($platform in 'ubuntu.kvm', 'macos.utm', 'windows.hyper-v') {
            foreach ($service in 'caching-proxy-service', 'stash-service', 'pool-control-service', 'download-agent-service') {
                $states = @('absent', 'existing', 'corrupt', 'legacy', 'unsupported provider')
                if ($service -eq 'caching-proxy-service') { $states += 'unsupported proposed value' }
                foreach ($state in $states) {
                    @{ Builder = "framework/host/$platform/guest.$service/New-GuestVM.ps1"; Case = $state; Accepted = $state -notin @('corrupt', 'unsupported provider', 'unsupported proposed value') }
                }
            }
        }
    ) {
        $fixture = New-IsolatedBuilderPlanFixture -Builder $Builder -Case $Case
        $before = @(Get-ChildItem -LiteralPath $fixture.State -File | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        $output = & (Get-Process -ID $PID).Path -NoProfile -NonInteractive -File $fixture.Path -PlanOnly 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
        $after = @(Get-ChildItem -LiteralPath $fixture.State -File | ForEach-Object {
                "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName).Hash)|$($_.LastWriteTimeUtc.Ticks)"
            })
        $after | Should -Be $before -Because 'key, vault, users, state, directory, ACL and switch writes are excluded from a plan'
        if ($Accepted) {
            $exitCode | Should -Be 0 -Because $output
            $output | Should -Match 'host.service_build_plan_accepted'
        } else {
            $exitCode | Should -Not -Be 0 -Because 'unusable input and unsupported safe validation are refused'
            if ($Case -like 'unsupported*') { $output | Should -Match 'host.service_build_plan_auth_readonly_unsupported' }
        }
    }
}

Describe 'Write-SeedDegradation' {
    It 'warns and emits the token line the build collects' {
        $warnings = $null
        $out = @(Write-SeedDegradation -VMName 'fixture-vm' -Name 'aggregatorUrl' -WarningVariable warnings -WarningAction SilentlyContinue)
        Assert-StringEqual -Expected 'YURUNA_SEED_DEGRADED=aggregatorUrl' -Actual ($out -join '|')
        Assert-Equal -Expected 1 -Actual @($warnings).Count
    }
}

Describe 'Invoke-ServiceGuestBuildCheck' {
    It 'runs the builder with -PlanOnly and accepts exit 0' {
        $record = Join-Path $TestDrive 'plan-args.txt'
        $builder = New-StubBuilder "Set-Content -LiteralPath '$record' -Value (`"`$VMName|`$PlanOnly`"); exit 0"
        $result = Invoke-ServiceGuestBuildCheck -BuilderPath $builder -VMName 'fixture-vm' 6>$null
        Assert-True $result.Ok 'an accepted plan'
        Assert-StringEqual -Expected 'fixture-vm|True' -Actual (Get-Content -LiteralPath $record -Raw).Trim()
    }
    It 'refuses with the builder exit code and names the VM' {
        $builder = New-StubBuilder 'exit 3'
        $result = Invoke-ServiceGuestBuildCheck -BuilderPath $builder -VMName 'fixture-vm' 6>$null
        Assert-Equal -Expected $false -Actual $result.Ok
        Assert-Equal -Expected 3 -Actual $result.ExitCode
        Assert-True ($result.Error -like '*fixture-vm*exit 3*') "the refusal names the VM and the exit: $($result.Error)"
    }
    It 'refuses a builder that is not there' {
        $result = Invoke-ServiceGuestBuildCheck -BuilderPath (Join-Path $TestDrive 'absent.ps1') -VMName 'fixture-vm'
        Assert-Equal -Expected $false -Actual $result.Ok
    }
    It 'collects the seed values the plan reports baked empty' {
        $builder = New-StubBuilder "Write-Output 'YURUNA_SEED_DEGRADED=hostAddress'; exit 0"
        $result = Invoke-ServiceGuestBuildCheck -BuilderPath $builder -VMName 'fixture-vm' 6>$null
        Assert-StringEqual -Expected 'hostAddress' -Actual ($result.Degraded -join ',')
    }
}

Describe 'Invoke-YurunaServiceVMBuild bounds and relays the builder' {
    BeforeAll {
        function global:Wait-VMRunning { param($VMName, $TimeoutSeconds) $null = $VMName, $TimeoutSeconds; $true }
        function global:Start-YurunaConfigServiceIfEnabled { param($Config, $StartScript) $null = $Config, $StartScript }
        Mock -ModuleName Test.ServiceGuest Test-YurunaServiceOperationCurrent { $true }
    }
    AfterAll {
        Remove-Item -LiteralPath function:global:Wait-VMRunning, function:global:Start-YurunaConfigServiceIfEnabled -ErrorAction SilentlyContinue
    }
    It 'stops a builder that outlives its bound and classifies the stop' {
        $pidFile = Join-Path $TestDrive 'builder.pid'
        $builder = New-StubBuilder "Set-Content -LiteralPath '$pidFile' -Value `$PID; Start-Sleep -Seconds 60"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-YurunaServiceVMBuild -BuilderPath $builder -HostPlatform 'host.ubuntu.kvm' -VMName 'fixture-vm' -OperationContext @{} -TimeoutSeconds 4 -Confirm:$false 6>$null
        $clock.Stop()
        Assert-Equal -Expected $false -Actual $result.Ok
        Assert-StringEqual -Expected 'build-timeout' -Actual $result.Outcome
        Assert-Equal -Expected 124 -Actual $result.ExitCode
        Assert-True ($clock.Elapsed.TotalSeconds -lt 30) "the bound ended the wait ($($clock.Elapsed.TotalSeconds) s)"
        $builderPid = [int](Get-Content -LiteralPath $pidFile -Raw).Trim()
        Assert-True ($null -eq (Get-Process -ID $builderPid -ErrorAction SilentlyContinue)) 'the builder process is gone'
    }
    It 'relays verbose builder lines, keeps the degradation tokens out of them, and reports a built VM' {
        $builder = New-StubBuilder "Write-Output 'first line'; Write-Output 'YURUNA_SEED_DEGRADED=aggregatorUrl'; Write-Output 'last line'; exit 0"
        $all = @(Invoke-YurunaServiceVMBuild -BuilderPath $builder -HostPlatform 'host.ubuntu.kvm' -VMName 'fixture-vm' -OperationContext @{} -Confirm:$false -Verbose 4>&1)
        $result = $all | Where-Object { $_ -is [hashtable] } | Select-Object -Last 1
        Assert-True $result.Ok 'the build passed'
        Assert-StringEqual -Expected 'built' -Actual $result.Outcome
        Assert-StringEqual -Expected 'aggregatorUrl' -Actual ($result.Degraded -join ',')
        $lines = @($all | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
        Assert-True ($lines -contains 'first line' -and $lines -contains 'last line') "the builder output is relayed: $($lines -join ' / ')"
        Assert-True (-not ($lines -match 'YURUNA_SEED_DEGRADED')) 'the token is not printed'
    }
    It 'passes a failing builder exit code through' {
        $builder = New-StubBuilder 'exit 23'
        $result = Invoke-YurunaServiceVMBuild -BuilderPath $builder -HostPlatform 'host.ubuntu.kvm' -VMName 'fixture-vm' -OperationContext @{} -Confirm:$false 6>$null
        Assert-Equal -Expected 23 -Actual $result.ExitCode
        Assert-StringEqual -Expected 'build-failed' -Actual $result.Outcome
    }
}

Describe 'Invoke-YurunaServiceVMBuilderRun' {
    It 'keeps routine output out of a default run and preserves child warnings without color' {
        # A windowless Windows process can render warnings without escape
        # sequences, so only its prefixed lines identify warnings.
        $warning = if ($IsWindows) { 'download delayed' } else { "download delayed`nretrying with another mirror" }
        $builder = New-StubBuilder ('Write-Output "routine builder detail"; Write-Warning "{0}"; exit 0' -f $warning)
        $saved = Save-YurunaTestEnvironment -Name 'NO_COLOR', 'TERM'
        try {
            $env:NO_COLOR = '1'
            $env:TERM = 'dumb'
            $records = @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' 3>&1 4>&1 6>&1)
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        ($records | Where-Object { $_ -is [hashtable] }).Ok | Should -BeTrue
        $warnings = @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $warnings.Count | Should -Be 1
        ($warnings[0].Message -replace '\r\n', "`n") | Should -Be $warning
        ($records -join "`n") | Should -Not -Match 'routine builder detail'
    }

    It 'relays complete CRLF lines and split terminators without carriage returns or seed tokens' {
        $builder = New-StubBuilder 'exit 0'
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler)
            & $OutputHandler "first line`r`nYURUNA_SEED_DEGRADED=aggregatorUrl`r" 'stdout'
            & $OutputHandler "`nlast line`r`n" 'stdout'
            & $OutputHandler "diagnostic`r`n" 'stderr'
            [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 0 }
        }
        $all = @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' -Verbose 4>&1 6>&1)
        $result = $all | Where-Object { $_ -is [hashtable] } | Select-Object -Last 1
        $lines = @($all | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
        $errors = @($all | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        Assert-True $result.Ok 'the builder succeeded'
        Assert-StringEqual -Expected 'aggregatorUrl' -Actual ($result.Degraded -join ',')
        Assert-StringEqual -Expected 'first line|last line' -Actual ($lines -join '|')
        Assert-StringEqual -Expected 'diagnostic' -Actual ($errors -join '|')
    }

    It 'passes each builder argument after -VMName to the child, a value holding a space included' {
        $builder = Join-Path $TestDrive ("builder-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($builder, "param([string]`$VMName, [string]`$MacAddress, [int]`$MemoryMiB, [string]`$SquidCacheMem, [switch]`$AllowPseudoLocale)`nWrite-Output ('BOUND:{0}|{1}|{2}|{3}|{4}' -f `$VMName, `$MacAddress, `$MemoryMiB, `$SquidCacheMem, [bool]`$AllowPseudoLocale)`n")
        $all = @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' -AllowPseudoLocale -Verbose `
                -BuilderArgument @('-MacAddress', '02:42:42:42:42:42', '-MemoryMiB', '4096', '-SquidCacheMem', '2 GB') 4>&1)
        $result = $all | Where-Object { $_ -is [hashtable] } | Select-Object -Last 1
        $lines = @($all | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
        Assert-True $result.Ok 'the run passed'
        Assert-StringEqual -Expected 'built' -Actual $result.Outcome
        Assert-True ($lines -contains 'BOUND:fixture-vm|02:42:42:42:42:42|4096|2 GB|True') "every argument bound by name: $($lines -join ' / ')"
    }
    It 'refuses a builder that is not there without starting a child' {
        Mock -ModuleName Test.ServiceGuest Invoke-ServiceVMBuilderProcess { throw 'must not start a child' }
        $result = Invoke-YurunaServiceVMBuilderRun -BuilderPath (Join-Path $TestDrive 'absent.ps1') -VMName 'fixture-vm'
        Assert-Equal -Expected $false -Actual $result.Ok
        Assert-StringEqual -Expected 'build-failed' -Actual $result.Outcome
        Assert-Equal -Expected 1 -Actual $result.ExitCode
    }
}

Describe 'Invoke-YurunaServiceVMBuilderRun on a console' {
    # A console that can rewrite a line in place, recorded instead of drawn.
    BeforeAll {
        $script:Console = [pscustomobject]@{ Supported = $true; Events = [Collections.Generic.List[string]]::new() }
        $console = $script:Console
        Set-Item -Path function:global:Test-YurunaProgressLineSupported -Value { $console.Supported }.GetNewClosure()
        Set-Item -Path function:global:Write-YurunaWaitProgress -Value { param([string]$Message, [string]$Mode) $console.Events.Add("$Mode|$Message") }.GetNewClosure()
        Set-Item -Path function:global:Close-YurunaWaitProgress -Value { $console.Events.Add('close') }.GetNewClosure()
        # ESC is spelled out as \e: a failure message holding the raw byte
        # breaks the suite's NUnit report.
        function Split-BuilderRun {
            param([object[]]$Record)
            $escape = { process { ([string]$_).Replace([string][char]27, '\e') } }
            [pscustomobject]@{
                Result = $Record | Where-Object { $_ -is [hashtable] } | Select-Object -Last 1
                Shown  = @($Record | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData } | & $escape)
                Warned = @($Record | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object { $_.Message } | & $escape)
                Detail = @($Record | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message } | & $escape)
                Frames = @($script:Console.Events | Where-Object { $_ -like 'inplace|*' } | ForEach-Object { $_.Substring(8) } | & $escape)
            }
        }
    }
    BeforeEach {
        $script:Console.Supported = $true
        $script:Console.Events.Clear()
    }
    AfterAll {
        Remove-Item -LiteralPath function:global:Test-YurunaProgressLineSupported, function:global:Write-YurunaWaitProgress, function:global:Close-YurunaWaitProgress -ErrorAction SilentlyContinue
    }

    It 'shows only the builder''s warnings and errors, under a transient line of the elapsed time and its latest step' {
        $builder = New-StubBuilder 'exit 0'
        # The warnings are the bytes a child pwsh writes: one color run from the
        # prefix to a reset at the end of the warning's last line, and plain
        # lines under NO_COLOR.
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler)
            & $OutputHandler "Downloading the base image`n" 'stdout'
            & $OutputHandler "`e[33;1mWARNING: one line`e[0m`n" 'stdout'
            & $OutputHandler "`e[33;1mWARNING: first of two`nsecond of two`e[0m`n" 'stdout'
            & $OutputHandler "WARNING: without color`nYURUNA_SEED_DEGRADED=aggregatorUrl`n" 'stdout'
            & $OutputHandler "Creating the VM`n" 'stdout'
            & $OutputHandler "`e[31;1mWrite-Error: `e[31;1mdiagnostic`e[0m`n" 'stderr'
            [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 0 }
        }
        $run = Split-BuilderRun @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' 3>&1 6>&1)
        Assert-True $run.Result.Ok 'the builder succeeded'
        Assert-StringEqual -Expected 'aggregatorUrl' -Actual ($run.Result.Degraded -join ',')
        Assert-StringEqual -Expected 'Write-Error: diagnostic' -Actual ($run.Shown -join '|') -Because 'the error stream is shown with the transport escapes removed'
        Assert-StringEqual -Expected ('one line|first of two{0}second of two|without color' -f [Environment]::NewLine) -Actual ($run.Warned -join '|')
        Assert-Equal -Expected 2 -Actual $run.Frames.Count
        Assert-True ($run.Frames[0] -match "^\d\dm\d\ds  building 'fixture-vm' -- Downloading the base image$") "the first frame: $($run.Frames[0])"
        Assert-True ($run.Frames[1] -match "^\d\dm\d\ds  building 'fixture-vm' -- Creating the VM$") "the second frame: $($run.Frames[1])"
        Assert-StringEqual -Expected 'close' -Actual $script:Console.Events[-1] -Because 'the transient line is gone when the run ends'
    }

    It 'shows the newest 400 hidden lines, and how many came before them, when the build fails' {
        $builder = New-StubBuilder 'exit 0'
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler)
            & $OutputHandler ((1..402 | ForEach-Object { "step $_" }) -join "`n") 'stdout'
            [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 3 }
        }
        $run = Split-BuilderRun @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' 3>&1 6>&1)
        Assert-Equal -Expected 3 -Actual $run.Result.ExitCode
        Assert-Equal -Expected 401 -Actual $run.Shown.Count
        Assert-StringEqual -Expected "(2 earlier lines of $([IO.Path]::GetFileName($builder)) are not shown.)" -Actual $run.Shown[0]
        Assert-StringEqual -Expected 'step 3|step 402' -Actual "$($run.Shown[1])|$($run.Shown[-1])"
    }

    It 'ends the replay of a failed build with the builder''s own error, where it happened' {
        $builder = New-StubBuilder 'exit 0'
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler)
            & $OutputHandler "step 1`nstep 2`n" 'stdout'
            & $OutputHandler "Write-Error: no address in 20 minutes`n" 'stderr'
            [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 1 }
        }
        $run = Split-BuilderRun @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' 3>&1 6>&1)
        Assert-StringEqual -Expected 'Write-Error: no address in 20 minutes|step 1|step 2|Write-Error: no address in 20 minutes' -Actual ($run.Shown -join '|') `
            -Because 'the error shows when it comes, and again after the narration that led to it'
    }

    It 'keeps the transient line''s clock moving while the builder is silent' {
        $builder = New-StubBuilder 'exit 0'
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler, $IdleHandler)
            & $IdleHandler
            & $OutputHandler "Waiting for an address`n" 'stdout'
            & $IdleHandler
            Start-Sleep -Milliseconds 1100
            & $IdleHandler
            [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 0 }
        }
        $run = Split-BuilderRun @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' 3>&1 6>&1)
        Assert-Equal -Expected 3 -Actual $run.Frames.Count -Because 'a silent slice redraws at most once a second'
        Assert-True ($run.Frames[0] -match "^00m00s  building 'fixture-vm'$") "the first frame, before any line: $($run.Frames[0])"
        Assert-True ($run.Frames[2] -match "^00m0[1-9]s  building 'fixture-vm' -- Waiting for an address$") "the redrawn frame: $($run.Frames[2])"
    }

    It 'retires the transient line when the build is stopped' {
        $builder = New-StubBuilder 'exit 0'
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler)
            & $OutputHandler "Creating the VM`n" 'stdout'
            throw 'stopped by the operator'
        }
        { Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' 6>$null } | Should -Throw '*stopped by the operator*'
        Assert-StringEqual -Expected 'close' -Actual $script:Console.Events[-1]
    }

    It 'relays routine builder lines on Verbose <Case>' -ForEach @(
        @{ Case = 'under -Verbose'; Via = 'parameter' }
        @{ Case = 'when the calling script runs with -Verbose'; Via = 'caller' }
        @{ Case = 'where the output cannot be rewritten in place'; Via = 'redirected' }
    ) {
        $builder = New-StubBuilder 'exit 0'
        Mock -ModuleName Test.ServiceGuest Invoke-BoundedNativeCommand {
            param($OutputHandler)
            & $OutputHandler "first line`nsecond line`n" 'stdout'
            [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 0 }
        }
        $script:Console.Supported = $Via -ne 'redirected'
        $record = switch ($Via) {
            'caller' { @(& { $VerbosePreference = 'Continue'; Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' } 4>&1 6>&1) }
            default { @(Invoke-YurunaServiceVMBuilderRun -BuilderPath $builder -VMName 'fixture-vm' -Verbose 4>&1 6>&1) }
        }
        $run = Split-BuilderRun $record
        Assert-StringEqual -Expected 'first line|second line' -Actual ($run.Detail -join '|')
        Assert-Equal -Expected 0 -Actual $run.Shown.Count
        Assert-Equal -Expected 0 -Actual $run.Frames.Count
    }
}

Describe 'Invoke-YurunaServiceVMFailureDiagnostic' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.YurunaDirectory.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.Ssh.psm1') -Global -DisableNameChecking
    }
    It 'shows where the console was captured and how to reach the guest when SSH cannot' {
        # The builder's own console and login lines are hidden on a console, so
        # a failed start names them itself.
        Mock -ModuleName Test.ServiceGuest Initialize-YurunaLogDir { $TestDrive }
        Mock -ModuleName Test.ServiceGuest Invoke-GuestSsh { throw 'ssh: connect to host: Connection refused' }
        Mock -ModuleName Test.ServiceGuest Format-GuestSshDiagnosticHint { "ssh $User@$VMName $Command" }
        Set-Item -Path function:global:Get-VMScreenshot -Value { param($VMName, $OutFile) [IO.File]::WriteAllText($OutFile, "frame for $VMName"); $true }
        try {
            $shown = @(Invoke-YurunaServiceVMFailureDiagnostic -ServiceName 'stash-service' -GuestKey 'guest.stash-service' -User 'stash-admin' -VMName 'fixture-vm' 6>&1 |
                ForEach-Object { "$($_.MessageData)" })
        } finally { Remove-Item -LiteralPath function:global:Get-VMScreenshot -ErrorAction SilentlyContinue }
        $shown | Should -Contain "Guest console captured: $(Join-Path $TestDrive 'stash-service-console_fixture-vm.png')"
        $shown | Should -Contain 'ssh stash-admin@fixture-vm sudo tail -n 120 /var/log/cloud-init-output.log'
    }
}

Describe 'Resolve-YurunaServiceVMAdoption' {
    BeforeAll {
        $script:Hooks = @{
            GetState       = { param($Name) $null = $Name; $script:State }
            ResolveAddress = { param($Name) $null = $Name; $script:Address }
            TestPortOpen   = { param($Address, $Port) $null = $Address, $Port; $script:Serving }
            InvokeInGuest  = { param($Address, $Key, $Account, $Command) $null = $Address, $Key, $Account, $Command
                if ($null -eq $script:CloudInit) { return $null }; @{ output = "YURUNA_CLOUDINIT=$($script:CloudInit)" } }
        }
    }
    It '<Case>' -ForEach @(
        @{ Case = 'rebuilds a VM that is not running'; State = 'stopped'; Address = ''; Serving = $false; CloudInit = $null; Source = $true; Decision = 'rebuild'; Reason = 'vm-not-running (stopped)' }
        @{ Case = 'rebuilds when the driver resolves no live address'; State = 'running'; Address = ''; Serving = $true; CloudInit = $null; Source = $true; Decision = 'rebuild'; Reason = 'no-live-address' }
        @{ Case = 'adopts a guest serving at its live address'; State = 'running'; Address = '192.0.2.40'; Serving = $true; CloudInit = $null; Source = $true; Decision = 'adopt-serving'; Reason = 'serving' }
        @{ Case = 'rebuilds a serving guest whose build is stale'; State = 'running'; Address = '192.0.2.40'; Serving = $true; CloudInit = $null; Source = $false; Decision = 'rebuild'; Reason = 'stale-build' }
        @{ Case = 'adopts a guest that reports cloud-init still running'; State = 'running'; Address = '192.0.2.40'; Serving = $false; CloudInit = 'running'; Source = $true; Decision = 'adopt-building'; Reason = 'building' }
        @{ Case = 'rebuilds a guest whose cloud-init finished without a daemon'; State = 'running'; Address = '192.0.2.40'; Serving = $false; CloudInit = 'error'; Source = $true; Decision = 'rebuild'; Reason = 'not-serving (cloud-init: error)' }
        @{ Case = 'rebuilds a guest that does not answer'; State = 'running'; Address = '192.0.2.40'; Serving = $false; CloudInit = $null; Source = $true; Decision = 'rebuild'; Reason = 'not-serving (guest silent)' }
    ) {
        $script:State = $State; $script:Address = $Address; $script:Serving = $Serving; $script:CloudInit = $CloudInit
        $sourceAnswer = $Source
        $result = Resolve-YurunaServiceVMAdoption -VMName 'fixture-vm' -Port 80 -GuestKey 'guest.fixture' -User 'fixture-admin' `
            -SourceCheck { param($a) $null = $a; $sourceAnswer }.GetNewClosure() @script:Hooks
        Assert-StringEqual -Expected $Decision -Actual $result.Decision
        Assert-StringEqual -Expected $Reason -Actual $result.Reason
        if ($Decision -ne 'rebuild') { Assert-StringEqual -Expected $Address -Actual $result.Address }
    }
}

Describe 'Resolve-YurunaServiceStartOutcome' {
    It '<Case>' -ForEach @(
        @{ Case = 'a serving daemon is confirmed and advertised'; Outcome = 'Ready'; Failure = $false; Wanted = $true; Source = $true; Result = 'confirmed'; Advertise = $true; Exit = 'Ok'; State = 'serving' }
        @{ Case = 'a daemon serving only inside the guest is advertised'; Outcome = 'Unreachable'; Failure = $false; Wanted = $true; Source = $true; Result = 'confirmed'; Advertise = $true; Exit = 'Ok'; State = 'serving' }
        @{ Case = 'a guest still building is confirmed but not advertised'; Outcome = 'StillBuilding'; Failure = $false; Wanted = $true; Source = $true; Result = 'confirmed'; Advertise = $false; Exit = 'Ok'; State = 'building' }
        @{ Case = 'a daemon that never served is failed and not advertised'; Outcome = 'NotServing'; Failure = $true; Wanted = $true; Source = $true; Result = 'failed'; Advertise = $false; Exit = 'Failure'; State = 'not-serving' }
        @{ Case = 'a refused build is failed and not advertised'; Outcome = 'Ready'; Failure = $false; Wanted = $true; Source = $false; Result = 'failed'; Advertise = $false; Exit = 'Failure'; State = 'wrong-build' }
        @{ Case = 'a stop requested during the start wins over a serving daemon'; Outcome = 'Ready'; Failure = $false; Wanted = $false; Source = $true; Result = 'failed'; Advertise = $false; Exit = 'Failure'; State = 'stop-requested' }
    ) {
        $verdict = [pscustomobject]@{ Outcome = $Outcome; IsFailure = $Failure }
        $o = Resolve-YurunaServiceStartOutcome -Verdict $verdict -StillWanted $Wanted -SourceAccepted $Source -Degraded @('hostAddress')
        Assert-StringEqual -Expected $Result -Actual $o.Result
        Assert-Equal -Expected $Advertise -Actual $o.Advertise
        Assert-StringEqual -Expected $Exit -Actual $o.Outcome
        Assert-StringEqual -Expected $State -Actual $o.State
        Assert-StringEqual -Expected 'hostAddress' -Actual ($o.Degraded -join ',') -Because 'degradations never change the result, and are carried for the report'
    }
}

Describe 'Remove-YurunaServiceVMAdvertisement' {
    BeforeAll {
        # Loaded first so the module-scope mocks below replace the real commands
        # the function imports, and no host identity or registration is touched.
        Import-Module (Join-Path $here 'Test.YurunaDirectory.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.Capability.psm1') -Global -DisableNameChecking
        Mock -ModuleName Test.ServiceGuest Get-YurunaHostID { 'fixture-host' }
        Mock -ModuleName Test.ServiceGuest Write-HostRegistrationRecord { $script:Registered++; $true }
    }
    It 'removes the marker and regenerates the registration' {
        $script:Registered = 0
        $runtime = Join-Path $TestDrive 'runtime'
        [void](New-Item -ItemType Directory -Path $runtime)
        [void](Write-ExtensionServiceMarker -ExtensionArea 'stash-service' -RuntimeDir $runtime -Active $true -VMName 'fixture-vm' -HostPlatform 'host.ubuntu.kvm' -HostingMode 'vm')
        Assert-True ($null -ne (Read-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $runtime)) 'the fixture marker exists'
        $removed = Remove-YurunaServiceVMAdvertisement -ExtensionArea 'stash-service' -HostPlatform 'host.ubuntu.kvm' -RepoRoot $script:RepoRoot -RuntimeDir $runtime -Confirm:$false 6>$null
        Assert-True $removed 'nothing remains advertised'
        Assert-True ($null -eq (Read-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $runtime)) 'the marker is gone'
        Assert-Equal -Expected 1 -Actual $script:Registered -Because 'the registration record is regenerated once'
    }
}

Describe 'Stop-ExtensionServiceHostProcess' {
    BeforeEach {
        $script:Child = Start-Process -FilePath (Get-Process -ID $PID).Path -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 120') -PassThru
        $script:ChildStart = [DateTimeOffset]::new($script:Child.StartTime).ToUnixTimeMilliseconds()
    }
    AfterEach {
        if ($script:Child -and -not $script:Child.HasExited) { $script:Child.Kill($true) }
    }
    It 'stops a daemon whose identity still matches' {
        Mock -ModuleName Test.ExtensionService Get-ExtensionServiceHostProcessState { [pscustomobject]@{ Alive = $true; IdentityVerified = $true; Reason = 'verified' } }
        $deployment = [pscustomobject]@{ Pid = $script:Child.Id; ProcessStartUnixMs = $script:ChildStart }
        $r = Stop-ExtensionServiceHostProcess -Deployment $deployment -Area 'pool-control-service' -Confirm:$false
        Assert-True $r.Stopped "the daemon is stopped ($($r.Reason))"
        Assert-Equal -Expected $false -Actual $r.LeftRunning
        Assert-True $r.IdentityVerified 'the identity was verified'
        Assert-StringEqual -Expected '' -Actual $r.StopError
        Assert-True ($script:Child.WaitForExit(5000)) 'the process exited'
    }
    It 'leaves a process it cannot verify alone and reports it' {
        Mock -ModuleName Test.ExtensionService Get-ExtensionServiceHostProcessState { [pscustomobject]@{ Alive = $true; IdentityVerified = $false; Reason = 'name-mismatch' } }
        $deployment = [pscustomobject]@{ Pid = $script:Child.Id; ProcessStartUnixMs = $script:ChildStart }
        $r = Stop-ExtensionServiceHostProcess -Deployment $deployment -Area 'pool-control-service' -Confirm:$false
        Assert-True $r.LeftRunning 'an unverified process is reported as left running'
        Assert-StringEqual -Expected 'name-mismatch' -Actual $r.Reason
        Assert-Equal -Expected $false -Actual $r.IdentityVerified
        Assert-Equal -Expected $false -Actual $script:Child.HasExited
    }
    It 'refuses to stop a reused pid whose start time differs' {
        Mock -ModuleName Test.ExtensionService Get-ExtensionServiceHostProcessState { [pscustomobject]@{ Alive = $true; IdentityVerified = $true; Reason = 'verified' } }
        $deployment = [pscustomobject]@{ Pid = $script:Child.Id; ProcessStartUnixMs = $script:ChildStart - 60000 }
        $r = Stop-ExtensionServiceHostProcess -Deployment $deployment -Area 'pool-control-service' -Confirm:$false
        Assert-True $r.LeftRunning 'the handle recheck refuses a start-time mismatch'
        Assert-True $r.IdentityVerified 'the recorded identity was verified before the handle recheck refused'
        Assert-StringEqual -Expected '' -Actual $r.StopError
        Assert-Equal -Expected $false -Actual $script:Child.HasExited
    }
    It 'carries the error a verified stop raised' {
        Mock -ModuleName Test.ExtensionService Get-ExtensionServiceHostProcessState { [pscustomobject]@{ Alive = $true; IdentityVerified = $true; Reason = 'verified' } }
        Mock -ModuleName Test.ExtensionService Stop-Process { throw 'fixture: access denied' }
        $deployment = [pscustomobject]@{ Pid = $script:Child.Id; ProcessStartUnixMs = $script:ChildStart }
        $r = Stop-ExtensionServiceHostProcess -Deployment $deployment -Area 'pool-control-service' -Confirm:$false
        Assert-True $r.LeftRunning 'a stop that raised leaves the daemon running'
        Assert-Match -Pattern 'access denied' -Actual $r.StopError
        Assert-Equal -Expected $false -Actual $script:Child.HasExited
    }
    It 'reports nothing to stop for a deployment without a pid' {
        $r = Stop-ExtensionServiceHostProcess -Deployment ([pscustomobject]@{ Pid = $null; ProcessStartUnixMs = 0 }) -Area 'pool-control-service' -Confirm:$false
        Assert-Equal -Expected $false -Actual $r.LeftRunning
        Assert-StringEqual -Expected 'no-process' -Actual $r.Reason
    }
}

Describe 'service Start scripts adopt, plan, withdraw and build in that order' {
    It '<Name> keeps a running guest, and plans before it withdraws and builds' -ForEach @(
        @{ Name = 'Start-StashVM.ps1' }, @{ Name = 'Start-PoolControlVM.ps1' }, @{ Name = 'Start-DownloadAgentVM.ps1' }
    ) {
        $path = Join-Path $script:RepoRoot "operate/service/$Name"
        $wrapper = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        Assert-True ($null -ne ($wrapper.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ForceRebuild' })) "$Name takes -ForceRebuild"
        # The order is what the start runs: the shared pipeline with the service's readiness part.
        $ast = Get-YurunaServiceStartAst -Path $path
        $order = foreach ($step in 'Resolve-YurunaServiceVMAdoption', 'Invoke-ServiceGuestBuildCheck', 'Remove-YurunaServiceVMAdvertisement', 'Invoke-YurunaServiceVMBuild') {
            $calls = @(Get-BuilderCommand -Ast $ast -Name $step)
            Assert-Equal -Expected 1 -Actual $calls.Count -Because "$Name calls $step once"
            $calls[0]
        }
        for ($i = 1; $i -lt $order.Count; $i++) {
            Assert-True ($order[$i - 1].Extent.EndOffset -lt $order[$i].Extent.StartOffset) "$Name calls $($order[$i - 1].GetCommandName()) before $($order[$i].GetCommandName())"
        }
        $guard = $ast.Find({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq "`$adoption.Decision -ne 'rebuild'" }, $true)
        Assert-True ($null -ne $guard -and $null -ne $guard.ElseClause) "$Name branches on the adoption decision"
        Assert-True ($guard.ElseClause.Extent.StartOffset -lt $order[1].Extent.StartOffset -and $guard.ElseClause.Extent.EndOffset -gt $order[3].Extent.EndOffset) `
            "$Name plans, withdraws and builds only when it does not adopt"
        $recheck = @(Get-BuilderCommand -Ast $ast -Name 'Test-YurunaServiceOperationCurrent')
        $outcome = @(Get-BuilderCommand -Ast $ast -Name 'Resolve-YurunaServiceStartOutcome')
        $marker = @(Get-BuilderCommand -Ast $ast -Name 'Write-ExtensionServiceMarker', 'Write-DownloadAgentMarker') | Where-Object { $_.Extent.Text -match '-HostingMode .vm.|-BaseUrl \$downloadAgentBaseUrl' }
        Assert-True ($outcome.Count -eq 1) "$Name resolves one outcome"
        $before = @($recheck | Where-Object { $_.Extent.EndOffset -lt $outcome[0].Extent.StartOffset -and $_.Extent.StartOffset -gt $order[3].Extent.EndOffset })
        Assert-True ($before.Count -ge 1) "$Name rechecks for a stop after the build and before it decides the outcome"
        Assert-True (@($marker).Count -ge 1 -and $outcome[0].Extent.EndOffset -lt @($marker)[0].Extent.StartOffset) "$Name decides the outcome before it writes the marker"
        Assert-True (@($marker)[0].Extent.Text -match '-Active \$startOutcome\.Advertise') "$Name advertises only what the outcome allows"
    }

    It 'the shared stop script stops a host process only through the shared identity-verified stop' {
        $path = Join-Path $script:RepoRoot 'operate/service/Stop-ExtensionService.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        Assert-Equal -Expected 1 -Actual @(Get-BuilderCommand -Ast $ast -Name 'Stop-ExtensionServiceHostProcess').Count -Because 'one shared stop'
        Assert-Equal -Expected 0 -Actual @(Get-BuilderCommand -Ast $ast -Name 'Stop-Process', 'Get-Process', 'Get-ExtensionServiceHostProcessState').Count -Because 'no copy of the kill or its identity check'
    }

    It 'the caching proxy plans before its teardown, builds only through the bounded run, and reports a degraded seed' {
        $path = Join-Path $script:RepoRoot 'operate/service/Start-CacheVM.ps1'
        $text = Get-Content -Raw -LiteralPath $path
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $plan = @(Get-BuilderCommand -Ast $ast -Name 'Invoke-ServiceGuestBuildCheck')
        $run = @(Get-BuilderCommand -Ast $ast -Name 'Invoke-YurunaServiceVMBuilderRun')
        $pin = @(Get-BuilderCommand -Ast $ast -Name 'Reset-GuestHostKeyPin')
        Assert-Equal -Expected 1 -Actual $plan.Count -Because 'the proxy plans once'
        Assert-Equal -Expected 1 -Actual $run.Count -Because 'the proxy builds once, through the bounded run'
        $teardown = $text.IndexOf('# --- REGION: Remove existing VM')
        Assert-True ($plan[0].Extent.StartOffset -lt $teardown -and $teardown -lt $run[0].Extent.StartOffset) 'plan, then teardown, then build'
        Assert-True ($pin.Count -eq 1 -and $pin[0].Extent.EndOffset -lt $run[0].Extent.StartOffset) 'the rebuilt guest''s pin is forgotten before the build'
        Assert-True ($run[0].Extent.Text -notmatch '-TimeoutSeconds') 'the build takes the shared bound (YURUNA_SERVICE_VM_BUILD_TIMEOUT_SECONDS)'
        $ready = $text.IndexOf("Write-Output `"== Caching proxy is READY")
        $degraded = $text.IndexOf("'runner.service_start_degraded'")
        Assert-True ($degraded -gt $ready) 'a seed value baked empty is reported when the proxy is ready'
        Assert-True ($text -match '\$cpBuildDegraded = @\(\$cpBuild\.Degraded\)') 'the degraded names come from the build run'
    }

    It 'the host-side proof stops its previous daemon before it launches, and never records a daemon that already exited' {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'operate/service/Start-PoolControlVM.ps1')
        $stop = $text.IndexOf('Stop-ExtensionServiceHostProcess')
        $launch = $text.IndexOf('[Diagnostics.Process]::Start($launch)')
        $exited = $text.IndexOf('if ($proc.HasExited)')
        $marker = $text.IndexOf("-Active `$true -BaseUrl")
        Assert-True ($stop -gt 0 -and $stop -lt $launch) 'the previous daemon is stopped before a new one starts'
        Assert-True ($exited -gt $launch -and $exited -lt $marker) 'a daemon that exited at once is not recorded'
    }
}

Describe 'Stop-ConfigurationService follows the lifecycle opening' {
    It 'answers -WhatIf and changes nothing, its PID file included' {
        $runtime = Join-Path $TestDrive 'config-runtime'
        [void](New-Item -ItemType Directory -Path $runtime)
        $pidFile = Join-Path $runtime 'config-server.pid'
        [IO.File]::WriteAllText($pidFile, '999999')
        $previous = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $null = & (Get-Process -ID $PID).Path -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'operate/service/Stop-ConfigurationService.ps1') -WhatIf 2>&1
            Assert-Equal 0 $LASTEXITCODE -Because 'the script takes -WhatIf, as Stop-HostService does'
        } finally {
            Restore-YurunaTestEnvironment -Saved $previous
        }
        Assert-True (Test-Path -LiteralPath $pidFile) 'a preview leaves the PID file in place'
    }
}

Describe 'Stop-HostService follows the lifecycle opening' {
    It 'changes nothing under -WhatIf, its marker included' {
        $runtime = Join-Path $TestDrive 'status-runtime'
        [void](New-Item -ItemType Directory -Path $runtime)
        $marker = Join-Path $runtime 'host-service.json'
        [IO.File]::WriteAllText($marker, '{}')
        $previous = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $null = & (Get-Process -ID $PID).Path -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'operate/service/Stop-HostService.ps1') -WhatIf
        } finally {
            Restore-YurunaTestEnvironment -Saved $previous
        }
        Assert-True (Test-Path -LiteralPath $marker) 'a preview leaves the marker in place'
    }
}
