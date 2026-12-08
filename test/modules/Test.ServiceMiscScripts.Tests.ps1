<#PSScriptInfo
.VERSION 2026.12.07
.GUID 424533be-1c51-4584-9728-27ea5064d2b7
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test cleanup ocr pester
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
    Structural (AST) guards on the service VM lifecycle scripts and two
    maintenance entry-point scripts (Remove-TestVMFiles.ps1 and
    Test-WinRtOcr.ps1), plus an isolated run of Stop-CachingProxyServiceVM.ps1.
.DESCRIPTION
    These scripts run top-to-bottom with `exit` and heavy I/O (host contract
    imports, virsh/utmctl, process control), so they are not invoked in-process
    here; the tests parse each file and assert the required SHAPE via AST nodes
    (loop conditions, method invocations, string literals, variable references)
    rather than raw source text, so a code comment cannot satisfy a guard. The
    executions are the service stops: in a separate runspace with every host
    effect stubbed, and, for their refusals, as the -File target of a process
    of their own beside stand-in modules.

    Pinned invariants:
      * Every service Start/Stop script records its intent and takes the
        service's operation lock (Enter-YurunaServiceOperation) after the
        libvirt group relaunch and before its first mutation, names the
        roster key whose manifest lists that script, and runs every later
        exit through a finally that records the result
        (Exit-YurunaServiceOperation) -- the refusal is the only exit
        outside it. Start scripts recheck the intent before building the VM.
      * The caching-proxy stop confirms the stop only from a final state of
        absent read after the removal, and reports anything else as failed.
        On Windows it leaves the VM's disk directory to the host contract's
        Remove-VM, which it calls for an absent VM too, and never deletes a
        disk directory itself.
      * Every Write-Error in a service script passes -ErrorAction Continue.
        Start-Syzygy runs these scripts under ErrorActionPreference Stop,
        where a bare Write-Error is a terminating error that ends the script
        before its exit; the stops are run that way to prove the caller
        reads the refusal from the exit code and goes on.
      * The caching-proxy start makes no bare utmctl call: status and start go
        through the macOS driver's bounded wrappers, or the shared bounded
        runner when the driver is not loaded.
      * The UTM stop-wait loops on a [DateTime]::UtcNow deadline with no
        iteration accumulator (no += / ++ in the loop body, and no variable
        named $waited), and surfaces an unconfirmed stop before the delete.
        The wait lives in Wait-UtmVMPoweredOff, which the host driver's
        Remove-VM runs before deleting a bundle; the guard is scoped to that
        one function so unrelated loops elsewhere in the driver -- some of
        which legitimately count iterations -- cannot satisfy or trip it.
      * Test-WinRtOcr.ps1 names its temp OCR script with a per-run GUID, so
        concurrent runs cannot collide on a fixed shared name.

    These are structural guards: they verify the required nodes are present and
    correctly shaped, not that the scripts execute correctly end to end.

    The throw-based Assert-* helpers live in the file's BeforeAll, which is the
    scope Pester 5 shares with the It blocks; defining them at script scope
    instead makes every It fail on a missing command rather than on an
    assertion.
#>

Describe 'service VM operation dry runs' {
    It 'returns before any side effects for every VM start and stop' {
        $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath))
        $serviceDir = Join-Path $repoRoot 'test/service'
        $scripts = @(Get-ChildItem -LiteralPath $serviceDir -Filter '*-?*ServiceVM.ps1' -File)
        Assert-Equal -Expected 8 -Actual $scripts.Count -Because 'all four VM service pairs must participate'
        foreach ($script in $scripts) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script.FullName, [ref]$null, [ref]$errors)
            Assert-Equal -Expected 0 -Actual @($errors).Count -Because "$($script.Name) must parse"
            $first = $ast.EndBlock.Statements[0]
            Assert-True ($first -is [System.Management.Automation.Language.IfStatementAst]) `
                "$($script.Name) must gate before imports or any other operation"
            Assert-True ($first.Extent.Text -match '\$PSCmdlet\.ShouldProcess\(') "$($script.Name) must honor WhatIf"
            # Execute only the real parameter block and first guard. A broken
            # guard reaches this throw, never the launcher's external operations.
            $attributes = @($ast.ParamBlock.Attributes | ForEach-Object { $_.Extent.Text }) -join "`n"
            $guard = [scriptblock]::Create($attributes + "`n" + $ast.ParamBlock.Extent.Text + "`n" + $first.Extent.Text + "`nthrow 'dry run reached side effects'")
            & $guard -WhatIf
            if ($script.Name -eq 'Start-PoolControlServiceVM.ps1') { & $guard -HostSideProof -WhatIf }
        }
    }
}

Describe 'caching proxy stop state across hosts' {
    It 'withdraws the cached address before <Platform> teardown, preserves the password and confirms the stop from the final state' -TestCases @(
        @{ Platform = 'Windows' }, @{ Platform = 'MacOS' }, @{ Platform = 'Linux' }
    ) {
        param($Platform)
        $result = Invoke-CachingProxyStopFixture -Platform $Platform -RemovalSticks $true
        Assert-Equal -Expected 0 -Actual $result.Errors -Because "the isolated $Platform stop script must execute cleanly"
        Assert-Equal -Expected 1 -Actual $result.Returned -Because 'the real stop script must return to the fixture'
        Assert-Equal -Expected 1 -Actual $result.ClearCount -Because 'each host withdraws the persisted address exactly once'
        Assert-StringEqual -Expected '' -Actual $result.AddressAtRemoval -Because 'VM removal must not leave a reusable stale proxy address'
        Assert-StringEqual -Expected 'retained-password' -Actual $result.Password -Because 'stopping the VM must preserve the persistent credential'
        Assert-StringEqual -Expected 'enter,clear-lock' -Actual (($result.Order | Where-Object { $_ -in @('enter', 'clear-lock') }) -join ',') `
            -Because 'the stop intent and operation lock come before the first mutation'
        Assert-StringEqual -Expected 'confirmed|absent' -Actual $result.ExitCall -Because 'a removal that left the VM absent confirms the stop'
        Assert-Equal -Expected 0 -Actual $result.ExitCode
        Assert-Equal -Expected 0 -Actual $result.Warnings
        Assert-True (@($result.Order | Where-Object { $_ -like 'portmap:*' }).Count -gt 0) 'the stop tears down the host port forwards'
        Assert-StringEqual -Expected 'portmap:caching-proxy-service' -Actual (@($result.Order | Where-Object { $_ -like 'portmap:*' } | Sort-Object -Unique) -join ',') `
            -Because 'the cache removes only the forwards it holds, never another service''s'
    }

    It 'reports a <Platform> removal that left the VM registered as a failed stop' -TestCases @(
        @{ Platform = 'Windows' }, @{ Platform = 'MacOS' }, @{ Platform = 'Linux' }
    ) {
        param($Platform)
        $result = Invoke-CachingProxyStopFixture -Platform $Platform -RemovalSticks $false
        Assert-Equal -Expected 0 -Actual $result.Errors -Because 'a failed stop is a warning and an exit code, not an error record'
        Assert-StringEqual -Expected 'failed|running' -Actual $result.ExitCall -Because 'the stop request stands, recorded as failed'
        Assert-Equal -Expected 1 -Actual $result.ExitCode
        Assert-Equal -Expected 1 -Actual $result.Warnings
        Assert-Match 'runner\.service_stop_final_state_unexpected' $result.WarningText
    }

    It 'refuses, changing nothing, when the stop cannot be recorded' {
        $result = Invoke-CachingProxyStopFixture -Platform 'Linux' -RemovalSticks $true -Refuse
        Assert-Equal -Expected 1 -Actual $result.Errors -Because 'the refusal is reported'
        Assert-Equal -Expected 1 -Actual $result.ExitCode
        Assert-Equal -Expected 0 -Actual $result.ClearCount -Because 'nothing was changed'
        Assert-StringEqual -Expected 'enter' -Actual ($result.Order -join ',') -Because 'no mutation follows a refusal'
        Assert-StringEqual -Expected '' -Actual $result.ExitCall -Because 'a refused operation has nothing to close'
    }
}

Describe 'service VM lifecycle scripts record their intent around every mutation' {
    It '<Name> records its intent after the relaunch and before its first mutation, under its own roster key' -ForEach @(
        @{ Name = 'Stop-CachingProxyServiceVM.ps1'; FirstMutation = @('Clear-CachingProxyServiceLock') }
        @{ Name = 'Stop-StashServiceVM.ps1'; FirstMutation = @('Remove-ExtensionServiceMarker') }
        @{ Name = 'Stop-PoolControlServiceVM.ps1'; FirstMutation = @('Stop-Process', 'Remove-ExtensionServiceMarker') }
        @{ Name = 'Stop-DownloadAgentServiceVM.ps1'; FirstMutation = @('Remove-ExtensionServiceMarker') }
        @{ Name = 'Start-CachingProxyServiceVM.ps1'; FirstMutation = @('Enter-CachingProxyServiceLock') }
        @{ Name = 'Start-StashServiceVM.ps1'; FirstMutation = @('Remove-YurunaServiceVmAdvertisement', 'Invoke-YurunaServiceVmBuild') }
        @{ Name = 'Start-PoolControlServiceVM.ps1'; FirstMutation = @('Remove-YurunaServiceVmAdvertisement', 'Invoke-YurunaServiceVmBuild') }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; FirstMutation = @('Remove-YurunaServiceVmAdvertisement', 'Invoke-YurunaServiceVmBuild') }
    ) {
        $target = Resolve-LifecycleScript $Name
        $ast = $target.Ast
        $enter = @(Get-CommandCallAst -Ast $ast -Name 'Enter-YurunaServiceOperation')
        Assert-True ($enter.Count -ge 1) "$Name records its intent"
        $relaunch = @(Get-CommandCallAst -Ast $ast -Name 'Invoke-LibvirtGroupReExecIfNeeded')
        Assert-True ($relaunch.Count -eq 1 -and $relaunch[0].Extent.EndOffset -lt $enter[0].Extent.StartOffset) `
            "$Name records the intent after the relaunch, so the relaunched child is the one that holds the lock"
        $first = @(foreach ($m in $FirstMutation) { Get-CommandCallAst -Ast $ast -Name $m }) | Sort-Object { $_.Extent.StartOffset } | Select-Object -First 1
        Assert-True ($null -ne $first) "$Name still performs its first mutation ($($FirstMutation -join ', '))"
        Assert-True ($enter[0].Extent.EndOffset -lt $first.Extent.StartOffset) "$Name records the intent before '$($first.GetCommandName())'"
        $expectedKey = $script:ScriptKey[$Name]
        if ($target.Shared) {
            $wrapperText = Get-Content -Raw -LiteralPath $target.Wrapper
            Assert-True ($wrapperText.Contains("-ServiceKey '$expectedKey'") -and $wrapperText.Contains('-CallerScript $PSCommandPath')) `
                "$Name hands the shared script its '$expectedKey' roster key and its own name"
            # A wrapper with an operation of its own (pool-control's host-side
            # proof) records it under its own key and name.
            foreach ($call in @(Get-CommandCallAst -Ast $target.WrapperAst -Name 'Enter-YurunaServiceOperation')) {
                Assert-StringEqual -Expected "'$expectedKey'" -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Key')
                Assert-StringEqual -Expected "'$Name'" -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Script')
            }
        }
        foreach ($call in $enter) {
            $wantedKey = if ($target.Shared) { '$ServiceKey' } else { "'$expectedKey'" }
            Assert-StringEqual -Expected $wantedKey -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Key') `
                -Because "$Name is listed by the '$expectedKey' manifest"
            $operation = if ($Name -like 'Stop-*') { 'Stop' } else { 'Start' }
            Assert-StringEqual -Expected $operation -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Operation')
            $wantedScript = if ($target.Shared) { '(Split-Path -Leaf $CallerScript)' } else { "'$Name'" }
            Assert-StringEqual -Expected $wantedScript -Actual (Get-NamedArgumentText -CommandAst $call -ParameterName 'Script')
        }
    }

    It '<Name> closes the operation in a finally on every exit after the intent, except the refusal' -ForEach @(
        @{ Name = 'Stop-CachingProxyServiceVM.ps1' }, @{ Name = 'Stop-StashServiceVM.ps1' }, @{ Name = 'Stop-PoolControlServiceVM.ps1' }
        @{ Name = 'Stop-DownloadAgentServiceVM.ps1' }, @{ Name = 'Start-CachingProxyServiceVM.ps1' }, @{ Name = 'Start-StashServiceVM.ps1' }
        @{ Name = 'Start-PoolControlServiceVM.ps1' }, @{ Name = 'Start-DownloadAgentServiceVM.ps1' }
    ) {
        $target = Resolve-LifecycleScript $Name
        $opening = @($target.Ast) + @($target.WrapperAst | Where-Object { $target.Shared -and @(Get-CommandCallAst -Ast $_ -Name 'Enter-YurunaServiceOperation').Count -gt 0 })
        foreach ($ast in $opening) {
            $enter = @(Get-CommandCallAst -Ast $ast -Name 'Enter-YurunaServiceOperation') | Sort-Object { $_.Extent.StartOffset }
            $guards = @($ast.FindAll({ param($n)
                        $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally -and
                        @($n.Finally.FindAll({ param($m) $m -is [System.Management.Automation.Language.CommandAst] -and $m.GetCommandName() -eq 'Exit-YurunaServiceOperation' }, $true)).Count -gt 0
                    }, $true))
            Assert-Equal -Expected $enter.Count -Actual $guards.Count -Because "$Name closes each operation it opens"
            $refusals = @($ast.FindAll({ param($n)
                        $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -match 'serviceOp\.Proceed'
                    }, $true))
            $leaked = @()
            foreach ($ex in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true))) {
                if ($ex.Extent.StartOffset -le $enter[0].Extent.EndOffset) { continue }
                $covered = $false
                foreach ($g in @($guards) + @($refusals)) {
                    if ($g.Extent.StartOffset -le $ex.Extent.StartOffset -and $g.Extent.EndOffset -ge $ex.Extent.EndOffset) { $covered = $true }
                }
                if (-not $covered) { $leaked += $ex.Extent.StartLineNumber }
            }
            Assert-NoFinding -Finding @($leaked | ForEach-Object { "$Name line $_" }) -Because 'an exit outside the finally would leave the operation lock held and the intent pending'
            foreach ($g in $guards) {
                $confirmed = @($g.Body.FindAll({ param($n)
                            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$serviceOpResult' -and $n.Right.Extent.Text -eq "'confirmed'"
                        }, $true))
                Assert-True ($confirmed.Count -ge 1) "$Name confirms its operation somewhere inside the guarded section"
            }
        }
    }

    It '<Name> rechecks its intent before it builds the VM' -ForEach @(
        @{ Name = 'Start-StashServiceVM.ps1'; Mutation = 'Invoke-YurunaServiceVmBuild' }, @{ Name = 'Start-PoolControlServiceVM.ps1'; Mutation = 'Invoke-YurunaServiceVmBuild' }
        @{ Name = 'Start-DownloadAgentServiceVM.ps1'; Mutation = 'Invoke-YurunaServiceVmBuild' }, @{ Name = 'Start-CachingProxyServiceVM.ps1'; Mutation = 'Initialize-YurunaHost' }
    ) {
        $ast = (Resolve-LifecycleScript $Name).Ast
        $enter = @(Get-CommandCallAst -Ast $ast -Name 'Enter-YurunaServiceOperation')[0]
        if ($Mutation -eq 'Invoke-YurunaServiceVmBuild') {
            # The shared builder invocation owns the recheck: it is handed the operation context and asks
            # whether the intent is still current before it launches the builder.
            $build = @(Get-CommandCallAst -Ast $ast -Name 'Invoke-YurunaServiceVmBuild')[0]
            Assert-True ($null -ne $build -and $build.Extent.Text -match '-OperationContext \$serviceOp') "$Name hands the shared builder its operation context"
            Assert-True ($enter.Extent.EndOffset -lt $build.Extent.StartOffset) 'the builder is invoked after the intent it checks'
            $vmModule = Get-ScriptAst (Join-Path (Split-Path -Parent $script:serviceDir) 'modules/Test.ServiceVm.psm1')
            $builder = $vmModule.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-YurunaServiceVmBuild' }, $true)
            $inner = @(Get-CommandCallAst -Ast $builder -Name 'Test-YurunaServiceOperationCurrent')
            $launch = @(Get-CommandCallAst -Ast $builder -Name 'Invoke-YurunaServiceVmBuilderRun')
            Assert-True ($inner.Count -ge 1) "$Name's shared builder rechecks the intent generation"
            Assert-True ($launch.Count -ge 1 -and $inner[0].Extent.StartOffset -lt $launch[0].Extent.StartOffset) "$Name rechecks before the VM is built"
        } else {
            $recheck = @(Get-CommandCallAst -Ast $ast -Name 'Test-YurunaServiceOperationCurrent')
            Assert-True ($recheck.Count -ge 1) "$Name rechecks the intent generation"
            # The caching proxy tears the old VM down first; the recheck guards
            # the 'Remove existing VM' region.
            $offset = $ast.Extent.Text.IndexOf('# --- REGION: Remove existing VM', [StringComparison]::Ordinal)
            Assert-True ($recheck[0].Extent.StartOffset -lt $offset) "$Name rechecks before the VM is torn down"
            Assert-True ($enter.Extent.EndOffset -lt $recheck[0].Extent.StartOffset) 'the recheck follows the intent it checks'
        }
    }

    It 'Start-CachingProxyServiceVM.ps1 makes no bare utmctl call' {
        # utmctl reaches UTM over Apple Events; an unanswered consent dialog
        # never returns, so every call goes through a bounded runner.
        $ast = Get-ScriptAst (Join-Path $script:serviceDir 'Start-CachingProxyServiceVM.ps1')
        Assert-Equal -Expected 0 -Actual @(Get-CommandCallAst -Ast $ast -Name 'utmctl').Count -Because 'a bare utmctl call can hang the bring-up'
        $assign = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$cpUtmctl' }, $true))
        Assert-Equal -Expected 1 -Actual $assign.Count
        $router = $assign[0].Right.Expression.ScriptBlock.GetScriptBlock()
        $calls = [System.Collections.Generic.List[string]]::new()
        $withDriver = {
            param($Router, $Calls)
            # Read by the stand-ins below; bound here so the use is visible.
            $null = $Calls
            function Invoke-UtmctlProbe { param([string[]]$Arguments, [int]$TimeoutSeconds, [switch]$Quiet) $Calls.Add("probe:$($Arguments -join ' '):${TimeoutSeconds}:$Quiet"); @{ Started = $true; ExitCode = 0 } }
            function Invoke-UtmctlLifecycle { param([string]$Verb, [string]$VMName, [int]$TimeoutSeconds, [switch]$Quiet) $Calls.Add("lifecycle:$Verb ${VMName}:${TimeoutSeconds}:$Quiet"); @{ Started = $true; ExitCode = 0 } }
            function Invoke-BoundedNativeCommand { param([string]$FilePath, [string[]]$ArgumentList, [int]$TimeoutSeconds) $Calls.Add("native:$FilePath $($ArgumentList -join ' '):$TimeoutSeconds"); @{ Started = $true; ExitCode = 0 } }
            $null = & $Router 'status' 'cache-vm' 7
            $null = & $Router 'start' 'cache-vm' 120
        }
        $shell = [PowerShell]::Create()
        try {
            [void]$shell.AddScript($withDriver.ToString()).AddArgument($router).AddArgument($calls)
            $null = $shell.Invoke()
        } finally { $shell.Dispose() }
        Assert-StringEqual -Expected 'probe:status cache-vm:7:True|lifecycle:start cache-vm:120:True' -Actual ($calls -join '|') -Because 'the driver''s bounded wrappers are used when loaded'
        $calls.Clear()
        $withoutDriver = {
            param($Router, $Calls)
            $null = $Calls
            function Invoke-BoundedNativeCommand { param([string]$FilePath, [string[]]$ArgumentList, [int]$TimeoutSeconds) $Calls.Add("native:$FilePath $($ArgumentList -join ' '):$TimeoutSeconds"); @{ Started = $true; ExitCode = 0 } }
            $null = & $Router 'status' 'cache-vm' 7
        }
        $shell = [PowerShell]::Create()
        try {
            [void]$shell.AddScript($withoutDriver.ToString()).AddArgument($router).AddArgument($calls)
            $null = $shell.Invoke()
        } finally { $shell.Dispose() }
        Assert-StringEqual -Expected 'native:utmctl status cache-vm:7' -Actual ($calls -join '|') -Because 'without the driver the shared bounded runner calls utmctl by name'
    }

    It 'Start-CachingProxyServiceVM.ps1 reports a failed utmctl start through the catalog, and ends the registration wait on time' {
        $ast = Get-ScriptAst (Join-Path $script:serviceDir 'Start-CachingProxyServiceVM.ps1')
        $startFailure = @(Get-CommandCallAst -Ast $ast -Name 'Write-Error' | Where-Object { $_.Extent.Text -match 'utmctl start|utmctl_start' })
        Assert-Equal -Expected 1 -Actual $startFailure.Count
        $keys = @($startFailure[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object Value)
        Assert-True ($keys -contains 'runner.service_cachingproxy_utmctl_start_failed') 'the failure text comes from the catalog'
        $window = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$cpRegisterLeft' }, $true))
        Assert-Equal -Expected 1 -Actual $window.Count
        Assert-True ($window[0].Right.Extent.Text -notmatch 'Max\(1') 'a probe never gets more time than the window has left'
        $stop = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$cpRegisterLeft -lt 1' }, $true))
        Assert-Equal -Expected 1 -Actual $stop.Count -Because 'no probe starts with under a second of the window left'
    }

    It 'Stop-PoolControlServiceVM.ps1 keeps the marker, and records a failed stop, when a live host process could not be verified' {
        $result = Invoke-PoolControlStopFixture -HostProcess 'unverified'
        Assert-Equal -Expected 0 -Actual $result.Errors
        Assert-StringEqual -Expected 'enter' -Actual ($result.Order -join ',') -Because 'the process is left running and its marker kept, and the stop halts before the VM is touched, so a later stop can still find both'
        Assert-StringEqual -Expected 'failed|host-process-running' -Actual $result.ExitCall -Because 'an absent VM does not make the stop complete while the process runs'
        Assert-Equal -Expected 1 -Actual $result.ExitCode
        Assert-True ($result.Warnings -contains 'runner.service_poolcontrol_pid_unverified') 'the unverified pid is named'
        Assert-True ($result.Warnings -contains 'runner.service_poolcontrol_stop_incomplete') 'the incomplete stop is named'
    }

    It 'Stop-PoolControlServiceVM.ps1 stops a verified host process, or none at all, and then clears the marker: <HostProcess>' -ForEach @(
        @{ HostProcess = 'verified'; Order = 'enter,stop-process,remove-marker,portmap:pool-control-service,remove-vm'; StoppedPid = 4242 }
        @{ HostProcess = 'exited'; Order = 'enter,remove-marker,portmap:pool-control-service,remove-vm'; StoppedPid = 0 }
        @{ HostProcess = 'none'; Order = 'enter,remove-marker,portmap:pool-control-service,remove-vm'; StoppedPid = 0 }
    ) {
        $result = Invoke-PoolControlStopFixture -HostProcess $HostProcess
        Assert-Equal -Expected 0 -Actual $result.Errors -Because ($result.ErrorMessages -join ' | ')
        Assert-StringEqual -Expected $Order -Actual ($result.Order -join ',')
        Assert-Equal -Expected $StoppedPid -Actual $result.StoppedPid
        Assert-StringEqual -Expected 'confirmed|absent' -Actual $result.ExitCall
        Assert-Equal -Expected 0 -Actual $result.ExitCode
    }

    It 'Stop-CachingProxyServiceVM.ps1 reads the final state after the removal' {
        $ast = Get-ScriptAst (Join-Path $script:serviceDir 'Stop-CachingProxyServiceVM.ps1')
        $removals = @(Get-CommandCallAst -Ast $ast -Name 'Remove-VM') | Sort-Object { $_.Extent.StartOffset }
        $reads = @(Get-CommandCallAst -Ast $ast -Name 'Get-VMState') | Sort-Object { $_.Extent.StartOffset }
        Assert-True ($reads[-1].Extent.StartOffset -gt $removals[-1].Extent.StartOffset) 'the last state read follows the last removal'
        $regionAt = $ast.Extent.Text.IndexOf('# --- REGION: Verify the final VM state', [StringComparison]::Ordinal)
        Assert-True ($regionAt -ge 0 -and $reads[-1].Extent.StartOffset -gt $regionAt) 'the final read sits in the closing region'
    }
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.CatalogSource.psm1') -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.ServiceStartSource.psm1') -DisableNameChecking
$here    = Split-Path -Parent $PSCommandPath
$testDir = Split-Path -Parent $here   # .../test

$script:removeVmFiles = Join-Path $testDir 'Remove-TestVMFiles.ps1'
$script:winRtOcr      = Join-Path $testDir 'check/Test-WinRtOcr.ps1'
$script:utmDriver     = Join-Path (Split-Path -Parent $testDir) 'host/macos.utm/modules/Yuruna.Host.psm1'
$script:serviceDir    = Join-Path $testDir 'service'
$script:stopCpPath    = Join-Path $script:serviceDir 'Stop-CachingProxyServiceVM.ps1'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $here 'Test.ExtensionService.psm1') -DisableNameChecking

# The roster key each lifecycle script must record its intent under, read
# from the manifests that name the scripts.
$script:ScriptKey = @{}
foreach ($manifest in @(Get-ExtensionServiceManifestAll -WithVMOnly)) {
    $key = [string]$manifest.Area -replace '-service$', ''
    if ($manifest.StartScript) { $script:ScriptKey[[string]$manifest.StartScript] = $key }
    if ($manifest.StopScript) { $script:ScriptKey[[string]$manifest.StopScript] = $key }
}

function Get-CommandCallAst {
    param($Ast, [string]$Name)
    $wanted = $Name
    @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $wanted }.GetNewClosure(), $true))
}

# Text of the argument bound to a named parameter on a CommandAst, covering both
# `-Name value` and `-Name:value` forms.
function Get-NamedArgumentText {
    param($CommandAst, [string]$ParameterName)
    $els = $CommandAst.CommandElements
    for ($i = 0; $i -lt $els.Count; $i++) {
        if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$i].ParameterName -eq $ParameterName) {
            $arg = if ($els[$i].Argument) { $els[$i].Argument } elseif ($i + 1 -lt $els.Count) { $els[$i + 1] } else { $null }
            if ($arg) { return $arg.Extent.Text }
        }
    }
    return $null
}

# Runs the real Stop-CachingProxyServiceVM.ps1 in a separate runspace with
# every host effect stubbed, so its platform branches and preferences stay
# isolated. RemovalSticks decides whether Get-VMState reads absent once
# Remove-VM has run, and StateBefore what it reads until then; Refuse makes
# the intent step refuse. DiskDirectory gives the VM a disk directory, which
# the Remove-VM stand-in deletes, as the host contract does, once the VM reads
# absent; DirectoryInUse has another registered VM use a disk in it, so the
# stand-in keeps it with the contract's warning. The Order records each
# Remove-VM call with the state it found, the stand-in's decision on the
# directory, and any deletion the stop makes itself, which the Remove-Item
# stand-in also refuses. CallerStops runs the script the way Start-Syzygy
# does, from a session whose ErrorActionPreference is Stop, and records
# whether the statement after the call ran.
function Invoke-CachingProxyStopFixture {
    param([string]$Platform, [bool]$RemovalSticks, [switch]$Refuse, [string]$VMName = '', [string]$StateBefore = 'running',
        [switch]$DiskDirectory, [switch]$DirectoryInUse, [switch]$CallerStops)
    $driver = {
        param($Path, $Platform, $RemovalSticks, $Refuse, $VMName, $StateBefore, $DiskDirectory, $DirectoryInUse, $CallerStops)
        # Read by the stand-ins below; bound here so the use is visible.
        $null = $RemovalSticks, $Refuse, $StateBefore, $DiskDirectory, $DirectoryInUse
        Set-Variable IsWindows -Value ($Platform -eq 'Windows') -Force
        Set-Variable IsMacOS -Value ($Platform -eq 'MacOS') -Force
        Set-Variable IsLinux -Value ($Platform -eq 'Linux') -Force
        $fixture = @{
            CacheState = @{ ipAddress = '192.0.2.10'; password = 'retained-password' }
            AddressAtRemoval = $null
            ClearCount = 0
            Removed = $false
            DirectoryDeleted = $false
            Order = [System.Collections.Generic.List[string]]::new()
            ExitCall = ''
        }
        function Import-Module {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                Justification = 'Isolated test stub blocks real module loading and filesystem access.')]
            param()
        }
        function Use-LogLevelFromEnv {}
        function Initialize-YurunaEntryPoint { @{ ModulesDir = '/unused/modules' } }
        function Initialize-YurunaEntryPointModuleSet {}
        function Invoke-LibvirtGroupReExecIfNeeded {}
        function Get-HostType { 'test.host' }
        function Format-YurunaOperatorMessage { param([string]$Key) $Key }
        function Enter-YurunaServiceOperation {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated stub records the call without touching any state.')]
            param()
            $fixture.Order.Add('enter')
            [pscustomobject]@{ Proceed = -not $Refuse; Reason = if ($Refuse) { 'operation-busy' } else { 'ok' }; Message = 'refused by fixture' }
        }
        function Exit-YurunaServiceOperation {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated stub records the call without touching any state.')]
            param($Context, [string]$Result, [string]$FinalState)
            $null = $Context
            $fixture.ExitCall = "$Result|$FinalState"
        }
        function Initialize-SudoCache { $true }
        function Clear-CachingProxyServiceLock { $fixture.Order.Add('clear-lock'); @{ Reason = 'no-lock' } }
        function Initialize-YurunaHost { $true }
        function Remove-HostProxy {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated host-operation stub has no external effects.')]
            param()
            $true
        }
        function Remove-PortMap {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated host-operation stub has no external effects.')]
            param([string]$Owner)
            $fixture.Order.Add("portmap:$Owner")
            $true
        }
        # The host the stop sees: Hyper-V keeps VM disks under this root, and
        # the VM's directory there exists while DiskDirectory gives it one and
        # the Remove-VM stand-in has not deleted it; no other path the stop
        # reads exists. A stop that looked for the directory itself would
        # find it, and the Remove-Item stand-in below would catch the delete.
        function Get-VMHost { @{ VirtualHardDiskPath = '/unused/disks' } }
        function Test-Path {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                Justification = 'Isolated test stub blocks real filesystem access.')]
            param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath)
            # Join-Path turns the root's separators into the host's own.
            ("$Path$LiteralPath" -replace '\\', '/').StartsWith('/unused/disks/', [StringComparison]::Ordinal) -and $DiskDirectory -and -not $fixture.DirectoryDeleted
        }
        function Get-VMState { if ($fixture.Removed -and $RemovalSticks) { 'absent' } else { $StateBefore } }
        function Stop-VM {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated host-operation stub has no external effects.')]
            param()
            $true
        }
        # The host contract's Remove-VM, which owns the disk directory: it
        # removes the registration, and then the directory -- an absent VM's
        # leftover included -- only once the VM reads absent and no other
        # registered VM uses a disk in it. A directory it keeps is a warning.
        function Remove-VM {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Records fixture state without touching a VM.')]
            param()
            $fixture.Order.Add("remove-vm:$(Get-VMState)")
            $fixture.AddressAtRemoval = $fixture.CacheState.ipAddress
            $fixture.Removed = $true
            if ((Get-VMState) -ne 'absent') { return $false }
            if ($DiskDirectory -and -not $fixture.DirectoryDeleted) {
                if ($DirectoryInUse) {
                    $fixture.Order.Add('keep-dir')
                    Write-Warning 'host.vm_storage_delete_refused'
                } else {
                    $fixture.Order.Add('remove-dir')
                    $fixture.DirectoryDeleted = $true
                }
            }
            $true
        }
        # The stop never deletes a disk directory itself: only the contract
        # checks that no other registered VM still uses a disk in it.
        function Remove-Item {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Records the deletion instead of making it.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                Justification = 'The isolated test must never delete real files.')]
            param()
            $fixture.Order.Add('script-remove-item')
            throw 'The stop deleted a path itself instead of leaving the disk directory to the host contract''s Remove-VM'
        }
        function Get-UbuntuExtensionImageInfo { @{ BaseImageFile = '/unused/base-image' } }
        function Save-CachingProxyServiceState {
            param([string]$IpAddress)
            $fixture.CacheState.ipAddress = $IpAddress
            $fixture.ClearCount++
            $true
        }
        $arguments = @{ Confirm = $false }
        if ($VMName) { $arguments.VMName = $VMName }
        $warned = $null
        $records = @()
        $succeeded = $null
        $afterCall = $false
        $threw = ''
        if ($CallerStops) { $ErrorActionPreference = 'Stop' }
        try {
            $records = @(& $Path @arguments -WarningVariable warned -WarningAction SilentlyContinue 2>&1 4>$null 5>$null 6>$null)
            $succeeded = $?
            $afterCall = $true
        } catch { $threw = $_.Exception.Message }
        $code = $LASTEXITCODE
        $warnings = @($warned | ForEach-Object { "$_" })
        [pscustomobject]@{
            AddressAtRemoval = $fixture.AddressAtRemoval
            Password = $fixture.CacheState.password
            ClearCount = $fixture.ClearCount
            Order = [string[]]$fixture.Order.ToArray()
            ExitCall = $fixture.ExitCall
            ExitCode = $code
            Warnings = $warnings.Count
            WarningText = ($warnings -join "`n")
            Output = [string[]]@($records | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
            ErrorMessages = [string[]]@($records | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
            Succeeded = $succeeded
            AfterCall = $afterCall
            Threw = $threw
        }
    }
    $shell = [PowerShell]::Create()
    try {
        [void]$shell.AddScript($driver.ToString()).AddArgument($script:stopCpPath).AddArgument($Platform).AddArgument($RemovalSticks).AddArgument([bool]$Refuse).
            AddArgument($VMName).AddArgument($StateBefore).AddArgument([bool]$DiskDirectory).AddArgument([bool]$DirectoryInUse).AddArgument([bool]$CallerStops)
        $out = @($shell.Invoke())
        $row = $out | Select-Object -Last 1
        [pscustomobject]@{
            # The script's own error records are captured beside its output;
            # the runspace's error stream holds any the fixture itself raised.
            Errors = $shell.Streams.Error.Count + @($row.ErrorMessages).Count; Returned = $out.Count
            AddressAtRemoval = $row.AddressAtRemoval; Password = $row.Password; ClearCount = $row.ClearCount
            Order = $row.Order; ExitCall = $row.ExitCall; ExitCode = $row.ExitCode; Warnings = $row.Warnings; WarningText = $row.WarningText
            Output = $row.Output; ErrorMessages = $row.ErrorMessages; Succeeded = $row.Succeeded; AfterCall = $row.AfterCall; Threw = $row.Threw
        }
    } finally {
        $shell.Dispose()
    }
}

# Runs the real Stop-PoolControlServiceVM.ps1 in a separate runspace with every
# host effect stubbed. HostProcess decides what the marker's pid turns out to
# be: a verified host-side daemon, a live process that cannot be verified as
# one, a process that is gone, or no pid at all (a VM deployment). Refuse
# makes the intent step refuse. CallerStops runs the entry script the way
# Start-Syzygy's retire step does, from a session whose ErrorActionPreference
# is Stop, and records whether the statement after the call ran.
function Invoke-PoolControlStopFixture {
    param([ValidateSet('verified', 'unverified', 'exited', 'none')][string]$HostProcess, [string]$VMName = 'fixture-vm', [switch]$Refuse,
        [switch]$CallerStops)
    $driver = {
        param($Path, $ProcessCase, $StopFunction, $WrapperPath, $VMName, $Refuse, $CallerStops)
        # Read by the stand-ins below; bound here so the use is visible.
        $null = $ProcessCase, $Refuse
        $fixture = @{ Order = [System.Collections.Generic.List[string]]::new(); ExitCall = ''; StoppedPid = 0 }
        function Import-Module {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                Justification = 'Isolated test stub blocks real module loading.')]
            param()
        }
        function Use-LogLevelFromEnv {}
        function Initialize-YurunaEntryPoint { @{ RepoRoot = '/unused'; ModulesDir = '/unused/modules' } }
        function Get-EntryPointExitCode { param([string]$Outcome) if ($Outcome -eq 'Ok') { 0 } else { 1 } }
        function Invoke-LibvirtGroupReExecIfNeeded {}
        function Get-HostType { 'test.host' }
        function Initialize-YurunaHost { $true }
        function Format-YurunaOperatorMessage { param([string]$Key) $Key }
        function Initialize-YurunaRuntimeDir { '/unused/runtime' }
        function Get-ExtensionServiceDeploymentIdentity {
            if ($ProcessCase -eq 'none') { return [pscustomobject]@{ HostingMode = 'vm'; Pid = $null; ProcessStartUnixMs = $null } }
            [pscustomobject]@{ HostingMode = 'host-process'; Pid = 4242; ProcessStartUnixMs = [long]1790000000000 }
        }
        function Enter-YurunaServiceOperation {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated stub records the call without touching any state.')]
            param()
            $fixture.Order.Add('enter')
            [pscustomobject]@{ Proceed = -not $Refuse; Reason = if ($Refuse) { 'operation-busy' } else { 'ok' }; Message = if ($Refuse) { 'refused by fixture' } else { '' } }
        }
        function Exit-YurunaServiceOperation {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated stub records the call without touching any state.')]
            param($Context, [string]$Result, [string]$FinalState)
            $null = $Context
            $fixture.ExitCall = "$Result|$FinalState"
        }
        function Read-ExtensionServiceMarker { [pscustomobject]@{ active = $true; pid = 4242 } }
        function Get-ExtensionServiceHostProcessState {
            switch ($ProcessCase) {
                'verified'   { [pscustomobject]@{ Alive = $true; IdentityVerified = $true; Reason = 'verified' } }
                'unverified' { [pscustomobject]@{ Alive = $true; IdentityVerified = $false; Reason = 'start-time-mismatch' } }
                default      { [pscustomobject]@{ Alive = $false; IdentityVerified = $false; Reason = 'not-running' } }
            }
        }
        function Stop-Process {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                Justification = 'The isolated test must never signal a real process.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Records fixture state without touching a process.')]
            [CmdletBinding()]
            param($InputObject, [switch]$Force)
            $null = $Force
            $fixture.StoppedPid = $InputObject.Id
            $fixture.Order.Add('stop-process')
        }
        function Get-Process {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '',
                Justification = 'The isolated test must never open a real process handle.')]
            param([int]$Id)
            $process = [pscustomobject]@{
                Id = $Id; SafeHandle = $null; HasExited = $false
                StartTime = [DateTimeOffset]::FromUnixTimeMilliseconds(1790000000000).LocalDateTime
            }
            Add-Member -InputObject $process -MemberType ScriptMethod -Name WaitForExit -Value { param($Milliseconds) $null = $Milliseconds; $true }
            Add-Member -InputObject $process -MemberType ScriptMethod -Name Dispose -Value { }
            $process
        }
        function Remove-ExtensionServiceMarker {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Records fixture state without touching a file.')]
            param()
            $fixture.Order.Add('remove-marker')
            $true
        }
        function Get-YurunaHostId { 'host' }
        function Write-HostRegistrationRecord { $false }
        function Remove-PortMap {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Isolated host-operation stub records owned forward cleanup without touching the host.')]
            param([string]$Owner)
            $fixture.Order.Add("portmap:$Owner")
            $true
        }
        function Get-VMState { 'absent' }
        function Remove-GuestVMQuietly {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Records fixture state without touching a VM.')]
            param()
            $fixture.Order.Add('remove-vm')
        }
        # The real shared stop, lifted from Test.ExtensionService.psm1, so it
        # drives the stand-ins above exactly as the script's call does.
        . ([scriptblock]::Create($StopFunction))
        $warned = $null
        $records = @()
        $succeeded = $null
        $afterCall = $false
        $threw = ''
        if ($CallerStops) {
            # The entry script Start-Syzygy's retire step runs, which hands
            # the name to the shared stop.
            $ErrorActionPreference = 'Stop'
            try {
                $records = @(& $WrapperPath -VMName $VMName -Confirm:$false -WarningVariable warned -WarningAction SilentlyContinue 2>&1 4>$null 5>$null 6>$null)
                $succeeded = $?
                $afterCall = $true
            } catch { $threw = $_.Exception.Message }
        } else {
            & $Path -VMName $VMName -ServiceKey 'pool-control' -Area 'pool-control-service' -ServiceName 'PoolControl' -CallerScript 'Stop-PoolControlServiceVM.ps1' -Confirm:$false -WarningVariable warned -WarningAction SilentlyContinue 1>$null 4>$null 5>$null 6>$null
        }
        $code = $LASTEXITCODE
        [pscustomobject]@{
            Order = [string[]]$fixture.Order.ToArray()
            ExitCall = $fixture.ExitCall
            ExitCode = $code
            StoppedPid = $fixture.StoppedPid
            Warnings = [string[]]@($warned | ForEach-Object { "$_" })
            CapturedErrors = [string[]]@($records | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
            Succeeded = $succeeded
            AfterCall = $afterCall
            Threw = $threw
        }
    }
    $shell = [PowerShell]::Create()
    try {
        $moduleAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Test.ExtensionService.psm1'), [ref]$null, [ref]$null)
        $stopFunction = $moduleAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Stop-ExtensionServiceHostProcess' }, $true).Extent.Text
        [void]$shell.AddScript($driver.ToString()).AddArgument((Join-Path $script:serviceDir 'Stop-ExtensionService.ps1')).AddArgument($HostProcess).AddArgument($stopFunction).
            AddArgument((Join-Path $script:serviceDir 'Stop-PoolControlServiceVM.ps1')).AddArgument($VMName).AddArgument([bool]$Refuse).AddArgument([bool]$CallerStops)
        $out = @($shell.Invoke())
        $row = $out | Select-Object -Last 1
        [pscustomobject]@{
            Errors = $shell.Streams.Error.Count + @($row.CapturedErrors).Count
            ErrorMessages = [string[]](@($shell.Streams.Error | ForEach-Object { "$_" }) + @($row.CapturedErrors))
            Order = $row.Order; ExitCall = $row.ExitCall; ExitCode = $row.ExitCode; StoppedPid = $row.StoppedPid; Warnings = $row.Warnings
            Succeeded = $row.Succeeded; AfterCall = $row.AfterCall; Threw = $row.Threw
        }
    } finally {
        $shell.Dispose()
    }
}

# The Write-Error commands that do not pass -ErrorAction Continue. Start-Syzygy
# runs the service scripts in its own session under ErrorActionPreference
# Stop, where a bare Write-Error is a terminating error: a refusal never
# reaches its exit, and a report followed by other work ends the script there.
# Every Write-Error is judged, wherever it sits: the exit a refusal ends in
# need not follow it in its own block, but can come after a loop, an
# assignment, the usage text or the try whose catch reported it.
function Get-UncontinuedWriteError {
    param($Ast)
    foreach ($command in @(Get-CommandCallAst -Ast $Ast -Name 'Write-Error')) {
        $action = @(foreach ($name in 'ErrorAction', 'EA') { Get-NamedArgumentText -CommandAst $command -ParameterName $name })
        if (@($action | Where-Object { $_ -and $_.Trim('''"') -eq 'Continue' }).Count -eq 0) { $command }
    }
}

# A copy of the service stop scripts beside stand-in modules under the given
# root, so each one runs as the -File target of a process of its own. The
# stand-ins read the case from $global:FixtureCase, which the launcher sets.
# A refused operation's message spans two lines, as a catalog message can,
# so a refusal that reaches stderr reflowed is told from one shown as written.
function New-StopScriptTree {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates only disposable test fixtures under TestDrive.')]
    param([string]$Root)
    $modules = Join-Path $Root 'test/modules'
    $service = Join-Path $Root 'test/service'
    $null = New-Item -ItemType Directory -Force -Path $modules, $service, (Join-Path $Root 'automation')
    foreach ($name in 'Stop-CachingProxyServiceVM.ps1', 'Stop-StashServiceVM.ps1', 'Stop-ExtensionService.ps1') {
        Copy-Item -LiteralPath (Join-Path $script:serviceDir $name) -Destination (Join-Path $service $name)
    }
    Set-Content -LiteralPath (Join-Path $Root 'automation/Yuruna.Globalization.psm1') -Value 'function Format-YurunaOperatorMessage { param([string]$Key, [hashtable]$Arguments) $null = $Arguments; $Key }'
    $standIn = [ordered]@{
        'Test.LogLevel.psm1'          = 'function Use-LogLevelFromEnv {}'
        'Test.Prelude.psm1'           = @'
function Initialize-YurunaEntryPoint {
    param([string]$ScriptRoot, [switch]$InsideSubfolder)
    $null = $InsideSubfolder
    $testRoot = Split-Path -Parent $ScriptRoot
    @{ RepoRoot = (Split-Path -Parent $testRoot); ModulesDir = (Join-Path $testRoot 'modules') }
}
function Get-EntryPointExitCode { param([string]$Outcome) if ($Outcome -eq 'Ok') { 0 } else { 1 } }
function Initialize-YurunaEntryPointModuleSet {
    param([string]$For, [string]$ModulesDir)
    $null = $For
    Import-Module (Join-Path $ModulesDir 'Test.HostContract.psm1') -Global -Force
}
function Initialize-SudoCache { $true }
'@
        'Test.HostContract.psm1'      = @'
function Invoke-LibvirtGroupReExecIfNeeded {}
function Get-HostType { 'host.fixture' }
function Initialize-YurunaHost { $true }
function Remove-HostProxy { $true }
'@
        'Test.ServiceCensus.psm1'     = @'
function Enter-YurunaServiceOperation {
    [pscustomobject]@{ Proceed = ($global:FixtureCase -ne 'refused'); Reason = 'operation-busy'; Message = "refused by fixture`nwhile another operation holds the lock" }
}
function Exit-YurunaServiceOperation {}
'@
        'Test.YurunaDir.psm1'         = "function Initialize-YurunaRuntimeDir { Join-Path `$PSScriptRoot '../runtime' }"
        'Test.ExtensionService.psm1'  = "function Get-ExtensionServiceDeploymentIdentity { [pscustomobject]@{ HostingMode = 'vm'; Pid = `$null } }"
        'Test.CachingProxyService.psm1' = 'function Save-CachingProxyServiceState { $true }'
    }
    foreach ($name in $standIn.Keys) { Set-Content -LiteralPath (Join-Path $modules $name) -Value $standIn[$name] }
    return $Root
}

# Runs one script of a stand-in tree as the -File target of a new pwsh, from a
# launcher that names the case for the stand-ins and, with -CallerStops, sets
# ErrorActionPreference Stop first: the preference Start-Syzygy runs its
# service scripts under, global here as it is when Start-Syzygy is itself a
# -File launch. The launcher prints whether the statement after the call ran.
# -NoPlatform clears the three platform flags, for a host none of the
# scripts' branches serves.
function Invoke-ServiceScriptProcess {
    param([string]$Root, [string]$Script, [string]$Arguments = '', [string]$Case = '', [switch]$NoPlatform, [switch]$CallerStops)
    $launcher = Join-Path $Root 'launch.ps1'
    $target = (Join-Path $Root "test/service/$Script") -replace "'", "''"
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('$PSStyle.OutputRendering = ''PlainText''')
    # ConciseView joins and wraps a message at the inherited console width; NormalView writes it as given.
    $lines.Add('$ErrorView = ''NormalView''')
    $lines.Add("`$global:FixtureCase = '$Case'")
    if ($NoPlatform) { foreach ($flag in 'IsWindows', 'IsLinux', 'IsMacOS') { $lines.Add("Set-Variable -Name $flag -Value `$false -Force") } }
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

# The three extension-service stop and start scripts are wrappers that name their service and run the
# shared Stop-ExtensionService.ps1 or Start-ExtensionService.ps1; the lifecycle contract is judged on
# what the shared script runs for that service (a start's readiness part read in place), and the
# wrapper is checked for the service key it hands over.
function Resolve-LifecycleScript {
    param([string]$Name)
    $path = Join-Path $script:serviceDir $Name
    $stop = $Name -in @('Stop-StashServiceVM.ps1', 'Stop-PoolControlServiceVM.ps1', 'Stop-DownloadAgentServiceVM.ps1')
    $start = $Name -in @('Start-StashServiceVM.ps1', 'Start-PoolControlServiceVM.ps1', 'Start-DownloadAgentServiceVM.ps1')
    $shared = if ($stop) { Join-Path $script:serviceDir 'Stop-ExtensionService.ps1' } elseif ($start) { Join-Path $script:serviceDir 'Start-ExtensionService.ps1' } else { $path }
    [pscustomobject]@{
        Wrapper = $path
        WrapperAst = Get-ScriptAst $path
        Path = $shared
        Ast = if ($start) { Get-YurunaServiceStartAst -Path $path } else { Get-ScriptAst $shared }
        Shared = $stop -or $start
    }
}

function Get-ScriptAst {
    param([string]$Path)
    return Get-YurunaTestFileAst -Path $Path
}

# Names of every .Method(...) / [Type]::Method(...) invocation in the tree (AST
# InvokeMemberExpressionAst). Comments are not AST nodes, so a phrase inside a
# comment cannot satisfy a membership test against this list.
function Get-InvokedMember {
    param($Ast)
    @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) |
        ForEach-Object { $_.Member.Extent.Text })
}

# Condition text of every while-loop in the tree.
function Get-WhileConditionText {
    param($Ast)
    @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.WhileStatementAst] }, $true) |
        ForEach-Object { $_.Condition.Extent.Text })
}

# String LITERAL nodes only (excludes comments).
function Get-StringLiteralExtent {
    param($Ast)
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
        $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst]
    }, $true) | ForEach-Object { $_.Extent.Text })
}

# True when the tree references a variable by name (AST VariableExpressionAst) --
# a name-specific regression pin.
function Test-UsesVariable {
    param($Ast, [string]$Name)
    $wanted = $Name
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq $wanted
    }, $true)).Count -ge 1
}

# True when any while-loop body accumulates an iteration counter (a compound
# assignment += / -= ... or a ++ / -- increment). A wall-clock-bounded wait must
# not also count iterations: a fixed iteration bound in the body could break out
# before the deadline, so the real timeout would drift with per-call cost. This
# catches the defect class regardless of the counter's variable name.
function Test-WhileBodyAccumulator {
    param($Ast)
    foreach ($w in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.WhileStatementAst] }, $true))) {
        $compound = @($w.Body.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $n.Operator -ne [System.Management.Automation.Language.TokenKind]::Equals
        }, $true))
        if ($compound.Count -ge 1) { return $true }
        $incr = @($w.Body.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.UnaryExpressionAst] -and
            @('PostfixPlusPlus', 'PrefixPlusPlus', 'PostfixMinusMinus', 'PrefixMinusMinus') -contains "$($n.TokenKind)"
        }, $true))
        if ($incr.Count -ge 1) { return $true }
    }
    return $false
}

}

Describe 'The UTM stop-wait is bounded by wall-clock' {
    It 'waits on a shared monotonic deadline with no iteration accumulator, and warns when never confirmed stopped' {
        $driverAst = Get-ScriptAst $script:utmDriver
        $findFunction = {
            param([string]$Name)
            $wanted = $Name
            @($driverAst.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $wanted
            }.GetNewClosure(), $true))
        }
        $wait = @(& $findFunction 'Wait-UtmVMPoweredOff')
        Assert-True ($wait.Count -eq 1) 'Wait-UtmVMPoweredOff is defined once in the UTM driver'
        $ast = $wait[0]
        $whileConds = Get-WhileConditionText -Ast $ast
        Assert-True (@($whileConds | Where-Object { $_ -match 'Test-YurunaDeadlineExpired' }).Count -ge 1) 'a while loop gates on the shared monotonic deadline'
        Assert-True (@($whileConds | Where-Object { $_ -match 'UtcNow|Get-Date' }).Count -eq 0) 'no wall-clock reading decides the loop'
        # The deadline is built by the driver's child-deadline helper, which is
        # New-YurunaDeadline on the caller's clock, never later than -Deadline.
        Assert-True ($ast.Extent.Text -match 'Get-UtmChildDeadline') 'the wait builds one deadline for the whole call'
        $child = @(& $findFunction 'Get-UtmChildDeadline')
        Assert-True ($child.Count -eq 1 -and $child[0].Extent.Text -match 'New-YurunaDeadline') 'that deadline is a New-YurunaDeadline'
        Assert-True (-not (Test-WhileBodyAccumulator -Ast $ast)) 'no while-loop body accumulates an iteration counter (+= / ++), which would short-circuit the deadline'
        Assert-True (-not (Test-UsesVariable -Ast $ast -Name 'waited')) 'the specific $waited counter is gone'
        # The warning lives in the removal path that calls the wait.
        $remove = @(& $findFunction 'Remove-UtmTestVM')
        Assert-True ($remove.Count -eq 1 -and $remove[0].Extent.Text -match 'Wait-UtmVMPoweredOff') 'the removal path waits for the power-off'
        $warn = @(Get-CatalogSourceMessage -Source $remove[0].Extent.Text | Where-Object { $_ -match 'did not confirm powered-off|did not confirm stopped' })
        Assert-True ($warn.Count -ge 1) 'an unconfirmed-stop warning is emitted before delete'
    }

    It 'routes the prefix sweep through the host contract rather than utmctl' {
        # The sweep must not re-grow its own hypervisor branch: the stop-wait
        # guarantee above is only reached when removal goes through the
        # driver's Remove-VM.
        $ast = Get-ScriptAst $script:removeVmFiles
        $commands = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        Assert-True ($commands -notcontains 'utmctl') 'the sweep calls no utmctl directly'
        Assert-True ($commands -notcontains 'virsh') 'the sweep calls no virsh directly'
        Assert-True ($commands -contains 'Get-VMName') 'the sweep enumerates through the contract'
        Assert-True ($commands -contains 'Remove-VM') 'the sweep removes through the contract'
    }
}

Describe 'Test-WinRtOcr.ps1 uses a unique temp script name' {
    It 'names the temp OCR script with a per-run GUID, not a fixed shared name' {
        $ast = Get-ScriptAst $script:winRtOcr
        Assert-True ((Get-InvokedMember -Ast $ast) -contains 'NewGuid') 'the temp script name includes a NewGuid'
        $fixed = @(Get-StringLiteralExtent -Ast $ast | Where-Object { $_ -eq "'Test-WinRtOcr-run.ps1'" })
        Assert-True ($fixed.Count -eq 0) 'the fixed shared temp name is gone'
    }
}

Describe 'service scripts report a refusal without ending a caller that stops on errors' {
    It 'finds a Write-Error without -ErrorAction Continue in every form the gate below judges' {
        # A detector that reports nothing reads exactly like scripts with
        # nothing to report, so it is shown each form before its verdict on
        # the scripts is trusted. The exit a refusal ends in need not follow
        # it in its own block: it can come after a loop, after an assignment
        # or the usage text, or after the try whose catch reported it.
        $sample = @'
if ($a) { Write-Error 'bare'; exit 1 }
if ($b) { Write-Error 'continued' -ErrorAction Continue; exit 1 }
if ($c) { Write-Error 'colon' -ErrorAction:Continue; exit 1 }
if ($d) { Write-Error 'alias' -EA Continue; exit 1 }
if ($e) { Write-Error 'hidden' -ErrorAction SilentlyContinue; exit 1 }
if ($f) {
    Write-Error 'first of two'
    Write-Output 'detail'
    exit 1
}
try { Get-Thing } catch { Write-Error $_; exit 2 }
Write-Error @"
here-string
"@ -ErrorAction Continue
exit 1
Write-Error 'followed by other work'
$next = 1
exit 0
if ($g) {
    foreach ($usageError in $usageErrors) { Write-Error "usage: $usageError" }
    @('Usage:') | Write-Output
    exit 1
}
if ($h) { Write-Error 'before the result'; $serviceOpResult = 'failed'; exit 1 }
try { Get-Thing } catch { Write-Error "aborted: $_"; $failed = $true }
if ($failed) { exit 1 }
foreach ($usageError in $usageErrors) { Write-Error "usage: $usageError" -ErrorAction Continue }
'@
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($sample, [ref]$null, [ref]$null)
        Assert-StringEqual '1,5,7,11,16,20,24,25' (@(Get-UncontinuedWriteError -Ast $ast | ForEach-Object { $_.Extent.StartLineNumber }) -join ',') `
            'a bare or SilentlyContinue Write-Error is reported wherever it sits: before an exit, after other report lines, before other work, in a loop, before an assignment, and in a catch, with or without the exit in it; Continue in any spelling, a here-string with Continue and a loop that passes Continue are not'
    }

    It '<Name> passes -ErrorAction Continue to every Write-Error' -ForEach @(
        Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'service') -Filter '*.ps1' -File |
            Sort-Object Name | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
    ) {
        $found = @(Get-UncontinuedWriteError -Ast (Get-ScriptAst $Path) | ForEach-Object { "line $($_.Extent.StartLineNumber): $(@($_.Extent.Text -split "`r?`n")[0])" })
        Assert-NoFinding -Finding $found -Because "$Name has a Write-Error that lacks -ErrorAction Continue; under a caller's ErrorActionPreference Stop each one is a terminating error that ends the script there, before an exit can report the code"
    }
}

Describe 'service stops refuse without ending a caller that stops on errors' {
    BeforeAll {
        $script:StopTree = New-StopScriptTree -Root (Join-Path $TestDrive 'stop-tree')
    }

    It 'Stop-CachingProxyServiceVM.ps1 refuses <Case> with exit 1, and the caller that stops on errors goes on' -ForEach @(
        @{ Case = 'an invalid VM name'; Platform = 'Linux'; VMName = 'bad name!'; Refuse = $false; Message = "Invalid VMName 'bad name!'"; ExitCall = '' }
        @{ Case = 'a stop it cannot record'; Platform = 'Linux'; VMName = ''; Refuse = $true; Message = 'refused by fixture'; ExitCall = '' }
        @{ Case = 'a host it has no branch for'; Platform = 'Other'; VMName = ''; Refuse = $false; Message = 'Unsupported host.'; ExitCall = 'failed|unknown' }
    ) {
        $result = Invoke-CachingProxyStopFixture -Platform $Platform -RemovalSticks $true -VMName $VMName -Refuse:$Refuse -CallerStops
        Assert-StringEqual -Expected '' -Actual $result.Threw -Because 'the refusal is a non-terminating error, so it does not end the caller'
        Assert-True $result.AfterCall 'the statement after the call runs'
        Assert-False $result.Succeeded 'the caller reads the failure from $?'
        Assert-Equal -Expected 1 -Actual $result.ExitCode
        Assert-Equal -Expected 1 -Actual $result.Errors -Because ($result.ErrorMessages -join ' | ')
        Assert-True (@($result.ErrorMessages | Where-Object { $_.Contains($Message) }).Count -eq 1) "the refusal names its reason: $($result.ErrorMessages -join ' | ')"
        Assert-StringEqual -Expected $ExitCall -Actual $result.ExitCall -Because 'only a stop that recorded its intent closes it'
    }

    It 'Stop-PoolControlServiceVM.ps1 refuses <Case> through the shared stop with exit 1, and the caller that stops on errors goes on' -ForEach @(
        @{ Case = 'an invalid VM name'; VMName = 'bad name!'; Refuse = $false; Message = "Invalid VMName 'bad name!'"; Order = '' }
        @{ Case = 'a stop it cannot record'; VMName = 'fixture-vm'; Refuse = $true; Message = 'refused by fixture'; Order = 'enter' }
    ) {
        $result = Invoke-PoolControlStopFixture -HostProcess 'none' -VMName $VMName -Refuse:$Refuse -CallerStops
        Assert-StringEqual -Expected '' -Actual $result.Threw -Because 'the refusal is a non-terminating error, so it does not end the caller'
        Assert-True $result.AfterCall 'the statement after the call runs'
        Assert-False $result.Succeeded 'the caller reads the failure from $?'
        Assert-Equal -Expected 1 -Actual $result.ExitCode -Because 'the entry script exits with the code of the shared stop'
        Assert-Equal -Expected 1 -Actual $result.Errors -Because ($result.ErrorMessages -join ' | ')
        Assert-True (@($result.ErrorMessages | Where-Object { $_.Contains($Message) }).Count -eq 1) "the refusal names its reason: $($result.ErrorMessages -join ' | ')"
        Assert-StringEqual -Expected $Order -Actual ($result.Order -join ',') -Because 'a refusal changes nothing'
        Assert-StringEqual -Expected '' -Actual $result.ExitCall -Because 'a refused operation has nothing to close'
    }

    It '<Script> refuses <Case> in a process of its own with exit 1, whatever the preference of its caller' -ForEach @(
        @{ Script = 'Stop-CachingProxyServiceVM.ps1'; Case = 'an invalid VM name'; Arguments = '-VMName ''bad name!'' -Confirm:$false'; FixtureCase = ''; NoPlatform = $false; Message = "Invalid VMName 'bad name!'" }
        @{ Script = 'Stop-CachingProxyServiceVM.ps1'; Case = 'a stop it cannot record'; Arguments = '-Confirm:$false'; FixtureCase = 'refused'; NoPlatform = $false; Message = "refused by fixture`nwhile another operation holds the lock" }
        @{ Script = 'Stop-CachingProxyServiceVM.ps1'; Case = 'a host it has no branch for'; Arguments = '-Confirm:$false'; FixtureCase = ''; NoPlatform = $true; Message = 'Unsupported host.' }
        @{ Script = 'Stop-StashServiceVM.ps1'; Case = 'an invalid VM name'; Arguments = '-VMName ''bad name!'' -Confirm:$false'; FixtureCase = ''; NoPlatform = $false; Message = "Invalid VMName 'bad name!'" }
        @{ Script = 'Stop-StashServiceVM.ps1'; Case = 'a stop it cannot record'; Arguments = '-Confirm:$false'; FixtureCase = 'refused'; NoPlatform = $false; Message = "refused by fixture`nwhile another operation holds the lock" }
    ) {
        foreach ($callerStops in $false, $true) {
            $caller = if ($callerStops) { 'a caller that stops on errors' } else { 'a caller with the default preference' }
            $run = Invoke-ServiceScriptProcess -Root $script:StopTree -Script $Script -Arguments $Arguments -Case $FixtureCase -NoPlatform:$NoPlatform -CallerStops:$callerStops
            $seen = "output: $($run.Output -join ' | '); error: $($run.Error)"
            Assert-Equal -Expected 1 -Actual $run.ExitCode -Because "under $caller; $seen"
            Assert-True ($run.Error.Contains($Message)) "the refusal reaches stderr as written, line breaks included, under $caller; $seen"
            Assert-True ($run.Output -contains 'after-call:ok=False;code=1') "under $caller the statement after the call runs and reads the failure; $seen"
        }
    }
}

Describe 'the Windows cache stop leaves the disk directory to the host contract' {
    # A directory named after the cache VM is no proof that its disks are
    # abandoned: a Hyper-V Manager rename leaves the renamed VM's disks in the
    # old name's folder. Only the contract's Remove-VM checks that no other
    # registered VM uses a disk there before it deletes the directory.
    It 'hands <Case> to the contract''s Remove-VM and never deletes a disk directory itself' -ForEach @(
        @{ Case = 'a running VM and its directory'; StateBefore = 'running'; InUse = $false; Expected = 'remove-vm:running,remove-dir' }
        @{ Case = 'the leftover directory of a VM that is already absent'; StateBefore = 'absent'; InUse = $false; Expected = 'remove-vm:absent,remove-dir' }
        @{ Case = 'a directory another registered VM still uses'; StateBefore = 'running'; InUse = $true; Expected = 'remove-vm:running,keep-dir' }
        @{ Case = 'an absent VM''s directory another registered VM still uses'; StateBefore = 'absent'; InUse = $true; Expected = 'remove-vm:absent,keep-dir' }
    ) {
        $result = Invoke-CachingProxyStopFixture -Platform 'Windows' -RemovalSticks $true -StateBefore $StateBefore -DiskDirectory -DirectoryInUse:$InUse
        Assert-StringEqual -Expected '' -Actual $result.Threw -Because 'the stop never deletes a disk directory itself'
        Assert-StringEqual -Expected $Expected -Actual (@($result.Order | Where-Object { $_ -match '^(remove-vm|remove-dir|keep-dir|script-remove-item)' }) -join ',') `
            -Because 'the contract''s Remove-VM runs once, for an absent VM too, and its decision on the directory is the only one'
        Assert-StringEqual -Expected 'confirmed|absent' -Actual $result.ExitCall
        Assert-Equal -Expected 0 -Actual $result.ExitCode
        Assert-Equal -Expected 0 -Actual $result.Errors -Because ($result.ErrorMessages -join ' | ')
        Assert-Equal -Expected ([int]$InUse) -Actual $result.Warnings -Because "a directory the contract keeps is its warning, not an error; warnings: $($result.WarningText)"
    }

    It 'keeps the disk directory of a VM <Case>, and reports the stop as failed' -ForEach @(
        @{ Case = 'the removal leaves registered'; StateBefore = 'running' }
        @{ Case = 'whose state cannot be read'; StateBefore = 'unknown' }
    ) {
        $result = Invoke-CachingProxyStopFixture -Platform 'Windows' -RemovalSticks $false -StateBefore $StateBefore -DiskDirectory
        Assert-StringEqual -Expected '' -Actual $result.Threw -Because 'the stop never deletes a disk directory itself'
        Assert-StringEqual -Expected "remove-vm:$StateBefore" -Actual (@($result.Order | Where-Object { $_ -match '^(remove-vm|remove-dir|keep-dir|script-remove-item)' }) -join ',') `
            -Because 'disks deleted from under a VM that does not read absent leave a VM that can never boot'
        Assert-StringEqual -Expected "failed|$StateBefore" -Actual $result.ExitCall
        Assert-Equal -Expected 1 -Actual $result.ExitCode
        Assert-Match 'runner\.service_stop_final_state_unexpected' $result.WarningText
    }

    It 'goes on past a disk directory the contract keeps, under a caller that stops on errors' {
        $result = Invoke-CachingProxyStopFixture -Platform 'Windows' -RemovalSticks $true -StateBefore 'absent' -DiskDirectory -DirectoryInUse -CallerStops
        Assert-StringEqual -Expected '' -Actual $result.Threw -Because 'a directory the contract keeps is a warning, which the caller''s Stop preference does not turn into a terminating error'
        Assert-True $result.AfterCall 'the statement after the call runs'
        Assert-True $result.Succeeded 'the VM is retired, so the caller reads a completed stop from $?'
        Assert-StringEqual -Expected 'confirmed|absent' -Actual $result.ExitCall
        Assert-Equal -Expected 0 -Actual $result.ExitCode
        Assert-Match 'host\.vm_storage_delete_refused' $result.WarningText
    }
}
