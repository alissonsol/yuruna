<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42c1f2a7-5d3e-4b8a-9e61-7a4f0b2c9d13
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test kvm libvirt systemd start-if-stopped force-stop host-repair pester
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
    The KVM driver's rung-2 action (Start-VirtualizationServiceIfStopped), its
    bounded and identity-verified Stop-YurunaVMForce, and the positive-state
    preconditions of Rename-YurunaVM, disk snapshot rollback and Assert-Virtualization.
.DESCRIPTION
    Every native call goes through a module-scoped mock of
    Invoke-BoundedNativeCommand that answers from fixture tables (systemctl
    show blocks, virsh answers, sudo outcomes), so no real sudo, systemctl
    start, virsh net-start or kill is ever launched. Time is an injected clock
    advanced by a mocked Start-Sleep, so waits and deadlines are exercised
    without waiting. The force-stop identity check reads a private fake
    process table, never /proc.
#>

BeforeAll {
    $script:NativeCommandStubs = @()
    foreach ($nativeName in @('systemctl', 'virsh')) {
        if (-not (Get-Command $nativeName -ErrorAction SilentlyContinue)) {
            Set-Item -LiteralPath "Function:global:$nativeName" -Value { $global:LASTEXITCODE = 1 }
            $script:NativeCommandStubs += $nativeName
        }
    }

    $here     = Split-Path -Parent $PSCommandPath
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Get-Module -Name 'Yuruna.Host', 'default' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module (Join-Path $repoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
    $script:Module = Get-Module Yuruna.Host
    $script:TempRoot = New-YurunaTestTempDir -Prefix 'yrn-kvmstart'

    function New-NativeResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Builds an in-memory fixture result.')]
        param([int]$ExitCode = 0, [string]$StdOut = '', [string]$StdErr = '', [switch]$TimedOut, [switch]$NotStarted)
        $code = if ($NotStarted) { -1 } elseif ($TimedOut) { 124 } else { $ExitCode }
        return @{ ExitCode = $code; StdOut = $StdOut; StdErr = $StdErr; TimedOut = [bool]$TimedOut; Started = -not $NotStarted
            DrainTimedOut = $false; KillFailed = $false; OutputTruncated = $false; ElapsedMs = 3 }
    }

    function New-UnitRow {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: builds or resets in-memory fixture state only.')]
        param([string]$Load = 'loaded', [string]$Active = 'active', [string]$Sub = 'running', [string]$File = 'enabled')
        return @{ Load = $Load; Active = $Active; Sub = $Sub; File = $File }
    }

    function Reset-UnitTable {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: builds or resets in-memory fixture state only.')]
        param()
        $script:Units = @{
            'libvirtd.service'     = New-UnitRow
            'libvirtd.socket'      = New-UnitRow -Sub 'listening'
            'virtlogd.service'     = New-UnitRow
            'virtlogd.socket'      = New-UnitRow -Sub 'listening'
            'virtqemud.service'    = New-UnitRow -Load 'not-found' -Active 'inactive' -Sub 'dead' -File ''
            'virtqemud.socket'     = New-UnitRow -Load 'not-found' -Active 'inactive' -Sub 'dead' -File ''
            'virtnetworkd.service' = New-UnitRow -Load 'not-found' -Active 'inactive' -Sub 'dead' -File ''
            'virtnetworkd.socket'  = New-UnitRow -Load 'not-found' -Active 'inactive' -Sub 'dead' -File ''
        }
    }

    function Format-UnitShow {
        param([string[]]$Unit)
        return (@($Unit | ForEach-Object {
                    $row = $script:Units[$_]
                    "Id=$_`nLoadState=$($row.Load)`nActiveState=$($row.Active)`nSubState=$($row.Sub)`nUnitFileState=$($row.File)"
                }) -join "`n`n") + "`n"
    }

    function Invoke-FixtureNative {
        param([string]$FilePath, [string[]]$ArgumentList, [int]$TimeoutSeconds)
        $remaining = if ($script:Deadline) { Get-YurunaDeadlineRemainingMs -Deadline $script:Deadline } else { [long]::MaxValue }
        $script:Calls.Add([pscustomobject]@{ FilePath = $FilePath; Argv = [string[]]@($ArgumentList); TimeoutSeconds = $TimeoutSeconds; RemainingMs = $remaining })
        switch (Split-Path -Leaf $FilePath) {
            'systemctl' {
                if ($script:SystemctlMissing) { return (New-NativeResult -NotStarted) }
                if ($script:OnShow) { & $script:OnShow }
                return (New-NativeResult -StdOut (Format-UnitShow -Unit @($ArgumentList | Select-Object -Skip 4)))
            }
            'sudo'  { return (& $script:OnSudo -Argv ([string[]]@($ArgumentList))) }
            'virsh' { return (& $script:OnVirsh -Argv ([string[]]@($ArgumentList))) }
        }
        throw "unexpected native call: $FilePath $($ArgumentList -join ' ')"
    }

    function Get-FixtureCall {
        param([string]$Leaf)
        return @($script:Calls | Where-Object { (Split-Path -Leaf $_.FilePath) -eq $Leaf })
    }

    # Default virsh: a domiflist table per VM, net-info from $script:NetActive,
    # net-start flips 'default' to active.
    $script:DefaultOnVirsh = {
        param([string[]]$Argv)
        $argv = @($Argv)
        switch ($argv[2]) {
            'domiflist' {
                $vm = $argv[-1]
                if (-not $script:DomIfList.ContainsKey($vm)) { return (New-NativeResult -ExitCode 1 -StdErr "error: failed to get domain '$vm'") }
                return (New-NativeResult -StdOut $script:DomIfList[$vm])
            }
            'net-info' {
                $net = $argv[3]
                if (-not $script:NetActive.ContainsKey($net)) {
                    return (New-NativeResult -ExitCode 1 -StdErr "error: failed to get network '$net'`nerror: Network not found: no network with matching name '$net'")
                }
                return (New-NativeResult -StdOut "Name:           $net`nUUID:           00000000-0000-0000-0000-000000000000`nActive:         $($script:NetActive[$net])`nPersistent:     yes`n")
            }
            'net-start' {
                $script:NetActive[$argv[3]] = 'yes'
                return (New-NativeResult -StdOut "Network $($argv[3]) started")
            }
        }
        throw "unexpected virsh call: $($argv -join ' ')"
    }

    function Format-DomIfList {
        param([string[]]$Row)
        $lines = @(' Interface   Type      Source            Model    MAC', '---------------------------------------------------------------------')
        return (($lines + @($Row | ForEach-Object { " -           $_   virtio   52:54:00:00:00:01" })) -join "`n") + "`n"
    }

    function Set-FakeProcess {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: writes only into the suite-owned fake process table under the temp root.')]
        param([int]$ProcessID, [string[]]$Argv)
        $dir = Join-Path $script:ProcRoot "$ProcessID"
        $null = New-Item -ItemType Directory -Path $dir -Force
        [IO.File]::WriteAllBytes((Join-Path $dir 'cmdline'), [Text.Encoding]::UTF8.GetBytes((($Argv -join [char]0) + [char]0)))
    }

    function Invoke-Rung {
        param([hashtable]$Extra = @{})
        return Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -Confirm:$false @Extra
    }
}

AfterAll {
    foreach ($nativeName in $script:NativeCommandStubs) { Remove-Item -LiteralPath "Function:global:$nativeName" -ErrorAction SilentlyContinue }

    Remove-YurunaTestTempDir $script:TempRoot
}

Describe 'Start-VirtualizationServiceIfStopped (KVM rung 2)' {
    BeforeEach {
        Reset-UnitTable
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Tick = [long]5000000
        $script:Deadline = New-YurunaDeadline -TotalMs 120000 -ClockTicks { $script:Tick }
        $script:SystemctlMissing = $false
        $script:OnShow = $null
        $script:DomIfList = @{}
        $script:NetActive = @{ default = 'yes' }
        $script:OnVirsh = $script:DefaultOnVirsh
        # A sudo'd start succeeds and the unit becomes active.
        $script:OnSudo = {
            param([string[]]$Argv)
            $unit = @($Argv)[-1]
            $script:Units[$unit] = New-UnitRow
            New-NativeResult
        }
        Mock -ModuleName Yuruna.Host Invoke-BoundedNativeCommand {
            Invoke-FixtureNative -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
        }
        Mock -ModuleName Yuruna.Host Start-Sleep { $script:Tick += [long]$Milliseconds }
    }

    It 'reports already-running with no sudo call when every unit is active' {
        $r = Invoke-Rung
        $r.PSObject.TypeNames | Should -Contain 'Yuruna.VirtualizationStartResult'
        $r.schemaVersion | Should -Be 1
        $r.hostPlatform | Should -Be 'host.ubuntu.kvm'
        $r.outcome | Should -Be 'already-running'
        $r.reason | Should -Be 'already-running'
        $r.layout | Should -Be 'monolithic'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        @($r.actions | Where-Object { $_.kind -eq 'unit-start' }).Count | Should -Be 2
    }

    It 'leaves an idle service behind an active socket alone (socket-live)' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $r = Invoke-Rung
        $r.outcome | Should -Be 'already-running'
        $r.reason | Should -Be 'socket-live'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        ($r.actions | Where-Object { $_.target -eq 'libvirtd.service' }).result | Should -Be 'socket-live'
    }

    It 'starts exactly the stopped libvirtd with sudo -n and confirms it with a fresh read' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $r = Invoke-Rung
        $sudo = Get-FixtureCall 'sudo'
        $sudo.Count | Should -Be 1
        ($sudo[0].Argv -join ' ') | Should -Be '-n systemctl --no-ask-password start libvirtd.service'
        $r.outcome | Should -Be 'started'
        $r.reason | Should -Be 'started'
        $row = $r.actions | Where-Object { $_.target -eq 'libvirtd.service' }
        $row.result | Should -Be 'started'
        $row.before | Should -Be 'inactive/dead'
        $row.after | Should -Be 'active/running'
        @($row.command) | Should -Be @('systemctl', '--no-ask-password', 'start', 'libvirtd.service')
    }

    It 'starts virtlogd before libvirtd when both are stopped' {
        foreach ($unit in 'libvirtd.service', 'libvirtd.socket', 'virtlogd.service', 'virtlogd.socket') {
            $script:Units[$unit] = New-UnitRow -Active 'inactive' -Sub 'dead'
        }
        $r = Invoke-Rung
        $sudo = Get-FixtureCall 'sudo'
        $sudo.Count | Should -Be 2
        $sudo[0].Argv[-1] | Should -Be 'virtlogd.service'
        $sudo[1].Argv[-1] | Should -Be 'libvirtd.service'
        $r.outcome | Should -Be 'started'
    }

    It 'refuses with <Reason> and makes zero mutating calls when <Case>' -ForEach @(
        @{ Case = 'the unit is disabled'; Reason = 'unit-disabled'; Unit = 'libvirtd.service'; Row = @{ Load = 'loaded'; Active = 'inactive'; Sub = 'dead'; File = 'disabled' } }
        @{ Case = 'the unit file is masked'; Reason = 'unit-masked'; Unit = 'virtlogd.service'; Row = @{ Load = 'loaded'; Active = 'inactive'; Sub = 'dead'; File = 'masked' } }
        @{ Case = 'the unit is failed'; Reason = 'unit-failed'; Unit = 'libvirtd.service'; Row = @{ Load = 'loaded'; Active = 'failed'; Sub = 'failed'; File = 'enabled' } }
        @{ Case = 'virtlogd is not loaded'; Reason = 'unit-state-unknown'; Unit = 'virtlogd.service'; Row = @{ Load = 'not-found'; Active = 'inactive'; Sub = 'dead'; File = '' } }
    ) {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        if ($Unit -ne 'libvirtd.service') { $script:Units[$Unit] = $Row } else { $script:Units['libvirtd.service'] = $Row }
        $r = Invoke-Rung
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be $Reason
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        (Get-FixtureCall 'virsh').Count | Should -Be 0
    }

    It 'refuses a mixed layout as ambiguous without starting anything' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['virtqemud.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $r = Invoke-Rung
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'layout-ambiguous'
        $r.layout | Should -Be 'mixed'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
    }

    It 'reports a modular layout as unavailable/layout-unqualified with no action' {
        $script:Units['libvirtd.service'] = New-UnitRow -Load 'not-found' -Active 'inactive' -Sub 'dead' -File ''
        $script:Units['virtqemud.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $r = Invoke-Rung
        $r.outcome | Should -Be 'unavailable'
        $r.reason | Should -Be 'layout-unqualified'
        $r.layout | Should -Be 'modular'
        $r.actions.Count | Should -Be 0
        (Get-FixtureCall 'sudo').Count | Should -Be 0
    }

    It 'refuses with missing-client when systemctl cannot be launched' {
        $script:SystemctlMissing = $true
        $r = Invoke-Rung
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'missing-client'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
    }

    It 'waits for an activating unit that settles and reports already-running' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'activating' -Sub 'start'
        $script:ShowCount = 0
        $script:OnShow = {
            $script:ShowCount++
            if ($script:ShowCount -ge 3) { $script:Units['libvirtd.service'] = New-UnitRow }
        }
        $r = Invoke-Rung
        $r.outcome | Should -Be 'already-running'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        $script:ShowCount | Should -Be 3
    }

    It 'refuses a unit that never settles with unit-transitioning inside the settle window' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'deactivating' -Sub 'stop-sigterm'
        $startTick = $script:Tick
        $r = Invoke-Rung
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'unit-transitioning'
        ($script:Tick - $startTick) | Should -BeLessOrEqual 15000
        ($script:Tick - $startTick) | Should -BeGreaterOrEqual 14000
        (Get-FixtureCall 'sudo').Count | Should -Be 0
    }

    It 'refuses with elevation-refused on <Wording> and carries the exact command' -ForEach @(
        @{ Wording = 'the sudo-rs refusal'; Text = 'sudo: interactive authentication is required' }
        @{ Wording = 'the classic refusal'; Text = 'sudo: a password is required' }
    ) {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:RefusalText = $Text
        $script:OnSudo = { New-NativeResult -ExitCode 1 -StdErr $script:RefusalText }
        $r = Invoke-Rung
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'elevation-refused'
        $row = $r.actions | Where-Object { $_.target -eq 'libvirtd.service' }
        $row.result | Should -Be 'refused'
        @($row.command) | Should -Be @('systemctl', '--no-ask-password', 'start', 'libvirtd.service')
    }

    It 'reads a timed-out start as <Outcome> when the post-read shows <After>' -ForEach @(
        @{ After = 'active'; Outcome = 'started'; Reason = 'started' }
        @{ After = 'inactive'; Outcome = 'unknown'; Reason = 'start-timed-out' }
    ) {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:AfterActive = $After
        $script:OnSudo = {
            if ($script:AfterActive -eq 'active') { $script:Units['libvirtd.service'] = New-UnitRow }
            New-NativeResult -TimedOut
        }
        $r = Invoke-Rung
        $r.outcome | Should -Be $Outcome
        $r.reason | Should -Be $Reason
    }

    It 'reports failed/start-failed for a non-refusal nonzero exit' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:OnSudo = { New-NativeResult -ExitCode 1 -StdErr 'Job for libvirtd.service failed because the control process exited with error code.' }
        $r = Invoke-Rung
        $r.outcome | Should -Be 'failed'
        $r.reason | Should -Be 'start-failed'
    }

    It 'stops after the first failed start and does not start the next unit' {
        foreach ($unit in 'libvirtd.service', 'libvirtd.socket', 'virtlogd.service', 'virtlogd.socket') {
            $script:Units[$unit] = New-UnitRow -Active 'inactive' -Sub 'dead'
        }
        $script:OnSudo = { New-NativeResult -ExitCode 1 -StdErr 'Job failed.' }
        $r = Invoke-Rung
        (Get-FixtureCall 'sudo').Count | Should -Be 1
        $r.outcome | Should -Be 'failed'
        ($r.actions | Where-Object { $_.target -eq 'libvirtd.service' }).result | Should -Be 'skipped'
    }

    It 'previews under -WhatIf with only systemctl show called' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $r = Start-VirtualizationServiceIfStopped -Deadline $script:Deadline -DependentVMName @('svc-a') -WhatIf
        $r.outcome | Should -Be 'preview'
        ($r.actions | Where-Object { $_.target -eq 'libvirtd.service' }).result | Should -Be 'preview'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        (Get-FixtureCall 'virsh').Count | Should -Be 0
        foreach ($call in $script:Calls) { $call.Argv[0] | Should -Be 'show' }
    }

    It 'makes zero native calls when the deadline is already exhausted' {
        $script:Deadline = New-YurunaDeadline -TotalMs 400 -ClockTicks { $script:Tick }
        $r = Invoke-Rung
        $r.outcome | Should -Be 'refused'
        $r.reason | Should -Be 'deadline-exhausted'
        $script:Calls.Count | Should -Be 0
        $r.actions.Count | Should -Be 0
    }

    It 'caps every native call at the ceiling of the remaining time' {
        $script:Deadline = New-YurunaDeadline -TotalMs 7500 -ClockTicks { $script:Tick }
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'activating' -Sub 'start'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:ShowCount = 0
        $script:OnShow = {
            $script:ShowCount++
            if ($script:ShowCount -ge 4) { $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead' }
        }
        $script:DomIfList = @{ 'svc-a' = (Format-DomIfList -Row 'network   default  ') }
        $null = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        $script:Calls.Count | Should -BeGreaterThan 3
        foreach ($call in $script:Calls) {
            $call.TimeoutSeconds | Should -BeGreaterOrEqual 1
            $call.TimeoutSeconds | Should -BeLessOrEqual ([Math]::Ceiling($call.RemainingMs / 1000.0)) -Because "$($call.FilePath) $($call.Argv -join ' ')"
        }
    }

    It 'never throws: a fault before any start is refused, after a start attempt it is unknown' {
        $script:OnShow = { throw 'systemctl exploded' }
        $before = Invoke-Rung
        $before.outcome | Should -Be 'refused'
        $before.reason | Should -Be 'unit-state-unknown'
        (Get-FixtureCall 'sudo').Count | Should -Be 0

        $script:OnShow = $null
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:Units['libvirtd.socket']  = New-UnitRow -Active 'inactive' -Sub 'dead'
        $script:OnSudo = {
            $script:OnShow = { throw 'systemctl exploded after the start' }
            New-NativeResult
        }
        $after = Invoke-Rung
        $after.outcome | Should -Be 'unknown'
        $after.reason | Should -Be 'postcondition-unknown'
    }

    It 'always returns actions as an array of typed rows (zero, one, many)' {
        $script:Units['libvirtd.service'] = New-UnitRow -Load 'not-found' -Active 'inactive' -Sub 'dead' -File ''
        $script:Units['virtqemud.service'] = New-UnitRow -Active 'inactive' -Sub 'dead'
        $zero = Invoke-Rung
        Reset-UnitTable
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead' -File 'disabled'
        $one = Invoke-Rung
        Reset-UnitTable
        $many = Invoke-Rung
        foreach ($case in @(@{ R = $zero; N = 0 }, @{ R = $one; N = 1 }, @{ R = $many; N = 3 })) {
            $case.R.actions.GetType().Name | Should -Be 'Object[]'
            $case.R.actions.Count | Should -Be $case.N
            foreach ($row in $case.R.actions) {
                foreach ($field in 'target', 'kind', 'before', 'after', 'result', 'reason', 'command', 'exitCode', 'timedOut', 'elapsedMs') {
                    $row.PSObject.Properties.Name | Should -Contain $field
                }
                , $row.command | Should -BeOfType [string[]]
            }
        }
    }
}

Describe 'Start-VirtualizationServiceIfStopped -- the default network step' {
    BeforeEach {
        Reset-UnitTable
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Tick = [long]9000000
        $script:Deadline = New-YurunaDeadline -TotalMs 120000 -ClockTicks { $script:Tick }
        $script:SystemctlMissing = $false
        $script:OnShow = $null
        $script:OnSudo = { throw 'no sudo expected in the network step' }
        $script:OnVirsh = $script:DefaultOnVirsh
        $script:DomIfList = @{ 'svc-a' = (Format-DomIfList -Row 'network   default  ') }
        $script:NetActive = @{ default = 'no' }
        Mock -ModuleName Yuruna.Host Invoke-BoundedNativeCommand {
            Invoke-FixtureNative -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
        }
        Mock -ModuleName Yuruna.Host Start-Sleep { $script:Tick += [long]$Milliseconds }
    }

    It 'starts an inactive default network a dependent VM needs, without sudo' {
        $r = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        $starts = @(Get-FixtureCall 'virsh' | Where-Object { $_.Argv -contains 'net-start' })
        $starts.Count | Should -Be 1
        ($starts[0].Argv -join ' ') | Should -Be '--connect qemu:///system net-start default'
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        $r.outcome | Should -Be 'started'
        ($r.actions | Where-Object { $_.kind -eq 'network-start' }).result | Should -Be 'started'
    }

    It 'makes no start call when the default network is already active' {
        $script:NetActive = @{ default = 'yes' }
        $r = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        @(Get-FixtureCall 'virsh' | Where-Object { $_.Argv -contains 'net-start' }).Count | Should -Be 0
        $r.outcome | Should -Be 'already-running'
    }

    It 'never starts an inactive network other than default' {
        $script:DomIfList = @{ 'svc-a' = (Format-DomIfList -Row 'network   yuruna-external') }
        $script:NetActive = @{ default = 'no'; 'yuruna-external' = 'no' }
        $r = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        @(Get-FixtureCall 'virsh' | Where-Object { $_.Argv -contains 'net-start' }).Count | Should -Be 0
        $row = $r.actions | Where-Object { $_.target -eq 'yuruna-external' }
        $row.result | Should -Be 'skipped'
        $row.reason | Should -Be 'network-not-default'
    }

    It 'records vm-unresolved when the dependent VM cannot be listed' {
        $script:DomIfList = @{}
        $r = Invoke-Rung -Extra @{ DependentVMName = @('svc-missing') }
        $row = $r.actions | Where-Object { $_.target -eq 'svc-missing' }
        $row.result | Should -Be 'skipped'
        $row.reason | Should -Be 'vm-unresolved'
        @(Get-FixtureCall 'virsh' | Where-Object { $_.Argv -contains 'net-start' }).Count | Should -Be 0
    }

    It 'records network-undefined when default does not exist' {
        $script:NetActive = @{}
        $r = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        ($r.actions | Where-Object { $_.kind -eq 'network-start' }).reason | Should -Be 'network-undefined'
    }

    It 'records network-state-unknown and starts nothing when the network state cannot be read' {
        $script:NetActive = @{ default = 'perhaps' }
        $r = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        @(Get-FixtureCall 'virsh' | Where-Object { $_.Argv -contains 'net-start' }).Count | Should -Be 0
        $row = $r.actions | Where-Object { $_.kind -eq 'network-start' }
        $row.result | Should -Be 'unknown'
        $row.reason | Should -Be 'network-state-unknown'
        $row.before | Should -Be 'unknown'
        $r.outcome | Should -Be 'unknown'
        $r.reason | Should -Be 'network-state-unknown'
    }

    It 'makes no network call at all without a dependent VM' {
        $r = Invoke-Rung
        (Get-FixtureCall 'virsh').Count | Should -Be 0
        ($r.actions | Where-Object { $_.kind -eq 'network-start' }).reason | Should -Be 'network-not-required'
    }

    It 'skips the network step while the daemon start is refused' {
        $script:Units['libvirtd.service'] = New-UnitRow -Active 'inactive' -Sub 'dead' -File 'disabled'
        $null = Invoke-Rung -Extra @{ DependentVMName = @('svc-a') }
        (Get-FixtureCall 'virsh').Count | Should -Be 0
    }
}

Describe 'Stop-YurunaVMForce (KVM) -- bounded, identity-verified escalation' {
    BeforeEach {
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Deadline = $null
        $script:Keys = [System.Collections.Generic.List[string]]::new()
        $script:RunDir = Join-Path $script:TempRoot ('run-' + [guid]::NewGuid().ToString('N'))
        $script:ProcRoot = Join-Path $script:TempRoot ('proc-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:RunDir, $script:ProcRoot -Force
        $script:PriorRunDir = & $script:Module { $script:KvmQemuRunDir }
        $script:PriorProcRoot = & $script:Module { $script:KvmProcRoot }
        & $script:Module { param($RunDir, $ProcRoot) $script:KvmQemuRunDir = $RunDir; $script:KvmProcRoot = $ProcRoot } $script:RunDir $script:ProcRoot
        $script:DomState = 'running'
        $script:OnVirsh = {
            param([string[]]$Argv)
            $argv = @($Argv)
            switch ($argv[2]) {
                'destroy'  { return (& $script:OnDestroy) }
                'domstate' { return (New-NativeResult -StdOut "$($script:DomState)`n") }
            }
            throw "unexpected virsh call: $($argv -join ' ')"
        }
        $script:OnDestroy = { New-NativeResult -TimedOut }
        $script:OnSudo = {
            Remove-Item -LiteralPath (Join-Path $script:ProcRoot '4242') -Recurse -Force -ErrorAction SilentlyContinue
            New-NativeResult
        }
        Mock -ModuleName Yuruna.Host Invoke-BoundedNativeCommand {
            Invoke-FixtureNative -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
        }
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $script:Keys.Add($Key); $Key }
    }
    AfterEach {
        & $script:Module { param($RunDir, $ProcRoot) $script:KvmQemuRunDir = $RunDir; $script:KvmProcRoot = $ProcRoot } $script:PriorRunDir $script:PriorProcRoot
    }

    It 'returns $true on a successful destroy without reading the pidfile' {
        $script:OnDestroy = { New-NativeResult }
        Mock -ModuleName Yuruna.Host Get-KvmQemuProcessIdentity { throw 'must not be read' }
        Stop-YurunaVMForce -VMName 'vm-a' -Confirm:$false | Should -BeTrue
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        Should -Invoke -ModuleName Yuruna.Host Get-KvmQemuProcessIdentity -Times 0 -Exactly
    }

    It 'returns $true without any kill when libvirt reports the domain shut off after a failed destroy' {
        $script:OnDestroy = { New-NativeResult -ExitCode 1 -StdErr 'error: Failed to destroy domain' }
        $script:DomState = 'shut off'
        Stop-YurunaVMForce -VMName 'vm-a' -Confirm:$false | Should -BeTrue
        (Get-FixtureCall 'sudo').Count | Should -Be 0
    }

    It 'kills only a verified qemu process with sudo -n /bin/kill and returns $true once it is gone' {
        $script:DomState = 'running'
        Set-Content -LiteralPath (Join-Path $script:RunDir 'vm-a.pid') -Value '4242' -NoNewline
        Set-FakeProcess -ProcessID 4242 -Argv @('/usr/bin/qemu-system-x86_64', '-name', 'guest=vm-a,debug-threads=on', '-S')
        Stop-YurunaVMForce -VMName 'vm-a' -StopTimeoutSeconds 6 -Confirm:$false | Should -BeTrue
        $sudo = Get-FixtureCall 'sudo'
        $sudo.Count | Should -Be 1
        ($sudo[0].Argv -join ' ') | Should -Be '-n /bin/kill -9 4242'
    }

    It 'never signals a recycled process id and warns with the unverified key' {
        Set-Content -LiteralPath (Join-Path $script:RunDir 'vm-a.pid') -Value '4242' -NoNewline
        Set-FakeProcess -ProcessID 4242 -Argv @('/usr/bin/python3', 'unrelated.py')
        Stop-YurunaVMForce -VMName 'vm-a' -StopTimeoutSeconds 6 -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        $script:Keys | Should -Contain 'host.kvm_force_stop_pid_unverified'
    }

    It 'never signals the qemu process of a different domain' {
        Set-Content -LiteralPath (Join-Path $script:RunDir 'vm-a.pid') -Value '4242' -NoNewline
        Set-FakeProcess -ProcessID 4242 -Argv @('/usr/bin/qemu-system-x86_64', '-name', 'guest=vm-a,,b,debug-threads=on')
        Stop-YurunaVMForce -VMName 'vm-a' -StopTimeoutSeconds 6 -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        (Get-FixtureCall 'sudo').Count | Should -Be 0
    }

    It 'returns $false and names the sudoers remedy when sudo refuses the signal' {
        Set-Content -LiteralPath (Join-Path $script:RunDir 'vm-a.pid') -Value '4242' -NoNewline
        Set-FakeProcess -ProcessID 4242 -Argv @('/usr/bin/qemu-system-x86_64', '-name', 'guest=vm-a,debug-threads=on')
        $script:OnSudo = { New-NativeResult -ExitCode 1 -StdErr 'sudo: interactive authentication is required' }
        Stop-YurunaVMForce -VMName 'vm-a' -StopTimeoutSeconds 6 -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:Keys | Should -Contain 'host.kvm_force_stop_signal_refused'
    }

    It 'refuses a pidfile that does not hold a usable process id' {
        Set-Content -LiteralPath (Join-Path $script:RunDir 'vm-a.pid') -Value 'not-a-pid' -NoNewline
        Stop-YurunaVMForce -VMName 'vm-a' -StopTimeoutSeconds 4 -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        (Get-FixtureCall 'sudo').Count | Should -Be 0
        $script:Keys | Should -Contain 'host.kvm_force_stop_pidfile_invalid'
    }

    It 'returns within its budget when the process never goes away' {
        Set-Content -LiteralPath (Join-Path $script:RunDir 'vm-a.pid') -Value '4242' -NoNewline
        Set-FakeProcess -ProcessID 4242 -Argv @('/usr/bin/qemu-system-x86_64', '-name', 'guest=vm-a')
        $script:OnSudo = { New-NativeResult }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $result = Stop-YurunaVMForce -VMName 'vm-a' -StopTimeoutSeconds 2 -Confirm:$false
        $sw.Stop()
        $result | Should -BeFalse
        $sw.ElapsedMilliseconds | Should -BeLessThan 5000
    }

    It 'makes no native call under -WhatIf' {
        Stop-YurunaVMForce -VMName 'vm-a' -WhatIf | Should -BeFalse
        $script:Calls.Count | Should -Be 0
    }

    It 'classifies process identity: <Case>' -ForEach @(
        @{ Case = 'escaped comma in the name matches'; Name = 'a,b'; Argv = @('/usr/bin/qemu-system-aarch64', '-name', 'guest=a,,b,debug-threads=on'); Expected = 'match' }
        @{ Case = 'a prefix of an escaped name does not match'; Name = 'a'; Argv = @('/usr/bin/qemu-system-aarch64', '-name', 'guest=a,,b'); Expected = 'mismatch' }
        @{ Case = 'qemu-kvm leaf with a bare name matches'; Name = 'vm-a'; Argv = @('/usr/libexec/qemu-kvm', '-name', 'guest=vm-a'); Expected = 'match' }
        @{ Case = 'an empty command line is gone'; Name = 'vm-a'; Argv = @(); Expected = 'gone' }
    ) {
        if ($Argv.Count -gt 0) { Set-FakeProcess -ProcessID 5151 -Argv $Argv }
        else { $null = New-Item -ItemType Directory -Path (Join-Path $script:ProcRoot '5151') -Force; [IO.File]::WriteAllBytes((Join-Path $script:ProcRoot '5151/cmdline'), [byte[]]@()) }
        $identity = & $script:Module { param($Name) Get-KvmQemuProcessIdentity -ProcessID 5151 -VMName $Name } $Name
        $identity.Identity | Should -Be $Expected
        $gone = & $script:Module { Get-KvmQemuProcessIdentity -ProcessID 6161 -VMName 'vm-a' }
        $gone.Identity | Should -Be 'gone'
    }
}

Describe 'Restore-VMDiskSnapshot (KVM) -- discard current state only after validation' {
    BeforeEach {
        $script:RestoreCalls = [System.Collections.Generic.List[string]]::new()
        $script:SnapshotInfoExit = 0
        $script:SnapshotRevertExit = 0
        $script:RestoreStopSucceeded = $true
        $script:RestoreStateReads = 0
        $script:RestoreStates = @(
            [pscustomobject]@{ State = 'running'; Raw = 'running' }
            [pscustomobject]@{ State = 'stopped'; Raw = 'shut off' }
        )
        Mock -ModuleName Yuruna.Host Invoke-Virsh {
            $script:RestoreCalls.Add(($VirshArgs -join ' '))
            switch ($VirshArgs[0]) {
                'snapshot-info' { $global:LASTEXITCODE = $script:SnapshotInfoExit }
                'snapshot-revert' { $global:LASTEXITCODE = $script:SnapshotRevertExit }
                default { throw "unexpected virsh call: $($VirshArgs -join ' ')" }
            }
        }
        Mock -ModuleName Yuruna.Host Get-KvmDomainState {
            $index = [Math]::Min($script:RestoreStateReads++, $script:RestoreStates.Count - 1)
            $state = $script:RestoreStates[$index]
            $script:RestoreCalls.Add("state:$($state.State):$($state.Raw)")
            $state
        }
        Mock -ModuleName Yuruna.Host Stop-YurunaVM {
            throw 'Rollback must use the force-stop contract'
        }
        Mock -ModuleName Yuruna.Host Stop-YurunaVMForce {
            $script:RestoreCalls.Add('force-stop')
            $script:RestoreStopSucceeded
        }
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $Key }
    }

    It 'validates first, requests an immediate force-stop, and confirms power-off before rollback' {
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        ($script:RestoreCalls -join '|') | Should -Be (
            'snapshot-info --domain vm-a --snapshotname baseline|' +
            'state:running:running|force-stop|state:stopped:shut off|' +
            'snapshot-revert --domain vm-a --snapshotname baseline')
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 1 -Exactly -ParameterFilter {
            $VMName -eq 'vm-a' -and $Confirm -eq $false
        }
        Should -Invoke -ModuleName Yuruna.Host Get-KvmDomainState -Times 2 -Exactly -ParameterFilter {
            $VMName -eq 'vm-a' -and $TimeoutSeconds -eq 20
        }
    }

    It 'does not stop or inspect the domain when the snapshot does not exist' {
        $script:SnapshotInfoExit = 1
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'missing' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:RestoreCalls.Count | Should -Be 1
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Get-KvmDomainState -Times 0 -Exactly
    }

    It 'refuses rollback when the initial domain state is <State>' -ForEach @(
        @{ State = 'unknown' }
        @{ State = 'absent' }
    ) {
        $script:RestoreStates = @([pscustomobject]@{ State = $State; Raw = '' })
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
        $script:RestoreCalls | Where-Object { $_ -like 'snapshot-revert*' } | Should -BeNullOrEmpty
    }

    It 'force-stops the active raw state <Raw> even when normalized to stopped' -ForEach @(
        @{ Raw = 'paused' }
        @{ Raw = 'in shutdown' }
        @{ Raw = 'idle' }
        @{ Raw = 'pmsuspended' }
    ) {
        $script:RestoreStates[0] = [pscustomobject]@{ State = 'stopped'; Raw = $Raw }
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 1 -Exactly
    }

    It 'skips the stop when raw shut off positively confirms the domain is powered off' {
        $script:RestoreStates = @([pscustomobject]@{ State = 'stopped'; Raw = 'shut off' })
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
        $script:RestoreCalls | Should -Contain 'snapshot-revert --domain vm-a --snapshotname baseline'
    }

    It 'explicitly destroys a crashed domain that may still hold the disk' {
        $script:RestoreStates[0] = [pscustomobject]@{ State = 'stopped'; Raw = 'crashed' }
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 1 -Exactly -ParameterFilter {
            $VMName -eq 'vm-a' -and $Confirm -eq $false
        }
        $script:RestoreCalls.IndexOf('force-stop') | Should -BeGreaterThan 0
        $script:RestoreCalls | Should -Contain 'snapshot-revert --domain vm-a --snapshotname baseline'
    }

    It 'does not revert when stopping a retained crashed domain fails' {
        $script:RestoreStates[0] = [pscustomobject]@{ State = 'stopped'; Raw = 'crashed' }
        $script:RestoreStopSucceeded = $false
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 1 -Exactly
        $script:RestoreCalls | Where-Object { $_ -like 'snapshot-revert*' } | Should -BeNullOrEmpty
    }

    It 'does not revert when the force-stop fails' {
        $script:RestoreStopSucceeded = $false
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        $script:RestoreStateReads | Should -Be 1
        $script:RestoreCalls | Where-Object { $_ -like 'snapshot-revert*' } | Should -BeNullOrEmpty
    }

    It 'does not revert after an apparent successful stop without positive power-off: <State>/<Raw>' -ForEach @(
        @{ State = 'unknown'; Raw = '' }
        @{ State = 'absent'; Raw = '' }
        @{ State = 'running'; Raw = 'running' }
        @{ State = 'stopped'; Raw = 'paused' }
        @{ State = 'stopped'; Raw = 'in shutdown' }
        @{ State = 'stopped'; Raw = 'idle' }
        @{ State = 'stopped'; Raw = 'pmsuspended' }
        @{ State = 'stopped'; Raw = 'crashed' }
    ) {
        $script:RestoreStates[1] = [pscustomobject]@{ State = $State; Raw = $Raw }
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        $script:RestoreStateReads | Should -Be 2
        $script:RestoreCalls | Where-Object { $_ -like 'snapshot-revert*' } | Should -BeNullOrEmpty
    }

    It 'propagates a virsh snapshot-revert failure' {
        $script:SnapshotRevertExit = 1
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:RestoreCalls | Should -Contain 'snapshot-revert --domain vm-a --snapshotname baseline'
    }

    It 'makes no native or state-changing call under WhatIf' {
        Restore-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -WhatIf | Should -BeFalse
        $script:RestoreCalls.Count | Should -Be 0
    }

    It 'retains graceful shutdown before saving disk contents' {
        $hostPath = Join-Path $repoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1'
        $ast = Get-YurunaTestFileAst -Path $hostPath
        # The save stops the VM through the stop primitive it hands the
        # shared save.
        $saveText = (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Save-VMDiskSnapshot').Extent.Text
        $saveText | Should -Match 'Stop\s*=\s*\{\s*param\(\$Name\)\s*Stop-KvmVMForSnapshot -VMName \$Name\s*\}'
        $save = Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Stop-KvmVMForSnapshot'
        $stopCalls = @($save.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Stop-YurunaVM'
        }, $true))
        $stopCalls.Count | Should -BeGreaterThan 0
        foreach ($call in $stopCalls) {
            @($call.CommandElements | Where-Object {
                $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Force'
            }).Count | Should -Be 0
        }
    }
}

Describe 'Save-VMDiskSnapshot (KVM) -- confirmed power-off before metadata changes' {
    BeforeEach {
        $script:SaveCalls = [System.Collections.Generic.List[string]]::new()
        $script:SaveReads = 0
        $script:SaveStates = @(
            [pscustomobject]@{ State = 'running'; Raw = 'running' }
            [pscustomobject]@{ State = 'stopped'; Raw = 'shut off' }
        )
        $script:SaveGraceful = $true
        $script:SaveForce = $true
        Mock -ModuleName Yuruna.Host Get-KvmDomainState {
            $index = [Math]::Min($script:SaveReads++, $script:SaveStates.Count - 1)
            $row = $script:SaveStates[$index]
            $script:SaveCalls.Add("state:$($row.State):$($row.Raw)")
            $row
        }
        Mock -ModuleName Yuruna.Host Stop-YurunaVM { $script:SaveCalls.Add('graceful'); $script:SaveGraceful }
        Mock -ModuleName Yuruna.Host Stop-YurunaVMForce { $script:SaveCalls.Add('force'); $script:SaveForce }
        Mock -ModuleName Yuruna.Host Rename-YurunaVM { $script:SaveCalls.Add('rename'); $true }
        Mock -ModuleName Yuruna.Host Invoke-Virsh { $script:SaveCalls.Add(($VirshArgs -join ' ')); $global:LASTEXITCODE = 0 }
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $Key }
        # The persisted name and its aside are free; the working VM's power
        # state is what Get-KvmDomainState answers above.
        Mock -ModuleName Yuruna.Host Get-VMState { 'absent' }
        Mock -ModuleName Yuruna.Host Get-VMDiskSnapshotState { 'present' }
    }

    It 'confirms graceful power-off before promoting the VM and replacing its snapshot' {
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        ($script:SaveCalls -join '|') | Should -Be (
            'state:running:running|graceful|state:stopped:shut off|rename|' +
            'snapshot-delete baseline --snapshotname baseline|' +
            'snapshot-create-as --domain baseline --name baseline --atomic')
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
    }

    It 'confirms force-stop fallback after graceful shutdown fails' {
        $script:SaveGraceful = $false
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        ($script:SaveCalls -join '|') | Should -Match '^state:running:running\|graceful\|force\|state:stopped:shut off\|rename\|'
    }

    It 'requires power-off for a normalized stopped domain with raw state <Raw>' -ForEach @(
        @{ Raw = 'paused' }
        @{ Raw = 'in shutdown' }
        @{ Raw = 'idle' }
        @{ Raw = 'pmsuspended' }
        @{ Raw = 'crashed' }
    ) {
        $script:SaveStates[0] = [pscustomobject]@{ State = 'stopped'; Raw = $Raw }
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 1 -Exactly -ParameterFilter { -not $Force }
        $script:SaveReads | Should -Be 2
    }

    It 'does not stop an already powered-off domain' {
        $script:SaveStates = @([pscustomobject]@{ State = 'stopped'; Raw = 'shut off' })
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeTrue
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVM -Times 0 -Exactly
        Should -Invoke -ModuleName Yuruna.Host Stop-YurunaVMForce -Times 0 -Exactly
        $script:SaveReads | Should -Be 1
    }

    It 'preserves the source name and metadata when initial state is <State>' -ForEach @(
        @{ State = 'unknown' }
        @{ State = 'absent' }
    ) {
        $script:SaveStates = @([pscustomobject]@{ State = $State; Raw = '' })
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        $script:SaveCalls.Count | Should -Be 1
    }

    It 'preserves the source name and metadata when both shutdown paths fail' {
        $script:SaveGraceful = $false
        $script:SaveForce = $false
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        ($script:SaveCalls -join '|') | Should -Be 'state:running:running|graceful|force'
    }

    It 'preserves the source name and metadata after an apparent successful stop: <State>/<Raw>' -ForEach @(
        @{ State = 'unknown'; Raw = '' }
        @{ State = 'absent'; Raw = '' }
        @{ State = 'running'; Raw = 'running' }
        @{ State = 'stopped'; Raw = 'paused' }
        @{ State = 'stopped'; Raw = 'in shutdown' }
        @{ State = 'stopped'; Raw = 'idle' }
        @{ State = 'stopped'; Raw = 'pmsuspended' }
        @{ State = 'stopped'; Raw = 'crashed' }
    ) {
        $script:SaveStates[1] = [pscustomobject]@{ State = $State; Raw = $Raw }
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false | Should -BeFalse
        $script:SaveReads | Should -Be 2
        @($script:SaveCalls | Where-Object { $_ -eq 'rename' -or $_ -like 'snapshot-*' }).Count | Should -Be 0
    }

    It 'leaves metadata intact when the provider throws after stopping' {
        Mock -ModuleName Yuruna.Host Get-KvmDomainState {
            if ($script:SaveReads++ -gt 0) { throw 'Provider disconnected.' }
            $script:SaveStates[0]
        }
        { Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -Confirm:$false } | Should -Throw 'Provider disconnected.'
        @($script:SaveCalls | Where-Object { $_ -eq 'rename' -or $_ -like 'snapshot-*' }).Count | Should -Be 0
    }

    It 'makes no native or state-changing call under WhatIf' {
        Save-VMDiskSnapshot -VMName 'vm-a' -ID 'baseline' -WhatIf | Should -BeFalse
        $script:SaveCalls.Count | Should -Be 0
    }
}

Describe 'Rename-YurunaVM (KVM) -- positive stopped source' {
    BeforeEach {
        $script:VirshCalls = [System.Collections.Generic.List[string]]::new()
        $script:Keys = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Yuruna.Host Invoke-Virsh { $script:VirshCalls.Add(($VirshArgs -join ' ')); $global:LASTEXITCODE = 0; @() }
        Mock -ModuleName Yuruna.Host Format-YurunaOperatorMessage { $script:Keys.Add($Key); $Key }
    }

    It 'refuses without domrename when the source is <State> (<Raw>)' -ForEach @(
        @{ State = 'unknown'; Raw = '' }
        @{ State = 'running'; Raw = 'running' }
        @{ State = 'stopped'; Raw = 'paused' }
        @{ State = 'stopped'; Raw = 'in shutdown' }
        @{ State = 'stopped'; Raw = 'pmsuspended' }
        @{ State = 'stopped'; Raw = 'crashed' }
    ) {
        $script:SourceState = $State
        $script:SourceRaw = $Raw
        Mock -ModuleName Yuruna.Host Get-KvmDomainState {
            if ($VMName -eq 'src') { [pscustomobject]@{ State = $script:SourceState; Raw = $script:SourceRaw; Reason = 'observed' } }
            else { [pscustomobject]@{ State = 'absent'; Raw = ''; Reason = 'not-found' } }
        }
        Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:VirshCalls | Where-Object { $_ -like 'domrename*' } | Should -BeNullOrEmpty
        $script:Keys | Should -Contain 'host.kvm_rename_source_not_stopped'
        Should -Invoke -ModuleName Yuruna.Host Get-KvmDomainState -Times 1 -Exactly -ParameterFilter { $VMName -eq 'src' }
    }

    It 'refuses when the destination is unknown rather than absent' {
        Mock -ModuleName Yuruna.Host Get-KvmDomainState {
            if ($VMName -eq 'src') { [pscustomobject]@{ State = 'stopped'; Raw = 'shut off'; Reason = 'observed' } }
            else { [pscustomobject]@{ State = 'unknown'; Raw = ''; Reason = 'timeout' } }
        }
        Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false -WarningAction SilentlyContinue | Should -BeFalse
        $script:VirshCalls | Where-Object { $_ -like 'domrename*' } | Should -BeNullOrEmpty
    }

    It 'renames a positively stopped source onto a positively absent destination' {
        Mock -ModuleName Yuruna.Host Get-KvmDomainState {
            if ($VMName -eq 'src') { [pscustomobject]@{ State = 'stopped'; Raw = 'shut off'; Reason = 'observed' } }
            else { [pscustomobject]@{ State = 'absent'; Raw = ''; Reason = 'not-found' } }
        }
        $prior = & $script:Module { $script:VMRootDir }
        & $script:Module { param($Dir) $script:VMRootDir = $Dir } (Join-Path $script:TempRoot 'no-vms')
        try {
            Rename-YurunaVM -VMName 'src' -NewName 'dst' -Confirm:$false | Should -BeTrue
        } finally {
            & $script:Module { param($Dir) $script:VMRootDir = $Dir } $prior
        }
        $script:VirshCalls | Should -Contain 'domrename src dst'
    }
}

Describe 'KVM host storage layout' {
    It 'resolves VM media inside the checkout and keeps port maps in per-user state' {
        $locations = & $script:Module {
            @{
                Repo = $script:RepoRoot
                VmRoot = $script:VMRootDir
                PortMap = $script:PortMapDir
            }
        }
        $storage = Join-Path $locations.Repo 'data'
        $locations.VmRoot | Should -BeExactly (Join-Path $storage 'vms')
        $locations.PortMap | Should -BeExactly (Join-Path $HOME '.yuruna/portmap')
        Get-YurunaVMImagePath -GuestKey 'guest.ubuntu.server.24' | Should -BeExactly (
            Join-Path $storage 'image/ubuntu.env/host.ubuntu.kvm.guest.ubuntu.server.24.iso')
    }
}

Describe 'Assert-Virtualization (KVM) -- idle socket activation' {
    BeforeEach {
        Mock -ModuleName Yuruna.Host Test-Path { $true } -ParameterFilter { $LiteralPath -eq '/dev/kvm' }
        $script:SocketState = 'active'
        $script:VirshExit = 0
        Mock -ModuleName Yuruna.Host systemctl {
            $unit = @($args)[1]
            if ($unit -eq 'libvirtd') { $global:LASTEXITCODE = 3; 'inactive' }
            elseif ($unit -eq 'libvirtd.socket') { $global:LASTEXITCODE = 0; $script:SocketState }
            else { $global:LASTEXITCODE = 4; 'unknown' }
        }
        Mock -ModuleName Yuruna.Host Invoke-Virsh { $global:LASTEXITCODE = $script:VirshExit; @() } -ParameterFilter { ($VirshArgs -join ' ') -eq 'list --name' }
    }

    It 'accepts an idle libvirtd behind a listening socket when the virsh round trip succeeds' {
        Assert-Virtualization | Should -BeTrue
    }

    It 'still fails when neither libvirtd nor its socket runs' {
        $script:SocketState = 'inactive'
        Assert-Virtualization | Should -BeFalse
    }

    It 'still fails when the round trip fails behind a listening socket' {
        $script:VirshExit = 1
        Assert-Virtualization | Should -BeFalse
    }
}
