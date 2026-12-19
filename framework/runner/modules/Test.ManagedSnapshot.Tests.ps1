<#PSScriptInfo
.VERSION 2026.12.18
.GUID 427cd801-2a06-4478-aac2-bff9219c1fdb
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test snapshot provenance
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES Pester
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>
#requires -version 7

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $module = Import-Module (Join-Path $PSScriptRoot 'Test.SnapshotManifest.psm1') -Force -PassThru -DisableNameChecking
    $runner = Import-Module (Join-Path $PSScriptRoot 'Test.SequenceRunner.psm1') -Force -PassThru -DisableNameChecking
    $script:savedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR'
    & $module {
        function script:Get-VMState { param($VMName) $null = $VMName; $script:FakeState }
        function script:Stop-YurunaVMForce {
            [CmdletBinding(SupportsShouldProcess)] [OutputType([bool])] param($VMName)
            if ($PSCmdlet.ShouldProcess($VMName)) { $script:FakeState = 'stopped' }
            return $true
        }
        function script:Remove-YurunaVM {
            [CmdletBinding(SupportsShouldProcess)] [OutputType([bool])] param($VMName)
            if ($PSCmdlet.ShouldProcess($VMName)) { $script:RemovedNames += $VMName; $script:FakeState = 'absent' }
            return $true
        }
    }
    & $runner {
        function script:Resolve-SequenceDependencyChain { $script:FixturePlan }
        function script:Read-SequenceFile { param($Path) $script:FixtureSequences[$Path] }
        function script:Test-VMDiskSnapshot {
            param($VMName, $ID)
            if ($script:FixtureIDs) { return $VMName -eq $ID -and $ID -in $script:FixtureIDs }
            return $script:FixtureSnapshotPresent
        }
    }
}

Describe 'managed baseline provenance and invalidation' {
BeforeEach {
    $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
    $null = New-Item -ItemType Directory -Path $root -Force
    Set-Content -LiteralPath (Join-Path $root 'baseline.sh') -Value 'version=1'
    $policy = @{ maxAgeHours = 24; rebuildOnMismatch = $true; sourceFiles = @('baseline.sh') }
    $identity = Get-SnapshotSourceIdentity -RepoRoot $root -GuestKey guest.ubuntu.server.26 -Policy $policy `
        -Variables @{ username = 'website'; hostname = 'website'; password = 'do-not-store-this' }
    $null = Write-SnapshotManifest -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v `
        -Extra @{ managedBaseline = $true; sourceIdentity = $identity } -Confirm:$false
    & $module { $script:FakeState = 'running'; $script:RemovedNames = @() }
    $paths = @{}
    $sequences = @{}
    foreach ($name in @('start', 'baseline', 'consumer')) {
        $paths[$name] = Join-Path $root "$name.yml"
        Set-Content -LiteralPath $paths[$name] -Value 'fixture'
        $sequences[$paths[$name]] = @{ steps = @(@{ action = 'fixture' }) }
    }
    $sequences[$paths.consumer].requiresSnapshot = @{ id = 'website' }
    $sequences[$paths.consumer].snapshotPolicy = $policy
    $sequences[$paths.baseline].snapshotPolicy = $policy
    $sequences[$paths.baseline].steps = @(@{ action = 'saveDiskSnapshot'; id = 'website' })
    $plan = @{ fullChain = @('start', 'baseline', 'consumer'); chainPaths = $paths
        effectiveVariables = @{ username = 'website'; hostname = 'website' }
        effectiveUsername = 'website'; effectiveHostname = 'website' }
    & $runner {
        param($Plan, $Sequences)
        $script:FixturePlan = $Plan; $script:FixtureSequences = $Sequences
        $script:FixtureSnapshotPresent = $true; $script:FixtureIDs = @()
    } $plan $sequences
}

AfterAll { Restore-YurunaTestEnvironment -Saved $script:savedRuntime }

    It 'hashes file contents but excludes credentials' {
        ($identity | ConvertTo-Json -Depth 8) | Should -Not -Match 'do-not-store-this'
        Set-Content -LiteralPath (Join-Path $root 'baseline.sh') -Value 'version=2'
        $changed = Get-SnapshotSourceIdentity -RepoRoot $root -GuestKey guest.ubuntu.server.26 -Policy $policy `
            -Variables @{ username = 'website'; hostname = 'website' }
        $changed.identitySha256 | Should -Not -Be $identity.identitySha256
    }

    It 'rejects a missing input instead of silently accepting an incomplete identity' {
        { Get-SnapshotSourceIdentity -RepoRoot $root -GuestKey guest.ubuntu.server.26 `
            -Policy @{ sourceFiles = @('missing.*') } } | Should -Throw
    }

    It 'accepts a fresh baseline with the expected identity' {
        (Test-SnapshotReusePolicy -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v `
            -Policy $policy -SourceIdentity $identity).Status | Should -Be reusable
    }

    It 'expires a baseline at its age limit' {
        (Test-SnapshotReusePolicy -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v `
            -Policy $policy -SourceIdentity $identity -NowUtc ([datetime]::UtcNow.AddHours(25))).Status | Should -Be stale
    }

    It 'uses the time limit for each sequence' {
        $saved = Get-SnapshotManifest -VMName website -SnapshotID website
        $limit = ([datetime]$saved.takenAtUtc).AddHours(6)
        $snapshot = @{ VMName = 'website'; SnapshotID = 'website'; HostPlatform = 'host.windows.hyper-v'; SourceIdentity = $identity }
        $shortPolicy = $policy.Clone()
        $shortPolicy.maxAgeHours = 6
        (Test-SnapshotReusePolicy @snapshot -Policy $shortPolicy -NowUtc $limit.AddSeconds(-1)).Status | Should -Be reusable
        (Test-SnapshotReusePolicy @snapshot -Policy $shortPolicy -NowUtc $limit).Status | Should -Be stale
        (Test-SnapshotReusePolicy @snapshot -Policy $shortPolicy -NowUtc $limit.AddSeconds(1)).Status | Should -Be stale
        (Test-SnapshotReusePolicy @snapshot -Policy $policy -NowUtc $limit).Status | Should -Be reusable
    }

    It 'rejects non-finite age limits instead of making a permanent baseline' {
        foreach ($limit in @([double]::NaN, [double]::PositiveInfinity)) {
            $policy.maxAgeHours = $limit
            { Test-SnapshotReusePolicy -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v `
                -Policy $policy -SourceIdentity $identity } | Should -Throw
        }
    }

    It 'refuses unrecognized snapshots even when automatic rebuild is selected' {
        $null = Write-SnapshotManifest -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v -Confirm:$false
        Remove-StaleManagedSnapshot -SnapshotID website -HostPlatform host.windows.hyper-v `
            -Policy $policy -SourceIdentity $identity -Confirm:$false | Should -BeFalse
        @(& $module { $script:RemovedNames }).Count | Should -Be 0
    }

    It 'refuses a manifest from another host platform' {
        (Test-SnapshotReusePolicy -VMName website -SnapshotID website -HostPlatform host.ubuntu.kvm `
            -Policy $policy -SourceIdentity $identity).Status | Should -Be refused
    }

    It 'honors WhatIf without touching the persisted VM' {
        $identity.identitySha256 = 'different'
        Remove-StaleManagedSnapshot -SnapshotID website -HostPlatform host.windows.hyper-v `
            -Policy $policy -SourceIdentity $identity -WhatIf | Should -BeFalse
        @(& $module { $script:RemovedNames }).Count | Should -Be 0
    }

    It 'removes only the verified stale baseline and its sidecar before a rebuild' {
        $identity.identitySha256 = 'different'
        Remove-StaleManagedSnapshot -SnapshotID website -HostPlatform host.windows.hyper-v `
            -Policy $policy -SourceIdentity $identity -Confirm:$false | Should -BeTrue
        @(& $module { $script:RemovedNames }) | Should -Be @('website')
        Get-SnapshotManifest -VMName website -SnapshotID website | Should -BeNullOrEmpty
    }

    It 'skips prerequisites only for a verified warm baseline' {
        $result = Resolve-TestSequencePlan -RepoRoot $root -SequencesDir $root -HostPlatform host.windows.hyper-v `
            -SequenceName consumer -OSKey ubuntu.server.26
        $result.warmPath | Should -BeTrue
        $result.chainEntries.Count | Should -Be 1
        $result.chainEntries[0].name | Should -Be consumer
    }

    It 'retains the complete chain when the snapshot does not exist' {
        & $runner { $script:FixtureSnapshotPresent = $false }
        $result = Resolve-TestSequencePlan -RepoRoot $root -SequencesDir $root -HostPlatform host.windows.hyper-v `
            -SequenceName consumer -OSKey ubuntu.server.26
        $result.warmPath | Should -BeFalse
        $result.chainEntries.Count | Should -Be 3
        $result.macAddressKey | Should -BeExactly '' -Because 'a build under the declared name keeps the hostname address'
    }

    It 'keeps the initial VM and builds a different baseline for a new installation on <Platform>' -ForEach @(
        @{ Platform = 'host.windows.hyper-v' }
        @{ Platform = 'host.ubuntu.kvm' }
    ) {
        $old = 'ubuntu-server-26-04-kubernetes-baseline-snapshot'
        $sequences[$paths.consumer].requiresSnapshot.id = $old
        $sequences[$paths.baseline].steps[0].id = $old
        & $runner { $script:FixtureIDs = @($args[0]) } $old
        & $module { $script:FakeState = 'absent' }
        $options = @{ RepoRoot = $root; SequencesDir = $root; HostPlatform = $Platform
            SequenceName = 'consumer'; OSKey = 'ubuntu.server.26' }
        $cold = Resolve-TestSequencePlan @options
        $cold.resolveFailed | Should -BeFalse
        $cold.warmPath | Should -BeFalse
        $cold.chainEntries.name | Should -Be @('start', 'baseline', 'consumer')
        $new = $cold.requiredSnapshotId
        $new | Should -Match "^$old-[0-9a-f]{12}$"
        $cold.macAddressKey | Should -BeExactly $new -Because 'the VM that stays under the declared name keeps the hostname address'
        (Resolve-TestSequencePlan @options).requiredSnapshotId | Should -Be $new
        $null = Write-SnapshotManifest -VMName $new -SnapshotID $new -HostPlatform $Platform `
            -Extra @{ managedBaseline = $true; sourceIdentity = $identity } -Confirm:$false
        & $runner { $script:FixtureIDs += $args[0] } $new
        $warm = Resolve-TestSequencePlan @options
        $warm.warmPath | Should -BeTrue
        $warm.requiredSnapshotId | Should -Be $new
        $warm.chainEntries.Count | Should -Be 1
        $warm.macAddressKey | Should -BeExactly '' -Because 'a warm cycle builds no VM'
        Set-Content -LiteralPath (Join-Path $root 'baseline.sh') -Value 'version=2'
        & $module { $script:FakeState = 'stopped' }
        $next = Resolve-TestSequencePlan @options
        $next.resolveFailed | Should -BeFalse
        $next.warmPath | Should -BeFalse
        $next.requiredSnapshotId | Should -Be $new
        $next.macAddressKey | Should -BeExactly $new
        @(& $module { $script:RemovedNames }) | Should -Be @($new)
        Get-SnapshotManifest -VMName $old -SnapshotID $old | Should -BeNullOrEmpty
    }

    It 'stops the plan if the save step has no policy' {
        $sequences[$paths.baseline].Remove('snapshotPolicy')
        Remove-Item -LiteralPath (Get-SnapshotManifestPath -VMName website -SnapshotID website)
        & $module { $script:FakeState = 'absent' }
        $result = Resolve-TestSequencePlan -RepoRoot $root -SequencesDir $root -HostPlatform host.windows.hyper-v `
            -SequenceName consumer -OSKey ubuntu.server.26 -WarningAction SilentlyContinue
        $result.resolveFailed | Should -BeTrue
        $result.errorMessage | Should -Match 'saveDiskSnapshot'
        Test-Path -LiteralPath (Join-Path (Get-SnapshotManifestDir) 'website.suffix') | Should -BeFalse
        @(& $module { $script:RemovedNames }).Count | Should -Be 0
    }

    It 'keeps the same name if the new manifest is missing' {
        Set-Content -LiteralPath (Join-Path (Get-SnapshotManifestDir) 'website.suffix') -Value '0123456789ab' -NoNewline
        & $module { $script:FakeState = 'absent' }
        $result = Resolve-TestSequencePlan -RepoRoot $root -SequencesDir $root -HostPlatform host.ubuntu.kvm `
            -SequenceName consumer -OSKey ubuntu.server.26 -WarningAction SilentlyContinue
        $result.resolveFailed | Should -BeTrue
        $result.errorMessage | Should -Match 'missing'
        $result.requiredSnapshotId | Should -Be 'website-0123456789ab'
        @(& $module { $script:RemovedNames }).Count | Should -Be 0
    }

    It 'stops the plan when <Case>' -ForEach @(
        @{ Case = 'the manifest contains incorrect JSON'; Detail = 'unreadable' }
        @{ Case = 'the manifest identifies a different host'; Detail = 'hostName' }
        @{ Case = 'the policy prevents a rebuild'; Detail = 'missing' }
        @{ Case = 'the VM state is unknown'; Detail = 'unknown' }
        @{ Case = 'the suffix contains a path'; Detail = 'suffix' }
    ) {
        $manifest = Get-SnapshotManifestPath -VMName website -SnapshotID website
        $suffix = Join-Path (Get-SnapshotManifestDir) 'website.suffix'
        switch ($Case) {
            'the manifest contains incorrect JSON' { Set-Content -LiteralPath $manifest -Value '{' }
            'the manifest identifies a different host' {
                $null = Write-SnapshotManifest -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v `
                    -Extra @{ managedBaseline = $true; hostName = 'another-host' } -Confirm:$false
            }
            'the suffix contains a path' { Set-Content -LiteralPath $suffix -Value '../another-vm' }
            default {
                Remove-Item -LiteralPath $manifest
                $policy.rebuildOnMismatch = $Case -eq 'the VM state is unknown'
                & $module { $script:FakeState = 'unknown' }
            }
        }
        $result = Resolve-TestSequencePlan -RepoRoot $root -SequencesDir $root -HostPlatform host.windows.hyper-v `
            -SequenceName consumer -OSKey ubuntu.server.26 -WarningAction SilentlyContinue
        $result.resolveFailed | Should -BeTrue
        $result.errorMessage | Should -Match $Detail
        $result.warmPath | Should -BeFalse
        @(& $module { $script:RemovedNames }).Count | Should -Be 0
        if ($Case -ne 'the suffix contains a path') { Test-Path -LiteralPath $suffix | Should -BeFalse }
    }

    It 'sets snapshotExpired only for an expired snapshot at the first restore (<Case>)' -ForEach @(
        @{ Case = 'first restore'; Replan = $true }
        @{ Case = 'automatic rebuild off'; Replan = $false }
        @{ Case = 'different source'; Replan = $false }
        @{ Case = 'resume'; Replan = $false }
        @{ Case = 'step 2'; Replan = $false }
    ) {
        Import-Module (Join-Path $PSScriptRoot 'Test.Log.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $PSScriptRoot 'Test.GuestWorkload.psm1') -Global -DisableNameChecking
        $env:YURUNA_LOG_DIR = Join-Path $root 'log'
        $null = New-Item -ItemType Directory -Path $env:YURUNA_LOG_DIR
        & (Get-Module Test.SequenceEngine) { param($Path) $script:repoRoot = $Path } $root
        Mock Restart-VMConsole -ModuleName Test.SequenceEngine { $true }
        Mock Get-VMScreenshot -ModuleName Test.SequenceEngine { $false }
        Mock Send-CycleEventSafely -ModuleName Test.SequenceEngine {}
        Mock Resolve-SequencePath -ModuleName Test.SequenceEngine { $paths.consumer }
        Mock Read-SequenceFile -ModuleName Test.SequenceEngine { $sequences[$paths.consumer] }
        $policy.rebuildOnMismatch = $Case -ne 'automatic rebuild off'
        $sequences[$paths.consumer].steps = @(@{ action = 'loadDiskSnapshot'; id = 'website' })
        if ($Case -eq 'step 2') {
            $sequences[$paths.consumer].steps = @(@{ action = 'waitForSeconds'; seconds = 0 }) + $sequences[$paths.consumer].steps
        }
        $argsPlan = @{ RepoRoot = $root; SequencesDir = $root; HostPlatform = 'host.windows.hyper-v'
            SequenceName = 'consumer'; OSKey = 'ubuntu.server.26' }
        (Resolve-TestSequencePlan @argsPlan).warmPath | Should -BeTrue
        $null = Write-SnapshotManifest -VMName website -SnapshotID website -HostPlatform host.windows.hyper-v `
            -Extra @{ managedBaseline = $true; sourceIdentity = $identity; takenAtUtc = [datetime]::UtcNow.AddHours(-25) } -Confirm:$false
        if ($Case -eq 'different source') { Set-Content -LiteralPath (Join-Path $root 'baseline.sh') -Value 'version=2' }
        $resume = if ($Case -eq 'resume') { 'consumer' } else { '' }
        $result = Invoke-GuestWorkloadSequence -RepoRoot $root -SequencesDir $root -HostPlatform host.windows.hyper-v `
            -GuestKey guest.ubuntu.server.26 -VMName website -SequenceNames consumer -EffectiveVariables $plan.effectiveVariables `
            -ResumeFromSequence $resume -ReplanOnExpiration
        $result.success | Should -BeFalse
        [bool]$result.snapshotExpired | Should -Be $Replan
        Test-Path (Join-Path $env:YURUNA_LOG_DIR 'last_failure.json') | Should -Be (-not $Replan)
        @(& $module { $script:RemovedNames }).Count | Should -Be 0
        if ($Replan) {
            $next = Resolve-TestSequencePlan @argsPlan
            $next.warmPath | Should -BeFalse
            $next.chainEntries.Count | Should -Be 3
            @(& $module { $script:RemovedNames }) | Should -Be @('website')
        }
    }

    It 'rebuilds after a source change and never reuses the expired disk' {
        Set-Content -LiteralPath (Join-Path $root 'baseline.sh') -Value 'version=2'
        $result = Resolve-TestSequencePlan -RepoRoot $root -SequencesDir $root -HostPlatform host.windows.hyper-v `
            -SequenceName consumer -OSKey ubuntu.server.26
        $result.resolveFailed | Should -BeFalse
        $result.warmPath | Should -BeFalse
        $result.chainEntries.Count | Should -Be 3
        @(& $module { $script:RemovedNames }) | Should -Be @('website')
    }
}

Describe 'a rebuild under a new managed snapshot name reaches the guest builder with its MAC address key' {
    BeforeAll {
        $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
    }

    # Without the key, the builder uses the hostname address. The VM with the
    # name in requiresSnapshot.id has this address, and the hypervisor does not
    # accept the build.
    It 'forwards the key before the build in <Site>' -ForEach @(
        @{ Site = 'framework/runner/modules/Test.InnerRunner.psm1'; Plan = 'snapshotPlan' }
        @{ Site = 'framework/runner/modules/Test.Orchestrator.psm1'; Plan = 'plan' }
        @{ Site = 'operate/Debug-TestSequence.ps1'; Plan = 'plan' }
    ) {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot $Site)
        $forward = "if (`$$Plan.macAddressKey) { `$newVMArguments.MacAddressKey = `$$Plan.macAddressKey }"
        $at = $text.IndexOf($forward, [StringComparison]::Ordinal)
        $at | Should -BeGreaterOrEqual 0 -Because "$Site builds a VM from the plan"
        $text.IndexOf($forward, $at + 1, [StringComparison]::Ordinal) | Should -Be -1
        $build = $text.IndexOf('New-YurunaVM @newVMArguments', $at, [StringComparison]::Ordinal)
        $build | Should -BeGreaterThan $at -Because 'the key must be in the arguments before the build'
    }

    It 'declares -MacAddressKey on New-YurunaVM of <HostDriver>' -ForEach @(
        @{ HostDriver = 'ubuntu.kvm' }
        @{ HostDriver = 'macos.utm' }
        @{ HostDriver = 'windows.hyper-v' }
    ) {
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot "framework/host/$HostDriver/modules/Yuruna.Host.psm1")
        $function = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-YurunaVM' }, $true)
        $names = @($function.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $names | Should -Contain 'MacAddressKey' -Because 'the wrapper passes only its bound parameters to the dispatcher'
    }
}
