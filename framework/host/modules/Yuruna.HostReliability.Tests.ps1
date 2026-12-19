<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4270c5ae-4f32-42b7-a8e4-08bd28d7d218
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host lifecycle pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -version 7
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Fixture commands retain the signatures called by isolated production functions.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Production functions and blocks consume these fixture variables through dynamic scope.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'These test-local stubs isolate file paths and timing from the live host.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'These test-local stubs perform no host mutation.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'The Hyper-V fixture intentionally returns a small hashtable model.')]
[CmdletBinding()]
param()
if (-not (Get-Command Describe -ErrorAction SilentlyContinue)) { throw 'Run this suite with Pester.' }
BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath)))) 'framework/runner/modules/Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
    Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.DriverSource.psm1') -Force -DisableNameChecking
    function Get-SourceFunction {
        param([string]$Path, [string]$Name)
        # A driver root's functions are found in whichever of its files defines them.
        return (Get-YurunaSourceFunction -Path (Join-Path $script:RepoRoot $Path) -Name $Name)
    }
    function Format-YurunaOperatorMessage { param($Key, $Arguments) return $Key }
    # Runs driver functions lifted from source beside stand-ins for what they
    # call, so no hypervisor or host state is touched.
    function Invoke-LiftedDriverFunction {
        param([string]$Driver, [string[]]$Name, [scriptblock]$Stubs, [scriptblock]$Call)
        $source = ($Name | ForEach-Object { Get-SourceFunction -Path "framework/host/$Driver/modules/Yuruna.Host.psm1" -Name $_ }) -join "`n"
        return (& { . $Stubs; . ([scriptblock]::Create($source)); & $Call })
    }
}
Describe 'Hyper-V seed media file names' {
    It 'uses the correct Oscdimg file system for <Label>' -ForEach @(
        @{ Label = 'OEMDRV'; Format = '-j1' }
        @{ Label = 'cidata'; Format = '-n' }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/windows.hyper-v/modules/Yuruna.Host.psm1' 'New-IsoImage')))
        $OscdimgPath = Join-Path $TestDrive 'oscdimg.ps1'
        Set-Content -LiteralPath $OscdimgPath -Value @'
[IO.File]::WriteAllLines($args[1], [string[]]$args)
exit 0
'@
        $source = Join-Path $TestDrive 'seed files'
        $null = New-Item -ItemType Directory -Path $source -Force
        $image = Join-Path $TestDrive "$Label.iso"
        New-IsoImage -SourceDir $source -OutputFile $image -VolumeID $Label
        $arguments = [IO.File]::ReadAllLines($image)
        @($arguments | Where-Object { $_ -in '-n', '-j1' }) | Should -HaveCount 1
        $arguments | Should -Contain $Format
        $arguments | Should -Contain "-l$Label"
    }
}
Describe 'Cache host discovery honors explicit remote topology' {
    It 'uses a reachable explicit cache and refuses an unreachable one on <Platform>' -ForEach @(
        @{ Platform = 'macos.utm' }, @{ Platform = 'windows.hyper-v' }, @{ Platform = 'ubuntu.kvm' }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction "framework/host/$Platform/modules/Yuruna.Host.psm1" 'Resolve-CacheHostIP')))
        function Get-CachingProxyServicePort { return 3128 }
        function Test-IPAddress { param($Address) return $Address -eq '192.0.2.5' }
        function Test-CachingProxyServicePort { return $script:CacheReachable }
        function Get-VM { throw 'Local discovery must not override an explicit pin.' }
        function Get-CacheVMIP { throw 'Local discovery must not override an explicit pin.' }
        function Read-CachingProxyState { throw 'Local discovery must not override an explicit pin.' }
        $prior = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = ' 192.0.2.5 '
            $script:CacheReachable = $true
            Resolve-CacheHostIP | Should -Be '192.0.2.5'
            $script:CacheReachable = $false
            Resolve-CacheHostIP | Should -BeNullOrEmpty
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = 'invalid'
            Resolve-CacheHostIP | Should -BeNullOrEmpty
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
    }
}
Describe 'Cache exposure follows the configured guest network' {
    It 'classifies UTM <Case> without changing host networking' -ForEach @(
        @{ Case = 'bridged attachment'; Present = $true; Readable = $true; Mode = 'Bridged'; Expected = $true },
        @{ Case = 'shared NAT attachment'; Present = $true; Readable = $true; Mode = 'Shared'; Expected = $false },
        @{ Case = 'unknown attachment'; Present = $true; Readable = $true; Mode = 'Unknown'; Expected = $false },
        @{ Case = 'missing network mode'; Present = $true; Readable = $true; Mode = ''; Expected = $false },
        @{ Case = 'unreadable bridged bundle'; Present = $true; Readable = $false; Mode = 'Bridged'; Expected = $false },
        @{ Case = 'missing bundle'; Present = $false; Readable = $false; Mode = ''; Expected = $false }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/macos.utm/modules/Yuruna.Host.psm1' 'Test-CacheVMOnExternalNetwork')))
        function Get-UtmBundleNetwork {
            param($VMName)
            $VMName | Should -Be 'custom-cache'
            if ($Present) { return [pscustomobject]@{ Readable = $Readable; Mode = $Mode } }
            return $null
        }
        function Get-MacDefaultRouteInterface { throw 'The current uplink cannot describe an existing VM.' }
        Test-CacheVMOnExternalNetwork -VMName 'custom-cache' | Should -Be $Expected
    }

    It 'classifies KVM <Case> using the actual first NIC and network definition' -ForEach @(
        @{ Case = 'custom NAT'; Domain = '<interface type="network"><source network="custom-nat"/></interface>'; Network = '<network><forward mode="nat"/></network>'; Expected = $false },
        @{ Case = 'custom routed network'; Domain = '<interface type="network"><source network="custom-route"/></interface>'; Network = '<network><forward mode="route"/></network>'; Expected = $false },
        @{ Case = 'custom isolated network'; Domain = '<interface type="network"><source network="custom-isolated"/></interface>'; Network = '<network><bridge name="virbr7"/></network>'; Expected = $false },
        @{ Case = 'custom host bridge'; Domain = '<interface type="network"><source network="custom-bridge"/></interface>'; Network = '<network><forward mode="bridge"/></network>'; Expected = $true },
        @{ Case = 'a bridge named default'; Domain = '<interface type="network"><source network="default"/></interface>'; Network = '<network><forward mode="bridge"/></network>'; Expected = $true },
        @{ Case = 'reordered network attributes'; Domain = '<interface type="network"><source portgroup="cache" network="custom-bridge"/></interface>'; Network = "<network><forward managed='yes' mode='bridge'/></network>"; Expected = $true },
        @{ Case = 'a direct host bridge NIC'; Domain = '<interface type="bridge"><source bridge="br0"/></interface>'; Network = ''; Expected = $true },
        @{ Case = 'a host bridge NIC without its source'; Domain = '<interface type="bridge"/>'; Network = ''; Expected = $false },
        @{ Case = 'a NAT primary NIC before a bridge'; Domain = '<interface type="network"><source network="custom-nat"/></interface><interface type="bridge"><source bridge="br0"/></interface>'; Network = '<network><forward mode="nat"/></network>'; Expected = $false },
        @{ Case = 'an unsupported direct NIC'; Domain = '<interface type="direct"><source dev="eth0"/></interface>'; Network = ''; Expected = $false },
        @{ Case = 'a missing NIC'; Domain = ''; Network = ''; Expected = $false }
    ) {
        foreach ($name in 'Test-CacheVMOnExternalNetwork', 'Test-YurunaLibvirtNetworkIsBridgeMode') {
            . ([scriptblock]::Create((Get-SourceFunction 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' $name)))
        }
        $script:NetworkQueries = @()
        function Get-VirshDomState { param($VMName); $VMName | Should -Be 'custom-cache'; return 'running' }
        function Invoke-Virsh {
            param($VirshArgs)
            $global:LASTEXITCODE = 0
            if ($VirshArgs[0] -eq 'dumpxml') {
                $VirshArgs[1] | Should -Be 'custom-cache'
                return "<domain><devices>$Domain</devices></domain>"
            }
            if ($VirshArgs[0] -ne 'net-dumpxml') { throw 'Unexpected native query.' }
            $script:NetworkQueries += $VirshArgs[1]
            return $Network
        }
        Test-CacheVMOnExternalNetwork -VMName 'custom-cache' | Should -Be $Expected
        if ($Domain -match 'network="([^"]+)"') {
            $script:NetworkQueries | Should -Be @($Matches[1])
        } else {
            $script:NetworkQueries | Should -BeNullOrEmpty
        }
    }

    It 'refuses KVM LAN-direct exposure after <Case>' -ForEach @(
        @{ Case = 'missing domain'; Stage = 'state'; ExitCode = 0; Xml = '' },
        @{ Case = 'failed domain query'; Stage = 'domain'; ExitCode = 1; Xml = '<domain><devices><interface type="bridge"><source bridge="br0"/></interface></devices></domain>' },
        @{ Case = 'malformed domain XML'; Stage = 'domain'; ExitCode = 0; Xml = '<domain><devices>' },
        @{ Case = 'failed network query with bridge-shaped output'; Stage = 'network'; ExitCode = 1; Xml = '<network><forward mode="bridge"/></network>' },
        @{ Case = 'malformed network XML'; Stage = 'network'; ExitCode = 0; Xml = '<network><forward mode="bridge"/>' },
        @{ Case = 'missing network XML'; Stage = 'network'; ExitCode = 0; Xml = '' }
    ) {
        foreach ($name in 'Test-CacheVMOnExternalNetwork', 'Test-YurunaLibvirtNetworkIsBridgeMode') {
            . ([scriptblock]::Create((Get-SourceFunction 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' $name)))
        }
        function Get-VirshDomState { param($VMName); if ($Stage -ne 'state') { return 'running' }; return $null }
        function Invoke-Virsh {
            param($VirshArgs)
            if ($Stage -eq 'state') { throw 'No native query is allowed for an absent domain.' }
            if ($VirshArgs[0] -eq 'dumpxml' -and $Stage -ne 'domain') {
                $global:LASTEXITCODE = 0
                return '<domain><devices><interface type="network"><source network="cache"/></interface></devices></domain>'
            }
            $global:LASTEXITCODE = $ExitCode
            return $Xml
        }
        Test-CacheVMOnExternalNetwork -VMName 'custom-cache' | Should -BeFalse
    }

    It 'checks the cache VM name recorded for this host when <Name> on <Platform> gets no -VMName' -ForEach @(
        @{ Platform = 'ubuntu.kvm'; Name = 'Test-CacheVMOnExternalNetwork' },
        @{ Platform = 'macos.utm'; Name = 'Test-CacheVMOnExternalNetwork' },
        @{ Platform = 'windows.hyper-v'; Name = 'Test-CacheVMOnExternalNetwork' },
        @{ Platform = 'windows.hyper-v'; Name = 'Test-CacheVMOnYurunaExternalSwitch' },
        @{ Platform = 'windows.hyper-v'; Name = 'Get-WorkingCachingProxyUrl' }
    ) {
        $script:Resolved = 0
        $script:Queried = @()
        $stubs = {
            function Get-CacheVMName { $script:Resolved++; return 'yuruna-caching-proxy-42' }
            function Get-VirshDomState { param($VMName); $script:Queried += $VMName; return $null }
            function Get-UtmBundleNetwork { param($VMName); $script:Queried += $VMName; return $null }
            function Test-CacheVMOnYurunaExternalSwitch { param($VMName); $script:Queried += $VMName; return $false }
            function Get-VM { param($Name); $script:Queried += $Name; return $null }
        }
        $result = Invoke-LiftedDriverFunction -Driver $Platform -Name $Name -Stubs $stubs -Call { & $Name }
        $result | Should -Not -BeTrue
        $script:Resolved | Should -Be 1
        # The Hyper-V switch probe answers $false before any VM query off Windows.
        if ($IsWindows -or $Name -ne 'Test-CacheVMOnYurunaExternalSwitch') {
            $script:Queried | Should -Be @('yuruna-caching-proxy-42')
        }
    }
}
Describe 'Cache VM address reads agree across providers' {
    It 'returns the recorded guest address on <Platform>' -ForEach @(
        @{ Platform = 'windows.hyper-v' }, @{ Platform = 'macos.utm' }, @{ Platform = 'ubuntu.kvm' }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction "framework/host/$Platform/modules/Yuruna.Host.psm1" 'Get-CacheVMIP')))
        function Read-CachingProxyState { return @{ ipAddress = '192.0.2.25' } }
        function Test-IPv4Address { param($Address); return $Address -eq '192.0.2.25' }
        function Test-IPAddress { param($Address); return $Address -eq '192.0.2.25' }
        function Get-VMIP { throw 'The recorded address must not trigger a live query.' }
        Get-CacheVMIP | Should -Be '192.0.2.25'
    }

    It 'does not use invalid recorded address <Address> on <Platform>' -ForEach @(
        @{ Platform = 'windows.hyper-v'; Address = '' }, @{ Platform = 'windows.hyper-v'; Address = 'not-an-address' },
        @{ Platform = 'macos.utm'; Address = '' }, @{ Platform = 'macos.utm'; Address = 'not-an-address' },
        @{ Platform = 'ubuntu.kvm'; Address = ''; CacheVmName = 'yuruna-caching-proxy-service' },
        @{ Platform = 'ubuntu.kvm'; Address = 'not-an-address'; CacheVmName = 'yuruna-caching-proxy-42' }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction "framework/host/$Platform/modules/Yuruna.Host.psm1" 'Get-CacheVMIP')))
        function Read-CachingProxyState { return @{ ipAddress = $Address } }
        function Test-IPv4Address { return $false }
        function Test-IPAddress { return $false }
        function Get-CacheVMName { return $CacheVMName }
        function Get-VMIP { param($VMName); $VMName | Should -Be $CacheVMName; return $null }
        Get-CacheVMIP | Should -BeNullOrEmpty
    }
}
Describe 'Windows guest bootstrap inputs agree across hosts' {
    It 'forwards configured clone URLs with the token on <Platform>' -ForEach @(
        @{ Platform = 'windows.hyper-v' }, @{ Platform = 'ubuntu.kvm' }, @{ Platform = 'macos.utm' }
    ) {
        $path = Join-Path $script:RepoRoot "framework/host/$Platform/guest.windows.11/New-GuestVM.ps1"
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $resolve = $ast.Find({ param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -eq '$ghSource'
        }, $true)
        $bootstrap = $ast.Find({ param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'New-WindowsGuestBootstrap'
        }, $true)
        function Get-YurunaGitHubSource {
            param($RepoRoot)
            return @{ Token = 'fixture-token'; FrameworkUrl = 'https://example.com/framework'; ProjectUrl = 'https://example.com/project' }
        }
        function New-WindowsGuestBootstrap {
            param($RepoRoot, $HostServiceIP, $HostServicePort, $HostID, $CachingProxyIP, $GitHubToken, $FrameworkUrl, $ProjectUrl)
            return @{ Token = $GitHubToken; FrameworkUrl = $FrameworkUrl; ProjectUrl = $ProjectUrl }
        }
        $result = & ([scriptblock]::Create($resolve.Extent.Text + "`n" + $bootstrap.Extent.Text))
        $result.Token | Should -Be 'fixture-token'
        $result.FrameworkUrl | Should -Be 'https://example.com/framework'
        $result.ProjectUrl | Should -Be 'https://example.com/project'
    }
    It 'loads the UTM driver before discovering a standalone bridged interface' {
        $source = Get-Content (Join-Path $script:RepoRoot 'framework/host/macos.utm/guest.windows.11/New-GuestVM.ps1') -Raw
        $phase = [regex]::Match($source, '(?ms)^# --- REGION: Select the guest network\r?\n.*?(?=^# --- REGION: )')
        $phase.Success | Should -BeTrue
        $body = $phase.Value.Replace('$PSScriptRoot', '$script:FixtureGuestRoot')
        function Import-Module { $script:DriverReady = $true }
        function Get-MacDefaultRouteInterface {
            if (-not $script:DriverReady) { throw 'Host driver has not loaded.' }
            return 'en0'
        }
        $script:DriverReady = $false
        $script:FixtureGuestRoot = Join-Path $script:RepoRoot 'framework/host/macos.utm/guest.windows.11'
        $NetworkMode = 'Bridged'
        $BridgeInterface = ''
        . ([scriptblock]::Create($body))
        $BridgeInterface | Should -Be 'en0'
    }
}
Describe 'Standalone KVM Ubuntu cache selection follows the shared policy' {
    BeforeAll {
        $source = Get-Content (Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/New-UbuntuServerVM.ps1') -Raw
        $start = $source.IndexOf('# --- REGION: Detect the caching proxy')
        $end = $source.IndexOf('# --- REGION:', $start + 15)
        # A script file, not a script block: the region refuses with exit, which
        # ends only a script run with & and sets $LASTEXITCODE for the caller.
        $script:CacheSelection = Join-Path $TestDrive 'cache-selection.ps1'
        Set-Content -LiteralPath $script:CacheSelection -Value ('[CmdletBinding()]param([AllowEmptyString()][string]$CachingProxyUrl)' +
            "`n" + $source.Substring($start, $end - $start) + "`nreturn `$CachingProxyUrl")
    }
    BeforeEach {
        # The stand-ins keep their state in one table they close over: called from
        # the region's own script, $script: would name that script's scope.
        $probe = @{ Calls = 0; Url = ''; State = 'absent' }
        $script:CacheProbe = $probe
        Set-Item -Path function:script:Resolve-CachingProxyUrl -Value { $probe.Calls++; return $probe.Url }.GetNewClosure()
        function Get-CacheVMName { return 'yuruna-caching-proxy-42' }
        Set-Item -Path function:script:Get-VMState -Value {
            param([string]$VMName)
            $VMName | Should -BeExactly 'yuruna-caching-proxy-42'
            return $probe.State
        }.GetNewClosure()
    }
    It 'discovers an unbound URL from the host cache probe' {
        $script:CacheProbe.Url = 'http://192.0.2.8:3128'
        & $script:CacheSelection | Should -Be 'http://192.0.2.8:3128'
        $script:CacheProbe.Calls | Should -Be 1
    }
    It 'preserves an explicitly bound <Case> without probing' -ForEach @(
        @{ Case = 'empty direct-fetch opt-out'; Url = '' },
        @{ Case = 'runner-selected URL'; Url = 'http://192.0.2.9:3128' }
    ) {
        & $script:CacheSelection -CachingProxyUrl $Url | Should -Be $Url
        $script:CacheProbe.Calls | Should -Be 0
    }
    It 'permits direct fetching when the cache is <State>' -ForEach @(
        @{ State = 'absent' }, @{ State = 'stopped' }
    ) {
        $script:CacheProbe.State = $State
        & $script:CacheSelection | Should -BeNullOrEmpty
        $script:CacheProbe.Calls | Should -Be 1
    }
    It 'fails before apt rendering when the running cache cannot be reached' {
        $script:CacheProbe.State = 'running'
        $ErrorActionPreference = 'Stop'
        $global:LASTEXITCODE = 0
        $refusal = & $script:CacheSelection 2>&1
        $LASTEXITCODE | Should -Be 1 -Because 'the refusal reaches its exit under a caller that stops on errors'
        "$refusal" | Should -BeLike '*host.kvm_running_cache_unreachable*'
    }
}
# The agent spares the origin the bytes, not the publisher its say on them.
Describe 'An image the download agent serves is verified like a direct download' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.UbuntuImage.psm1') -Force -DisableNameChecking
        $script:Iso = 'ubuntu-26.04.1-live-server-amd64.iso'
        $script:Base = 'host.ubuntu.kvm.guest.ubuntu.server.26'
    }
    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Dir
        Set-Content -LiteralPath (Join-Path $script:Dir 'downloaded.iso') -Value 'agent bytes'
        Set-Content -LiteralPath (Join-Path $script:Dir "$($script:Base).iso") -Value 'previous bytes'
        $iso = $script:Iso
        Mock -ModuleName Yuruna.UbuntuImage Invoke-DownloadAgentFirst {
            @{ BaseUrl = 'http://192.0.2.10:8090'; Result = @{ outcome = 'downloaded'; filename = $iso; sourceUrl = "https://releases.example.invalid/26.04/$iso"; lastModified = '' } }
        }.GetNewClosure()
    }
    It 'checks the publisher checksum list beside the origin, and keeps the old image when it fails' {
        Mock -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum { $false }
        { Save-UbuntuServerImage -ReleaseCodename resolute -Arch amd64 -DownloadDir $script:Dir -BaseImageName $script:Base } | Should -Throw
        Should -Invoke -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum -Times 1 -Exactly -ParameterFilter { $ChecksumUrl -ceq 'https://releases.example.invalid/26.04/SHA256SUMS' }
        Get-Content -LiteralPath (Join-Path $script:Dir "$($script:Base).iso") | Should -Be 'previous bytes'
        Test-Path -LiteralPath (Join-Path $script:Dir 'downloaded.iso') | Should -BeFalse
    }
    It 'records a failed checksum as an integrity failure for the runner to file' {
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        $record = Join-Path $script:Dir 'provision/guest.GetImage.json'
        $prior = Save-YurunaTestEnvironment -Name 'YURUNA_PROVISION_RESULT'
        $env:YURUNA_PROVISION_RESULT = $record
        try {
            Mock -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum { $false }
            { Save-UbuntuServerImage -ReleaseCodename resolute -Arch amd64 -DownloadDir $script:Dir -BaseImageName $script:Base } | Should -Throw
            $result = Read-YurunaProvisionResult -Path $record
            $result.kind | Should -Be 'integrity'
            $result.failureClass | Should -Be 'source_integrity' -Because 'the same bytes fail the same way, so a retry is no repair'
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
    }
    It 'writes no sentinel for a swap that did not put the new image in place' {
        Mock -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum { $true }
        Mock -ModuleName Yuruna.UbuntuImage Publish-YurunaBaseImage { throw 'the base image is in use' }
        { Save-UbuntuServerImage -ReleaseCodename resolute -Arch amd64 -DownloadDir $script:Dir -BaseImageName $script:Base 6>$null } | Should -Throw
        Test-Path -LiteralPath (Join-Path $script:Dir "$($script:Base).txt") | Should -BeFalse -Because 'the skip guard would trust bytes that are not there'
    }
    It 'uses the image once the publisher checksum list vouches for it' {
        Mock -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum { $true }
        Save-UbuntuServerImage -ReleaseCodename resolute -Arch amd64 -DownloadDir $script:Dir -BaseImageName $script:Base 6>$null | Should -Be 'downloaded'
        Get-Content -LiteralPath (Join-Path $script:Dir "$($script:Base).iso") | Should -Be 'agent bytes'
    }
    It 'refuses an image whose origin neither the agent nor the publisher listing names' {
        $iso = $script:Iso
        Mock -ModuleName Yuruna.UbuntuImage Invoke-DownloadAgentFirst {
            @{ BaseUrl = 'http://192.0.2.10:8090'; Result = @{ outcome = 'downloaded'; filename = $iso; sourceUrl = "agent:http://192.0.2.10:8090/$iso"; lastModified = '' } }
        }.GetNewClosure()
        Mock -ModuleName Yuruna.UbuntuImage Resolve-UbuntuServerImage { $null }
        Mock -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum { $true }
        { Save-UbuntuServerImage -ReleaseCodename resolute -Arch amd64 -DownloadDir $script:Dir -BaseImageName $script:Base -WarningAction SilentlyContinue } | Should -Throw
        Should -Invoke -ModuleName Yuruna.UbuntuImage Test-UbuntuServerImageChecksum -Times 0 -Exactly
        Get-Content -LiteralPath (Join-Path $script:Dir "$($script:Base).iso") | Should -Be 'previous bytes'
    }
}

Describe 'Image lookup includes every installed guest builder' {
    It 'resolves Ubuntu 26 and the UTM macOS image without loading a hypervisor' {
        # Evaluating the table alone skips the KVM driver's storage root initialization.
        $script:StorageRoot = Join-Path $TestDrive 'data'
        foreach ($platform in 'ubuntu.kvm', 'macos.utm', 'windows.hyper-v') {
            $source = Get-YurunaSourceText -Path (Join-Path $script:RepoRoot "framework/host/$platform/modules/Yuruna.Host.psm1")
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
            $table = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] -and $node.Extent.Text.Contains("'guest.ubuntu.server.24'") }, $true)
            $paths = & ([scriptblock]::Create($table.Extent.Text))
            $paths['guest.ubuntu.server.26'] | Should -Match 'guest\.ubuntu\.server\.26\.iso$'
            if ($platform -eq 'ubuntu.kvm') {
                $paths['guest.ubuntu.server.26'] | Should -BeExactly (Join-Path $script:StorageRoot 'image/ubuntu.env/host.ubuntu.kvm.guest.ubuntu.server.26.iso')
            }
            if ($platform -eq 'macos.utm') { $paths['guest.macos.26'] | Should -Match 'guest\.macos\.26\.ipsw$' }
        }
    }
}
Describe 'Forwarder identity survives refused signals' {
    It 'keeps the pidfile and reports false until the process is confirmed gone' {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/macos.utm/modules/Yuruna.Host.psm1' 'Stop-CachingProxyForwarder')))
        $script:FixturePid = Join-Path $TestDrive 'forwarder.80.pid'
        Set-Content $script:FixturePid '12345'
        function Join-Path { param($Path, $ChildPath) if ($ChildPath -like '*.pid') { return $script:FixturePid }; return $TestDrive }
        function Invoke-UtmHostTool {
            param($Tool, $ArgumentList)
            if ($Tool -eq 'ps' -and $ArgumentList[-1] -eq 'command=') { return @{ ExitCode = 0; StdOut = 'pwsh Start-ProxyForwarderWorker.ps1' } }
            if ($Tool -eq 'ps' -and $ArgumentList[-1] -eq 'user=') { return @{ ExitCode = 0; StdOut = 'root' } }
            if ($Tool -eq 'ps') { return @{ ExitCode = $script:AliveCode; StdOut = '12345' } }
            return @{ ExitCode = 1; StdOut = '' }
        }
        function Test-UtmBoundedResultComplete { return $true }
        function Get-UtmCurrentUid { return '1000' }
        function New-YurunaDeadline { return @{} }
        function Wait-UtmInterval { return $false }
        function Start-Sleep { }
        $script:UtmHostTool = @{ kill = '/bin/kill' }
        $script:AliveCode = 0
        Stop-CachingProxyForwarder -Port 80 -Quiet -Confirm:$false | Should -BeFalse
        [IO.File]::Exists($script:FixturePid) | Should -BeTrue
        $script:AliveCode = 1
        Stop-CachingProxyForwarder -Port 80 -Quiet -Confirm:$false | Should -BeTrue
        [IO.File]::Exists($script:FixturePid) | Should -BeFalse
    }
}
Describe 'Orphan classification preserves the distinction between VM disks and system data' {
    It 'recognizes a nested or adjacent VHD root as user artifacts' {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/windows.hyper-v/Remove-OrphanedVMArtifact.ps1' 'Test-HyperVSystemPath')))
        $vmPathNormalized = 'C:\HyperV'
        $hyperVVMDataPath = 'C:\HyperV\Virtual Machines'
        foreach ($vhdPath in 'C:\HyperV\Virtual Hard Disks', 'C:\HyperVDisks') {
            Test-HyperVSystemPath "$vhdPath\guest\guest.vhdx" | Should -BeFalse
        }
        Test-HyperVSystemPath 'C:\HyperV\Resource Types\state' | Should -BeTrue
        Test-HyperVSystemPath 'C:\HyperVBackup\guest.vhdx' | Should -BeFalse
    }
    It 'aborts inventory before cleanup when a registered disk query fails' {
        $source = Get-Content (Join-Path $script:RepoRoot 'framework/host/windows.hyper-v/Remove-OrphanedVMArtifact.ps1') -Raw
        $start = $source.IndexOf('$allVMs =')
        $end = $source.IndexOf('# --- REGION:', $source.IndexOf('foreach ($vm in $allVMs)', $start) + 1)
        $inventory = $source.Substring($start, $end - $start)
        function Get-VM { [CmdletBinding()]param(); return @{ Name = 'registered'; Path = ''; ConfigurationLocation = ''; SnapshotFileLocation = '' } }
        function Get-VMHardDiskDrive { [CmdletBinding()]param($VMName); Write-Error 'inventory unavailable' }
        function Write-CleanupMessage { }
        $allFiles = @('C:\VMDisks\registered\registered.vhdx')
        $ErrorActionPreference = 'Continue'
        { & ([scriptblock]::Create($inventory)) } | Should -Throw '*inventory unavailable*'
    }
}
Describe 'Orphan cleanup reports owned-operation failures across providers' {
    It 'returns <Expected> after <Case> while attempting every orphan on <Platform>' -ForEach @(
        @{ Platform = 'macos.utm'; Case = 'successful deletion'; FailFirst = 0; Expected = 0 }
        @{ Platform = 'macos.utm'; Case = 'one failed deletion'; FailFirst = 1; Expected = 1 }
        @{ Platform = 'ubuntu.kvm'; Case = 'successful deletion'; FailFirst = 0; Expected = 0 }
        @{ Platform = 'ubuntu.kvm'; Case = 'one failed deletion'; FailFirst = 1; Expected = 1 }
        @{ Platform = 'windows.hyper-v'; Case = 'successful deletion'; FailFirst = 0; Expected = 0 }
        @{ Platform = 'windows.hyper-v'; Case = 'one failed deletion'; FailFirst = 1; Expected = 1 }
    ) {
        $source = Get-Content (Join-Path $script:RepoRoot "framework/host/$Platform/Remove-OrphanedVMArtifact.ps1") -Raw
        $region = $source.Substring($source.IndexOf('# --- REGION: Report cleanup candidates', [StringComparison]::Ordinal))
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root
        foreach ($name in 'first', 'second') { Set-Content -LiteralPath (Join-Path $root $name) -Value 'owned fixture' }
        $fixture = @'
param([string]$Root, [int]$FailFirst)
$ErrorActionPreference = 'Stop'
$Force = $true
$errors = 0
$orphanedFiles = @((Join-Path $Root 'first'), (Join-Path $Root 'second'))
$orphanedItems = @($orphanedFiles | ForEach-Object { @{ Name = [IO.Path]::GetFileName($_); Path = $_; Size = 1 } })
$scanPaths = @()
$virshUri = 'fixture'
$utmctlPath = 'fixture'
$global:LASTEXITCODE = 17
function Format-YurunaOperatorMessage { param($Key, $Arguments, $FormatValues, $FormatBindings); return $Key }
function Write-CleanupMessage { param($Message) }
function Get-UtmBundleUuid { return 'fixture-uuid' }
function Invoke-OrphanSweepUtmctl { return @{ Complete = $true; ExitCode = 0 } }
function Get-OrphanSweepRegistration { $global:LASTEXITCODE = 17; return 'absent' }
function virsh { $global:LASTEXITCODE = 1; return 'Domain not found' }
function Remove-Item {
    param($LiteralPath, [switch]$Force, [switch]$Recurse, $ErrorAction)
    Add-Content -LiteralPath (Join-Path $Root 'attempts') -Value ([IO.Path]::GetFileName($LiteralPath))
    if ($FailFirst -eq 1 -and [IO.Path]::GetFileName($LiteralPath) -eq 'first') { throw 'fixture refusal' }
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $LiteralPath -Force:$Force -Recurse:$Recurse -ErrorAction $ErrorAction
}
'@
        $path = Join-Path $root 'sweep.ps1'
        [IO.File]::WriteAllText($path, $fixture + "`n" + $region)
        $pwsh = (Get-Process -ID $PID).Path
        $output = & $pwsh -NoLogo -NoProfile -NonInteractive -File $path -Root $root -FailFirst $FailFirst 2>&1
        $code = $LASTEXITCODE
        $code | Should -Be $Expected -Because (($output | Out-String).Trim())
        @(Get-Content -LiteralPath (Join-Path $root 'attempts')) | Should -Be @('first', 'second')
        Test-Path -LiteralPath (Join-Path $root 'first') | Should -Be ([bool]$FailFirst)
        Test-Path -LiteralPath (Join-Path $root 'second') | Should -BeFalse
    }

    It 'preserves an ACL maintenance failure when no orphan needs deletion' {
        $source = Get-Content (Join-Path $script:RepoRoot 'framework/host/windows.hyper-v/Remove-OrphanedVMArtifact.ps1') -Raw
        $region = $source.Substring($source.IndexOf('# --- REGION: Strip stale per-VM ACEs from kept base images', [StringComparison]::Ordinal))
        $fixture = @'
$protectedFiles = @('protected-base-image')
$orphanedFiles = @()
function Remove-OrphanedVMFileAccess { throw 'fixture ACL refusal' }
function Format-YurunaOperatorMessage { param($Key, $Arguments); return $Key }
function Write-CleanupMessage { param($Message) }
'@
        $path = Join-Path $TestDrive 'acl-maintenance.ps1'
        [IO.File]::WriteAllText($path, $fixture + "`n" + $region)
        $pwsh = (Get-Process -ID $PID).Path
        $output = & $pwsh -NoLogo -NoProfile -NonInteractive -File $path 2>&1
        $code = $LASTEXITCODE
        $code | Should -Be 1
        ($output | Out-String) | Should -Match 'host.operator_a2a687435a04d1fc'
    }
}
Describe 'Orphan folder sizing preserves literal paths and Int64 results' {
    BeforeAll {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/modules/Yuruna.VMCleanup.psm1' 'Get-VMFolderSize')))
    }
    It 'returns Int64 zero for an <Case> folder' -ForEach @(
        @{ Case = 'empty'; Create = $true }
        @{ Case = 'absent'; Create = $false }
    ) {
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        if ($Create) { $null = New-Item -ItemType Directory -Path $path }
        $size = Get-VMFolderSize -Path $path
        $size | Should -BeOfType ([int64])
        $size | Should -Be 0
    }
    It 'sums nested files without interpreting bracketed names as wildcards' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $path = Join-Path $root 'guest[1]'
        $nested = Join-Path $path 'nested'
        $lookalike = Join-Path $root 'guest1'
        $null = New-Item -ItemType Directory -Path $nested, $lookalike -Force
        [IO.File]::WriteAllBytes((Join-Path $path 'first'), [byte[]]@(1, 2, 3))
        [IO.File]::WriteAllBytes((Join-Path $nested 'second'), [byte[]]@(4, 5, 6, 7, 8))
        [IO.File]::WriteAllBytes((Join-Path $lookalike 'other'), [byte[]]::new(97))
        $size = Get-VMFolderSize -Path $path
        $size | Should -BeOfType ([int64])
        $size | Should -Be 8
    }
}
Describe 'VM provisioning fails immediately on non-terminating cmdlet errors' {
    It 'halts each affected builder before a later completion step' {
        $paths = Get-ChildItem (Join-Path $script:RepoRoot 'framework/host/macos.utm/guest.*/New-GuestVM.ps1')
        $paths += Get-ChildItem (Join-Path $script:RepoRoot 'framework/host/windows.hyper-v/guest.*/New-GuestVM.ps1')
        foreach ($path in $paths) {
            # A per-release wrapper that hands its work to the host's shared Ubuntu builder is judged by that builder.
            $target = $path.FullName
            $shared = Join-Path (Split-Path -Parent $path.DirectoryName) 'modules/New-UbuntuServerVM.ps1'
            if ((Get-Content -Raw -LiteralPath $target) -match 'New-UbuntuServerVM\.ps1' -and (Test-Path -LiteralPath $shared)) { $target = $shared }
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($target, [ref]$null, [ref]$null)
            $assignment = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$ErrorActionPreference' }, $true)
            $assignment | Should -Not -BeNullOrEmpty -Because $path.FullName
            $probe = [scriptblock]::Create($assignment.Extent.Text + "; Write-Error 'failed VM start'; 'reported complete'")
            { & $probe } | Should -Throw '*failed VM start*'
        }
    }
}
Describe 'Hyper-V scripts print a refusal only when they refuse, and hand it to their caller' {
    BeforeAll {
        # Every stream a record can arrive on, named, so one line compares the
        # stream and the text together.
        function ConvertTo-HyperVStreamLine {
            param([Parameter(Mandatory)][AllowNull()][object]$Record)
            if ($Record -is [Management.Automation.ErrorRecord]) { return "Error:$($Record.Exception.Message)" }
            if ($Record -is [Management.Automation.WarningRecord]) { return "Warning:$($Record.Message)" }
            if ($Record -is [Management.Automation.VerboseRecord]) { return "Verbose:$($Record.Message)" }
            if ($Record -is [Management.Automation.DebugRecord]) { return "Debug:$($Record.Message)" }
            if ($Record -is [Management.Automation.InformationRecord]) { return "Information:$($Record.MessageData)" }
            return "Output:$Record"
        }

        # Runs text lifted from a Hyper-V script as a script of its own, in this
        # process, the way a launcher runs Initialize-GuestImage.ps1: the caller's
        # preferences reach it, and its exit ends only the lifted text.
        function Invoke-HyperVScriptText {
            param(
                [Parameter(Mandatory)][string]$Text,
                [hashtable]$Argument = @{},
                [string]$CallerErrorAction = 'Continue',
                [string]$CallerVerbose = 'SilentlyContinue'
            )
            $path = Join-Path $TestDrive ('lifted-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($path, $Text)
            $ErrorActionPreference = $CallerErrorAction
            $VerbosePreference = $CallerVerbose
            $run = [ordered]@{ Thrown = $null; Succeeded = $null; ExitCode = $null; NextStatementRan = $false; Lines = @() }
            try {
                $records = & $path @Argument *>&1
                $run.Succeeded = $?
                $run.ExitCode = $LASTEXITCODE
                $run.NextStatementRan = $true
                $run.Lines = @(@($records) | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-HyperVStreamLine -Record $_ })
            } catch { $run.Thrown = $_ }
            return [pscustomobject]$run
        }

        # Empty stand-ins for the commands lifted text calls, so it runs without
        # the host modules; the operator formatter answers with its key.
        function Get-HyperVStandIn {
            param([Parameter(Mandatory)][Management.Automation.Language.Ast[]]$Ast)
            $own = @('Write-Output', 'Write-Error', 'Write-Warning', 'Write-Verbose', 'Write-Information', 'Write-Debug',
                'Write-Host', 'Write-Progress', 'Format-YurunaOperatorMessage')
            $names = @($Ast | ForEach-Object { $_.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true) } |
                    ForEach-Object { $_.GetCommandName() } |
                    Where-Object { $_ -and $_ -notin $own } | Sort-Object -Unique)
            $lines = @('function Format-YurunaOperatorMessage { param([string]$Key, [hashtable]$Arguments) $Key }') +
                @($names | ForEach-Object { "function $_ { }" })
            return ($lines -join "`n")
        }

        # The elevation check as written: every statement of the paragraph that
        # holds the role test, through the end of its refusal, with the role
        # test answered by -FixtureElevated. A line placed beside the test runs
        # here as it runs in the script. Every stream is shown, as under
        # -Verbose, and a caller that passes the check reaches 'exit 7'.
        function Get-HyperVElevationText {
            param([Parameter(Mandatory)][string]$Script)
            $path = Join-Path $script:RepoRoot $Script
            $source = [IO.File]::ReadAllText($path)
            $ast = Get-YurunaTestFileAst -Path $path
            $check = $ast.Find({
                    param($node)
                    $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -match 'IsInRole'
                }, $true)
            if (-not $check) { throw "$Script has no Administrator role test" }
            $role = $check.Clauses[0].Item1.Find({
                    param($node)
                    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -eq 'IsInRole'
                }, $true)
            $lines = [regex]::Split($source, '\r?\n')
            $first = $check.Extent.StartLineNumber
            while ($first -gt 1 -and $lines[$first - 2].Trim()) { $first-- }
            $beside = @($check.Parent.Statements | Where-Object {
                    $_.Extent.StartLineNumber -ge $first -and $_.Extent.EndOffset -le $check.Extent.StartOffset
                })
            $offset = $role.Extent.StartOffset - $check.Extent.StartOffset
            $checkText = $check.Extent.Text.Remove($offset, $role.Extent.Text.Length).Insert($offset, '$FixtureElevated')
            return (@(
                    'param([bool]$FixtureElevated)'
                    "`$VerbosePreference = 'Continue'"
                    "`$InformationPreference = 'Continue'"
                    "`$WarningPreference = 'Continue'"
                    (Get-HyperVStandIn -Ast (@($beside) + $check))
                    @($beside | ForEach-Object { $_.Extent.Text })
                    $checkText
                    'exit 7'
                ) -join "`n")
        }

        # The text of one '# --- REGION:' of a script, up to the next region named.
        function Get-HyperVScriptRegion {
            param([Parameter(Mandatory)][string]$Script, [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
            $source = [IO.File]::ReadAllText((Join-Path $script:RepoRoot $Script))
            $start = $source.IndexOf("# --- REGION: $From", [StringComparison]::Ordinal)
            $end = if ($start -ge 0) { $source.IndexOf("# --- REGION: $To", $start, [StringComparison]::Ordinal) } else { -1 }
            if ($start -lt 0 -or $end -le $start) { throw "$Script has no '$From' region ahead of '$To'" }
            return $source.Substring($start, $end - $start)
        }

        # A service image wrapper's fetch, with the shared image pipeline
        # replaced: 'unreadable' makes the image lookup throw, 'ready' answers
        # with a disk folder whose name holds spaces and parentheses.
        function Get-HyperVImageFetchText {
            param([Parameter(Mandatory)][string]$Service)
            $region = Get-HyperVScriptRegion -Script "framework/host/windows.hyper-v/guest.$Service/Initialize-GuestImage.ps1" -From 'Resolve and fetch the base image' -To 'Completion'
            return (@(
                    'param([string]$Fixture, [string]$Record)'
                    'function Format-YurunaOperatorMessage { param([string]$Key, [hashtable]$Arguments) if (-not $Arguments) { return $Key }; (@($Key) + @($Arguments.Keys | Sort-Object | ForEach-Object { "$_=$($Arguments[$_])" })) -join " " }'
                    'function Get-UbuntuExtensionImageInfo { param([string]$HostPlatform) if ($Fixture -eq "unreadable") { throw "fixture: the Hyper-V disk folder could not be read" }; [pscustomobject]@{ DownloadDir = "C:\fixture\Virtual Hard Disks (lab)"; HostPlatform = $HostPlatform } }'
                    'function Write-YurunaProvisionResult { param([string]$Kind, [string]$Message) Add-Content -LiteralPath $Record -Value "$Kind|$Message" }'
                    'function Save-UbuntuExtensionImage { [CmdletBinding()] param($Image, [switch]$ServiceBootstrap) return $true }'
                    $region
                    'exit 0'
                ) -join "`n")
        }

        # Each Write-Error that its block follows with exit, lifted with the
        # variables it reads set and inside a catch, so $_ is a caught error.
        # The lifted text ends with 'exit 9' in place of the script's own exit.
        function Get-HyperVRefusalText {
            param([Parameter(Mandatory)][string]$Script)
            $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot $Script)
            $blocks = $ast.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.StatementBlockAst] -or $node -is [Management.Automation.Language.NamedBlockAst]
                }, $true)
            foreach ($block in $blocks) {
                $statements = @($block.Statements)
                for ($index = 0; $index -lt $statements.Count; $index++) {
                    $statement = $statements[$index]
                    if ($statement -isnot [Management.Automation.Language.PipelineAst] -or $statement.PipelineElements.Count -ne 1) { continue }
                    $command = $statement.PipelineElements[0]
                    if ($command -isnot [Management.Automation.Language.CommandAst] -or $command.GetCommandName() -ne 'Write-Error') { continue }
                    if (-not @($statements | Select-Object -Skip ($index + 1) | Where-Object { $_ -is [Management.Automation.Language.ExitStatementAst] })) { continue }
                    $read = @($statement.FindAll({ param($node) $node -is [Management.Automation.Language.VariableExpressionAst] }, $true) |
                            Where-Object { $_.VariablePath.IsUnqualified -and $_.VariablePath.UserPath -notin @('_', 'PSItem', 'true', 'false', 'null') } |
                            ForEach-Object { $_.VariablePath.UserPath } | Sort-Object -Unique)
                    [pscustomobject]@{
                        Line = $statement.Extent.StartLineNumber
                        Text = (@(
                                (Get-HyperVStandIn -Ast $statement)
                                @($read | ForEach-Object { "Set-Variable -Name '$_' -Value 'fixture value'" })
                                "try { throw 'fixture: the step failed' } catch {"
                                $statement.Extent.Text
                                'exit 9'
                                '}'
                            ) -join "`n")
                    }
                }
            }
        }
    }

    It 'prints nothing from the elevation check of <Script> to an elevated caller, at any log level' -ForEach @(
        foreach ($relative in 'guest.caching-proxy-service/Initialize-GuestImage.ps1', 'guest.stash-service/Initialize-GuestImage.ps1',
            'guest.pool-control-service/Initialize-GuestImage.ps1', 'guest.download-agent-service/Initialize-GuestImage.ps1',
            'guest.caching-proxy-service/New-GuestVM.ps1', 'guest.stash-service/New-GuestVM.ps1',
            'guest.pool-control-service/New-GuestVM.ps1', 'guest.download-agent-service/New-GuestVM.ps1',
            'guest.windows.11/Initialize-GuestImage.ps1', 'guest.windows.11/New-GuestVM.ps1',
            'guest.amazon.linux.2023/Initialize-GuestImage.ps1', 'guest.amazon.linux.2023/New-GuestVM.ps1',
            'modules/Initialize-UbuntuServerImage.ps1', 'modules/New-UbuntuServerVM.ps1') {
            @{ Script = "framework/host/windows.hyper-v/$relative" }
        }
    ) {
        $run = Invoke-HyperVScriptText -Text (Get-HyperVElevationText -Script $Script) -Argument @{ FixtureElevated = $true }
        $run.Thrown | Should -BeNullOrEmpty
        ($run.Lines -join '|') | Should -BeNullOrEmpty -Because 'an elevated run that goes on to succeed must not read as refused'
        $run.ExitCode | Should -Be 7 -Because 'an elevated caller passes the check'
    }

    It 'refuses a caller of <Script> that is not elevated with the requirement first, then exit 1' -ForEach @(
        foreach ($service in 'caching-proxy-service', 'stash-service', 'pool-control-service', 'download-agent-service') {
            @{ Script = "framework/host/windows.hyper-v/guest.$service/Initialize-GuestImage.ps1"; Refusal = 'Output:host.operator_3e3de8bf7b8f6ba1|Output:host.operator_73905e18abf967cb|Output:host.operator_d9fd336c78bc7623' }
            @{ Script = "framework/host/windows.hyper-v/guest.$service/New-GuestVM.ps1"; Refusal = 'Output:host.operator_3e3de8bf7b8f6ba1|Output:host.operator_73905e18abf967cb' }
        }
        @{ Script = 'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1'; Refusal = 'Output:host.operator_3e3de8bf7b8f6ba1|Warning:host.operator_93759b73418bf09d' }
        @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1'; Refusal = 'Output:host.operator_3e3de8bf7b8f6ba1|Output:host.operator_73905e18abf967cb|Output:host.operator_d9fd336c78bc7623' }
        @{ Script = 'framework/host/windows.hyper-v/modules/Initialize-UbuntuServerImage.ps1'; Refusal = 'Output:host.operator_3e3de8bf7b8f6ba1|Output:host.operator_73905e18abf967cb|Output:host.operator_d9fd336c78bc7623' }
        foreach ($relative in 'guest.windows.11/New-GuestVM.ps1', 'guest.amazon.linux.2023/New-GuestVM.ps1', 'modules/New-UbuntuServerVM.ps1') {
            @{ Script = "framework/host/windows.hyper-v/$relative"; Refusal = 'Output:host.operator_3e3de8bf7b8f6ba1|Output:host.operator_73905e18abf967cb|Output:host.operator_d9fd336c78bc7623' }
        }
    ) {
        $run = Invoke-HyperVScriptText -Text (Get-HyperVElevationText -Script $Script) -Argument @{ FixtureElevated = $false }
        $run.Thrown | Should -BeNullOrEmpty
        ($run.Lines -join '|') | Should -BeExactly $Refusal -Because 'a refusal is a failure, so its explanation stays loud and in order'
        $run.ExitCode | Should -Be 1
    }

    It 'shows reason-specific Hyper-V guidance when builder information is normally quiet' {
        # A PowerShell information-stream redirection can capture even a
        # suppressed record. Observe the child process's console output.
        $fixture = Join-Path $TestDrive 'hyperv-guidance.ps1'
        foreach ($relative in 'guest.windows.11/New-GuestVM.ps1', 'guest.amazon.linux.2023/New-GuestVM.ps1', 'modules/New-UbuntuServerVM.ps1') {
            $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot "framework/host/windows.hyper-v/$relative")
            $check = $ast.Find({
                    param($node)
                    $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -match '\bAssert-HyperVEnabled\b'
                }, $true)
            $check | Should -Not -BeNullOrEmpty -Because "$relative checks the Hyper-V feature"
            $text = @(
                '$InformationPreference = ''SilentlyContinue'''
                'function Assert-HyperVEnabled { [CmdletBinding()] param() Write-Information ''fixture: the Hyper-V feature is disabled''; return $false }'
                $check.Extent.Text
                'exit 7'
            ) -join "`n"
            [IO.File]::WriteAllText($fixture, $text)
            $lines = & (Get-Process -ID $PID).Path -NoProfile -NonInteractive -File $fixture 2>&1
            $LASTEXITCODE | Should -Be 1
            ($lines -join '|') | Should -BeExactly 'fixture: the Hyper-V feature is disabled' -Because "$relative surfaces the provider's diagnosis"
        }
    }

    It 'records a deterministic Hyper-V Ubuntu image refusal before exiting: <From>' -ForEach @(
        @{ From = 'Host architecture'; To = 'Resolve the image directory'; Key = 'host.operator_1f5a3a41f93d6b9f'; Stream = 'Error' }
        @{ From = 'Resolve the image directory'; To = 'Import host modules'; Key = 'host.operator_84177e952e2487af'; Stream = 'Output' }
    ) {
        $record = Join-Path $TestDrive 'ubuntu-image-provision.txt'
        $region = Get-HyperVScriptRegion -Script 'framework/host/windows.hyper-v/modules/Initialize-UbuntuServerImage.ps1' -From $From -To $To
        $region = $region.Replace('[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture', "'UnsupportedFixtureArchitecture'")
        $text = @(
            'param([string]$Record, [string]$MissingFolder)'
            'function Format-YurunaOperatorMessage { param([string]$Key) $Key }'
            'function Get-VMHost { @{ VirtualHardDiskPath = $MissingFolder } }'
            'function Write-YurunaProvisionResult { param([string]$Kind, [string]$Message) Set-Content -LiteralPath $Record -Value "$Kind|$Message" }'
            $region
            'exit 7'
        ) -join "`n"
        $run = Invoke-HyperVScriptText -Text $text -Argument @{ Record = $record; MissingFolder = (Join-Path $TestDrive 'missing-vhd-folder') } -CallerErrorAction 'Stop'
        $run.Thrown | Should -BeNullOrEmpty
        $run.ExitCode | Should -Be 1
        $run.Lines[-1] | Should -BeExactly "${Stream}:$Key"
        $record | Should -Exist
        (Get-Content -LiteralPath $record) | Should -BeExactly "unsupported|$Key"
    }

    It 'hands a <Service> image lookup failure to a launcher that stops on errors as exit code 1' -ForEach @(
        @{ Service = 'caching-proxy-service' }, @{ Service = 'stash-service' },
        @{ Service = 'pool-control-service' }, @{ Service = 'download-agent-service' }
    ) {
        $record = Join-Path $TestDrive ('provision-{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $run = Invoke-HyperVScriptText -Text (Get-HyperVImageFetchText -Service $Service) -Argument @{ Fixture = 'unreadable'; Record = $record } -CallerErrorAction 'Stop'
        $run.Thrown | Should -BeNullOrEmpty -Because 'a thrown error skips the wrapper''s exit and the launcher''s own failure message'
        $run.NextStatementRan | Should -BeTrue
        $run.Succeeded | Should -BeFalse
        $run.ExitCode | Should -Be 1
        ($run.Lines -join '|') | Should -BeExactly 'Error:fixture: the Hyper-V disk folder could not be read'
        (Get-Content -LiteralPath $record) | Should -BeExactly 'unsupported|fixture: the Hyper-V disk folder could not be read' -Because 'the runner files the failure under the class the stage recorded'
    }

    It 'fetches the <Service> image with its disk folder on the verbose stream only' -ForEach @(
        @{ Service = 'caching-proxy-service' }, @{ Service = 'stash-service' },
        @{ Service = 'pool-control-service' }, @{ Service = 'download-agent-service' }
    ) {
        $record = Join-Path $TestDrive ('provision-{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $quiet = Invoke-HyperVScriptText -Text (Get-HyperVImageFetchText -Service $Service) -Argument @{ Fixture = 'ready'; Record = $record } -CallerErrorAction 'Stop'
        $quiet.Thrown | Should -BeNullOrEmpty
        ($quiet.Lines -join '|') | Should -BeNullOrEmpty -Because 'a launcher shows the success stream at every log level'
        $quiet.ExitCode | Should -Be 0
        $verbose = Invoke-HyperVScriptText -Text (Get-HyperVImageFetchText -Service $Service) -Argument @{ Fixture = 'ready'; Record = $record } -CallerVerbose 'Continue'
        ($verbose.Lines -join '|') | Should -BeExactly 'Verbose:host.operator_2dfa662521f0753f downloadDir=C:\fixture\Virtual Hard Disks (lab)'
        $verbose.ExitCode | Should -Be 0
        $record | Should -Not -Exist -Because 'a fetch that succeeds records no failure'
    }

    It 'refuses a <Service> image fetch off Windows with exit code 1, under a launcher that stops on errors' -ForEach @(
        @{ Service = 'caching-proxy-service'; Key = 'host.operator_b25fa68e7e7fc91e' }, @{ Service = 'stash-service'; Key = 'host.operator_9fc234da9c539846' },
        @{ Service = 'pool-control-service'; Key = 'host.operator_313ce3a59f817c8a' }, @{ Service = 'download-agent-service'; Key = 'host.operator_34e141bc7bcd4971' }
    ) {
        $region = Get-HyperVScriptRegion -Script "framework/host/windows.hyper-v/guest.$Service/Initialize-GuestImage.ps1" -From 'Platform guard' -To 'Elevation check'
        # The guard reads the automatic $IsWindows, which a test cannot change
        # without changing it for the whole session; the lifted text reads a
        # parameter of the same meaning instead.
        $region.Contains('-not $IsWindows') | Should -BeTrue
        $text = @('param([bool]$FixtureWindows)', 'function Format-YurunaOperatorMessage { param([string]$Key) $Key }',
            $region.Replace('-not $IsWindows', '-not $FixtureWindows'), 'exit 7') -join "`n"
        $refused = Invoke-HyperVScriptText -Text $text -Argument @{ FixtureWindows = $false } -CallerErrorAction 'Stop'
        $refused.Thrown | Should -BeNullOrEmpty
        $refused.Succeeded | Should -BeFalse
        $refused.ExitCode | Should -Be 1
        ($refused.Lines -join '|') | Should -BeExactly "Error:$Key"
        $passed = Invoke-HyperVScriptText -Text $text -Argument @{ FixtureWindows = $true } -CallerErrorAction 'Stop'
        ($passed.Lines -join '|') | Should -BeNullOrEmpty
        $passed.ExitCode | Should -Be 7
    }

    It 'hands every refusal of <Script> to a caller that stops on errors as its exit code' -ForEach @(
        foreach ($relative in 'guest.caching-proxy-service/Initialize-GuestImage.ps1', 'guest.stash-service/Initialize-GuestImage.ps1',
            'guest.pool-control-service/Initialize-GuestImage.ps1', 'guest.download-agent-service/Initialize-GuestImage.ps1',
            'guest.caching-proxy-service/New-GuestVM.ps1', 'guest.stash-service/New-GuestVM.ps1',
            'guest.pool-control-service/New-GuestVM.ps1', 'guest.download-agent-service/New-GuestVM.ps1',
            'guest.windows.11/Initialize-GuestImage.ps1', 'guest.windows.11/New-GuestVM.ps1',
            'guest.amazon.linux.2023/Initialize-GuestImage.ps1', 'guest.amazon.linux.2023/New-GuestVM.ps1',
            'modules/Initialize-UbuntuServerImage.ps1', 'modules/New-UbuntuServerVM.ps1',
            'Enable-TestAutomation.ps1', 'Disable-TestAutomation.ps1') {
            @{ Script = "framework/host/windows.hyper-v/$relative" }
        }
    ) {
        $refusals = @(Get-HyperVRefusalText -Script $Script)
        $refusals.Count | Should -BeGreaterThan 0 -Because "$Script reports at least one refusal before it exits"
        $thrown = @(foreach ($refusal in $refusals) {
                $run = Invoke-HyperVScriptText -Text $refusal.Text -CallerErrorAction 'Stop'
                if ($run.Thrown -or -not $run.NextStatementRan -or $run.Succeeded -or $run.ExitCode -ne 9 -or @($run.Lines | Where-Object { $_ -like 'Error:*' }).Count -ne 1) {
                    "line $($refusal.Line): thrown=[$($run.Thrown)] exit=$($run.ExitCode) lines=$($run.Lines -join '|')"
                }
            })
        $thrown | Should -BeNullOrEmpty -Because 'each refusal writes one error record and leaves through its exit, so the caller reads the exit code and goes on'
    }
}
Describe 'Host control results preserve the caller contract' {
    It 'reports when the host settings were captured on <Platform>' -ForEach @(
        @{ Platform = 'ubuntu.kvm' }, @{ Platform = 'windows.hyper-v' }, @{ Platform = 'macos.utm' }
    ) {
        $source = Get-Content (Join-Path $script:RepoRoot "framework/host/$Platform/Disable-TestAutomation.ps1") -Raw
        $region = [regex]::Match($source, '(?ms)^# --- REGION: Read captured host settings\r?\n(.*?)(?=^# --- REGION:)')
        $region.Success | Should -BeTrue
        $stamp = '2026-01-01T12:34:56Z'
        function Read-HostAutomationState { @{ capturedUtc = $stamp } }
        function Format-YurunaOperatorMessage { param($Key, $Arguments) "$Key $($Arguments.capturedUtc)" }
        $InformationPreference = 'Continue'
        $records = @(& ([scriptblock]::Create($region.Groups[1].Value)) *>&1)
        $records.Count | Should -Be 1
        $records[0] | Should -BeOfType ([Management.Automation.InformationRecord])
        $records[0].MessageData | Should -BeExactly "host.operator_97b7a77dbbb6e9c9 $stamp"
    }

    It 'reports successful proxy removal only at Verbose on <Platform>' -ForEach @(
        @{ Platform = 'ubuntu.kvm'; Key = 'host.operator_b1305c31540ab9a6' }
        @{ Platform = 'windows.hyper-v'; Key = 'host.operator_06397ff6173863e8' }
        @{ Platform = 'macos.utm'; Key = 'host.operator_d4f53d6a06fdcc8f' }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction "framework/host/$Platform/modules/Yuruna.Host.psm1" 'Remove-HostProxy')))
        function Disable-LinuxHostProxy { $true }
        function Remove-WindowsHostProxy { }
        function Remove-MacHostProxy { param($NetworkService) $null = $NetworkService }
        function Invoke-MacElevationIfNeeded { }
        function Get-MacActiveNetworkService { 'fixture' }
        function networksetup { 'Enabled: No' }
        function Get-HostProxyBackupPath { Join-Path $TestDrive 'fixture-proxy.json' }
        $quiet = @(Remove-HostProxy -Confirm:$false -InformationAction Continue -Verbose:$false *>&1)
        $quiet.Count | Should -Be 1
        $quiet[0] | Should -BeTrue
        $verbose = @(Remove-HostProxy -Confirm:$false -InformationAction Continue -Verbose *>&1)
        @($verbose | Where-Object { $_ -is [Management.Automation.VerboseRecord] -and $_.Message -ceq $Key }).Count | Should -Be 1
        @($verbose | Where-Object { $_ -is [bool] }) | Should -BeTrue
    }

    It 'retains the outer Confirm setting through Restore-CapturedSetting on <Platform>' -ForEach @(
        @{ Platform = 'ubuntu.kvm' }, @{ Platform = 'windows.hyper-v' }
    ) {
        $source = Get-Content (Join-Path $script:RepoRoot "framework/host/$Platform/Disable-TestAutomation.ps1") -Raw
        $capture = [regex]::Match($source, '(?m)^\$Script:DisableCmdlet = \$PSCmdlet$').Value
        $restore = Get-SourceFunction "framework/host/$Platform/Disable-TestAutomation.ps1" 'Restore-CapturedSetting'
        function Restore-HostAutomationSetting { param($Cmdlet); return $Cmdlet.MyInvocation.BoundParameters['Confirm'] }
        $probe = [scriptblock]::Create("[CmdletBinding(SupportsShouldProcess)]param()`n" + $capture + "`n" + $restore + "`nRestore-CapturedSetting -Name fixture -Description fixture -Apply { }" )
        & $probe -Confirm:$false | Should -BeFalse
        & $probe -Confirm:$true | Should -BeTrue
    }
    It 'returns a single false when an old forwarder stops but its replacement fails' {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/windows.hyper-v/modules/Yuruna.Host.psm1' 'Add-PortForwarding')))
        function Test-IPv4Address { return $true }
        function Test-AdministratorAccess { return $true }
        function Get-PortMapStatePath { return (Join-Path $TestDrive 'port-map.json') }
        function Get-HyperVForwardedPort { return [int[]]@() }
        function Remove-SinglePortMap { param($Port) $null = $Port }
        function Stop-WindowsCachingProxyForwarder { return $true }
        function Add-CachingProxyServiceFirewallRule { }
        function Start-WindowsCachingProxyForwarder { return @{ Success = $false } }
        function netsh { }
        $output = @(Add-PortForwarding -VMIP '192.0.2.8' -Owner 'caching-proxy-service' -Port 80 -ProxyProtocolPort 80 -Confirm:$false -WarningAction SilentlyContinue)
        $output.Count | Should -Be 1
        $output[0] | Should -BeFalse
    }
}
Describe 'Switch repair budgets survive JSON DateTime conversion and operator culture' {
    It 'ages and rewrites the same UTC state under <Culture>' -ForEach @(
        @{ Culture = 'en-US' }, @{ Culture = 'de-DE' }, @{ Culture = 'pt-BR' }, @{ Culture = 'th-TH' }
    ) {
        $source = Get-SourceFunction 'framework/host/windows.hyper-v/modules/Yuruna.Host.psm1' 'Repair-YurunaExternalSwitch'
        $start = $source.IndexOf('    $attempts = 0')
        $end = $source.IndexOf('    if ($attempts -ge $MaxAttempts)', $start)
        $budget = $source.Substring($start, $end - $start)
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
        $recordSource = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$record' }, $true).Extent.Text
        $priorCulture = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo($Culture)
            $SwitchName = 'fixture'
            $ResetAfterHours = 24
            foreach ($age in 1, 25) {
                foreach ($asObject in $true, $false) {
                    $stamp = [datetime]::UtcNow.AddHours(-$age).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                    $state = @{ switchName = 'fixture'; attempts = 3; firstAttemptUtc = $stamp } | ConvertTo-Json | ConvertFrom-Json
                    if (-not $asObject) { $state.firstAttemptUtc = $stamp }
                    . ([scriptblock]::Create($budget))
                    $attempts | Should -Be $(if ($age -eq 25) { 0 } else { 3 })
                    $attempts++
                    . ([scriptblock]::Create($recordSource))
                    $record.firstAttemptUtc | Should -Match '^20\d\d-\d\d-\d\dT.*Z$'
                    if ($age -eq 1) { $record.firstAttemptUtc | Should -Be $stamp }
                }
            }
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $priorCulture }
    }
}
Describe 'Windows ISO adoption follows the configured VHD root' {
    It 'copies an existing default ISO to the configured root before success' {
        $source = Get-Content (Join-Path $script:RepoRoot 'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1') -Raw
        $start = $source.IndexOf('# --- REGION: Seek the base image')
        $end = $source.IndexOf('# --- REGION:', $start + 15)
        $body = $source.Substring($start, $end - $start)
        $defaultDownloadDir = Join-Path $TestDrive 'default'
        $downloadDir = Join-Path $TestDrive 'configured'
        [void](New-Item $defaultDownloadDir, $downloadDir -ItemType Directory)
        $defaultBaseFile = Join-Path $defaultDownloadDir 'fixture.iso'
        $baseImageFile = Join-Path $downloadDir 'fixture.iso'
        Set-Content $defaultBaseFile 'image-data'
        $fixture = Join-Path $TestDrive 'adopt.ps1'
        $variables = @('defaultDownloadDir', 'downloadDir', 'defaultBaseFile', 'baseImageFile') | ForEach-Object {
            '$' + $_ + " = '" + (Get-Variable $_ -ValueOnly).Replace("'", "''") + "'"
        }
        [IO.File]::WriteAllText($fixture, "function Format-YurunaOperatorMessage { 'fixture' }`n" + ($variables -join "`n") + "`n" + $body + "`nexit 9")
        & pwsh -NoProfile -NonInteractive -File $fixture | Out-Null
        $LASTEXITCODE | Should -Be 0
        Get-Content $baseImageFile -Raw | Should -Be (Get-Content $defaultBaseFile -Raw)
    }
}
Describe 'KVM capture lifetime belongs to its arming process' {
    It 'kills the complete capture tree when the window is dropped' {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' 'Stop-VMDhcpCapture')))
        $fixtureProcess = [pscustomobject]@{ HasExited = $false; EntireTree = $false }
        $fixtureProcess | Add-Member ScriptMethod Kill { param($EntireTree); $this.EntireTree = $EntireTree; $this.HasExited = $true }
        $fixtureProcess | Add-Member ScriptMethod WaitForExit { param($Timeout); return $Timeout -gt 0 }
        $script:YurunaDhcpCapture = @{ VMName = 'fixture'; ArmedUtc = 1; PcapPath = ''; Process = $fixtureProcess }
        Stop-VMDhcpCapture | Should -BeTrue
        $fixtureProcess.HasExited | Should -BeTrue
        $fixtureProcess.EntireTree | Should -BeTrue -Because 'tcpdump runs under timeout, so killing only the direct child leaves it capturing'
    }

    It 'redirects all standard streams, bounds quiet captures, and kills the complete capture tree' -Skip:(-not $IsLinux) {
        # Launched for real against a stand-in timeout that writes down its
        # arguments and what its standard streams are, then waits on a child
        # the way timeout waits on tcpdump.
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' 'Start-VMDhcpCapture')))
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' 'Stop-VMDhcpCapture')))
        function Get-YurunaGuestBridge { return @{ Bridge = 'fixture'; Network = 'fixture' } }
        function Get-VMMacAddress { return '52:54:00:00:00:01' }
        function Write-YurunaDhcpGap { throw 'Unexpected capture failure' }
        function Test-LiveProcess {
            param([int]$ID)
            # A killed process can linger as a zombie until it is reaped; that is not alive.
            try { $stat = [IO.File]::ReadAllText("/proc/$ID/stat") } catch { return $false }
            return (($stat -replace '^.*\)\s+', '').Substring(0, 1) -ne 'Z')
        }
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory $bin)
        [IO.File]::WriteAllText((Join-Path $bin 'timeout'), @'
#!/bin/bash
exec 3>"$0.partial"
printf 'arg|%s\n' "$@" >&3
for fd in 0 1 2; do
    printf 'fd%s|%s|%s\n' "$fd" "$(readlink "/proc/$$/fd/$fd")" "$(readlink "/proc/$PPID/fd/$fd")" >&3
done
IFS= read -r -t 5 line
printf 'stdin|%s\n' "$?" >&3
sleep 30 &
printf 'child|%s\n' "$!" >&3
exec 3>&-
mv "$0.partial" "$0.report"
wait
'@)
        [IO.File]::WriteAllText((Join-Path $bin 'tcpdump'), "#!/bin/sh`nexit 0`n")
        foreach ($tool in 'timeout', 'tcpdump') {
            [IO.File]::SetUnixFileMode((Join-Path $bin $tool), [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
        $savedPath = Save-YurunaTestEnvironment -Name 'PATH'
        $script:YurunaDhcpCapture = $null
        $script:YurunaDhcpWireRefusal = ''
        $stubPid = 0
        $childPid = 0
        try {
            $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH
            Start-VMDhcpCapture -VMName ('fixture-' + [guid]::NewGuid().ToString('N')) | Should -BeTrue
            $process = $script:YurunaDhcpCapture.Process
            $process | Should -Not -BeNullOrEmpty -Because 'a capture still running after the settle is kept as running'
            $stubPid = $process.Id
            $reportPath = Join-Path $bin 'timeout.report'
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while (-not (Test-Path -LiteralPath $reportPath) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
            $lines = @(Get-Content -LiteralPath $reportPath)
            $field = { param($Tag) @($lines | Where-Object { $_ -like "$Tag|*" } | ForEach-Object { $_.Substring($Tag.Length + 1) }) }
            @(& $field 'arg')[0..3] | Should -Be @('--signal=TERM', '--kill-after=5s', '300s', 'tcpdump') `
                -Because 'a quiet bridge never reaches the packet bound, so a wall clock has to end the capture'
            foreach ($fd in 0, 1, 2) {
                $own, $parent = @(& $field "fd$fd")[0] -split '\|', 2
                $own | Should -Match '^pipe:\[\d+\]$' -Because "fd $fd of the capture must be a pipe of the arming process"
                $own | Should -Not -Be $parent -Because "fd $fd must not be the arming process's own stream"
            }
            @(& $field 'stdin')[0] | Should -Be '1' -Because 'stdin is closed at once, so a reader gets end of file rather than a line or a wait'
            $childPid = [int]@(& $field 'child')[0]
            Stop-VMDhcpCapture | Should -BeTrue
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while (((Test-LiveProcess $stubPid) -or (Test-LiveProcess $childPid)) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
            Test-LiveProcess $stubPid | Should -BeFalse -Because 'the capture process is stopped with its window'
            Test-LiveProcess $childPid | Should -BeFalse -Because 'what the capture started is stopped with it'
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPath
            foreach ($id in $stubPid, $childPid) { if ($id -gt 0) { Stop-Process -ID $id -Force -ErrorAction SilentlyContinue } }
        }
    }
}
Describe 'KVM capture subprocess teardown' -Skip:(-not $IsLinux) {
    It 'releases the output pipe and capture process on <EndMode>' -ForEach @(
        @{ EndMode = 'process exit' }, @{ EndMode = 'module unload' }
    ) {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory $bin)
        $fakeCapture = Join-Path $bin 'tcpdump'
        $pidFile = Join-Path $bin 'capture.pid'
        [IO.File]::WriteAllText($fakeCapture, "#!/bin/bash`nprintf '%s\n' `"`$`$`" > `"`$YURUNA_CAPTURE_FIXTURE_PID`"`nsleep 30`n")
        [IO.File]::SetUnixFileMode($fakeCapture, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        $source = Get-YurunaSourceText -Path (Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1')
        $start = $source.IndexOf('$script:YurunaDhcpCapture = $null')
        $end = $source.IndexOf('$script:YurunaDhcpTrail', $start)
        $moduleBody = $source.Substring($start, $end - $start)
        foreach ($name in 'Start-VMDhcpCapture', 'Stop-VMDhcpCapture') {
            $moduleBody += "`n" + (Get-SourceFunction 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' $name)
        }
        $moduleBody += @'

function Get-YurunaGuestBridge { @{ Bridge = 'fixture'; Network = 'fixture' } }
function Get-VMMacAddress { '52:54:00:00:00:01' }
function Write-YurunaDhcpGap { param($Reason) throw $Reason }
'@
        $modulePath = Join-Path $bin 'Yuruna.Host.psm1'
        [IO.File]::WriteAllText($modulePath, $moduleBody)
        $fixture = Join-Path $bin 'arm.ps1'
        $body = "`$ErrorActionPreference = 'Stop'`nImport-Module '" + $modulePath.Replace("'", "''") + "' -DisableNameChecking`n"
        $body += "if (-not (Start-VMDhcpCapture -VMName 'fixture-lifetime')) { throw 'not armed' }`n"
        if ($EndMode -eq 'module unload') { $body += "Remove-Module Yuruna.Host`n" }
        $body += "'child-finished'`n"
        [IO.File]::WriteAllText($fixture, $body)
        $info = [Diagnostics.ProcessStartInfo]::new('pwsh')
        $info.UseShellExecute = $false
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $fixture) { $info.ArgumentList.Add($argument) }
        $info.Environment['PATH'] = $bin + [IO.Path]::PathSeparator + $env:PATH
        $info.Environment['YURUNA_CAPTURE_FIXTURE_PID'] = $pidFile
        $child = [Diagnostics.Process]::Start($info)
        $stdout = $child.StandardOutput.ReadToEndAsync()
        $stderr = $child.StandardError.ReadToEndAsync()
        try {
            $child.WaitForExit(8000) | Should -BeTrue
            $stdout.Wait(1000) | Should -BeTrue
            $child.ExitCode | Should -Be 0 -Because $stderr.GetAwaiter().GetResult()
            $stdout.GetAwaiter().GetResult() | Should -Match 'child-finished'
            [IO.File]::Exists($pidFile) | Should -BeTrue
            $capturePid = [int][IO.File]::ReadAllText($pidFile)
            Get-Process -ID $capturePid -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        } finally {
            if (-not $child.HasExited) { $child.Kill($true) }
            $child.Dispose()
            if ([IO.File]::Exists($pidFile)) {
                $capturePid = [int][IO.File]::ReadAllText($pidFile)
                Stop-Process -ID $capturePid -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

# --- REGION: Download agent provenance preserves local fingerprints
Describe 'Download agent provenance preserves local fingerprints' {
    It 'keeps <Artifact> current without an origin URL on <Platform>' -ForEach @(
        @{ Platform = 'macos.utm'; Artifact = 'al2023-test.arm64.qcow2'; MissingSource = '' },
        @{ Platform = 'ubuntu.kvm'; Artifact = 'al2023-test.x86_64.qcow2'; MissingSource = ' ' },
        @{ Platform = 'windows.hyper-v'; Artifact = 'al2023-test.hyperv.zip'; MissingSource = $null }
    ) {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/modules/Yuruna.Image.psm1' 'Invoke-DownloadAgentFirst')))
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/modules/Yuruna.HostDownload.psm1' 'Write-ImageSentinel')))
        function Resolve-DownloadAgentEndpoint { return 'http://192.0.2.10:8090/' }
        function Invoke-WebRequest { throw 'Agent metadata must not trigger an origin probe.' }
        function Request-DownloadAgentImage {
            param($BaseUrl, $HostPlatform, $ImageKey, $Arch, $Variant, $StagingPath, $DeadlineSeconds,
                $ExpectedFilenamePattern, $LocalFilename, $LocalByteCount)
            if ($LocalFilename) {
                $LocalFilename | Should -BeExactly $Artifact
                $LocalByteCount | Should -Be 4
                return @{ outcome = 'skipped' }
            }
            [IO.File]::WriteAllBytes($StagingPath, [byte[]]@(1, 2, 3, 4))
            return @{ outcome = 'downloaded'; filename = $Artifact; sourceUrl = $MissingSource; lastModified = '' }
        }
        $baseImage = Join-Path $TestDrive "$Platform.base-image"
        $originFile = Join-Path $TestDrive "$Platform.origin.txt"
        $request = @{
            HostPlatform = $Platform; ImageKey = 'guest.amazon.linux.2023'; Arch = 'arm64'
            StagingPath = (Join-Path $TestDrive "$Platform.download"); BaseImageFile = $baseImage; OriginFile = $originFile
        }
        $first = Invoke-DownloadAgentFirst @request
        $first.Result.outcome | Should -BeExactly 'downloaded'
        $first.Result.sourceUrl | Should -BeExactly "agent:http://192.0.2.10:8090/$Artifact"
        Move-Item -LiteralPath $request.StagingPath -Destination $baseImage
        Write-ImageSentinel -SourceUrl $first.Result.sourceUrl -OriginFile $originFile -SizeBytes 4 `
            -LastModified $first.Result.lastModified -Confirm:$false
        $lines = @(Get-Content -LiteralPath $originFile)
        $lines[0] | Should -BeExactly $Artifact
        $lines[2] | Should -BeExactly '4'
        (Invoke-DownloadAgentFirst @request).Result.outcome | Should -BeExactly 'skipped'
    }

    It 'preserves the supplied origin URL and Last-Modified metadata' {
        . ([scriptblock]::Create((Get-SourceFunction 'framework/host/modules/Yuruna.Image.psm1' 'Invoke-DownloadAgentFirst')))
        function Resolve-DownloadAgentEndpoint { return 'http://192.0.2.10:8090' }
        function Request-DownloadAgentImage {
            return @{ outcome = 'downloaded'; filename = 'al2023-test.qcow2';
                sourceUrl = 'https://cdn.example.invalid/al2023-test.qcow2'; lastModified = 'Fri, 09 Oct 2026 12:00:00 GMT' }
        }
        $result = Invoke-DownloadAgentFirst -HostPlatform 'ubuntu.kvm' -ImageKey 'guest.amazon.linux.2023' -Arch 'amd64' `
            -StagingPath (Join-Path $TestDrive 'origin.download') `
            -BaseImageFile (Join-Path $TestDrive 'origin.base-image') -OriginFile (Join-Path $TestDrive 'origin.origin.txt')
        $result.Result.sourceUrl | Should -BeExactly 'https://cdn.example.invalid/al2023-test.qcow2'
        $result.Result.lastModified | Should -BeExactly 'Fri, 09 Oct 2026 12:00:00 GMT'
    }
}

Describe 'Save-YurunaVMImage failures carry the class their stage recorded' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        $script:ProvisionModule = Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1'
        function New-GetImageFixture {
            param([string]$Body)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $folder = Join-Path $root 'framework/host/fixture/guest.fixture'
            $null = New-Item -ItemType Directory -Path $folder -Force
            Set-Content -LiteralPath (Join-Path $folder 'Initialize-GuestImage.ps1') -Value $Body
            return $root
        }
        function Invoke-FixtureGetImage {
            param([string]$Root)
            return (Invoke-GuestImageScript -HostSubdir 'framework/host/fixture' -GuestKey 'guest.fixture' -RepoRoot $Root -Force `
                -ResolveImagePath { param($GuestKey) $null = $GuestKey; $null } -WriteLine { param($Line) $null = $Line } -Confirm:$false)
        }
    }
    BeforeEach {
        $script:priorLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:priorLogDir }

    It 'files the class the stage recorded' {
        $root = New-GetImageFixture -Body "Import-Module '$($script:ProvisionModule)' -DisableNameChecking; Write-YurunaProvisionResult -Kind integrity -Message 'checksum mismatch'; exit 1"
        $r = Invoke-FixtureGetImage -Root $root
        $r.success | Should -BeFalse
        $r.failureClass | Should -Be 'source_integrity'
        $r.kind | Should -Be 'integrity'
        $env:YURUNA_PROVISION_RESULT | Should -BeNullOrEmpty -Because 'the path is named for the stage only'
    }
    It 'preserves the agent failure stage and class without copying raw errors or URLs' {
        $root = New-GetImageFixture -Body "Import-Module '$($script:ProvisionModule)' -DisableNameChecking; Write-YurunaProvisionResult -Kind integrity -Message 'https://example.invalid/?token=secret' -ImagePhase verify; exit 1"
        $r = Invoke-FixtureGetImage -Root $root
        $r.failureClass | Should -BeExactly source_integrity
        $r.errorMessage | Should -Match 'verify'
        $r.errorMessage | Should -Not -Match 'secret|https|exited with code'
    }
    It 'returns the missing media reason and staging location to the runner' {
        $detail = 'Windows 11 ARM64 ISO required. Microsoft refused the request. Copy to //nas/images/manual/arm64.stable'
        $root = New-GetImageFixture -Body "Import-Module '$($script:ProvisionModule)' -DisableNameChecking; Write-YurunaProvisionResult -Kind media -Message '$detail'; exit 1"
        $r = Invoke-FixtureGetImage -Root $root
        $r.success | Should -BeFalse
        $r.failureClass | Should -BeExactly 'image_media_required'
        $r.errorMessage | Should -BeExactly $detail
    }
    It 'keeps the network default for a stage that recorded nothing, even with a record left from an earlier run' {
        $stale = Join-Path $env:YURUNA_LOG_DIR 'provision/guest.fixture.GetImage.json'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $stale) -Force
        Set-Content -LiteralPath $stale -Value '{"kind":"integrity","message":"old"}'
        $root = New-GetImageFixture -Body 'exit 1'
        $r = Invoke-FixtureGetImage -Root $root
        $r.failureClass | Should -Be 'network_timeout'
        $r.kind | Should -Be ''
    }
    It 'files a guest this host has no Save-YurunaVMImage for as a plan the host cannot run' {
        $r = Invoke-GuestImageScript -HostSubdir 'framework/host/fixture' -GuestKey 'guest.absent' -RepoRoot $TestDrive -Force `
            -ResolveImagePath { param($GuestKey) $null = $GuestKey; $null } -WriteLine { param($Line) $null = $Line } -Confirm:$false
        $r.failureClass | Should -Be 'plan_invalid'
    }
    It 'reads no record that names an unknown kind' {
        $path = Join-Path $TestDrive 'odd.json'
        Set-Content -LiteralPath $path -Value '{"kind":"cosmic-ray"}'
        Read-YurunaProvisionResult -Path $path | Should -BeNullOrEmpty
    }
}

Describe 'Publish-YurunaBaseImage proves the swap before a sentinel can vouch for it' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.Image.psm1') -Force -DisableNameChecking
    }
    BeforeEach {
        $script:PubDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:PubDir
        $script:Download = Join-Path $script:PubDir 'downloaded.iso'
        $script:BaseFile = Join-Path $script:PubDir 'base.iso'
        $script:Previous = Join-Path $script:PubDir 'base.previous.iso'
        [IO.File]::WriteAllText($script:Download, 'new bytes')
        [IO.File]::WriteAllText($script:BaseFile, 'old bytes')
    }
    It 'keeps the old image as the previous one and publishes the download' {
        Publish-YurunaBaseImage -DownloadFile $script:Download -BaseImageFile $script:BaseFile -PreviousFile $script:Previous -ExpectedSize 9 -Confirm:$false | Should -BeTrue
        [IO.File]::ReadAllText($script:BaseFile) | Should -Be 'new bytes'
        [IO.File]::ReadAllText($script:Previous) | Should -Be 'old bytes'
        Test-Path -LiteralPath "$($script:BaseFile).publish.lock" | Should -BeFalse -Because 'the lock is released'
    }
    It 'puts the previous image back when the download cannot be moved into place' {
        Remove-Item -LiteralPath $script:Download
        { Publish-YurunaBaseImage -DownloadFile $script:Download -BaseImageFile $script:BaseFile -PreviousFile $script:Previous -ExpectedSize 9 -Confirm:$false } | Should -Throw
        [IO.File]::ReadAllText($script:BaseFile) | Should -Be 'old bytes'
    }
    It 'refuses a published image that does not hold the downloaded size and puts the previous one back' {
        { Publish-YurunaBaseImage -DownloadFile $script:Download -BaseImageFile $script:BaseFile -PreviousFile $script:Previous -ExpectedSize 4096 -Confirm:$false } | Should -Throw
        [IO.File]::ReadAllText($script:BaseFile) | Should -Be 'old bytes'
    }
    It 'leaves no base image behind when a first publish has the wrong size' {
        Remove-Item -LiteralPath $script:BaseFile
        { Publish-YurunaBaseImage -DownloadFile $script:Download -BaseImageFile $script:BaseFile -PreviousFile $script:Previous -ExpectedSize 4096 -Confirm:$false } | Should -Throw
        Test-Path -LiteralPath $script:BaseFile | Should -BeFalse -Because 'an image that exists is all the Windows skip guard asks for'
    }
    It 'leaves the images alone while another process publishes the same one' {
        $start = Get-YurunaProcessStartUtc -ProcessID $PID
        [IO.File]::WriteAllText("$($script:BaseFile).publish.lock", (ConvertTo-Json -Compress -InputObject ([ordered]@{ pid = $PID; startTicks = $start.Ticks })))
        { Publish-YurunaBaseImage -DownloadFile $script:Download -BaseImageFile $script:BaseFile -PreviousFile $script:Previous -ExpectedSize 9 -Confirm:$false } | Should -Throw
        [IO.File]::ReadAllText($script:BaseFile) | Should -Be 'old bytes'
        Test-Path -LiteralPath $script:Download | Should -BeTrue
    }
}

Describe 'Snapshot probes can say they do not know' {
    BeforeAll {
        function Invoke-LiftedProbe {
            param([string]$Driver, [string[]]$Name, [scriptblock]$Stubs, [scriptblock]$Call)
            $source = ($Name | ForEach-Object { Get-SourceFunction -Path "framework/host/$Driver/modules/Yuruna.Host.psm1" -Name $_ }) -join "`n"
            # A module-qualified cmdlet cannot be shadowed; the lifted copy calls
            # the stub by its bare name instead.
            $source = $source.Replace('Hyper-V\Get-VMCheckpoint', 'Get-VMCheckpoint')
            return (& { . $Stubs; . ([scriptblock]::Create($source)); & $Call })
        }
    }
    It 'KVM reads the snapshot list, whatever language libvirt answers in' {
        $stubs = { function Get-VMState { 'stopped' }; function Invoke-Virsh { param($VirshArgs) $null = $VirshArgs; $global:LASTEXITCODE = $script:VirshExit; $script:VirshLines } }
        $script:VirshExit = 0; $script:VirshLines = @('base', 'ubuntu.server.24.base', '')
        Invoke-LiftedProbe -Driver ubuntu.kvm -Name 'Get-VMDiskSnapshotState' -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'ubuntu.server.24.base' } | Should -Be 'present'
        Invoke-LiftedProbe -Driver ubuntu.kvm -Name 'Get-VMDiskSnapshotState' -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'other' } | Should -Be 'absent'
        $script:VirshExit = 1; $script:VirshLines = @('error: failed to connect to the hypervisor')
        Invoke-LiftedProbe -Driver ubuntu.kvm -Name 'Get-VMDiskSnapshotState' -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'unknown'
    }
    It 'Hyper-V lists the checkpoints and reads a failed listing as unknown' {
        $stubs = {
            function Get-VMState { 'stopped' }
            function Get-VMCheckpoint { param($VMName, $ErrorAction) $null = $VMName, $ErrorAction; if ($script:CheckpointThrows) { throw 'WMI did not answer' }; $script:Checkpoints }
            # The listing runs in the driver's bounded call; here it runs in place.
            function Invoke-HyperVLifecycleCmdlet { param($Verb, $VMName, $ScriptBlock, $ArgumentList) $null = $Verb, $VMName; & $ScriptBlock @ArgumentList }
        }
        $script:CheckpointThrows = $false; $script:Checkpoints = @([pscustomobject]@{ Name = 'base' })
        Invoke-LiftedProbe -Driver windows.hyper-v -Name 'Get-VMDiskSnapshotState' -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'present'
        $script:Checkpoints = @()
        Invoke-LiftedProbe -Driver windows.hyper-v -Name 'Get-VMDiskSnapshotState' -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'absent'
        $script:CheckpointThrows = $true
        Invoke-LiftedProbe -Driver windows.hyper-v -Name 'Get-VMDiskSnapshotState' -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'unknown'
    }
    It 'UTM tells a missing bundle from a host that cannot look, and an unread disk from a bare one' {
        $stubs = {
            function Get-UtmBundleDisk { param($VMName) $null = $VMName; @{ Ready = -not $script:BundleReason; Reason = $script:BundleReason; Disk = @([pscustomobject]@{ FullName = '/b/Data/disk.qcow2' }) } }
            function Invoke-UtmHostTool { param($Tool, $ArgumentList, $TimeoutSeconds) $null = $Tool, $ArgumentList, $TimeoutSeconds; @{ ExitCode = $script:QemuExit; StdOut = $script:QemuOut } }
            function Test-BoundedNativeResultComplete { param($Result) $null = $Result; $true }
        }
        $names = @('Get-VMDiskSnapshotState', 'Get-UtmDiskSnapshotState')
        $script:BundleReason = ''; $script:QemuExit = 0; $script:QemuOut = "Snapshot list:`nID TAG VM SIZE DATE`n1 base 0 B 2026-10-01"
        Invoke-LiftedProbe -Driver macos.utm -Name $names -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'present'
        Invoke-LiftedProbe -Driver macos.utm -Name $names -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'other' } | Should -Be 'absent'
        $script:QemuExit = 1
        Invoke-LiftedProbe -Driver macos.utm -Name $names -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'unknown'
        $script:BundleReason = 'missing-directory'
        Invoke-LiftedProbe -Driver macos.utm -Name $names -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'absent'
        $script:BundleReason = 'missing-tool'
        Invoke-LiftedProbe -Driver macos.utm -Name $names -Stubs $stubs -Call { Get-VMDiskSnapshotState -VMName vm -ID 'base' } | Should -Be 'unknown'
    }
    It 'Test-VMDiskSnapshot throws for an unknown answer on every host, so a caller''s indeterminate branch runs' -TestCases @(
        @{ Driver = 'ubuntu.kvm' }, @{ Driver = 'windows.hyper-v' }, @{ Driver = 'macos.utm' }) {
        param($Driver)
        $stubs = { function Get-VMDiskSnapshotState { param($VMName, $ID) $null = $VMName, $ID; $script:ProbeAnswer } }
        $script:ProbeAnswer = 'unknown'
        { Invoke-LiftedProbe -Driver $Driver -Name 'Test-VMDiskSnapshot' -Stubs $stubs -Call { Test-VMDiskSnapshot -VMName vm -ID 'base' } } | Should -Throw
        $script:ProbeAnswer = 'absent'
        Invoke-LiftedProbe -Driver $Driver -Name 'Test-VMDiskSnapshot' -Stubs $stubs -Call { Test-VMDiskSnapshot -VMName vm -ID 'base' } | Should -BeFalse
        $script:ProbeAnswer = 'present'
        Invoke-LiftedProbe -Driver $Driver -Name 'Test-VMDiskSnapshot' -Stubs $stubs -Call { Test-VMDiskSnapshot -VMName vm -ID 'base' } | Should -BeTrue
    }
}

Describe 'A host stage names the class of its failure' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.Image.psm1') -Force -DisableNameChecking
        $script:ProvisionModule = Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1'
        function New-NewVMFixture {
            param([string]$Body)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $folder = Join-Path $root 'framework/host/fixture/guest.fixture'
            $null = New-Item -ItemType Directory -Path $folder -Force
            Set-Content -LiteralPath (Join-Path $folder 'New-GuestVM.ps1') -Value "param([string]`$VMName)`n$Body"
            return $root
        }
    }
    BeforeEach {
        $script:priorLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:priorLogDir }

    It 'files a New-YurunaVM failure under the class its builder recorded' {
        $root = New-NewVMFixture -Body "Import-Module '$($script:ProvisionModule)' -DisableNameChecking; Write-YurunaProvisionResult -Kind unresponsive -Message 'virt-install gave no answer'; exit 1"
        $r = Invoke-GuestVMBuilder -HostSubdir 'framework/host/fixture' -GuestKey 'guest.fixture' -RepoRoot $root -VMName 'test-01' -Confirm:$false 6>$null
        $r.success | Should -BeFalse
        $r.failureClass | Should -Be 'hypervisor_unresponsive'
        $r.kind | Should -Be 'unresponsive'
        $r.errorMessage | Should -Match 'virt-install gave no answer'
        $env:YURUNA_PROVISION_RESULT | Should -BeNullOrEmpty -Because 'the path is named for the stage only'
    }
    It 'leaves the class to the caller for a builder that recorded nothing, even with a record left from an earlier run' {
        $stale = Get-YurunaProvisionResultPath -GuestKey 'guest.fixture' -Stage 'NewVM'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $stale) -Force
        Set-Content -LiteralPath $stale -Value '{"kind":"integrity","message":"old"}'
        $root = New-NewVMFixture -Body 'exit 1'
        $r = Invoke-GuestVMBuilder -HostSubdir 'framework/host/fixture' -GuestKey 'guest.fixture' -RepoRoot $root -VMName 'test-01' -Confirm:$false 6>$null
        $r.success | Should -BeFalse
        $r.ContainsKey('failureClass') | Should -BeFalse -Because 'the runner keeps provisioning_failure for a builder that said nothing'
    }
    It 'records why an image download stopped: <Case>' -ForEach @(
        @{ Case = 'the transfer failed'; Fetch = 'throw'; Policy = 'WarnAndDelete'; Kind = 'network' }
        @{ Case = 'the bytes failed their checksum'; Fetch = 'write'; Policy = 'WarnAndDelete'; Kind = 'integrity' }
        @{ Case = 'a mismatch the caller accepts'; Fetch = 'write'; Policy = 'WarnAndContinue'; Kind = '' }
    ) {
        $record = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
        $dest = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).img"
        $prior = Save-YurunaTestEnvironment -Name 'YURUNA_PROVISION_RESULT'
        $env:YURUNA_PROVISION_RESULT = $record
        $body = if ($Fetch -eq 'throw') { "throw 'The response ended prematurely.'" } else { "[IO.File]::WriteAllText(`$OutFile, 'served bytes')" }
        $null = New-Item -Path Function:global:Save-CachedHttpUri -Value ([scriptblock]::Create("param(`$Uri, `$OutFile) `$null = `$Uri; $body")) -Force
        try {
            $null = Save-ImageWithChecksum -SourceUrl 'https://images.example.invalid/disk.img' -DestPath $dest `
                -ExpectedSha256 ('0' * 64) -OnMismatch $Policy -RetryBudgetSeconds 0 -Confirm:$false -WarningAction SilentlyContinue 6>$null
            $result = Read-YurunaProvisionResult -Path $record
            if ($Kind) { $result.kind | Should -Be $Kind } else { $result | Should -BeNullOrEmpty }
        } finally {
            Restore-YurunaTestEnvironment -Saved $prior
            Remove-Item -LiteralPath Function:global:Save-CachedHttpUri -ErrorAction SilentlyContinue
        }
    }
    It 'records a Save-YurunaVMImage that cannot run on this architecture as a plan the host cannot run: <Script>' -Skip:(-not $IsLinux) -ForEach @(
        @{ Script = 'framework/host/ubuntu.kvm/guest.amazon.linux.2023/Initialize-GuestImage.ps1'; Arch = 'riscv64' }
        @{ Script = 'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1'; Arch = 'aarch64' }
        @{ Script = 'framework/host/ubuntu.kvm/guest.stash-service/Initialize-GuestImage.ps1'; Arch = 'riscv64' }
        @{ Script = 'framework/host/ubuntu.kvm/guest.ubuntu.server.24/Initialize-GuestImage.ps1'; Arch = 'riscv64' }
        @{ Script = 'framework/host/ubuntu.kvm/guest.ubuntu.server.26/Initialize-GuestImage.ps1'; Arch = 'riscv64' }
    ) {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $bin
        $uname = Join-Path $bin 'uname'
        [IO.File]::WriteAllText($uname, "#!/bin/sh`necho $Arch`n")
        & chmod +x $uname
        $record = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
        $prior = Save-YurunaTestEnvironment -Name 'PATH', 'YURUNA_PROVISION_RESULT'
        try {
            $env:PATH = "$bin$([IO.Path]::PathSeparator)$($prior.PATH)"
            $env:YURUNA_PROVISION_RESULT = $record
            $null = & (Get-Process -ID $PID).Path -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot $Script) 2>&1
            $LASTEXITCODE | Should -Be 1
        } finally {
            Restore-YurunaTestEnvironment -Saved $prior
        }
        $result = Read-YurunaProvisionResult -Path $record
        $result.kind | Should -Be 'unsupported'
        $result.failureClass | Should -Be 'plan_invalid' -Because 'a retry on the same host cannot change its architecture'
    }
    It 'files a Start-YurunaVM failure under the class the driver names' {
        $source = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'framework/runner/modules/Test.InnerRunner.psm1')
        $start = $source.IndexOf('# --- REGION: Start-YurunaVM', [StringComparison]::Ordinal)
        $end = $source.IndexOf('# --- REGION: Invoke-GuestOSSequence', $start, [StringComparison]::Ordinal)
        $block = $source.Substring($start, $end - $start)
        $block | Should -Match ([regex]::Escape("`$r['failureClass']"))
        $block | Should -Match "Complete-GuestStepFailure [^\r\n]*-StepName 'Start-YurunaVM' [^\r\n]*-FailureClass \`$startVMClass"
    }
}

Describe 'Hypervisor calls on contract paths are bounded' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        function Invoke-LiftedDriver {
            param([string]$Driver, [string[]]$Name, [scriptblock]$Stubs, [scriptblock]$Call)
            $source = ($Name | ForEach-Object { Get-SourceFunction -Path "framework/host/$Driver/modules/Yuruna.Host.psm1" -Name $_ }) -join "`n"
            return (& { . $Stubs; . ([scriptblock]::Create($source)); & $Call })
        }
        # A Hyper-V cmdlet by name, module-qualified or bare: any verb the module
        # ships on a VM or VHD noun. A driver's own functions on those nouns
        # (Start-YurunaVM, Get-VMState...) are told apart by the driver's definitions.
        $script:HyperVCmdletPattern = '^(Hyper-V\\)?(Add|Checkpoint|Compare|Complete|Connect|Convert|Copy|Debug|Disable|Disconnect|Dismount|Enable|Export|Get|Grant|Import|Measure|Merge|Mount|Move|New|Optimize|Remove|Rename|Repair|Reset|Resize|Restart|Restore|Resume|Revoke|Save|Set|Start|Stop|Suspend|Test|Update)-(VM|VHD)[A-Za-z]*$'
        # utmctl runs by the path the driver resolved, so a raw call names it
        # through a variable rather than by the literal name.
        $script:UtmToolPattern = '^(utmctl|osascript|\$(script:)?utmctl[A-Za-z]*)$'
        # Read-only Hyper-V calls the driver keeps in process, keyed
        # function|cmdlet, each with why (docs/source-consistency.md): a read on
        # a VM start or a frame capture stays out of a child so neither adds a
        # process start, and any other read is bounded by what bounds its caller.
        # A new raw call fails until it is bounded or listed here with its
        # reason, and a listed call that no longer exists fails too.
        $script:HyperVUnboundedCall = @{
            'Confirm-HyperVVMCreated|Hyper-V\Get-VM'                 = 'read-only registration check of a test guest after its bounded build; exported, and nothing in the repository calls it'
            'Get-HyperVDirectoryDiskOwner|Hyper-V\Get-VM'              = 'read-only storage inventory before an orphan directory is deleted, which refuses on a failed read; the step watchdog bounds it in a cycle, and service builds and operator cleanups run it outside one'
            'Get-HyperVDirectoryDiskOwner|Hyper-V\Get-VMHardDiskDrive' = 'read-only storage inventory before an orphan directory is deleted, which refuses on a failed read; the step watchdog bounds it in a cycle, and service builds and operator cleanups run it outside one'
            'Get-HyperVDirectoryDiskOwner|Hyper-V\Get-VMSnapshot'      = 'read-only storage inventory before an orphan directory is deleted, which refuses on a failed read; the step watchdog bounds it in a cycle, and service builds and operator cleanups run it outside one'
            'Repair-VMStorageLocation|Hyper-V\Get-VMHost'              = 'read-only sweep for VMs whose storage sits under another name; runs at admission, under the step watchdog in a cycle and in the operator debug loop'
            'Repair-VMStorageLocation|Hyper-V\Get-VM'                  = 'read-only sweep for VMs whose storage sits under another name; runs at admission, under the step watchdog in a cycle and in the operator debug loop'
            'Remove-HyperVTestVM|Hyper-V\Get-VMHost'                   = 'read-only disk-root lookup after the bounded Remove-VM, to find the directory to delete; the step watchdog bounds it in a cycle, and service starts and operator cleanups run it outside one'
            'Get-HyperVVMStartupMemory|Hyper-V\Get-VM'                 = 'read-only sizing of the Start-YurunaVM memory preflight, after the bounded state read; in process so a VM start adds no child process'
            'Get-HyperVVMStorageRequirement|Hyper-V\Get-VMHost'        = 'read-only disk-root read for an absent VM with a declared startup size, which only the project storage gate asks for, never a VM start; the step watchdog bounds it in a cycle'
            'Get-HyperVVMStorageRequirement|Hyper-V\Get-VMHardDiskDrive' = 'read-only storage preflight of Start-YurunaVM, after the bounded state read; in process so a VM start adds no child process'
            'Get-HyperVVMStorageRequirement|Hyper-V\Get-VHD'           = 'read-only storage preflight of Start-YurunaVM, after the bounded state read; in process so a VM start adds no child process'
            'Test-VMStorageCapacity|Hyper-V\Get-VMHost'                = 'read-only configuration-path read for the provisioning allowance (-ProvisioningMemoryBytes), which only the project storage gate asks for, never a VM start; the step watchdog bounds it in a cycle'
            'Get-VMConsoleSecondOpinion|Hyper-V\Get-VM'                = 'read-only CPU figure beside a console verdict already reached; runs only in a sequence step, under the step watchdog in a cycle'
            'Get-BestHostIP|Get-VMSwitch'                              = 'read-only switch inventory for the address a guest reaches the host at; the step watchdog bounds it in a cycle, and service starts and the host service run it outside one'
            'Get-GuestReachableHostIP|Get-VMSwitch'                    = 'read-only switch inventory for the address a guest reaches the host at; the step watchdog bounds it in a cycle, the guest diagnostic worker runs it under its own cap, and service builds and starts run it outside a cycle'
            'Get-CacheVMCandidateIP|Get-VMNetworkAdapter'              = 'read-only KVP address read of a VM object already resolved; the step watchdog bounds it in a cycle, and service builds and the caching-proxy start run it outside one'
            'Get-WindowsDefaultRoutePhysicalAdapter|Get-VMSwitch'      = 'read-only external-switch inventory on the host-network setup and repair path; the step watchdog bounds it in a cycle, and service builds run it outside one'
            'Test-YurunaExternalSwitchUplink|Get-VMSwitch'             = 'read-only external-switch inventory on the host-network setup and repair path; the step watchdog bounds it in a cycle, and service builds and the host service run it outside one'
            'Test-YurunaExternalSwitchUplink|Get-VMNetworkAdapter'     = 'read-only external-switch inventory on the host-network setup and repair path; the step watchdog bounds it in a cycle, and service builds and the host service run it outside one'
            'Test-YurunaManagementVnicAbsent|Get-VMNetworkAdapter'     = 'read-only external-switch inventory on the host-network setup and repair path; the step watchdog bounds it in a cycle, the guest diagnostic worker runs it under its own cap, and service builds and starts run it outside a cycle'
            'Wait-ExternalSwitchHostIpv4|Get-VMSwitch'                 = 'read-only external-switch inventory on the host-network setup and repair path; the step watchdog bounds it in a cycle, the guest diagnostic worker runs it under its own cap, and service builds and starts run it outside a cycle'
            'Resolve-DegradedExternalSwitchFallback|Get-VMSwitch'      = 'read-only external-switch inventory on the host-network setup and repair path; the step watchdog bounds it in a cycle, and service builds run it outside one'
            'Test-YurunaSwitchRepairable|Get-VMSwitch'                 = 'read-only external-switch inventory on the host-network setup and repair path; runs only in the cycle-start repair, under the step watchdog'
            'Repair-YurunaExternalSwitch|Get-VM'                       = 'read-only external-switch inventory on the host-network setup and repair path; the rebind beside it is bounded; runs only in the cycle-start repair, under the step watchdog'
            'Repair-YurunaExternalSwitch|Get-VMNetworkAdapter'         = 'read-only external-switch inventory on the host-network setup and repair path; the rebind beside it is bounded; runs only in the cycle-start repair, under the step watchdog'
            'Repair-YurunaExternalSwitch|Get-VMSwitch'                 = 'read-only external-switch inventory on the host-network setup and repair path; the rebind beside it is bounded; runs only in the cycle-start repair, under the step watchdog'
            'Initialize-YurunaExternalSwitch|Get-VMSwitch'            = 'read-only external-switch inventory on the host-network setup and repair path; the creation beside it is bounded; the step watchdog bounds it in a cycle, and service builds run it outside one'
            'Test-CacheVMOnYurunaExternalSwitch|Get-VM'                = 'read-only cache-VM attachment read on the host-network setup path; the step watchdog bounds it in a cycle, and the caching-proxy start and the host service run it outside one'
            'Test-CacheVMOnYurunaExternalSwitch|Get-VMNetworkAdapter'  = 'read-only cache-VM attachment read on the host-network setup path; the step watchdog bounds it in a cycle, and the caching-proxy start and the host service run it outside one'
            'Test-CacheVMOnYurunaExternalSwitch|Get-VMSwitch'          = 'read-only cache-VM attachment read on the host-network setup path; the step watchdog bounds it in a cycle, and the caching-proxy start and the host service run it outside one'
            'Get-WorkingCachingProxyUrl|Get-VM'                 = 'read-only cache-VM presence read of the cache discovery; the step watchdog bounds it in a cycle, and the caching-proxy start runs it outside one'
            'Resolve-CacheHostIP|Get-VM'                               = 'read-only cache-VM presence read of the cache discovery; the step watchdog bounds it in a cycle, and service builds run it outside one'
            'Start-VMSerialCapture|Hyper-V\Get-VMComPort'              = 'read-only serial pipe lookup when a capture is armed, which every VM start does; in process so a VM start adds no child process'
            'Save-VMNetworkState|Hyper-V\Get-VM'                       = 'read-only evidence capture of the VM network state after a failure; the step watchdog bounds it in a cycle, and the operator debug loop runs it outside one'
            'Save-VMNetworkState|Hyper-V\Get-VMNetworkAdapter'         = 'read-only evidence capture of the VM network state after a failure; the step watchdog bounds it in a cycle, and the operator debug loop runs it outside one'
            'Save-VMNetworkState|Hyper-V\Get-VMIntegrationService'     = 'read-only evidence capture of the VM network state after a failure; the step watchdog bounds it in a cycle, and the operator debug loop runs it outside one'
            'Get-HyperVScreenshot|Hyper-V\Get-VMVideo'                 = 'read-only guest resolution read before each frame capture; in process so a frame adds no child process'
            'Remove-HyperVGuestDefinition|Hyper-V\Get-VMHost'          = 'read-only disk-root lookup after the bounded Remove-VM, to check the directory a builder reuses; the step watchdog bounds it in a cycle, and service builds run it outside one'
            'Resolve-HyperVGuestSwitch|Get-VMSwitch'                   = 'read-only switch inventory of the guest builders, test and service alike; the step watchdog bounds it in a cycle, and service builds run it outside one'
            'Wait-HyperVServiceGuestAddress|Get-VMSwitch'              = 'read-only switch and adapter inventory of the service-guest address wait, which has its own deadline; runs only in service builds, outside any cycle'
            'Wait-HyperVServiceGuestAddress|Get-VMNetworkAdapter'      = 'read-only switch and adapter inventory of the service-guest address wait, which has its own deadline; runs only in service builds, outside any cycle'
            'Remove-OrphanedVMFileAccess|Hyper-V\Get-VM'               = 'read-only VM inventory before orphaned file-access entries are removed; the step watchdog bounds it in a cycle, and the operator cleanup runs it outside one'
        }
        function Get-DriverFunctionName {
            param([string]$Driver)
            $names = foreach ($file in (Get-YurunaDriverFile -Driver $Driver -RepoRoot $script:RepoRoot)) {
                $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
                $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name }
            }
            return @($names | Sort-Object -Unique)
        }
        # Every call of a hypervisor tool in the files that is not inside a script
        # block a bounded wrapper runs: Key is function|command (the function
        # empty for script-level code), Where names the file and line.
        function Find-RawHypervisorCall {
            param([string[]]$Path, [string[]]$Raw = @(), [string]$RawPattern = '', [string[]]$Wrapper = @(), [string[]]$Exclude = @())
            foreach ($file in $Path) {
                $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
                foreach ($command in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true)) {
                    $name = [string]$command.CommandElements[0].Extent.Text.Trim("'", '"')
                    if ($Exclude -contains $name) { continue }
                    if ($Raw -notcontains $name -and -not ($RawPattern -and $name -match $RawPattern)) { continue }
                    $wrapped = $false
                    $function = ''
                    for ($parent = $command.Parent; $parent; $parent = $parent.Parent) {
                        if ($parent -is [Management.Automation.Language.FunctionDefinitionAst]) {
                            if (-not $function) { $function = $parent.Name }
                            continue
                        }
                        if ($parent -is [Management.Automation.Language.ScriptBlockExpressionAst] -and
                            ($parent.Parent -is [Management.Automation.Language.CommandParameterAst] -or
                            $parent.Parent -is [Management.Automation.Language.CommandAst])) {
                            $owner = if ($parent.Parent -is [Management.Automation.Language.CommandAst]) { $parent.Parent } else { $parent.Parent.Parent }
                            if ($owner -is [Management.Automation.Language.CommandAst] -and $Wrapper -contains $owner.GetCommandName()) { $wrapped = $true; break }
                        }
                    }
                    if (-not $wrapped) {
                        [pscustomobject]@{ Key = "$function|$name"; Where = "$([IO.Path]::GetFileName($file)):$($command.Extent.StartLineNumber) $name" }
                    }
                }
            }
        }
        # Whether any of the processes is still running, waiting a little for the
        # system to finish taking down a tree that was just killed. A killed
        # process whose exit nobody has collected yet keeps its pid as a zombie,
        # which runs nothing.
        function Test-FixtureProcessRunning {
            param([int[]]$ID, [int]$WithinSeconds = 10)
            $deadline = [DateTime]::UtcNow.AddSeconds($WithinSeconds)
            while ($true) {
                $running = @($ID | Where-Object {
                        (Get-Process -ID $_ -ErrorAction SilentlyContinue) -and
                        -not ($IsLinux -and ([string](Get-Content -LiteralPath "/proc/$_/stat" -Raw -ErrorAction SilentlyContinue)) -match '^\d+ \(.*\) Z ')
                    })
                if ($running.Count -eq 0) { return $false }
                if ([DateTime]::UtcNow -ge $deadline) { return $true }
                Start-Sleep -Milliseconds 200
            }
        }
        # Live Hyper-V objects stand in as classes only a stand-in module makes:
        # no parameterless constructor and read-only properties, so a parameter
        # typed with one refuses the deserialized copy a bounded call hands back,
        # as the module's own cmdlets do.
        $script:HyperVFixtureType = @'
namespace YurunaFixture.HyperV {
    public enum VMState { Other = 1, Running = 2, Off = 3 }
    public sealed class VMNetworkAdapter {
        public VMNetworkAdapter(string vmName, string macAddress, string[] ipAddresses) { VMName = vmName; MacAddress = macAddress; IPAddresses = ipAddresses; }
        public string VMName { get; private set; }
        public string MacAddress { get; private set; }
        public string[] IPAddresses { get; private set; }
    }
    public sealed class VirtualMachine {
        public VirtualMachine(string name, VMState state, System.Guid id, VMNetworkAdapter[] networkAdapters) { Name = name; State = state; Id = id; NetworkAdapters = networkAdapters; }
        public string Name { get; private set; }
        public VMState State { get; private set; }
        public System.Guid Id { get; private set; }
        public System.DateTime CreationTime { get { return new System.DateTime(2026, 10, 27, 19, 16, 43, System.DateTimeKind.Utc); } }
        public long MemoryStartup { get { return 12884901888L; } }
        public VMNetworkAdapter[] NetworkAdapters { get; private set; }
    }
    public sealed class DvdDrive {
        public DvdDrive(string vmName, string path, int controllerNumber, int controllerLocation) { VMName = vmName; Path = path; ControllerNumber = controllerNumber; ControllerLocation = controllerLocation; }
        public string VMName { get; private set; }
        public string Path { get; private set; }
        public int ControllerNumber { get; private set; }
        public int ControllerLocation { get; private set; }
    }
}
'@
    }
    It 'KVM ends a virsh call that does not answer, and tells it from a refusal' -Skip:(-not $IsLinux) {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $bin
        $virsh = Join-Path $bin 'virsh'
        [IO.File]::WriteAllText($virsh, "#!/bin/sh`ncase `"`$*`" in *slow*) sleep 30;; *) echo 'error: refused' >&2; exit 1;; esac`n")
        & chmod +x $virsh
        $prior = Save-YurunaTestEnvironment -Name 'PATH'
        try {
            $env:PATH = "$bin$([IO.Path]::PathSeparator)$($prior.PATH)"
            $names = 'Invoke-Virsh', 'Invoke-VirshBounded', 'Test-DriverNativeResultComplete', 'Test-VirshLastCallUnanswered'
            $stubs = { $script:VirshUri = 'qemu:///system'; $script:VirshCallTimeoutSeconds = 120; $script:VirshLastCallUnanswered = $false }
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $slow = Invoke-LiftedDriver -Driver ubuntu.kvm -Name $names -Stubs $stubs -Call {
                $null = Invoke-Virsh -VirshArgs @('slow') -TimeoutSeconds 2
                @{ Exit = $LASTEXITCODE; Unanswered = (Test-VirshLastCallUnanswered) }
            }
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 20
            $slow.Exit | Should -Be 124
            $slow.Unanswered | Should -BeTrue
            $refused = Invoke-LiftedDriver -Driver ubuntu.kvm -Name $names -Stubs $stubs -Call {
                $lines = Invoke-Virsh -VirshArgs @('start', 'vm')
                @{ Exit = $LASTEXITCODE; Unanswered = (Test-VirshLastCallUnanswered); Lines = $lines }
            }
            $refused.Exit | Should -Be 1
            $refused.Unanswered | Should -BeFalse
            $refused.Lines | Should -Contain 'error: refused'
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
    }
    It 'KVM Start-YurunaVM files a start libvirt never answered as hypervisor_unresponsive, and a refusal as provisioning_failure' {
        $stubs = {
            function Get-VirshDomState { param($VMName) $null = $VMName; 'shut off' }
            function Start-VMDhcpCapture { param($VMName) $null = $VMName }
            function Invoke-Virsh { param($VirshArgs) $null = $VirshArgs; $script:VirshLastCallUnanswered = $script:FixtureUnanswered; $global:LASTEXITCODE = $script:FixtureExit; @('error: fixture') }
        }
        $names = 'Start-YurunaVM', 'New-KvmVerbFailure', 'Test-VirshLastCallUnanswered'
        $script:FixtureUnanswered = $true; $script:FixtureExit = 124
        (Invoke-LiftedDriver -Driver ubuntu.kvm -Name $names -Stubs $stubs -Call { Start-YurunaVM -VMName vm -Confirm:$false }).failureClass | Should -Be 'hypervisor_unresponsive'
        $script:FixtureUnanswered = $false; $script:FixtureExit = 1
        (Invoke-LiftedDriver -Driver ubuntu.kvm -Name $names -Stubs $stubs -Call { Start-YurunaVM -VMName vm -Confirm:$false }).failureClass | Should -Be 'provisioning_failure'
    }
    It 'UTM Start-YurunaVM files a control channel that stopped acting as hypervisor_unresponsive' {
        $stubs = {
            function Test-Path { param($Path) [string]$Path -like '*.utm' }
            function Get-VMStateRecord { param($VMName) $null = $VMName; @{ State = 'stopped' } }
            function Get-VncDisplayForVM { param($VMName) $null = $VMName; 1 }
            function Get-ClaimedVncDisplay { param($ExcludeVMName) $null = $ExcludeVMName; @() }
            function Find-FreeVncDisplay { param($Preferred, $ExcludeDisplays) $null = $ExcludeDisplays; $Preferred }
            function Get-VncDisplayFromBundle { param($VMName) $null = $VMName; 1 }
            function Test-VncDisplayInBundle { param($VMName, $Display) $null = $VMName, $Display; $true }
            function Start-UtmDialogWatchdog { }
            function Start-DetachedUtmProcess { param($Tool, $ArgumentList) $null = $Tool, $ArgumentList }
            function Save-UtmControlSnapshot { param($Trigger, $VMName) $null = $Trigger, $VMName }
            function Start-UtmVMWithRetry { param($VMName) $null = $VMName; @{ success = $false; errorMessage = 'no answer'; kind = 'apple-event'; controlHung = $script:FixtureHung; appleEventReason = 'timeout' } }
        }
        $script:FixtureHung = $true
        (Invoke-LiftedDriver -Driver macos.utm -Name 'Start-UtmVM' -Stubs $stubs -Call { Start-UtmVM -VMName vm -Confirm:$false }).failureClass | Should -Be 'hypervisor_unresponsive'
        $script:FixtureHung = $false
        (Invoke-LiftedDriver -Driver macos.utm -Name 'Start-UtmVM' -Stubs $stubs -Call { Start-UtmVM -VMName vm -Confirm:$false }).failureClass | Should -Be 'provisioning_failure'
    }
    It 'Hyper-V runs a lifecycle cmdlet under a cap and keeps its own error record' {
        $names = 'Invoke-HyperVBoundedCall', 'Invoke-HyperVLifecycleCmdlet'
        # An answered call pays for a pwsh start inside its cap, so only the
        # calls meant to reach the cap get a short one.
        $stubs = { $script:HyperVLifecycleTimeoutSeconds = 60 }
        $hungStubs = { $script:HyperVLifecycleTimeoutSeconds = 2 }
        $answer = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
            Invoke-HyperVBoundedCall -ArgumentList @('vm') -ScriptBlock { param($Name) "started $Name" }
        }
        $answer.TimedOut | Should -BeFalse
        $answer.Output | Should -Be 'started vm'
        $failed = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
            Invoke-HyperVBoundedCall -ScriptBlock { throw [System.InvalidOperationException]::new('insufficient memory') }
        }
        $failed.Error | Should -BeOfType [System.Management.Automation.ErrorRecord]
        $failed.Error.Exception | Should -BeOfType [System.InvalidOperationException] -Because 'the caller classifies the refusal from the record itself'
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $hung = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $hungStubs -Call {
            Invoke-HyperVBoundedCall -TimeoutSeconds 1 -ScriptBlock { Start-Sleep -Seconds 30 }
        }
        $hung.TimedOut | Should -BeTrue
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 15
        { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $hungStubs -Call {
                Invoke-HyperVLifecycleCmdlet -Verb 'Rename-VM' -VMName vm -ScriptBlock { Start-Sleep -Seconds 30 } } } |
            Should -Throw -ExpectedMessage 'host.hyperv_lifecycle_unanswered'
    }
    It 'Hyper-V ends a call that ignores the stop request at the cap and leaves none of its processes running' {
        # A .NET wait that PowerShell's stop request cannot interrupt, the shape of
        # a cmdlet blocked on a management service that took the call and never
        # answers. The call starts a process of its own first, so the whole tree
        # has to go at the cap.
        $marks = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $marks
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $hung = Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Invoke-HyperVBoundedCall' -Stubs { $script:HyperVLifecycleTimeoutSeconds = 60 } -Call {
            Invoke-HyperVBoundedCall -TimeoutSeconds 10 -ArgumentList @($marks) -ScriptBlock {
                param($Marks)
                $descendant = Start-Process -FilePath (Get-Process -ID $PID).Path -ArgumentList '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 90' -NoNewWindow -PassThru
                [IO.File]::WriteAllText((Join-Path $Marks 'pids'), "$PID $($descendant.Id)")
                [Threading.Thread]::Sleep(40000)
            }
        }
        $elapsed = $clock.Elapsed.TotalSeconds
        $hung.TimedOut | Should -BeTrue
        $elapsed | Should -BeLessThan 18 -Because 'a call that ignores the stop request must not hold the caller past its cap'
        $ids = @(([IO.File]::ReadAllText((Join-Path $marks 'pids'))).Trim() -split ' ' | ForEach-Object { [int]$_ })
        $ids.Count | Should -Be 2
        $ids[0] | Should -Not -Be $PID -Because 'the call runs in a process of its own'
        Test-FixtureProcessRunning -ID $ids | Should -BeFalse -Because 'the cap ends the call''s whole process tree'
    }
    It 'Hyper-V reports a bounded call whose child ends without its answer as an error' {
        # The child always writes one answer; a child that exits without it, or
        # never starts, did not run the call to the end, which is not a call
        # that found nothing.
        $names = 'Invoke-HyperVBoundedCall', 'Invoke-HyperVLifecycleCmdlet'
        $seen = @{}
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 60
            function Format-YurunaOperatorMessage { param($Key, $Arguments) if ($Key -eq 'host.hyperv_bounded_call_no_answer') { $seen.Arguments = $Arguments }; $Key }
        }
        # A temp folder of the case's own, so a request file left behind is seen.
        $temp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $temp
        $prior = Save-YurunaTestEnvironment -Name 'TMPDIR', 'TMP', 'TEMP'
        try {
            $env:TMPDIR = $temp; $env:TMP = $temp; $env:TEMP = $temp
            $silent = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                Invoke-HyperVBoundedCall -ArgumentList @('vm') -ScriptBlock { param($Name) $null = $Name; exit 3 }
            }
            $silent.TimedOut | Should -BeFalse
            $silent.Error | Should -BeOfType [System.Management.Automation.ErrorRecord]
            $silent.Error.Exception.Message | Should -Be 'host.hyperv_bounded_call_no_answer'
            @($silent.Output).Count | Should -Be 0
            $seen.Arguments.exitCode | Should -Be '3'
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Invoke-HyperVLifecycleCmdlet -Verb 'Get-VMCheckpoint' -VMName vm -ScriptBlock { exit 3 } } } |
                Should -Throw -ExpectedMessage 'host.hyperv_bounded_call_no_answer'
            $unstartedStubs = {
                $script:HyperVLifecycleTimeoutSeconds = 60
                function Format-YurunaOperatorMessage { param($Key, $Arguments) if ($Key -eq 'host.hyperv_bounded_call_no_answer') { $seen.Arguments = $Arguments }; $Key }
                function Invoke-BoundedNativeCommand {
                    $null = $args
                    @{ Started = $false; StartError = 'fixture launch refused'; TimedOut = $false; ExitCode = -1; StdOut = ''; StdErr = ''; KillFailed = $false }
                }
            }
            $unstarted = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $unstartedStubs -Call {
                Invoke-HyperVBoundedCall -ScriptBlock { 'listed' }
            }
            $unstarted.TimedOut | Should -BeFalse
            $unstarted.Error.Exception.Message | Should -Be 'host.hyperv_bounded_call_no_answer'
            @($unstarted.Output).Count | Should -Be 0
            $seen.Arguments.reason | Should -Be 'fixture launch refused'
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
        @(Get-ChildItem -LiteralPath $temp -Force -Filter 'yuruna-hyperv-call-*') | Should -BeNullOrEmpty -Because 'the request file goes whether or not a child read it'
    }
    It 'Hyper-V reports a call whose request cannot be written as that call''s error, never as a throw' {
        # The temp folder the request goes to does not exist, as a full or
        # unwritable one would refuse the write.
        $prior = Save-YurunaTestEnvironment -Name 'TMPDIR', 'TMP', 'TEMP'
        try {
            $missing = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $env:TMPDIR = $missing; $env:TMP = $missing; $env:TEMP = $missing
            $call = Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Invoke-HyperVBoundedCall' -Stubs { $script:HyperVLifecycleTimeoutSeconds = 60 } -Call {
                Invoke-HyperVBoundedCall -ScriptBlock { 'listed' }
            }
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
        $call.TimedOut | Should -BeFalse
        $call.Error | Should -BeOfType [System.Management.Automation.ErrorRecord]
        $call.Error.Exception.InnerException | Should -BeOfType [IO.DirectoryNotFoundException] -Because 'the write''s own error, with its code, is the call''s'
        @($call.Output).Count | Should -Be 0
    }
    It 'Hyper-V rebuilds a refusal from the child so it classifies as the cmdlet''s own error did' {
        # None of these messages carries a code a text match could find, so each
        # classification below comes from the HResult or the Win32 code alone.
        $names = 'Invoke-HyperVBoundedCall', 'Test-HostResourceExhaustionError', 'Get-HyperVStorageErrorCode'
        $answer = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs { $script:HyperVLifecycleTimeoutSeconds = 60 } -Call {
            $win32 = Invoke-HyperVBoundedCall -ScriptBlock { throw [ComponentModel.Win32Exception]::new(1450, 'Insufficient system resources exist to complete the requested service.') }
            $hresult = Invoke-HyperVBoundedCall -ScriptBlock { $refusal = [InvalidOperationException]::new("'vm' failed to start."); $refusal.HResult = -2147023446; throw $refusal }
            $diskFull = Invoke-HyperVBoundedCall -ScriptBlock { throw [Management.Automation.RuntimeException]::new('Move-VMStorage failed.', [IO.IOException]::new('There is not enough space on the disk.', -2147024784)) }
            $quota = Invoke-HyperVBoundedCall -ScriptBlock { throw [ComponentModel.Win32Exception]::new(39, 'The disk is full.') }
            $record = Invoke-HyperVBoundedCall -ScriptBlock {
                $refused = [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('refused'), 'VMRefused', 'ResourceUnavailable', $null)
                $refused.ErrorDetails = [Management.Automation.ErrorDetails]::new('The host refused the VM.')
                throw $refused
            }
            @{
                Win32 = $win32.Error; Win32Exhausted = Test-HostResourceExhaustionError -ErrorRecord $win32.Error
                HResult = $hresult.Error; HResultExhausted = Test-HostResourceExhaustionError -ErrorRecord $hresult.Error
                DiskFull = $diskFull.Error; DiskFullCode = Get-HyperVStorageErrorCode -ErrorRecord $diskFull.Error
                QuotaCode = Get-HyperVStorageErrorCode -ErrorRecord $quota.Error; QuotaExhausted = Test-HostResourceExhaustionError -ErrorRecord $quota.Error
                Record = $record.Error
            }
        }
        $original = [ComponentModel.Win32Exception]::new(1450, 'Insufficient system resources exist to complete the requested service.')
        $answer.Win32.Exception | Should -BeOfType [ComponentModel.Win32Exception]
        $answer.Win32.Exception.NativeErrorCode | Should -Be 1450
        $answer.Win32.Exception.HResult | Should -Be $original.HResult
        $answer.Win32.Exception.Message | Should -BeExactly $original.Message
        $answer.Win32Exhausted | Should -BeTrue -Because 'ERROR_NO_SYSTEM_RESOURCES is read from the Win32 code'
        $answer.HResult.Exception | Should -BeOfType [InvalidOperationException]
        $answer.HResult.Exception.HResult | Should -Be -2147023446
        $answer.HResult.Exception.Message | Should -BeExactly "'vm' failed to start."
        $answer.HResultExhausted | Should -BeTrue -Because 'ERROR_NO_SYSTEM_RESOURCES is read from the HResult'
        $answer.DiskFull.Exception.Message | Should -BeExactly 'Move-VMStorage failed.'
        $answer.DiskFull.Exception.InnerException | Should -BeOfType [IO.IOException]
        $answer.DiskFull.Exception.InnerException.HResult | Should -Be -2147024784
        $answer.DiskFullCode | Should -BeExactly '0x80070070' -Because 'a disk-full HResult anywhere in the chain is read'
        $answer.QuotaCode | Should -BeExactly '0x80070027'
        $answer.QuotaExhausted | Should -BeFalse
        $answer.Record.FullyQualifiedErrorId | Should -BeExactly 'VMRefused'
        $answer.Record.CategoryInfo.Category | Should -Be 'ResourceUnavailable'
        $answer.Record.Exception.Message | Should -BeExactly 'refused'
        "$($answer.Record)" | Should -BeExactly 'The host refused the VM.' -Because 'error details are what the record renders'
    }
    It 'Hyper-V call output keeps the properties callers read, and the warnings the call wrote' {
        $answer = Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Invoke-HyperVBoundedCall' -Stubs { $script:HyperVLifecycleTimeoutSeconds = 120 } -Call {
            Invoke-HyperVBoundedCall -ArgumentList @($script:HyperVFixtureType) -ScriptBlock {
                param($Type)
                if (-not ('YurunaFixture.HyperV.VirtualMachine' -as [type])) { Add-Type -TypeDefinition $Type }
                $adapter = [YurunaFixture.HyperV.VMNetworkAdapter]::new('vm', '00155D000001', [string[]]@('192.0.2.7', 'fe80::1'))
                Write-Warning 'The virtual machine is already in the specified state.'
                [YurunaFixture.HyperV.VirtualMachine]::new('vm', [YurunaFixture.HyperV.VMState]::Running, [guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b', @($adapter))
                $adapter
                [pscustomobject]@{ Made = 'amisad-build (6f1c)'; Listed = @('amisad-build', 'base') }
            } 3>&1
        }
        $warnings = @($answer | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $call = @($answer | Where-Object { $_ -is [hashtable] }) | Select-Object -First 1
        @($warnings | ForEach-Object Message) | Should -Be @('The virtual machine is already in the specified state.')
        $call.Error | Should -BeNullOrEmpty
        $vm, $adapter, $made = @($call.Output)
        $vm.Name | Should -BeExactly 'vm'
        ($vm.State -eq 'Running') | Should -BeTrue -Because 'an enumeration property reads as its name'
        ($vm.State -in @('Off', 'Running')) | Should -BeTrue
        "$($vm.State)" | Should -BeExactly 'Running'
        $vm.Id | Should -BeOfType [guid]
        $vm.Id.Guid | Should -BeExactly '1be1d34c-5633-449f-aaa9-c4e7190cb91b'
        $vm.CreationTime | Should -BeOfType [datetime]
        $vm.CreationTime.ToUniversalTime() | Should -Be ([datetime]::new(2026, 10, 27, 19, 16, 43, [DateTimeKind]::Utc))
        $vm.MemoryStartup | Should -BeOfType [long]
        $vm.MemoryStartup | Should -Be 12884901888
        @($vm.NetworkAdapters)[0] | Should -BeOfType [string] -Because 'an object nested in an output object arrives as its text, so a caller reads it with its own call'
        @($adapter.IPAddresses) | Should -Be @('192.0.2.7', 'fe80::1')
        $adapter.MacAddress | Should -BeExactly '00155D000001'
        $made.Made | Should -BeExactly 'amisad-build (6f1c)'
        @($made.Listed) | Should -Be @('amisad-build', 'base')
    }
    It 'Hyper-V passes a payload past the command-line limit and drains a child that floods its output' {
        $payload = 'p' * 3MB
        $answer = Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Invoke-HyperVBoundedCall' -Stubs { $script:HyperVLifecycleTimeoutSeconds = 120 } -Call {
            Invoke-HyperVBoundedCall -ArgumentList @($payload, @{ VMName = 'vm'; Count = 2; Dynamic = $true }) -ScriptBlock {
                param($Text, $Splat)
                # Past any pipe's buffer, on both streams, before the answer.
                [Console]::Out.Write('o' * 1MB)
                [Console]::Error.Write('e' * 1MB)
                [pscustomobject]@{ Echo = $Text; VMName = $Splat.VMName; Count = $Splat.Count; Dynamic = $Splat.Dynamic }
            }
        }
        $answer.TimedOut | Should -BeFalse
        $answer.Error | Should -BeNullOrEmpty
        $echo = @($answer.Output)[0]
        $echo.Echo.Length | Should -Be $payload.Length
        ($echo.Echo -ceq $payload) | Should -BeTrue
        $echo.VMName | Should -BeExactly 'vm'
        $echo.Count | Should -Be 2
        $echo.Dynamic | Should -BeOfType [bool]
    }
    It 'Hyper-V turns a VM off through the bounded call, under the verb''s own deadline, first and on the retry' {
        $calls = [Collections.Generic.List[hashtable]]::new()
        $stubs = {
            # The VM reads Running until the stop the case names has been issued.
            function Resolve-HyperVVM {
                param($VMName)
                $state = if ($calls.Count -ge $script:OffAfter) { 'Off' } else { 'Running' }
                [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ Name = $VMName; State = $state; Id = [guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b' }; Cause = 'ok' }
            }
            function Invoke-HyperVBoundedCall {
                param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                $calls.Add(@{ Script = "$ScriptBlock"; Arguments = @($ArgumentList); TimeoutSeconds = $TimeoutSeconds })
                @{ TimedOut = $true; Error = $null; Output = @() }
            }
            function Start-Job { throw 'a stop runs through the bounded call' }
            function Get-CimInstance { param($ClassName, $Filter) $null = $ClassName, $Filter }
            function Start-Sleep { param($Milliseconds) [Threading.Thread]::Sleep(20) }
        }
        $script:OffAfter = 1
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Stop-HyperVVMForce' -Stubs $stubs -Call {
            Stop-HyperVVMForce -VMName vm -StopTimeoutSeconds 7 -Confirm:$false
        } | Should -BeTrue
        $calls.Count | Should -Be 1
        $calls[0].TimeoutSeconds | Should -Be 7 -Because 'the TurnOff is capped at the verb''s own deadline'
        $calls[0].Script | Should -Match '-TurnOff'
        $calls[0].Arguments | Should -Be @('vm')
        # A worker lookup that does not answer finds no worker: the TurnOff is
        # retried under its own ten seconds.
        $calls.Clear()
        $script:OffAfter = 3
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Stop-HyperVVMForce' -Stubs $stubs -Call {
            Stop-HyperVVMForce -VMName vm -StopTimeoutSeconds 1 -Confirm:$false -WarningAction SilentlyContinue
        } | Should -BeTrue
        $calls.Count | Should -Be 3
        $calls[1].Script | Should -Match 'Win32_Process'
        $calls[1].Arguments | Should -Be @('1be1d34c-5633-449f-aaa9-c4e7190cb91b')
        $calls[1].TimeoutSeconds | Should -Be 30
        $calls[2].TimeoutSeconds | Should -Be 10
        $calls[2].Script | Should -Match '-TurnOff'
    }
    It 'Hyper-V kills the worker the bounded lookup names, and runs no CIM query in the runner' {
        $calls = [Collections.Generic.List[hashtable]]::new()
        $killed = [Collections.Generic.List[int]]::new()
        $cim = @{ Count = 0 }
        $stubs = {
            # The VM reads Running until its worker has been killed.
            function Resolve-HyperVVM {
                param($VMName)
                $state = if ($killed.Count -gt 0) { 'Off' } else { 'Running' }
                [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ Name = $VMName; State = $state; Id = [guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b' }; Cause = 'ok' }
            }
            # The TurnOff never answers; the worker lookup names one worker.
            function Invoke-HyperVBoundedCall {
                param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                $calls.Add(@{ Script = "$ScriptBlock"; Arguments = @($ArgumentList); TimeoutSeconds = $TimeoutSeconds })
                if ("$ScriptBlock" -match 'Win32_Process') { return @{ TimedOut = $false; Error = $null; Output = @(4242) } }
                @{ TimedOut = $true; Error = $null; Output = @() }
            }
            function Get-CimInstance { $cim.Count++ }
            function Invoke-CimMethod { $cim.Count++ }
            function Stop-Process { [CmdletBinding()] param($ID, [switch]$Force) $null = $Force; $killed.Add([int]$ID) }
            function Start-Sleep { param($Milliseconds) [Threading.Thread]::Sleep(20) }
        }
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Stop-HyperVVMForce' -Stubs $stubs -Call {
            Stop-HyperVVMForce -VMName vm -StopTimeoutSeconds 1 -Confirm:$false -WarningAction SilentlyContinue -InformationAction SilentlyContinue
        } | Should -BeTrue
        $cim.Count | Should -Be 0 -Because 'the worker lookup asks WMI from a capped child, never from the runner'
        @($killed) | Should -Be @(4242) -Because 'the worker the lookup named is the one killed'
        $lookups = @($calls | Where-Object { $_.Script -match 'Win32_Process' })
        $lookups.Count | Should -Be 1
        $lookups[0].Arguments | Should -Be @('1be1d34c-5633-449f-aaa9-c4e7190cb91b') -Because 'the lookup matches the VM id'
        $lookups[0].TimeoutSeconds | Should -BeGreaterThan 0
    }
    It 'Hyper-V reports a worker lookup that <Outcome> as such, and still retries the TurnOff' -ForEach @(
        @{ Outcome = 'did not answer'; TimedOut = $true; Failure = ''; Key = 'host.hyperv_worker_lookup_unanswered' }
        @{ Outcome = 'failed'; TimedOut = $false; Failure = 'fixture: the lookup child ended without its answer'; Key = 'host.hyperv_worker_lookup_failed' }
        @{ Outcome = 'found no worker'; TimedOut = $false; Failure = ''; Key = 'host.operator_631642be837a8711' }
    ) {
        $calls = [Collections.Generic.List[hashtable]]::new()
        $seen = [Collections.Generic.List[hashtable]]::new()
        $stubs = {
            function Format-YurunaOperatorMessage { param($Key, $Arguments) $seen.Add(@{ Key = $Key; Arguments = $Arguments }); $Key }
            # The VM reads Running until the TurnOff has been retried.
            function Resolve-HyperVVM {
                param($VMName)
                $state = if ($calls.Count -ge 3) { 'Off' } else { 'Running' }
                [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ Name = $VMName; State = $state; Id = [guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b' }; Cause = 'ok' }
            }
            # The TurnOff never answers; the worker lookup ends as the case says.
            function Invoke-HyperVBoundedCall {
                param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                $calls.Add(@{ Script = "$ScriptBlock"; Arguments = @($ArgumentList); TimeoutSeconds = $TimeoutSeconds })
                if ("$ScriptBlock" -notmatch 'Win32_Process') { return @{ TimedOut = $true; Error = $null; Output = @() } }
                $record = if ($Failure) { [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new($Failure), 'HyperVBoundedCallNoAnswer', 'InvalidResult', $null) }
                @{ TimedOut = $TimedOut; Error = $record; Output = @() }
            }
            function Stop-Process { throw 'a lookup that named no worker kills none' }
            function Start-Sleep { param($Milliseconds) [Threading.Thread]::Sleep(20) }
        }
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Stop-HyperVVMForce' -Stubs $stubs -Call {
            Stop-HyperVVMForce -VMName vm -StopTimeoutSeconds 1 -Confirm:$false -WarningAction SilentlyContinue
        } | Should -BeTrue
        $lookupKeys = 'host.hyperv_worker_lookup_unanswered', 'host.hyperv_worker_lookup_failed', 'host.operator_631642be837a8711'
        $reported = @($seen | Where-Object { $_.Key -in $lookupKeys })
        @($reported.Key) | Should -Be @($Key) -Because "a lookup that $Outcome is reported as that, and only that"
        $reported[0].Arguments.vmId | Should -BeExactly '1be1d34c-5633-449f-aaa9-c4e7190cb91b'
        if ($TimedOut) { $reported[0].Arguments.seconds | Should -Be "$($calls[1].TimeoutSeconds)" -Because 'the warning names the cap the lookup reached' }
        if ($Failure) { $reported[0].Arguments.message | Should -BeExactly $Failure -Because 'the lookup''s own error is what the operator reads' }
        $calls.Count | Should -Be 3
        $calls[2].Script | Should -Match '-TurnOff'
        $calls[2].TimeoutSeconds | Should -Be 10
    }
    It 'Hyper-V kills only the worker its lookup matches to the VM by <Match>' -ForEach @(
        @{ Match = 'its command line'; Id = '1be1d34c-5633-449f-aaa9-c4e7190cb91b'; Expected = '4242' }
        @{ Match = 'its owning account'; Id = '6f1c3a52-0d1e-4b7a-9c55-2b8f4c1d9e07'; Expected = '5353' }
        @{ Match = 'nothing when the VM id is empty'; Id = ''; Expected = '' }
    ) {
        $killed = [Collections.Generic.List[int]]::new()
        $turnOffs = @{ Count = 0 }
        $stubs = {
            # The VM reads Running until a worker is killed or the TurnOff is retried.
            function Resolve-HyperVVM {
                param($VMName)
                $state = if ($killed.Count -gt 0 -or $turnOffs.Count -ge 2) { 'Off' } else { 'Running' }
                [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ Name = $VMName; State = $state; Id = [pscustomobject]@{ Guid = $ID } }; Cause = 'ok' }
            }
            # The worker lookup runs here, against the CIM stand-ins below, as
            # the capped child runs it; the TurnOff never answers.
            function Invoke-HyperVBoundedCall {
                param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                $null = $TimeoutSeconds
                if ("$ScriptBlock" -notmatch 'Win32_Process') { $turnOffs.Count++; return @{ TimedOut = $true; Error = $null; Output = @() } }
                try { return @{ TimedOut = $false; Error = $null; Output = @(& $ScriptBlock @ArgumentList) } }
                catch { return @{ TimedOut = $false; Error = $_; Output = @() } }
            }
            # Two VMs' workers: one whose command line names its VM and whose
            # owner cannot be read, and one whose command line cannot be read
            # and whose owning account is named for its VM. Both carry the id
            # in upper case and the VM's own id is lower case, so a match has
            # to ignore case.
            function Get-CimInstance {
                param($ClassName, $Filter)
                $null = $ClassName, $Filter
                [pscustomobject]@{ ProcessID = [uint32]4242; CommandLine = '"C:\Windows\System32\vmwp.exe" 1BE1D34C-5633-449F-AAA9-C4E7190CB91B 0x6a8'; Owner = $null }
                [pscustomobject]@{ ProcessID = [uint32]5353; CommandLine = $null; Owner = '6F1C3A52-0D1E-4B7A-9C55-2B8F4C1D9E07' }
            }
            function Invoke-CimMethod {
                param([Parameter(ValueFromPipeline)]$InputObject, $MethodName)
                process {
                    if ($MethodName -eq 'GetOwner' -and $InputObject.Owner) { [pscustomobject]@{ ReturnValue = 0; Domain = 'NT VIRTUAL MACHINE'; User = $InputObject.Owner } }
                    else { [pscustomobject]@{ ReturnValue = 2 } }
                }
            }
            function Stop-Process { [CmdletBinding()] param($ID, [switch]$Force) $null = $Force; $killed.Add([int]$ID) }
            function Start-Sleep { param($Milliseconds) [Threading.Thread]::Sleep(20) }
        }
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Stop-HyperVVMForce' -Stubs $stubs -Call {
            Stop-HyperVVMForce -VMName vm -StopTimeoutSeconds 1 -Confirm:$false -WarningAction SilentlyContinue -InformationAction SilentlyContinue
        } | Should -BeTrue
        ($killed -join ',') | Should -BeExactly $Expected -Because 'only the worker of the VM being stopped is killed, and an empty id matches no worker'
    }
    It 'Hyper-V asks a guest to shut down through the bounded call, and stops waiting when it does not follow' {
        $calls = [Collections.Generic.List[hashtable]]::new()
        $stubs = {
            function Resolve-HyperVVM {
                param($VMName)
                $state = if ($script:Honors -and $calls.Count -ge 1) { 'Off' } else { 'Running' }
                [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ Name = $VMName; State = $state }; Cause = 'ok' }
            }
            function Invoke-HyperVBoundedCall {
                param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                $calls.Add(@{ Script = "$ScriptBlock"; Arguments = @($ArgumentList); TimeoutSeconds = $TimeoutSeconds })
                @{ TimedOut = $false; Error = $null; Output = @() }
            }
            function Start-Job { throw 'a shutdown request runs through the bounded call' }
            function Start-Sleep { param($Milliseconds) [Threading.Thread]::Sleep(20) }
        }
        $script:Honors = $true
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Request-HyperVVMShutdown' -Stubs $stubs -Call {
            Request-HyperVVMShutdown -VMName vm -ShutdownTimeoutSeconds 9 -Confirm:$false
        } | Should -BeTrue
        $calls.Count | Should -Be 1
        $calls[0].TimeoutSeconds | Should -Be 9 -Because 'the request is capped at the verb''s own deadline'
        $calls[0].Script | Should -Not -Match '-TurnOff'
        $calls[0].Arguments | Should -Be @('vm')
        $calls.Clear()
        $script:Honors = $false
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Request-HyperVVMShutdown' -Stubs $stubs -Call {
            Request-HyperVVMShutdown -VMName vm -ShutdownTimeoutSeconds 120 -Confirm:$false
        } | Should -BeFalse
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 60 -Because 'a request the guest answered without stopping is a refusal after a short grace, not a wait for the whole deadline'
    }
    It 'Hyper-V keeps a stop deadline outside the bounded call''s range inside it' {
        $calls = [Collections.Generic.List[hashtable]]::new()
        $stubs = {
            function Resolve-HyperVVM {
                param($VMName)
                $state = if ($calls.Count -ge 1) { 'Off' } else { 'Running' }
                [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ Name = $VMName; State = $state; Id = [guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b' }; Cause = 'ok' }
            }
            function Invoke-HyperVBoundedCall {
                param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                $null = $ScriptBlock, $ArgumentList
                $calls.Add(@{ TimeoutSeconds = $TimeoutSeconds })
                @{ TimedOut = $false; Error = $null; Output = @() }
            }
            function Start-Sleep { param($Milliseconds) [Threading.Thread]::Sleep(20) }
        }
        foreach ($case in @(@{ Given = 0; Cap = 1 }, @{ Given = 7200; Cap = 3600 })) {
            $calls.Clear()
            Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Stop-HyperVVMForce' -Stubs $stubs -Call {
                Stop-HyperVVMForce -VMName vm -StopTimeoutSeconds $case.Given -Confirm:$false
            } | Should -BeTrue
            $calls[0].TimeoutSeconds | Should -Be $case.Cap -Because "a TurnOff deadline of $($case.Given) s is capped inside the 1 to 3600 s the call takes"
            $calls.Clear()
            Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Request-HyperVVMShutdown' -Stubs $stubs -Call {
                Request-HyperVVMShutdown -VMName vm -ShutdownTimeoutSeconds $case.Given -Confirm:$false
            } | Should -BeTrue
            $calls[0].TimeoutSeconds | Should -Be $case.Cap -Because "a shutdown deadline of $($case.Given) s is capped inside the 1 to 3600 s the call takes"
        }
    }
    It 'Hyper-V keeps the code of a child the host refused to start, so the refusal classifies' {
        # A host out of commit can refuse the child before any Hyper-V cmdlet
        # runs; the code of that refusal is the evidence, as a cmdlet's is.
        $names = 'Invoke-HyperVBoundedCall', 'Test-HostResourceExhaustionError'
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 60
            function Format-YurunaOperatorMessage { param($Key, $Arguments) $null = $Arguments; $Key }
            function Invoke-BoundedNativeCommand {
                $null = $args
                @{ Started = $false; StartError = 'Insufficient system resources exist to complete the requested service.'
                    StartWin32Error = 1450; TimedOut = $false; ExitCode = -1; StdOut = ''; StdErr = ''; KillFailed = $false }
            }
        }
        $verdict = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
            $call = Invoke-HyperVBoundedCall -ScriptBlock { 'listed' }
            [pscustomobject]@{ Call = $call; Exhausted = Test-HostResourceExhaustionError -ErrorRecord $call.Error }
        }
        $verdict.Call.TimedOut | Should -BeFalse
        $verdict.Call.Error.Exception.Message | Should -Be 'host.hyperv_bounded_call_no_answer'
        $verdict.Call.Error.Exception.InnerException.NativeErrorCode | Should -Be 1450 -Because 'the launch''s own error stays in the chain'
        $verdict.Exhausted | Should -BeTrue -Because 'a host refusing the child for want of resources is the condition the start retry waits out'
    }
    It 'Hyper-V bounds a test-guest builder''s cmdlet and records the New-YurunaVM stage''s kind' {
        # The call runs in a child pwsh that loads modules by name, so the stand-in
        # Hyper-V module sits on the module path rather than in this session.
        $modules = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $modules 'Hyper-V')
        [IO.File]::WriteAllText((Join-Path $modules 'Hyper-V/Hyper-V.psm1'), @'
function Get-VM { param([string]$Name) if ($Name -eq 'absent') { throw [System.InvalidOperationException]::new("no VM named $Name") }; [pscustomobject]@{ Name = $Name } }
function Set-VMMemory { param([string]$VMName, [bool]$DynamicMemoryEnabled) throw [System.InvalidOperationException]::new('memory refused') }
function Start-VM { param([string]$Name) Start-Sleep -Seconds 30 }
'@)
        $recorded = [Collections.Generic.List[string]]::new()
        # The wrapper asks the exhaustion classifier about every refusal, so it
        # is lifted with the wrapper; none of these refusals is one.
        $names = 'Invoke-HyperVBoundedCall', 'Invoke-HyperVGuestBuildCmdlet', 'Test-HostResourceExhaustionError'
        # Long enough for an answered call's pwsh start; the hung one still
        # ends well inside the bound asserted below.
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 10
            function Write-YurunaProvisionResult { param($Kind, $Message) $recorded.Add("$Kind") }
        }
        $prior = Save-YurunaTestEnvironment -Name 'PSModulePath'
        try {
            $env:PSModulePath = "$modules$([IO.Path]::PathSeparator)$($prior.PSModulePath)"
            $vm = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Get-VM' -Parameter @{ Name = 'vm' }
            }
            $vm.Name | Should -Be 'vm'
            @($recorded) | Should -BeNullOrEmpty -Because 'an answered call records nothing'
            $absent = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Get-VM' -Parameter @{ Name = 'absent' } -Optional
            }
            $absent | Should -BeNullOrEmpty
            @($recorded) | Should -BeNullOrEmpty -Because 'an optional lookup''s refusal is its answer'
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Set-VMMemory' -Parameter @{ VMName = 'vm'; DynamicMemoryEnabled = $false } } } |
                Should -Throw -ExpectedMessage 'memory refused'
            @($recorded) | Should -Be @('tool')
            $clock = [Diagnostics.Stopwatch]::StartNew()
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Start-VM' -Parameter @{ Name = 'vm' } } } |
                Should -Throw -ExpectedMessage 'host.hyperv_lifecycle_unanswered'
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 20
            @($recorded) | Should -Be @('tool', 'unresponsive')
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
    }
    It 'Hyper-V names the commit position beside a start the host refused for want of system resources' {
        # The refusal names the guest's size and nothing about the host, and the
        # physical figure a reader reaches for next is the wrong one: the start
        # was charged against the commit limit, which a leaking parent partition
        # exhausts with gigabytes of physical memory still free.
        $modules = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $modules 'Hyper-V')
        [IO.File]::WriteAllText((Join-Path $modules 'Hyper-V/Hyper-V.psm1'), @'
function Start-VM { param([string]$Name) throw [System.InvalidOperationException]::new("'$Name' failed to start. Unable to allocate 12288 MB of RAM: Insufficient system resources exist to complete the requested service. (0x800705AA).") }
function Set-VMMemory { param([string]$VMName, [bool]$DynamicMemoryEnabled) throw [System.InvalidOperationException]::new('memory refused') }
'@)
        $recorded = [Collections.Generic.List[string]]::new()
        $names = 'Invoke-HyperVBoundedCall', 'Invoke-HyperVGuestBuildCmdlet', 'Test-HostResourceExhaustionError', 'Format-HostMemoryStatus'
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 60
            function Write-YurunaProvisionResult { param($Kind, $Message) $recorded.Add("${Kind}: $Message") }
            function Get-HostMemoryStatus { return @{ availableMb = 19661; committedBytes = 38440000000; commitLimitBytes = 48210000000; commitAvailableBytes = 9770000000; source = 'fixture' } }
        }
        $prior = Save-YurunaTestEnvironment -Name 'PSModulePath'
        try {
            $env:PSModulePath = "$modules$([IO.Path]::PathSeparator)$($prior.PSModulePath)"
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Start-VM' -Parameter @{ Name = 'vm' } } } |
                Should -Throw -ExpectedMessage '*0x800705AA*'
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Set-VMMemory' -Parameter @{ VMName = 'vm'; DynamicMemoryEnabled = $false } } } |
                Should -Throw -ExpectedMessage 'memory refused'
            @($recorded).Count | Should -Be 2
            $recorded[0] | Should -Match '^tool: Hyper-V\\Start-VM: .*0x800705AA.*; commit 35\.8 of 44\.9 GB charged, 9\.1 GB uncharged; 19\.2 GB physical available$'
            $recorded[1] | Should -Be 'tool: Hyper-V\Set-VMMemory: memory refused' -Because 'only a refusal for want of resources earns the memory position'
        } finally { Restore-YurunaTestEnvironment -Saved $prior }
    }
    It 'Hyper-V reads outside the lifecycle set answer unknown, nothing or false when the management service does not answer' {
        # A stand-in Hyper-V that answers at once, so a read that reached it raw
        # would report the VM; every read goes through the bounded call, which
        # here never answers.
        $modules = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $modules 'Hyper-V')
        [IO.File]::WriteAllText((Join-Path $modules 'Hyper-V/Hyper-V.psm1'), @'
function Get-VM { [CmdletBinding()] param([string]$Name) [pscustomobject]@{ Name = 'vm'; State = 'Running' } }
function Get-VMNetworkAdapter { [CmdletBinding()] param([string]$VMName, [Parameter(ValueFromPipeline)]$VM) process { [pscustomobject]@{ IPAddresses = @('192.168.7.9'); MacAddress = '00155D000001' } } }
function Get-VMHost { [CmdletBinding()] param() [pscustomobject]@{ VirtualHardDiskPath = 'C:\VHD' } }
function Get-VMDvdDrive { [CmdletBinding()] param([string]$VMName) [pscustomobject]@{ Path = 'C:\VHD\installer.iso' } }
function Set-VMFirmware { [CmdletBinding()] param([string]$VMName, $FirstBootDevice) }
'@)
        $names = 'Resolve-HyperVVM', 'Get-VMState', 'Get-VMIP', 'Get-VMMacAddress', 'Get-VMName', 'Get-YurunaVMImagePath', 'Set-VMInstallerMediaFirstBoot', 'Invoke-HyperVLifecycleCmdlet'
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 2
            function Invoke-HyperVBoundedCall { param($ScriptBlock, $ArgumentList, $TimeoutSeconds) $null = $ScriptBlock, $ArgumentList, $TimeoutSeconds; @{ TimedOut = $true; Error = $null; Output = @() } }
        }
        $prior = Save-YurunaTestEnvironment -Name 'PSModulePath'
        try {
            $env:PSModulePath = "$modules$([IO.Path]::PathSeparator)$($prior.PSModulePath)"
            # Loaded by name, so a module-qualified call in this runspace reaches
            # the stand-in and never the host's own Hyper-V module.
            Import-Module (Join-Path $modules 'Hyper-V/Hyper-V.psm1') -Force
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $answer = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                $named = try { @(Get-VMName) } catch { 'refused' }
                @{
                    State = Get-VMState -VMName vm
                    Ip    = Get-VMIP -VMName vm
                    Mac   = Get-VMMacAddress -VMName vm
                    Name  = $named
                    Image = Get-YurunaVMImagePath -GuestKey 'guest.ubuntu.server.24'
                    Boot  = Set-VMInstallerMediaFirstBoot -VMName vm -Confirm:$false
                }
            }
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 20
            $answer.State | Should -Be 'unknown' -Because 'an unanswered lookup is not an absence'
            $answer.Ip | Should -BeNullOrEmpty
            $answer.Mac | Should -BeNullOrEmpty
            $answer.Name | Should -Be 'refused' -Because 'an inventory that did not answer is not an empty host'
            $answer.Image | Should -BeNullOrEmpty
            $answer.Boot | Should -BeFalse
        } finally {
            Remove-Module -Name 'Hyper-V' -Force -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $prior
        }
    }
    It 'Hyper-V refuses a rename when the storage root does not answer, before the registration changes' {
        $modules = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $modules 'Hyper-V')
        $renamed = Join-Path $modules 'renamed.txt'
        [IO.File]::WriteAllText((Join-Path $modules 'Hyper-V/Hyper-V.psm1'), @"
function Get-VM { [CmdletBinding()] param([string]`$Name) if (`$Name -and `$Name -ne 'vm') { throw "no VM `$Name" }; [pscustomobject]@{ Name = 'vm'; State = 'Off' } }
function Get-VMHost { [CmdletBinding()] param() [pscustomobject]@{ VirtualHardDiskPath = '$modules' } }
function Get-VMNetworkAdapter { [CmdletBinding()] param([string]`$VMName) [pscustomobject]@{ MacAddress = '00155D000001' } }
function Set-VMNetworkAdapter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]`$InputObject, `$StaticMacAddress) process { } }
function Rename-VM { [CmdletBinding(SupportsShouldProcess)] param([string]`$Name, [string]`$NewName) if (`$PSCmdlet.ShouldProcess(`$Name)) { [IO.File]::AppendAllText('$renamed', "`$Name->`$NewName") } }
function Move-VMStorage { [CmdletBinding(SupportsShouldProcess)] param([string]`$VMName, [string]`$DestinationStoragePath) `$null = `$PSCmdlet.ShouldProcess(`$VMName) }
"@)
        $names = 'Rename-YurunaVM', 'Resolve-HyperVVM', 'Invoke-HyperVLifecycleCmdlet'
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 2
            # Presence answers; the storage root read never does.
            function Invoke-HyperVBoundedCall {
                param($ScriptBlock, $ArgumentList = @(), $TimeoutSeconds)
                $null = $TimeoutSeconds
                if ("$ScriptBlock" -match 'Get-VMHost') { return @{ TimedOut = $true; Error = $null; Output = @() } }
                try { @{ TimedOut = $false; Error = $null; Output = @(& $ScriptBlock @ArgumentList) } }
                catch { @{ TimedOut = $false; Error = $_; Output = @() } }
            }
            function Resolve-YurunaRenameMac { $null }
            function Register-YurunaRenameMac { }
        }
        $prior = Save-YurunaTestEnvironment -Name 'PSModulePath'
        try {
            $env:PSModulePath = "$modules$([IO.Path]::PathSeparator)$($prior.PSModulePath)"
            Import-Module (Join-Path $modules 'Hyper-V/Hyper-V.psm1') -Force
            $answer = Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                Rename-YurunaVM -VMName vm -NewName vm2 -Confirm:$false -WarningAction SilentlyContinue
            }
            $answer | Should -BeFalse -Because 'a destination that cannot be checked is not clear'
            Test-Path -LiteralPath $renamed | Should -BeFalse -Because 'nothing was renamed'
        } finally {
            Remove-Module -Name 'Hyper-V' -Force -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $prior
        }
    }
    It 'the service-guest build ends at the cap when Hyper-V does not answer its first cmdlet' {
        $modules = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $modules 'Hyper-V')
        [IO.File]::WriteAllText((Join-Path $modules 'Hyper-V/Hyper-V.psm1'), @'
function New-VM { [CmdletBinding()] param([string]$Name, [int]$Generation, [int64]$MemoryStartupBytes, [string]$SwitchName, [string]$VHDPath) }
function Set-VMNetworkAdapter { [CmdletBinding()] param([string]$VMName, [string]$StaticMacAddress) }
function Set-VM { [CmdletBinding()] param([string]$Name, [int64]$MemoryStartupBytes, [int64]$MemoryMinimumBytes, [int64]$MemoryMaximumBytes, [bool]$AutomaticCheckpointsEnabled) }
function Set-VMMemory { [CmdletBinding()] param([string]$VMName, [bool]$DynamicMemoryEnabled) }
function Set-VMFirmware { [CmdletBinding()] param([string]$VMName, [string]$EnableSecureBoot) }
function Add-VMDvdDrive { [CmdletBinding()] param([string]$VMName, [string]$Path) }
function Set-VMProcessor { [CmdletBinding()] param([string]$VMName, [int]$Count) }
'@)
        $names = 'New-HyperVServiceGuest', 'Invoke-HyperVLifecycleCmdlet'
        $stubs = {
            $script:HyperVLifecycleTimeoutSeconds = 2
            function Invoke-HyperVBoundedCall { param($ScriptBlock, $ArgumentList, $TimeoutSeconds) $null = $ScriptBlock, $ArgumentList, $TimeoutSeconds; @{ TimedOut = $true; Error = $null; Output = @() } }
            function Disable-HyperVHeartbeatForLinuxGuest { $false }
            function Limit-HyperVLinuxGuestCoreCount { param($RequestedCores) $RequestedCores }
        }
        $prior = Save-YurunaTestEnvironment -Name 'PSModulePath'
        try {
            $env:PSModulePath = "$modules$([IO.Path]::PathSeparator)$($prior.PSModulePath)"
            Import-Module (Join-Path $modules 'Hyper-V/Hyper-V.psm1') -Force
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    New-HyperVServiceGuest -VMName vm -SwitchName sw -DiskPath 'C:\VHD\vm.vhdx' -SeedPath 'C:\VHD\seed.iso' -HostCores 8 -Confirm:$false } } |
                Should -Throw -ExpectedMessage 'host.hyperv_lifecycle_unanswered'
        } finally {
            Remove-Module -Name 'Hyper-V' -Force -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $prior
        }
    }
    It 'the raw-call scan sees a tool run by variable, in a process job and at script level, and not one under a wrapper' {
        $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [IO.File]::WriteAllText($fixture, @'
function Probe { param($UtmctlPath) & $UtmctlPath list }
function Force { Start-Job -ScriptBlock { Hyper-V\Stop-VM -Name 'vm' } }
function Bounded { Invoke-HyperVBoundedCall -ScriptBlock { Hyper-V\Get-VM -Name 'vm' } }
function Own { Get-VMState -VMName 'vm' }
& virsh list
Hyper-V\Start-VM -Name 'vm'
'@)
        @(Find-RawHypervisorCall -Path $fixture -RawPattern $script:UtmToolPattern | ForEach-Object { $_.Key }) | Should -Be @('Probe|$UtmctlPath')
        @(Find-RawHypervisorCall -Path $fixture -RawPattern $script:HyperVCmdletPattern -Wrapper @('Invoke-HyperVBoundedCall') -Exclude @('Get-VMState') |
            ForEach-Object { $_.Key }) | Should -Be @('Force|Hyper-V\Stop-VM', '|Hyper-V\Start-VM')
        @(Find-RawHypervisorCall -Path $fixture -Raw @('virsh') | ForEach-Object { $_.Key }) | Should -Be @('|virsh')
    }
    It 'calls no hypervisor tool outside its bounded wrapper on <Driver>' -ForEach @(
        @{ Driver = 'ubuntu.kvm'; Files = @('framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1', 'framework/host/ubuntu.kvm/modules/New-UbuntuServerVM.ps1',
                'framework/host/ubuntu.kvm/guest.amazon.linux.2023/New-GuestVM.ps1', 'framework/host/ubuntu.kvm/guest.windows.11/New-GuestVM.ps1',
                'framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1', 'framework/host/ubuntu.kvm/guest.ubuntu.server.26/New-GuestVM.ps1',
                'framework/host/ubuntu.kvm/guest.caching-proxy-service/New-GuestVM.ps1', 'framework/host/ubuntu.kvm/guest.stash-service/New-GuestVM.ps1',
                'framework/host/ubuntu.kvm/guest.pool-control-service/New-GuestVM.ps1', 'framework/host/ubuntu.kvm/guest.download-agent-service/New-GuestVM.ps1')
            Raw = @('virsh', 'virt-install'); RawPattern = ''; Wrapper = @(); ExcludeDriverFunction = ''; Allowed = $false }
        # Every Hyper-V cmdlet the driver's files call, bare or module-qualified,
        # runs under the bounded call, or is on the reviewed list with its reason.
        @{ Driver = 'windows.hyper-v'; Files = @('framework/host/windows.hyper-v/modules/Yuruna.Host.psm1')
            Raw = @(); RawPattern = 'Hyper-V'; Wrapper = @('Invoke-HyperVBoundedCall', 'Invoke-HyperVLifecycleCmdlet')
            ExcludeDriverFunction = 'windows.hyper-v'; Allowed = $true }
        @{ Driver = 'macos.utm'; Files = @('framework/host/macos.utm/modules/Yuruna.Host.psm1',
                'framework/host/macos.utm/guest.caching-proxy-service/New-GuestVM.ps1', 'framework/host/macos.utm/guest.stash-service/New-GuestVM.ps1',
                'framework/host/macos.utm/guest.pool-control-service/New-GuestVM.ps1', 'framework/host/macos.utm/guest.download-agent-service/New-GuestVM.ps1')
            Raw = @(); RawPattern = 'utm'; Wrapper = @(); ExcludeDriverFunction = ''; Allowed = $false }
        # The builders run as their own process: every Hyper-V cmdlet they call
        # goes through Invoke-HyperVGuestBuildCmdlet, which names it as data.
        @{ Driver = 'windows.hyper-v builders'; Files = @('framework/host/windows.hyper-v/modules/New-UbuntuServerVM.ps1',
                'framework/host/windows.hyper-v/guest.amazon.linux.2023/New-GuestVM.ps1', 'framework/host/windows.hyper-v/guest.windows.11/New-GuestVM.ps1',
                'framework/host/windows.hyper-v/guest.ubuntu.server.24/New-GuestVM.ps1', 'framework/host/windows.hyper-v/guest.ubuntu.server.26/New-GuestVM.ps1',
                'framework/host/windows.hyper-v/guest.caching-proxy-service/New-GuestVM.ps1', 'framework/host/windows.hyper-v/guest.stash-service/New-GuestVM.ps1',
                'framework/host/windows.hyper-v/guest.pool-control-service/New-GuestVM.ps1', 'framework/host/windows.hyper-v/guest.download-agent-service/New-GuestVM.ps1')
            Raw = @(); RawPattern = 'Hyper-V'; Wrapper = @(); ExcludeDriverFunction = 'windows.hyper-v'; Allowed = $false }
    ) {
        # A driver root stands for every file of the driver, each scanned on its own
        # so a finding names the file and line it is on.
        $scanned = foreach ($file in $Files) {
            $driver = Resolve-YurunaDriverPath -Path (Join-Path $script:RepoRoot $file)
            if ($driver) { Get-YurunaDriverFile -Driver $driver.Driver } else { Join-Path $script:RepoRoot $file }
        }
        $pattern = switch ($RawPattern) { 'Hyper-V' { $script:HyperVCmdletPattern } 'utm' { $script:UtmToolPattern } default { '' } }
        $exclude = if ($ExcludeDriverFunction) { Get-DriverFunctionName -Driver $ExcludeDriverFunction } else { @() }
        $allowed = if ($Allowed) { $script:HyperVUnboundedCall } else { @{} }
        $found = @(Find-RawHypervisorCall -Path $scanned -Raw $Raw -RawPattern $pattern -Wrapper $Wrapper -Exclude $exclude)
        @($found | Where-Object { -not $allowed.ContainsKey($_.Key) } | ForEach-Object { $_.Where }) |
            Should -BeNullOrEmpty -Because 'a hypervisor that stops answering must become a classified fault inside a deadline, not a watchdog kill'
        $seen = @($found | ForEach-Object { $_.Key })
        @($allowed.Keys | Where-Object { $seen -notcontains $_ }) | Should -BeNullOrEmpty -Because 'a listed call that no longer exists comes off the list'
    }
    Context 'when a Hyper-V caller holds only what crosses the bounded call''s process boundary' {
        BeforeAll {
            if (-not ('YurunaFixture.HyperV.VirtualMachine' -as [type])) { Add-Type -TypeDefinition $script:HyperVFixtureType }
            function New-FixtureVM {
                param([string]$Name, [string]$State = 'Off', [string]$MacAddress = '00155D000001', [string[]]$IPAddress = @())
                $adapter = [YurunaFixture.HyperV.VMNetworkAdapter]::new($Name, $MacAddress, $IPAddress)
                [YurunaFixture.HyperV.VirtualMachine]::new($Name, [YurunaFixture.HyperV.VMState]$State, [guid]::NewGuid(), @($adapter))
            }
            # The bounded call's process boundary, kept in this runspace: arguments
            # and output cross as CliXml at depth 1, as they do between the two
            # processes, so a caller that hands over a live object, or hands a
            # cmdlet one it got back, fails here as it would on a host.
            $script:CrossingStubs = {
                function Invoke-HyperVBoundedCall {
                    param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds)
                    $null = $TimeoutSeconds
                    $crossed = @(if ($ArgumentList.Count) { [Management.Automation.PSSerializer]::Deserialize([Management.Automation.PSSerializer]::Serialize($ArgumentList, 1)) })
                    try { $output = @(& $ScriptBlock @crossed) }
                    catch { return @{ TimedOut = $false; Error = $_; Output = @() } }
                    $back = @(if ($output.Count) { [Management.Automation.PSSerializer]::Deserialize([Management.Automation.PSSerializer]::Serialize($output, 1)) })
                    return @{ TimedOut = $false; Error = $null; Output = $back }
                }
                function Resolve-YurunaRenameMac { param($MacAddress, $VMName, $NewName) $null = $MacAddress, $VMName, $NewName; '00:15:5d:aa:bb:cc' }
                function Register-YurunaRenameMac { }
                function Get-NetNeighbor { }
                function Invoke-YurunaExternalArpProbe { param($SwitchName) $null = $SwitchName }
            }
            # Built from text so the stand-in cmdlets are not this suite's own. A
            # parameter that takes a live object is typed as the module's is.
            $script:CrossingHyperV = @'
param($Fixture)
function Get-VM {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string[]]$Name, [guid]$ID)
    $all = @($Fixture.VMs)
    if ($PSBoundParameters.ContainsKey('ID')) { $all = @($all | Where-Object { $_.Id -eq $ID }) }
    elseif ($Name) { $all = @($all | Where-Object { $Name -contains $_.Name }) }
    if ($all.Count -eq 0 -and ($Name -or $PSBoundParameters.ContainsKey('ID'))) { Write-Error "No virtual machine matches '$Name$ID'."; return }
    $all
}
function Get-VMNetworkAdapter {
    [CmdletBinding(DefaultParameterSetName = 'Name')]
    param([Parameter(ParameterSetName = 'Name', Position = 0)][string[]]$VMName, [Parameter(ParameterSetName = 'VM', ValueFromPipeline)][YurunaFixture.HyperV.VirtualMachine[]]$VM)
    process {
        $names = if ($PSCmdlet.ParameterSetName -eq 'VM') { @($VM | ForEach-Object { $_.Name }) } else { $VMName }
        @($Fixture.VMs | Where-Object { $names -contains $_.Name } | ForEach-Object { $_.NetworkAdapters })
    }
}
function Set-VMNetworkAdapter {
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)][YurunaFixture.HyperV.VMNetworkAdapter[]]$VMNetworkAdapter, [string]$StaticMacAddress)
    process { foreach ($adapter in $VMNetworkAdapter) { $Fixture.Pinned.Add("$($adapter.VMName)=$StaticMacAddress") } }
}
function Get-VMHost { [CmdletBinding()] param() [pscustomobject]@{ VirtualHardDiskPath = $Fixture.VhdRoot } }
function Get-VMHardDiskDrive {
    [CmdletBinding()]
    param([string[]]$VMName, $VMCheckpoint)
    if ($VMCheckpoint) { return }
    @($Fixture.Disks[$VMName[0]]) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Path = $_ } }
}
function Get-VMSnapshot { [CmdletBinding()] param([string[]]$VMName) $null = $VMName }
function Rename-VM {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Name, [string]$NewName)
    $Fixture.Renamed.Add("$Name->$NewName")
    $list = $Fixture.VMs
    for ($i = 0; $i -lt $list.Count; $i++) {
        $vm = $list[$i]
        if ($vm.Name -ne $Name) { continue }
        $adapters = @($vm.NetworkAdapters | ForEach-Object { [YurunaFixture.HyperV.VMNetworkAdapter]::new($NewName, $_.MacAddress, $_.IPAddresses) })
        $list[$i] = [YurunaFixture.HyperV.VirtualMachine]::new($NewName, $vm.State, $vm.Id, $adapters)
    }
}
function Move-VMStorage { [CmdletBinding(SupportsShouldProcess)] param([string]$VMName, [string]$DestinationStoragePath) $Fixture.Moved.Add("$VMName->$DestinationStoragePath") }
function Get-VMDvdDrive {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string[]]$VMName, [int]$ControllerNumber = -1, [int]$ControllerLocation = -1)
    @($Fixture.Dvds | Where-Object { $VMName -contains $_.VMName -and $ControllerNumber -in @(-1, $_.ControllerNumber) -and $ControllerLocation -in @(-1, $_.ControllerLocation) })
}
function Set-VMFirmware { [CmdletBinding()] param([string]$VMName, [YurunaFixture.HyperV.DvdDrive]$FirstBootDevice) $Fixture.FirstBoot.Add("${VMName}: $($FirstBootDevice.Path)") }
function Stop-VM {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)][YurunaFixture.HyperV.VirtualMachine[]]$VM, [switch]$Force, [switch]$TurnOff)
    process { foreach ($each in $VM) { $Fixture.Stopped.Add($each.Name) } }
}
function Remove-VM {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)][YurunaFixture.HyperV.VirtualMachine[]]$VM, [switch]$Force)
    process { foreach ($each in $VM) { $Fixture.Removed.Add($each.Name); [void]$Fixture.VMs.Remove($each) } }
}
function Get-VMSwitch { [CmdletBinding()] param([string]$Name) [pscustomobject]@{ Name = $Name; SwitchType = 'Internal' } }
Export-ModuleMember -Function *
'@
        }
        BeforeEach {
            $script:HyperVFixture = @{
                VMs = [Collections.Generic.List[object]]::new(); Disks = @{}; Dvds = [Collections.Generic.List[object]]::new()
                Pinned = [Collections.Generic.List[string]]::new(); FirstBoot = [Collections.Generic.List[string]]::new()
                Stopped = [Collections.Generic.List[string]]::new(); Removed = [Collections.Generic.List[string]]::new()
                Renamed = [Collections.Generic.List[string]]::new(); Moved = [Collections.Generic.List[string]]::new()
                VhdRoot = 'C:\VHD'
            }
            New-Module -Name 'Hyper-V' -ArgumentList $script:HyperVFixture -ScriptBlock ([scriptblock]::Create($script:CrossingHyperV)) | Import-Module -Force
        }
        AfterEach {
            Remove-Module -Name 'Hyper-V' -Force -ErrorAction SilentlyContinue
        }
        It 'Rename-YurunaVM re-pins the first adapter it read, found again inside the call that sets it' {
            $script:HyperVFixture.VMs.Add((New-FixtureVM -Name 'src'))
            $script:HyperVFixture.VhdRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Rename-YurunaVM', 'Resolve-HyperVVM', 'Invoke-HyperVLifecycleCmdlet' -Stubs $script:CrossingStubs -Call {
                Rename-YurunaVM -VMName src -NewName dst -Confirm:$false
            } | Should -BeTrue
            @($script:HyperVFixture.Renamed) | Should -Be @('src->dst')
            @($script:HyperVFixture.Pinned) | Should -Be @('dst=00155DAABBCC')
        }
        It 'Repair-HyperVVMStorageLocation re-pins the first adapter it read, found again inside the call that sets it' {
            $vacated = (Get-YurunaGuestMacAddress -VMName 'test-01') -replace ':', ''
            $script:HyperVFixture.VMs.Add((New-FixtureVM -Name 'snap-base' -MacAddress $vacated))
            $script:HyperVFixture.Disks['snap-base'] = @('C:\VHD\test-01\snap-base.vhdx')
            $names = 'Repair-HyperVVMStorageLocation', 'Get-HyperVDirectoryDiskOwner', 'Invoke-HyperVLifecycleCmdlet'
            Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $script:CrossingStubs -Call {
                Repair-HyperVVMStorageLocation -VMName 'snap-base' -Confirm:$false -InformationAction SilentlyContinue
            } | Should -BeTrue
            @($script:HyperVFixture.Pinned) | Should -Be @("snap-base=$((Get-YurunaGuestMacAddress -VMName 'snap-base') -replace ':', '')")
            @($script:HyperVFixture.Moved) | Should -Be @('snap-base->C:\VHD\snap-base')
        }
        It 'Set-VMInstallerMediaFirstBoot finds the installer drive again inside the call that sets it' {
            $script:HyperVFixture.Dvds.Add([YurunaFixture.HyperV.DvdDrive]::new('vm', '/vhd/vm/seed.iso', 0, 2))
            $script:HyperVFixture.Dvds.Add([YurunaFixture.HyperV.DvdDrive]::new('vm', '/vhd/installer.iso', 0, 1))
            Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Set-VMInstallerMediaFirstBoot', 'Invoke-HyperVLifecycleCmdlet' -Stubs $script:CrossingStubs -Call {
                Set-VMInstallerMediaFirstBoot -VMName vm -Confirm:$false
            } | Should -BeTrue
            @($script:HyperVFixture.FirstBoot) | Should -Be @('vm: /vhd/installer.iso')
        }
        It 'Remove-HyperVGuestDefinition stops and removes the VM it resolved, found again by its Id' {
            $script:HyperVFixture.VMs.Add((New-FixtureVM -Name 'svc' -State 'Running'))
            $script:HyperVFixture.VhdRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $names = 'Remove-HyperVGuestDefinition', 'Resolve-HyperVVM', 'Invoke-HyperVLifecycleCmdlet'
            $stubs = { . $script:CrossingStubs; function Test-HyperVDirectoryFreeToDelete { param($Directory) $null = $Directory; $true } }
            { Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Remove-HyperVGuestDefinition -VMName 'svc' -Confirm:$false -InformationAction SilentlyContinue } } | Should -Not -Throw
            @($script:HyperVFixture.Stopped) | Should -Be @('svc')
            @($script:HyperVFixture.Removed) | Should -Be @('svc')
        }
        It 'the address reads take a VM they hold only as data by its name' {
            $script:HyperVFixture.VMs.Add((New-FixtureVM -Name 'cache' -State 'Running' -MacAddress '00155D000002' -IPAddress '192.0.2.7', 'fe80::1'))
            $held = [Management.Automation.PSSerializer]::Deserialize([Management.Automation.PSSerializer]::Serialize($script:HyperVFixture.VMs[0], 1))
            @(Invoke-LiftedDriver -Driver windows.hyper-v -Name 'Get-CacheVMCandidateIP' -Stubs $script:CrossingStubs -Call {
                    Get-CacheVMCandidateIP -VM $held }) | Should -Be @('192.0.2.7')
            $names = 'Wait-HyperVServiceGuestAddress', 'Get-CacheVMCandidateIP', 'Resolve-HyperVVM'
            @(Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $script:CrossingStubs -Call {
                    $ProgressPreference = 'SilentlyContinue'
                    Wait-HyperVServiceGuestAddress -VMName 'cache' -SwitchName 'sw' -TimeoutSeconds 5 -InformationAction SilentlyContinue }) |
                Should -Be @('192.0.2.7')
        }
        It 'a builder names its first boot device by the image the drive holds, and the call finds the drive' {
            $modules = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $modules 'Hyper-V')
            $standIn = "Add-Type -TypeDefinition @'`n$($script:HyperVFixtureType)`n'@`n" + @'
function Get-VMDvdDrive {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string[]]$VMName)
    [YurunaFixture.HyperV.DvdDrive]::new($VMName[0], '/vhd/vm/seed.iso', 0, 2)
    [YurunaFixture.HyperV.DvdDrive]::new($VMName[0], '/vhd/base.iso', 0, 1)
}
function Set-VMFirmware { [CmdletBinding()] param([string]$VMName, [YurunaFixture.HyperV.DvdDrive]$FirstBootDevice) "first boot of ${VMName}: $($FirstBootDevice.Path)" }
'@
            [IO.File]::WriteAllText((Join-Path $modules 'Hyper-V/Hyper-V.psm1'), $standIn)
            $recorded = [Collections.Generic.List[string]]::new()
            $names = 'Invoke-HyperVBoundedCall', 'Invoke-HyperVGuestBuildCmdlet', 'Test-HostResourceExhaustionError'
            $stubs = {
                $script:HyperVLifecycleTimeoutSeconds = 120
                function Write-YurunaProvisionResult { param($Kind, $Message) $recorded.Add("${Kind}: $Message") }
            }
            $prior = Save-YurunaTestEnvironment -Name 'PSModulePath'
            try {
                $env:PSModulePath = "$modules$([IO.Path]::PathSeparator)$($prior.PSModulePath)"
                Invoke-LiftedDriver -Driver windows.hyper-v -Name $names -Stubs $stubs -Call {
                    Invoke-HyperVGuestBuildCmdlet -VMName vm -Command 'Hyper-V\Set-VMFirmware' -Parameter @{ VMName = 'vm'; FirstBootDevice = '/vhd/base.iso' }
                } | Should -Be 'first boot of vm: /vhd/base.iso'
                @($recorded) | Should -BeNullOrEmpty
            } finally { Restore-YurunaTestEnvironment -Saved $prior }
            foreach ($builder in 'framework/host/windows.hyper-v/modules/New-UbuntuServerVM.ps1', 'framework/host/windows.hyper-v/guest.windows.11/New-GuestVM.ps1') {
                $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot $builder)
                $text | Should -Match 'FirstBootDevice = \$baseImageFile' -Because "$builder names the drive by the image it holds"
                $text | Should -Not -Match 'Hyper-V\\Get-VMDvdDrive' -Because "$builder reads no drive object to hand to another call"
            }
        }
    }
}

Describe 'A disk snapshot save replaces the earlier one only once the new one is verified' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        function New-FakeHypervisor {
            param([hashtable]$VM, [string[]]$FailOn = @())
            $hv = [pscustomobject]@{ Vm = $VM; Log = [System.Collections.Generic.List[string]]::new(); FailOn = $FailOn }
            $primitive = @{
                State         = { param($Name) if ($hv.FailOn -contains "state:$Name") { 'unknown' } elseif ($hv.Vm.ContainsKey($Name)) { 'stopped' } else { 'absent' } }.GetNewClosure()
                SnapshotState = { param($Name, $ID) if (-not $hv.Vm.ContainsKey($Name)) { 'absent' } elseif ($hv.Vm[$Name] -contains $ID) { 'present' } else { 'absent' } }.GetNewClosure()
                Stop          = { param($Name) $hv.Log.Add("stop $Name"); $hv.Vm.ContainsKey($Name) -and $hv.FailOn -notcontains "stop:$Name" }.GetNewClosure()
                Rename        = { param($Name, $NewName)
                    $hv.Log.Add("rename $Name $NewName")
                    if ($hv.FailOn -contains "rename:$Name" -or -not $hv.Vm.ContainsKey($Name) -or $hv.Vm.ContainsKey($NewName)) { return $false }
                    $hv.Vm[$NewName] = $hv.Vm[$Name]; $hv.Vm.Remove($Name); return $true }.GetNewClosure()
                Remove        = { param($Name) $hv.Log.Add("remove $Name"); if ($hv.FailOn -contains "remove:$Name") { return $false }; $hv.Vm.Remove($Name); $true }.GetNewClosure()
                Snapshot      = { param($Name, $ID)
                    $hv.Log.Add("snapshot $Name $ID")
                    if ($hv.FailOn -contains "snapshot:$Name") { return $false }
                    $hv.Vm[$Name] = @(@($hv.Vm[$Name]) | Where-Object { $_ -ne $ID }) + $ID; $true }.GetNewClosure()
            }
            return [pscustomobject]@{ Hv = $hv; Primitive = $primitive }
        }
    }
    It 'snapshots the working VM under its final name' {
        $f = New-FakeHypervisor -VM @{ 'test-01' = @() }
        Invoke-YurunaDiskSnapshotSave -VMName 'test-01' -ID 'base' -Primitive $f.Primitive -Confirm:$false | Should -BeTrue
        ($f.Hv.Log -join '|') | Should -Be 'stop test-01|rename test-01 base|snapshot base base' -Because 'a KVM snapshot freezes the name it was taken under'
        $f.Hv.Vm.Keys | Should -Be @('base')
    }
    It 'replaces a stranded persisted VM instead of failing on its name, removing it only after the new snapshot is verified' {
        $f = New-FakeHypervisor -VM @{ 'test-01' = @(); 'base' = @() }
        Invoke-YurunaDiskSnapshotSave -VMName 'test-01' -ID 'base' -Primitive $f.Primitive -Confirm:$false | Should -BeTrue
        ($f.Hv.Log -join '|') | Should -Be 'stop test-01|rename base base.previous|rename test-01 base|snapshot base base|remove base.previous'
        @($f.Hv.Vm.Keys) | Should -Be @('base')
        $f.Hv.Vm['base'] | Should -Contain 'base'
    }
    It 'keeps the earlier persisted VM, its name and its snapshot when <Case>' -ForEach @(
        @{ Case = 'the snapshot fails'; FailOn = @('snapshot:base') }
        @{ Case = 'the working VM cannot take the name'; FailOn = @('rename:test-01') }
    ) {
        $f = New-FakeHypervisor -VM @{ 'test-01' = @(); 'base' = @('base') } -FailOn $FailOn
        Invoke-YurunaDiskSnapshotSave -VMName 'test-01' -ID 'base' -Primitive $f.Primitive -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $f.Hv.Vm['base'] | Should -Be @('base') -Because 'the verified snapshot survives a failed replacement'
        $f.Hv.Vm.ContainsKey('test-01') | Should -BeTrue -Because 'the working VM keeps its name'
        $f.Hv.Vm.ContainsKey('base.previous') | Should -BeFalse
        @($f.Hv.Log | Where-Object { $_ -like 'remove*' }) | Should -BeNullOrEmpty
    }
    It 'settles an interrupted save whose new snapshot was verified by removing the aside' {
        $f = New-FakeHypervisor -VM @{ 'test-02' = @(); 'base' = @('base'); 'base.previous' = @('base') }
        Invoke-YurunaDiskSnapshotSave -VMName 'test-02' -ID 'base' -Primitive $f.Primitive -Confirm:$false | Should -BeTrue
        $f.Hv.Log[0] | Should -Be 'remove base.previous'
        @($f.Hv.Vm.Keys) | Should -Be @('base')
    }
    It 'settles an interrupted save whose new snapshot was never verified by restoring the aside' {
        $f = New-FakeHypervisor -VM @{ 'test-02' = @(); 'base' = @(); 'base.previous' = @('base') } -FailOn @('snapshot:base')
        Invoke-YurunaDiskSnapshotSave -VMName 'test-02' -ID 'base' -Primitive $f.Primitive -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        ($f.Hv.Log[0..1] -join '|') | Should -Be 'remove base|rename base.previous base'
        $f.Hv.Vm['base'] | Should -Be @('base') -Because 'the verified snapshot from before the interruption is back under its name'
    }
    It 'changes nothing when it cannot tell whether <Name> exists' -ForEach @(@{ Name = 'base' }, @{ Name = 'base.previous' }) {
        $f = New-FakeHypervisor -VM @{ 'test-01' = @(); 'base' = @('base'); 'base.previous' = @('base') } -FailOn @("state:$Name")
        Invoke-YurunaDiskSnapshotSave -VMName 'test-01' -ID 'base' -Primitive $f.Primitive -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        @($f.Hv.Log | Where-Object { $_ -like 'remove*' -or $_ -like 'rename*' }) | Should -BeNullOrEmpty
    }
    It 'snapshots a working VM already named for the snapshot in place' {
        $f = New-FakeHypervisor -VM @{ 'base' = @('base') }
        Invoke-YurunaDiskSnapshotSave -VMName 'base' -ID 'base' -Primitive $f.Primitive -Confirm:$false | Should -BeTrue
        ($f.Hv.Log -join '|') | Should -Be 'stop base|snapshot base base'
    }
    It 'runs the same save on <Driver>, which hands it all six primitives' -ForEach @(
        @{ Driver = 'ubuntu.kvm' }, @{ Driver = 'windows.hyper-v' }, @{ Driver = 'macos.utm' }) {
        $ast = Get-YurunaDriverAst -Driver $Driver
        $save = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Save-VMDiskSnapshot' }, $true)
        $call = $save.Find({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-YurunaDiskSnapshotSave' }, $true)
        $call | Should -Not -BeNullOrEmpty
        $table = $call.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true)
        @($table.KeyValuePairs | ForEach-Object { $_.Item1.Extent.Text } | Sort-Object) | Should -Be @('Remove', 'Rename', 'Snapshot', 'SnapshotState', 'State', 'Stop')
    }
}

Describe 'Each owner adds and removes only its own host port forwards' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
        function New-PortMapLedger {
            param([hashtable]$Owner)
            $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
            foreach ($name in $Owner.Keys) {
                $rows = @($Owner[$name] | ForEach-Object { [pscustomobject]@{ HostPort = $_; VMPort = $_; ProxyProtocol = $false } })
                Set-YurunaPortMapOwner -Path $path -Owner $name -VMIP '192.0.2.20' -Mapping $rows -Confirm:$false | Should -BeTrue
            }
            return $path
        }
    }
    It 'records each owner beside the others, and drops an owner that holds nothing' {
        $path = New-PortMapLedger -Owner @{ 'stash-service' = @(2222); 'caching-proxy-service' = @(3128, 80) }
        $owners = Read-YurunaPortMapLedger -Path $path
        @($owners.Keys | Sort-Object) | Should -Be @('caching-proxy-service', 'stash-service')
        @($owners['caching-proxy-service'].mappings.hostPort) | Should -Be @(3128, 80)
        Set-YurunaPortMapOwner -Path $path -Owner 'caching-proxy-service' -Confirm:$false | Should -BeTrue
        @((Read-YurunaPortMapLedger -Path $path).Keys) | Should -Be @('stash-service')
        Test-Path -LiteralPath "$path.lock" | Should -BeFalse -Because 'the lock is released'
    }
    It 'reads a record written before owners were recorded as holding no owners' {
        $path = Join-Path $TestDrive 'legacy-port-map.json'
        Set-Content -LiteralPath $path -Value '{"vmIp":"192.0.2.20","ports":[80,3128],"mappings":[{"hostPort":80,"vmPort":80}]}'
        (Read-YurunaPortMapLedger -Path $path).Count | Should -Be 0
    }
    It 'releases the owner''s own ports, refuses another owner''s, and replaces an unrecorded forward only where it installs' {
        $owners = Read-YurunaPortMapLedger -Path (New-PortMapLedger -Owner @{ 'stash-service' = @(2222); 'caching-proxy-service' = @(3128, 3000) })
        $add = Get-YurunaPortMapPlan -Owner 'caching-proxy-service' -Owners $owners -HostPort @(3128, 80) -Discovered @(80, 2222, 3000, 3128, 9302)
        $add.Release | Should -Be @(80, 3000, 3128) -Because 'its own ports, and the unrecorded :80 it is about to install'
        $add.Conflict | Should -BeNullOrEmpty
        $steal = Get-YurunaPortMapPlan -Owner 'pool-control-service' -Owners $owners -HostPort @(2222)
        $steal.Conflict.Owner | Should -Be 'stash-service'
        $remove = Get-YurunaPortMapPlan -Owner 'caching-proxy-service' -Owners $owners -Discovered @(80, 2222, 3000, 3128, 9302) -Removing
        $remove.Release | Should -Be @(80, 3000, 3128, 9302) -Because 'an unrecorded forward predates owners and goes as it did before'
        $remove.Release | Should -Not -Contain 2222
    }
    It 'KVM: the cache''s port map leaves the stash forward in place' {
        $ledger = New-PortMapLedger -Owner @{ 'stash-service' = @(2222) }
        $script:Released = [System.Collections.Generic.List[int]]::new()
        $stubs = [scriptblock]::Create(@"
function Get-PortMapStatePath { '$ledger' }
function Get-KvmForwardedPort { [int[]]@(2222, 3128) }
function Remove-KvmPortForwarder { param(`$Port) `$script:Released.Add([int]`$Port) }
function Test-IPv4Address { param(`$Address) `$true }
function Test-Path { param(`$LiteralPath) [string]`$LiteralPath -like '*systemd-socket-proxyd' }
function Invoke-YurunaSudo { param(`$Argument, `$InputText) @{ ExitCode = 0; Output = '' } }
"@)
        $added = Invoke-LiftedDriverFunction -Driver ubuntu.kvm -Name 'Add-PortForwarding' -Stubs $stubs -Call {
            Add-PortForwarding -VMIP '192.168.122.10' -Owner 'caching-proxy-service' -Port 3128 -Confirm:$false 6>$null }
        $added | Should -BeTrue
        @($script:Released) | Should -Be @(3128)
        $owners = Read-YurunaPortMapLedger -Path $ledger
        @($owners['stash-service'].mappings.hostPort) | Should -Be @(2222)
        @($owners['caching-proxy-service'].mappings.hostPort) | Should -Be @(3128)
        $script:Released.Clear()
        Invoke-LiftedDriverFunction -Driver ubuntu.kvm -Name 'Remove-PortForwarding' -Stubs $stubs -Call {
            Remove-PortForwarding -Owner 'caching-proxy-service' -Confirm:$false } | Should -BeTrue
        @($script:Released) | Should -Be @(3128)
        @((Read-YurunaPortMapLedger -Path $ledger).Keys) | Should -Be @('stash-service')
    }
    It 'UTM: a subset re-map leaves the owner''s other forwarders running, and a removal stops only its own' {
        $ledger = New-PortMapLedger -Owner @{ 'caching-proxy-service' = @(3000, 3128); 'stash-service' = @(2222) }
        $script:Stopped = [System.Collections.Generic.List[int]]::new()
        $script:Gone = [System.Collections.Generic.List[int]]::new()
        $stubs = [scriptblock]::Create(@"
function Get-PortMapStatePath { '$ledger' }
function Get-UtmForwardedPort { [int[]]@(@(2222, 3000, 3128) | Where-Object { `$script:Gone -notcontains `$_ }) }
function Stop-CachingProxyForwarder { param(`$Port, [switch]`$Quiet) `$script:Stopped.Add([int]`$Port); `$script:Gone.Add([int]`$Port); `$true }
function Start-CachingProxyForwarder { param(`$CacheIP, `$Port, `$VMPort, [switch]`$PrependProxyV1) `$true }
function Test-IPv4Address { param(`$Address) `$true }
"@)
        Invoke-LiftedDriverFunction -Driver macos.utm -Name 'Add-PortForwarding' -Stubs $stubs -Call {
            Add-PortForwarding -VMIP '192.168.64.5' -Owner 'caching-proxy-service' -Port 3000 -Confirm:$false } | Should -BeTrue
        @($script:Stopped) | Should -BeNullOrEmpty -Because 'the per-cycle re-map asks for fewer ports than the start installed'
        @((Read-YurunaPortMapLedger -Path $ledger)['caching-proxy-service'].mappings.hostPort | Sort-Object) | Should -Be @(3000, 3128)
        Invoke-LiftedDriverFunction -Driver macos.utm -Name 'Remove-PortForwarding' -Stubs $stubs -Call {
            Remove-PortForwarding -Owner 'stash-service' -Confirm:$false } | Should -BeTrue
        @($script:Stopped) | Should -Be @(2222)
    }
    It 'Hyper-V: removing the cache''s forwards leaves the download agent''s' {
        $ledger = New-PortMapLedger -Owner @{ 'caching-proxy-service' = @(80, 3128); 'download-agent-service' = @(8082) }
        $script:Released = [System.Collections.Generic.List[int]]::new()
        $stubs = [scriptblock]::Create(@"
function Get-PortMapStatePath { param(`$RuntimeDir) '$ledger' }
function Get-HyperVForwardedPort { [int[]]@(80, 3128, 8082) }
function Remove-SinglePortMap { param(`$Port) `$script:Released.Add([int]`$Port) }
function Test-AdministratorAccess { `$true }
"@)
        Invoke-LiftedDriverFunction -Driver windows.hyper-v -Name 'Remove-PortForwarding' -Stubs $stubs -Call {
            Remove-PortForwarding -Owner 'caching-proxy-service' -Confirm:$false 6>$null } | Should -BeTrue
        @($script:Released) | Should -Be @(80, 3128)
        @((Read-YurunaPortMapLedger -Path $ledger).Keys) | Should -Be @('download-agent-service')
    }
    It 'names an owner at every port-map call outside the drivers' {
        $missing = foreach ($file in Get-ChildItem -LiteralPath @((Join-Path $script:RepoRoot 'operate'), (Join-Path $script:RepoRoot 'framework/runner')) -Recurse -Include '*.ps1', '*.psm1' -File) {
            if ($file.Name -like '*.Tests.ps1') { continue }
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            foreach ($call in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Add-PortForwarding', 'Remove-PortForwarding') }, $true)) {
                if (-not ($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Owner' })) {
                    "$($file.Name):$($call.Extent.StartLineNumber)"
                }
            }
        }
        @($missing) | Should -BeNullOrEmpty
    }
}
Describe 'A proxy builder that cannot store its minted key still builds, with an empty key' {
    BeforeAll {
        # The key region of each builder, lifted beside stand-ins for the vault and
        # the store, so no vault on this host is read or written.
        function Get-BuilderKeyRegion {
            param([string]$Provider)
            $source = Get-Content (Join-Path $script:RepoRoot "framework/host/$Provider/guest.caching-proxy-service/New-GuestVM.ps1") -Raw
            $start = $source.IndexOf('# --- REGION: Internal authentication key', [StringComparison]::Ordinal)
            $end = $source.IndexOf('# --- REGION:', $start + 15, [StringComparison]::Ordinal)
            $parameters = [scriptblock]::Create($source).Ast.ParamBlock.Extent.Text
            return [scriptblock]::Create($parameters + "`n" + $source.Substring($start, $end - $start) + "`nreturn `$internalAuthKey")
        }
    }
    BeforeEach {
        $_repoRootForExt = $TestDrive
        $repoRoot = $TestDrive
        $script:StoreAnswer = $null
        # Renders the arguments too, so a test can see that a warning carries its reason.
        function Format-YurunaOperatorMessage { param($Key, $Arguments) return (@($Key) + @($Arguments.Values)) -join ' ' }
        function Get-EffectiveUser { param($LogicalUser) return @{ vaultKey = '' } }
        function Test-VaultEntry { param($VaultKey) return $false }
        function Get-Password { param($Username) return '' }
        function Import-Module { }
        function Set-InternalAuthenticationKey {
            param($InternalAuthenticationKey)
            if (-not $script:StoreAnswer) { throw "Authentication state file 'vault.yml' could not be replaced: fixture-locked" }
            return $script:StoreAnswer
        }
    }
    It 'shows why the vault refused the key and builds with an EMPTY key on <Provider>' -ForEach @(
        @{ Provider = 'windows.hyper-v' }, @{ Provider = 'ubuntu.kvm' }, @{ Provider = 'macos.utm' }
    ) {
        $records = @(& (Get-BuilderKeyRegion -Provider $Provider) 3>&1)
        $warnings = @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object { $_.Message })
        $values = @($records | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })
        $values[-1] | Should -BeExactly '' -Because 'the build goes on with no key rather than one the vault does not hold'
        $warnings | Should -HaveCount 1 -Because 'one warning says the key was not stored, why, and what the build does instead'
        $warnings[0] | Should -BeLike 'host.proxy_builder_key_store_failed *fixture-locked*'
    }
    It 'announces a stored key as the new lab-wide key on <Provider>' -ForEach @(
        @{ Provider = 'windows.hyper-v' }, @{ Provider = 'ubuntu.kvm' }, @{ Provider = 'macos.utm' }
    ) {
        $script:StoreAnswer = @{ ok = $true; vaultKey = 'internal-auth-key'; keyChanged = $true; verified = $true }
        $records = @(& (Get-BuilderKeyRegion -Provider $Provider) 3>&1)
        $warnings = @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object { $_.Message })
        $values = @($records | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })
        $values[-1] | Should -Match '^[0-9a-f]{48}$'
        ($warnings -join "`n") | Should -BeLike '*host.operator_2098089a9d722ad9*'
    }
    It 'reports a stored key as information when proxy CA recovery follows on <Provider>' -ForEach @(
        @{ Provider = 'windows.hyper-v' }, @{ Provider = 'ubuntu.kvm' }, @{ Provider = 'macos.utm' }
    ) {
        $script:StoreAnswer = @{ ok = $true; vaultKey = 'internal-auth-key'; keyChanged = $true; verified = $true }
        $records = @(& (Get-BuilderKeyRegion -Provider $Provider) -ProxyCARecovery 3>&1 6>&1)
        $records | Should -HaveCount 2
        $records[0] | Should -BeOfType ([Management.Automation.InformationRecord])
        $records[0].MessageData | Should -BeExactly 'host.operator_2098089a9d722ad9 internal-auth-key'
        $records[1] | Should -Match '^[0-9a-f]{48}$'
    }
    It 'still warns and leaves the key empty if verification fails before proxy CA recovery on <Provider>' -ForEach @(
        @{ Provider = 'windows.hyper-v' }, @{ Provider = 'ubuntu.kvm' }, @{ Provider = 'macos.utm' }
    ) {
        $script:StoreAnswer = @{ ok = $false; keyChanged = $true; verified = $false }
        $records = @(& (Get-BuilderKeyRegion -Provider $Provider) -ProxyCARecovery 3>&1 6>&1)
        $records | Should -HaveCount 2
        $records[0] | Should -BeOfType ([Management.Automation.WarningRecord])
        $records[0].Message | Should -BeLike 'host.operator_641824f231dc3781 *'
        $records[1] | Should -BeExactly ''
    }
}
