<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42693904-5594-400c-b81a-812929c53f21
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test extension service start lifecycle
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
    The stash, pool control and download agent starts run one shared pipeline.
.DESCRIPTION
    Start-StashServiceVM.ps1, Start-PoolControlServiceVM.ps1 and
    Start-DownloadAgentServiceVM.ps1 name their service and run
    test/service/Start-ExtensionService.ps1, which runs the service's own
    readiness part inside the start operation's try block. These cases hold
    the entry scripts to forwarding everything they take, the parts to ending
    every run with an exit, the address wait to the one shared step the
    pool control and download agent parts run, and a real start, run against
    stand-ins for every host effect, to the exit code and operation result its
    part decides. A refusal, the framework-source gate's included, must reach
    a caller that runs the start under ErrorActionPreference Stop, as
    Start-Syzygy does, as an exit code rather than a terminating error; the
    starts are run that way in a runspace and in a process of their own.
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.ServiceStartSource.psm1') -Force -DisableNameChecking
    $script:ServiceDir = Join-Path (Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot) 'test/service'
    $serviceModule = Get-YurunaTestFileAst -Path (Join-Path $PSScriptRoot 'Test.ServiceVm.psm1')
    $outcome = $serviceModule.Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Resolve-YurunaServiceStartOutcome'
        }, $true)
    $script:OutcomeBody = $outcome.Body.Extent.Text.Substring(1, $outcome.Body.Extent.Text.Length - 2)

    function Get-NamedArgumentText {
        param($CommandAst, [string]$ParameterName)
        $els = $CommandAst.CommandElements
        for ($i = 0; $i -lt $els.Count; $i++) {
            if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$i].ParameterName -eq $ParameterName) {
                $arg = if ($els[$i].Argument) { $els[$i].Argument } elseif ($i + 1 -lt $els.Count) { $els[$i + 1] } else { $null }
                if ($arg) { return $arg.Extent.Text }
                return ''
            }
        }
        return $null
    }

    # --- REGION: Invoke-ServiceStartFixture
    # See https://yuruna.link/42e220c4-0014
    # Keep fixture inputs distinct from variables in the dot-sourced readiness code.
    function Invoke-ServiceStartFixture {
        param([string]$Name, [string]$Endpoint = 'ready', [string]$Build = '', [switch]$Preview,
            [bool]$SourceAccepted = $true, [bool]$StillWanted = $true, [string]$Address = '192.0.2.5',
            [string]$HostType = 'test.host', [string]$NetworkMode = '', [string]$BundleMode = '', [string]$ReadyAddress,
            [string]$Refusal = '', [string]$VMName = '', [switch]$HostSideProof, [switch]$CallerStops)
        if (-not $PSBoundParameters.ContainsKey('ReadyAddress')) { $ReadyAddress = $Address }
        $driver = {
            param($Path, $FixtureEndpoint, $FixtureBuild, $Preview, $OutcomeBody, $FixtureSourceAccepted, $FixtureStillWanted, $FixtureAddress,
                $FixtureHostType, $FixtureBundleMode, $FixtureReadyAddress, $FixtureRefusal, $FixtureVMName, $HostSideProof, $CallerStops)
            $null = $FixtureEndpoint, $FixtureBuild, $FixtureAddress, $FixtureHostType, $FixtureReadyAddress, $FixtureRefusal
            Set-Variable IsWindows -Value $false -Force
            $fixture = @{ Calls = [System.Collections.Generic.List[string]]::new(); Enter = $null; Result = ''
                SourceAccepted = $FixtureSourceAccepted; StillWanted = $FixtureStillWanted; Active = $null; SourceChecked = $false
                AddressWaits = 0; WaitAddress = $null; BundleMode = $FixtureBundleMode; AdoptionChecks = 0; StashMarkerAddress = $null
                StashForwardAddresses = [System.Collections.Generic.List[string]]::new() }
            function Import-Module {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                    Justification = 'Isolated test stub blocks real module loading.')]
                param()
            }
            function Test-Path {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                    Justification = 'Isolated test stub: every configured path exists, but for a builder the case removes.')]
                param([string]$LiteralPath)
                -not ($FixtureRefusal -eq 'builder' -and $LiteralPath -like '*New-VM.ps1')
            }
            function Use-LogLevelFromEnv {}
            function Initialize-YurunaEntryPoint { @{ RepoRoot = '/unused'; ModulesDir = '/unused/modules' } }
            function Get-EntryPointExitCode { param([string]$Outcome) if ($Outcome -eq 'Ok') { 0 } else { 1 } }
            function Invoke-LibvirtGroupReExecIfNeeded {}
            function Get-HostType { $FixtureHostType }
            function Get-HostFolder { 'host/test' }
            function Initialize-YurunaHost { $true }
            function Initialize-YurunaRuntimeDir { if ($FixtureRefusal -eq 'runtime') { '' } else { '/unused/runtime' } }
            function Enter-YurunaServiceOperation {
                param([string]$Key, [string]$Script)
                $fixture.Enter = "$Key|$Script"
                [pscustomobject]@{ Proceed = ($FixtureRefusal -ne 'operation'); Message = 'refused by fixture' }
            }
            function Exit-YurunaServiceOperation {
                param([string]$Result)
                $fixture.Result += $Result
            }
            function Import-Extension {}
            function Get-YurunaConfigPath { '/unused/config/current/test.config.yml' }
            function Get-YurunaConfigContent { @{} }
            function Get-YurunaStashStorageConfig { if ($FixtureRefusal -ne 'storage') { [pscustomobject]@{ NetworkUser = 'u'; NetworkPath = '//nas/stash' } } }
            function Get-YurunaPoolStorageConfig { if ($FixtureRefusal -ne 'storage') { [pscustomobject]@{ NetworkUser = 'u'; NetworkPath = '//nas/pool' } } }
            function Get-YurunaImagesStorageConfig {
                if ($FixtureRefusal -ne 'images-config') {
                    [pscustomobject]@{ NetworkUser = 'image-user'; NetworkPath = '//nas/share/yuruna.images'; SharedNas = $true; CredentialKey = 'smb.images.fixture' }
                }
            }
            function Get-VaultSecret {
                param([string]$VaultKey)
                if ($VaultKey -eq 'smb.images.fixture' -and $FixtureRefusal -ne 'images-credential') { 'test-value' }
            }
            function Test-PoolStorageStoredCredential { $FixtureRefusal -ne 'credential' }
            function Connect-YurunaPoolStorage { $true }
            function Start-YurunaHostServiceIfEnabled {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Isolated stand-in changes no state.')]
                param()
                @{ ShouldStart = $false; Port = 0 }
            }
            function Get-FrameworkSourceSnapshot { 'snapshot' }
            # Production commands named Assert-*: defined without a function
            # statement, which the suites reserve for Test.Assert.psm1's helpers.
            Set-Item -Path 'function:Assert-GuestFrameworkSource' -Value { $true }
            function Resolve-YurunaServiceVMAdoption {
                $fixture.AdoptionChecks++
                if ($FixtureBuild) { [pscustomobject]@{ Decision = 'rebuild'; Reason = 'absent'; Address = '' } }
                else { [pscustomobject]@{ Decision = 'adopt'; Reason = 'serving'; Address = '192.0.2.5' } }
            }
            function Get-UtmNetworkModeFromBundle { $fixture.BundleMode }
            function Resolve-UtmNetworkMode {
                if ($env:YURUNA_UTM_SERVICE_NETWORK_MODE -in @('Bridged', 'Shared')) { $env:YURUNA_UTM_SERVICE_NETWORK_MODE } else { 'Shared' }
            }
            function Format-YurunaOperatorMessage { param([string]$Key) $Key }
            function Test-YurunaServiceVMBuildPlan {
                [pscustomobject]@{ Ok = ($FixtureBuild -ne 'plan-fails'); Error = 'plan refused' }
            }
            function Remove-YurunaServiceVMAdvertisement {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Isolated stand-in records the call without touching any state.')]
                param()
                $fixture.Calls.Add('withdraw'); $true
            }
            function Remove-PortMap {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Isolated stand-in records the call without touching any state.')]
                param([string]$Owner)
                $fixture.Calls.Add("release-$Owner"); $true
            }
            function Add-PortMap {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Isolated stand-in records the call without touching any state.')]
                param([string]$Owner, [string]$VMIP)
                $fixture.Calls.Add("forward-$Owner")
                if ($Owner -eq 'stash-service') { $fixture.StashForwardAddresses.Add($VMIP) }
                $true
            }
            function Invoke-YurunaServiceVMBuild {
                $fixture.Calls.Add('build')
                if ($FixtureBuild -eq 'fails') { [pscustomobject]@{ Ok = $false; Error = 'builder refused'; ExitCode = 124; Degraded = @() } }
                else {
                    $fixture.BundleMode = $env:YURUNA_UTM_SERVICE_NETWORK_MODE
                    [pscustomobject]@{ Ok = $true; Error = ''; ExitCode = 0; Degraded = @() }
                }
            }
            function Get-BestHostIP { '192.0.2.1' }
            function Get-VMIP { $FixtureAddress }
            function Wait-VMIP { $fixture.AddressWaits++; $FixtureAddress }
            function Get-ExtensionServiceReadyTimeoutSeconds {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Stand-in carries the real command''s name.')]
                param()
                60
            }
            function Get-DownloadAgentServiceReadyTimeoutSeconds {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Stand-in carries the real command''s name.')]
                param()
                60
            }
            function Wait-YurunaServiceVMDaemon {
                param([string]$Address, [scriptblock]$OnAddressChanged)
                $fixture.Calls.Add('wait'); $fixture.WaitAddress = $Address
                if ($OnAddressChanged -and $FixtureReadyAddress -and $FixtureReadyAddress -ne $Address) { & $OnAddressChanged $FixtureReadyAddress }
                [pscustomobject]@{ Ready = ($FixtureEndpoint -in 'ready', 'images-offline'); Unreachable = $false; StillBuilding = $false; Address = $FixtureReadyAddress
                    WaitedSeconds = 60; ExtendedSeconds = 0; ObservedState = 'fixture'; CloudInitStatus = 'done'; LastProgress = '' }
            }
            function Get-ServiceVMReadinessVerdict {
                param($Endpoint)
                if ($Endpoint -and $Endpoint.Ready) { [pscustomobject]@{ Outcome = 'Ready'; IsFailure = $false; Summary = 'ready' } }
                else { [pscustomobject]@{ Outcome = 'NotServing'; IsFailure = $true; Summary = 'not serving' } }
            }
            function Confirm-ServiceVMAtRecoveredAddress { [pscustomobject]@{ Ready = $false; Address = ''; Probed = $false; Summary = 'nothing found' } }
            function Invoke-GuestSsh { $fixture.Calls.Add('guest'); $null }
            Set-Item -Path 'function:Assert-ServiceVMFrameworkSource' -Value {
                $fixture.SourceChecked = $true
                $fixture.SourceAccepted
            }
            function Test-YurunaServiceOperationCurrent { $fixture.StillWanted }
            # Keep the real pure outcome resolver: a stand-in that ignored its
            # source and stop inputs could conceal a lost value at the shared
            # step's scope boundary.
            Set-Item -Path 'function:Resolve-YurunaServiceStartOutcome' -Value ([scriptblock]::Create($OutcomeBody))
            function Write-ExtensionServiceMarker {
                param([bool]$Active)
                $fixture.Calls.Add('marker'); $fixture.Active = $Active; $true
            }
            function Write-DownloadAgentServiceMarker {
                param([bool]$Active)
                $fixture.Calls.Add('marker'); $fixture.Active = $Active; $true
            }
            function Resolve-DownloadAgentServiceBaseUrl { 'http://192.0.2.5' }
            function Invoke-RestMethod {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                    Justification = 'Isolated stand-in for the download agent status endpoint.')]
                param([string]$Uri)
                if ($Uri.EndsWith('/api/v1/status', [StringComparison]::Ordinal)) {
                    @{agent = @{imagesAvailable = ($FixtureEndpoint -ne 'images-offline')}}
                }
            }
            function Update-StashServiceMarkerAddress {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Isolated stand-in changes no state.')]
                param([string]$PreferredAddress)
                $fixture.StashMarkerAddress = $PreferredAddress
                'http://192.0.2.5'
            }
            function Get-YurunaHostID { 'fixture-host' }
            function Write-HostRegistrationRecord { $true }
            function Sync-PoolConfigurationAliasOnProxy { [pscustomobject]@{ Changed = $false; Ok = $true; Message = 'current' } }
            function Invoke-YurunaServiceVMFailureDiagnostic { $fixture.Calls.Add('diagnostics') }
            function Format-GuestSshDiagnosticHint { 'hint' }
            function Test-TcpEndpointOpen { $true }
            $arguments = @{ WhatIf = [bool]$Preview; Confirm = $false }
            if ($FixtureVMName) { $arguments.VMName = $FixtureVMName }
            if ($HostSideProof) { $arguments.HostSideProof = $true }
            $info = $null
            $warned = $null
            $records = @()
            $succeeded = $null
            $afterCall = $false
            $threw = ''
            if ($CallerStops) {
                $ErrorActionPreference = 'Stop'
                try {
                    $records = @(& $Path @arguments -InformationVariable info -WarningAction SilentlyContinue -WarningVariable warned 2>&1 4>$null 6>$null)
                    $succeeded = $?
                    $afterCall = $true
                } catch { $threw = $_.Exception.Message }
            } else {
                $records = @(& $Path @arguments -InformationVariable info -WarningAction SilentlyContinue -WarningVariable warned `
                        -ErrorAction SilentlyContinue 4>$null 6>$null)
            }
            $output = @($records | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
            [pscustomobject]@{
                ExitCode = $LASTEXITCODE
                Enter = $fixture.Enter
                Result = $fixture.Result
                Calls = [string[]]$fixture.Calls.ToArray()
                Active = $fixture.Active
                SourceChecked = $fixture.SourceChecked
                AddressWaits = $fixture.AddressWaits
                WaitAddress = $fixture.WaitAddress
                StashMarkerAddress = $fixture.StashMarkerAddress
                StashForwardAddresses = $fixture.StashForwardAddresses.ToArray()
                AdoptionChecks = $fixture.AdoptionChecks
                Output = [string[]]@($output | ForEach-Object { "$_" })
                Information = [string[]]@($info | ForEach-Object { "$($_.MessageData)" })
                Warnings = [string[]]@($warned | ForEach-Object { "$($_.Message)" })
                Errors = [string[]]@($records | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
                Succeeded = $succeeded
                AfterCall = $afterCall
                Threw = $threw
            }
        }
        $shell = [PowerShell]::Create()
        $previousNetworkMode = Save-YurunaTestEnvironment -Name 'YURUNA_UTM_SERVICE_NETWORK_MODE'
        try {
            $env:YURUNA_UTM_SERVICE_NETWORK_MODE = $NetworkMode
            [void]$shell.AddScript($driver.ToString()).AddArgument((Join-Path $script:ServiceDir $Name)).AddArgument($Endpoint).AddArgument($Build).AddArgument([bool]$Preview).
                AddArgument($script:OutcomeBody).AddArgument($SourceAccepted).AddArgument($StillWanted).AddArgument($Address).AddArgument($HostType).AddArgument($BundleMode).
                AddArgument($ReadyAddress).AddArgument($Refusal).AddArgument($VMName).AddArgument([bool]$HostSideProof).AddArgument([bool]$CallerStops)
            $row = @($shell.Invoke()) | Select-Object -Last 1
            if ($shell.HadErrors -and -not $row) { throw "The $Name fixture failed: $($shell.Streams.Error[0])" }
            return $row
        } finally {
            Restore-YurunaTestEnvironment -Saved $previousNetworkMode
            $shell.Dispose()
        }
    }

    # A copy of the three start entry scripts, the shared pipeline with its
    # parts and the real framework-source module beside stand-in modules
    # under the given root, so each start runs as the -File target of a
    # process of its own. The stand-ins read the case from
    # $global:FixtureCase, which the launcher sets: 'runtime', 'operation'
    # and 'storage' refuse as Invoke-ServiceStartFixture's do, and every
    # other case reaches the framework-source gate, which refuses because
    # the tree has no host service.
    function New-StartScriptTree {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Creates only disposable test fixtures under TestDrive.')]
        param([string]$Root)
        $modules = Join-Path $Root 'test/modules'
        $service = Join-Path $Root 'test/service'
        $null = New-Item -ItemType Directory -Force -Path $modules, $service, (Join-Path $Root 'automation')
        foreach ($name in 'Start-StashServiceVM.ps1', 'Start-PoolControlServiceVM.ps1', 'Start-DownloadAgentServiceVM.ps1', 'Start-ExtensionService.ps1',
            'Start-ExtensionService.stash.ps1', 'Start-ExtensionService.pool-control.ps1', 'Start-ExtensionService.download-agent.ps1') {
            Copy-Item -LiteralPath (Join-Path $script:ServiceDir $name) -Destination (Join-Path $service $name)
        }
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Test.FrameworkSource.psm1') -Destination (Join-Path $modules 'Test.FrameworkSource.psm1')
        foreach ($area in 'stash-service', 'pool-control-service', 'download-agent-service') {
            $guest = Join-Path $Root "host/fixture/guest.$area"
            $null = New-Item -ItemType Directory -Force -Path $guest
            Set-Content -LiteralPath (Join-Path $guest 'New-VM.ps1') -Value '# stand-in builder'
        }
        $null = [IO.Directory]::CreateDirectory((Join-Path $Root 'config/current'))
        Set-Content -LiteralPath (Join-Path $Root 'config/current/test.config.yml') -Value '# stand-in configuration'
        Set-Content -LiteralPath (Join-Path $Root 'automation/Yuruna.Globalization.psm1') -Value @'
function Format-YurunaOperatorMessage {
    param([string]$Key, [hashtable]$Arguments)
    $text = $Key
    if ($Arguments) { $text += ' ' + ((@($Arguments.Keys) | Sort-Object | ForEach-Object { "$_=$($Arguments[$_])" }) -join ' ') }
    $text
}
'@
        Set-Content -LiteralPath (Join-Path $Root 'automation/Yuruna.Configuration.psm1') -Value @'
function Get-YurunaConfigPath {
    param([string]$ID, [string]$RepoRoot)
    if ($ID -eq 'test-config') { Join-Path $RepoRoot 'config/current/test.config.yml' }
}
function Get-YurunaConfigContent {
    param([string]$ID, [string]$Path, [string]$RepoRoot)
    if ($ID -eq 'test-config' -and $Path -eq (Get-YurunaConfigPath -ID $ID -RepoRoot $RepoRoot)) {
        @{ fixture = $true }
    }
}
'@
        $standIn = [ordered]@{
            'Test.LogLevel.psm1'             = 'function Use-LogLevelFromEnv {}'
            'Test.Prelude.psm1'              = @'
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -Global
function Initialize-YurunaEntryPoint {
    param([string]$ScriptRoot, [switch]$InsideSubfolder)
    $null = $InsideSubfolder
    $testRoot = Split-Path -Parent $ScriptRoot
    @{ RepoRoot = (Split-Path -Parent $testRoot); ModulesDir = (Join-Path $testRoot 'modules') }
}
function Get-EntryPointExitCode { param([string]$Outcome) if ($Outcome -eq 'Ok') { 0 } else { 1 } }
'@
            'Test.ServiceVm.psm1'            = '# stand-in: nothing a refusal reaches'
            'Test.YurunaDir.psm1'            = "function Initialize-YurunaRuntimeDir { if (`$global:FixtureCase -eq 'runtime') { '' } else { Join-Path `$PSScriptRoot '../runtime' } }"
            'Test.Config.psm1'               = '# stand-in: file reads go through the configuration module'
            'Test.Locale.psm1'               = '# stand-in: nothing a refusal reaches'
            'Test.DownloadAgentService.psm1' = '# stand-in: nothing a refusal reaches'
            'Test.HostContract.psm1'         = @'
function Invoke-LibvirtGroupReExecIfNeeded {}
function Get-HostType { 'host.fixture' }
function Initialize-YurunaHost { $true }
function Get-HostFolder { 'host/fixture' }
'@
            'Test.ServiceCensus.psm1'        = @'
function Enter-YurunaServiceOperation {
    [pscustomobject]@{ Proceed = ($global:FixtureCase -ne 'operation'); Message = 'refused by fixture' }
}
function Exit-YurunaServiceOperation {}
'@
            'Test.PoolStorage.psm1'          = @'
function Get-YurunaStashStorageConfig { if ($global:FixtureCase -ne 'storage') { [pscustomobject]@{ NetworkUser = 'u'; NetworkPath = '//nas/stash' } } }
function Get-YurunaPoolStorageConfig { if ($global:FixtureCase -ne 'storage') { [pscustomobject]@{ NetworkUser = 'u'; NetworkPath = '//nas/pool' } } }
function Get-YurunaImagesStorageConfig { [pscustomobject]@{ NetworkUser = 'u'; NetworkPath = '//nas/share/yuruna.images'; SharedNas = $false } }
function Test-PoolStorageStoredCredential { $true }
function Connect-YurunaPoolStorage { $true }
'@
            'Test.Extension.psm1'            = 'function Import-Extension {}'
        }
        foreach ($name in $standIn.Keys) { Set-Content -LiteralPath (Join-Path $modules $name) -Value $standIn[$name] }
        return $Root
    }

    # Runs one start of a stand-in tree as the -File target of a new pwsh,
    # from a launcher that names the case for the stand-ins and, with
    # -CallerStops, sets ErrorActionPreference Stop first: the preference
    # Start-Syzygy runs its service starts under, global here as it is when
    # Start-Syzygy is itself a -File launch (Update-Syzygy starts it that
    # way). The launcher clears $IsWindows, so no host asks for elevation, and
    # prints whether the statement after the call ran.
    function Invoke-StartScriptProcess {
        param([string]$Root, [string]$Script, [string]$Arguments = '', [string]$Case = '', [switch]$CallerStops)
        $launcher = Join-Path $Root 'launch.ps1'
        $target = (Join-Path $Root "test/service/$Script") -replace "'", "''"
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add('$PSStyle.OutputRendering = ''PlainText''')
        # ConciseView joins and wraps a message at the inherited console width; NormalView writes it as given.
        $lines.Add('$ErrorView = ''NormalView''')
        $lines.Add("`$global:FixtureCase = '$Case'")
        $lines.Add('Set-Variable -Name IsWindows -Value $false -Force')
        if ($CallerStops) { $lines.Add('$ErrorActionPreference = ''Stop''') }
        $lines.Add("& '$target' $Arguments")
        $lines.Add('"after-call:ok=$?;code=$LASTEXITCODE"')
        $lines.Add('exit $LASTEXITCODE')
        Set-Content -LiteralPath $launcher -Value $lines
        $all = @(& ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $launcher 2>&1)
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output   = [string[]]@($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
            Error    = (@($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n")
        }
    }
}

Describe 'the three Start entry scripts forward to the shared pipeline' {
    It '<Name> forwards every parameter the pipeline takes, with its service key' -ForEach @(
        @{ Name = 'Start-StashServiceVM.ps1'; Key = 'stash'; Area = 'stash-service' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Key = 'pool-control'; Area = 'pool-control-service' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Key = 'download-agent'; Area = 'download-agent-service' }
    ) {
        $wrapper = Get-YurunaTestFileAst -Path (Join-Path $script:ServiceDir $Name)
        $calls = @($wrapper.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq 'Ampersand' -and $n.Extent.Text -match "'Start-ExtensionService\.ps1'"
                }, $true))
        Assert-Equal -Expected 1 -Actual $calls.Count -Because "$Name runs the shared pipeline once"
        $call = $calls[0]
        Assert-StringEqual -Expected "'$Key'" -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'ServiceKey')
        Assert-StringEqual -Expected "'$Area'" -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Area')
        Assert-StringEqual -Expected '$PSCommandPath' -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'CallerScript')
        Assert-StringEqual -Expected '$false' -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Confirm') -Because 'the entry script has already confirmed the operation'
        $shared = Get-YurunaTestFileAst -Path (Join-Path $script:ServiceDir 'Start-ExtensionService.ps1')
        $declared = @($wrapper.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($parameter in @($shared.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })) {
            if ($parameter -in @('ServiceKey', 'Area', 'CallerScript')) { continue }
            Assert-True ($declared -contains $parameter) "$Name declares -$parameter"
            $forwarded = Get-NamedArgumentText -CommandAst $call -ParameterName $parameter
            Assert-True ($forwarded -eq "`$$parameter" -or $forwarded -eq ":`$$parameter") "$Name forwards -$parameter as given, got '$forwarded'"
        }
        $next = $call.Parent.Parent.Statements | Where-Object { $_.Extent.StartOffset -gt $call.Extent.EndOffset } | Select-Object -First 1
        Assert-StringEqual -Expected 'exit $LASTEXITCODE' -Actual $next.Extent.Text -Because "$Name exits with the code the pipeline exited with"
    }
}

Describe 'what a start runs, read as one text' {
    It 'reads <Name> as the shared pipeline with its own part, loaded once' -ForEach @(
        @{ Name = 'Start-StashServiceVM.ps1'; Own = '== Stash service start: complete'; Other = 'Pool control service is READY' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Own = 'Pool control service is READY'; Other = 'Download agent is READY' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Own = 'Download agent is READY'; Other = '== Stash service start: complete' }
    ) {
        $text = Get-YurunaServiceStartText -Path (Join-Path $script:ServiceDir $Name)
        Assert-True ($text.Contains("Enter-YurunaServiceOperation -Key `$ServiceKey")) 'the shared pipeline is read'
        Assert-True ($text.Contains($Own)) "the $Name part is read in place"
        Assert-True (-not $text.Contains($Other)) 'another service''s part is not'
        Assert-Equal -Expected 1 -Actual ([regex]::Matches($text, [regex]::Escape('<#PSScriptInfo'))).Count -Because 'the part is read without its own header'
        $ast = Get-YurunaServiceStartAst -Path (Join-Path $script:ServiceDir $Name)
        $try = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally -and $n.Finally.Extent.Text -match 'Exit-YurunaServiceOperation' }, $true)
        $wait = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Wait-YurunaServiceVMDaemon' }, $true)
        Assert-True ($null -ne $try -and $null -ne $wait -and $try.Body.Extent.StartOffset -lt $wait.Extent.StartOffset -and $wait.Extent.EndOffset -lt $try.Body.Extent.EndOffset) `
            'the readiness part runs inside the operation''s try block'
    }

    It 'ends every <Key> part at an exit, with no return that would end the start without a code' -ForEach @(
        @{ Key = 'stash' }, @{ Key = 'pool-control' }, @{ Key = 'download-agent' }
    ) {
        $part = Get-YurunaTestFileAst -Path (Join-Path $script:ServiceDir "Start-ExtensionService.$Key.ps1")
        $last = $part.EndBlock.Statements[-1]
        Assert-True ($last -is [System.Management.Automation.Language.ExitStatementAst]) "the $Key part's last statement is an exit, not '$($last.Extent.Text)'"
        $returns = @($part.FindAll({ param($n)
                    if ($n -isnot [System.Management.Automation.Language.ReturnStatementAst]) { return $false }
                    $owner = $n.Parent
                    while ($owner -and $owner -isnot [System.Management.Automation.Language.ScriptBlockAst]) { $owner = $owner.Parent }
                    $owner -eq $part
                }, $true))
        Assert-Equal -Expected 0 -Actual $returns.Count -Because 'a return in a part ends the start with no exit code'
    }

    It 'refuses to run the <Key> part on its own' -ForEach @(
        @{ Key = 'stash' }, @{ Key = 'pool-control' }, @{ Key = 'download-agent' }
    ) {
        $part = Join-Path $script:ServiceDir "Start-ExtensionService.$Key.ps1"
        Assert-Throw { & $part } -Match 'runs only inside Start-ExtensionService\.ps1'
    }

    It 'holds the guest-address wait once, in the shared address step' {
        $shared = Get-YurunaTestFileAst -Path (Join-Path $script:ServiceDir 'Start-ExtensionService.ps1')
        $waits = @($shared.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Wait-VMIP' }, $true))
        Assert-Equal -Expected 1 -Actual $waits.Count -Because 'one copy of the wait serves every part that needs the address'
        $step = $shared.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$resolveServiceVMAddress' }, $true)
        Assert-True ($null -ne $step -and $step.Extent.StartOffset -lt $waits[0].Extent.StartOffset -and $waits[0].Extent.EndOffset -le $step.Extent.EndOffset) `
            'the wait is the body of the step the parts dot-source'
    }

    It 'the <Key> part <Use>' -ForEach @(
        @{ Key = 'pool-control'; Dots = 1; Use = 'runs the shared address step before it forwards a port or waits for the daemon' }
        @{ Key = 'download-agent'; Dots = 1; Use = 'runs the shared address step before it forwards a port or waits for the daemon' }
        @{ Key = 'stash'; Dots = 0; Use = 'keeps its own address handling and never runs the shared address step' }
    ) {
        $part = Get-YurunaTestFileAst -Path (Join-Path $script:ServiceDir "Start-ExtensionService.$Key.ps1")
        $ownWaits = @($part.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Wait-VMIP' }, $true))
        Assert-Equal -Expected 0 -Actual $ownWaits.Count -Because "the $Key part keeps no address wait of its own"
        $runs = @($part.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq 'Dot' -and
                    $n.CommandElements[0].Extent.Text -eq '$resolveServiceVMAddress'
                }, $true))
        Assert-Equal -Expected $Dots -Actual $runs.Count -Because "the $Key part dot-sources the shared address step that many times"
        if ($Dots -eq 1) {
            foreach ($consumer in 'Add-PortMap', 'Wait-YurunaServiceVMDaemon') {
                $first = @($part.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $consumer }, $true) |
                        Sort-Object { $_.Extent.StartOffset }) | Select-Object -First 1
                Assert-True ($null -ne $first -and $runs[0].Extent.EndOffset -lt $first.Extent.StartOffset) "the $Key part has the address before its first $consumer"
            }
        }
    }
}

Describe 'a start runs through the shared pipeline' {
    It '<Name> keeps <Refusal> from advertising a serving daemon or confirming the operation' -ForEach @(
        @{ Name = 'Start-StashServiceVM.ps1'; Refusal = 'a refused source'; Source = $false; Wanted = $true }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Refusal = 'a refused source'; Source = $false; Wanted = $true }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Refusal = 'a refused source'; Source = $false; Wanted = $true }
        @{ Name = 'Start-StashServiceVM.ps1'; Refusal = 'a newer stop request'; Source = $true; Wanted = $false }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Refusal = 'a newer stop request'; Source = $true; Wanted = $false }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Refusal = 'a newer stop request'; Source = $true; Wanted = $false }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -SourceAccepted $Source -StillWanted $Wanted
        Assert-Equal -Expected 1 -Actual $run.ExitCode
        Assert-StringEqual -Expected 'failed' -Actual $run.Result
        Assert-False $run.Active 'the shared step carries the refusal to the published marker'
        Assert-True $run.SourceChecked 'a serving daemon is checked before its outcome is published'
        Assert-StringEqual -Expected 'wait,marker' -Actual ($run.Calls -join ',')
    }

    It 'a <Key> start whose daemon serves exits 0 and confirms its operation' -ForEach @(
        @{ Key = 'stash'; Name = 'Start-StashServiceVM.ps1'; Banner = '== Stash service start: complete'; OnOutput = $true }
        @{ Key = 'pool-control'; Name = 'Start-PoolControlServiceVM.ps1'; Banner = 'The pool control service is serving on :80.'; OnOutput = $false }
        @{ Key = 'download-agent'; Name = 'Start-DownloadAgentServiceVM.ps1'; Banner = 'The download agent is serving on :80.'; OnOutput = $false }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -Endpoint 'ready'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-StringEqual -Expected "$Key|$Name" -Actual $run.Enter -Because 'the operation is recorded under the service key and the entry script''s name'
        Assert-StringEqual -Expected 'confirmed' -Actual $run.Result -Because 'the finally closes the operation once, with the part''s result'
        Assert-StringEqual -Expected 'wait,marker' -Actual ($run.Calls -join ',')
        $where = if ($OnOutput) { $run.Output } else { $run.Information }
        Assert-True (@($where | Where-Object { $_.Contains($Banner) }).Count -eq 1) "the outcome line keeps its stream; output: $($run.Output -join ' | '); information: $($run.Information -join ' | ')"
        Assert-True (@($run.Output | Where-Object { $_ -eq 'runner.service_adopted' }).Count -eq [int]$OnOutput) 'the adoption line keeps its stream'
    }

    It 'a <Key> start whose daemon never serves exits 1 after its diagnostics and fails its operation' -ForEach @(
        @{ Key = 'stash'; Name = 'Start-StashServiceVM.ps1' }
        @{ Key = 'pool-control'; Name = 'Start-PoolControlServiceVM.ps1' }
        @{ Key = 'download-agent'; Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -Endpoint 'silent'
        Assert-Equal -Expected 1 -Actual $run.ExitCode
        Assert-StringEqual -Expected 'failed' -Actual $run.Result
        Assert-StringEqual -Expected 'wait,marker,diagnostics' -Actual ($run.Calls -join ',')
    }

    It 'a <Key> start whose guest reports no address asks the guest itself and fails naming the address wait it measured' -ForEach @(
        @{ Key = 'pool-control'; Name = 'Start-PoolControlServiceVM.ps1' }
        @{ Key = 'download-agent'; Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -Address ''
        Assert-Equal -Expected 1 -Actual $run.ExitCode
        Assert-StringEqual -Expected 'failed' -Actual $run.Result
        Assert-Equal -Expected 1 -Actual $run.AddressWaits -Because 'the start asks the hypervisor for the address once'
        Assert-StringEqual -Expected 'guest,marker,diagnostics' -Actual ($run.Calls -join ',') -Because 'with no address the guest is asked directly and no daemon wait runs'
        $measured = @($run.Warnings | Where-Object { $_ -match 'no IP after \d+s' })
        Assert-Equal -Expected 1 -Actual $measured.Count -Because "the failure names the seconds the address wait took; warnings: $($run.Warnings -join ' | ')"
    }

    It 'a stash start seeds its wait from the adopted address and never asks the hypervisor for one' {
        $run = Invoke-ServiceStartFixture -Name 'Start-StashServiceVM.ps1'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-Equal -Expected 0 -Actual $run.AddressWaits -Because 'the stash part runs no shared address step'
        Assert-StringEqual -Expected '192.0.2.5' -Actual $run.WaitAddress -Because 'the readiness wait starts at the address the adoption reported'
    }

    It 'hands off the address that answered the stash readiness check' {
        $run = Invoke-ServiceStartFixture -Name 'Start-StashServiceVM.ps1' -Address '192.0.2.77'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-StringEqual -Expected '192.0.2.5' -Actual $run.WaitAddress
        Assert-StringEqual -Expected '192.0.2.77' -Actual $run.StashMarkerAddress
    }

    It 'keeps the Shared NAT forward on the ready stash address when discovery still returns the old lease' {
        $run = Invoke-ServiceStartFixture -Name 'Start-StashServiceVM.ps1' -HostType 'host.macos.utm' -NetworkMode 'Shared' `
            -BundleMode 'Shared' -Address '192.168.64.11' -ReadyAddress '192.168.64.77'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-StringEqual -Expected '192.168.64.77' -Actual $run.StashMarkerAddress
        Assert-StringEqual -Expected '192.168.64.11,192.168.64.77' -Actual ($run.StashForwardAddresses -join ',')
    }

    It 'a <Key> rebuild withdraws before it builds and ends with the builder''s code when the build fails' -ForEach @(
        @{ Key = 'stash'; Name = 'Start-StashServiceVM.ps1' }
        @{ Key = 'pool-control'; Name = 'Start-PoolControlServiceVM.ps1' }
        @{ Key = 'download-agent'; Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $built = Invoke-ServiceStartFixture -Name $Name -Endpoint 'ready' -Build 'ok'
        Assert-Equal -Expected 0 -Actual $built.ExitCode
        Assert-StringEqual -Expected 'withdraw,build,wait,marker' -Actual ($built.Calls -join ',')
        $failed = Invoke-ServiceStartFixture -Name $Name -Endpoint 'ready' -Build 'fails'
        Assert-Equal -Expected 124 -Actual $failed.ExitCode
        Assert-StringEqual -Expected 'failed' -Actual $failed.Result
        Assert-StringEqual -Expected 'withdraw,build' -Actual ($failed.Calls -join ',') -Because 'nothing is waited for or advertised after a failed build'
    }

    It 'an explicit Bridged start replaces the healthy Shared <Area> VM and releases its forwarder' -ForEach @(
        @{ Area = 'stash-service'; Name = 'Start-StashServiceVM.ps1' }
        @{ Area = 'pool-control-service'; Name = 'Start-PoolControlServiceVM.ps1' }
        @{ Area = 'download-agent-service'; Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -HostType 'host.macos.utm' -NetworkMode 'Bridged' -BundleMode 'Shared'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-StringEqual -Expected "withdraw,release-$Area,build,wait,marker" -Actual ($run.Calls -join ',')
        Assert-Equal -Expected 0 -Actual $run.AdoptionChecks -Because 'the old VM has the wrong topology even if it answers'
        Assert-True $run.Active 'a ready replacement is advertised'
    }

    It 'an explicit Shared start replaces a healthy Bridged VM and installs the new forwarder' {
        $run = Invoke-ServiceStartFixture -Name 'Start-PoolControlServiceVM.ps1' -HostType 'host.macos.utm' -NetworkMode 'Shared' -BundleMode 'Bridged'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-StringEqual -Expected 'withdraw,build,forward-pool-control-service,wait,marker' -Actual ($run.Calls -join ',')
        Assert-True $run.Active 'a ready replacement is advertised'
    }

    It '<Scenario> leaves the healthy VM eligible for adoption' -ForEach @(
        @{ Scenario = 'matching explicit Bridged mode'; HostType = 'host.macos.utm'; NetworkMode = 'Bridged'; BundleMode = 'Bridged' }
        @{ Scenario = 'automatic mode selection on macOS'; HostType = 'host.macos.utm'; NetworkMode = ''; BundleMode = 'Bridged' }
        @{ Scenario = 'an unrecognized UTM mode override'; HostType = 'host.macos.utm'; NetworkMode = 'unknown'; BundleMode = 'Bridged' }
        @{ Scenario = 'an explicit macOS mode on another host'; HostType = 'host.ubuntu.kvm'; NetworkMode = 'Bridged'; BundleMode = 'Shared' }
    ) {
        $run = Invoke-ServiceStartFixture -Name 'Start-PoolControlServiceVM.ps1' -HostType $HostType -NetworkMode $NetworkMode -BundleMode $BundleMode
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-Equal -Expected 1 -Actual $run.AdoptionChecks
        Assert-StringEqual -Expected 'wait,marker' -Actual ($run.Calls -join ',')
    }

    It 'a refused build plan keeps the prior Shared VM, advertisement and forwarder' {
        $run = Invoke-ServiceStartFixture -Name 'Start-PoolControlServiceVM.ps1' -HostType 'host.macos.utm' -NetworkMode 'Bridged' -BundleMode 'Shared' -Build 'plan-fails'
        Assert-Equal -Expected 1 -Actual $run.ExitCode
        Assert-Equal -Expected 0 -Actual $run.Calls.Count
        Assert-Equal -Expected 0 -Actual $run.AdoptionChecks
    }

    It 'a <Key> start changes nothing under -WhatIf' -ForEach @(
        @{ Key = 'stash'; Name = 'Start-StashServiceVM.ps1' }
        @{ Key = 'pool-control'; Name = 'Start-PoolControlServiceVM.ps1' }
        @{ Key = 'download-agent'; Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -Preview
        Assert-True ($null -eq $run.Enter) 'no operation is recorded'
        Assert-Equal -Expected 0 -Actual $run.Calls.Count
        Assert-StringEqual -Expected '' -Actual $run.Result
    }
}

Describe 'a start refuses without ending a caller that stops on errors' {
    # Start-Syzygy runs each start in its own session under
    # ErrorActionPreference Stop and reads a refusal from $?, so a refusal must
    # reach it as an exit code with the refusal's own error, not as a terminating
    # error that skips the exit and reaches only Start-Syzygy's catch.
    It '<Name> refuses <Case> with exit 1, and the caller goes on' -ForEach @(
        @{ Name = 'Start-StashServiceVM.ps1'; Case = 'an invalid VM name'; Refusal = ''; VMName = 'bad name!'; HostSideProof = $false; Message = "Invalid VMName 'bad name!'"; Enter = ''; Result = '' }
        @{ Name = 'Start-StashServiceVM.ps1'; Case = 'a start it cannot record'; Refusal = 'operation'; VMName = ''; HostSideProof = $false; Message = 'refused by fixture'; Enter = 'stash|Start-StashServiceVM.ps1'; Result = '' }
        @{ Name = 'Start-StashServiceVM.ps1'; Case = 'storage that is not configured'; Refusal = 'storage'; VMName = ''; HostSideProof = $false; Message = 'requires the stash storage to be configured'; Enter = 'stash|Start-StashServiceVM.ps1'; Result = 'failed' }
        @{ Name = 'Start-StashServiceVM.ps1'; Case = 'a NAS password that is not stored'; Refusal = 'credential'; VMName = ''; HostSideProof = $false; Message = 'has NO password stored in the vault'; Enter = 'stash|Start-StashServiceVM.ps1'; Result = 'failed' }
        @{ Name = 'Start-StashServiceVM.ps1'; Case = 'a missing VM builder'; Refusal = 'builder'; VMName = ''; HostSideProof = $false; Message = 'New-VM.ps1 not found for test.host'; Enter = 'stash|Start-StashServiceVM.ps1'; Result = 'failed' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Case = 'no runtime directory'; Refusal = 'runtime'; VMName = ''; HostSideProof = $false; Message = 'No runtime dir (YURUNA_RUNTIME_DIR).'; Enter = ''; Result = '' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Case = 'a start it cannot record'; Refusal = 'operation'; VMName = ''; HostSideProof = $false; Message = 'refused by fixture'; Enter = 'pool-control|Start-PoolControlServiceVM.ps1'; Result = '' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Case = 'storage that is not configured'; Refusal = 'storage'; VMName = ''; HostSideProof = $false; Message = 'requires the pool storage to be configured'; Enter = 'pool-control|Start-PoolControlServiceVM.ps1'; Result = 'failed' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Case = 'no runtime directory for the host-side proof'; Refusal = 'runtime'; VMName = ''; HostSideProof = $true; Message = 'No runtime dir (YURUNA_RUNTIME_DIR).'; Enter = ''; Result = '' }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; Case = 'a host-side proof it cannot record'; Refusal = 'operation'; VMName = ''; HostSideProof = $true; Message = 'refused by fixture'; Enter = 'pool-control|Start-PoolControlServiceVM.ps1'; Result = '' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Case = 'an invalid VM name'; Refusal = ''; VMName = 'bad name!'; HostSideProof = $false; Message = "Invalid VMName 'bad name!'"; Enter = ''; Result = '' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Case = 'no runtime directory'; Refusal = 'runtime'; VMName = ''; HostSideProof = $false; Message = 'No runtime dir (YURUNA_RUNTIME_DIR).'; Enter = ''; Result = '' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Case = 'a NAS password that is not stored'; Refusal = 'credential'; VMName = ''; HostSideProof = $false; Message = 'has NO password stored in the vault'; Enter = 'download-agent|Start-DownloadAgentServiceVM.ps1'; Result = 'failed' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Case = 'an images share that is not configured'; Refusal = 'images-config'; VMName = ''; HostSideProof = $false; Message = 'requires the images share'; Enter = 'download-agent|Start-DownloadAgentServiceVM.ps1'; Result = 'failed' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Case = 'an images password that is not stored'; Refusal = 'images-credential'; VMName = ''; HostSideProof = $false; Message = "The images share '//nas/share/yuruna.images' has no stored credential"; Enter = 'download-agent|Start-DownloadAgentServiceVM.ps1'; Result = 'failed' }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -Refusal $Refusal -VMName $VMName -HostSideProof:$HostSideProof -CallerStops
        Assert-StringEqual -Expected '' -Actual $run.Threw -Because 'the refusal is a non-terminating error, so it does not end the caller'
        Assert-True $run.AfterCall 'the statement after the call runs'
        Assert-False $run.Succeeded 'the caller reads the failure from $?'
        Assert-Equal -Expected 1 -Actual $run.ExitCode
        Assert-Equal -Expected 1 -Actual @($run.Errors | Where-Object { $_.Contains($Message) }).Count -Because "the refusal names its reason once; errors: $($run.Errors -join ' | ')"
        Assert-StringEqual -Expected $Enter -Actual $run.Enter -Because 'the refusal comes at its own step'
        Assert-StringEqual -Expected $Result -Actual $run.Result -Because 'only a start that recorded its intent closes it, as failed'
        Assert-Equal -Expected 0 -Actual $run.Calls.Count -Because 'a refusal builds, waits for and advertises nothing'
    }

    It 'a <Key> start whose daemon serves still exits 0 and confirms its operation under a caller that stops on errors' -ForEach @(
        @{ Key = 'stash'; Name = 'Start-StashServiceVM.ps1' }
        @{ Key = 'pool-control'; Name = 'Start-PoolControlServiceVM.ps1' }
        @{ Key = 'download-agent'; Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $run = Invoke-ServiceStartFixture -Name $Name -Endpoint 'ready' -CallerStops
        Assert-StringEqual -Expected '' -Actual $run.Threw
        Assert-True $run.AfterCall 'the statement after the call runs'
        Assert-True $run.Succeeded 'the caller reads the success from $?'
        Assert-Equal -Expected 0 -Actual $run.ExitCode
        Assert-StringEqual -Expected 'confirmed' -Actual $run.Result
        Assert-Equal -Expected 0 -Actual @($run.Errors).Count -Because ($run.Errors -join ' | ')
    }

    It 'reports a failed images mount while still advertising the download agent diagnostics' {
        $run = Invoke-ServiceStartFixture -Name 'Start-DownloadAgentServiceVM.ps1' -Endpoint 'images-offline'
        Assert-Equal -Expected 1 -Actual $run.ExitCode
        Assert-StringEqual -Expected 'failed' -Actual $run.Result
        Assert-True $run.Active 'the diagnostic endpoint is reachable'
        ($run.Warnings -join "`n") | Should -Match '/mnt/yuruna-images is unavailable'
    }
}

Describe 'the framework-source gate answers a refusal instead of throwing it' {
    It 'returns $false with one non-terminating error in a session that stops on errors, and $true with a warning for -AllowMirrorSource' {
        $repo = Join-Path $TestDrive 'framework-source'
        $null = New-Item -ItemType Directory -Force -Path $repo
        $driver = {
            param($ModulePath, $RepoRoot)
            # Global, as a pwsh -File launch of Start-Syzygy makes it: a module
            # function follows the session's preference, not its caller's.
            $ErrorActionPreference = 'Stop'
            Import-Module -Name $ModulePath -Force -DisableNameChecking
            $row = [ordered]@{ Expected = ''; Refused = @(); RefusalErrors = @(); Allowed = @(); AllowedErrors = 0; AllowedWarnings = 0; Threw = '' }
            $row.Expected = & (Get-Module Test.FrameworkSource) { Format-YurunaOperatorMessage -Key 'runner.operator_090a0a742ee6d009' -Arguments @{ serviceLabel = 'stash-service' } }
            try {
                $records = @(Assert-GuestFrameworkSource -RepoRoot $RepoRoot -StatusDecision $null -ServiceLabel 'stash-service' 2>&1 6>$null)
                $row.Refused = @($records | Where-Object { $_ -is [bool] })
                $row.RefusalErrors = @($records | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
                $warned = $null
                $records = @(Assert-GuestFrameworkSource -RepoRoot $RepoRoot -StatusDecision @{ ShouldStart = $false; Port = 8080 } -ServiceLabel 'stash-service' `
                        -AllowMirrorSource -WarningVariable warned -WarningAction SilentlyContinue 2>&1 6>$null)
                $row.Allowed = @($records | Where-Object { $_ -is [bool] })
                $row.AllowedErrors = @($records | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count
                $row.AllowedWarnings = @($warned).Count
            } catch { $row.Threw = $_.Exception.Message }
            [pscustomobject]$row
        }
        $shell = [PowerShell]::Create()
        try {
            [void]$shell.AddScript($driver.ToString()).AddArgument((Join-Path $PSScriptRoot 'Test.FrameworkSource.psm1')).AddArgument($repo)
            $row = @($shell.Invoke()) | Select-Object -Last 1
            if (-not $row) { throw "The framework-source driver failed: $($shell.Streams.Error | Select-Object -First 1)" }
        } finally {
            $shell.Dispose()
        }
        Assert-StringEqual -Expected '' -Actual $row.Threw -Because 'the refusal is answered, not thrown, so the start can exit with its code'
        Assert-StringEqual -Expected 'False' -Actual (@($row.Refused) -join ',') -Because 'a guest that could only reach the public mirror is refused'
        Assert-StringEqual -Expected $row.Expected -Actual (@($row.RefusalErrors) -join ' | ') -Because 'the refusal is one non-terminating error with the catalog text'
        Assert-StringEqual -Expected 'True' -Actual (@($row.Allowed) -join ',') -Because '-AllowMirrorSource accepts the mirror'
        Assert-Equal -Expected 0 -Actual $row.AllowedErrors
        Assert-Equal -Expected 1 -Actual $row.AllowedWarnings -Because 'accepting the mirror is said in one warning'
    }

    It 'passes -ErrorAction Continue to every Write-Error it answers with a return' {
        $module = Get-YurunaTestFileAst -Path (Join-Path $PSScriptRoot 'Test.FrameworkSource.psm1')
        $reports = @($module.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Error' }, $true))
        Assert-True ($reports.Count -ge 1) 'the module still reports its refusal with Write-Error'
        $found = foreach ($command in $reports) {
            $statement = $command.Parent
            $block = $statement.Parent
            if ($block -isnot [System.Management.Automation.Language.StatementBlockAst] -and $block -isnot [System.Management.Automation.Language.NamedBlockAst]) { continue }
            $statements = @($block.Statements)
            $at = [array]::IndexOf($statements, $statement)
            if ($at -lt 0 -or $at + 1 -ge $statements.Count -or $statements[$at + 1] -isnot [System.Management.Automation.Language.ReturnStatementAst]) { continue }
            if ((Get-NamedArgumentText -CommandAst $command -ParameterName 'ErrorAction') -ne 'Continue') { "line $($command.Extent.StartLineNumber): $($command.Extent.Text)" }
        }
        Assert-NoFinding -Findings @($found) -Because 'a module function reads the session''s preference, and under a global ErrorActionPreference Stop a bare Write-Error throws instead of returning'
    }
}

Describe 'a start in a process of its own refuses with exit 1, whatever the preference of its caller' {
    BeforeAll {
        $script:StartTree = New-StartScriptTree -Root (Join-Path $TestDrive 'start-tree')
    }

    It '<Script> refuses <Case>' -ForEach @(
        @{ Script = 'Start-StashServiceVM.ps1'; Case = 'an invalid VM name'; Arguments = '-VMName ''bad name!'' -Confirm:$false'; FixtureCase = ''; Message = "Invalid VMName 'bad name!'" }
        @{ Script = 'Start-StashServiceVM.ps1'; Case = 'a start it cannot record'; Arguments = '-Confirm:$false'; FixtureCase = 'operation'; Message = 'refused by fixture' }
        @{ Script = 'Start-StashServiceVM.ps1'; Case = 'storage that is not configured'; Arguments = '-Confirm:$false'; FixtureCase = 'storage'; Message = "requires the stash storage to be configured (isolated from the pool):`nset networkStorage.stashStorageNetworkPath" }
        @{ Script = 'Start-StashServiceVM.ps1'; Case = 'a framework source the guest cannot fetch'; Arguments = '-Confirm:$false'; FixtureCase = 'source'; Message = 'runner.operator_090a0a742ee6d009 serviceLabel=stash-service' }
        @{ Script = 'Start-PoolControlServiceVM.ps1'; Case = 'no runtime directory'; Arguments = '-Confirm:$false'; FixtureCase = 'runtime'; Message = 'No runtime dir (YURUNA_RUNTIME_DIR).' }
        @{ Script = 'Start-PoolControlServiceVM.ps1'; Case = 'a framework source the guest cannot fetch'; Arguments = '-Confirm:$false'; FixtureCase = 'source'; Message = 'runner.operator_090a0a742ee6d009 serviceLabel=pool-control-service' }
        @{ Script = 'Start-PoolControlServiceVM.ps1'; Case = 'a host-side proof it cannot record'; Arguments = '-HostSideProof -Confirm:$false'; FixtureCase = 'operation'; Message = 'refused by fixture' }
        @{ Script = 'Start-DownloadAgentServiceVM.ps1'; Case = 'storage that is not configured'; Arguments = '-Confirm:$false'; FixtureCase = 'storage'; Message = "requires the pool storage to be configured:`nset networkStorage.poolStorageNetworkPath" }
    ) {
        foreach ($callerStops in $false, $true) {
            $caller = if ($callerStops) { 'a caller that stops on errors' } else { 'a caller with the default preference' }
            $run = Invoke-StartScriptProcess -Root $script:StartTree -Script $Script -Arguments $Arguments -Case $FixtureCase -CallerStops:$callerStops
            $seen = "output: $($run.Output -join ' | '); error: $($run.Error)"
            Assert-Equal -Expected 1 -Actual $run.ExitCode -Because "under $caller; $seen"
            Assert-True ($run.Error.Contains($Message)) "the refusal reaches stderr as written, line breaks included, under $caller; $seen"
            Assert-True ($run.Output -contains 'after-call:ok=False;code=1') "under $caller the statement after the call runs and reads the failure; $seen"
        }
    }
}
