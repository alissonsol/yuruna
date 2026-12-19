<#PSScriptInfo
.VERSION 2026.12.18
.GUID 427dc7e5-42e7-4d34-bef6-83be459c7402
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host provisioning consistency
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>

#requires -version 7

<#
.SYNOPSIS
    Verify host provisioning failure boundaries without operating a hypervisor.
.DESCRIPTION
    Runs the service builders' disk-capacity gate in child PowerShell processes,
    exercises ISO adoption against temporary files, and calls the real provider
    lifecycle exports with module-local native-command stubs.
#>

BeforeAll {
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:Pwsh = [Environment]::ProcessPath
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:FixtureRoot = New-YurunaTestTempDir -Prefix 'yuruna-host-provision'
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Globalization.psm1') -Global -DisableNameChecking

    function Invoke-ProvisionFixture {
        param([string]$Body, [string[]]$Argument = @())
        $fixture = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString() + '.ps1')
        # Extracted branches retain their production renderer dependency. Put
        # the import after any parameter block so child argument binding stays
        # identical to the original fixture.
        $ast = [Management.Automation.Language.Parser]::ParseInput($Body, [ref]$null, [ref]$null)
        $offset = if ($ast.ParamBlock) { $ast.ParamBlock.Extent.EndOffset } else { 0 }
        $adapter = (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Globalization.psm1').Replace("'", "''")
        $Body = $Body.Insert($offset, "`nImport-Module '$adapter' -DisableNameChecking`n")
        Set-Content -LiteralPath $fixture -Value $Body -Encoding utf8
        $output = @(& $script:Pwsh -NoLogo -NoProfile -File $fixture @Argument 2>&1)
        return @{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
    }

    function Get-ProvisionAst {
        param([string]$Path)
        # Throws on a parse error and reads a host driver as a whole, parts included.
        return (Get-YurunaTestFileAst -Path $Path)
    }

    function Get-EffectiveGuestBuilderSource {
        param([string]$Path)
        $source = Get-Content -LiteralPath $Path -Raw
        if ($source -match 'modules/New-UbuntuServerVM.ps1') {
            $shared = Join-Path (Split-Path (Split-Path $Path -Parent) -Parent) 'modules/New-UbuntuServerVM.ps1'
            return Get-Content -LiteralPath $shared -Raw
        }
        return $source
    }

    function Invoke-UtmCacheFixture {
        param([string]$State, [string]$Probe = 'unreachable', [string]$Binding = 'unbound')
        $source = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'framework/host/macos.utm/modules/New-UbuntuServerVM.ps1') -Raw
        $start = $source.IndexOf('# --- REGION: Detect the caching proxy', [StringComparison]::Ordinal)
        $end = $source.IndexOf('# --- REGION: Build the autoinstall apt block', $start, [StringComparison]::Ordinal)
        if ($start -lt 0 -or $end -le $start) { throw 'Missing cache selection region' }
        $calls = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString() + '.calls')
        $body = @'
param([string]$State, [string]$Probe, [string]$Calls, [string]$CachingProxyUrl)
$ErrorActionPreference = 'Stop'
function Get-CacheVMName { return 'yuruna-caching-proxy-42' }
function Get-VMStateRecord {
    param([string]$VMName)
    if ($VMName -cne 'yuruna-caching-proxy-42') { throw 'Wrong cache VM' }
    Add-Content -LiteralPath $Calls -Value 'state'
    if ($State -eq 'exception') { throw 'Fixture state query failed' }
    [pscustomobject]@{ State = $State; Reason = 'fixture-state' }
}
function Resolve-CachingProxyUrl {
    Add-Content -LiteralPath $Calls -Value 'proxy'
    if ($Probe -eq 'exception') { throw 'Fixture proxy query failed' }
    if ($Probe -eq 'reachable') { return 'http://192.0.2.7:3128' }
    return $null
}
'@
        $body += "`n" + $source.Substring($start, $end - $start)
        $body += "`n'AFTER_CACHE_GATE'; @{ Url = `$CachingProxyUrl } | ConvertTo-Json -Compress"
        $arguments = @('-State', $State, '-Probe', $Probe, '-Calls', $calls)
        if ($Binding -ne 'unbound') {
            $arguments += @('-CachingProxyUrl', $(if ($Binding -eq 'empty') { '' } else { 'http://192.0.2.8:3128' }))
        }
        $run = Invoke-ProvisionFixture -Body $body -Argument $arguments
        $order = if (Test-Path -LiteralPath $calls) { @(Get-Content -LiteralPath $calls) } else { @() }
        return @{ ExitCode = $run.ExitCode; Output = $run.Output; Calls = @($order) }
    }

    function Invoke-UtmRemovalFixture {
        param([string]$Stop = 'success', [string]$PowerOff = 'confirmed', [string]$Registration = 'absent', [switch]$Preview)
        $ast = Get-ProvisionAst (Join-Path $script:RepoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1')
        $function = $ast.Find({ param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Remove-UtmTestVM'
            }, $true)
        if (-not $function) { throw 'Missing UTM removal function' }
        $fixtureHome = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
        $body = @'
param([string]$FixtureHome, [string]$Stop, [string]$PowerOff, [string]$Registration, [switch]$Preview)
$ErrorActionPreference = 'Stop'
Set-Variable -Name HOME -Value $FixtureHome -Force
$bundle = "$HOME/.yuruna/guest.nosync/test-replacement.utm"
$disk = Join-Path $bundle 'Data/disk.qcow2'
$null = New-Item -ItemType Directory -Path (Split-Path $disk -Parent) -Force
[IO.File]::WriteAllText($disk, 'retained guest bytes')
$script:Order = [Collections.Generic.List[string]]::new()
function Invoke-UtmctlLifecycle {
    param([string]$Verb, [string]$VMName)
    if ($Verb -ne 'stop' -or $VMName -ne 'test-replacement') { throw 'Wrong lifecycle call' }
    $script:Order.Add('stop')
    @{ OutcomeKnown = ($Stop -ne 'unknown'); ExitCode = $(if ($Stop -eq 'success') { 0 } else { 1 }); FailureKind = 'none' }
}
function Wait-UtmVMPoweredOff {
    param([string]$VMName)
    if ($VMName -ne 'test-replacement') { throw 'Wrong power-off call' }
    $script:Order.Add('poweroff')
    return ($PowerOff -in @('confirmed', 'absent'))
}
function Remove-UtmVMRegistration {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$VMName)
    if ($VMName -ne 'test-replacement') { throw 'Wrong unregister call' }
    $script:Order.Add('unregister')
    return ($Registration -in @('absent', 'files-failed'))
}
function Remove-UtmBundleWithRetry {
    param([string]$Path)
    if ($Path -ne $bundle) { throw 'Removal escaped fixture' }
    $script:Order.Add('bundle')
    if ($Registration -eq 'files-failed') { return $false }
    Remove-Item -LiteralPath $Path -Recurse -Force
    return $true
}
'@
        $body += "`n" + $function.Extent.Text
        $body += @'

$result = Remove-UtmTestVM -VMName 'test-replacement' -Confirm:$false -WhatIf:$Preview
@{ Result = [bool]$result; Order = $script:Order.ToArray(); DiskExists = (Test-Path -LiteralPath $disk)
    Bytes = $(if (Test-Path -LiteralPath $disk) { [IO.File]::ReadAllText($disk) } else { '' }) } | ConvertTo-Json -Compress
'@
        $arguments = @('-FixtureHome', $fixtureHome, '-Stop', $Stop, '-PowerOff', $PowerOff, '-Registration', $Registration)
        if ($Preview) { $arguments += '-Preview' }
        $run = Invoke-ProvisionFixture -Body $body -Argument $arguments
        if ($run.ExitCode -ne 0) { throw $run.Output }
        return ($run.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
    }

    function Invoke-UbuntuWrapperFixture {
        param([string]$Release, [string]$Workflow, [string]$Invocation = '', [int]$ExitCode = 0)
        $provider = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
        $guest = Join-Path $provider "guest.ubuntu.server.$Release"
        $modules = Join-Path $provider 'modules'
        $null = New-Item -ItemType Directory -Path $guest, $modules
        $wrapper = Join-Path $guest "$Workflow.ps1"
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot "framework/host/windows.hyper-v/guest.ubuntu.server.$Release/$Workflow.ps1") -Destination $wrapper
        $helper = if ($Workflow -eq 'New-GuestVM') { 'New-UbuntuServerVM.ps1' } else { 'Initialize-UbuntuServerImage.ps1' }
        $body = @'
param(
    [string]$VMName, [string]$CachingProxyUrl, [string]$Username,
    [string]$Hostname, [string]$MemoryStartupBytes, [string]$Cores,
    [string]$ExposeVirtualizationExtensions, [string]$MacAddressKey, [switch]$daily,
    [string]$Release, [string]$GuestScriptRoot, [string]$EnvironmentErrorKey
)
$captured = @{} + $PSBoundParameters
foreach ($name in @($captured.Keys)) {
    if ($captured[$name] -is [switch]) { $captured[$name] = [bool]$captured[$name] }
}
$captured | ConvertTo-Json -Compress
exit FIXTURE_EXIT
'@
        Set-Content -LiteralPath (Join-Path $modules $helper) -Value $body.Replace('FIXTURE_EXIT', [string]$ExitCode) -Encoding utf8
        $escaped = $wrapper.Replace("'", "''")
        $run = Invoke-ProvisionFixture -Body ("`$global:LASTEXITCODE = 91`n& '$escaped' $Invocation`nexit `$LASTEXITCODE")
        return @{ ExitCode = $run.ExitCode; Arguments = ($run.Output | ConvertFrom-Json -AsHashtable); GuestScriptRoot = $guest }
    }

    $script:ServiceBuilders = @(Get-ChildItem (Join-Path $script:RepoRoot 'framework/host/*/guest.*-service/New-GuestVM.ps1'))
    $script:GuestBuilders = @(Get-ChildItem (Join-Path $script:RepoRoot 'framework/host/*/guest.*/New-GuestVM.ps1'))
    $script:UtmFixture = @'
param([string]$ModulePath, [string]$Mode, [int]$NativeExitCode)
$ErrorActionPreference = 'Stop'
$module = Import-Module $ModulePath -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
& $module {
    param($ExitCode)
    $script:NativeExitCode = $ExitCode
    $script:StopCalls = [Collections.Generic.List[string]]::new()
    $script:WatchdogStops = 0
    function script:Invoke-UtmctlLifecycle {
        param([string]$Verb, [string]$VMName, [switch]$Kill, $Deadline, [int]$TimeoutSeconds, [switch]$Quiet)
        $script:StopCalls.Add("$Verb $VMName$(if ($Kill) { ' --kill' })")
        return @{
            ExitCode = $script:NativeExitCode; StdOut = ''; StdErr = ''; TimedOut = $false; Started = $true
            DrainTimedOut = $false; KillFailed = $false; OutputTruncated = $false; DeadlineExhausted = $false
            Verb = $Verb; VMName = $VMName; Kill = [bool]$Kill; OutcomeKnown = $true; FailureKind = 'none'; Text = ''
        }
    }
    function script:Stop-UtmDialogWatchdog { $script:WatchdogStops++ }
    function script:Start-Sleep { param([int]$Seconds) }
} $NativeExitCode
$result = switch ($Mode) {
    'graceful' { Yuruna.Host\Stop-YurunaVM -VMName 'test-provision' -Confirm:$false }
    'force'   { Yuruna.Host\Stop-YurunaVM -VMName 'test-provision' -Force -Confirm:$false }
    'direct-force' { Yuruna.Host\Stop-YurunaVMForce -VMName 'test-provision' -Confirm:$false }
    'whatif'  { Yuruna.Host\Stop-YurunaVM -VMName 'test-provision' -Force -WhatIf }
    'direct-whatif' { Yuruna.Host\Stop-YurunaVMForce -VMName 'test-provision' -WhatIf }
}
$calls = @(& $module { $script:StopCalls.ToArray() })
$watchdogStops = & $module { $script:WatchdogStops }
@{ Result = [bool]$result; Calls = $calls; WatchdogStops = $watchdogStops } | ConvertTo-Json -Compress
'@
    $script:KvmFixture = @'
param([string]$ModulePath, [string]$Mode, [string]$ScratchRoot)
$ErrorActionPreference = 'Stop'
$module = Import-Module $ModulePath -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue
$vmDir = Join-Path $ScratchRoot 'test-provision'
$null = New-Item -ItemType Directory -Path $vmDir -Force
Set-Content -LiteralPath (Join-Path $vmDir 'disk.qcow2') -Value 'retained guest data'
& $module {
    param($Mode, $ScratchRoot)
    $script:FixtureMode = $Mode
    $script:VMRootDir = $ScratchRoot
    # Every virsh call the driver makes goes through Invoke-Virsh, so the
    # stand-in replaces it and no call reaches the host's libvirt.
    # Inventory also checks command availability before invoking that helper.
    function script:virsh { throw 'A native virsh call escaped the recording helper.' }
    function script:Invoke-Virsh {
        param([string[]]$VirshArgs, [int]$TimeoutSeconds)
        $null = $TimeoutSeconds
        $script:VirshLastCallUnanswered = $false
        $global:LASTEXITCODE = 1
        if ($VirshArgs[0] -eq 'undefine' -and $script:FixtureMode -like 'undefined-*') {
            $global:LASTEXITCODE = 0
        }
        if ($VirshArgs[0] -eq 'list' -and $script:FixtureMode -notin @('inventory-failed', 'undefined-inventory-failed')) {
            $global:LASTEXITCODE = 0
            if ($script:FixtureMode -in @('present', 'undefined-present')) { 'test-provision' }
        }
    }
} $Mode $ScratchRoot
$result = Yuruna.Host\Remove-YurunaVM -VMName 'test-provision' -Confirm:$false
@{ Result = [bool]$result; DiskExists = (Test-Path -LiteralPath (Join-Path $vmDir 'disk.qcow2')) } | ConvertTo-Json -Compress
'@
}

AfterAll {
    Remove-YurunaTestTempDir $script:FixtureRoot
}

Describe 'Per-guest builder log-module lifetime' {
    It 'uses the same feature-detected non-forcing log setup in every New-GuestVM builder' {
        Assert-True ($script:GuestBuilders.Count -eq 25) 'all per-guest New-GuestVM builders must be covered'
        $canonicalBlock = @'
# --- REGION: Log level from environment
# See https://yuruna.link/42e220c4-0003
# Reuse the caller's log module; a forced reload discards its state.
$_logLevelMod = Join-Path $PSScriptRoot '../../../runner/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }
'@
        $serviceLogCall = @'
$loadedLogLevel = Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue
if ($loadedLogLevel) {
    if (-not $PlanOnly) { Use-LogLevelFromEnv }
    elseif ($loadedLogLevel.Parameters.ContainsKey('NoTranscript')) { Use-LogLevelFromEnv -NoTranscript }
}
'@
        foreach ($builder in $script:GuestBuilders) {
            $text = (Get-EffectiveGuestBuilderSource -Path $builder.FullName) -replace "`r`n", "`n"
            $expectedBlock = if ($builder.Directory.Name -like 'guest.*-service') {
                $canonicalBlock.Replace('if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }', $serviceLogCall)
            } else { $canonicalBlock }
            Assert-True ($text.Replace('$GuestScriptRoot', '$PSScriptRoot').Contains($expectedBlock)) "$($builder.FullName) must reuse the loaded log module without -Force"
        }
    }
}

Describe 'Per-guest builder phase order' {
    It 'keeps the canonical host-independent provisioning subsequence in every New-GuestVM builder' {
        $markers = @(
            '# --- REGION: Log level from environment',
            '# --- REGION: Seek the base image',
            '# --- REGION: Remove existing VM',
            '# --- REGION: Create copies and files for VM'
        )
        foreach ($builder in $script:GuestBuilders) {
            $text = Get-EffectiveGuestBuilderSource -Path $builder.FullName
            $previous = -1
            foreach ($marker in $markers) {
                $current = $text.IndexOf($marker, [StringComparison]::Ordinal)
                Assert-True ($current -gt $previous) "$($builder.FullName) must keep the ordered provisioning phase '$marker'"
                $previous = $current
            }
        }
    }

    It 'delays destructive KVM guest-disk replacement until seed generation succeeds' {
        $kvmDiskPhases = @{
            'framework/host/ubuntu.kvm/guest.amazon.linux.2023/New-GuestVM.ps1' = '# --- REGION: Copy base image -> per-VM disk'
            'framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1'  = '# --- REGION: Create empty install target'
            'framework/host/ubuntu.kvm/guest.ubuntu.server.26/New-GuestVM.ps1'  = '# --- REGION: Create empty install target'
        }
        foreach ($relativePath in $kvmDiskPhases.Keys) {
            $text = Get-EffectiveGuestBuilderSource -Path (Join-Path $script:RepoRoot $relativePath)
            $seedPhase = $text.IndexOf('# --- REGION: Generate cloud-init seed ISO', [StringComparison]::Ordinal)
            $diskPhase = $text.IndexOf($kvmDiskPhases[$relativePath], [StringComparison]::Ordinal)
            Assert-True ($seedPhase -ge 0 -and $diskPhase -gt $seedPhase) "$relativePath must preserve the prior disk until the seed preflight succeeds"
        }
    }
}

Describe 'Per-guest builder name validation' {
    It 'refuses an invalid VM name with its own message in a fresh process for every New-GuestVM builder' {
        # A fresh process has none of the framework's modules loaded, so a
        # message formatted before its module is imported fails as an unknown
        # command instead of reaching the operator.
        $builders = $script:GuestBuilders
        $pwsh = $script:Pwsh
        $results = @($builders | ForEach-Object -ThrottleLimit 8 -Parallel {
            $output = @(& $using:pwsh -NoLogo -NoProfile -NonInteractive -File $_.FullName -VMName 'bad name' 2>&1)
            [pscustomobject]@{ Path = $_.FullName; ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
        })
        $results.Count | Should -Be $builders.Count
        foreach ($result in $results) {
            $result.ExitCode | Should -Be 1 -Because "$($result.Path) refuses the name"
            $result.Output | Should -Not -Match 'is not recognized' -Because "$($result.Path) formats its message after importing the formatter"
            $result.Output | Should -Match "'bad name'" -Because "$($result.Path) names the refused value"
        }
    }
}

Describe 'Hyper-V Ubuntu release wrappers' {
    It 'preserves release defaults and unbound overrides in <Workflow> for Ubuntu <Release>' -TestCases @(
        @{ Release = '24'; Workflow = 'New-GuestVM' }, @{ Release = '26'; Workflow = 'New-GuestVM' },
        @{ Release = '24'; Workflow = 'Initialize-GuestImage' }, @{ Release = '26'; Workflow = 'Initialize-GuestImage' }
    ) {
        param($Release, $Workflow)
        $run = Invoke-UbuntuWrapperFixture -Release $Release -Workflow $Workflow
        $run.ExitCode | Should -Be 0
        $run.Arguments.Release | Should -BeExactly $Release
        $run.Arguments.GuestScriptRoot | Should -BeExactly $run.GuestScriptRoot
        if ($Workflow -eq 'New-GuestVM') {
            $run.Arguments.Username | Should -BeExactly "yuuser$Release"
            foreach ($name in 'CachingProxyUrl', 'Hostname', 'MemoryStartupBytes', 'Cores', 'ExposeVirtualizationExtensions', 'MacAddressKey') {
                $run.Arguments.ContainsKey($name) | Should -BeFalse
            }
        } else {
            $run.Arguments.ContainsKey('daily') | Should -BeFalse
            $key = if ($Release -eq '24') { 'host.operator_2542864c23790bce' } else { 'host.operator_ea494ffdd86805ef' }
            $run.Arguments.EnvironmentErrorKey | Should -BeExactly $key
        }
    }

    It 'preserves bound values including empty proxy and false switches in <Workflow> for Ubuntu <Release>' -TestCases @(
        @{ Release = '24'; Workflow = 'New-GuestVM' }, @{ Release = '26'; Workflow = 'New-GuestVM' },
        @{ Release = '24'; Workflow = 'Initialize-GuestImage' }, @{ Release = '26'; Workflow = 'Initialize-GuestImage' }
    ) {
        param($Release, $Workflow)
        $invocation = if ($Workflow -eq 'New-GuestVM') {
            '-VMName test-override -Username operator -Hostname alternate-host -CachingProxyUrl '''' -MemoryStartupBytes 4GB -Cores 3 -ExposeVirtualizationExtensions false -MacAddressKey website-0123456789ab'
        } else { '-daily:$false' }
        $run = Invoke-UbuntuWrapperFixture -Release $Release -Workflow $Workflow -Invocation $invocation
        $run.ExitCode | Should -Be 0
        if ($Workflow -eq 'New-GuestVM') {
            $run.Arguments.VMName | Should -BeExactly 'test-override'
            $run.Arguments.Username | Should -BeExactly 'operator'
            $run.Arguments.Hostname | Should -BeExactly 'alternate-host'
            $run.Arguments.ContainsKey('CachingProxyUrl') | Should -BeTrue
            $run.Arguments.CachingProxyUrl | Should -BeExactly ''
            $run.Arguments.MemoryStartupBytes | Should -BeExactly '4GB'
            $run.Arguments.Cores | Should -BeExactly '3'
            $run.Arguments.ExposeVirtualizationExtensions | Should -BeExactly 'false'
            $run.Arguments.MacAddressKey | Should -BeExactly 'website-0123456789ab'
        } else {
            $run.Arguments.ContainsKey('daily') | Should -BeTrue
            $run.Arguments.daily | Should -BeFalse
        }
    }

    It 'propagates shared workflow failure in <Workflow> for Ubuntu <Release>' -TestCases @(
        @{ Release = '24'; Workflow = 'New-GuestVM' }, @{ Release = '26'; Workflow = 'New-GuestVM' },
        @{ Release = '24'; Workflow = 'Initialize-GuestImage' }, @{ Release = '26'; Workflow = 'Initialize-GuestImage' }
    ) {
        param($Release, $Workflow)
        (Invoke-UbuntuWrapperFixture -Release $Release -Workflow $Workflow -ExitCode 19).ExitCode | Should -Be 19
    }

    It 'retains Ubuntu <Release> processor cap and MAC workaround policy' -TestCases @(
        @{ Release = '24'; MaximumCores = 2; SpoofCalls = 0 },
        @{ Release = '26'; MaximumCores = 1; SpoofCalls = 1 }
    ) {
        param($Release, $MaximumCores, $SpoofCalls)
        $ast = Get-ProvisionAst -Path (Join-Path $script:RepoRoot 'framework/host/windows.hyper-v/modules/New-UbuntuServerVM.ps1')
        # At any depth: the script's seed-folder try/finally encloses both.
        $policies = @($ast.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.IfStatementAst] -and
                    $node.Clauses[0].Item1.Extent.Text -eq "`$Release -eq '26'"
                }, $true))
        $policies.Count | Should -Be 2
        $body = @'
param([string]$Release)
$vmCores = 8
$script:SpoofCalls = 0
$VMName = 'test-release-policy'
function Limit-HyperVLinuxGuestCoreCount {
    param([int]$RequestedCores, [int]$MaximumCores = 2)
    [math]::Min($RequestedCores, $MaximumCores)
}
function Invoke-HyperVGuestBuildCmdlet {
    param([string]$VMName, [string]$Command, [hashtable]$Parameter, [switch]$Optional)
    if ($Command -ne 'Hyper-V\Set-VMNetworkAdapter') { throw "Unexpected call $Command" }
    if ($VMName -ne 'test-release-policy' -or $Parameter.VMName -ne 'test-release-policy' -or $Parameter.MacAddressSpoofing -ne 'On') { throw 'Wrong network policy' }
    $script:SpoofCalls++
}
'@
        $body += "`n" + (($policies | ForEach-Object { $_.Extent.Text }) -join "`n")
        $body += "`n@{ Cores = `$vmCores; SpoofCalls = `$script:SpoofCalls } | ConvertTo-Json -Compress"
        $run = Invoke-ProvisionFixture -Body $body -Argument @('-Release', $Release)
        $run.ExitCode | Should -Be 0
        $actual = $run.Output | ConvertFrom-Json
        $actual.Cores | Should -Be $MaximumCores
        $actual.SpoofCalls | Should -Be $SpoofCalls
    }

    It 'retains Ubuntu <Release> live ISO selection and daily preference' -TestCases @(
        @{ Release = '24'; Codename = 'noble' }, @{ Release = '26'; Codename = 'resolute' }
    ) {
        param($Release, $Codename)
        $ast = Get-ProvisionAst -Path (Join-Path $script:RepoRoot 'framework/host/windows.hyper-v/modules/Initialize-UbuntuServerImage.ps1')
        $download = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })
        $download.Count | Should -Be 1
        $body = @'
param([string]$Release)
$hostArch = 'arm64'
$downloadDir = 'test images'
$daily = $true
function Save-UbuntuServerImage {
    param($ReleaseCodename, $Arch, $DownloadDir, $BaseImageName, [switch]$PreferDaily, [switch]$EmitProxyDiagnosticOnFailure)
    $captured = @{} + $PSBoundParameters
    $captured.PreferDaily = [bool]$PreferDaily
    $captured.EmitProxyDiagnosticOnFailure = [bool]$EmitProxyDiagnosticOnFailure
    $captured | ConvertTo-Json -Compress
}
'@
        $body += "`n" + $download[0].Extent.Text
        $run = Invoke-ProvisionFixture -Body $body -Argument @('-Release', $Release)
        $run.ExitCode | Should -Be 0
        $actual = $run.Output | ConvertFrom-Json
        $actual.ReleaseCodename | Should -BeExactly $Codename
        $actual.BaseImageName | Should -BeExactly "host.windows.hyper-v.guest.ubuntu.server.$Release"
        $actual.Arch | Should -BeExactly 'arm64'
        $actual.DownloadDir | Should -BeExactly 'test images'
        $actual.PreferDaily | Should -BeTrue
        $actual.EmitProxyDiagnosticOnFailure | Should -BeTrue
    }
}

Describe 'Amazon Linux origin-listing boundary' {
    It 'makes every listing request terminating and rejects a missing qcow2 link explicitly' {
        $imageScripts = @(
            'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1',
            'framework/host/macos.utm/guest.amazon.linux.2023/Initialize-GuestImage.ps1',
            'framework/host/ubuntu.kvm/guest.amazon.linux.2023/Initialize-GuestImage.ps1'
        )
        foreach ($relativePath in $imageScripts) {
            $text = Get-EffectiveGuestBuilderSource -Path (Join-Path $script:RepoRoot $relativePath)
            Assert-Match '\$html\s*=\s*Invoke-WebRequest\s+-Uri\s+\$sourceUrl\s+-ErrorAction\s+Stop\b' $text "$relativePath must terminate when its origin listing request fails"
        }

        foreach ($hostName in @('macos.utm', 'ubuntu.kvm')) {
            $relativePath = "framework/host/$hostName/guest.amazon.linux.2023/Initialize-GuestImage.ps1"
            $text = Get-EffectiveGuestBuilderSource -Path (Join-Path $script:RepoRoot $relativePath)
            $ast = Get-ProvisionAst (Join-Path $script:RepoRoot $relativePath)
            $missing = $ast.Find({ param($node)
                    $node -is [Management.Automation.Language.IfStatementAst] -and
                    $node.Clauses[0].Item1.Extent.Text -match '^\s*-not\s+\$qcow2Link\s*$'
                }, $true)
            Assert-NotNull $missing "$relativePath must reject an absent qcow2 link"
            $body = '$qcow2Link = $null; $sourceUrl = "fixture://origin/"' + "`n" + $missing.Extent.Text + "`nWrite-Output 'AFTER_ORIGIN_GATE'"
            $result = Invoke-ProvisionFixture $body
            Assert-True ($result.ExitCode -ne 0) "$relativePath must fail before composing an absent qcow2 URL"
            Assert-False ($result.Output.Contains('AFTER_ORIGIN_GATE')) "$relativePath continued after an absent qcow2 link"
            Assert-True ($result.Output.Contains('No .qcow2 listed at fixture://origin/')) "$relativePath must name the missing image and origin"
        }
    }
}

Describe 'Download-agent artifact pattern' {
    BeforeAll {
        # One record per -ExpectedFilenamePattern argument that a Initialize-GuestImage script
        # hands a download agent call: the argument's AST and, when that is a
        # variable, the assignment that precedes the call in the script ($null
        # when there is none). An unassigned variable binds as an empty pattern,
        # which the agent reads as "no expectation" and accepts any artifact.
        function Get-AgentPatternArgument {
            param([string]$Path)
            $ast = Get-ProvisionAst $Path
            $calls = $ast.FindAll({ param($n)
                    $n -is [Management.Automation.Language.CommandAst] -and
                    $n.GetCommandName() -in @('Invoke-DownloadAgentFirst', 'Request-DownloadAgentImage')
                }, $true)
            foreach ($call in $calls) {
                $elements = $call.CommandElements
                for ($i = 0; $i -lt $elements.Count; $i++) {
                    $parameter = $elements[$i]
                    if ($parameter -isnot [Management.Automation.Language.CommandParameterAst] -or
                        $parameter.ParameterName -ne 'ExpectedFilenamePattern') { continue }
                    $value = if ($parameter.Argument) { $parameter.Argument } else { $elements[$i + 1] }
                    $assignment = $null
                    if ($value -is [Management.Automation.Language.VariableExpressionAst]) {
                        $name = $value.VariablePath.UserPath
                        $assignment = $ast.FindAll({ param($n)
                                $n -is [Management.Automation.Language.AssignmentStatementAst] -and
                                $n.Left -is [Management.Automation.Language.VariableExpressionAst] -and
                                $n.Left.VariablePath.UserPath -eq $name -and
                                $n.Extent.StartOffset -lt $call.Extent.StartOffset
                            }, $true) | Select-Object -First 1
                    }
                    [pscustomobject]@{ Command = $call.GetCommandName(); Value = $value; Assignment = $assignment }
                }
            }
        }
    }

    It 'assigns the variable a Initialize-GuestImage script hands the agent as its artifact pattern before the call' {
        $checked = 0
        foreach ($file in Get-ChildItem (Join-Path $script:RepoRoot 'framework/host/*/guest.*/Initialize-GuestImage.ps1')) {
            foreach ($argument in @(Get-AgentPatternArgument $file.FullName)) {
                $checked++
                if ($argument.Value -isnot [Management.Automation.Language.VariableExpressionAst]) { continue }
                $name = $argument.Value.VariablePath.UserPath
                Assert-NotNull $argument.Assignment "$($file.FullName) hands $($argument.Command) `$$name but assigns it nowhere before the call, which switches the agent's artifact check off"
            }
        }
        Assert-True ($checked -ge 6) "each Amazon Linux 2023 and Windows 11 Initialize-GuestImage script must state an artifact pattern; found $checked"
    }

    It 'puts every downloaded image in place through Publish-YurunaBaseImage, never with a move of its own' {
        # A move that fails under the default error action lets the script go on
        # to write the record that vouches for the image; the publisher stops,
        # puts the previous image back and checks the size first.
        $expected = @{
            'framework/host/macos.utm/guest.amazon.linux.2023/Initialize-GuestImage.ps1'       = 1
            'framework/host/ubuntu.kvm/guest.amazon.linux.2023/Initialize-GuestImage.ps1'      = 1
            'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1' = 1
            'framework/host/macos.utm/guest.macos.26/Initialize-GuestImage.ps1'                = 1
            'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1'        = 3
            'framework/host/macos.utm/guest.windows.11/Initialize-GuestImage.ps1'              = 4
            'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1'             = 3
        }
        $checked = 0
        foreach ($file in Get-ChildItem (Join-Path $script:RepoRoot 'framework/host/*/guest.*/Initialize-GuestImage.ps1')) {
            $relative = [IO.Path]::GetRelativePath($script:RepoRoot, $file.FullName).Replace('\', '/')
            $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            $commands = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
            $moves = @($commands | Where-Object { $_.GetCommandName() -in @('Move-Item', 'Rename-Item', 'mv', 'move') })
            Assert-Equal 0 $moves.Count "$relative moves a file itself: $(@($moves | ForEach-Object { $_.Extent.Text }) -join ' | ')"
            $publishes = @($commands | Where-Object { $_.GetCommandName() -eq 'Publish-YurunaBaseImage' }).Count
            if ($expected.ContainsKey($relative)) {
                Assert-Equal $expected[$relative] $publishes "$relative must publish each image it swaps"
                $checked++
            }
        }
        Assert-Equal $expected.Count $checked 'every script that swaps an image is under test'
    }

    It 'gives every Amazon Linux 2023 host a pattern that accepts only the artifact it stages' {
        $cases = @(
            @{ Script = 'framework/host/macos.utm/guest.amazon.linux.2023/Initialize-GuestImage.ps1';       Extension = 'qcow2'; Refused = @('zip', 'vhdx') }
            @{ Script = 'framework/host/ubuntu.kvm/guest.amazon.linux.2023/Initialize-GuestImage.ps1';      Extension = 'qcow2'; Refused = @('zip', 'vhdx') }
            @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1'; Extension = 'zip';   Refused = @('qcow2') }
            @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1'; Extension = 'qcow2'; Refused = @('zip') }
        )
        foreach ($case in $cases) {
            $argument = @(Get-AgentPatternArgument (Join-Path $script:RepoRoot $case.Script) |
                    Where-Object Command -eq 'Invoke-DownloadAgentFirst')
            Assert-True ($argument.Count -eq 1) "$($case.Script) must hand Invoke-DownloadAgentFirst exactly one artifact pattern"
            $expression = if ($argument[0].Assignment) { $argument[0].Assignment.Right.Extent.Text } else { $argument[0].Value.Extent.Text }
            # The Hyper-V pattern is built from the extension its architecture
            # branch picks; the macOS and KVM patterns ignore the parameter.
            $pattern = & ([scriptblock]::Create('param($downloadExtension)' + "`n" + $expression)) $case.Extension
            Assert-True (-not [string]::IsNullOrWhiteSpace($pattern)) "$($case.Script) must hand the agent a non-empty pattern; an empty one accepts any artifact"
            $stem = 'al2023-kvm-2023.9.20260101.0-kernel-6.1-x86_64'
            Assert-True ("$stem.$($case.Extension)" -match $pattern) "$($case.Script) must accept a .$($case.Extension) artifact (pattern '$pattern')"
            Assert-False ("$stem.$($case.Extension).sha256" -match $pattern) "$($case.Script) must refuse the checksum sidecar (pattern '$pattern')"
            foreach ($other in $case.Refused) {
                Assert-False ("$stem.$other" -match $pattern) "$($case.Script) must refuse a .$other artifact (pattern '$pattern')"
            }
        }
    }
}

Describe 'Service VM disk-capacity boundary' {
    It 'fails the child build before any later phase when expansion fails on every host' {
        Assert-True ($script:ServiceBuilders.Count -eq 12) 'all four service families on all three hosts must be covered'
        foreach ($builder in $script:ServiceBuilders) {
            $ast = Get-ProvisionAst $builder.FullName
            $call = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Expand-ExtensionVMDisk' }, $true)
            Assert-NotNull $call "missing disk-capacity gate: $($builder.FullName)"
            $gate = $call
            while ($gate -and $gate -isnot [System.Management.Automation.Language.IfStatementAst]) { $gate = $gate.Parent }
            Assert-NotNull $gate "disk resize is not guarded by an if: $($builder.FullName)"
            $body = @'
$ErrorActionPreference = 'Continue'
$diskImg = $DiskImage = $vhdxFile = 'fixture-disk'
function Expand-ExtensionVMDisk { param($Path, $SizeBytes, $Format) return $false }
'@ + "`n" + $gate.Extent.Text + "`nWrite-Output 'AFTER_DISK_RESIZE'`nexit 0"
            $result = Invoke-ProvisionFixture $body
            Assert-True ($result.ExitCode -ne 0) "$($builder.FullName) must report a failed child build"
            Assert-False ($result.Output.Contains('AFTER_DISK_RESIZE')) "$($builder.FullName) continued after failed expansion"
            Assert-True ($result.Output.Contains('Could not resize')) "$($builder.FullName) must identify disk expansion as the failure"
        }
    }

    It 'continues after successful expansion on every host' {
        foreach ($builder in $script:ServiceBuilders) {
            $ast = Get-ProvisionAst $builder.FullName
            $gate = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Expand-ExtensionVMDisk' }, $true)
            while ($gate -and $gate -isnot [System.Management.Automation.Language.IfStatementAst]) { $gate = $gate.Parent }
            Assert-NotNull $gate "disk resize is not guarded by an if: $($builder.FullName)"
            $body = @'
$ErrorActionPreference = 'Stop'
$diskImg = $DiskImage = $vhdxFile = 'fixture-disk'
function Expand-ExtensionVMDisk { param($Path, $SizeBytes, $Format) return $true }
'@ + "`n" + $gate.Extent.Text + "`nWrite-Output 'AFTER_DISK_RESIZE'`nexit 0"
            $result = Invoke-ProvisionFixture $body
            Assert-True ($result.ExitCode -eq 0) "$($builder.FullName): $($result.Output)"
            Assert-True ($result.Output.Contains('AFTER_DISK_RESIZE')) "$($builder.FullName) did not continue after successful expansion"
        }
    }
}

Describe 'KVM Windows media adoption' {
    BeforeAll {
        # The script loads the publisher the adoption block hands the ISO to.
        Import-Module (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.Image.psm1') -DisableNameChecking
    }

    It 'rejects ARM-labeled media and accepts x64 or unlabeled media without changing their bytes' {
        $path = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1'
        $ast = Get-ProvisionAst $path
        $candidate = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$candidate' }, $true)
        $adoption = $candidate
        while ($adoption -isnot [System.Management.Automation.Language.IfStatementAst]) { $adoption = $adoption.Parent }
        foreach ($case in @(
            @{ Name = 'Win11_English_Arm64.iso'; Adopt = $false },
            @{ Name = 'Win11_English_ARM64.iso'; Adopt = $false },
            @{ Name = 'Win11_English_x64.iso'; Adopt = $true },
            @{ Name = 'Win11_custom.iso'; Adopt = $true }
        )) {
            $downloadDir = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
            $null = New-Item -ItemType Directory -Path $downloadDir
            $baseImageName = 'host.ubuntu.kvm.guest.windows.11'
            $winIso = Join-Path $downloadDir "$baseImageName.iso"
            $original = Join-Path $downloadDir $case.Name
            Set-Content -LiteralPath $original -Value 'fixture ISO bytes' -NoNewline
            & ([scriptblock]::Create($adoption.Extent.Text)) | Out-Null
            Assert-True ((Test-Path -LiteralPath $winIso) -eq $case.Adopt) "wrong architecture decision for $($case.Name)"
            Assert-True ((Test-Path -LiteralPath $original) -ne $case.Adopt) "wrong adoption result for $($case.Name)"
            $retained = if ($case.Adopt) { $winIso } else { $original }
            Assert-StringEqual 'fixture ISO bytes' (Get-Content -LiteralPath $retained -Raw)
        }
    }
}

Describe 'Windows media recovery after a resolver refusal' {
    It 'preserves the local fallback on <Platform> unless this architecture is cooling down' -ForEach @(
        @{ Platform = 'macos.utm'; Arch = 'arm64' }
        @{ Platform = 'windows.hyper-v'; Arch = 'amd64' }
    ) {
        $source = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "framework/host/$Platform/guest.windows.11/Initialize-GuestImage.ps1")
        $start = $source.IndexOf('# --- REGION: Try the download agent', [StringComparison]::Ordinal)
        if ($Platform -eq 'macos.utm') { $start = $source.LastIndexOf('if (-not $windowsOk)', $start) }
        $start | Should -BeGreaterThan 0
        $setup = @'
param($ImageModule, $downloadDir, $hostArch, $state)
Set-StrictMode -Version Latest
$adoptArchPattern = '.'
Import-Module $ImageModule -DisableNameChecking
function Resolve-DownloadAgentEndpoint { if ($state -ne 'absent') { 'http://192.0.2.1' } }
function Request-DownloadAgentImage {
    @{ outcome = 'unavailable'; unsupported = $true; windowsRefused = ($state -eq 'refused')
       unavailableReason = 'unsafe https://fixture.invalid/?sig=private'
       manualFallbackFolder = "//nas/images/$hostPlatform/guest.windows.11/manual/$hostArch.stable" }
}
function Invoke-WebRequest { Write-Host 'local resolver attempted'; throw 'fixture https://fixture.invalid/?sig=private' }
function Write-YurunaProvisionResult { param($Kind, $Message) Write-Output "record=$Kind|$Message" }
function Show-ManualDownloadInstruction { Write-Output 'Manual download required (fixture)' }
$windowsOk = $false
$baseImageFile = Join-Path $downloadDir 'windows.iso'
$spiceImageFile = $ImageModule
$fidoUrl = 'https://fixture.invalid/Fido.ps1'
$hostPlatform = if ($hostArch -eq 'arm64') { 'macos.utm' } else { 'windows.hyper-v' }
$downloadPageUrl = 'https://www.microsoft.com/en-us/software-download/windows11'
if ($hostArch -eq 'arm64') { $downloadPageUrl += 'arm64' }
'@
        $module = Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.Image.psm1'
        foreach ($state in 'refused', 'unknown', 'absent') {
            $fixture = Invoke-ProvisionFixture -Body ($setup + "`n" + $source.Substring($start)) -Argument @($module, $script:FixtureRoot, $Arch, $state)
            $fixture.ExitCode | Should -Be 1
            $fixture.Output.Contains('local resolver attempted') | Should -Be ($state -ne 'refused')
            # A refusal skips only the resolver: the operator still gets the walkthrough.
            $fixture.Output | Should -Match 'Manual download required' -Because "$Platform $state"
            $record = ($fixture.Output -split "`n" | Where-Object { $_ -like 'record=*' })
            $record | Should -Match '^record=media\|'
            $record | Should -Match 'www.microsoft.com/en-us/software-download/windows11'
            if ($state -eq 'absent') { $record | Should -Not -Match 'manual/' }
            else { $record | Should -Match "manual/$Arch.stable" }
            $record | Should -Match 'windows\.iso'
            $fixture.Output.Contains('sig=private') | Should -BeFalse
            if ($state -eq 'refused') { $record | Should -Match 'Microsoft.*rejected' }
            else { $record | Should -Match 'RuntimeException' }
        }
    }
}

Describe 'KVM Windows 11 manual-download banner' {
    # When the download agent cannot fetch the ISO it still says why and names
    # the pool folder it adopts a hand-downloaded copy from; the banner passes
    # both on beside the local instructions instead of dropping them.
    BeforeAll {
        $path = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1'
        $ast = Get-ProvisionAst $path
        $topIfs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and
            $n.Parent -is [System.Management.Automation.Language.NamedBlockAst] }, $true))
        $script:Win11AgentBlock = @($topIfs | Where-Object { $_.Extent.Text.Contains("-ImageKey 'guest.windows.11'") })[0].Extent.Text
        $script:Win11BannerBlock = @($topIfs | Where-Object { $_.Extent.Text.Contains("'host.operator_9a9f6a0905ffda91'") })[0].Extent.Text
        $script:Win11AgentBlock | Should -Not -BeNullOrEmpty
        $script:Win11BannerBlock | Should -Not -BeNullOrEmpty
        $imageModule = Get-ProvisionAst (Join-Path $script:RepoRoot 'framework/host/modules/Yuruna.Image.psm1')
        $script:AgentRequestFunction = (Get-YurunaTestFunctionAst -Ast $imageModule -FunctionName 'Invoke-DownloadAgentFirst').Extent.Text
        $script:MediaMessageFunction = (Get-YurunaTestFunctionAst -Ast $imageModule -FunctionName 'Get-WindowsImageMediaMessage').Extent.Text

        function Invoke-Win11BannerFixture {
            param([string]$ResultFields)
            $downloadDir = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $downloadDir
            $prelude = @"
function Write-YurunaProvisionResult { param(`$Kind, `$Message) Write-Output "record=`$Kind|`$Message" }
function Resolve-DownloadAgentEndpoint { 'http://192.0.2.10:8090' }
function Request-DownloadAgentImage { @{ outcome = 'unavailable'; error = 'the agent serves no ubuntu.kvm/guest.windows.11/amd64/stable (HTTP 404)'$ResultFields } }
`$downloadDir = '$downloadDir'
`$baseImageName = 'host.ubuntu.kvm.guest.windows.11'
`$winIso = Join-Path `$downloadDir "`$baseImageName.iso"
`$downloadPage = 'https://www.microsoft.com/en-us/software-download/windows11'
`$agentUnavailableReason = ''
`$agentManualFolder = ''
"@
            return (Invoke-ProvisionFixture -Body (@($prelude, $script:AgentRequestFunction, $script:MediaMessageFunction, $script:Win11AgentBlock, $script:Win11BannerBlock) -join "`n"))
        }
    }

    It 'prints the agent reason and drop folder and keeps the local instructions' {
        $reason = 'Fido failed: exit status 3 (Error: Sentinel marked this request as rejected.)'
        $folder = '//ypool-nas/work/pool/images/ubuntu.kvm/guest.windows.11/manual/amd64.stable'
        $named = Invoke-Win11BannerFixture -ResultFields "; unavailableReason = '$reason'; manualFallbackFolder = '$folder'"
        $bare = Invoke-Win11BannerFixture -ResultFields ''

        # Contains rather than Should -Match: the child's error stream carries
        # terminal escapes, and a failure message quoting it is not valid XML.
        $named.ExitCode | Should -Be 1 -Because 'the ISO is still missing'
        $named.Output.Contains($reason) | Should -BeTrue -Because 'the agent''s reason is printed'
        $named.Output.Contains('http://192.0.2.10:8090') | Should -BeTrue -Because 'the agent that refused is named'
        $named.Output.Contains($folder) | Should -BeTrue -Because 'the agent''s drop folder is offered'
        $named.Output.Contains('host.ubuntu.kvm.guest.windows.11.iso') | Should -BeTrue -Because 'the local save path stays an option'
        $record = ($named.Output -split "`n" | Where-Object { $_ -like 'record=*' })
        $record | Should -Match '^record=media\|.*x64.*microsoft.com.*host.ubuntu.kvm.guest.windows.11.iso'
        $record.Contains($folder) | Should -BeTrue
        $record | Should -Match 'Fido 3'

        $bare.ExitCode | Should -Be 1
        $bare.Output.Contains($folder) | Should -BeFalse
        $bare.Output.Contains('host.ubuntu.kvm.guest.windows.11.iso') | Should -BeTrue -Because 'the local save path stays an option'
        (($named.Output -split "`n").Count - ($bare.Output -split "`n").Count) | Should -Be 2 -Because 'an agent that names neither adds no lines'
    }
}

Describe 'UTM public Stop-YurunaVM contract' {
    It 'uses graceful stopping by default and kill stopping with Force' {
        $modulePath = Join-Path $script:RepoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1'
        foreach ($mode in @('graceful', 'force', 'direct-force')) {
            $r = Invoke-ProvisionFixture $script:UtmFixture @($modulePath, $mode, '0')
            Assert-True ($r.ExitCode -eq 0) $r.Output
            $data = ($r.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-True $data.Result
            Assert-True ($data.Calls.Count -eq 1) $r.Output
            Assert-True ($data.WatchdogStops -eq 1) "$mode must stop the dialog watchdog once"
            $expected = if ($mode -eq 'graceful') { 'stop test-provision' } else { 'stop test-provision --kill' }
            Assert-StringEqual $expected $data.Calls[0]
        }
    }

    It 'propagates native failure from both stop modes' {
        $modulePath = Join-Path $script:RepoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1'
        foreach ($mode in @('graceful', 'force', 'direct-force')) {
            $r = Invoke-ProvisionFixture $script:UtmFixture @($modulePath, $mode, '9')
            $data = ($r.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-False $data.Result $r.Output
            Assert-True ($data.Calls.Count -eq 1) $r.Output
            Assert-True ($data.WatchdogStops -eq 1) "$mode must stop the dialog watchdog even when utmctl fails"
        }
    }

    It 'does not invoke utmctl when Force is previewed with WhatIf' {
        $modulePath = Join-Path $script:RepoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1'
        foreach ($mode in @('whatif', 'direct-whatif')) {
            $r = Invoke-ProvisionFixture $script:UtmFixture @($modulePath, $mode, '0')
            Assert-True ($r.ExitCode -eq 0) $r.Output
            $data = ($r.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-False $data.Result
            Assert-True ($data.Calls.Count -eq 0) $r.Output
            Assert-True ($data.WatchdogStops -eq 0) "$mode must leave the dialog watchdog running"
        }
    }
}

Describe 'KVM public Remove-YurunaVM absence proof' {
    It 'preserves storage after successful undefine when the final inventory is <Mode>' -TestCases @(
        @{ Mode = 'undefined-present' }, @{ Mode = 'undefined-inventory-failed' }
    ) {
        param($Mode)
        $modulePath = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1'
        $scratchRoot = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
        $run = Invoke-ProvisionFixture $script:KvmFixture @($modulePath, $Mode, $scratchRoot)
        $run.ExitCode | Should -Be 0
        $data = ($run.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
        $data.Result | Should -BeFalse
        $data.DiskExists | Should -BeTrue
    }

    It 'removes storage after successful undefine only when the final inventory confirms absence' {
        $modulePath = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1'
        $scratchRoot = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
        $run = Invoke-ProvisionFixture $script:KvmFixture @($modulePath, 'undefined-absent', $scratchRoot)
        $run.ExitCode | Should -Be 0
        $data = ($run.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
        $data.Result | Should -BeTrue
        $data.DiskExists | Should -BeFalse
    }

    It 'retains guest storage when failed undefine is followed by an unavailable inventory or a surviving domain' {
        $modulePath = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1'
        foreach ($mode in @('inventory-failed', 'present')) {
            $scratchRoot = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
            $r = Invoke-ProvisionFixture $script:KvmFixture @($modulePath, $mode, $scratchRoot)
            Assert-True ($r.ExitCode -eq 0) $r.Output
            $data = ($r.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-False $data.Result $r.Output
            Assert-True $data.DiskExists 'failed inventory or a surviving VM cannot authorize disk deletion'
        }
    }

    It 'removes leftover storage when inventory confirms the domain is already absent' {
        $modulePath = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1'
        $scratchRoot = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString())
        $r = Invoke-ProvisionFixture $script:KvmFixture @($modulePath, 'absent', $scratchRoot)
        Assert-True ($r.ExitCode -eq 0) $r.Output
        $data = ($r.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
        Assert-True $data.Result $r.Output
        Assert-False $data.DiskExists
    }
}

Describe 'UTM Ubuntu cache selection' {
    It 'refuses implicit direct access for <State> with an <Probe> cache' -TestCases @(
        @{ State = 'running'; Probe = 'unreachable' },
        @{ State = 'running'; Probe = 'exception' },
        @{ State = 'unknown'; Probe = 'unreachable' },
        @{ State = 'unknown'; Probe = 'exception' },
        @{ State = ''; Probe = 'unreachable' },
        @{ State = 'started'; Probe = 'unreachable' },
        @{ State = 'exception'; Probe = 'unreachable' }
    ) {
        param($State, $Probe)
        $run = Invoke-UtmCacheFixture -State $State -Probe $Probe
        $run.ExitCode | Should -Not -Be 0
        $run.Output | Should -Not -Match 'AFTER_CACHE_GATE'
        $run.Calls[0] | Should -BeExactly 'state'
        if ($State -eq 'running' -and $Probe -eq 'unreachable') {
            $run.Output | Should -Match 'yuruna-caching-proxy-42'
            $run.Output | Should -Not -Match 'yuruna-caching-proxy-service'
        }
    }

    It 'uses a verified endpoint despite <State> provider status' -TestCases @(
        @{ State = 'running' }, @{ State = 'unknown' }, @{ State = 'stopped' }, @{ State = 'absent' }
    ) {
        param($State)
        $run = Invoke-UtmCacheFixture -State $State -Probe 'reachable'
        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'AFTER_CACHE_GATE'
        $data = ($run.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
        $data.Url | Should -BeExactly 'http://192.0.2.7:3128'
        ($run.Calls -join ',') | Should -BeExactly 'state,proxy'
    }

    It 'permits direct access only when the cache is recognized <State>' -TestCases @(
        @{ State = 'stopped' }, @{ State = 'absent' }
    ) {
        param($State)
        $run = Invoke-UtmCacheFixture -State $State
        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'AFTER_CACHE_GATE'
        $data = ($run.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
        $data.Url | Should -BeExactly ''
    }

    It 'bypasses provider discovery for an explicitly <Binding> proxy override' -TestCases @(
        @{ Binding = 'empty'; Expected = '' }, @{ Binding = 'url'; Expected = 'http://192.0.2.8:3128' }
    ) {
        param($Binding, $Expected)
        $run = Invoke-UtmCacheFixture -State 'exception' -Probe 'exception' -Binding $Binding
        $run.ExitCode | Should -Be 0
        @($run.Calls).Count | Should -Be 0
        $data = ($run.Output -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json
        $data.Url | Should -BeExactly $Expected
    }
}

Describe 'UTM replacement power-off and registration boundary' {
    It 'preserves bundle and registration when the final power-off check is <PowerOff>' -TestCases @(
        @{ PowerOff = 'unknown' }, @{ PowerOff = 'locked' }
    ) {
        param($PowerOff)
        $run = Invoke-UtmRemovalFixture -PowerOff $PowerOff
        $run.Result | Should -BeFalse
        ($run.Order -join ',') | Should -BeExactly 'stop,poweroff'
        $run.DiskExists | Should -BeTrue
        $run.Bytes | Should -BeExactly 'retained guest bytes'
    }

    It 'uses the confirmed final <PowerOff> state after a <Stop> stop outcome' -TestCases @(
        @{ Stop = 'success'; PowerOff = 'confirmed' },
        @{ Stop = 'failed'; PowerOff = 'confirmed' },
        @{ Stop = 'unknown'; PowerOff = 'confirmed' },
        @{ Stop = 'failed'; PowerOff = 'absent' }
    ) {
        param($Stop, $PowerOff)
        $run = Invoke-UtmRemovalFixture -Stop $Stop -PowerOff $PowerOff
        $run.Result | Should -BeTrue
        ($run.Order -join ',') | Should -BeExactly 'stop,poweroff,unregister,bundle'
        $run.DiskExists | Should -BeFalse
    }

    It 'retains the complete bundle when registration could not be removed' {
        $run = Invoke-UtmRemovalFixture -Registration 'registered'
        $run.Result | Should -BeFalse
        ($run.Order -join ',') | Should -BeExactly 'stop,poweroff,unregister'
        $run.DiskExists | Should -BeTrue
        $run.Bytes | Should -BeExactly 'retained guest bytes'
    }

    It 'reports failed file system removal without accepting a partial replacement' {
        $run = Invoke-UtmRemovalFixture -Registration 'files-failed'
        $run.Result | Should -BeFalse
        ($run.Order -join ',') | Should -BeExactly 'stop,poweroff,unregister,bundle'
        $run.DiskExists | Should -BeTrue
    }

    It 'does not stop, unregister or delete a previewed VM' {
        $run = Invoke-UtmRemovalFixture -Preview
        $run.Result | Should -BeFalse
        @($run.Order).Count | Should -Be 0
        $run.DiskExists | Should -BeTrue
    }

    It 'stops <Guest> before any replacement writes when removal refuses' -TestCases @(
        @{ Guest = 'guest.amazon.linux.2023' }, @{ Guest = 'guest.caching-proxy-service' },
        @{ Guest = 'guest.download-agent-service' }, @{ Guest = 'guest.macos.26' },
        @{ Guest = 'guest.pool-control-service' }, @{ Guest = 'guest.stash-service' },
        @{ Guest = 'guest.windows.11' }, @{ Guest = 'modules' }
    ) {
        param($Guest)
        $leaf = if ($Guest -eq 'modules') { 'New-UbuntuServerVM.ps1' } else { 'New-GuestVM.ps1' }
        $path = Join-Path $script:RepoRoot "framework/host/macos.utm/$Guest/$leaf"
        $ast = Get-ProvisionAst $path
        $call = $ast.Find({ param($node)
                $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Remove-UtmTestVM'
            }, $true)
        $call | Should -Not -BeNullOrEmpty
        $gate = $call
        while ($gate -and $gate -isnot [Management.Automation.Language.IfStatementAst]) { $gate = $gate.Parent }
        $gate | Should -Not -BeNullOrEmpty
        $body = @'
$ErrorActionPreference = 'Continue'
$VMName = 'test-replacement'
$UtmDir = 'private-fixture-bundle'
function Remove-UtmTestVM {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$VMName)
    if ($VMName -ne 'test-replacement') { throw 'Wrong replacement VM' }
    return $false
}
'@
        $body += "`n" + $gate.Extent.Text + "`n'AFTER_REPLACEMENT_GATE'; exit 0"
        $run = Invoke-ProvisionFixture -Body $body
        $run.ExitCode | Should -Not -Be 0
        $run.Output | Should -Not -Match 'AFTER_REPLACEMENT_GATE'
    }
}

Describe 'KVM Amazon Linux overlay backing' -Tag 'Host:linux,macos' -Skip:($IsWindows -or -not (Get-Command qemu-img -ErrorAction SilentlyContinue)) {
    # Initialize-GuestImage publishes a new base image by renaming it over the shared path.
    # An overlay backed by that path would then read another image's blocks, so
    # each guest backs onto its own name for the base image it was built from.
    BeforeAll {
        $script:Al2023Builder = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/guest.amazon.linux.2023/New-GuestVM.ps1'
        $fn = @((Get-ProvisionAst -Path $script:Al2023Builder).FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'New-PrivateBackingFile' }, $true))
        if ($fn.Count -ne 1) { throw 'New-PrivateBackingFile not found in the AL2023 KVM builder' }
        . ([scriptblock]::Create($fn[0].Extent.Text))
    }

    It 'keeps an overlay on the image it was built from after the base is replaced' {
        $root = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString('N'))
        $imageDir = Join-Path $root 'image'; $vmDir = Join-Path $root 'vm'
        $null = New-Item -ItemType Directory -Path $imageDir, $vmDir
        $base = Join-Path $imageDir 'base.qcow2'
        & qemu-img create -q -f qcow2 $base 64M
        $backing = New-PrivateBackingFile -BaseImageFile $base -VMDirectory $vmDir -Confirm:$false
        $backing | Should -Be (Join-Path $vmDir 'base.qcow2')
        $overlay = Join-Path $vmDir 'vm.qcow2'
        & qemu-img create -q -f qcow2 -F qcow2 -b $backing $overlay 64M
        $LASTEXITCODE | Should -Be 0
        # Publish a different base the way Initialize-GuestImage does: write beside, rename over.
        $next = Join-Path $imageDir 'base.qcow2.next'
        & qemu-img create -q -f qcow2 $next 128M
        [IO.File]::Move($next, $base, $true)
        $chain = (& qemu-img info --output=json --backing-chain $overlay) -join "`n" | ConvertFrom-Json
        $chain[0].'backing-filename' | Should -Be $backing
        $chain[1].'virtual-size' | Should -Be (64MB) -Because 'the overlay still sees the 64 MiB image it was created on, not the 128 MiB replacement'
        & qemu-img check -q $overlay
        $LASTEXITCODE | Should -Be 0
    }

    It 'creates the overlay on the private backing, not on the shared base path' {
        $text = Get-Content -LiteralPath $script:Al2023Builder -Raw
        $text | Should -Match ([regex]::Escape('$backingImg = New-PrivateBackingFile -BaseImageFile $baseImageFile -VMDirectory $vmDir'))
        $text | Should -Match ([regex]::Escape('qemu-img create -f qcow2 -F qcow2 -b $backingImg $diskImg'))
        $text | Should -Not -Match ([regex]::Escape('-b $baseImageFile'))
    }
}

Describe 'KVM virtio-win media is the pinned release' {
    # Fedora publishes no checksum beside the versioned ISO, so the KVM Windows
    # Initialize-GuestImage pins the release's SHA-256 and refuses other bytes -- from a
    # relay, a mirror or the download agent -- before they replace the media.
    BeforeAll {
        $script:WinGetImage = Join-Path $script:RepoRoot 'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1'
        $script:WinGetImageText = Get-Content -LiteralPath $script:WinGetImage -Raw
        $start = $script:WinGetImageText.IndexOf('    $virtioActual = ')
        $end = $script:WinGetImageText.IndexOf("`n    }", $start) + 6
        $script:VirtioCheck = $script:WinGetImageText.Substring($start, $end - $start)
    }

    It 'pins one digest beside the URL the download agent also pins, and checks it before publishing' {
        $url = ([regex]::Match($script:WinGetImageText, "(?m)^\`$virtioUrl = '([^']+)'")).Groups[1].Value
        $script:WinGetImageText | Should -Match "(?m)^\`$virtioSha256 = '[0-9a-f]{64}'"
        $agent = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'framework/runner/extension/download-agent-service/server/internal/imagestore/resolve.go') -Raw
        ([regex]::Match($agent, 'const virtioWinURL = "([^"]+)"')).Groups[1].Value | Should -BeExactly $url
        $script:WinGetImageText.IndexOf('$virtioActual -cne $virtioSha256') | Should -BeLessThan $script:WinGetImageText.IndexOf('Publish-YurunaBaseImage -DownloadFile $tmp -BaseImageFile $virtioIso')
    }

    It 'refuses other bytes as an integrity failure and keeps the matching ones' {
        $tmp = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString('N') + '.iso')
        [IO.File]::WriteAllText($tmp, 'not the release')
        $record = Join-Path $script:FixtureRoot ([guid]::NewGuid().ToString('N') + '.kind')
        $prelude = @"
function Write-YurunaProvisionResult { param(`$Kind, `$Message) Set-Content -LiteralPath '$record' -Value `$Kind }
`$tmp = '$tmp'; `$virtioUrl = 'https://example.invalid/virtio-win-0.1.302.iso'
"@
        $refused = Invoke-ProvisionFixture -Body ($prelude + "`n`$virtioSha256 = '$('0' * 64)'`n" + $script:VirtioCheck + "`n'kept'")
        $refused.ExitCode | Should -Be 1
        Get-Content -LiteralPath $record | Should -Be 'integrity'
        Test-Path -LiteralPath $tmp | Should -BeFalse -Because 'refused bytes are discarded'
        [IO.File]::WriteAllText($tmp, 'the release')
        $sha = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        $kept = Invoke-ProvisionFixture -Body ($prelude + "`n`$virtioSha256 = '$sha'`n" + $script:VirtioCheck + "`n'kept'")
        $kept.ExitCode | Should -Be 0
        $kept.Output | Should -Match 'kept'
    }
}
