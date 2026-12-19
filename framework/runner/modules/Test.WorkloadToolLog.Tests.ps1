<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42386fcb-9b22-4111-8798-b33f5405c9ec
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test workload helm kubectl diagnostic log pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES powershell-yaml
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Holds the per-tool logs the workload publisher writes -- helm.stderr.log for
    a chart, <tool>.stderr.log for a kubectl / helm / shell deployment -- and
    their .rc sidecars to their exact bytes.
.DESCRIPTION
    A project reaches these files through Deploy-Workload, and the system
    diagnostic reads them after a failure: every *.stderr.log is printed, and
    the .rc beside it is looked up by name. The content is therefore a contract
    with whoever reads the postmortem: one section per tool call, a
    "== <command> (exit=N) ==" header, then the call's output one line per
    object, and an .rc holding the last exit code with no line terminator.

    Each test runs the real deployment function against stand-ins for helm and
    kubectl -- global functions, which PowerShell resolves ahead of an
    executable of the same name, so an installed helm is never started and a
    host without one runs the same tests. The stand-ins take their output and
    exit code from a plan the test supplies and record the arguments they were
    called with.

    The last Describe holds the mechanism: a chart section reaches the log
    through one append, header and output together, and the publisher itself
    opens the log for none of them.

    The retry helper stamps each of its headers with the time, so Get-Date is
    mocked inside the retry module, and Start-Sleep so that no test waits out a
    backoff. Everything is written under TestDrive.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Workload.psm1') -Force -DisableNameChecking

    $script:Stamp = '2026-09-27T12:34:56Z'
    $script:EnvironmentName = @('contextName', 'workFolder', 'YURUNA_RETRY_MAX_ATTEMPTS', 'YURUNA_RETRY_DELAY_SECONDS')

    function ConvertTo-LogHex {
        <#
        .SYNOPSIS
            The bytes a log holding these lines must have, as hexadecimal text:
            UTF-8 with no byte order mark, every line followed by the platform
            line terminator.
        #>
        [CmdletBinding()]
        [OutputType([string])]
        param([string[]]$Line)
        $text = [System.Text.StringBuilder]::new()
        foreach ($entry in $Line) { $null = $text.Append($entry).Append([Environment]::NewLine) }
        return [System.BitConverter]::ToString([System.Text.UTF8Encoding]::new($false).GetBytes($text.ToString()))
    }

    function Confirm-LogContent {
        <#
        .SYNOPSIS
            Fails unless the file holds exactly the given lines, byte for byte.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory, Position = 0)][string]$Path,
            [Parameter(Position = 1)][string[]]$Line,
            [Parameter(Position = 2)][string]$Because = ''
        )
        $expected = ConvertTo-LogHex -Line $Line
        $actual = [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($Path))
        Assert-StringEqual $expected $actual ("$Because`nThe log holds:`n" + [System.IO.File]::ReadAllText($Path))
    }

    function Confirm-ExitCodeFile {
        <#
        .SYNOPSIS
            Fails unless the sidecar holds the exit code and nothing else: no
            line terminator, no byte order mark.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory, Position = 0)][string]$Path,
            [Parameter(Mandatory, Position = 1)][int]$ExitCode
        )
        $expected = [System.BitConverter]::ToString([System.Text.Encoding]::ASCII.GetBytes([string]$ExitCode))
        $actual = [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($Path))
        Assert-StringEqual $expected $actual "$Path must hold the bare exit code"
    }

    function New-ToolPlan {
        <#
        .SYNOPSIS
            A plan for a stand-in tool: what each verb prints and exits with,
            and the list its calls are recorded in.
        .PARAMETER Step
            Verb -> @{ Exit = <int>; Emit = <items>; Before = <script block> }.
            An item is a string for a line on the output stream, or
            @{ Error = '<text>' } for a line on the error stream, or $null for a
            null object on the output stream. Before is optional and runs in
            the folder the tool was started in, ahead of the output.
        #>
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Builds an in-memory fixture description.')]
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([Parameter(Mandatory)][hashtable]$Step)
        return @{ Step = $Step; Call = [System.Collections.Generic.List[string]]::new() }
    }

    function New-SequencedStep {
        <#
        .SYNOPSIS
            A step whose exit code and output follow a list, one entry per
            call, the last entry repeating: a tool that answers differently
            when it is called again.
        .PARAMETER Outcome
            @{ Exit = <int>; Emit = <items> } per call, in call order.
        #>
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Builds an in-memory fixture description.')]
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([Parameter(Mandatory)][hashtable[]]$Outcome)
        $state = @{ Calls = 0; Outcome = $Outcome }
        $step = @{ Exit = $Outcome[0].Exit; Emit = $Outcome[0].Emit }
        $step['Before'] = {
            $index = [Math]::Min($state.Calls, $state.Outcome.Count - 1)
            $step.Exit = $state.Outcome[$index].Exit
            $step.Emit = $state.Outcome[$index].Emit
            $state.Calls++
        }.GetNewClosure()
        return $step
    }

    function Set-ToolStandIn {
        <#
        .SYNOPSIS
            Defines a global function that stands in for a native tool and
            follows the given plan.
        #>
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Defines a test double that the suite removes again.')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Name,
            [Parameter(Mandatory)][hashtable]$Plan
        )
        $toolName = $Name
        $toolPlan = $Plan
        Set-Item -Path "Function:global:$Name" -Value {
            $verb = [string]$args[0]
            $toolPlan.Call.Add((@($args | ForEach-Object { [string]$_ }) -join ' '))
            if (-not $toolPlan.Step.ContainsKey($verb)) { throw "the $toolName stand-in has no step for '$verb'" }
            $step = $toolPlan.Step[$verb]
            if ($step.ContainsKey('Before')) { & $step.Before }
            foreach ($item in $step.Emit) {
                if ($item -is [hashtable]) { Write-Error -Message $item.Error -ErrorAction Continue }
                else { $item }
            }
            $global:LASTEXITCODE = [int]$step.Exit
        }.GetNewClosure()
    }

    function New-ChartFixture {
        <#
        .SYNOPSIS
            A project folder holding one chart named sample; returns the folder
            the chart deployment will keep its log in.
        #>
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Creates an isolated fixture beneath TestDrive.')]
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Root)
        $chart = Join-Path $Root 'workloads/sample'
        $null = New-Item -ItemType Directory -Force -Path $chart
        [System.IO.File]::WriteAllText((Join-Path $chart 'Chart.yaml'), "apiVersion: v2`nname: sample`nversion: 1.0.0`n")
        return (Join-Path $Root '.yuruna/lab/workloads/fixture-context/fixture')
    }

    function Invoke-ChartFixture {
        <#
        .SYNOPSIS
            Runs the chart deployment of the fixture project and returns what
            it returned: nothing on success, a failure manifest otherwise.
        .PARAMETER Preference
            An error preference to set in the publisher's own scope first, the
            way a caller of the publisher would have it set.
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Root, [string]$Preference = '')
        InModuleScope Yuruna.Workload -Parameters @{ Root = $Root; Preference = $Preference } {
            if ($Preference) { $ErrorActionPreference = $Preference }
            Invoke-WorkloadChartDeployment -ProjectRoot $Root -ConfigSubfolder 'lab' -contextName 'fixture-context' `
                -deployment @{ chart = 'sample'; variables = @{ installName = 'fixture' } } `
                -deploymentVars ([ordered]@{ replicas = '2' }) -workloadsFile 'workloads.yml' `
                -sw ([System.Diagnostics.Stopwatch]::StartNew())
        } 3>$null
    }

    function Invoke-ToolFixture {
        <#
        .SYNOPSIS
            Runs one kubectl deployment of the fixture project and returns what
            it returned: nothing on success, a failure manifest otherwise.
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Arguments)
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $Root '.yuruna/lab/workloads/fixture-context')
        InModuleScope Yuruna.Workload -Parameters @{ Root = $Root; Arguments = $Arguments } {
            $deployment = @{ kubectl = $Arguments }
            Invoke-WorkloadToolDeployment -kind (Resolve-YurunaDeploymentKind -Deployment $deployment) -ProjectRoot $Root `
                -ConfigSubfolder 'lab' -contextName 'fixture-context' -deployment $deployment `
                -deploymentVars ([ordered]@{}) -sw ([System.Diagnostics.Stopwatch]::StartNew())
        }
    }
}

Describe 'the workload publisher keeps its tool logs byte for byte' {
    BeforeEach {
        $script:OriginalLocation = (Get-Location).Path
        $script:OriginalExit = $global:LASTEXITCODE
        $script:SavedEnvironment = Save-YurunaTestEnvironment -Name $script:EnvironmentName
        Remove-Item -LiteralPath 'Env:YURUNA_RETRY_MAX_ATTEMPTS', 'Env:YURUNA_RETRY_DELAY_SECONDS' -ErrorAction SilentlyContinue
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock -ModuleName 'Yuruna.Retry' Start-Sleep { }
        Mock -ModuleName 'Yuruna.Retry' Get-Date { [datetime]::new(2026, 9, 27, 12, 34, 56, [DateTimeKind]::Utc) }
    }

    AfterEach {
        Remove-Item -Path Function:/helm, Function:/kubectl -ErrorAction SilentlyContinue
        Set-Location -LiteralPath $script:OriginalLocation
        $global:LASTEXITCODE = $script:OriginalExit
        Restore-YurunaTestEnvironment -Saved $script:SavedEnvironment
    }

    Context 'a chart deployment (helm.stderr.log and helm.rc)' {
        It 'logs lint and the install of a release that is not there yet' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @('==> Linting .', '[INFO] Chart.yaml: icon is recommended', '', '1 chart(s) linted, 0 chart(s) failed') }
                status  = @{ Exit = 1; Emit = @(@{ Error = 'Error: release: not found' }) }
                upgrade = @{ Exit = 0; Emit = @('Release "fixture" does not exist. Installing it now.', 'NAME: fixture', 'STATUS: deployed') }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $failure = Invoke-ChartFixture -Root $script:Root
            Assert-Null $failure 'a clean install returns nothing'
            Assert-StringEqual 'lint .|status fixture|upgrade --install --atomic fixture . --debug' ($plan.Call -join '|')
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) =='
                '==> Linting .', '[INFO] Chart.yaml: icon is recommended', '', '1 chart(s) linted, 0 chart(s) failed'
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) =="
                'Release "fixture" does not exist. Installing it now.', 'NAME: fixture', 'STATUS: deployed')
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 0
            Assert-StringEqual $script:OriginalLocation (Get-Location).Path
        }

        It 'stops at a failed lint with only the lint section and its exit code' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint = @{ Exit = 1; Emit = @('==> Linting .', @{ Error = '[ERROR] templates/: parse error' }, @{ Error = 'Error: 1 chart(s) linted, 1 chart(s) failed' }) }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $failure = Invoke-ChartFixture -Root $script:Root
            Assert-False $failure.success
            Assert-Equal 1 $failure.exitCode
            Assert-StringEqual 'lint .' ($plan.Call -join '|')
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=1) =='
                '==> Linting .', '[ERROR] templates/: parse error', 'Error: 1 chart(s) linted, 1 chart(s) failed')
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 1
        }

        It 'writes a header alone for a call that printed nothing' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @() }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 0; Emit = @() }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $null = Invoke-ChartFixture -Root $script:Root
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) =='
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) ==")
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 0
        }

        It 'logs the status and the rollback of a release that was left pending' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint     = @{ Exit = 0; Emit = @('1 chart(s) linted, 0 chart(s) failed') }
                status   = @{ Exit = 0; Emit = @('NAME: fixture', 'STATUS: pending-upgrade', 'REVISION: 3') }
                rollback = @{ Exit = 0; Emit = @('Rollback was a success! Happy Helming!') }
                upgrade  = @{ Exit = 0; Emit = @('STATUS: deployed') }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $failure = Invoke-ChartFixture -Root $script:Root
            Assert-Null $failure
            Assert-StringEqual 'lint .|status fixture|rollback fixture 0|upgrade --install --atomic fixture . --debug' ($plan.Call -join '|')
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) ==', '1 chart(s) linted, 0 chart(s) failed'
                '== pre-flight helm status (state=pending-upgrade; recovering) ==', 'NAME: fixture', 'STATUS: pending-upgrade', 'REVISION: 3'
                '== helm rollback fixture 0 (exit=0) ==', 'Rollback was a success! Happy Helming!'
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) ==", 'STATUS: deployed')
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 0
        }

        It 'logs the uninstall that follows a rollback with nothing to roll back to' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint      = @{ Exit = 0; Emit = @('1 chart(s) linted, 0 chart(s) failed') }
                status    = @{ Exit = 0; Emit = @('NAME: fixture', 'STATUS: pending-install') }
                rollback  = @{ Exit = 1; Emit = @(@{ Error = 'Error: release has no 0 version' }) }
                uninstall = @{ Exit = 0; Emit = @('release "fixture" uninstalled') }
                upgrade   = @{ Exit = 0; Emit = @('STATUS: deployed') }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $failure = Invoke-ChartFixture -Root $script:Root
            Assert-Null $failure
            Assert-StringEqual 'lint .|status fixture|rollback fixture 0|uninstall fixture --no-hooks|upgrade --install --atomic fixture . --debug' ($plan.Call -join '|')
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) ==', '1 chart(s) linted, 0 chart(s) failed'
                '== pre-flight helm status (state=pending-install; recovering) ==', 'NAME: fixture', 'STATUS: pending-install'
                '== helm rollback fixture 0 (exit=1) ==', 'Error: release has no 0 version'
                '== helm uninstall fixture --no-hooks (exit=0) ==', 'release "fixture" uninstalled'
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) ==", 'STATUS: deployed')
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 0
        }

        It 'logs a failed install and reports it with the exit code the sidecar holds' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @() }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 1; Emit = @('history.go:56: [debug] getting history for release fixture', @{ Error = 'Error: UPGRADE FAILED: timed out waiting for the condition' }) }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $failure = Invoke-ChartFixture -Root $script:Root
            Assert-False $failure.success
            Assert-Equal 1 $failure.exitCode
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) =='
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=1) =="
                'history.go:56: [debug] getting history for release fixture', 'Error: UPGRADE FAILED: timed out waiting for the condition')
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 1
        }

        It 'keeps text outside ASCII, trailing spaces and a line break inside one object as they were printed' {
            $work = New-ChartFixture -Root $script:Root
            $accented = "caf$([char]0xE9) $([char]0x4E2D)$([char]0x6587)"
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @($accented, 'trailing spaces   ', "one object`ntwo lines") }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 0; Emit = @() }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $null = Invoke-ChartFixture -Root $script:Root
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) ==', $accented, 'trailing spaces   ', "one object`ntwo lines"
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) ==")
        }

        It 'writes one empty line for a call whose whole output is a null object' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @($null) }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 0; Emit = @('a', $null, 'b') }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $null = Invoke-ChartFixture -Root $script:Root
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) ==', ''
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) ==", 'a', '', 'b')
        }

        It 'starts each chart run from an empty log and sidecar' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @('first run') }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 0; Emit = @() }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $null = Invoke-ChartFixture -Root $script:Root
            $plan.Step.lint.Emit = @('second run')
            $null = Invoke-ChartFixture -Root $script:Root
            Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
                '== helm lint (exit=0) ==', 'second run'
                "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=0) ==")
        }
    }

    Context 'a chart log that cannot be written' {
        BeforeEach {
            # The stand-in turns the log path into a folder while lint runs,
            # after the publisher cleared the old log and before its first
            # append: the content provider refuses to write to a folder on
            # every platform, and nothing else in the work folder is disturbed.
            $script:BlockLog = {
                $null = New-Item -ItemType Directory -Path 'helm.stderr.log'
                $null = New-Item -ItemType File -Path 'helm.stderr.log/keep'
            }
        }

        It 'does not stop the deployment while the publisher''s error preference is Continue' {
            $work = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @('1 chart(s) linted, 0 chart(s) failed'); Before = $script:BlockLog }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 0; Emit = @('STATUS: deployed') }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $failure = Invoke-ChartFixture -Root $script:Root -Preference 'Continue' 2>$null
            Assert-Null $failure 'a log that cannot be written is not a failed deployment'
            Assert-StringEqual 'lint .|status fixture|upgrade --install --atomic fixture . --debug' ($plan.Call -join '|')
            Confirm-ExitCodeFile (Join-Path $work 'helm.rc') 0
            Assert-True (Test-Path -LiteralPath (Join-Path $work 'helm.stderr.log') -PathType Container)
        }

        It 'stops the deployment at the first append while the publisher''s error preference is Stop' {
            $null = New-ChartFixture -Root $script:Root
            $plan = New-ToolPlan -Step @{
                lint    = @{ Exit = 0; Emit = @('1 chart(s) linted, 0 chart(s) failed'); Before = $script:BlockLog }
                status  = @{ Exit = 1; Emit = @() }
                upgrade = @{ Exit = 0; Emit = @('STATUS: deployed') }
            }
            Set-ToolStandIn -Name helm -Plan $plan
            $errorID = ''
            try { $null = Invoke-ChartFixture -Root $script:Root -Preference 'Stop' } catch { $errorID = [string]$_.FullyQualifiedErrorId }
            Assert-Match 'AddContentCommand$' $errorID 'the deployment must be stopped by the append itself'
            Assert-StringEqual 'lint .' ($plan.Call -join '|') 'no later helm call may run once the append stopped the deployment'
            Assert-StringEqual $script:OriginalLocation (Get-Location).Path
        }
    }

    Context 'a kubectl deployment (kubectl.stderr.log and kubectl.rc)' {
        It 'logs the attempt under the retry header and leaves the bare exit code beside it' {
            $work = Join-Path $script:Root '.yuruna/lab/workloads/fixture-context'
            $plan = New-ToolPlan -Step @{ apply = @{ Exit = 0; Emit = @('deployment.apps/sample created', 'service/sample created') } }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'apply -f manifest.yaml'
            Assert-Null $failure
            Assert-StringEqual 'apply -f manifest.yaml' ($plan.Call -join '|')
            Confirm-LogContent (Join-Path $work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl apply -f manifest.yaml attempt 1/5 (exit=0) =="
                'deployment.apps/sample created', 'service/sample created')
            Confirm-ExitCodeFile (Join-Path $work 'kubectl.rc') 0
            Assert-StringEqual $script:OriginalLocation (Get-Location).Path
        }

        It 'logs one section per attempt while a transient failure is retried' {
            $work = Join-Path $script:Root '.yuruna/lab/workloads/fixture-context'
            $plan = New-ToolPlan -Step @{ apply = @{ Exit = 1; Emit = @(@{ Error = 'Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout' }) } }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'apply -f manifest.yaml'
            Assert-False $failure.success
            Assert-Equal 5 $plan.Call.Count
            $expected = foreach ($attempt in 1..5) {
                "== $script:Stamp kubectl apply -f manifest.yaml attempt $attempt/5 (exit=1) =="
                'Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout'
            }
            Confirm-LogContent (Join-Path $work 'kubectl.stderr.log') @($expected)
            Confirm-ExitCodeFile (Join-Path $work 'kubectl.rc') 1
        }

        It 'appends a second deployment of the same tool to the same log' {
            $work = Join-Path $script:Root '.yuruna/lab/workloads/fixture-context'
            $plan = New-ToolPlan -Step @{
                apply  = @{ Exit = 0; Emit = @('applied') }
                delete = @{ Exit = 3; Emit = @(@{ Error = 'Error from server (NotFound): pods "gone" not found' }) }
            }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $null = Invoke-ToolFixture -Root $script:Root -Arguments 'apply -f manifest.yaml'
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'delete pod gone'
            Assert-False $failure.success
            Assert-Equal 3 $failure.exitCode
            Confirm-LogContent (Join-Path $work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl apply -f manifest.yaml attempt 1/5 (exit=0) ==", 'applied'
                "== $script:Stamp kubectl delete pod gone attempt 1/5 (exit=3) ==", 'Error from server (NotFound): pods "gone" not found')
            Confirm-ExitCodeFile (Join-Path $work 'kubectl.rc') 3
        }
    }

    # The API server commits a create whose answer is lost to an etcd timeout,
    # so the retry is refused as AlreadyExists. For create, that refusal is the
    # earlier attempt's completion when it is the only error kubectl printed;
    # for any other verb, on a first attempt, beside another error, and for an
    # object that is still being deleted, it is the failure it reads as, and a
    # retry that fails some other way, or with no error line at all, completes
    # nothing.
    Context 'a kubectl create whose first attempt the API server answered late' {
        BeforeEach {
            $script:TimedOut = @{ Error = 'Error from server: etcdserver: request timed out' }
            $script:Exists = @{ Error = 'Error from server (AlreadyExists): namespaces "website" already exists' }
            # What --v=1 prints on the error stream ahead of the error, from
            # each attempt's own kubectl process.
            $script:KlogFirst = @(
                @{ Error = 'I1109 06:09:06.498306   18844 envvar.go:195] "Feature gate default state" feature="InOrderInformersBatchProcess" enabled=true' }
                @{ Error = 'I1109 06:09:06.498344   18844 envvar.go:195] "Feature gate default state" feature="ClientsPreferCBOR" enabled=false' })
            $script:KlogSecond = @(
                @{ Error = 'I1109 06:09:25.629404   19127 envvar.go:195] "Feature gate default state" feature="ClientsPreferCBOR" enabled=false' }
                @{ Error = 'I1109 06:09:25.629455   19127 envvar.go:195] "Feature gate default state" feature="ClientsAllowCARotation" enabled=true' })
            $script:Work = Join-Path $script:Root '.yuruna/lab/workloads/fixture-context'
        }

        It 'passes when the retry is refused because the first attempt created the object, and the log says so' {
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(
                @{ Exit = 1; Emit = @($script:KlogFirst) + @($script:TimedOut) },
                @{ Exit = 1; Emit = @($script:KlogSecond) + @($script:Exists) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create namespace website --v=1'
            Assert-Null $failure 'the namespace exists, created by the attempt whose answer was lost'
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create namespace website --v=1 attempt 1/5 (exit=1) =="
                $script:KlogFirst.Error
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create namespace website --v=1 attempt 2/5 (exit=1; completedBy=already-applied) =="
                $script:KlogSecond.Error
                'Error from server (AlreadyExists): namespaces "website" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 0
        }

        It 'passes a create secret whose retry is refused in the wrapped form the subcommands that build the object print' {
            $wrapped = @{ Error = 'error: failed to create secret secrets "website-tls" already exists' }
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($wrapped) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create secret tls website-tls --key tls.key --cert tls.crt --namespace=website'
            Assert-Null $failure 'the secret exists, created by the attempt whose answer was lost'
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create secret tls website-tls --key tls.key --cert tls.crt --namespace=website attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create secret tls website-tls --key tls.key --cert tls.crt --namespace=website attempt 2/5 (exit=1; completedBy=already-applied) =="
                'error: failed to create secret secrets "website-tls" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 0
        }

        It 'passes a retried create -f whose refusal names the file it was creating from' {
            $sourced = @{ Error = 'Error from server (AlreadyExists): error when creating "namespace.yaml": namespaces "website" already exists' }
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($sourced) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create -f namespace.yaml'
            Assert-Null $failure 'the namespace exists, created by the attempt whose answer was lost'
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create -f namespace.yaml attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create -f namespace.yaml attempt 2/5 (exit=1; completedBy=already-applied) =="
                'Error from server (AlreadyExists): error when creating "namespace.yaml": namespaces "website" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 0
        }

        It 'still fails a retried create -f refused for one object and told another is invalid' {
            $mixed = @(
                @{ Error = 'Error from server (AlreadyExists): error when creating "a.yaml": namespaces "website" already exists' }
                @{ Error = 'Error from server (Invalid): error when creating "b.yaml": Namespace "web site" is invalid: metadata.name: Invalid value' })
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = $mixed })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create -f a.yaml -f b.yaml'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count 'an invalid object is not a passing failure, so the retry ends there'
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create -f a.yaml -f b.yaml attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create -f a.yaml -f b.yaml attempt 2/5 (exit=1) =="
                $mixed.Error)
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create -f refused for one object while another could not reach the server' {
            $aggregate = @(
                @{ Error = 'Error from server (AlreadyExists): error when creating "a.yaml": namespaces "website" already exists' }
                @{ Error = 'error when creating "b.yaml": Post "https://127.0.0.1:6443/api/v1/namespaces": dial tcp 127.0.0.1:6443: connect: connection refused' })
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = $aggregate })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create -f a.yaml -f b.yaml'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 5 $plan.Call.Count 'the refused connection is a passing failure, so the retry runs on, and the refusal beside it never completes the command'
            $expected = @(
                "== $script:Stamp kubectl create -f a.yaml -f b.yaml attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                foreach ($attempt in 2..5) {
                    "== $script:Stamp kubectl create -f a.yaml -f b.yaml attempt $attempt/5 (exit=1) =="
                    $aggregate.Error
                })
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') $expected
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create -f refused for one object while another did not validate' {
            # An object the resource visitor refuses before any request is
            # printed with no prefix when it is one error of several.
            $companion = @(
                @{ Error = 'Error from server (AlreadyExists): error when creating "a.yaml": namespaces "website" already exists' }
                @{ Error = 'error validating "b.yaml": error validating data: ValidationError(Namespace.metadata): unknown field "nmae" in io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta' })
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = $companion })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create -f manifests/'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count 'an object that does not validate is not a passing failure, so the retry ends there'
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create -f manifests/ attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create -f manifests/ attempt 2/5 (exit=1) =="
                $companion.Error)
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create -f refused for one object while another has a kind the cluster does not know' {
            # The mapping error carries a second line of advice with no prefix
            # of its own; the line before it is the error.
            $companion = @(
                @{ Error = 'Error from server (AlreadyExists): error when creating "a.yaml": namespaces "website" already exists' }
                @{ Error = 'resource mapping not found for name: "website" namespace: "" from "b.yaml": no matches for kind "Certificate" in version "cert-manager.io/v1"' }
                @{ Error = 'ensure CRDs are installed first' })
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = $companion })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create -f manifests/'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count 'a kind the cluster does not know is not a passing failure, so the retry ends there'
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create -f manifests/ attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create -f manifests/ attempt 2/5 (exit=1) =="
                $companion.Error)
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create refused for an object that is still being deleted' {
            # The server keeps the AlreadyExists reason for a terminating
            # object and says so in the message; that object is on its way
            # out, not the result of an earlier attempt.
            $terminating = @{ Error = 'Error from server (AlreadyExists): object is being deleted: namespaces "website" already exists' }
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($terminating) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create namespace website --v=1'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create namespace website --v=1 attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create namespace website --v=1 attempt 2/5 (exit=1) =="
                'Error from server (AlreadyExists): object is being deleted: namespaces "website" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create secret refused in the wrapped form for a secret that is still being deleted' {
            # The subcommands that build the object wrap the terminating
            # object's message the way they wrap the bare refusal, and both
            # end in 'already exists'; what tells them apart is that the
            # bare message follows the kind directly.
            $terminating = @{ Error = 'error: failed to create secret object is being deleted: secrets "website-tls" already exists' }
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($terminating) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create secret tls website-tls --key tls.key --cert tls.crt --namespace=website'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create secret tls website-tls --key tls.key --cert tls.crt --namespace=website attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create secret tls website-tls --key tls.key --cert tls.crt --namespace=website attempt 2/5 (exit=1) =="
                'error: failed to create secret object is being deleted: secrets "website-tls" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create whose second attempt could not reach the server and printed no error line to judge' {
            # kubectl prints a connection it could not open without any of the
            # error prefixes, so the attempt holds no line that could be the
            # refusal, and nothing an earlier attempt explains.
            $unreachable = @{ Error = 'Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout' }
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($unreachable) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create namespace website --v=1'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 5 $plan.Call.Count 'the unreachable server is a passing failure, so the retry runs on and exhausts'
            $expected = @(
                "== $script:Stamp kubectl create namespace website --v=1 attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                foreach ($attempt in 2..5) {
                    "== $script:Stamp kubectl create namespace website --v=1 attempt $attempt/5 (exit=1) =="
                    'Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout'
                })
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') $expected
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried create secret whose second attempt printed the wrapped timeout, not the wrapped refusal' {
            # The subcommands that build the object wrap the timeout the way
            # they wrap the refusal; only the tail tells them apart.
            $wrappedTimeout = @{ Error = 'error: failed to create secret etcdserver: request timed out' }
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($wrappedTimeout) }, @{ Exit = 1; Emit = @($wrappedTimeout) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create secret tls website-tls --key tls.key --cert tls.crt --namespace=website'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 5 $plan.Call.Count 'the timeout is a passing failure, so the retry runs on and exhausts'
            $expected = foreach ($attempt in 1..5) {
                "== $script:Stamp kubectl create secret tls website-tls --key tls.key --cert tls.crt --namespace=website attempt $attempt/5 (exit=1) =="
                'error: failed to create secret etcdserver: request timed out'
            }
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @($expected)
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a delete refused the same way, which no earlier attempt explains' {
            $plan = New-ToolPlan -Step @{ delete = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($script:Exists) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'delete namespace website'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl delete namespace website attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl delete namespace website attempt 2/5 (exit=1) =="
                'Error from server (AlreadyExists): namespaces "website" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a retried apply refused the same way, although its file is named create' {
            $plan = New-ToolPlan -Step @{ apply = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 1; Emit = @($script:Exists) })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'apply -f create-namespace.yaml'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl apply -f create-namespace.yaml attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl apply -f create-namespace.yaml attempt 2/5 (exit=1) =="
                'Error from server (AlreadyExists): namespaces "website" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'still fails a create refused on its first attempt as tool_failed' {
            $plan = New-ToolPlan -Step @{ create = @{ Exit = 1; Emit = @($script:Exists) } }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create namespace website --v=1'
            Assert-False $failure.success
            Assert-StringEqual 'tool_failed' $failure.failureClass
            Assert-Equal 1 $failure.exitCode
            Assert-Equal 1 $plan.Call.Count 'an AlreadyExists that no earlier attempt explains is not retried'
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create namespace website --v=1 attempt 1/5 (exit=1) =="
                'Error from server (AlreadyExists): namespaces "website" already exists')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 1
        }

        It 'passes a retried create that then exits zero, with no completion note' {
            $plan = New-ToolPlan -Step @{ create = (New-SequencedStep -Outcome @(@{ Exit = 1; Emit = @($script:TimedOut) }, @{ Exit = 0; Emit = @('namespace/website created') })) }
            Set-ToolStandIn -Name kubectl -Plan $plan
            $failure = Invoke-ToolFixture -Root $script:Root -Arguments 'create namespace website --v=1'
            Assert-Null $failure
            Assert-Equal 2 $plan.Call.Count
            Confirm-LogContent (Join-Path $script:Work 'kubectl.stderr.log') @(
                "== $script:Stamp kubectl create namespace website --v=1 attempt 1/5 (exit=1) =="
                'Error from server: etcdserver: request timed out'
                "== $script:Stamp kubectl create namespace website --v=1 attempt 2/5 (exit=0) =="
                'namespace/website created')
            Confirm-ExitCodeFile (Join-Path $script:Work 'kubectl.rc') 0
        }
    }
}

Describe 'the workload publisher appends once per chart section' {
    BeforeEach {
        $script:OriginalLocation = (Get-Location).Path
        $script:OriginalExit = $global:LASTEXITCODE
        $script:SavedEnvironment = Save-YurunaTestEnvironment -Name $script:EnvironmentName
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock -ModuleName 'Yuruna.Workload' Add-Content { }
        Mock -ModuleName 'Yuruna.Retry' Add-Content { }
    }

    AfterEach {
        Remove-Item -Path Function:/helm -ErrorAction SilentlyContinue
        Set-Location -LiteralPath $script:OriginalLocation
        $global:LASTEXITCODE = $script:OriginalExit
        Restore-YurunaTestEnvironment -Saved $script:SavedEnvironment
    }

    It 'writes the five sections of a recovered install in five appends, header and output together' {
        $null = New-ChartFixture -Root $script:Root
        $plan = New-ToolPlan -Step @{
            lint      = @{ Exit = 0; Emit = @(1..40 | ForEach-Object { "lint line $_" }) }
            status    = @{ Exit = 0; Emit = @('NAME: fixture', 'STATUS: pending-install') }
            rollback  = @{ Exit = 1; Emit = @(@{ Error = 'Error: release has no 0 version' }) }
            uninstall = @{ Exit = 0; Emit = @('release "fixture" uninstalled') }
            upgrade   = @{ Exit = 0; Emit = @(1..300 | ForEach-Object { "debug line $_" }) }
        }
        Set-ToolStandIn -Name helm -Plan $plan
        $null = Invoke-ChartFixture -Root $script:Root
        Should -Invoke Add-Content -ModuleName 'Yuruna.Workload' -Times 0 -Exactly
        Should -Invoke Add-Content -ModuleName 'Yuruna.Retry' -Times 5 -Exactly
        Should -Invoke Add-Content -ModuleName 'Yuruna.Retry' -Times 1 -Exactly -ParameterFilter {
            @($Value).Count -eq 41 -and @($Value)[0] -ceq '== helm lint (exit=0) =='
        }
        Should -Invoke Add-Content -ModuleName 'Yuruna.Retry' -Times 1 -Exactly -ParameterFilter {
            # The retry helper stamps the header with the time, which this Describe does not fix.
            @($Value).Count -eq 301 -and @($Value)[0] -cmatch '^== \S+ helm upgrade --install --atomic fixture --debug attempt 1/5 \(exit=0\) ==$'
        }
    }

    It 'writes a section that has no output in one append as well' {
        $null = New-ChartFixture -Root $script:Root
        $plan = New-ToolPlan -Step @{
            lint    = @{ Exit = 0; Emit = @() }
            status  = @{ Exit = 1; Emit = @() }
            upgrade = @{ Exit = 0; Emit = @() }
        }
        Set-ToolStandIn -Name helm -Plan $plan
        $null = Invoke-ChartFixture -Root $script:Root
        Should -Invoke Add-Content -ModuleName 'Yuruna.Workload' -Times 0 -Exactly
        Should -Invoke Add-Content -ModuleName 'Yuruna.Retry' -Times 2 -Exactly
    }
}

# A chart was copied over whatever an earlier copy left, with copy errors
# ignored, so a template the chart dropped was still installed; the install
# never retried a fetch that failed for a passing reason; and at the default
# -LogLevel Error a failure said which command failed but not why.
Describe 'the chart deployment starts from a fresh copy, retries a passing fetch failure and says why it failed' {
    BeforeEach {
        $script:OriginalLocation = (Get-Location).Path
        $script:OriginalExit = $global:LASTEXITCODE
        $script:SavedEnvironment = Save-YurunaTestEnvironment -Name $script:EnvironmentName
        Remove-Item -LiteralPath 'Env:YURUNA_RETRY_MAX_ATTEMPTS', 'Env:YURUNA_RETRY_DELAY_SECONDS' -ErrorAction SilentlyContinue
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock -ModuleName 'Yuruna.Retry' Start-Sleep { }
        Mock -ModuleName 'Yuruna.Retry' Get-Date { [datetime]::new(2026, 9, 27, 12, 34, 56, [DateTimeKind]::Utc) }
    }
    AfterEach {
        Remove-Item -Path Function:/helm, Function:/kubectl -ErrorAction SilentlyContinue
        Set-Location -LiteralPath $script:OriginalLocation
        $global:LASTEXITCODE = $script:OriginalExit
        Restore-YurunaTestEnvironment -Saved $script:SavedEnvironment
    }
    It 'removes what an earlier copy left before it copies the chart' {
        $work = New-ChartFixture -Root $script:Root
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $work 'templates')
        [System.IO.File]::WriteAllText((Join-Path $work 'templates/dropped.yaml'), "kind: ConfigMap`n")
        Set-ToolStandIn -Name helm -Plan (New-ToolPlan -Step @{
            lint = @{ Exit = 0; Emit = @() }; status = @{ Exit = 1; Emit = @() }; upgrade = @{ Exit = 0; Emit = @('STATUS: deployed') } })
        $result = Invoke-ChartFixture -Root $script:Root
        Assert-True ($null -eq $result) 'the chart applied'
        Assert-False (Test-Path -LiteralPath (Join-Path $work 'templates/dropped.yaml')) 'a template the chart no longer has is gone'
        Assert-True (Test-Path -LiteralPath (Join-Path $work 'Chart.yaml')) 'the chart was copied'
    }
    It 'refuses a work folder outside the project''s .yuruna tree and removes nothing' {
        $null = New-ChartFixture -Root $script:Root
        $outside = Join-Path $script:Root 'outside'
        $null = New-Item -ItemType Directory -Force -Path $outside
        [System.IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'keep')
        $result = InModuleScope Yuruna.Workload -Parameters @{ Root = $script:Root } {
            Invoke-WorkloadChartDeployment -ProjectRoot $Root -ConfigSubfolder 'lab' -contextName 'fixture-context' `
                -deployment @{ chart = 'sample'; variables = @{ installName = '../../../../outside' } } `
                -deploymentVars ([ordered]@{}) -workloadsFile 'workloads.yml' -sw ([System.Diagnostics.Stopwatch]::StartNew())
        }
        Assert-False $result.success
        Assert-Equal -Expected 'config_error' -Actual $result.failureClass
        Assert-True (Test-Path -LiteralPath (Join-Path $outside 'keep.txt')) 'nothing outside .yuruna was removed'
    }
    It 'retries an install whose fetch failed for a passing reason, and logs both attempts' {
        $work = New-ChartFixture -Root $script:Root
        $flip = @{ Calls = 0 }
        $upgrade = @{ Exit = 1; Emit = @(@{ Error = 'Error: failed to fetch https://charts.example.test/index.yaml : 503 Service Unavailable' }) }
        $upgrade['Before'] = {
            $flip.Calls++
            if ($flip.Calls -gt 1) { $upgrade.Exit = 0; $upgrade.Emit = @('STATUS: deployed') }
        }.GetNewClosure()
        $plan = New-ToolPlan -Step @{ lint = @{ Exit = 0; Emit = @() }; status = @{ Exit = 1; Emit = @() }; upgrade = $upgrade }
        Set-ToolStandIn -Name helm -Plan $plan
        $result = Invoke-ChartFixture -Root $script:Root
        Assert-True ($null -eq $result) 'the second attempt installed the chart'
        Assert-Equal -Expected 2 -Actual @($plan.Call | Where-Object { $_ -like 'upgrade *' }).Count
        Confirm-LogContent (Join-Path $work 'helm.stderr.log') @(
            '== helm lint (exit=0) =='
            "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 1/5 (exit=1) =="
            'Error: failed to fetch https://charts.example.test/index.yaml : 503 Service Unavailable'
            "== $script:Stamp helm upgrade --install --atomic fixture --debug attempt 2/5 (exit=0) =="
            'STATUS: deployed')
    }
    It 'puts the reason a chart or a tool failed into the failure message' {
        $null = New-ChartFixture -Root $script:Root
        Set-ToolStandIn -Name helm -Plan (New-ToolPlan -Step @{
            lint = @{ Exit = 0; Emit = @() }; status = @{ Exit = 1; Emit = @() }
            upgrade = @{ Exit = 1; Emit = @('history.go:56: [debug] getting history', @{ Error = 'Error: UPGRADE FAILED: timed out waiting for the condition' }) } })
        $chart = Invoke-ChartFixture -Root $script:Root
        Assert-Match -Pattern 'UPGRADE FAILED: timed out waiting for the condition$' -Actual $chart.errorMessage
        Set-ToolStandIn -Name kubectl -Plan (New-ToolPlan -Step @{
            delete = @{ Exit = 3; Emit = @(@{ Error = 'Error from server (NotFound): pods "gone" not found' }) } })
        $tool = Invoke-ToolFixture -Root $script:Root -Arguments 'delete pod gone'
        Assert-Equal -Expected 3 -Actual $tool.exitCode
        Assert-Match -Pattern 'kubectl exit 3 for: kubectl delete pod gone: Error from server \(NotFound\): pods "gone" not found$' -Actual $tool.errorMessage
    }
}

Describe 'the failure tail' {
    It 'keeps the last lines, redacted, within its bound' {
        $lines = @(1..10 | ForEach-Object { "line $_" }) + @('', '   ', 'token=s3cret-value')
        $tail = Get-YurunaOutputTail -Output $lines -SecretValue @('s3cret-value')
        Assert-Equal -Expected 'line 7 | line 8 | line 9 | line 10 | token=<redacted>' -Actual $tail
        $long = Get-YurunaOutputTail -Output @('x' * 900) -MaxChars 100 -SecretValue @()
        Assert-Equal -Expected 100 -Actual $long.Length
        Assert-True ($long.StartsWith('...')) 'a cut tail says so'
        Assert-Equal -Expected '' -Actual (Get-YurunaOutputTail -Output @() -SecretValue @())
    }
}
