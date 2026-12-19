<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4222be5f-22b8-4260-9b7d-89468f29bec6
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna setup disk image pester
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

Describe 'setup preflight disk headroom' {
    BeforeAll {
        $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -DisableNameChecking
        Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        $setupAst = Get-YurunaTestFileAst -Path (Join-Path $repoRoot 'install/Invoke-YurunaSetup.ps1')

        # Throwing stand-ins keep the cases runnable against a Invoke-YurunaSetup.ps1 that
        # lacks these helpers; the Invoke-YurunaSetup.ps1 definitions replace them below.
        function Get-SetupBaseImagePath { throw 'Cache path resolver unavailable' }
        function Get-SetupCachedImageSize { throw 'Cache measurement unavailable' }
        foreach ($name in 'Get-FreeSpaceGiB', 'Get-SetupBaseImagePath', 'Get-SetupCachedImageSize', 'Write-SetupDiskHeadroom') {
            $definition = $setupAst.Find({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
            if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
        }

        $preflight = $setupAst.Find({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Invoke-SetupStep' -and $node.Extent.Text.Contains('Preflight: pwsh, hypervisor')
        }, $true)
        $action = $preflight.CommandElements | Where-Object { $_ -is [Management.Automation.Language.ScriptBlockExpressionAst] }
        $disk = foreach ($statement in $action.ScriptBlock.EndBlock.Statements) {
            if ($statement.Extent.Text.Contains('Write-SetupMemoryHeadroom')) { break }
            if ($statement.Extent.Text -match '\$(?:storageVolumePath|freeGb)\b|\bWrite-SetupDiskHeadroom\b') {
                $statement.Extent.Text
            }
        }
        if (-not $disk) { throw 'Could not locate the installer disk-space check' }
        $script:PreflightDiskCheck = [scriptblock]::Create($disk -join "`n")

        function Write-SetupWarning { param([string]$Message) $script:DiskWarnings.Add($Message) }
        function Write-SetupDetail { param([string]$Message) $null = $Message }
        function Write-SetupVerbose { param([string]$Message) $null = $Message }
        function Format-YurunaOperatorMessage {
            param([string]$Key, [hashtable]$Arguments)
            if ($Key -eq 'automation.operator_d4ecc627a9a631cd') { return "Only $($Arguments.freeGb) GB free. VM images need roughly 40 GB." }
            return "$Key $(($Arguments.Values | Sort-Object) -join ' ')"
        }
        function Import-SetupModule { param([string]$Path) $null = $Path }
        function Get-YurunaConfigPath {
            param([string]$ID, [string]$RepoRoot, [switch]$Template)
            $null = $ID, $RepoRoot, $Template
            return (Join-Path $TestRoot 'test.config.yml.template')
        }
        function Get-YurunaConfigContent { param([string]$ID, [string]$Path) $null = $ID, $Path; $script:DiskConfig }
        function Initialize-YurunaHost { param([string]$RepoRoot, [string]$HostPlatform) $null = $RepoRoot, $HostPlatform }
        function Get-GuestList { param([System.Collections.IDictionary]$Config) $Config.guestSequence }
        function Get-YurunaVMImagePath { param([string]$GuestKey) Join-Path $TestDrive "$GuestKey.iso" }
        function Get-UbuntuExtensionImageInfo {
            param([string]$HostPlatform)
            @{ BaseImageFile = (Join-Path $TestDrive "$HostPlatform.ubuntu.extension.26.qcow2") }
        }
        function Invoke-SetupDiskFixture {
            param([switch]$Worker, [bool]$RunTestGuests = $true, [string]$HostPlatform)
            $isWorker = [bool]$Worker
            $runTests = $RunTestGuests
            $null = $isWorker, $runTests, $HostPlatform
            . $script:PreflightDiskCheck
        }
    }

    BeforeEach {
        $script:DiskWarnings = [Collections.Generic.List[string]]::new()
        $script:FixtureImagePath = Join-Path $TestDrive 'host.ubuntu.kvm.guest.ubuntu.server.24.iso'
        Mock Get-YurunaPathDriveInfo { [pscustomobject]@{ Resolved = $true; MountPoint = $TestDrive; DriveType = 'Fixed' } }
    }

    It 'checks the volume holding the KVM checkout' {
        Mock Get-FreeSpaceGiB { 100 }
        Invoke-SetupDiskFixture -HostPlatform 'host.ubuntu.kvm'
        $checkout = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        Should -Invoke Get-YurunaPathDriveInfo -Exactly -Times 1 -ParameterFilter { $Path -eq $checkout }
    }

    It 'clears the warning at 35.9 GB when a reusable 5 GB image is already cached' {
        Mock Get-FreeSpaceGiB { 35.9 }
        Mock Get-SetupBaseImagePath { $script:FixtureImagePath }
        Mock Get-SetupCachedImageSize { 5GB }

        Invoke-SetupDiskFixture

        $script:DiskWarnings | Should -HaveCount 0
        Should -Invoke Get-SetupCachedImageSize -Exactly -Times 1 -ParameterFilter { $ImagePath -contains $script:FixtureImagePath }
    }

    It 'warns with the remaining estimate when the cache does not cover the shortfall' {
        Mock Get-FreeSpaceGiB { 35.9 }
        Mock Get-SetupBaseImagePath { $script:FixtureImagePath }
        Mock Get-SetupCachedImageSize { 1GB }

        Invoke-SetupDiskFixture

        $script:DiskWarnings | Should -HaveCount 1
        $script:DiskWarnings[0] | Should -Match '\b39(?:[.,]0)?\b'
        $script:DiskWarnings[0] | Should -Not -Match '\b40\b'
    }

    It 'warns about the full estimate when none of the images are cached' {
        Mock Get-FreeSpaceGiB { 35.9 }
        Mock Get-SetupBaseImagePath { $script:FixtureImagePath }
        Mock Get-SetupCachedImageSize { 0 }

        Invoke-SetupDiskFixture

        $script:DiskWarnings | Should -HaveCount 1
        $script:DiskWarnings[0] | Should -Match '\b40\b'
    }

    It 'keeps the check advisory when no free-space reading is available' {
        Mock Get-FreeSpaceGiB { $null }
        Mock Get-SetupBaseImagePath { $script:FixtureImagePath }
        Mock Get-SetupCachedImageSize { 5GB }

        { Invoke-SetupDiskFixture } | Should -Not -Throw

        $script:DiskWarnings | Should -HaveCount 0
    }

    It 'credits test guest images without requesting service images for a Syzygy worker' {
        Mock Get-FreeSpaceGiB { 35.9 }
        Mock Get-SetupBaseImagePath { $script:FixtureImagePath }
        Mock Get-SetupCachedImageSize { 5GB }

        Invoke-SetupDiskFixture -Worker

        Should -Invoke Get-SetupBaseImagePath -Exactly -Times 1 -ParameterFilter { -not $IncludeServices -and $IncludeTestGuests }
    }

    It 'counts a cached file once and ignores missing, empty, and other-volume paths' {
        $root = $TestDrive
        $local = Join-Path $root 'local.iso'
        $other = Join-Path $root 'other.iso'
        $empty = Join-Path $root 'empty.iso'
        $missing = Join-Path $root 'missing.iso'
        [IO.File]::WriteAllBytes($local, [byte[]](1, 2, 3))
        [IO.File]::WriteAllBytes($other, [byte[]](4, 5, 6, 7))
        [IO.File]::WriteAllBytes($empty, [byte[]]@())
        $otherCanonical = (Resolve-YurunaCanonicalPath -Path $other).Path
        Mock Get-YurunaPathDriveInfo { [pscustomobject]@{ Resolved = $true; MountPoint = '/other-volume'; DriveType = 'Fixed' } } -ParameterFilter { $Path -eq $otherCanonical }

        Get-SetupCachedImageSize -ImagePath @($local, $other, $empty, $missing, $local) -MountPoint $root | Should -Be 3
    }

    It 'credits allocated blocks for a sparse cache file' {
        $path = Join-Path $TestDrive 'sparse.qcow2'
        $stream = [IO.File]::Create($path)
        try {
            $stream.WriteByte(1)
            $stream.SetLength(1MB)
        } finally {
            $stream.Dispose()
        }
        $item = Get-Item -LiteralPath $path
        $expected = if ($IsWindows) {
            if ($item.Attributes -band ([IO.FileAttributes]::SparseFile -bor [IO.FileAttributes]::Compressed)) { 0 }
            else { $item.Length }
        } else {
            [Math]::Min($item.Length, 512 * $item.UnixStat.NumberOfBlocks)
        }

        Get-SetupCachedImageSize -ImagePath $path -MountPoint $TestDrive | Should -Be $expected
    }

    It 'looks up only planned test guest images from the <Source>' -TestCases @(
        @{ Source = 'saved config'; HasConfig = $true },
        @{ Source = 'template for a new config'; HasConfig = $false }
    ) {
        param([string]$Source, [bool]$HasConfig)
        $RepoRoot = $TestDrive
        $TestRoot = Join-Path $TestDrive $Source
        $null = [IO.Directory]::CreateDirectory($TestRoot)
        $HostPlatform = 'host.ubuntu.kvm'
        $HostFolderName = 'ubuntu.kvm'
        $ConfigPath = Join-Path $TestRoot 'test.config.yml'
        if ($HasConfig) { [IO.File]::WriteAllText($ConfigPath, '') }
        $expectedConfig = if ($HasConfig) { $ConfigPath } else { Join-Path $TestRoot 'test.config.yml.template' }
        $script:DiskConfig = @{ guestSequence = @('guest.ubuntu.server.24', 'guest.ubuntu.server.24') }
        $null = $RepoRoot, $HostPlatform
        Mock Get-YurunaConfigContent { $script:DiskConfig }

        $paths = @(Get-SetupBaseImagePath -IncludeTestGuests -IncludeServices)

        $paths | Should -HaveCount 2
        $paths | Should -Contain (Join-Path $TestDrive 'guest.ubuntu.server.24.iso')
        $paths | Should -Contain (Join-Path $TestDrive "$HostFolderName.ubuntu.extension.26.qcow2")
        Should -Invoke Get-YurunaConfigContent -Exactly -Times 1 -ParameterFilter { $Path -eq $expectedConfig }
    }
}
