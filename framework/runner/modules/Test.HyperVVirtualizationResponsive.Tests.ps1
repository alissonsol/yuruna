<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42d7e0b4-3a91-4c6f-8b25-1e9d6f4a7c80
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test hyper-v vmms dism responsive start-if-stopped host-repair pester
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
    The Hyper-V driver's bounded probe, the bounded DISM feature read,
    Assert-HyperVEnabled over it, the vmms rung-2 action, and the rule that a
    provider failure never reads as an absent VM.
.DESCRIPTION
    Runs on any host. Every native call goes through a module-scoped mock of
    Invoke-BoundedNativeCommand that answers as the probe child, the service
    child, the start child or dism.exe would; Hyper-V cmdlets are module-scoped
    mocks over a stub module that throws on any unexpected live call; time is an
    injected clock advanced by a mocked Start-Sleep. Nothing here starts a
    service or touches a VM.
#>

BeforeAll {
    $here     = Split-Path -Parent $PSCommandPath
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Get-Module -Name 'Yuruna.Host', 'default' -All | Remove-Module -Force -ErrorAction SilentlyContinue

    $script:HyperVStub = $null
    if (-not (Get-Command 'Hyper-V\Get-VM' -ErrorAction SilentlyContinue)) {
        $script:HyperVStub = New-Module -Name 'Hyper-V' -ScriptBlock {
            function Get-VM {
                <# .SYNOPSIS
                    Stub VM query; every test replaces it with a mock. #>
                [CmdletBinding()] param([string[]]$Name) throw "Unexpected live VM query: $Name"
            }
            function Stop-VM {
                <# .SYNOPSIS
                    Stub VM stop that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$Name, [switch]$Force, [switch]$TurnOff)
                if ($PSCmdlet.ShouldProcess($Name)) { throw "Unexpected live VM stop: $Name $Force $TurnOff" }
            }
            function Remove-VM {
                <# .SYNOPSIS
                    Stub VM removal that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$Name, [switch]$Force)
                if ($PSCmdlet.ShouldProcess($Name)) { throw "Unexpected live VM removal: $Name $Force" }
            }
            function Rename-VM {
                <# .SYNOPSIS
                    Stub VM rename that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$Name, [string]$NewName)
                if ($PSCmdlet.ShouldProcess($Name)) { throw "Unexpected live VM rename: $Name $NewName" }
            }
            function Get-VMHost {
                <# .SYNOPSIS
                    Stub host query; tests mock it. #>
                [CmdletBinding()] param() throw 'Unexpected live host query.'
            }
            function Get-VMNetworkAdapter {
                <# .SYNOPSIS
                    Stub adapter query; tests mock it. #>
                [CmdletBinding()] param([string]$VMName) throw "Unexpected live adapter query: $VMName"
            }
            function Set-VMNetworkAdapter {
                <# .SYNOPSIS
                    Stub adapter change that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VMNetworkAdapter, [string]$StaticMacAddress)
                process { if ($PSCmdlet.ShouldProcess("$VMNetworkAdapter")) { throw "Unexpected live adapter change: $StaticMacAddress" } }
            }
            function Move-VMStorage {
                <# .SYNOPSIS
                    Stub storage move that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$VMName, [string]$DestinationStoragePath)
                if ($PSCmdlet.ShouldProcess($VMName)) { throw "Unexpected live storage move: $DestinationStoragePath" }
            }
            function Get-VMCheckpoint {
                <# .SYNOPSIS
                    Stub checkpoint query; tests mock it. #>
                [CmdletBinding()] param([string]$VMName, [string]$Name) throw "Unexpected live checkpoint query: $VMName $Name"
            }
            function Remove-VMCheckpoint {
                <# .SYNOPSIS
                    Stub checkpoint removal that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$VMName, [string]$Name)
                if ($PSCmdlet.ShouldProcess($VMName)) { throw "Unexpected live checkpoint removal: $Name" }
            }
            function Checkpoint-VM {
                <# .SYNOPSIS
                    Stub checkpoint creation that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$Name, [string]$SnapshotName, [switch]$Passthru)
                if ($PSCmdlet.ShouldProcess($Name)) { throw "Unexpected live checkpoint creation: $SnapshotName $Passthru" }
            }
            function Restore-VMCheckpoint {
                <# .SYNOPSIS
                    Stub checkpoint restore that refuses to run. #>
                [CmdletBinding(SupportsShouldProcess)] param([string]$VMName, [string]$Name)
                if ($PSCmdlet.ShouldProcess($VMName)) { throw "Unexpected live checkpoint restore: $Name" }
            }
            Export-ModuleMember -Function Get-VM, Stop-VM, Remove-VM, Rename-VM, Get-VMHost, Get-VMNetworkAdapter, Set-VMNetworkAdapter, Move-VMStorage, Get-VMCheckpoint, Remove-VMCheckpoint, Checkpoint-VM, Restore-VMCheckpoint
        }
        Import-Module $script:HyperVStub -Global
    }

    # Get-Service exists only on Windows; Assert-HyperVEnabled's in-process
    # read is mocked, and Pester can only mock a command that resolves.
    $script:ServiceStub = $false
    if (-not (Get-Command -Name 'Get-Service' -ErrorAction SilentlyContinue)) {
        $script:ServiceStub = $true
        function global:Get-Service {
            <# .SYNOPSIS
                Stub service query; tests mock it. #>
            [CmdletBinding()] param([string[]]$Name) throw "Unexpected live service query: $Name"
        }
    }
    # Get-CimInstance exists only on Windows; the checkpoint record read is mocked.
    $script:CimStub = $false
    if (-not (Get-Command -Name 'Get-CimInstance' -ErrorAction SilentlyContinue)) {
        $script:CimStub = $true
        function global:Get-CimInstance {
            <# .SYNOPSIS
                Stub CIM query; tests mock it. #>
            [CmdletBinding()] param([string]$Namespace, [string]$ClassName, [string]$Filter) throw "Unexpected live CIM query: $Namespace $ClassName $Filter"
        }
    }

    $script:DriverPath = Join-Path $repoRoot 'framework/host/windows.hyper-v/modules/Yuruna.Host.psm1'
    Import-Module $script:DriverPath -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
    $script:Module = Get-Module Yuruna.Host
    # A lifecycle cmdlet runs in a child pwsh on a host; here it runs in this
    # runspace, where the module-scoped Hyper-V mocks answer it.
    Mock -ModuleName Yuruna.Host Invoke-HyperVBoundedCall {
        try { @{ TimedOut = $false; Error = $null; Output = @(& $ScriptBlock @ArgumentList) } }
        catch { @{ TimedOut = $false; Error = $_; Output = @() } }
    }
    $script:ProbeScript   = & $script:Module { $script:HyperVProbeScript }
    $script:ServiceScript = & $script:Module { $script:HyperVServiceScript }
    $script:StartScript   = & $script:Module { $script:HyperVStartScript }
    $script:TempRoot = New-YurunaTestTempDir -Prefix 'yrn-hyperv'

    function New-NativeResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Builds an in-memory fixture result.')]
        param([int]$ExitCode = 0, [string]$StdOut = '', [string]$StdErr = '', [switch]$TimedOut, [switch]$NotStarted, [switch]$Undrained)
        $code = if ($NotStarted) { -1 } elseif ($TimedOut) { 124 } else { $ExitCode }
        return @{ ExitCode = $code; StdOut = $StdOut; StdErr = $StdErr; TimedOut = [bool]$TimedOut; Started = -not $NotStarted
            DrainTimedOut = [bool]$Undrained; KillFailed = $false; OutputTruncated = $false; ElapsedMs = 4 }
    }

    function New-DismResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: builds or resets in-memory fixture state only.')]
        param([string]$State)
        return New-NativeResult -StdOut "Deployment Image Servicing and Management tool`r`nVersion: 10.0`r`n`r`nFeature Information:`r`n`r`nFeature Name : Microsoft-Hyper-V-All`r`nDisplay Name : Hyper-V`r`nState : $State`r`nRestart Required : Possible`r`n"
    }

    function New-ServiceResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: builds or resets in-memory fixture state only.')]
        param([string]$Status, [string]$Start = 'Automatic')
        if ($Status -eq 'Missing') { return (New-NativeResult -ExitCode 2 -StdOut "yuruna-probe service=Missing`n") }
        return (New-NativeResult -StdOut "yuruna-probe service=$Status`nyuruna-probe start=$Start`n")
    }

    function Invoke-HyperVFixtureNative {
        param([string]$FilePath, [string[]]$ArgumentList, [int]$TimeoutSeconds)
        $remaining = if ($script:Deadline) { Get-YurunaDeadlineRemainingMs -Deadline $script:Deadline } else { [long]::MaxValue }
        $leaf = Split-Path -Leaf ($FilePath -replace '\\', '/')
        $body = [string]@($ArgumentList)[-1]
        $kind = if ($leaf -eq 'dism.exe') { 'dism' }
            elseif ($body -ceq $script:ProbeScript) { 'probe' }
            elseif ($body -ceq $script:ServiceScript) { 'service' }
            elseif ($body -ceq $script:StartScript) { 'start' }
            else { 'other' }
        $script:Calls.Add([pscustomobject]@{ Kind = $kind; FilePath = $FilePath; Argv = [string[]]@($ArgumentList); TimeoutSeconds = $TimeoutSeconds; RemainingMs = $remaining })
        switch ($kind) {
            'dism'    { return (& $script:OnDism) }
            'probe'   { return (& $script:OnProbe) }
            'service' { return (& $script:OnService) }
            'start'   { return (& $script:OnStart) }
        }
        throw "unexpected native call: $FilePath $($ArgumentList -join ' ')"
    }

    function Get-FixtureCall {
        param([string]$Kind)
        return @($script:Calls | Where-Object { $_.Kind -eq $Kind })
    }

    function Reset-HyperVFixture {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: builds or resets in-memory fixture state only.')]
        param()
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Tick = [long]7000000
        $script:Deadline = New-YurunaDeadline -TotalMs 120000 -ClockTicks { $script:Tick }
        $script:Elevated = $true
        $script:OnDism = { New-DismResult -State 'Enabled' }
        $script:OnProbe = { New-NativeResult -StdOut "yuruna-probe service=Running`nyuruna-probe start=Automatic`nyuruna-probe module=loaded`nyuruna-probe provider=ok`n" }
        $script:ServiceQueue = [System.Collections.Generic.Queue[object]]::new()
        $script:LastService = New-ServiceResult -Status 'Running'
        $script:OnService = {
            if ($script:ServiceQueue.Count -gt 0) { $script:LastService = $script:ServiceQueue.Dequeue() }
            $script:LastService
        }
        $script:OnStart = { New-NativeResult }
    }

    function Set-ServiceSequence {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: builds or resets in-memory fixture state only.')]
        param([object[]]$Result)
        $script:ServiceQueue.Clear()
        foreach ($item in $Result) { $script:ServiceQueue.Enqueue($item) }
    }
}

AfterAll {
    Remove-YurunaTestTempDir $script:TempRoot
    Get-Module -Name 'Yuruna.Host' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    if ($script:HyperVStub) { Remove-Module -ModuleInfo $script:HyperVStub -Force -ErrorAction SilentlyContinue }
    if ($script:ServiceStub) { Remove-Item -Path 'Function:\Get-Service' -ErrorAction SilentlyContinue }
    if ($script:CimStub) { Remove-Item -Path 'Function:\Get-CimInstance' -ErrorAction SilentlyContinue }
}

Describe 'Hyper-V probe child scripts' {
    It 'parse cleanly and use no double quotes, so they cross the command line unaltered' {
        foreach ($text in @($script:ProbeScript, $script:ServiceScript, $script:StartScript)) {
            $errors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errors)
            @($errors).Count | Should -Be 0
            $text | Should -Not -Match '"'
        }
        $script:ProbeScript | Should -Match 'Import-Module Hyper-V -ErrorAction Stop'
        $script:ProbeScript | Should -Match 'Hyper-V\\Get-VM -ErrorAction Stop'
        $script:StartScript | Should -Match 'Start-Service -Name vmms'
    }

    It 'speaks the yuruna-probe line protocol in a real child pwsh' -Tag 'Host:linux,macos' {
        if ($IsWindows) { Set-ItResult -Skipped -Because 'on Windows the child would query the real service'; return }
        # Off Windows, Get-Service does not exist, which the child reports
        # through the same ObjectNotFound path a missing vmms takes.
        $real = Invoke-BoundedNativeCommand -FilePath (Get-PwshApplicationPath) `
            -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $script:ProbeScript) -TimeoutSeconds 60
        $real.Started | Should -BeTrue
        $real.ExitCode | Should -Be 2
        @(([string]$real.StdOut).Trim() -split '\r?\n') | Should -Be @('yuruna-probe service=Missing')
    }
}

Describe 'Invoke-VirtualizationProbe (Hyper-V)' {
    BeforeEach {
        Reset-HyperVFixture
        Mock -ModuleName Yuruna.Host Invoke-BoundedNativeCommand {
            Invoke-HyperVFixtureNative -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
        }
        Mock -ModuleName Yuruna.Host Test-AdministratorAccess { $script:Elevated }
    }

    It 'returns a schema-1 record with every Windows evidence key on the healthy path, and never runs DISM there' {
        $r = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $r.PSObject.TypeNames | Should -Contain 'Yuruna.VirtualizationProbe'
        $r.schemaVersion | Should -Be 1
        $r.hostPlatform | Should -Be 'host.windows.hyper-v'
        $r.state | Should -Be 'Responsive'
        $r.reason | Should -Be 'responsive'
        $r.corroborated | Should -BeFalse
        foreach ($key in 'serviceStatus', 'serviceStartType', 'featureState', 'featureProbe', 'providerModule', 'elevated', 'exitCode', 'drainTimedOut', 'outputTruncated') {
            $r.evidence.PSObject.Properties.Name | Should -Contain $key
        }
        $r.evidence.serviceStatus | Should -Be 'Running'
        $r.evidence.serviceStartType | Should -Be 'Automatic'
        $r.evidence.featureState | Should -Be 'NotProbed'
        $r.evidence.providerModule | Should -Be 'loaded'
        $r.evidence.elevated | Should -BeTrue
        (Get-FixtureCall 'dism').Count | Should -Be 0
    }

    It 'launches one bounded -NonInteractive child that imports Hyper-V explicitly' {
        $null = Invoke-VirtualizationProbe -TimeoutSeconds 9
        $probe = Get-FixtureCall 'probe'
        $probe.Count | Should -Be 1
        $probe[0].Argv[0..3] | Should -Be @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command')
        $probe[0].Argv[4] | Should -Match 'Import-Module Hyper-V'
        $probe[0].Argv[4] | Should -Match 'Hyper-V\\Get-VM'
        $probe[0].TimeoutSeconds | Should -Be 9
    }

    It 'classifies <Case> as <State>/<Reason>' -ForEach @(
        @{ Case = 'an unlaunchable child'; State = 'Undetermined'; Reason = 'missing-client'; Probe = { New-NativeResult -NotStarted }; Dism = 'Enabled' }
        @{ Case = 'a timeout after module=loaded'; State = 'Unresponsive'; Reason = 'timeout'; Probe = { New-NativeResult -TimedOut -StdOut "yuruna-probe service=Running`nyuruna-probe start=Automatic`nyuruna-probe module=loaded`n" }; Dism = 'Enabled' }
        @{ Case = 'a timeout during the first Hyper-V module load'; State = 'Undetermined'; Reason = 'timeout'; Probe = { New-NativeResult -TimedOut -StdOut "yuruna-probe service=Running`nyuruna-probe start=Automatic`n" }; Dism = 'Enabled' }
        @{ Case = 'a timeout before the child printed anything'; State = 'Undetermined'; Reason = 'timeout'; Probe = { New-NativeResult -TimedOut }; Dism = 'Enabled' }
        @{ Case = 'exit 0 with undrained output'; State = 'Undetermined'; Reason = 'invalid-response'; Probe = { New-NativeResult -Undrained -StdOut "yuruna-probe provider=ok`n" }; Dism = 'Enabled' }
        @{ Case = 'exit 0 without provider=ok'; State = 'Undetermined'; Reason = 'invalid-response'; Probe = { New-NativeResult -StdOut "yuruna-probe service=Running`n" }; Dism = 'Enabled' }
        @{ Case = 'vmms missing with the feature disabled'; State = 'Undetermined'; Reason = 'missing-client'; Probe = { New-NativeResult -ExitCode 2 -StdOut "yuruna-probe service=Missing`n" }; Dism = 'Disabled' }
        @{ Case = 'vmms Stopped with the feature Enabled'; State = 'Unresponsive'; Reason = 'app-stopped'; Probe = { New-NativeResult -ExitCode 5 -StdOut "yuruna-probe service=Stopped`nyuruna-probe start=Manual`n" }; Dism = 'Enabled' }
        @{ Case = 'vmms Stopped with the feature Disabled'; State = 'Undetermined'; Reason = 'missing-client'; Probe = { New-NativeResult -ExitCode 5 -StdOut "yuruna-probe service=Stopped`nyuruna-probe start=Manual`n" }; Dism = 'Disabled' }
        @{ Case = 'vmms Stopped with the feature Enable Pending'; State = 'Undetermined'; Reason = 'missing-client'; Probe = { New-NativeResult -ExitCode 5 -StdOut "yuruna-probe service=Stopped`nyuruna-probe start=Manual`n" }; Dism = 'Enable Pending' }
        @{ Case = 'vmms StopPending'; State = 'Undetermined'; Reason = 'provider-error'; Probe = { New-NativeResult -ExitCode 5 -StdOut "yuruna-probe service=StopPending`nyuruna-probe start=Automatic`n" }; Dism = 'Enabled' }
        @{ Case = 'the Hyper-V module missing'; State = 'Undetermined'; Reason = 'missing-client'; Probe = { New-NativeResult -ExitCode 3 -StdOut "yuruna-probe service=Running`nyuruna-probe module=missing`n" }; Dism = 'Enabled' }
        @{ Case = 'a PermissionDenied category with a non-English message'; State = 'Undetermined'; Reason = 'permission-denied'; Probe = { New-NativeResult -ExitCode 4 -StdOut "yuruna-probe service=Running`nyuruna-probe module=loaded`nyuruna-probe error-category=PermissionDenied`n" -StdErr 'Zugriff verweigert.' }; Dism = 'Enabled' }
        @{ Case = 'access-denied wording under another category'; State = 'Undetermined'; Reason = 'permission-denied'; Probe = { New-NativeResult -ExitCode 4 -StdOut "yuruna-probe error-category=InvalidOperation`n" -StdErr 'Access is denied.' }; Dism = 'Enabled' }
        @{ Case = 'any other provider failure'; State = 'Undetermined'; Reason = 'provider-error'; Probe = { New-NativeResult -ExitCode 4 -StdOut "yuruna-probe error-category=InvalidOperation`n" -StdErr 'The operation failed.' }; Dism = 'Enabled' }
        @{ Case = 'a service query failure'; State = 'Undetermined'; Reason = 'provider-error'; Probe = { New-NativeResult -ExitCode 6 -StdOut "yuruna-probe service=Unknown`n" }; Dism = 'Enabled' }
        @{ Case = 'an unexpected exit code'; State = 'Undetermined'; Reason = 'invalid-response'; Probe = { New-NativeResult -ExitCode 9 }; Dism = 'Enabled' }
    ) {
        $script:OnProbe = $Probe
        $script:DismState = $Dism
        $script:OnDism = { New-DismResult -State $script:DismState }
        $r = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $r.state | Should -Be $State
        $r.reason | Should -Be $Reason
    }

    It 'keeps a missing vmms and a stopped vmms apart in state, reason and feature evidence' {
        $script:OnProbe = { New-NativeResult -ExitCode 2 -StdOut "yuruna-probe service=Missing`n" }
        $script:OnDism = { New-DismResult -State 'Disabled' }
        $missing = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $script:OnProbe = { New-NativeResult -ExitCode 5 -StdOut "yuruna-probe service=Stopped`nyuruna-probe start=Manual`n" }
        $script:OnDism = { New-DismResult -State 'Enabled' }
        $stopped = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $missing.reason | Should -Not -Be 'app-stopped'
        $missing.state | Should -Not -Be $stopped.state
        $missing.evidence.featureState | Should -Be 'Disabled'
        $missing.evidence.serviceStatus | Should -Be 'Missing'
        $stopped.evidence.featureState | Should -Be 'Enabled'
        $stopped.evidence.serviceStatus | Should -Be 'Stopped'
    }

    It 'reports the running-but-unresponsive VMMS case with its service evidence' {
        $script:OnProbe = { New-NativeResult -TimedOut -StdOut "yuruna-probe service=Running`nyuruna-probe start=Automatic`nyuruna-probe module=loaded`n" }
        $r = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $r.state | Should -Be 'Unresponsive'
        $r.timedOut | Should -BeTrue
        $r.evidence.serviceStatus | Should -Be 'Running'
    }

    It 'reads a timeout during a slow first module load as Undetermined/timeout, still flagged timedOut' {
        $script:OnProbe = { New-NativeResult -TimedOut -StdOut "yuruna-probe service=Running`nyuruna-probe start=Automatic`n" }
        $r = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $r.state | Should -Be 'Undetermined'
        $r.reason | Should -Be 'timeout'
        $r.timedOut | Should -BeTrue
        $r.evidence.providerModule | Should -Be 'not-probed'
        $r.evidence.serviceStatus | Should -Be 'Running'
        (Get-FixtureCall 'dism').Count | Should -Be 0
    }

    It 'reports permission-denied when DISM needs elevation to explain a stopped vmms' {
        $script:OnProbe = { New-NativeResult -ExitCode 5 -StdOut "yuruna-probe service=Stopped`nyuruna-probe start=Manual`n" }
        $script:OnDism = { New-NativeResult -ExitCode 740 -StdOut 'Error: 740 Elevated permissions are required to run DISM.' }
        $r = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $r.reason | Should -Be 'permission-denied'
        $r.evidence.featureProbe | Should -Be 'not-elevated'
    }

    It 'never throws: an internal fault becomes Undetermined/provider-error' {
        $script:OnProbe = { throw 'probe plumbing exploded' }
        $r = Invoke-VirtualizationProbe -Deadline $script:Deadline
        $r.state | Should -Be 'Undetermined'
        $r.reason | Should -Be 'provider-error'
        $r.diagnostic | Should -Match 'probe plumbing exploded'
    }

    It 'makes no call when the shared deadline is exhausted' {
        $r = Invoke-VirtualizationProbe -Deadline (New-YurunaDeadline -TotalMs 300 -ClockTicks { $script:Tick })
        $r.reason | Should -Be 'deadline-exhausted'
        $r.deadlineExhausted | Should -BeTrue
        $r.started | Should -BeFalse
        $script:Calls.Count | Should -Be 0
    }
}

Describe 'Get-HyperVFeatureState -- bounded DISM' {
    BeforeEach {
        Reset-HyperVFixture
        Mock -ModuleName Yuruna.Host Invoke-BoundedNativeCommand {
            Invoke-HyperVFixtureNative -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
        }
    }

    It 'maps <Case> to <State>/<Probe>' -ForEach @(
        @{ Case = 'Enabled'; Result = { New-DismResult -State 'Enabled' }; State = 'Enabled'; Probe = 'ok' }
        @{ Case = 'Disabled'; Result = { New-DismResult -State 'Disabled' }; State = 'Disabled'; Probe = 'ok' }
        @{ Case = 'Enable Pending'; Result = { New-DismResult -State 'Enable Pending' }; State = 'EnablePending'; Probe = 'ok' }
        @{ Case = 'Disable Pending'; Result = { New-DismResult -State 'Disable Pending' }; State = 'DisablePending'; Probe = 'ok' }
        @{ Case = 'Disabled with Payload Removed'; Result = { New-DismResult -State 'Disabled with Payload Removed' }; State = 'Disabled'; Probe = 'ok' }
        @{ Case = '0x800f080c'; Result = { New-NativeResult -ExitCode -2146498548 -StdOut "Error: 0x800f080c`r`n`r`nFeature name Microsoft-Hyper-V-All is unknown." }; State = 'Unavailable'; Probe = 'unknown-to-sku' }
        @{ Case = 'exit 740'; Result = { New-NativeResult -ExitCode 740 -StdOut 'Error: 740 Elevated permissions are required to run DISM.' }; State = 'Unknown'; Probe = 'not-elevated' }
        @{ Case = 'a timeout'; Result = { New-NativeResult -TimedOut }; State = 'Unknown'; Probe = 'timeout' }
        @{ Case = 'a missing dism.exe'; Result = { New-NativeResult -NotStarted }; State = 'Unknown'; Probe = 'missing-client' }
        @{ Case = 'another failure'; Result = { New-NativeResult -ExitCode 87 -StdOut 'Error: 87 The parameter is incorrect.' }; State = 'Unknown'; Probe = 'provider-error' }
        @{ Case = 'no state line'; Result = { New-NativeResult -StdOut 'Deployment Image Servicing and Management tool' }; State = 'Unknown'; Probe = 'invalid-response' }
        @{ Case = 'an unrecognized state'; Result = { New-DismResult -State 'Staged' }; State = 'Unknown'; Probe = 'invalid-response' }
    ) {
        $script:OnDism = $Result
        $feature = Get-HyperVFeatureState -TimeoutSeconds 30
        $feature.State | Should -Be $State
        $feature.Probe | Should -Be $Probe
    }

    It 'runs dism.exe from System32 with /English and the Hyper-V feature name, under the given cap' {
        $null = Get-HyperVFeatureState -TimeoutSeconds 42
        $call = Get-FixtureCall 'dism'
        $call.Count | Should -Be 1
        ($call[0].FilePath -replace '\\', '/') | Should -Match '/System32/dism\.exe$'
        $call[0].Argv | Should -Be @('/English', '/Online', '/Get-FeatureInfo', '/FeatureName:Microsoft-Hyper-V-All')
        $call[0].TimeoutSeconds | Should -Be 42
    }
}

Describe 'Assert-HyperVEnabled over the bounded DISM read' {
    BeforeEach {
        Reset-HyperVFixture
        $script:Service = [pscustomobject]@{ Status = 'Running' }
        Mock -ModuleName Yuruna.Host Get-Service { $script:Service }
    }

    It 'has no direct dism.exe invocation and reads the feature through Get-HyperVFeatureState' {
        $fn = Get-YurunaTestFunctionAst -Path $script:DriverPath -FunctionName 'Assert-HyperVEnabled'
        $commands = @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        @($commands | Where-Object { $_.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Unknown }).Count | Should -Be 0
        @($commands | Where-Object { "$($_.GetCommandName())" -match 'dism' }).Count | Should -Be 0
        @($commands | Where-Object { $_.GetCommandName() -eq 'Get-HyperVFeatureState' }).Count | Should -Be 1
    }

    It 'returns $false at once on a DISM timeout, without reading the service' {
        Mock -ModuleName Yuruna.Host Get-HyperVFeatureState { [pscustomobject]@{ State = 'Unknown'; Probe = 'timeout'; ExitCode = 124; Output = ''; Path = 'dism.exe' } }
        Assert-HyperVEnabled -InformationAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host Get-Service -Times 0 -Exactly
    }

    It 'returns $false for a feature that is not Enabled' {
        Mock -ModuleName Yuruna.Host Get-HyperVFeatureState { [pscustomobject]@{ State = 'EnablePending'; Probe = 'ok'; ExitCode = 0; Output = ''; Path = 'dism.exe' } }
        Assert-HyperVEnabled -InformationAction SilentlyContinue | Should -BeFalse
    }

    It 'returns $true only with the feature Enabled and vmms Running' {
        Mock -ModuleName Yuruna.Host Get-HyperVFeatureState { [pscustomobject]@{ State = 'Enabled'; Probe = 'ok'; ExitCode = 0; Output = ''; Path = 'dism.exe' } }
        Assert-HyperVEnabled -InformationAction SilentlyContinue | Should -BeTrue
        $script:Service = [pscustomobject]@{ Status = 'Stopped' }
        Assert-HyperVEnabled -InformationAction SilentlyContinue | Should -BeFalse
    }
}

Describe 'Start-VirtualizationServiceIfStopped (Hyper-V rung 2)' {
    BeforeEach {
        Reset-HyperVFixture
        Mock -ModuleName Yuruna.Host Invoke-BoundedNativeCommand {
            Invoke-HyperVFixtureNative -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
        }
        Mock -ModuleName Yuruna.Host Test-AdministratorAccess { $script:Elevated }
        Mock -ModuleName Yuruna.Host Start-Sleep { $script:Tick += [long]$Milliseconds }
    }

    It 'reports already-running with no start child when vmms is Running' {
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.PSObject.TypeNames | Should -Contain 'Yuruna.VirtualizationStartResult'
        $r.hostPlatform | Should -Be 'host.windows.hyper-v'
        $r.layout | Should -Be 'not-applicable'
        $r.outcome | Should -Be 'already-running'
        (Get-FixtureCall 'start').Count | Should -Be 0
    }

    It 'starts a positively Stopped vmms when elevated and confirms it Running' {
        Set-ServiceSequence @((New-ServiceResult -Status 'Stopped'), (New-ServiceResult -Status 'Running'))
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'started'
        $start = Get-FixtureCall 'start'
        $start.Count | Should -Be 1
        $start[0].Argv[4] | Should -Match 'Start-Service -Name vmms'
        $start[0].Argv[2] | Should -Be '-NonInteractive'
        $row = $r.actions | Where-Object { $_.kind -eq 'service-start' }
        $row.before | Should -Be 'Stopped'
        $row.after | Should -Be 'Running'
    }

    It 'refuses with not-elevated and starts nothing on a non-elevated host' {
        $script:Elevated = $false
        Set-ServiceSequence @((New-ServiceResult -Status 'Stopped'))
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'not-elevated'
        (Get-FixtureCall 'start').Count | Should -Be 0
    }

    It 'refuses <Status> with <Reason>' -ForEach @(
        @{ Status = 'StopPending'; Start = 'Automatic'; Reason = 'pending-stop' }
        @{ Status = 'Paused'; Start = 'Automatic'; Reason = 'service-paused' }
        @{ Status = 'PausePending'; Start = 'Automatic'; Reason = 'service-paused' }
        @{ Status = 'Stopped'; Start = 'Disabled'; Reason = 'service-disabled' }
        @{ Status = 'Unknown'; Start = 'Automatic'; Reason = 'service-state-unknown' }
    ) {
        Set-ServiceSequence @((New-ServiceResult -Status $Status -Start $Start))
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be $Reason
        (Get-FixtureCall 'start').Count | Should -Be 0
    }

    It 'refuses a missing vmms with the DISM feature state as evidence' {
        Set-ServiceSequence @((New-ServiceResult -Status 'Missing'))
        $script:OnDism = { New-DismResult -State 'Disabled' }
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'service-missing'
        $r.actions[0].before | Should -Be 'Disabled'
        (Get-FixtureCall 'dism').Count | Should -Be 1
    }

    It 'waits boundedly for StartPending and reports already-running once it runs' {
        Set-ServiceSequence @((New-ServiceResult -Status 'StartPending'), (New-ServiceResult -Status 'StartPending'), (New-ServiceResult -Status 'Running'))
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'already-running'
        $r.actions[0].kind | Should -Be 'wait'
        (Get-FixtureCall 'start').Count | Should -Be 0
    }

    It 'refuses with pending-timeout when StartPending never resolves, inside the wait window' {
        Set-ServiceSequence @((New-ServiceResult -Status 'StartPending'))
        $startTick = $script:Tick
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'pending-timeout'
        ($script:Tick - $startTick) | Should -BeLessOrEqual 30000
    }

    It 'previews under -WhatIf without a start child' {
        Set-ServiceSequence @((New-ServiceResult -Status 'Stopped'))
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -WhatIf
        $r.outcome | Should -Be 'preview'
        (Get-FixtureCall 'start').Count | Should -Be 0
    }

    It 'reads a timed-out start as <Outcome> when the service then reports <After>' -ForEach @(
        @{ After = 'Running'; Outcome = 'started'; Reason = 'started' }
        @{ After = 'Stopped'; Outcome = 'unknown'; Reason = 'start-timed-out' }
    ) {
        Set-ServiceSequence @((New-ServiceResult -Status 'Stopped'), (New-ServiceResult -Status $After))
        $script:OnStart = { New-NativeResult -TimedOut }
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be $Outcome
        $r.reason | Should -Be $Reason
    }

    It 'reports failed/start-failed when the start child fails and vmms stays Stopped' {
        Set-ServiceSequence @((New-ServiceResult -Status 'Stopped'), (New-ServiceResult -Status 'Stopped'))
        $script:OnStart = { New-NativeResult -ExitCode 1 -StdErr 'Service cannot be started.' }
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $r.outcome | Should -Be 'failed'
        $r.reason | Should -Be 'start-failed'
    }

    It 'never throws: a fault before the start is refused, after the start child it is unknown' {
        $script:OnService = { throw 'service child exploded' }
        $before = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        $before.outcome | Should -Be 'refused'
        $before.reason | Should -Be 'service-state-unknown'
        (Get-FixtureCall 'start').Count | Should -Be 0

        $script:ServiceCalls = 0
        $script:OnService = {
            $script:ServiceCalls++
            if ($script:ServiceCalls -gt 1) { throw 'post-read exploded' }
            New-ServiceResult -Status 'Stopped'
        }
        $after = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        (Get-FixtureCall 'start').Count | Should -Be 1
        $after.outcome | Should -Be 'unknown'
        $after.reason | Should -Be 'postcondition-unknown'
    }

    It 'makes no call when the deadline is exhausted, and caps every call at the remaining time' {
        $r = Start-VirtualizationServiceIfStopped -Deadline (New-YurunaDeadline -TotalMs 200 -ClockTicks { $script:Tick }) -Confirm:$false
        $r.reason | Should -Be 'deadline-exhausted'
        $script:Calls.Count | Should -Be 0
        $script:Deadline = New-YurunaDeadline -TotalMs 9500 -ClockTicks { $script:Tick }
        Set-ServiceSequence @((New-ServiceResult -Status 'Stopped'), (New-ServiceResult -Status 'StartPending'), (New-ServiceResult -Status 'Running'))
        $null = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false
        foreach ($call in $script:Calls) {
            $call.TimeoutSeconds | Should -BeLessOrEqual ([Math]::Ceiling($call.RemainingMs / 1000.0))
        }
    }
}

Describe 'Hyper-V VM presence: a provider failure never reads as absent' {
    BeforeEach {
        Reset-HyperVFixture
        $script:Keys = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $script:Keys.Add($Key); $Key }
        $script:LookupBehavior = 'throw'
        $script:Inventory = @()
        $script:InventoryThrows = $false
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' {
            # A mock body sees only the parameters the call bound; an unbound $Name
            # would resolve through the callers' scopes and could read any variable
            # of that name, so the lookup is told from the inventory by binding.
            if ($PesterBoundParameters.ContainsKey('Name')) {
                switch ($script:LookupBehavior) {
                    'throw'  { throw [System.Management.Automation.ItemNotFoundException]::new('Hyper-V konnte keinen virtuellen Computer finden.') }
                    'empty'  { return }
                    default  { return @($script:LookupBehavior) }
                }
            }
            if ($script:InventoryThrows) { throw 'Die RPC-Verbindung ist fehlgeschlagen.' }
            return @($script:Inventory)
        }
    }

    It 'Get-VMState is unknown when the lookup and the inventory both fail' {
        $script:InventoryThrows = $true
        Get-VMState -VMName 'vm-a' | Should -Be 'unknown'
    }

    It 'Get-VMState is absent when a localized lookup failure is followed by an inventory without the name' {
        $script:Inventory = @([pscustomobject]@{ Name = 'other'; State = 'Running' })
        Get-VMState -VMName 'vm-a' | Should -Be 'absent'
    }

    It 'Get-VMState is unknown when the inventory lists the name the lookup missed' {
        $script:Inventory = @([pscustomobject]@{ Name = 'vm-a'; State = 'Off' })
        Get-VMState -VMName 'vm-a' | Should -Be 'unknown'
    }

    It 'Get-VMState is unknown for a duplicated name' {
        $script:LookupBehavior = @([pscustomobject]@{ Name = 'vm-a'; State = 'Off' }, [pscustomobject]@{ Name = 'vm-a'; State = 'Running' })
        Get-VMState -VMName 'vm-a' | Should -Be 'unknown'
    }

    It 'Get-VMState ignores wildcard neighbors and decides from the inventory' {
        $script:LookupBehavior = @([pscustomobject]@{ Name = 'vm-ab'; State = 'Running' })
        $script:Inventory = @([pscustomobject]@{ Name = 'vm-ab'; State = 'Running' })
        Get-VMState -VMName 'vm-a' | Should -Be 'absent'
    }

    It 'Get-VMState maps <Raw> to <Expected>' -ForEach @(
        @{ Raw = 'Running'; Expected = 'running' }
        @{ Raw = 'Off'; Expected = 'stopped' }
        @{ Raw = 'Saved'; Expected = 'stopped' }
        @{ Raw = 'Starting'; Expected = 'unknown' }
    ) {
        $script:LookupBehavior = @([pscustomobject]@{ Name = 'vm-a'; State = $Raw })
        Get-VMState -VMName 'vm-a' | Should -Be $Expected
    }

    It 'Resolve-HyperVVM finds a VM named <VMName> by exact inventory match, never by a -Name pattern' -ForEach @(
        @{ VMName = 'vm[1]'; Neighbor = 'vm1' }
        @{ VMName = 'vm*'; Neighbor = 'vm-other' }
        @{ VMName = 'vm?'; Neighbor = 'vmx' }
        @{ VMName = 'vm`a'; Neighbor = 'vma' }
    ) {
        $script:Inventory = @([pscustomobject]@{ Name = $Neighbor; State = 'Running' }, [pscustomobject]@{ Name = $VMName; State = 'Off' })
        $resolved = Resolve-HyperVVM -VMName $VMName
        $resolved.Presence | Should -Be 'present'
        $resolved.VM.Name | Should -BeExactly $VMName
        Get-VMState -VMName $VMName | Should -Be 'stopped'
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' -Times 0 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('Name') }
    }

    It 'Resolve-HyperVVM reads a wildcard-bearing name as <Presence>/<Cause> when the inventory lists it <Listed> times' -ForEach @(
        @{ Listed = 0; Presence = 'absent'; Cause = 'ok' }
        @{ Listed = 2; Presence = 'unknown'; Cause = 'ambiguous' }
    ) {
        $script:Inventory = @([pscustomobject]@{ Name = 'vm1'; State = 'Running' })
        for ($i = 0; $i -lt $Listed; $i++) { $script:Inventory += [pscustomobject]@{ Name = 'vm[1]'; State = 'Off' } }
        $resolved = Resolve-HyperVVM -VMName 'vm[1]'
        $resolved.Presence | Should -Be $Presence
        $resolved.Cause | Should -Be $Cause
    }

    It 'Resolve-HyperVVM reads a wildcard-bearing name as unknown when the inventory fails' {
        $script:InventoryThrows = $true
        $resolved = Resolve-HyperVVM -VMName 'vm[1]'
        $resolved.Presence | Should -Be 'unknown'
        $resolved.Cause | Should -Be 'inventory-failed'
    }

    It 'Resolve-HyperVVM reports missing-client when the Hyper-V module is not available' {
        Mock -ModuleName Yuruna.Host Get-Command { $null } -ParameterFilter { $Name -eq 'Hyper-V\Get-VM' }
        $resolved = Resolve-HyperVVM -VMName 'vm-a'
        $resolved.Presence | Should -Be 'unknown'
        $resolved.Cause | Should -Be 'missing-client'
    }

    It 'Remove-HyperVTestVM removes nothing and keeps the disk when presence is unknown' {
        $script:InventoryThrows = $true
        $vhd = Join-Path $script:TempRoot ('vhd-' + [guid]::NewGuid().ToString('N'))
        $sentinel = Join-Path $vhd 'vm-a/disk.vhdx'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $sentinel) -Force
        Set-Content -LiteralPath $sentinel -Value 'guest data'
        $script:Vhd = $vhd
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $script:Vhd } }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Remove-VM' { }
        Remove-HyperVTestVM -VMName 'vm-a' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Remove-VM' -Times 0 -Exactly
        Test-Path -LiteralPath $sentinel | Should -BeTrue
        $script:Keys | Should -Contain 'host.hyperv_vm_state_unknown'
    }

    It 'Remove-HyperVTestVM deletes the disk directory of a positively absent VM' {
        $vhd = Join-Path $script:TempRoot ('vhd-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $vhd 'vm-a') -Force
        $script:Vhd = $vhd
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $script:Vhd } }
        Remove-HyperVTestVM -VMName 'vm-a' -Confirm:$false | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $vhd 'vm-a') | Should -BeFalse
    }

    It 'Remove-HyperVTestVM keeps the disk when the post-removal read is <After>' -ForEach @(
        @{ After = 'unknown' }
        @{ After = 'present' }
    ) {
        $script:LookupBehavior = @([pscustomobject]@{ Name = 'vm-a'; State = 'Off' })
        $script:AfterRemoval = $After
        $vhd = Join-Path $script:TempRoot ('vhd-' + [guid]::NewGuid().ToString('N'))
        $sentinel = Join-Path $vhd 'vm-a/disk.vhdx'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $sentinel) -Force
        Set-Content -LiteralPath $sentinel -Value 'guest data'
        $script:Vhd = $vhd
        Mock -ModuleName Yuruna.Host Stop-HyperVVMForce { $true }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $script:Vhd } }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Remove-VM' {
            if ($script:AfterRemoval -eq 'unknown') { $script:LookupBehavior = 'throw'; $script:InventoryThrows = $true }
        }
        Remove-HyperVTestVM -VMName 'vm-a' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Remove-VM' -Times 1 -Exactly
        Test-Path -LiteralPath $sentinel | Should -BeTrue
    }

    It 'Remove-HyperVTestVM confirms a removal that reads positively absent afterwards' {
        $script:LookupBehavior = @([pscustomobject]@{ Name = 'vm-a'; State = 'Off' })
        $vhd = Join-Path $script:TempRoot ('vhd-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $vhd 'vm-a') -Force
        $script:Vhd = $vhd
        Mock -ModuleName Yuruna.Host Stop-HyperVVMForce { $true }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $script:Vhd } }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Remove-VM' { $script:LookupBehavior = 'throw'; $script:Inventory = @() }
        Remove-HyperVTestVM -VMName 'vm-a' -Confirm:$false -InformationAction SilentlyContinue | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $vhd 'vm-a') | Should -BeFalse
    }

    It 'Stop-HyperVVMForce returns $false on unknown without issuing a stop, and $true on absent' {
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Stop-VM' { throw 'no stop expected' }
        $script:InventoryThrows = $true
        Stop-HyperVVMForce -VMName 'vm-a' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:InventoryThrows = $false
        Stop-HyperVVMForce -VMName 'vm-a' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Stop-VM' -Times 0 -Exactly
    }

    It 'Request-HyperVVMShutdown does not report a VM of unknown presence as stopped' {
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Stop-VM' { throw 'no stop expected' }
        $script:InventoryThrows = $true
        Request-HyperVVMShutdown -VMName 'vm-a' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Stop-VM' -Times 0 -Exactly
    }

    It 'Rename-YurunaVM refuses an unknown destination without calling Hyper-V\Rename-VM' {
        $script:LookupBehavior = 'throw'
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' {
            if ($PesterBoundParameters.ContainsKey('Name') -and $Name[0] -eq 'src') { return [pscustomobject]@{ Name = 'src'; State = 'Off' } }
            throw 'Die RPC-Verbindung ist fehlgeschlagen.'
        }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' { }
        Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' -Times 0 -Exactly
        $script:Keys | Should -Contain 'host.hyperv_vm_state_unknown'
    }

    It 'Rename-YurunaVM refuses an unknown source without calling Hyper-V\Rename-VM' {
        $script:InventoryThrows = $true
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' { }
        Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' -Times 0 -Exactly
    }

    It 'Rename-YurunaVM refuses a source that is not positively stopped' {
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' {
            $named = $PesterBoundParameters.ContainsKey('Name')
            if ($named -and $Name[0] -eq 'src') { return [pscustomobject]@{ Name = 'src'; State = 'Running' } }
            if ($named) { throw [System.Management.Automation.ItemNotFoundException]::new('not found') }
            return @([pscustomobject]@{ Name = 'src'; State = 'Running' })
        }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' { }
        Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' -Times 0 -Exactly
        $script:Keys | Should -Contain 'host.hyperv_rename_source_not_stopped'
    }

    It 'Rename-YurunaVM renames a present source onto a positively absent destination' {
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' {
            $named = $PesterBoundParameters.ContainsKey('Name')
            if ($named -and $Name[0] -eq 'src') { return [pscustomobject]@{ Name = 'src'; State = 'Off' } }
            if ($named) { throw [System.Management.Automation.ItemNotFoundException]::new('not found') }
            return @([pscustomobject]@{ Name = 'src'; State = 'Off' })
        }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' { }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMNetworkAdapter' { }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $null } }
        Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' -Times 1 -Exactly
    }

    Context 'Rename-YurunaVM into a destination folder that already exists' {
        BeforeEach {
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' {
                $named = $PesterBoundParameters.ContainsKey('Name')
                if ($named -and $Name[0] -eq 'src') { return [pscustomobject]@{ Name = 'src'; State = 'Off' } }
                if ($named) { throw [System.Management.Automation.ItemNotFoundException]::new('not found') }
                return @([pscustomobject]@{ Name = 'src'; State = 'Off' })
            }
            $script:Vhd = Join-Path $script:TempRoot ('vhd-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path (Join-Path $script:Vhd 'dst') -Force
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $script:Vhd } }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' { }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMNetworkAdapter' { }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Move-VMStorage' { }
        }

        # The storage move leaves the seed ISO in the folder a test guest was
        # built in; a snapshot save that renamed the guest away and has to
        # rename it back finds that file there and must not be refused for it.
        It 'renames into a folder that holds only files the storage move does not write' {
            Set-Content -LiteralPath (Join-Path $script:Vhd 'dst/seed.iso') -Value 'seed'
            Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false | Should -BeTrue
            Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' -Times 1 -Exactly
            Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Move-VMStorage' -Times 1 -Exactly
            $script:Keys | Should -Not -Contain 'host.hyperv_rename_destination_dir_occupied'
        }

        It 'refuses a folder that holds <File>, which the storage move would write' -ForEach @(
            @{ File = 'Virtual Hard Disks/dst.vhdx' }
            @{ File = 'Virtual Machines/0A1B2C3D.vmcx' }
            @{ File = 'Snapshots/0A1B2C3D.bin' }
            @{ File = 'dst.avhdx' }
        ) {
            $path = Join-Path $script:Vhd "dst/$File"
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
            Set-Content -LiteralPath (Join-Path $script:Vhd 'dst/seed.iso') -Value 'seed'
            Set-Content -LiteralPath $path -Value 'storage'
            Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
            Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' -Times 0 -Exactly
            $script:Keys | Should -Contain 'host.hyperv_rename_destination_dir_occupied'
        }
    }

    Context 'a rename back to the name a VM had restores its address' {
        # A snapshot save renames its guest to the snapshot id and, when the
        # snapshot fails, renames it back. A guest pinned at build time to its
        # promoted identity carries, on the way back, the address the name being
        # left derives -- the one case where the rename rule alone would move it.
        BeforeEach {
            $ledger = Get-Variable -Name 'YurunaRenameMacLedger' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
            if ($ledger) { $ledger.Clear() }
            $script:VMName = 'test-guest.ubuntu.server.24-01'
            $script:MacWrites = 0
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VM' {
                $named = $PesterBoundParameters.ContainsKey('Name')
                if ($named -and $Name[0] -eq $script:VMName) { return [pscustomobject]@{ Name = $script:VMName; State = 'Off' } }
                if ($named) { throw [System.Management.Automation.ItemNotFoundException]::new('not found') }
                return @([pscustomobject]@{ Name = $script:VMName; State = 'Off' })
            }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Rename-VM' { $script:VMName = $NewName }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMHost' { [pscustomobject]@{ VirtualHardDiskPath = $null } }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMNetworkAdapter' { [pscustomobject]@{ Name = 'Network Adapter'; MacAddress = $script:Mac } }
            Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Set-VMNetworkAdapter' { $script:Mac = $StaticMacAddress; $script:MacWrites++ }
        }

        It 'keeps a guest pinned to its promoted identity on its own address, there and back' {
            $script:Mac = (Get-YurunaGuestMacAddress -VMName 'amisad-build') -replace ':', ''
            $built = $script:Mac
            Rename-YurunaVM -VMName 'test-guest.ubuntu.server.24-01' -NewName 'amisad-build' -Confirm:$false | Should -BeTrue
            Rename-YurunaVM -VMName 'amisad-build' -NewName 'test-guest.ubuntu.server.24-01' -Confirm:$false | Should -BeTrue
            $script:Mac | Should -BeExactly $built
            $script:MacWrites | Should -Be 0
        }

        It 'returns a slot-pinned guest to the slot address when its promotion is undone' {
            $script:Mac = (Get-YurunaGuestMacAddress -VMName 'test-guest.ubuntu.server.24-01') -replace ':', ''
            $slot = $script:Mac
            Rename-YurunaVM -VMName 'test-guest.ubuntu.server.24-01' -NewName 'amisad-build' -Confirm:$false | Should -BeTrue
            $script:Mac | Should -BeExactly ((Get-YurunaGuestMacAddress -VMName 'amisad-build') -replace ':', '') -Because 'the slot address follows the slot'
            Rename-YurunaVM -VMName 'amisad-build' -NewName 'test-guest.ubuntu.server.24-01' -Confirm:$false | Should -BeTrue
            $script:Mac | Should -BeExactly $slot
            $script:MacWrites | Should -Be 2
        }
    }
}

Describe 'Hyper-V driver contract surface' {
    It 'exports the probe, the rung-2 verb and the new platform helpers' {
        $exported = @((Get-Module Yuruna.Host).ExportedFunctions.Keys)
        foreach ($name in 'Invoke-VirtualizationProbe', 'Start-VirtualizationServiceIfStopped', 'Get-HyperVFeatureState', 'Get-HyperVServiceEvidence', 'Resolve-HyperVVM', 'Assert-HyperVEnabled') {
            $exported | Should -Contain $name
        }
    }
}

Describe 'Hyper-V disk snapshots require confirmed power-off' {
    BeforeEach {
        $script:SnapshotCalls = [System.Collections.Generic.List[string]]::new()
        $script:SnapshotReads = 0
        $script:SnapshotStates = @(
            [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ State = 'Running' } }
            [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ State = 'Off' } }
        )
        $script:SnapshotGraceful = $true
        $script:SnapshotForce = $true
        Mock -ModuleName Yuruna.Host Resolve-HyperVVM {
            $index = [Math]::Min($script:SnapshotReads++, $script:SnapshotStates.Count - 1)
            $row = $script:SnapshotStates[$index]
            $script:SnapshotCalls.Add("state:$($row.Presence):$($row.VM.State)")
            $row
        }
        Mock -ModuleName Yuruna.Host Stop-YurunaVM { $script:SnapshotCalls.Add('graceful'); $script:SnapshotGraceful }
        Mock -ModuleName Yuruna.Host Stop-YurunaVMForce { $script:SnapshotCalls.Add('force'); $script:SnapshotForce }
        Mock -ModuleName Yuruna.Host 'Hyper-V\Get-VMCheckpoint' { $script:SnapshotCalls.Add('lookup'); [pscustomobject]@{ Name = 'vm-a' } }
        Mock -ModuleName Yuruna.Host 'Hyper-V\Remove-VMCheckpoint' { $script:SnapshotCalls.Add('delete') }
        Mock -ModuleName Yuruna.Host 'Hyper-V\Checkpoint-VM' { $script:SnapshotCalls.Add('create') }
        Mock -ModuleName Yuruna.Host 'Hyper-V\Restore-VMCheckpoint' { $script:SnapshotCalls.Add('restore') }
        Mock -ModuleName Yuruna.Host Rename-YurunaVM { throw 'Snapshot fixture must not rename its retained VM.' }
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $Key }
        # No earlier save left an aside, and the checkpoint just taken is listed.
        Mock -ModuleName Yuruna.Host Get-VMState { 'absent' } -ParameterFilter { $VMName -like '*.previous' }
        Mock -ModuleName Yuruna.Host Get-VMDiskSnapshotState { $script:SnapshotCalls.Add('probe'); 'present' }
    }

    It 'confirms graceful shutdown before replacing a saved checkpoint' {
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'vm-a' -Confirm:$false | Should -BeTrue
        ($script:SnapshotCalls -join '|') | Should -Be 'state:present:Running|graceful|state:present:Off|lookup|delete|create|lookup|probe'
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
    }

    It 'confirms the force-stop fallback before saving when graceful shutdown fails' {
        $script:SnapshotGraceful = $false
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'vm-a' -Confirm:$false -WarningAction SilentlyContinue | Should -BeTrue
        ($script:SnapshotCalls -join '|') | Should -Be 'state:present:Running|graceful|force|state:present:Off|lookup|delete|create|lookup|probe'
    }

    It 'validates the checkpoint and force-stops before restoring without requesting a flush' {
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'vm-a' -Confirm:$false | Should -BeTrue
        ($script:SnapshotCalls -join '|') | Should -Be 'probe|state:present:Running|force|state:present:Off|restore'
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
    }

    It '<Operation> skips shutdown for a positively powered-off <Raw> VM' -ForEach @(
        @{ Operation = 'Save'; Raw = 'Off' }
        @{ Operation = 'Save'; Raw = 'OffCritical' }
        @{ Operation = 'Restore'; Raw = 'Off' }
        @{ Operation = 'Restore'; Raw = 'OffCritical' }
    ) {
        $script:SnapshotStates = @([pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ State = $Raw } })
        & "$Operation-VMDiskSnapshot" -VMName 'vm-a' -ID 'vm-a' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
    }

    It '<Operation> preserves checkpoint metadata when initial presence is <Presence>' -ForEach @(
        @{ Operation = 'Save'; Presence = 'unknown' }
        @{ Operation = 'Save'; Presence = 'absent' }
        @{ Operation = 'Restore'; Presence = 'unknown' }
        @{ Operation = 'Restore'; Presence = 'absent' }
    ) {
        $script:SnapshotStates = @([pscustomobject]@{ Presence = $Presence; VM = $null })
        & "$Operation-VMDiskSnapshot" -VMName 'vm-a' -ID 'vm-a' -Confirm:$false | Should -BeFalse
        @($script:SnapshotCalls | Where-Object { $_ -in @('graceful', 'force', 'delete', 'create', 'restore') }).Count | Should -Be 0
    }

    It '<Operation> preserves checkpoint metadata when the force-stop fails' -ForEach @(
        @{ Operation = 'Save' }
        @{ Operation = 'Restore' }
    ) {
        $script:SnapshotGraceful = $false
        $script:SnapshotForce = $false
        & "$Operation-VMDiskSnapshot" -VMName 'vm-a' -ID 'vm-a' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:SnapshotReads | Should -Be 1
        @($script:SnapshotCalls | Where-Object { $_ -in @('delete', 'create', 'restore') }).Count | Should -Be 0
    }

    It '<Operation> requires a fresh powered-off answer after an apparent successful stop: <Presence>/<Raw>' -ForEach @(
        @{ Operation = 'Save'; Presence = 'present'; Raw = 'Running' }
        @{ Operation = 'Save'; Presence = 'present'; Raw = 'Paused' }
        @{ Operation = 'Save'; Presence = 'present'; Raw = 'Saved' }
        @{ Operation = 'Save'; Presence = 'unknown'; Raw = '' }
        @{ Operation = 'Save'; Presence = 'absent'; Raw = '' }
        @{ Operation = 'Restore'; Presence = 'present'; Raw = 'Running' }
        @{ Operation = 'Restore'; Presence = 'present'; Raw = 'Paused' }
        @{ Operation = 'Restore'; Presence = 'present'; Raw = 'Saved' }
        @{ Operation = 'Restore'; Presence = 'unknown'; Raw = '' }
        @{ Operation = 'Restore'; Presence = 'absent'; Raw = '' }
    ) {
        $script:SnapshotStates[1] = [pscustomobject]@{ Presence = $Presence; VM = [pscustomobject]@{ State = $Raw } }
        & "$Operation-VMDiskSnapshot" -VMName 'vm-a' -ID 'vm-a' -Confirm:$false | Should -BeFalse
        $script:SnapshotReads | Should -Be 2
        @($script:SnapshotCalls | Where-Object { $_ -in @('delete', 'create', 'restore') }).Count | Should -Be 0
    }

    It '<Operation> leaves metadata intact when the provider throws after stopping' -ForEach @(
        @{ Operation = 'Save' }
        @{ Operation = 'Restore' }
    ) {
        Mock -ModuleName Yuruna.Host Resolve-HyperVVM {
            if ($script:SnapshotReads++ -gt 0) { throw 'Provider disconnected.' }
            $script:SnapshotStates[0]
        }
        { & "$Operation-VMDiskSnapshot" -VMName 'vm-a' -ID 'vm-a' -Confirm:$false } | Should -Throw 'Provider disconnected.'
        @($script:SnapshotCalls | Where-Object { $_ -in @('delete', 'create', 'restore') }).Count | Should -Be 0
    }

    It '<Operation> makes no provider or mutation calls under WhatIf' -ForEach @(
        @{ Operation = 'Save' }
        @{ Operation = 'Restore' }
    ) {
        & "$Operation-VMDiskSnapshot" -VMName 'vm-a' -ID 'vm-a' -WhatIf | Should -BeFalse
        $script:SnapshotCalls.Count | Should -Be 0
    }
}

Describe 'A new Hyper-V checkpoint the creating call does not list is waited for, with Hyper-V''s record as evidence' {
    # In this fixture Checkpoint-VM puts the checkpoint in Hyper-V's record at
    # once, and the module's listing shows it after a set number of reads. That
    # is one of the explanations the warnings have to tell apart, beside a
    # checkpoint under another name and one that was never made.
    BeforeAll {
        # Mock needs a command to replace; this stand-in exists only where the
        # driver has no Get-HyperVCheckpointRecord, and that driver never calls it.
        & (Get-Module Yuruna.Host) {
            if (-not (Get-Command -Name 'Get-HyperVCheckpointRecord' -CommandType Function -ErrorAction SilentlyContinue)) {
                function script:Get-HyperVCheckpointRecord { param([guid]$VMID, [int]$TimeoutSeconds) $null = $VMID, $TimeoutSeconds }
            }
        }
    }
    BeforeEach {
        $script:Keys = [System.Collections.Generic.List[string]]::new()
        $script:MessageArgs = @{}
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $script:Keys.Add($Key); $script:MessageArgs[$Key] = $Arguments; $Key }
        $script:Created = [System.Collections.Generic.List[string]]::new()
        $script:CheckpointLands = $true
        $script:DefaultName = ''
        $script:LagListings = 0
        $script:Misses = 0
        $script:RecordUnreadable = $false
        $script:Sleeps = 0
        $script:VMID = [guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b'
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Get-VMCheckpoint' {
            if ($script:Misses -gt 0) { $script:Misses--; return }
            foreach ($name in $script:Created) {
                if (-not $PesterBoundParameters.ContainsKey('Name') -or $name -eq $PesterBoundParameters['Name']) { [pscustomobject]@{ Name = $name } }
            }
        }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Checkpoint-VM' {
            if (-not $script:CheckpointLands) { return }
            $name = if ($script:DefaultName) { $script:DefaultName } else { [string]$PesterBoundParameters['SnapshotName'] }
            $script:Created.Add($name)
            $script:Misses = $script:LagListings
            if ($PesterBoundParameters['Passthru']) { [pscustomobject]@{ Name = $name; Id = [guid]'6f1c2d3e-5a4b-4c3d-9e8f-0a1b2c3d4e5f' } }
        }
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Remove-VMCheckpoint' { }
        Mock -ModuleName Yuruna.Host Get-HyperVCheckpointRecord {
            if ($script:RecordUnreadable) { return $null }
            return , @($script:Created | ForEach-Object { [pscustomobject]@{ Name = $_; Type = 'Microsoft:Hyper-V:Snapshot:Realized'; Created = '' } })
        }
        Mock -ModuleName Yuruna.Host Resolve-HyperVVM { [pscustomobject]@{ Presence = 'present'; VM = [pscustomobject]@{ State = 'Off'; Id = $script:VMID } } }
        Mock -ModuleName Yuruna.Host Start-Sleep { $script:Sleeps++ }
        Mock -ModuleName Yuruna.Host Get-VMState { 'stopped' }
    }

    It 'Get-VMDiskSnapshotState lists through a bounded call and matches by name' {
        $script:Created.Add('amisad-build')
        Get-VMDiskSnapshotState -VMName 'amisad-build' -ID 'amisad-build' | Should -Be 'present'
        Get-VMDiskSnapshotState -VMName 'amisad-build' -ID 'other' | Should -Be 'absent'
        Should -Invoke -ModuleName Yuruna.Host Invoke-HyperVBoundedCall -Times 2 -Exactly
    }

    It 'Get-VMDiskSnapshotState reads a listing that does not answer within the cap as unknown' {
        Mock -ModuleName Yuruna.Host Invoke-HyperVBoundedCall { @{ TimedOut = $true; Error = $null; Output = @() } }
        Get-VMDiskSnapshotState -VMName 'amisad-build' -ID 'amisad-build' | Should -Be 'unknown'
    }

    It 'New-HyperVDiskSnapshot confirms a checkpoint the creating call lists, without reading Hyper-V''s record' {
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' } | Should -BeTrue
        $script:Keys | Should -Not -Contain 'host.hyperv_checkpoint_not_listed'
        Should -Invoke -ModuleName Yuruna.Host Get-HyperVCheckpointRecord -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Checkpoint-VM' -Times 1 -Exactly -ParameterFilter { $Passthru }
    }

    It 'New-HyperVDiskSnapshot keeps a checkpoint that Hyper-V holds while the module listing trails it' {
        $script:LagListings = 2
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' } | Should -BeTrue
        $script:Keys | Should -Not -Contain 'host.hyperv_checkpoint_not_listed'
        $script:Keys | Should -Not -Contain 'host.hyperv_checkpoint_listing_lagged'
        Should -Invoke -ModuleName Yuruna.Host Get-HyperVCheckpointRecord -Times 1 -Exactly -ParameterFilter { $VMID -eq $script:VMID }
        $script:Sleeps | Should -Be 2 -Because 'the creating call and the first poll miss; the second poll lists it'
    }

    It 'New-HyperVDiskSnapshot gives up after the settle bound when the module never lists what Hyper-V holds' {
        $script:LagListings = 1000
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' -WarningAction SilentlyContinue } | Should -BeFalse
        $script:Keys | Should -Contain 'host.hyperv_checkpoint_listing_lagged'
        $script:MessageArgs['host.hyperv_checkpoint_listing_lagged'].seconds | Should -Match '^\d+$' -Because 'the warning names the measured wait'
        $script:Sleeps | Should -Be 15 -Because '30 s polled every 2 s'
    }

    It 'New-HyperVDiskSnapshot reports a checkpoint Hyper-V''s record shows only during the wait as late in the listing' {
        # The record is empty at the first read and holds the checkpoint later,
        # while the module never lists it.
        $script:LagListings = 1000
        $script:RecordReads = 0
        Mock -ModuleName Yuruna.Host Get-HyperVCheckpointRecord {
            if ($script:RecordReads++ -lt 1) { return , @() }
            return , @($script:Created | ForEach-Object { [pscustomobject]@{ Name = $_; Type = 'Microsoft:Hyper-V:Snapshot:Realized'; Created = '' } })
        }
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' -WarningAction SilentlyContinue } | Should -BeFalse
        $script:Keys | Should -Contain 'host.hyperv_checkpoint_listing_lagged'
        $script:Keys | Should -Not -Contain 'host.hyperv_checkpoint_not_listed'
        Should -Invoke -ModuleName Yuruna.Host Get-HyperVCheckpointRecord -Times 2 -Exactly -Because 'the record is read again only until it holds the checkpoint'
    }

    It 'New-HyperVDiskSnapshot stops waiting, and says so, when the listing stops answering' {
        $script:LagListings = 1
        Mock -ModuleName Yuruna.Host Get-VMDiskSnapshotState { 'unknown' }
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' -WarningAction SilentlyContinue } | Should -BeFalse
        $script:Keys | Should -Contain 'host.hyperv_checkpoint_listing_unanswered'
        $script:Keys | Should -Not -Contain 'host.hyperv_checkpoint_listing_lagged' -Because 'a listing that failed is not a listing that is late'
        $answer = $script:MessageArgs['host.hyperv_checkpoint_listing_unanswered']
        $answer.seconds | Should -Match '^\d+$'
        $answer.held | Should -BeExactly 'amisad-build [Microsoft:Hyper-V:Snapshot:Realized]'
        $script:Sleeps | Should -Be 1
    }

    It 'New-HyperVDiskSnapshot names what Checkpoint-VM returned, the module listed and Hyper-V holds when <Case>' -ForEach @(
        @{ Case = 'the checkpoint carries another name'; DefaultName = 'amisad-build - (10/27/2026 - 7:16:43 PM)'; Lands = $true; Unreadable = $false
            Held = 'amisad-build - (10/27/2026 - 7:16:43 PM) [Microsoft:Hyper-V:Snapshot:Realized]'; Made = 'amisad-build - (10/27/2026 - 7:16:43 PM) (6f1c2d3e-5a4b-4c3d-9e8f-0a1b2c3d4e5f)' }
        @{ Case = 'no checkpoint was created'; DefaultName = ''; Lands = $false; Unreadable = $false; Held = ''; Made = '' }
        @{ Case = 'Hyper-V''s record cannot be read'; DefaultName = ''; Lands = $false; Unreadable = $true; Held = '?'; Made = '' }
    ) {
        $script:DefaultName = $DefaultName
        $script:CheckpointLands = $Lands
        $script:RecordUnreadable = $Unreadable
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' -WarningAction SilentlyContinue } | Should -BeFalse
        $script:Keys | Should -Contain 'host.hyperv_checkpoint_not_listed'
        $named = $script:MessageArgs['host.hyperv_checkpoint_not_listed']
        $named.held | Should -BeExactly $Held
        $named.made | Should -BeExactly $Made
        $named.listed | Should -BeExactly $(if ($Lands) { $DefaultName } else { '' })
        $script:Sleeps | Should -Be 15
        # Read once before the wait and again at every poll while it does not
        # hold the checkpoint; a read that failed is not repeated.
        Should -Invoke -ModuleName Yuruna.Host Get-HyperVCheckpointRecord -Times $(if ($Unreadable) { 1 } else { 16 }) -Exactly
    }

    It 'New-HyperVDiskSnapshot keeps a checkpoint Hyper-V''s record reports late' {
        # Neither reading shows it at first; the record catches up, then the listing.
        $script:LagListings = 4
        $script:RecordReads = 0
        Mock -ModuleName Yuruna.Host Get-HyperVCheckpointRecord {
            if ($script:RecordReads++ -lt 2) { return , @() }
            return , @($script:Created | ForEach-Object { [pscustomobject]@{ Name = $_; Type = 'Microsoft:Hyper-V:Snapshot:Realized'; Created = '' } })
        }
        & (Get-Module Yuruna.Host) { New-HyperVDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' } | Should -BeTrue
        $script:Keys | Should -Not -Contain 'host.hyperv_checkpoint_not_listed'
    }

    It 'Restore-VMDiskSnapshot finds a checkpoint through the bounded listing' {
        $script:Created.Add('amisad-build')
        Mock -ModuleName Yuruna.Host -CommandName 'Hyper-V\Restore-VMCheckpoint' { }
        Restore-VMDiskSnapshot -VMName 'amisad-build' -ID 'amisad-build' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host -CommandName 'Hyper-V\Restore-VMCheckpoint' -Times 1 -Exactly
    }

    It 'a save that renames its guest keeps it when the module lists the new checkpoint late' {
        $script:LagListings = 2
        $script:Renames = [System.Collections.Generic.List[string]]::new()
        $script:Renamed = $false
        Mock -ModuleName Yuruna.Host Get-VMState {
            if ($VMName -like '*.previous') { return 'absent' }
            if ($VMName -eq 'amisad-build') { if ($script:Renamed) { return 'stopped' } else { return 'absent' } }
            return 'stopped'
        }
        Mock -ModuleName Yuruna.Host Rename-YurunaVM { $script:Renames.Add("$VMName>$NewName"); $script:Renamed = ($NewName -eq 'amisad-build'); $true }
        Save-VMDiskSnapshot -VMName 'test-guest.ubuntu.server.24-01' -ID 'amisad-build' -Confirm:$false | Should -BeTrue
        @($script:Renames) | Should -Be @('test-guest.ubuntu.server.24-01>amisad-build')
        $script:Keys | Should -Not -Contain 'host.snapshot_save_rollback_incomplete'
        $script:Keys | Should -Not -Contain 'host.snapshot_save_rolled_back'
    }
}

Describe 'Get-HyperVCheckpointRecord reads Hyper-V''s own record by VM Id' {
    It 'Get-HyperVCheckpointRecord reads Hyper-V''s snapshot rows for the VM Id through a bounded call' {
        $script:CimCalls = [System.Collections.Generic.List[hashtable]]::new()
        $script:CimRows = @([pscustomobject]@{ ElementName = 'amisad-build'; VirtualSystemType = 'Microsoft:Hyper-V:Snapshot:Realized'; CreationTime = '20261027191643.000000-240' })
        Mock -ModuleName Yuruna.Host Get-CimInstance {
            $script:CimCalls.Add(@{ Namespace = $Namespace; ClassName = $ClassName; Filter = $Filter })
            $script:CimRows
        }
        $rows = & (Get-Module Yuruna.Host) { Get-HyperVCheckpointRecord -VMID ([guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b') }
        $script:CimCalls.Count | Should -Be 1
        $script:CimCalls[0].Namespace | Should -BeExactly 'root/virtualization/v2'
        $script:CimCalls[0].ClassName | Should -BeExactly 'Msvm_VirtualSystemSettingData'
        $script:CimCalls[0].Filter | Should -BeExactly "VirtualSystemIdentifier='1BE1D34C-5633-449F-AAA9-C4E7190CB91B' AND VirtualSystemType LIKE 'Microsoft:Hyper-V:Snapshot:%'"
        @($rows).Count | Should -Be 1
        $rows[0].Name | Should -BeExactly 'amisad-build'
        $rows[0].Type | Should -BeExactly 'Microsoft:Hyper-V:Snapshot:Realized'
        Should -Invoke -ModuleName Yuruna.Host Invoke-HyperVBoundedCall -Times 1 -Exactly
        $script:CimRows = @()
        $none = & (Get-Module Yuruna.Host) { Get-HyperVCheckpointRecord -VMID ([guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b') }
        ($null -eq $none) | Should -BeFalse -Because 'no checkpoint is an answer, not a failed read'
        @($none).Count | Should -Be 0
        Mock -ModuleName Yuruna.Host Get-CimInstance { throw 'Invalid namespace' }
        $failed = & (Get-Module Yuruna.Host) { Get-HyperVCheckpointRecord -VMID ([guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b') }
        ($null -eq $failed) | Should -BeTrue -Because 'a failed read must not read as holding nothing'
        Mock -ModuleName Yuruna.Host Invoke-HyperVBoundedCall { @{ TimedOut = $true; Error = $null; Output = @() } }
        $hung = & (Get-Module Yuruna.Host) { Get-HyperVCheckpointRecord -VMID ([guid]'1be1d34c-5633-449f-aaa9-c4e7190cb91b') }
        ($null -eq $hung) | Should -BeTrue
    }
}
