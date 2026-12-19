<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b063c4-f3bc-4a1f-885e-8a2c257e7130
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test hostpool capability registration pester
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
    Pester coverage for Write-HostRegistrationRecord (Test.Capability.psm1): the
    runtime/host.registration.json the pool aggregator reads (Phase 0 of the
    multi-host pool harness, docs/opportunities.md); and for the host commands
    Test-CyclePlanCapability requires of a cycle plan.
.DESCRIPTION
    Throw-based assertions (Pester 5+). The fixture points
    $env:YURUNA_RUNTIME_DIR at a temp dir and seeds the $global:__Yuruna* identity
    channels the writer reads; all $global: access is confined to suppressed
    helpers (matching the production Copy-FailureArtifactsToStatusLog pattern).
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Capability.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# The fixture pair lives at file scope, not inside the Describe: a Describe body is
# executed during test discovery and everything it declares -- functions included -- is
# discarded before any It runs, so a Describe-local New-RegFixture would be unresolvable
# at the moment the It calls it.
function New-RegFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: temp dir + seeds globals/env; no production state.')]
    [OutputType([hashtable])]
    param()
    $saved = @{ Globals = (Save-YurunaTestGlobal -Name '__YurunaHostId', '__YurunaRunId'); Environment = (Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR') }
    $tmp = New-YurunaTestTempDir -Prefix 'yrn-reg'
    $env:YURUNA_RUNTIME_DIR = $tmp
    Set-YurunaTestGlobal -Value @{ __YurunaHostId = '42' + ('b' * 30); __YurunaRunId = [guid]::NewGuid().ToString() }
    return @{ Tmp = $tmp; Saved = $saved }
}

function Remove-RegFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test teardown: restores saved globals/env + removes the temp dir.')]
    param([Parameter(Mandatory)][hashtable]$Fixture)
    Restore-YurunaTestGlobal -Saved $Fixture.Saved.Globals
    Restore-YurunaTestEnvironment -Saved $Fixture.Saved.Environment
    Remove-YurunaTestTempDir $Fixture.Tmp
}

}

Describe 'Write-HostRegistrationRecord' {

    It 'publishes project origin without embedded credentials' -TestCases @(
        @{ Remote = 'https://fixture-user:PRIVATE_FIXTURE_TOKEN@example.invalid/owner/project.git' }
        @{ Remote = 'ssh://fixture-user:PRIVATE_FIXTURE_TOKEN@example.invalid/owner/project.git' }
    ) {
        param($Remote)
        $fx = New-RegFixture
        try {
            $runtime = Join-Path $fx.Tmp 'runtime'
            $project = Join-Path $fx.Tmp 'data/work/project'
            $null = New-Item -ItemType Directory -Path $runtime, $project
            $env:YURUNA_RUNTIME_DIR = $runtime
            & git -C $project init --quiet
            & git -C $project remote add origin $Remote
            $path = Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp
            Assert-NotNull $path
            $json = [IO.File]::ReadAllText($path)
            Assert-False ($json -match 'PRIVATE_FIXTURE_TOKEN|fixture-user') 'registration cannot publish credentials'
            Assert-StringEqual 'https://example.invalid/owner/project' ($json | ConvertFrom-Json).projectUrl
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'writes host.registration.json with identity, capabilities, and reserved fields' {
        $fx = New-RegFixture
        try {
            $path = Write-HostRegistrationRecord -HostPlatform 'host.windows.hyper-v' -RepoRoot $fx.Tmp
            Assert-True ($null -ne $path) 'returns the written path'
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-Equal -Expected 1 -Actual $rec.schemaVersion -Because 'schemaVersion'
            Assert-Equal -Expected ('42' + ('b' * 30)) -Actual $rec.hostID -Because 'hostID from the process global'
            Assert-Equal -Expected 'host.windows.hyper-v' -Actual $rec.hostPlatform -Because 'hostPlatform passthrough'
            Assert-Equal -Expected 'hyper-v' -Actual $rec.hypervisor -Because 'hypervisor derived from hostPlatform'
            Assert-True ($null -ne $rec.capabilities) 'capabilities block present'
            Assert-Equal -Expected 'host.windows.hyper-v' -Actual $rec.capabilities.hostPlatform -Because 'capabilities carries hostPlatform'
            # Reserved Horizon-B / planner fields exist (as null) so consumers can rely on the shape.
            foreach ($f in 'capacity','ipPool','disk','supportedGuests') {
                Assert-True ($rec.PSObject.Properties.Name -contains $f) "reserved field present: $f"
            }
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'derives the hypervisor short-name for each platform' {
        $fx = New-RegFixture
        try {
            $regPath = Join-Path $fx.Tmp 'host.registration.json'
            [void](Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp)
            $kvm = (Get-Content -Raw $regPath | ConvertFrom-Json).hypervisor
            Assert-Equal -Expected 'kvm' -Actual $kvm -Because 'host.ubuntu.kvm -> kvm'
            [void](Write-HostRegistrationRecord -HostPlatform 'host.macos.utm' -RepoRoot $fx.Tmp)
            $utm = (Get-Content -Raw $regPath | ConvertFrom-Json).hypervisor
            Assert-Equal -Expected 'utm' -Actual $utm -Because 'host.macos.utm -> utm'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'publishes the project facts and the access marker, and no other project data' {
        $fx = New-RegFixture
        try {
            $root = Join-Path $fx.Tmp 'checkout'
            $runtimeDir = Join-Path $root 'runtime/host'
            $projectDir = Join-Path $fx.Tmp 'data/work/project'
            New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $projectDir 'test') -Force | Out-Null
            $env:YURUNA_RUNTIME_DIR = $runtimeDir
            [IO.File]::WriteAllText((Join-Path $projectDir 'test/test.runner.yml'), "sequences: [workload.example]`n",
                [Text.UTF8Encoding]::new($false))
            $null = New-YurunaTestGitRepository -Path $projectDir -CommitMessage 'fixture'
            & git -C $projectDir remote add origin 'https://example.invalid/owner/project.git'
            $expectedCommit = "$(& git -C $projectDir rev-parse --short HEAD)".Trim()
            $access = [ordered]@{ url = 'https://example.invalid/owner/project'; status = 'denied'
                assignedBy = [ordered]@{ poolID = 'lab' }; checkedAt = '2026-01-01T00:00:00Z'; detail = 'fixture' }
            [IO.File]::WriteAllText((Join-Path $runtimeDir 'project.access.json'), ($access | ConvertTo-Json -Depth 4),
                [Text.UTF8Encoding]::new($false))

            [void](Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $runtimeDir 'host.registration.json') | ConvertFrom-Json
            Assert-StringEqual -Expected 'https://example.invalid/owner/project' -Actual $rec.projectUrl `
                'the registration lost the project origin'
            Assert-StringEqual -Expected $expectedCommit -Actual $rec.projectCommit `
                'the registration lost the project commit'
            Assert-StringEqual -Expected 'denied' -Actual $rec.projectAccess.status `
                'the registration lost the access probe result'
            Assert-StringEqual -Expected 'poolID' -Actual (@($rec.projectAccess.assignedBy.PSObject.Properties.Name) -join ',') `
                'assignedBy names the pool and nothing else'
            $names = [string[]]@($rec.PSObject.Properties.Name)
            [Array]::Sort($names, [StringComparer]::Ordinal)
            Assert-StringEqual -Expected ('activeExtensions,capabilities,capacity,disk,extensionTargets,gating,hostID,hostPlatform,' +
                    'hostServicePort,hostname,hypervisor,ipPool,network,pid,poolGuid,poolID,projectAccess,projectCommit,' +
                    'projectUrl,runID,schemaVersion,supportedGuests,writtenAtUtc') `
                -Actual ($names -join ',') 'the registration record gained or lost a top-level field'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'returns null without throwing when the runtime dir is unset' {
        $fx = New-RegFixture
        try {
            $env:YURUNA_RUNTIME_DIR = ''
            $r = Write-HostRegistrationRecord -HostPlatform 'host.windows.hyper-v' -RepoRoot $fx.Tmp
            Assert-True ($null -eq $r) 'best-effort: returns null, no throw, when runtime dir is unset'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'carries poolID + gating from pool.state.json into the record (the gating consumer leg)' {
        $fx = New-RegFixture
        try {
            # The runner derives these into pool.state.json; the registration writer forwards
            # them so the aggregator gets the gating policy without parsing pools.yml.
            $state = [ordered]@{ poolID = 'lab'; configuredState = 'run'; configurationOk = $true;
                gating = [ordered]@{ failuresBeforeAlert = 3; quorum = [ordered]@{ healthyThreshold = 0.5; degradedAfterSeconds = 1800 } } }
            [System.IO.File]::WriteAllText((Join-Path $fx.Tmp 'pool.state.json'), ($state | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
            [void](Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-Equal -Expected 'lab' -Actual $rec.poolID -Because 'poolID carried'
            Assert-Equal -Expected 3 -Actual $rec.gating.failuresBeforeAlert -Because 'gating.failuresBeforeAlert carried'
            Assert-Equal -Expected 0.5 -Actual $rec.gating.quorum.healthyThreshold -Because 'gating.quorum.healthyThreshold carried'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'writes a null gating when pool.state.json has none' {
        $fx = New-RegFixture
        try {
            $state = [ordered]@{ poolID = 'lab'; configuredState = 'run'; configurationOk = $true }
            [System.IO.File]::WriteAllText((Join-Path $fx.Tmp 'pool.state.json'), ($state | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
            [void](Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-True ($null -eq $rec.gating) 'gating null when pool.state.json carries none'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'folds an active stash-service marker into activeExtensions + extensionTargets' {
        $fx = New-RegFixture
        try {
            $marker = [ordered]@{ active = $true; vmName = 'yuruna-stash-service';
                hostPlatform = 'host.windows.hyper-v'; stashServiceBaseUrl = 'http://10.0.0.5' }
            [System.IO.File]::WriteAllText((Join-Path $fx.Tmp 'stash-service.json'), ($marker | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
            [void](Write-HostRegistrationRecord -HostPlatform 'host.windows.hyper-v' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-True ($rec.activeExtensions -contains 'stash-service') 'activeExtensions carries stash-service'
            Assert-Equal -Expected 'http://10.0.0.5' -Actual $rec.extensionTargets.'stash-service' -Because 'extensionTargets carries the advertised stash URL'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'does not advertise a torn-down stash marker (active:false)' {
        $fx = New-RegFixture
        try {
            $marker = [ordered]@{ active = $false; vmName = 'yuruna-stash-service';
                hostPlatform = 'host.windows.hyper-v'; stashServiceBaseUrl = 'http://10.0.0.5' }
            [System.IO.File]::WriteAllText((Join-Path $fx.Tmp 'stash-service.json'), ($marker | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
            [void](Write-HostRegistrationRecord -HostPlatform 'host.windows.hyper-v' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-True (-not ($rec.activeExtensions -contains 'stash-service')) 'active:false marker is not advertised'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'folds an active download-agent-service marker into activeExtensions + extensionTargets' {
        $fx = New-RegFixture
        try {
            $marker = [ordered]@{ active = $true; vmName = 'yuruna-download-agent-service';
                hostPlatform = 'host.ubuntu.kvm'; downloadAgentBaseUrl = 'http://10.0.0.9' }
            [System.IO.File]::WriteAllText((Join-Path $fx.Tmp 'download-agent-service.json'), ($marker | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
            [void](Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-True ($rec.activeExtensions -contains 'download-agent-service') 'activeExtensions carries download-agent-service'
            Assert-Equal -Expected 'http://10.0.0.9' -Actual $rec.extensionTargets.'download-agent-service' -Because 'extensionTargets carries the advertised agent URL'
        } finally { Remove-RegFixture -Fixture $fx }
    }

    It 'does not advertise a torn-down download-agent marker (active:false)' {
        $fx = New-RegFixture
        try {
            $marker = [ordered]@{ active = $false; vmName = 'yuruna-download-agent-service';
                hostPlatform = 'host.ubuntu.kvm'; downloadAgentBaseUrl = 'http://10.0.0.9' }
            [System.IO.File]::WriteAllText((Join-Path $fx.Tmp 'download-agent-service.json'), ($marker | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
            [void](Write-HostRegistrationRecord -HostPlatform 'host.ubuntu.kvm' -RepoRoot $fx.Tmp)
            $rec = Get-Content -Raw (Join-Path $fx.Tmp 'host.registration.json') | ConvertFrom-Json
            Assert-True (-not ($rec.activeExtensions -contains 'download-agent-service')) 'active:false marker is not advertised'
        } finally { Remove-RegFixture -Fixture $fx }
    }
}

# A plan whose steps run a host command this host does not have would build its
# guests and fail at the first such step, long after the plan could have said so.
Describe 'Test-CyclePlanCapability host command requirements' {
    BeforeAll {
        # Loading the handler module registers every built-in verb; the resolver
        # gives the walk the flat step list the engine numbers.
        Import-Module (Join-Path $here 'Test.SequenceHandler.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
        Import-Module (Join-Path $here 'Test.SequenceResolve.psm1') -Force -DisableNameChecking -Global
        Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))) 'framework/host/Yuruna.Host.Contract.psm1') -Force -DisableNameChecking
        $script:PlanRoot = New-YurunaTestTempDir -Prefix 'yrn-cap-plan'
        $script:EmptyBin = Join-Path $script:PlanRoot 'empty-bin'
        $null = New-Item -ItemType Directory -Path $script:EmptyBin -Force

        $script:GuiPlan = Join-Path $script:PlanRoot 'workload.fixture.yml'
        [IO.File]::WriteAllText($script:GuiPlan, @'
guestPrerequisites:
  ubuntu.server.24: []
component:
  - action: waitForSeconds
    seconds: 1
workload:
  - action: stopVM
  - action: startVM
'@)
        # Step 3 holds its ssh verb inside a retry block, so the record names
        # step 3, the number a failure record would carry for it.
        $script:SshPlan = Join-Path $script:PlanRoot 'workload.fixture.ssh.yml'
        [IO.File]::WriteAllText($script:SshPlan, @'
guestPrerequisites:
  ubuntu.server.24: []
component:
  - action: waitForSeconds
    seconds: 1
  - action: sshWaitReady
workload:
  - action: retry
    steps:
      - action: sshExec
        command: "true"
  - action: sshFetchAndExecute
    command: "/usr/local/lib/yuruna/fetch-and-execute.sh guest/fixture.sh"
'@)

        function New-FakeHostCommand {
            <#
            .SYNOPSIS
                A stand-in for a host command in a fresh PATH folder, which leaves
                a marker when anything runs it. Returns the folder and the marker.
            #>
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: writes throwaway files under the suite temp folder.')]
            [OutputType([hashtable])]
            param([string[]]$Name)
            $bin = Join-Path $script:PlanRoot ('bin-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $bin -Force
            $marker = Join-Path $bin 'ran'
            foreach ($commandName in $Name) {
                if ($IsWindows) {
                    [IO.File]::WriteAllText((Join-Path $bin "$commandName.cmd"), "@echo ran> `"$marker`"`r`n")
                } else {
                    $path = Join-Path $bin $commandName
                    [IO.File]::WriteAllText($path, "#!/bin/sh`necho ran > '$marker'`n")
                    [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
                }
            }
            return @{ Bin = $bin; Marker = $marker }
        }
    }
    AfterAll { Remove-YurunaTestTempDir $script:PlanRoot }
    BeforeEach { $script:SavedPath = Save-YurunaTestEnvironment -Name 'PATH' }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedPath }

    It 'registers the host commands each ssh and page verb runs, and none for the other verbs' {
        $declaring = @(Get-SequenceActionName | Where-Object { @((Get-SequenceAction -Name $_).HostCommandRequirement).Count -gt 0 } | Sort-Object)
        $declaring | Should -Be @('sshExec', 'sshFetchAndExecute', 'sshWaitReady', 'webClick', 'webClose', 'webExpect', 'webFill', 'webOpen', 'webPress', 'webSelect')
        $requirements = Get-SequenceActionRequirementMap
        foreach ($verb in $declaring) {
            @((Get-SequenceAction -Name $verb).HostCommandRequirement) | Should -Be @('ssh', 'ssh-keygen') -Because "$verb runs ssh, and the key check behind it runs ssh-keygen"
            @($requirements[$verb].HostCommand) | Should -Be @('ssh', 'ssh-keygen') -Because 'the plan check reads the requirement map'
        }
    }

    It 'refuses a plan whose steps run a command this host lacks, naming it and the steps, before any host verb runs' {
        $fake = New-FakeHostCommand -Name 'ssh-keygen'
        $env:PATH = $fake.Bin
        $hostVerb = Get-YurunaHostContractCommand
        foreach ($verb in $hostVerb) {
            Set-Item -LiteralPath "Function:\global:$verb" -Value ([scriptblock]::Create("throw 'the plan check ran the host verb $verb'"))
        }
        try {
            $cap = Test-CyclePlanCapability -SequencePath @($script:GuiPlan, $script:SshPlan) -HostPlatform 'host.ubuntu.kvm'
        } finally {
            foreach ($verb in $hostVerb) { Remove-Item -LiteralPath "Function:\global:$verb" -ErrorAction SilentlyContinue }
        }
        $cap.supported | Should -BeFalse
        @($cap.missingHostIO).Count | Should -Be 0
        @($cap.missingHostCommand).Count | Should -Be 1
        $cap.missingHostCommand[0].command | Should -Be 'ssh'
        @($cap.missingHostCommand[0].steps | ForEach-Object { "$($_.sequence) $($_.step) $($_.action)" }) | Should -Be @(
            'workload.fixture.ssh 2 sshWaitReady'
            'workload.fixture.ssh 3 sshExec'
            'workload.fixture.ssh 4 sshFetchAndExecute'
        )
        Test-Path -LiteralPath $fake.Marker | Should -BeFalse -Because 'the check resolves a command and never runs it'
    }

    It 'refuses a plan whose page steps need ssh this host lacks' {
        $pagePlan = Join-Path $script:PlanRoot 'workload.fixture.page.yml'
        [IO.File]::WriteAllText($pagePlan, @'
guestPrerequisites:
  ubuntu.server.24: []
workload:
  - action: webOpen
    url: "http://localhost:8080/"
'@)
        $env:PATH = $script:EmptyBin
        $cap = Test-CyclePlanCapability -SequencePath @($pagePlan) -HostPlatform 'host.ubuntu.kvm'
        $cap.supported | Should -BeFalse
        @($cap.missingHostCommand | ForEach-Object command) | Should -Be @('ssh', 'ssh-keygen')
        foreach ($missing in @($cap.missingHostCommand)) {
            @($missing.steps | ForEach-Object { "$($_.sequence) $($_.step) $($_.action)" }) | Should -Be @('workload.fixture.page 1 webOpen') -Because "$($missing.command) is needed by the page step"
        }
        @($cap.unknownActions).Count | Should -Be 0
    }

    It 'leaves a plan whose steps run no host command unaffected' {
        $env:PATH = $script:EmptyBin
        $cap = Test-CyclePlanCapability -SequencePath @($script:GuiPlan) -HostPlatform 'host.ubuntu.kvm'
        $cap.supported | Should -BeTrue
        @($cap.missingHostCommand).Count | Should -Be 0
    }

    It 'passes a host that has the commands, without running them' {
        $fake = New-FakeHostCommand -Name 'ssh', 'ssh-keygen'
        $env:PATH = $fake.Bin
        $cap = Test-CyclePlanCapability -SequencePath @($script:GuiPlan, $script:SshPlan) -HostPlatform 'host.ubuntu.kvm'
        $cap.supported | Should -BeTrue
        @($cap.missingHostCommand).Count | Should -Be 0
        Test-Path -LiteralPath $fake.Marker | Should -BeFalse -Because 'the check resolves a command and never runs it'
    }
}

# A handler that calls an OCR engine by name needs that engine whatever other
# providers are enabled; ocrAvailable alone passed a tapOn plan on a host whose
# only provider returns no word boxes.
Describe 'Test-CyclePlanCapability OCR engine requirements' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.SequenceHandler.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
        Import-Module (Join-Path $here 'Test.SequenceResolve.psm1') -Force -DisableNameChecking -Global
        $script:EnginePlanRoot = New-YurunaTestTempDir -Prefix 'yrn-cap-engine'
        $script:TapOnPlan = Join-Path $script:EnginePlanRoot 'workload.fixture.tapon.yml'
        [IO.File]::WriteAllText($script:TapOnPlan, @'
guestPrerequisites:
  ubuntu.server.24: []
workload:
  - action: tapOn
    label: Next
'@)
        Register-HostIOProvider -HostPlatform 'test.capability.click' -Action 'Send-VMClick' -Implementation { $true }
    }
    AfterAll {
        (Get-Variable -Name 'YurunaHostIOProviders' -Scope Global -ValueOnly).Remove('test.capability.click')
        Remove-YurunaTestTempDir $script:EnginePlanRoot
    }

    It 'refuses a plan whose tapOn step needs an OCR engine this host lacks, naming it and the step' {
        Mock Test-OcrProviderAvailable -ModuleName Test.Capability { $false }
        Mock Get-EnabledOcrProvider -ModuleName Test.Capability { @('macos-vision') }
        $cap = Test-CyclePlanCapability -SequencePath @($script:TapOnPlan) -HostPlatform 'test.capability.click'
        $cap.supported | Should -BeFalse
        $cap.ocrAvailable | Should -BeTrue -Because 'another provider is enabled, and that does not answer for tesseract'
        @($cap.missingHostIO).Count | Should -Be 0
        @($cap.missingOcrEngine).Count | Should -Be 1
        $cap.missingOcrEngine[0].engine | Should -Be 'tesseract'
        @($cap.missingOcrEngine[0].steps | ForEach-Object { "$($_.sequence) $($_.step) $($_.action)" }) | Should -Be @('workload.fixture.tapon 1 tapOn')
    }

    It 'passes when the engine is available' {
        Mock Test-OcrProviderAvailable -ModuleName Test.Capability { $true }
        Mock Get-EnabledOcrProvider -ModuleName Test.Capability { @('tesseract') }
        $cap = Test-CyclePlanCapability -SequencePath @($script:TapOnPlan) -HostPlatform 'test.capability.click'
        $cap.supported | Should -BeTrue
        @($cap.missingOcrEngine).Count | Should -Be 0
    }

    It 'reads a registration without the requirement as needing no engine' {
        Register-SequenceAction -Name 'yurunaTestProbeNoEngine' -ReplaySafety 'observe' -Handler { $true }
        @((Get-SequenceActionRequirementMap)['yurunaTestProbeNoEngine'].OcrEngine).Count | Should -Be 0
        # The shape an entry registered by older code in a outer runner has.
        (Get-SequenceAction -Name 'yurunaTestProbeNoEngine').Remove('OcrEngineRequirement')
        @((Get-SequenceActionRequirementMap)['yurunaTestProbeNoEngine'].OcrEngine).Count | Should -Be 0
    }

    It 'refuses a plan that clicks on a host with no pointer provider' {
        Mock Test-OcrProviderAvailable -ModuleName Test.Capability { $true }
        $cap = Test-CyclePlanCapability -SequencePath @($script:TapOnPlan) -HostPlatform 'test.capability.noclick'
        @($cap.missingHostIO) | Should -Be @('Send-VMClick')
        @($cap.missingOcrEngine).Count | Should -Be 0
    }
}

Describe 'Test-CyclePlanCapability click provider on KVM' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.SequenceHandler.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
        Import-Module (Join-Path $here 'Test.SequenceResolve.psm1') -Force -DisableNameChecking -Global
        Import-Module (Join-Path $here 'Test.HostIO.Kvm.psm1') -Force -DisableNameChecking -Global
        $script:KvmClickPlanRoot = New-YurunaTestTempDir -Prefix 'yrn-cap-kvmclick'
        $script:KvmClickPlan = Join-Path $script:KvmClickPlanRoot 'workload.fixture.yml'
        [IO.File]::WriteAllText($script:KvmClickPlan, @'
guestPrerequisites:
  ubuntu.server.24: []
component:
  - action: tapOn
    label: "Next"
workload:
  - action: stopVM
  - action: startVM
'@)
    }
    AfterAll { Remove-YurunaTestTempDir $script:KvmClickPlanRoot }

    It 'reports Send-VMClick missing only where no pointer is registered' {
        Mock Test-OcrProviderAvailable -ModuleName Test.Capability { $true }
        $kvm = Test-CyclePlanCapability -SequencePath @($script:KvmClickPlan) -HostPlatform 'host.ubuntu.kvm'
        Assert-False (@($kvm.missingHostIO) -ccontains 'Send-VMClick') "KVM lacked: $(@($kvm.missingHostIO) -join ', ')"
        $none = Test-CyclePlanCapability -SequencePath @($script:KvmClickPlan) -HostPlatform 'host.test.none'
        Assert-True (@($none.missingHostIO) -ccontains 'Send-VMClick') "host.test.none lacked: $(@($none.missingHostIO) -join ', ')"
    }
}
