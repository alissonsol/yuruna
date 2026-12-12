<#PSScriptInfo
.VERSION 2026.12.11
.GUID 42801635-2de0-4574-8b48-dbac5d2347c2
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna install setup standalone lab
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
    Guided setup for a pool worker, standalone host, or lab beacon.
.DESCRIPTION
    Runs AFTER the OS bootstrapper (install/ubuntu.kvm.sh, install/macos.utm.sh,
    install/windows.hyper-v.ps1) has installed packages and cloned the repo.
    This script installs nothing and clones nothing: it asks what it cannot
    infer, then orchestrates the scripts that already do each job.

    Three modes:

      Pool worker      joins an existing Syzygy lab from its caching proxy URL.
                       Discovers the remote services, enrolls the host, and adds
                       it to the lab's Syzygy pool if it has no membership, or
                       to an older lab's 'default' pool. With neither, the host
                       stays unassigned and setup warns. Existing local service
                       VMs and shares require consent to retire. After joining,
                       setup offers to enable host automation and validates the
                       resulting configuration.
      Standalone host  one machine that runs tests by itself. Storage defaults
                       to this machine. Brings up only the caching proxy (its
                       smaller profile) and the stash service; further service
                       VMs are started by hand when wanted (e.g.
                       test/service/Start-DownloadAgentServiceVM.ps1), or opted into
                       the run with their config key.
      Lab              a beacon that other machines join: shared storage, the
                       caching proxy, the stash, download-agent and
                       pool-control services, and the Syzygy's own pool.

    ORDERING. Storage comes BEFORE the service VMs on standalone hosts and lab beacons. The stash
    service exits 1 without configured storage, and the caching proxy bakes
    storage into its guest seed at build time -- so a proxy built first is a
    proxy that has to be rebuilt.

    RE-RUNNABLE. Re-running detects what is already true and skips it, so a run
    interrupted halfway is resumed by running it again.

    A service VM that is already healthy is ADOPTED rather than rebuilt, because
    a re-run is usually a repair. Adoption keeps the base image, the seed and the
    configuration baked in at build time, so -Rebuild is what forces the teardown
    that APPLIES a change instead of preserving the very thing the change was
    meant to replace -- and it is also what clears a half-removed VM the last run
    left registered. Budget for it: rebuilding the proxy is roughly 15 minutes.

    LOGGED. Every run writes test/status/log/setup.<yyyy.MM.dd.HH.mm>.log: each
    question, the answer taken and where it came from, each step and its outcome,
    each child script's command line and exit code, and the closing report. A
    setup run is long and mostly unattended in the middle, so by the time anyone
    asks what it did the console is usually gone. The child scripts keep the
    console -- see Invoke-RepoScript for why piping them would make their prompts
    invisible -- and transcribe themselves alongside the run log instead; a child
    that exits non-zero has its tail folded into the log, so a failed step names
    its own reason rather than only its exit code.

    WINDOWS RUNS ELEVATED. Enable-TestAutomation and all three Start-*VM scripts
    independently refuse without Administrator, so the whole run is elevated
    once, up front, rather than failing four steps in. The Stop-*VM scripts need
    it just as much and announce it far less: they remove Hyper-V VMs, so
    unelevated they fail somewhere inside the teardown instead of refusing at
    the top.
.PARAMETER AnswerFile
    YAML answers for an unattended run -- the same code path as the interactive
    one, with no prompts. A guided run writes the answer file it used, so the
    next machine can be set up with it. Schema:

        setup:
          type: standalone          # standalone | lab | worker
          runTests: true            # configure this machine's host settings
          projectUrl: ''            # '' keeps whatever test.config.yml has;
                                    # omit the key to take the script's default
        storage:
          kind: local               # local | nas | none  ('none' is standalone-only)
          localRoot: '/srv'         # kind: local -- REQUIRED unattended, see below
          networkPath: '//ypool-nas/work/yuruna.pool'
          networkUser: 'yuruna-pool'
          stashStorageNetworkPath: '//ystash-nas/work/yuruna.stash'
          stashStorageNetworkUser: 'yuruna-stash'
          onFailure: stop           # stop | local -- see below
        lab:
          name: workshop

    A worker answer file uses setup.type: worker with syzygy.address set to the
    caching proxy landing URL. It can set syzygy.retireLocalServices: true to
    authorize retiring this machine's local service VMs and SMB shares. The
    worker discovers its storage settings from the lab and uses no storage answers.

    There is no lab.createDefaultPool key. A lab beacon always ends with its
    Syzygy's own pool, named syzygy-<host type>-<suffix> (as in
    syzygy-macos-159, with the suffix the service VM names carry): the run
    inspects the pool storage it just configured and creates the pool in that
    configuration store when it carries none, leaving an existing pool of that
    name untouched. A 'default' pool from an older lab stays as it is. A lab
    without a pool is a lab nothing can enroll into, so declining it only ever
    produced a beacon that looked finished. The key is warned about and
    ignored if an older answer file still carries it.

    setup.projectUrl is never prompted for. A run with no answer file entry uses
    the $DefaultProjectUrl set at the top of the script, so an operator who does
    not know the project repo still ends with a testable machine. Setting the key
    to '' opts out and keeps whatever test.config.yml already has.

    storage.localRoot is required for an unattended kind: local run (and for an
    unattended NAS run whose onFailure is 'local'). Interactively the root is
    resolved here from the platform's convention and never asked for, because
    New-LocalLabStorage.ps1 runs as a child with its stdin closed and a question
    it asks reaches nobody. Unattended there is no convention anyone chose, so
    the run stops with this key named rather than creating OS accounts and shares
    at a path nobody picked.

    storage.onFailure governs an unreachable NAS, identically in both modes. The
    default is 'stop': a lab quietly becoming beacon-local when the operator
    asked for a NAS is the kind of divergence nobody notices until the beacon is
    a single point of failure. Set it to 'local' to have an unreachable NAS fall
    back to real local shares on this machine.

    NAS answers default to the corresponding values already in test.config.yml.
    Pool and stash use independent shares and accounts; an older answer file can
    omit the stash answers when this machine already has them configured.
    Existing local mount paths are preserved. Interactive runs ask for each NAS
    password securely; Enter keeps an existing stored credential. Unattended
    runs require the real NAS credentials to be stored beforehand. Passwords
    never appear in the answer file or setup log.
.PARAMETER Rebuild
    Tear down and rebuild every service VM this run touches instead of adopting
    a healthy one. This is how a changed address or credential reaches a guest:
    the seed is baked at build time, so adoption by definition preserves the
    very thing the change was meant to replace. Budget roughly 15 minutes for
    the caching proxy, and expect its warm squid cache to be discarded.
.PARAMETER LogPath
    Continue an existing run log instead of opening a new one. The Windows
    elevated relaunch passes it to itself so one file holds the whole run; there
    is no reason to set it by hand.
.PARAMETER logLevel
    Error | Warning | Information | Verbose | Debug -- how much of the run
    reaches the console. Each level shows itself and every higher-priority one,
    so Debug shows everything. Omitted, the level comes from logLevel: in
    config/current/test.config.yml, and from 'Information' when that file says nothing
    either.

    It does not stop at this script. The resolved level is published as
    $env:YURUNA_LOG_LEVEL, and every script started from here -- down to the
    per-guest image and VM builders -- reads it from the environment it
    inherits, because PowerShell preference variables do not cross a process
    boundary. So -logLevel Debug makes the WHOLE setup verbose, which is what a
    bring-up that failed somewhere inside a child script needs.

    The run log records what this script emits whatever the level is set to;
    this only decides how much of it also reaches the terminal.
.PARAMETER WhatIf
    Print the ordered task list and stop, changing nothing -- except the run log,
    which a preview writes like any other run. What the preview would do is
    exactly what is worth keeping.
.EXAMPLE
    pwsh install/setup.ps1
.EXAMPLE
    pwsh install/setup.ps1 -WhatIf
.EXAMPLE
    pwsh install/setup.ps1 -AnswerFile lab-answers.yml
.EXAMPLE
    pwsh install/setup.ps1 -logLevel Debug
    Everything this script and every child script it starts can say.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$AnswerFile = '',
    [string]$LogPath = '',
    [ValidateSet('Error', 'Warning', 'Information', 'Verbose', 'Debug', IgnoreCase = $true)]
    [string]$logLevel,
    [switch]$Rebuild,
    [Parameter(DontShow)][switch]$ReportRunnerReady
)

Import-Module (Join-Path $PSScriptRoot '../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../automation/Yuruna.Configuration.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
# Several preflight probes read a native command's exit code as the ANSWER
# ("is libvirtd running?"), not as a failure. Pinned so an ambient preference
# cannot turn those into terminating errors.
$PSNativeCommandUseErrorActionPreference = $false

# Bound to a script-scoped copy that the helpers read. A re-run is usually a
# repair, so service VMs are adopted when they are already healthy; -Rebuild is
# how an operator forces the teardown that re-bakes changed configuration into a
# guest seed, which adoption by definition does not do.
$Script:Rebuild = [bool]$Rebuild

# Rendered here, at script scope, because $PSBoundParameters inside a function is
# that function's own. Keep the elevation handoff switch out of the arguments
# shown when setup asks the operator to rerun it.
$Script:InvokedWith = (@(
    $PSBoundParameters.GetEnumerator() | Where-Object Key -NE 'ReportRunnerReady' | ForEach-Object {
        if ($_.Value -is [switch] -or $_.Value -is [bool]) {
            if ($_.Value) { "-$($_.Key)" } else { "-$($_.Key):`$false" }
        } else { "-$($_.Key) $($_.Value)" }
    }
) -join ' ')
if (-not $Script:InvokedWith) { $Script:InvokedWith = '(no parameters)' }

$setupEnvironment = @{ NonInteractive = $env:YURUNA_NONINTERACTIVE; SudoPrimed = $env:YURUNA_SUDO_PRIMED }
$RepoRoot = Split-Path -Parent $PSScriptRoot
$TestRoot = Join-Path $RepoRoot 'test'
# The original Windows prompt owns its working directory. A distinct child
# exit code tells it to present the runner handoff in that prompt.
$Script:RunnerReadyExitCode = 3
$ConfigPath = Get-YurunaConfigPath -Id test-config -RepoRoot $RepoRoot

# The project repo a setup run points test.config.yml at. Not asked: every run
# that does not say otherwise should land on the same known-good project, so a
# fresh machine is testable without the operator knowing the URL. Change this
# one line to retarget every future run; an answer file's setup.projectUrl still
# wins per-run, and '' there keeps whatever test.config.yml already has.
$DefaultProjectUrl = 'https://github.com/alissonsol/yuruna-project'

function Import-SetupModule {
<#
.SYNOPSIS
    Import one of the repo's modules with the engine's load narration silenced.
.DESCRIPTION
    At -logLevel Verbose or Debug the engine prints an "Exporting function" line
    per exported name, and a module that imports others prints theirs as well.
    That is several hundred lines across the modules a setup run loads, and it
    buries the output the operator raised the level to see.

    -Verbose:$false on the call cannot suppress the NESTED imports -- those read
    $global:VerbosePreference, not this cmdlet's bound parameters -- so the
    preference itself is dropped for the duration and put back afterwards.
#>
    param([Parameter(Mandatory)][string]$Name)
    $prior = $global:VerbosePreference
    try {
        $global:VerbosePreference = 'SilentlyContinue'
        Import-Module $Name -Force -DisableNameChecking -Verbose:$false
    } finally {
        $global:VerbosePreference = $prior
    }
}

# --- REGION: Log level from environment
# The cascade every yuruna entry point shares -- command line beats test.config.yml
# beats 'Information'. See https://yuruna.link/42162449-0001. Resolved before anything is written:
# Resolve-LogLevel publishes $env:YURUNA_LOG_LEVEL, the ONLY channel that reaches the
# children.
# See https://yuruna.link/4213a0b3-019d
Import-SetupModule (Join-Path $TestRoot 'modules/Test.LogLevel.psm1')
# test.config.yml read line-wise rather than through Test.Config: this runs
# before the preflight that proves powershell-yaml is installed, and on a fresh
# machine before the step that CREATES the file. Anchored at column 0 so it is
# the top-level key, not some section's own logLevel.
$configLogLevel = ''
if (Test-Path -LiteralPath $ConfigPath) {
    $configText = (Get-YurunaConfigDocument -Id test-config -Path $ConfigPath -RepoRoot $RepoRoot -SkipParse).Text
    foreach ($line in ($configText.TrimStart([char]0xFEFF) -split '\r?\n')) {
        if ($line -match '^logLevel\s*:\s*([A-Za-z]+)') { $configLogLevel = $Matches[1]; break }
    }
}
$LogLevelSource = if ($logLevel) { 'command line' }
                  elseif ($configLogLevel) { 'test.config.yml' }
                  else { 'default -- not set anywhere' }
$EffectiveLogLevel = Test.LogLevel\Resolve-LogLevel -CmdLineLevel $logLevel -ConfigLevel $configLogLevel
# Resolve-LogLevel writes the $global:* preferences. This script assigns its own
# $InformationPreference above, and a script-scoped assignment shadows the global
# for the whole file -- so without taking the resolved value back, -logLevel
# Error and -logLevel Warning would quiet every child and none of these lines.
$InformationPreference = $global:InformationPreference

# --- REGION: Run log
# Every question, answer and message also lands in the setup run log under
# test/status/log, and a failing child's transcript tail is folded in: the record has to
# outlive the scrollback.
# See https://yuruna.link/4213a0b3-019e
$Script:LogFile     = ''
$Script:ChildLogRoot = ''
$Script:ChildLogSeq  = 0

function Write-SetupLogLine {
<#
.SYNOPSIS
    Append one timestamped record to the run log. A no-op when there is no log.
#>
    param(
        [Parameter(Mandatory)][string]$Level,
        [string]$Message = ''
    )
    if (-not $Script:LogFile) { return }
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $lines = @(foreach ($line in ($Message -split "`r?`n")) { ('{0} {1,-6} {2}' -f $stamp, $Level, $line).TrimEnd() })
    try {
        # -WhatIf:$false twice over: Add-Content supports ShouldProcess, and a
        # preview run still keeps a log -- without it the preview would narrate
        # "What if: Add Content" for every line and record none of them.
        Add-Content -LiteralPath $Script:LogFile -Value $lines -Encoding utf8 -WhatIf:$false
    } catch {
        # The log is a record of the run, never a reason to end one. Say so once,
        # then continue console-only rather than failing on every later line.
        $Script:LogFile = ''
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_69bcdce303eb8a3d' -Arguments @{ message = "$($_.Exception.Message)" })
    }
}

function Write-SetupMessage {
    param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '')
    Write-Information $Message
    Write-SetupLogLine -Level 'INFO' -Message $Message
}

function Write-SetupWarning {
    param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '')
    Write-Warning $Message
    Write-SetupLogLine -Level 'WARN' -Message $Message
}

function Write-SetupSudoNotice {
<#
.SYNOPSIS
    Show the lines that announce a sudo password prompt in yellow, and log them.
.DESCRIPTION
    Every password ask in the run is yellow, so an operator scanning the screen
    can tell the question that waits on them from the narration around it.
#>
    param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '')
    Write-YurunaSudoNotice -Line @($Message)
    Write-SetupLogLine -Level 'INFO' -Message $Message
}

function Write-SetupVerbose {
    param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '')
    Write-Verbose $Message
    Write-SetupLogLine -Level 'NOTE' -Message $Message
}

function Write-SetupDetail {
<#
.SYNOPSIS
    Record something in the run log without putting it on the operator's screen.
.DESCRIPTION
    The console carries one line per step and nothing else, so that a twenty-
    minute run reads as a list of outcomes rather than a wall of narration. That
    detail still has to exist somewhere, and the log is where -- a failure is
    diagnosed from the log, not from a scrollback that is long gone by the time
    anyone asks.

    At -logLevel Verbose or Debug the same text also reaches the screen, because
    an operator who raised the level is asking for exactly this.
#>
    param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '', [string]$Level = 'INFO')
    Write-Verbose $Message
    Write-SetupLogLine -Level $Level -Message $Message
}

function Write-SetupError {
<#
.SYNOPSIS
    Report a fatal condition to the console and the log. Does not itself end the
    run -- every call site follows it with Exit-Setup.
.DESCRIPTION
    -ErrorAction Continue, deliberately. $ErrorActionPreference is 'Stop' here,
    which makes a plain Write-Error terminating: the closing report and the exit
    code that follow it would never run, and the log would end on the failure
    with no record of what the run had managed first.
#>
    param([Parameter(Position = 0, Mandatory)][string]$Message)
    Write-SetupLogLine -Level 'FAIL' -Message $Message
    Write-Error $Message -ErrorAction Continue
}

function Get-RepoRevisionLabel {
<#
.SYNOPSIS
    The tree this run came from: the VERSION string plus the short commit and
    whether the working tree was modified. '(unknown)' when it cannot be read.
.DESCRIPTION
    A log is read against a tree, and a tree moves. Without a revision the reader
    compares a run against whatever HEAD happens to be when they open it, and
    draws conclusions about code that did not run.

    Every part is best-effort: git may be absent, the repo may be an export
    rather than a clone, and neither is a reason to fail a setup.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $version = ''
    try {
        $versionFile = Join-Path $RepoRoot 'VERSION'
        if (Test-Path -LiteralPath $versionFile) {
            $version = ((Get-Content -LiteralPath $versionFile -TotalCount 1) -as [string]).Trim()
        }
    } catch { $version = '' }
    $commit = ''
    try {
        if (Get-Command git -ErrorAction SilentlyContinue) {
            # Collected with @() and never piped into Select-Object: stopping the
            # upstream pipeline early leaves $LASTEXITCODE unset, and an unset
            # exit code here reads as "git failed" and drops the revision.
            $sha = @(& git -C $RepoRoot rev-parse --short HEAD 2>$null)
            if ($LASTEXITCODE -eq 0 -and $sha.Count -gt 0) {
                $dirty = @(& git -C $RepoRoot status --porcelain 2>$null)
                $commit = "$("$($sha[0])".Trim())$(if ($dirty.Count -gt 0) { '+dirty' } else { '' })"
            }
        }
    } catch { $commit = '' }
    $parts = @($version, $commit) | Where-Object { $_ }
    if ($parts.Count -eq 0) { return '(unknown)' }
    return ($parts -join ' ')
}

function Initialize-SetupLog {
<#
.SYNOPSIS
    Open the run log and write its header. Appends when the file already exists.
.PARAMETER Path
    An existing log to continue writing to. This is how the Windows elevated
    relaunch keeps ONE file for the whole run: the unelevated parent opens the
    log, then hands the path down. Empty means "start a new one".
.DESCRIPTION
    Minute precision in the generated name, matching the timestamps elsewhere
    under status/log. Two runs started inside the same minute share a file and
    each writes its own header, which reads better than two half-records under
    names that differ by a second.
#>
    param([string]$Path = '')
    $target = $Path
    if (-not $target) {
        $target = Join-Path (Join-Path $TestRoot 'status/log') ('setup.{0}.log' -f (Get-Date).ToString('yyyy.MM.dd.HH.mm', [System.Globalization.CultureInfo]::InvariantCulture))
    }
    try {
        $parent = Split-Path -Parent $target
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent -WhatIf:$false | Out-Null
        }
        $elevated = ''
        if ($IsWindows) {
            $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
            $elevated = if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { ' (elevated)' } else { ' (not elevated)' }
        }
        $header = @(
            ''
            '=================== yuruna setup run ==================='
            ('started     : {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss K', [System.Globalization.CultureInfo]::InvariantCulture))
            ('script      : {0}' -f $PSCommandPath)
            ('repo        : {0}' -f $RepoRoot)
            ('revision    : {0}' -f (Get-RepoRevisionLabel))
            ('invoked     : {0}' -f $Script:InvokedWith)
            ('answer file : {0}' -f $(if ($AnswerFile) { $AnswerFile } else { '(none -- interactive run)' }))
            ('log level   : {0} ({1})' -f $EffectiveLogLevel, $LogLevelSource)
            ('user        : {0}{1}' -f [Environment]::UserName, $elevated)
            ('machine     : {0}' -f [Environment]::MachineName)
            ('pwsh        : {0} on {1}' -f $PSVersionTable.PSVersion, [Environment]::OSVersion.VersionString)
            $(if ($WhatIfPreference) { 'mode        : -WhatIf preview -- nothing will be changed' })
            '========'
        ) | Where-Object { $null -ne $_ }
        Add-Content -LiteralPath $target -Value $header -Encoding utf8 -WhatIf:$false
        $Script:LogFile = $target
        # Child transcripts sit beside the run log under a name derived from it,
        # so a run's own output and the output of everything it started are found
        # together and age out together.
        $Script:ChildLogRoot = Join-Path (Split-Path -Parent $target) `
            (((Split-Path -Leaf $target) -replace '\.log$', '') + '.children')
    } catch {
        $Script:LogFile = ''
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_8fbc9fb190730004' -Arguments @{ target = "$target"; message = "$($_.Exception.Message)" })
    }
}

function Get-ChildTranscriptDirectory {
<#
.SYNOPSIS
    A fresh directory for one child invocation's transcripts. '' when this run
    has no log to hang it off, or when the directory cannot be created.
.DESCRIPTION
    Per invocation, not per script: the service VMs are stopped and started
    several times in a run, and a shared directory would leave the reader
    guessing which attempt a transcript came from. The sequence prefix keeps
    them in run order for anyone reading the folder directly.
#>
    param([Parameter(Mandatory)][string]$Leaf)
    if (-not $Script:ChildLogRoot) { return '' }
    $Script:ChildLogSeq++
    $safe = ($Leaf -replace '\.ps1$', '') -replace '[^A-Za-z0-9._-]', '_'
    $dir = Join-Path $Script:ChildLogRoot ('{0:d2}-{1}' -f $Script:ChildLogSeq, $safe)
    try {
        New-Item -ItemType Directory -Force -Path $dir -WhatIf:$false | Out-Null
        return $dir
    } catch {
        Write-SetupVerbose "child transcript directory could not be created at ${dir}: $($_.Exception.Message)"
        return ''
    }
}

# Terminal control sequences a child can emit even when nothing is watching: OSC, CSI
# and the two-character form. ORDER MATTERS: CSI's introducer class also contains ']',
# so a CSI pass run first eats the head of an OSC string.
# See https://yuruna.link/4213a0b3-019f
$Script:AnsiPattern = @(
    "`e\][^`a`e]*(`a|`e\\)"
    "`e[@-_][0-?]*[ -/]*[@-~]"
    "`e[ -/]+[0-~]"
)

function ConvertTo-PlainLogText {
<#
.SYNOPSIS
    One captured line with its terminal control sequences removed.
.DESCRIPTION
    Shared by the child-sink reader and by any caller that hands us text a child
    already turned into an object -- a child spawned by a module never sees the
    NO_COLOR this script sets on the processes it starts itself, so its output
    arrives colored no matter what this process asked for.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $clean = $Text
    foreach ($pattern in $Script:AnsiPattern) { $clean = $clean -replace $pattern, '' }
    return $clean
}

function Get-ChildLogLine {
<#
.SYNOPSIS
    One child sink read for the run log: control sequences removed, transcript
    scaffolding removed, runs of blank lines squeezed. Returns @{ Lines; Total }.
.DESCRIPTION
    Blank lines are kept. The children write structured, human-facing narration
    whose readability is entirely in its paragraph breaks, and dropping every
    empty line flattens a fifty-line explanation into one wall. Only RUNS of them
    are squeezed, which is what the transcript header's padding actually is.

    Total is reported alongside the kept count so a reader can see that filtering
    happened at all -- a count that only ever describes what survived cannot be
    told apart from a sink that was short to begin with.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)
    $banner = '^\*{5,}$|^PowerShell transcript (start|end)$|^(Start|End) time: \d+$'
    $raw = @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)
    $kept = [System.Collections.Generic.List[string]]::new()
    $lastBlank = $true
    foreach ($line in $raw) {
        $clean = ConvertTo-PlainLogText -Text ([string]$line)
        if ($clean -match $banner) { continue }
        if ([string]::IsNullOrWhiteSpace($clean)) {
            if ($lastBlank) { continue }
            $lastBlank = $true
            $kept.Add('')
            continue
        }
        $lastBlank = $false
        $kept.Add($clean)
    }
    while ($kept.Count -gt 0 -and [string]::IsNullOrWhiteSpace($kept[$kept.Count - 1])) { $kept.RemoveAt($kept.Count - 1) }
    return @{ Lines = $kept.ToArray(); Total = $raw.Count }
}

function Write-ChildOutputToLog {
<#
.SYNOPSIS
    Fold everything a child wrote into the run log. Log only -- never the console.
.DESCRIPTION
    Runs on every child, not only on failures: the console carries none of a
    child's output, so this log is the only record of it -- and outliving the
    terminal is the whole reason the log exists.

    Nothing here reaches the console: a step is one line, and a successful
    fifteen-minute VM build has several hundred lines of narration that belong in
    a file, not in front of someone waiting for the next step.

    Two KINDS of sink, folded separately and labeled for what each one is. The
    transcripts are written by the child and every pwsh it starts, and carry
    every PowerShell stream. The pipe capture is what this process read off the
    child's stdout and stderr, and is the only sink that carries a NATIVE
    command's stderr. They overlap heavily and neither is a superset, so the
    reader is told which is which rather than left to guess from a filename.
.PARAMETER PipeLog
    The parent's own capture. Deliberately NOT inside $Directory: the transcript
    fold below globs '*.log' out of that directory, so a capture kept there is
    folded a second time, under a banner naming it a transcript.
#>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Directory,
        [Parameter(Mandatory)][string]$Leaf,
        [AllowEmptyString()][string]$PipeLog = ''
    )
    if ($Directory -and (Test-Path -LiteralPath $Directory)) {
        $files = @(Get-ChildItem -LiteralPath $Directory -Filter '*.log' -File -ErrorAction SilentlyContinue |
                   Sort-Object CreationTimeUtc, Name)
        foreach ($file in $files) {
            $read = Get-ChildLogLine -Path $file.FullName
            if ($read.Lines.Count -eq 0) { continue }
            Write-SetupLogLine -Level 'CHILD' -Message ("----- {0} : PowerShell transcript {1} ({2} of {3} line(s)) -----" -f
                $Leaf, $file.Name, $read.Lines.Count, $read.Total)
            foreach ($line in $read.Lines) { Write-SetupLogLine -Level 'CHILD' -Message "  $line" }
        }
    }
    if ($PipeLog -and (Test-Path -LiteralPath $PipeLog)) {
        $read = Get-ChildLogLine -Path $PipeLog
        if ($read.Lines.Count -eq 0) { return }
        Write-SetupLogLine -Level 'CHILD' -Message ("----- {0} : stdout + stderr as this process read them ({1} of {2} line(s)) -----" -f
            $Leaf, $read.Lines.Count, $read.Total)
        foreach ($line in $read.Lines) { Write-SetupLogLine -Level 'CHILD' -Message "  $line" }
    }
}

function Exit-Setup {
<#
.SYNOPSIS
    End the run, recording the exit code as the log's last line.
.DESCRIPTION
    Every exit goes through here. A log whose final line is whatever happened to
    print last cannot be told apart from a log cut short by a kill or a reboot.
#>
    param([int]$Code = 0)
    # Before the exit line, so an interrupted-looking log still shows the helper
    # was cleaned up. A refresher left running would keep a root authorization
    # alive for as long as this shell does, which is not something to leave
    # behind on an operator's machine.
    Stop-SudoKeepAlive
    Write-SetupLogLine -Level 'END' -Message "setup.ps1 exiting $Code"
    exit $Code
}

function Add-SetupDecision {
<#
.SYNOPSIS
    Record one resolved answer and where it came from.
.DESCRIPTION
    The source matters as much as the value. "storage.kind = local" says what the
    run did; "(answer file)" versus "(default -- not asked)" says whether anyone
    chose it, which is the question asked of a log after a machine turns out to
    be set up differently than expected.
#>
    param(
        [Parameter(Mandatory)][string]$Name,
        $Value,
        [Parameter(Mandatory)][string]$Source
    )
    $text = if ($Value -is [bool]) { $Value.ToString().ToLowerInvariant() }
            elseif ($null -eq $Value -or "$Value" -eq '') { "''" }
            else { "$Value" }
    Write-SetupLogLine -Level 'ANSWER' -Message ('{0} = {1}  ({2})' -f $Name, $text, $Source)
}

Initialize-SetupLog -Path $LogPath

# --- REGION: https://yuruna.link/429fb30b-0004
# Every step lands in one of five buckets (Done/Skipped/Warned/Blocked/Failed)
# and the closing report prints all five; the linked section explains why each
# bucket exists and why none can be folded into another.
$Script:Done    = [System.Collections.Generic.List[string]]::new()
$Script:Skipped = [System.Collections.Generic.List[string]]::new()
$Script:Warned  = [System.Collections.Generic.List[string]]::new()
$Script:Blocked = [System.Collections.Generic.List[string]]::new()
$Script:Failed  = [System.Collections.Generic.List[string]]::new()
$Script:Plan    = [System.Collections.Generic.List[string]]::new()
$Script:StepNo  = 0

# What later steps are allowed to assume. THREE-valued ('ok'/'declined'/
# 'failed') -- a boolean collapses the two absence kinds; rationale in the
# REGION link above.
$Script:Facts = @{}

# The pool/stash mounts this machine holds against a server that is not itself,
# settled once at the storage region and read by the step that ends them. Empty
# is the ordinary answer -- a machine that mounts nothing, and one whose mounts
# its own SMB server answers, both land here.
$Script:StorageTakeover = @()

# The hosts-file name for the Yuruna hosts dashboard on a standalone machine.
# Written once here because the step that publishes it and the closing line that
# tells the operator what to type must name the same host -- a URL printed under
# a name nothing resolves is worse than printing the address.
$Script:DashboardAliasName = 'yuruna-dash'

function Add-PlannedStep {
    param([Parameter(Mandatory)][string]$Description)
    $Script:StepNo++
    $Script:Plan.Add(("{0,2}. {1}" -f $Script:StepNo, $Description))
}

function Add-SkippedStep {
<#
.SYNOPSIS
    Record something this run deliberately did not do.
.DESCRIPTION
    Logged where it is decided, not only in the closing report: "the stash
    service was skipped" answers a different question depending on whether it
    came before or after the storage step failed.
.PARAMETER Quiet
    The caller has already printed its own line; only log.
#>
    param(
        [Parameter(Mandatory)][string]$Description,
        [switch]$Quiet
    )
    $Script:Skipped.Add($Description)
    if (-not $Quiet) { Write-Information "  [skip] $Description" }
    Write-SetupLogLine -Level 'SKIP' -Message $Description
}

function Add-WarnedStep {
<#
.SYNOPSIS
    Record a step that did its work and left something unmet.
.DESCRIPTION
    The step is not in the Failed list, so the exit code stays 0 and the closing
    advice does not tell the operator to re-run: re-running changes nothing about
    a condition only they can clear. It is not in Done either, because Done is
    read as "this part of the machine is ready".
#>
    param([Parameter(Mandatory)][string]$Description)
    $Script:Warned.Add($Description)
    Write-SetupLogLine -Level 'WARN' -Message $Description
}

# What the step currently running found it could not reach. Emptied by
# Invoke-SetupStep before each Action and read on its way out, so it can never
# describe the step after it.
$Script:StepUnmet = [System.Collections.Generic.List[string]]::new()

function Add-UnmetCondition {
<#
.SYNOPSIS
    From inside a step's Action: the work was done, and something is still unmet.
.DESCRIPTION
    Turns the step's outcome from PASS into WARN. Not a throw, because the step
    did what it was asked and re-running it changes nothing about a condition only
    the operator can clear; not silence, because the machine is not in the state
    the step's name claims it is.
#>
    param([Parameter(Mandatory)][string]$Reason)
    $Script:StepUnmet.Add($Reason)
}

function Add-BlockedStep {
<#
.SYNOPSIS
    Record a step that could not run because something it needs did not succeed.
.DESCRIPTION
    Logged where it is decided, like a skip, and kept in its own list so the
    closing report can say "this did not run because that failed" instead of
    listing it beside work the operator declined.
#>
    param([Parameter(Mandatory)][string]$Description)
    $Script:Blocked.Add($Description)
    Write-SetupLogLine -Level 'BLOCK' -Message $Description
}

function Write-StepOutcome {
<#
.SYNOPSIS
    The one line a step is allowed to put on the operator's screen.
.DESCRIPTION
    A run is a list of outcomes. Everything else -- what a step is about to do,
    what its child scripts narrated on the way, which sub-decision it took --
    goes to the log, to be read after the fact by someone with a reason to. On
    screen that detail buries the result it is supposed to explain: the one line
    that says whether the machine is set up reads no differently from the several
    hundred that do not.

    A FAIL carries its reason inline, trimmed to one line, because a failure the
    operator has to open a file to understand is a failure they will re-run
    blindly instead.
#>
    param(
        [Parameter(Mandatory)][ValidateSet('PASS', 'SKIP', 'WARN', 'BLOCK', 'FAIL')][string]$Outcome,
        [Parameter(Mandatory)][string]$Name,
        [string]$Detail = '',
        [TimeSpan]$Elapsed = [TimeSpan]::Zero
    )
    $suffix = ''
    if ($Detail) {
        # One line: a multi-line exception message would reintroduce exactly the
        # wall of text this display exists to remove. The whole message is in the
        # log, and on a FAIL the child's full output is there with it.
        $flat = ((($Detail -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1) -as [string]).Trim()
        if ($flat.Length -gt 140) { $flat = $flat.Substring(0, 137) + '...' }
        $suffix = " -- $flat"
    }
    # Elapsed is shown only where it is worth knowing: a step under five seconds is noise, and
    # the VM builds are what an operator waits on. Use .Minutes and [Math]::Floor, never [int]
    # on a Total: [int] rounds, so a 1m58s step would render as "2m58s".
    if ($Elapsed.TotalSeconds -ge 5) {
        $suffix += ' ({0})' -f $(if ($Elapsed.TotalMinutes -ge 1) { '{0}m{1:00}s' -f [int][Math]::Floor($Elapsed.TotalMinutes), $Elapsed.Seconds } else { '{0}s' -f [int][Math]::Floor($Elapsed.TotalSeconds) })
    }
    $line = '  - [{0}]: {1}{2}' -f $Outcome, $Name, $suffix
    # Write-Information, not Write-Host: it honors the -logLevel cascade, so
    # -logLevel Error still silences the per-step feed for a scripted caller.
    Write-Information $line
    Write-SetupLogLine -Level $Outcome -Message "$Name$suffix"
}

function Test-StepPrerequisite {
<#
.SYNOPSIS
    Report on a step's declared prerequisites and record the outcome. $true when
    every one of them holds and the step may run.
.DESCRIPTION
    The two ways a prerequisite can be absent are different facts and get
    different outcomes. NOT REQUESTED is a decision the operator made -- it is a
    SKIP, filed beside the other things this run deliberately did not do. NOT
    SUCCEEDED is a cascade -- it is a BLOCK, filed on its own, so a report can
    never present the consequence of a failure as a choice.
.PARAMETER DeclinedOnly
    Consider only the decided half. A declined fact comes from the answer set and
    is therefore knowable in a preview, where nothing has run and no fact has been
    ESTABLISHED -- so a preview can honestly leave those steps out of the plan
    while still listing everything a real run might attempt.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Requires,
        [switch]$DeclinedOnly
    )
    foreach ($fact in $Requires) {
        $state = [string]$Script:Facts[$fact]
        if ($state -eq 'ok') { continue }
        if ($state -eq 'declined') {
            Write-StepOutcome -Outcome 'SKIP' -Name $Name -Detail "'$fact' was not requested"
            Add-SkippedStep -Description "$Name -- '$fact' was not requested" -Quiet
            return $false
        }
        if ($DeclinedOnly) { continue }
        Write-StepOutcome -Outcome 'BLOCK' -Name $Name -Detail "'$fact' did not succeed"
        Add-BlockedStep -Description "$Name -- '$fact' did not succeed"
        return $false
    }
    return $true
}

function Invoke-SetupStep {
<#
.SYNOPSIS
    Run one setup step, recording its outcome. Under -WhatIf, records the step in
    the plan and runs nothing.
.PARAMETER AlreadyDone
    A predicate that returns $true when the step's work is already true on this
    machine. This is what makes re-running safe.
.PARAMETER Critical
    A failure here stops the run. Non-critical steps report and continue, so one
    optional piece failing does not cost the operator everything after it.
.PARAMETER Requires
    Facts this step needs before it may run. Declared here rather than re-derived
    at each call site from a hand-kept boolean: a dependency nothing records is
    carried only by the author's memory, and the site that misses one is
    indistinguishable on review from the sites that did not.
.PARAMETER Provides
    The fact this step establishes when it succeeds. Recorded on BOTH successful
    returns -- the already-done branch as well as the one that did work -- because
    a machine whose storage is already stood up is precisely the re-run that the
    already-done predicate exists for, and blocking everything downstream of it
    would turn the cheap repair run into a total cascade.
.NOTES
    An Action that calls Add-UnmetCondition settles as WARN rather than PASS: the
    work was done and something the step cannot reach is still unmet. It returns
    $true, because the step did not fail and nothing downstream of it should be
    blocked.
#>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [scriptblock]$AlreadyDone,
        [string[]]$Requires = @(),
        [string]$Provides = '',
        [switch]$Critical
    )
    # A step whose prerequisite was DECLINED is not part of this run at all, so it
    # does not belong in the plan either -- and that is decidable before anything
    # has run, which is why this half comes first.
    if ($Requires.Count -gt 0 -and -not (Test-StepPrerequisite -Name $Name -Requires $Requires -DeclinedOnly)) { return $false }
    Add-PlannedStep -Description $Name
    # The other half AFTER the -WhatIf return, never before it: no step reaches
    # its success path under a preview, so no fact is ever ESTABLISHED, and a
    # check ahead of this line would BLOCK every dependent step while the plan
    # still lists them.
    if ($WhatIfPreference) { return $true }
    if ($Requires.Count -gt 0 -and -not (Test-StepPrerequisite -Name $Name -Requires $Requires)) { return $false }

    if ($AlreadyDone) {
        $done = $false
        try { $done = [bool](& $AlreadyDone) } catch { $done = $false }
        if ($done) {
            Write-StepOutcome -Outcome 'SKIP' -Name $Name -Detail 'already done'
            Add-SkippedStep -Description "$Name (already done)" -Quiet
            if ($Provides) { $Script:Facts[$Provides] = 'ok' }
            return $true
        }
    }

    # The step's START goes to the log only. On screen a step announces itself
    # by its RESULT, once, when there is something true to say about it --
    # otherwise every step would occupy two lines and the outcome would be the
    # one further from the eye.
    Write-SetupLogLine -Level 'STEP' -Message $Name
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $Script:StepUnmet.Clear()
    try {
        # 6>&1 files the action's INFORMATION stream into the log instead of the screen,
        # so a module's Write-Information cannot land inside the outcome list. Warnings
        # and errors are deliberately NOT diverted.
        # See https://yuruna.link/4213a0b3-01a0
        & $Action 6>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.InformationRecord]) {
                Write-SetupLogLine -Level 'INFO' -Message "  $($_.MessageData)"
            } else {
                # A step action that returns a value: keep it out of the console
                # for the same reason, but record it so nothing vanishes silently.
                Write-SetupLogLine -Level 'INFO' -Message "  $_"
            }
        }
        $sw.Stop()
        $unmet = ($Script:StepUnmet -join '; ')
        $Script:StepUnmet.Clear()
        # The fact is still established either way: the step ran and did its work.
        # What is unmet is a condition it cannot reach, not the thing it provides.
        if ($Provides) { $Script:Facts[$Provides] = 'ok' }
        if ($unmet) {
            Add-WarnedStep -Description "$Name -- $unmet"
            Write-StepOutcome -Outcome 'WARN' -Name $Name -Detail $unmet -Elapsed $sw.Elapsed
            return $true
        }
        $Script:Done.Add($Name)
        Write-SetupLogLine -Level 'DONE' -Message $Name
        Write-StepOutcome -Outcome 'PASS' -Name $Name -Elapsed $sw.Elapsed
        return $true
    } catch {
        $sw.Stop()
        $Script:StepUnmet.Clear()
        $message = $_.Exception.Message
        if ($Provides) { $Script:Facts[$Provides] = 'failed' }
        $Script:Failed.Add("$Name -- $message")
        Write-StepOutcome -Outcome 'FAIL' -Name $Name -Detail $message -Elapsed $sw.Elapsed
        if ($Critical) {
            # Report BEFORE the error: this is the last thing the run will do, and
            # the list of what did succeed is what the next attempt starts from.
            Write-SetupReport
            Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_3a0c224edeb697d8' -Arguments @{ name = "$Name"; message = "$message" })
            Exit-Setup 1
        }
        return $false
    }
}

function Get-FreeSpaceGb {
<#
.SYNOPSIS
    Free space in GB on the selected mount, or null if it cannot be read.
#>
    param([Parameter(Mandatory)][string]$MountPoint)
    try {
        $drive = [System.IO.DriveInfo]::new($MountPoint)
        if ($drive.IsReady) { return $drive.AvailableFreeSpace / 1GB }
    } catch {
        Write-SetupVerbose "disk headroom check: $($_.Exception.Message)"
    }
    return $null
}

function Get-SetupBaseImagePath {
<#
.SYNOPSIS
    Resolve the final base image paths for the guests this host will use.
#>
    param([switch]$IncludeServices, [switch]$IncludeTestGuests)

    if ($IncludeTestGuests) {
        try {
            Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
            $configSource = if (Test-Path -LiteralPath $ConfigPath) { $ConfigPath } else { Get-YurunaConfigPath -Id test-config -RepoRoot $RepoRoot -Template }
            $config = Get-YurunaConfigContent -Id test-config -Path $configSource
            if ($config.guestSequence) {
                Import-SetupModule (Join-Path $TestRoot 'modules/Test.HostBootstrap.psm1')
                [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostType $HostType)
                foreach ($guest in (Get-GuestList -Config $config | Select-Object -Unique)) { Get-ImagePath -GuestKey $guest }
            }
        } catch { Write-SetupVerbose "test guest image paths: $($_.Exception.Message)" }
    }
    if ($IncludeServices) {
        try {
            Import-SetupModule (Join-Path $RepoRoot 'host/modules/Yuruna.Image.psm1')
            # All service VMs use one shared base image.
            (Get-UbuntuExtensionImageInfo -HostType $HostFolderName).BaseImageFile
        } catch { Write-SetupVerbose "service guest image path: $($_.Exception.Message)" }
    }
}

function Get-SetupCachedImageSize {
<#
.SYNOPSIS
    Count allocated bytes in reusable base images on the measured volume.
#>
    param([string[]]$ImagePath, [Parameter(Mandatory)][string]$MountPoint)

    $comparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
    $seen = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $total = 0L
    foreach ($path in $ImagePath) {
        if (-not $path) { continue }
        try {
            $canonical = Resolve-YurunaCanonicalPath -Path $path
            if (-not $canonical.Resolved -or -not $seen.Add($canonical.Path)) { continue }
            $file = Get-Item -LiteralPath $canonical.Path -Force -ErrorAction SilentlyContinue
            if ($file -isnot [System.IO.FileInfo] -or $file.Length -le 0) { continue }
            $volume = Get-YurunaPathDriveInfo -Path $canonical.Path
            if (-not $volume.Resolved -or -not $comparer.Equals($volume.MountPoint, $MountPoint)) { continue }

            # Base image files can themselves be sparse. Credit physical bytes
            # and count Unix hard links only once.
            if ($IsWindows) {
                if ($file.Attributes -band ([IO.FileAttributes]::SparseFile -bor [IO.FileAttributes]::Compressed)) { continue }
                $total += $file.Length
            } else {
                $stat = $file.UnixStat
                if ($null -ne $stat -and $seen.Add("$($stat.DeviceId):$($stat.Inode)")) {
                    $total += [Math]::Min($file.Length, [long]$stat.NumberOfBlocks * 512)
                }
            }
        } catch { Write-SetupVerbose "cached base image '$path': $($_.Exception.Message)" }
    }
    return $total
}

function Write-SetupDiskHeadroom {
<#
.SYNOPSIS
    Compare available space with the fresh-image estimate after crediting cached images.
#>
    param([Parameter(Mandatory)][string]$Path, [switch]$IncludeServices, [switch]$IncludeTestGuests)

    $volume = Get-YurunaPathDriveInfo -Path $Path
    $freeGb = if ($volume.Resolved) { Get-FreeSpaceGb -MountPoint $volume.MountPoint }
    if ($null -eq $freeGb) {
        Write-SetupVerbose "disk headroom check: free space for '$Path' could not be measured."
        return
    }
    $freshImageEstimateGb = 40
    if ($freeGb -ge $freshImageEstimateGb) { return }

    $paths = @(Get-SetupBaseImagePath -IncludeServices:$IncludeServices -IncludeTestGuests:$IncludeTestGuests)
    $cachedGb = (Get-SetupCachedImageSize -ImagePath $paths -MountPoint $volume.MountPoint) / 1GB
    $remainingGb = [Math]::Max(0, $freshImageEstimateGb - $cachedGb)
    if ($cachedGb -gt 0) {
        Write-SetupDetail ('Disk headroom on {0}: {1:0.0} GB free, {2:0.0} GB estimated still needed after counting {3:0.0} GB of cached VM images.' -f `
            $volume.MountPoint, $freeGb, $remainingGb, $cachedGb)
    }
    if ($freeGb -ge $remainingGb) { return }
    if ($cachedGb -gt 0) {
        Write-SetupWarning ('Only {0:0.0} GB free on the volume holding {1}. VM images need roughly {2:0.0} GB more after counting {3:0.0} GB cached. Continuing.' -f `
            $freeGb, $Path, $remainingGb, $cachedGb)
    } else {
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_d4ecc627a9a631cd' -Arguments @{ freeGb = "$([Math]::Round($freeGb, 1))"; home = $Path })
    }
}

function Get-DownloadAgentServiceEnabledValue {
<#
.SYNOPSIS
    downloadAgentService.enabled as test.config.yml states it: $true, $false,
    or $null when the file or the key says nothing.
.DESCRIPTION
    Asked in two places -- by the headroom report, which has to know whether the
    agent's VM is part of this run's memory bill, and by the bring-up itself --
    so one reading answers both. Two readings would be two chances to disagree
    about which services a run starts, and the report exists precisely to be
    believed about that.

    Unstated is returned as $null, NOT coerced to an answer here: the default
    depends on the mode (a lab runs the agent, a standalone host keeps the
    memory for its test guests), and only the callers know which mode this run
    is. An unreadable file also reads as unstated -- a parse error must not
    flip an operator's intent either way.

    A hand-edited value can arrive as a string, and [bool]'false' is $true -- the
    one coercion that would turn an operator's opt-out into an opt-in.
#>
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
        $value = Get-TestConfigValue -Config (Get-YurunaConfigContent -Id test-config -Path $Path -NoCache) -Path 'downloadAgentService.enabled'
        if ($value -is [bool]) { return $value }
        if ($null -ne $value) { return (-not ("$value".Trim() -match '^(?i:false|0|no|off)$')) }
    } catch { Write-SetupVerbose "downloadAgentService.enabled read: $($_.Exception.Message)" }
    return $null
}

function Write-SetupMemoryHeadroom {
<#
.SYNOPSIS
    Report what this run's service VMs will commit against what the host has.
.DESCRIPTION
    The same question the disk-headroom check asks, about the other resource a
    run spends up front. Every service guest is built at a size fixed in its
    per-host New-VM.ps1 and none of them balloon, so the sum is spent for as long
    as the services run -- and it is knowable here, before the first VM is built,
    rather than at the third one when the host is already thrashing.

    The sizes are READ from those builders (Get-ServiceVmMemoryMb) instead of
    being repeated here. A copy in the preflight would be a second statement of
    the same fact, and the failure mode of a second statement is that it goes on
    reporting the old number after the builder changes -- an arithmetic the
    operator is asked to trust, quietly describing a machine that no longer
    exists.

    A warning, not a stop. See Get-ServiceVmMemoryVerdict for why an
    over-commitment is not proof the run cannot succeed.
.PARAMETER StorageKind
    The resolved storage.kind: 'none' is what drops two of the four services.
.PARAMETER Lab
    This run is setting up a lab, which adds the pool-control service.
#>
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$StorageKind = '',
        [switch]$Lab
    )
    try {
        $keys = Select-SetupServiceVmKey -StorageKind $StorageKind -Lab:$Lab `
            -DownloadAgentEnabled (Get-DownloadAgentServiceEnabledValue -Path $ConfigPath)
        $planned = @(foreach ($key in $keys) {
            $mb = Get-ServiceVmMemoryMb -RepoRoot $RepoRoot -HostFolder $HostFolderName -Key $key
            # The cache VM is the one service whose size this run chooses rather
            # than inherits, so the profile it will be built from is what the
            # forecast has to read. Taking the builder's default here instead
            # would warn about memory the run is not going to spend, which is
            # the fastest way to teach an operator to ignore this warning.
            if ($key -eq 'caching-proxy') {
                $mb = (Get-CachingProxyMemoryProfile -Lab:$Lab).VmMemoryMb
            }
            [pscustomobject]@{ Name = $key; MemoryMb = $mb }
        })
        $verdict = Get-ServiceVmMemoryVerdict -Service $planned -HostMemoryMb (Get-HostPhysicalMemoryMb)
        switch ($verdict.Level) {
            'warn' {
                Write-SetupWarning $verdict.Message
                # Also as an unmet condition, so the step settles WARN and the
                # closing report carries it: the warning itself scrolls past
                # twenty minutes before the run ends, and this is the one finding
                # here that only the operator can act on.
                Add-UnmetCondition -Reason $verdict.Summary
            }
            'unknown' { Write-SetupVerbose $verdict.Message }
            default   { Write-SetupDetail $verdict.Message }
        }
    } catch {
        # A REPORT must never be what stops the run. This step is critical, so a
        # fault in the arithmetic would exit before the checks around it have told
        # the operator anything about the machine.
        Write-SetupVerbose "memory headroom check: $($_.Exception.Message)"
    }
}

$Script:SudoKeepAlivePid = 0
$Script:SetupElevationResult = $null
$Script:SetupElevationAsked = $false

function Initialize-SetupElevation {
<#
.SYNOPSIS
    Take the operator's sudo credential ONCE, while the terminal is still theirs,
    and publish the contract that forbids anything after this from asking again.
.DESCRIPTION
    Everything past this point runs with its output captured into the run log
    instead of on the terminal. A prompt raised under capture is INVISIBLE: the
    question lands in a file, stdin is still the keyboard, and the run waits
    forever on a keystroke nobody knows to press. That is strictly worse than a
    noisy console, so the credential is taken here and nowhere else.

    YURUNA_NONINTERACTIVE is the repo's existing contract for the second half.
    Initialize-SudoCache declines silently instead of running `sudo -v` when it
    is set, and Invoke-YurunaSudo adds -n, so a call that needs root after the
    timestamp has gone cold fails immediately with an attributable message
    rather than stalling on a hidden password prompt. YURUNA_SUDO_PRIMED is the
    companion fact -- it says a human really did authorize this run -- which
    lets a child tell "nobody authorized this" apart from "authorized, but the
    window closed".

    Windows is exempt: it has no sudo, and the run has already relaunched itself
    elevated (or refused) long before here.

    An unattended run never prompts. It probes with `sudo -n -v` instead and
    reports what it found; an answer file is consent to a setup, not a password.

    The first call decides and later calls return its answer without a word: a
    worker join calls it before its first probe that needs root, so the run's one
    ask is the explained one, and the call after the questions must not then
    report "already authorized" about a password typed a minute earlier.
.PARAMETER QuestionsFollow
    The run still has questions to ask after this, so the notice must not say
    they are done. The later call says it instead.
.OUTPUTS
    [bool] $true when root operations are expected to work unprompted.
#>
    param([string[]]$Reason = @(), [switch]$QuestionsFollow)
    if ($null -ne $Script:SetupElevationResult) {
        if (-not $QuestionsFollow -and $Script:SetupElevationAsked) {
            Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_6300fb1f8affd460')
        }
        return $Script:SetupElevationResult
    }
    $Script:SetupElevationResult = Initialize-SetupElevationOnce -Reason $Reason -QuestionsFollow:$QuestionsFollow
    return $Script:SetupElevationResult
}

function Initialize-SetupElevationOnce {
<#
.SYNOPSIS
    The decision Initialize-SetupElevation makes on its first call.
#>
    param([string[]]$Reason = @(), [switch]$QuestionsFollow)
    if ($IsWindows) { return $true }
    if (-not (Get-Command sudo -ErrorAction SilentlyContinue)) {
        # Loud, not Verbose: every root step in the run is going to fail, and a
        # note that reaches only the log is read after the run it would have
        # explained.
        Write-SetupWarning 'sudo is not on PATH. The run continues; every step that needs root will fail and name what it needed.'
        return $false
    }
    # Already warm (an outer run primed it, or the operator just used sudo): do
    # not spend a prompt on a credential we already hold.
    & sudo -n -v 2>$null
    if ($LASTEXITCODE -eq 0) {
        # Said out loud, not at Verbose. The operator is watching for a password
        # prompt; without a line here the run looks identical to one stalled on a
        # prompt they cannot see, and the difference is the whole question they
        # are asking of the screen at this moment.
        Write-SetupMessage 'sudo is already authorized on this terminal -- no password needed.'
        return $true
    }
    if ($Script:Unattended -or -not (Test-YurunaCanPrompt)) {
        Write-SetupWarning ('This run needs sudo and the timestamp is cold, but it cannot request a password on this terminal. ' +
                            'Steps needing root will fail with the command to run. Prime it first with "sudo -v" and re-run.')
        return $false
    }
    Write-SetupSudoNotice ''
    Write-SetupSudoNotice (Format-YurunaOperatorMessage -Key 'automation.operator_655a3cbad32833be')
    foreach ($r in $Reason) { Write-SetupSudoNotice "  * $r" }
    # Only what is enforced, and no more. Every child is started with its stdin
    # closed and -NonInteractive, so a question one of them tries to ask is an
    # error and never a wait -- that half is guaranteed by construction. A
    # promise covering the whole remainder of the run would not be: this script
    # itself may still say something, and a promise nothing enforces is the one
    # an operator stops believing.
    if (-not $QuestionsFollow) { Write-SetupSudoNotice (Format-YurunaOperatorMessage -Key 'automation.operator_6300fb1f8affd460') }
    # Named before it appears: sudo echoes nothing while the password is typed, so an
    # operator who does not know the prompt is coming reads it as a hung run. The line
    # deliberately does not name the terminal it lands on.
    # See https://yuruna.link/4213a0b3-01a1
    Write-SetupSudoNotice ''
    Write-SetupSudoNotice 'sudo will ask for your password on the next line. Typing is not echoed.'
    $Script:SetupElevationAsked = $true
    # Called directly, and it must stay that way: sudo reads the password from /dev/tty, and a child
    # started through Start-Process inherits a terminal it can write to but not read, so the prompt
    # can never be answered. This call therefore holds the console and cannot be bounded.
    & sudo -p (Get-YurunaSudoPrompt -Reason 'make the setup changes listed above') -v
    if ($LASTEXITCODE -ne 0) {
        # Covers a wrong password, a canceled prompt, and an account without
        # sudo rights alike: sudo reports all three the same way, and what the
        # operator needs from this line is which steps will now fail, not which
        # of the three it was.
        Write-SetupWarning 'sudo was NOT authorized. The run continues; steps that need root will fail and name what they needed.'
        return $false
    }
    # The counterpart to the warning above. An authorization that succeeds
    # silently leaves the operator unable to tell it from one still waiting, and
    # the steps that follow can run for minutes before printing anything.
    Write-SetupMessage 'sudo authorized -- root operations will run unprompted for the rest of this run.'
    return $true
}

function Start-SudoKeepAlive {
<#
.SYNOPSIS
    Keep the sudo timestamp warm for the length of the run. No-op on Windows.
.DESCRIPTION
    sudo forgets an authorization after about five minutes; a setup run is four
    times that on a good day, and the long steps (a proxy VM build) are exactly
    where the gap falls. Without a refresher the single prime above would go cold
    mid-run and every -n call after it would fail -- turning "authorized once"
    into "authorized for the first two steps".

    The refresher is spawned with Start-Process and no redirection, which gives
    it its own console and no inheritable handles, so it cannot pin the stdout
    pipe this script reads from its own children. It stops itself when this
    process goes away, so an interrupted run cannot strand a process that holds
    a live root authorization.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Spawns a short-lived helper bound to this run; -WhatIf is handled by the caller region.')]
    param()
    if ($IsWindows) { return }
    if ($Script:SudoKeepAlivePid) { return }
    if (-not (Get-Command sudo -ErrorAction SilentlyContinue)) { return }
    $refresh = "while (Get-Process -Id $PID -ErrorAction SilentlyContinue) { & sudo -n -v 2>`$null; Start-Sleep -Seconds 45 }"
    try {
        $proc = Start-Process -FilePath (Get-CurrentPwshPath) `
            -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $refresh) -PassThru
        $Script:SudoKeepAlivePid = $proc.Id
        Write-SetupVerbose "sudo keep-alive started (pid $($proc.Id))."
    } catch {
        Write-SetupVerbose "sudo keep-alive could not start: $($_.Exception.Message)"
    }
}

function Stop-SudoKeepAlive {
<#
.SYNOPSIS
    Stop the sudo refresher. Safe to call when none was started.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Stops the helper process this run started; no operator decision involved.')]
    param()
    if (-not $Script:SudoKeepAlivePid) { return }
    try { Stop-Process -Id $Script:SudoKeepAlivePid -Force -ErrorAction SilentlyContinue } catch {
        Write-SetupVerbose "sudo keep-alive stop: $($_.Exception.Message)"
    }
    $Script:SudoKeepAlivePid = 0
}

function Read-ChildStreamEvent {
<#
.SYNOPSIS
    Take everything the child's two stream readers filed, in the order it
    arrived, and clear it out of the engine's event queue.
.DESCRIPTION
    Called after the child has exited, so the only records still outstanding are
    the ones already sitting in the OS pipe when it went. The loop stops the
    moment BOTH streams report end-of-file -- .NET delivers one final record per
    stream with a null Data for exactly that -- and otherwise on a short bound.
    The bound is not decoration: EOF never arrives while a detached grandchild
    holds the inherited pipe, which is the same reason the wait above is timed,
    so a drain that insisted on EOF would hang where the wait deliberately does
    not.

    Everything is sorted ONCE, at the end, on EventIdentifier: a poll boundary
    otherwise fixes the relative order of two records that were filed either side
    of it, and the identifier is what carries arrival order across both streams.

    Every consumed record is removed. The queue is per-session, and a run starts
    a dozen children.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '',
        Justification = 'The `return ,$ordered` idiom is what makes the caller receive one array rather than loose strings. Static analysis reads the comma as an [object[]] wrapper; at runtime the pipeline unwraps it and the caller gets the string[].')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string[]]$SourceIdentifier,
        [int]$SettleMilliseconds = 3000
    )
    $collected = [System.Collections.Generic.List[psobject]]::new()
    $atEof = @{}
    $deadline = [datetime]::UtcNow.AddMilliseconds($SettleMilliseconds)
    $quietPolls = 0
    while ($true) {
        $taken = 0
        foreach ($record in @(Get-Event -ErrorAction SilentlyContinue | Where-Object { $SourceIdentifier -contains $_.SourceIdentifier })) {
            $taken++
            if ($null -eq $record.SourceEventArgs.Data) {
                $atEof[$record.SourceIdentifier] = $true
            } else {
                $collected.Add($record)
            }
            Remove-Event -EventIdentifier $record.EventIdentifier -ErrorAction SilentlyContinue
        }
        if ($atEof.Count -ge $SourceIdentifier.Count) { break }
        # Nothing new for a while, with the writer already gone: what the child
        # emitted is in hand, and the stream that has not reported EOF is being
        # held open by something the child left running rather than still
        # producing. Waiting out the full bound for every such child would add
        # seconds per service bring-up for records that will never come.
        $quietPolls = if ($taken -gt 0) { 0 } else { $quietPolls + 1 }
        if ($quietPolls -ge 12) { break }
        if ([datetime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Milliseconds 25
    }
    # -Stable so the rare pair sharing an identifier keeps the order it was filed
    # in rather than being reshuffled by the sort itself.
    [string[]]$ordered = @($collected | Sort-Object -Property EventIdentifier -Stable | ForEach-Object { [string]$_.SourceEventArgs.Data })
    return ,$ordered
}

function Invoke-RepoScript {
<#
.SYNOPSIS
    Run one of the repo's own scripts in a child pwsh and throw on a non-zero
    exit.
.DESCRIPTION
    A child process, not dot-sourcing: these scripts set their own preferences,
    import their own modules and call exit. Hosting them in this session would
    let one of them terminate the whole setup, and would leak their module
    imports into every later step.

    THE CHILD WRITES TO A LOG, NOT TO THIS CONSOLE. All three streams are
    redirected: stdout and stderr are drained line-by-line into
    `<seq>-<leaf>.console.log`, and stdin is closed straight after start, so a
    child that still tries to prompt gets EOF instead of stalling on a question
    nobody can see. The console stays quiet for the duration of a step; the
    child's own words reach the operator through that log and through the failure
    tail this function folds into the run log.

    That capture is written BESIDE the transcript directory, never inside it: the
    fold reads `*.log` out of that directory, so a pipe capture stored there is
    picked up a second time and the child is folded twice.

    `& pwsh ...` cannot be used here. It surrenders the two controls this
    function depends on: draining both streams before waiting (a child that
    fills the pipe buffer while nobody reads deadlocks on its own write) and
    bounding the wait so a detached grandchild holding the inherited pipe cannot
    hang the setup. PowerShell would also capture the child's output into a
    pipeline nobody prints, since every call site consumes the result.

    ArgumentList (not a joined string) so each argument reaches the child as one
    argv entry: a storage root or lab name carrying a space must not be re-split
    on the way in -- the legacy-quoting regression class.

    The child inherits this process's environment (UseShellExecute false), and
    $env:YURUNA_LOG_LEVEL rides along in it. That is what carries -logLevel down:
    preference variables stop at the process boundary, the environment variable
    does not. YURUNA_CHILD_TRANSCRIPT_DIR is added the same way and travels the
    same distance -- the child and every pwsh IT starts transcribe into that one
    directory, which is what lets a failure here be reported with the child's own
    words instead of just its exit code.
.PARAMETER CapturedOutput
    Optional reference to the collected stdout and stderr lines. The child still
    writes to its logs, and the function still returns the numeric exit code.
#>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$Arguments = @(),
        [switch]$TolerateFailure,
        [ref]$CapturedOutput
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "script not found: $Path" }
    # A $null element must never reach ArgumentList below: it becomes an EMPTY argv
    # entry that binds to the child's first positional parameter. Filter it out, but
    # keep an intentional empty-string argument.
    # See https://yuruna.link/4213a0b3-01a2
    $childArguments = @($Arguments | Where-Object { $null -ne $_ })
    $leaf = [IO.Path]::GetFileName($Path)
    Write-SetupLogLine -Level 'EXEC' -Message "$Path $($childArguments -join ' ')"
    $transcriptDir = Get-ChildTranscriptDirectory -Leaf $leaf
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = Get-CurrentPwshPath
    # UseShellExecute stays false: on .NET it is what lets the streams below be
    # redirected at all.
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError  = $true
    # Stdin is redirected and then closed immediately (below). Two things follow.
    # A child that still tries to read gets EOF and fails instead of stalling
    # forever on a prompt whose text went to the log. And [Console]::IsInputRedirected
    # becomes true inside the child, which is the predicate several scripts
    # already consult before offering an interactive choice -- so closing stdin
    # disarms that whole family of prompts at once rather than one at a time.
    $startInfo.RedirectStandardInput = $true
    # Reading .Environment seeds it from this process, so these add to the
    # inherited set rather than replacing it. They travel to grandchildren too,
    # which is the point: the per-guest New-VM.ps1 scripts are two tiers down.
    if ($transcriptDir) { $startInfo.Environment['YURUNA_CHILD_TRANSCRIPT_DIR'] = $transcriptDir }
    $startInfo.Environment['YURUNA_NONINTERACTIVE'] = '1'
    if ($Script:ElevationOk) { $startInfo.Environment['YURUNA_SUDO_PRIMED'] = '1' }
    # The child's stdout is a pipe into a file, and PowerShell on Unix emits VT color unless told not
    # to. Use NO_COLOR rather than TERM=dumb: TERM is inherited by ssh, curses tools and Write-Progress,
    # whose SetCursorPosition call throws on a terminal without cursor addressing.
    $startInfo.Environment['NO_COLOR'] = '1'
    # -NonInteractive on the child pwsh itself, so an engine-level prompt (a
    # mandatory parameter nobody bound, an unsuppressed confirmation) is an error
    # rather than a wait.
    foreach ($argument in (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $Path) + $childArguments)) {
        [void]$startInfo.ArgumentList.Add($argument)
    }
    $code = 1
    $process = $null
    # Beside the transcript directory, not in it: the fold globs '*.log' out of
    # that directory, so a pipe capture kept there is folded a second time under a
    # banner naming it a transcript. The directory's sequence prefix is reused so
    # the two sinks for one invocation still sort together.
    $childLog = if ($transcriptDir) { "$transcriptDir.console.log" } else { '' }
    # Fresh per invocation, because the identifier is the ONLY handle on the two
    # subscriptions below: Register-ObjectEvent returns nothing when it is given
    # no -Action, so there is no subscription object to keep.
    $sourceOut = 'YurunaChildOut-' + [guid]::NewGuid().ToString('N')
    $sourceErr = 'YurunaChildErr-' + [guid]::NewGuid().ToString('N')
    $sources = @($sourceOut, $sourceErr)
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        try { $process.StandardInput.Close() } catch { Write-SetupVerbose "close child stdin: $($_.Exception.Message)" }
        # Drained line by line through the engine's event queue, and started BEFORE the
        # wait so a chatty child cannot block on a full pipe. NO -Action: actions run on
        # thread-pool threads and record completion order, which inverts a failure
        # diagnostic's halves.
        # See https://yuruna.link/4213a0b3-01a3
        Register-ObjectEvent -InputObject $process -EventName OutputDataReceived -SourceIdentifier $sourceOut
        Register-ObjectEvent -InputObject $process -EventName ErrorDataReceived  -SourceIdentifier $sourceErr
        $process.BeginOutputReadLine()
        $process.BeginErrorReadLine()
        # WaitForExit(ms), never the parameterless overload: a detached server the child started holds the
        # inherited pipe open, so the no-argument form waits for that grandchild's lifetime.
        # See https://yuruna.link/42aaf735-0005
        [void]$process.WaitForExit(86400000)
        $code = $process.ExitCode
        $captured = Read-ChildStreamEvent -SourceIdentifier $sources
        if ($CapturedOutput) { $CapturedOutput.Value = $captured }
        if ($childLog -and $captured.Count -gt 0) {
            [System.IO.File]::WriteAllLines($childLog, $captured, [System.Text.UTF8Encoding]::new($false))
        }
    } finally {
        # Removed in the finally, by identifier: a subscription left registered keeps filing records
        # against a disposed process for the rest of the session, and a run starts a dozen children.
        foreach ($source in $sources) { Unregister-Event -SourceIdentifier $source -ErrorAction SilentlyContinue }
        foreach ($stray in @(Get-Event -ErrorAction SilentlyContinue | Where-Object { $sources -contains $_.SourceIdentifier })) {
            Remove-Event -EventIdentifier $stray.EventIdentifier -ErrorAction SilentlyContinue
        }
        if ($process) { $process.Dispose() }
    }
    Write-SetupLogLine -Level 'EXIT' -Message "$leaf exited $code"
    # After WaitForExit, so the child's transcript is closed and flushed. Always,
    # not only on failure: the console no longer shows a child's output, so this
    # is the only place it is kept.
    Write-ChildOutputToLog -Directory $transcriptDir -Leaf $leaf -PipeLog $childLog
    if ($code -ne 0 -and -not $TolerateFailure) {
        throw "$leaf exited $code"
    }
    return $code
}

function Get-SetupHostAutomationCondition {
<#
.SYNOPSIS
    Read the unmet conditions reported by the Windows host settings script.
.DESCRIPTION
    The child emits its condition list separately from its localized warnings,
    so setup can keep detailed output in the logs and summarize the result.
#>
    param([string[]]$OutputLine)

    $prefix = 'YURUNA_HOST_AUTOMATION_CONDITIONS '
    foreach ($line in $OutputLine) {
        if ($line -cnotlike "$prefix*") { continue }
        try {
            $conditions = ConvertFrom-Json -InputObject $line.Substring($prefix.Length) -NoEnumerate -ErrorAction Stop
        } catch { continue }
        if ($conditions -isnot [array] -or @($conditions | Where-Object { $_ -isnot [string] }).Count) { continue }
        foreach ($condition in $conditions) {
            $reason = ($condition -replace '\p{Cc}+', ' ').Trim().TrimEnd('.')
            if ($reason) { $reason }
        }
        return
    }
}

function Invoke-ServiceVMReset {
<#
.SYNOPSIS
    Stop and remove a service VM so the Start step that follows it builds from a
    clean slate. Recorded as a step of its own.
.DESCRIPTION
    A run that is not adopting a service VM tears it down before starting it,
    rather than building over whatever the last run left. Two things make this
    the setup's job and not the Start scripts':

    The stash and pool-control Starts delegate to a per-host New-VM.ps1 that
    deletes the VM's bundle/disk directory in place and never unregisters the VM
    from the hypervisor. Rebuilding over a still-registered VM leaves the
    hypervisor holding a registration whose files are gone, and the start that
    follows fails on a VM it believes it already has. The Stop scripts
    unregister first, which is the whole difference.

    The caching proxy's own Start adopts a VM whose health probe passes only
    when called with -RepairPoolCaTrust:$false, which setup never passes. Stopping
    it first keeps the rebuild from depending on that default, because an adopted
    VM keeps the base image, the seed and the baked configuration the rebuild
    exists to replace. Stopping it first also clears an abandoned bring-up lock;
    a Start refuses to take that over on its own and stops the run instead.

    Paired with its Start rather than swept up front, so a run only ever removes
    a service it is going to rebuild: a standalone re-run on a machine that was
    once a lab must not silently delete that lab's pool-control service.

    Never critical. A teardown that fails still leaves the Start script its own
    destroy-and-rebuild path, so the run is better off continuing and letting
    the start report what it actually hits.
#>
    param(
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][string]$StopScript
    )
    $stopPath = Join-Path $TestRoot (Join-Path 'service' $StopScript)
    [void](Invoke-SetupStep -Name "Stop and remove any existing $Service VM (clean slate for the start)" -Action {
        [void](Invoke-RepoScript -Path $stopPath)
    })
}

function Test-ServiceVMAdoptable {
<#
.SYNOPSIS
    Can this service be taken as-is instead of rebuilt? Returns a verdict object
    with Adopt (bool), Preserve (bool), Reason (string) and ProbeReason.
.DESCRIPTION
    Rebuilding a service VM costs roughly fifteen minutes for the caching proxy
    and throws away a warm squid cache, so a re-run that only wanted to fix one
    broken thing paid that price for every service that was already fine. The
    operator's re-run is usually a repair, not a reinstall.

    Four outcomes, from the roster the harness already keeps:
      * running and answering its health port -> adopt, do nothing at all;
      * registered but stopped -> start it (Restore-YurunaServiceVM), which is
        far cheaper than a rebuild and is what a host that was merely powered
        off actually needs;
      * absent, up but not answering, or stopped on purpose by an explicit
        Stop -> rebuild, because there is either nothing to adopt, something
        demonstrably wrong with what is there, or an operator who is now
        asking for the service back;
      * state not confirmed (a denied or timed-out hypervisor probe), another
        start or stop of the service in progress, or its operation lock not
        obtainable at all -> preserve: touch nothing and fail the step. An
        unanswered probe is not evidence that the VM is gone, and the rebuild
        path destroys whatever is there. Cause says which, so the failure
        names the right remedy.

    What adoption gives up: a VM built from earlier inputs keeps them. The seed
    is baked at build time, so a changed cachingProxyIp or storage credential
    does NOT reach a VM that is merely adopted. -Rebuild is the way to force
    that through, and the reason this is a decision rather than a default.
.PARAMETER RosterKey
    Key into Get-YurunaServiceVmRoster: caching-proxy, stash, pool-control,
    download-agent.
#>
    param([Parameter(Mandatory)][string]$RosterKey)
    # A preview asks the machine nothing. Loading the host driver and querying
    # hypervisor state is real work, and a -WhatIf run that probed VMs would also
    # report a plan shaped by a machine state the operator has not agreed to
    # touch yet. It lists the full rebuild, which is the honest upper bound of
    # what a real run might do.
    if ($WhatIfPreference) { return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = 'preview -- nothing was probed'; ProbeReason = '' } }
    if ($Script:Rebuild) { return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = '-Rebuild was requested'; ProbeReason = '' } }
    try {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.HostContract.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.ServiceVm.psm1')
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostType $HostType)
    } catch {
        # Without the host driver there is no way to ask, and guessing "adopt"
        # would skip a rebuild the machine may need. Fall back to rebuilding.
        return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = "could not load the host contract to check ($($_.Exception.Message))"; ProbeReason = '' }
    }
    # Restore-YurunaServiceVM is the one definition of "is this service usable". Its
    # -ProbeRunning is what extends that to a VM already up: powered on is not evidence
    # of a service, because a failed bring-up leaves its guest running on purpose.
    # See https://yuruna.link/4213a0b3-01a4
    $r = @(Restore-YurunaServiceVM -Key @($RosterKey) -ProbeRunning -Confirm:$false) | Select-Object -First 1
    if (-not $r) { return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = 'the service roster returned nothing'; ProbeReason = '' } }
    Write-SetupDetail "$RosterKey adopt check: state=$($r.StateBefore) outcome=$($r.Outcome) healthy=$($r.Healthy) -- $($r.Message)"
    $probeReason = if ($r.PSObject.Properties['ProbeReason']) { [string]$r.ProbeReason } else { '' }
    switch ($r.Outcome) {
        'running'  {
            if ($r.Healthy) { return [pscustomobject]@{ Adopt = $true; Preserve = $false; Reason = 'already running and answering its service port'; ProbeReason = $probeReason } }
            # Running and silent, OR running and unnameable -- both rebuild: a host that
            # cannot name a VM it is running cannot hand that VM's address to the guests
            # that consume it.
            # See https://yuruna.link/4213a0b3-01a5
            return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = $r.Message; ProbeReason = $probeReason }
        }
        'started'  {
            if ($r.Healthy) { return [pscustomobject]@{ Adopt = $true; Preserve = $false; Reason = 'was stopped; started it and it answered'; ProbeReason = $probeReason } }
            # Started but silent. Give it the benefit of the doubt only when the
            # health probe could not run at all (no address yet); a port that was
            # probed and refused is a real fault worth rebuilding over.
            if ([string]::IsNullOrWhiteSpace([string]$r.Address)) {
                return [pscustomobject]@{ Adopt = $true; Preserve = $false; Reason = 'was stopped; started it (address not resolved yet, so its port was not probed)'; ProbeReason = $probeReason }
            }
            return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = 'started, but its service port did not answer'; ProbeReason = $probeReason }
        }
        'absent'   { return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = 'not built on this host yet'; ProbeReason = $probeReason } }
        # A state that could not be confirmed, or a deadline that ran out
        # before it was, preserves: the rebuild path destroys what is there,
        # and a denied or wedged probe says nothing about whether it is gone.
        { $_ -in @('state-unknown', 'deadline-exhausted') } {
            $unknownReason = if ($probeReason) { $probeReason } else { [string]$r.Outcome }
            return [pscustomobject]@{
                Adopt = $false; Preserve = $true; ProbeReason = $probeReason; Cause = 'state-unknown'
                Reason = (Format-YurunaOperatorMessage -Key 'automation.setup_service_vm_reason_state_unknown' -Arguments @{ reason = $unknownReason })
            }
        }
        # Another start or stop holds the service: tearing it down now would
        # race that operation for the same VM.
        'operation-busy' {
            return [pscustomobject]@{
                Adopt = $false; Preserve = $true; ProbeReason = $probeReason; Cause = 'operation-busy'
                Reason = (Format-YurunaOperatorMessage -Key 'automation.setup_service_vm_reason_operation_busy')
            }
        }
        # The operation lock could not be taken at all: the Stop and Start
        # scripts the rebuild runs would refuse on the same lock, after the
        # teardown had begun.
        'lock-unavailable' {
            return [pscustomobject]@{
                Adopt = $false; Preserve = $true; ProbeReason = $probeReason; Cause = 'lock-unavailable'
                Reason = (Format-YurunaOperatorMessage -Key 'automation.setup_service_vm_reason_lock_unavailable')
            }
        }
        # Stopped by an explicit Stop: setup was asked to bring the service up,
        # which is the explicit start that supersedes that request.
        'intended-stopped' {
            return [pscustomobject]@{
                Adopt = $false; Preserve = $false; ProbeReason = $probeReason
                Reason = (Format-YurunaOperatorMessage -Key 'automation.setup_service_vm_reason_intended_stopped')
            }
        }
        default    { return [pscustomobject]@{ Adopt = $false; Preserve = $false; Reason = $r.Message; ProbeReason = $probeReason } }
    }
}

function Invoke-ServiceVMEnsure {
<#
.SYNOPSIS
    Bring a service up the cheapest way that actually works: adopt it, start it,
    or rebuild it. Records one step either way.
.DESCRIPTION
    The teardown is what makes a re-run apply a changed seed, so it is exactly
    what -Rebuild does -- but it is not the price of every re-run, because most
    re-runs repair one thing rather than reinstall the machine.
.PARAMETER Requires
    Checked at the TOP of this function, not inside the step it ends with. The
    reuse probe and the teardown both run before that step, so a prerequisite
    tested down there would tear a healthy VM down and only then discover the
    thing it needs was never established.
#>
    param(
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][string]$RosterKey,
        [Parameter(Mandatory)][string]$StopScript,
        [Parameter(Mandatory)][string]$StartScript,
        [string[]]$StartArguments = @(),
        [string[]]$Requires = @(),
        [switch]$Critical
    )
    # Bound to locals before the scriptblock below captures them:
    # PSReviewUnusedParameter cannot follow a use that happens only inside a
    # scriptblock handed to another command, so a parameter used only there
    # reads to the analyzer as unused.
    $startPath = Join-Path $TestRoot (Join-Path 'service' $StartScript)
    $startArgs = $StartArguments

    if ($Requires.Count -gt 0) {
        # The declined half runs in a preview too, so the plan does not list a
        # service this run was never going to bring up. The rest is real-run only:
        # a preview reaches no step's success path, so no fact is ever established
        # and every dependent service would otherwise preview as blocked.
        if (-not (Test-StepPrerequisite -Name "Start the $Service VM" -Requires $Requires -DeclinedOnly)) { return }
        if (-not $WhatIfPreference -and
            -not (Test-StepPrerequisite -Name "Start the $Service VM" -Requires $Requires)) { return }
    }

    $verdict = try { Test-ServiceVMAdoptable -RosterKey $RosterKey } catch {
        Write-SetupDetail "$Service reuse check failed: $($_.Exception.Message)"
        $null
    }
    if ($verdict -and $verdict.Adopt) {
        Add-SkippedStep -Description "$Service reused ($($verdict.Reason))" -Quiet
        Write-StepOutcome -Outcome 'SKIP' -Name "Start the $Service VM" -Detail $verdict.Reason
        # This branch returns without ever reaching Invoke-SetupStep, so the fact
        # has to be recorded here. Without it the adopt fast path -- the common
        # repair re-run -- would leave every step that depends on this service
        # blocked by a service that is running and answering.
        $Script:Facts[$RosterKey] = 'ok'
        return
    }
    if ($verdict -and $verdict.PSObject.Properties['Preserve'] -and $verdict.Preserve) {
        # Preserved: no teardown and no start. The step still FAILS, so the
        # fact is recorded as failed and everything that depends on this
        # service is blocked (the run stops here for a critical one) rather
        # than built against a service nobody could confirm. The remedy
        # differs: an unconfirmed state is a hypervisor problem, while a busy
        # or unobtainable operation lock clears (or is fixed) on its own.
        $preservedArguments = @{ service = $Service; reason = [string]$verdict.Reason }
        $preservedMessage = if ($verdict.PSObject.Properties['Cause'] -and [string]$verdict.Cause -in @('operation-busy', 'lock-unavailable')) {
            Format-YurunaOperatorMessage -Key 'exceptions.setup_service_vm_preserved_retry' -Arguments $preservedArguments
        } else {
            Format-YurunaOperatorMessage -Key 'exceptions.setup_service_vm_preserved' -Arguments $preservedArguments
        }
        Write-SetupDetail "$Service preserved: $($verdict.Reason)"
        [void](Invoke-SetupStep -Name "Start the $Service VM" -Critical:$Critical -Provides $RosterKey -Action {
            throw [System.InvalidOperationException]::new($preservedMessage)
        })
        return
    }
    $why = if ($verdict) { $verdict.Reason } else { 'the reuse check did not complete' }
    Write-SetupDetail "$Service will be rebuilt: $why"
    Invoke-ServiceVMReset -Service $Service -StopScript $StopScript
    # -Critical is forwarded rather than reimplemented: the caching proxy is the
    # one service whose failure ends the run, because everything built after it
    # bakes its address into a guest seed that never re-resolves.
    [void](Invoke-SetupStep -Name "Start the $Service VM" -Critical:$Critical -Provides $RosterKey -Action {
        [void](Invoke-RepoScript -Path $startPath -Arguments $startArgs)
    })
}

function Test-NetworkSubnetConnectivity {
<#
.SYNOPSIS
    Verify network connectivity to the local /24 subnet before running setup.
.DESCRIPTION
    Checks whether the machine can communicate with IP addresses in its local /24
    subnet. On Linux, it probes active firewall rules (such as `ufw`) to verify that
    outgoing traffic to the local network is not blocked. If connectivity is restricted,
    it provides short troubleshooting advice and a helpful documentation link.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [string]$DocumentationUrl = 'https://yuruna.link/4220a755-0050'
    )

    Write-SetupDetail 'Checking machine network subnet connectivity...'
    $hasSubnetAccess = $true

    if ($IsLinux) {
        if (Get-Command ufw -ErrorAction SilentlyContinue) {
            # `ufw status` needs root, and sudo reads its password from /dev/tty
            # rather than stdin -- a bare call here waits forever inside a child
            # whose console the parent has taken over. -n turns a cold timestamp
            # into a non-zero exit, and the guard below then skips the check the
            # same way a host without ufw does.
            $ufwStatus = & sudo -n ufw status 2>$null
            if ($LASTEXITCODE -eq 0 -and $ufwStatus -match 'Status:\s*active') {
                $denyRules = @($ufwStatus | Where-Object { $_ -match '\bDENY OUT\b|\bREJECT OUT\b' })
                if ($denyRules.Count -gt 0) {
                    foreach ($rule in $denyRules) {
                        if ($rule -match '\b(?:\d{1,3}\.){3}\d{1,3}/\d{1,2}\b') {
                            # A listed destination or port need not cover the host's LAN.
                            # This heuristic cannot prove that local connectivity is blocked.
                            Write-SetupWarning "Firewall has an outbound network block; verify local subnet access: $rule"
                        }
                    }
                }
            }
        }
    } elseif ($IsWindows) {
        try {
            $blockedOutbound = Get-NetFirewallRule -Direction Outbound -Enabled True -Action Block -ErrorAction SilentlyContinue
            if ($blockedOutbound) {
                Write-SetupDetail 'Windows Firewall contains active outbound block rules. Ensure local /24 subnet traffic is permitted.'
            }
        } catch {
            Write-SetupVerbose "Windows Firewall check: $($_.Exception.Message)"
        }
    }

    if (-not $hasSubnetAccess) {
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_bbbaa5da661ba342')
        Write-SetupWarning ""
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_95b70a8cbc67dfd3')
        if ($IsLinux) {
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_172b5623f4f06af8')
            Write-SetupWarning "    sudo ufw allow out to x.y.z.0/24"
            Write-SetupWarning "    sudo ufw reload"
        } elseif ($IsWindows) {
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_be415be6232790f3')
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_ce09531d5eab7838')
        }
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_dfef811368420551' -Arguments @{ documentationUrl = "$DocumentationUrl" })
        Write-SetupWarning ""
        return $false
    }

    return $true
}

function Get-ConfiguredPoolNetworkPath {
<#
.SYNOPSIS
    The pool share path in test.config.yml, but only when this machine is the
    one serving it. '' otherwise.
.DESCRIPTION
    Guarded on locality because the question upstream is "what root did THIS
    machine build its shares from". A config pointed at a real NAS names a path
    whose shares live on other hardware, where no share table here can reach
    them -- and the template ships a NAS example, so an unconfigured machine
    carries one of those from its first run.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    try {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { return '' }
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.PoolStorage.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
        $cfg  = Get-YurunaConfigContent -Id test-config -Path $ConfigPath
        $pool = Get-YurunaPoolStorageConfig -Config $cfg -WarningAction SilentlyContinue
        if (-not $pool -or -not $pool.NetworkPath) { return '' }
        if (-not (Test-PoolStorageServerIsLocal -NetworkPath $pool.NetworkPath)) { return '' }
        return [string]$pool.NetworkPath
    } catch {
        Write-SetupVerbose "Get-ConfiguredPoolNetworkPath: $($_.Exception.Message)"
        return ''
    }
}

function Resolve-LocalStorageRoot {
<#
.SYNOPSIS
    Where local shares should live on this machine, settled without asking.
    '' when it could not be resolved.
.DESCRIPTION
    New-LocalLabStorage can suggest and ask for this itself, but it always runs
    as a child of this script with stdin closed, so a question it asks reaches
    nobody and the engine turns it into an error. The value is settled here,
    while the operator still owns the terminal.

    Unattended there is no one to ask, and the run stops naming the key to set:
    a run that stops with a message can be fixed remotely, and a run that
    guesses creates OS accounts and shares at a path nobody chose.

    The default itself comes from the storage module rather than a copy of its
    rule, so the path this script passes down is the path the child would have
    suggested. On Windows that needs the data drive: without it the default
    collapses to the system drive, which is the one location the storage script
    prints a caution against -- so the caution is carried here too, since the
    operator now sees this instead of the child's prompt.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([bool]$Unattended)
    if ($Unattended) { return '' }
    try {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.LocalLabStorage.psm1')
        $platform  = Get-LocalLabStoragePlatform
        # A machine that already serves a pool share keeps the root it was built from, since moving it
        # would strand the data at the old path. The share table records the directory, and its parent
        # is the root. Silent when there is no such share.
        $configured = Get-ConfiguredPoolNetworkPath
        if ($configured) {
            $adopted = [string](Get-LocalLabStorageRootFromShare -NetworkPath $configured -Platform $platform)
            if ($adopted) {
                $Script:StorageRootSource = 'adopted from the share this machine already serves'
                return $adopted
            }
        }
        $dataDrive = if ($platform -eq 'windows') { Get-LocalLabStorageWindowsDataDrive } else { '' }
        if ($platform -eq 'windows') {
            $systemDrive = if ($env:SystemDrive) { $env:SystemDrive.TrimEnd('\', '/') } else { 'C:' }
            if ($dataDrive -ieq $systemDrive) {
                Write-SetupMessage ''
                Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_12ce8eb88f3b2110' -Arguments @{ systemDrive = "$systemDrive" })
                Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_43fd2598d28c6a0d')
                Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_9f3473ece2877e46')
                Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_e3409ddcbcaf5655')
                Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_7a6f4736fc5e969c')
            }
        }
        return [string](Get-LocalLabStorageDefaultRoot -Platform $platform -DataDrive $dataDrive)
    } catch {
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_0b83d0b9395f9cbc' -Arguments @{ message = "$($_.Exception.Message)" })
        return ''
    }
}

function Get-LocalLabStorageArgument {
<#
.SYNOPSIS
    The argument list for New-LocalLabStorage.ps1. Identical in both run modes.
.DESCRIPTION
    Both suppressors, always. Two of that script's prompts are invisible from
    here -- the "storage is LOCAL to this machine, continue?" consent (skipped
    only by -Force) and "where should the lab's storage live?" (skipped only by
    -Root) -- and the child is started with stdin closed and -NonInteractive, so
    neither question can reach anyone in EITHER mode. An argv that leaves one of
    them reachable does not produce a prompt, it produces a dead child.

    -Root because the caller has already resolved the value while the operator
    still owned the terminal. -Force because the storage question the operator
    answered IS the local-only consent: they were told what it changes before
    they chose it, so the child re-asking is a second confirmation of the same
    decision, and it is one nobody can see.

    The lab name is sanitized to the pool-id charset here. New-LocalLabStorage
    only sanitizes the name it invents for itself, so a machine whose hostname
    carries an underscore would pass its own check by hand and fail through us.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '',
        Justification = 'The `return ,$argList` idiom below is what makes the caller receive one array rather than loose strings. Static analysis reads the comma as an [object[]] wrapper; at runtime the pipeline unwraps it and the caller gets the string[].')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [string]$LabName = '',
        [string]$LocalRoot = ''
    )
    $name = if ($LabName) { $LabName } else { [Environment]::MachineName }
    $name = ($name.ToLowerInvariant() -replace '[^a-z0-9-]', '-').Trim('-')
    if (-not $name) { $name = 'lab' }
    if ($name.Length -gt 63) { $name = $name.Substring(0, 63).TrimEnd('-') }

    if ([string]::IsNullOrWhiteSpace($LocalRoot)) {
        throw ("a local-storage run needs a storage root, resolved before the child is started: " +
               "New-LocalLabStorage runs with stdin closed and cannot ask for one")
    }
    $argList = @('-LabName', $name, '-Root', $LocalRoot, '-Force')
    return ,$argList
}

function New-SetupAnswerDocument {
<#
.SYNOPSIS
    The answer document for a resolved answer set, in the shape -AnswerFile
    reads back.
.DESCRIPTION
    A function rather than an inline literal at the write site so the writer and
    the validator can be held to one schema by a test. The pair they form is the
    contract: a file this script produces has to be a file this script consumes,
    and nothing enforced that before.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure value constructor; builds an in-memory document and touches nothing. The caller that writes it owns -WhatIf.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$SetupType,
        [Parameter(Mandatory)][bool]$RunTests,
        [AllowEmptyString()][string]$ProjectUrl = '',
        [string]$StorageKind,
        [AllowEmptyString()][string]$LocalRoot = '',
        [AllowEmptyString()][string]$NetworkPath = '',
        [AllowEmptyString()][string]$NetworkUser = '',
        [AllowEmptyString()][string]$StashNetworkPath = '',
        [AllowEmptyString()][string]$StashNetworkUser = '',
        [string]$OnFailure,
        [AllowEmptyString()][string]$LabName = '',
        [string]$SyzygyAddress
    )
    if ($SetupType -eq 'worker') {
        return [ordered]@{
            setup = [ordered]@{ type = $SetupType; runTests = $RunTests; projectUrl = "$ProjectUrl" }
            # A new machine must authorize its own retirement of local services.
            syzygy = [ordered]@{ address = $SyzygyAddress; retireLocalServices = $false }
        }
    }
    $doc = [ordered]@{
        setup   = [ordered]@{ type = $SetupType; runTests = $RunTests; projectUrl = "$ProjectUrl" }
        storage = [ordered]@{
            kind = $StorageKind; localRoot = "$LocalRoot"; networkPath = "$NetworkPath"; networkUser = "$NetworkUser"
            stashStorageNetworkPath = "$StashNetworkPath"; stashStorageNetworkUser = "$StashNetworkUser"; onFailure = $OnFailure
        }
    }
    # No createDefaultPool key: the pool is ensured on every run, so writing one
    # would re-introduce a setting that the next run ignores.
    if ($SetupType -eq 'lab') { $doc['lab'] = [ordered]@{ name = $LabName } }
    return $doc
}

function Test-SetupAnswerSet {
<#
.SYNOPSIS
    Everything wrong with a resolved answer set, one message per problem. Empty
    when the set can carry a run to the end.
.DESCRIPTION
    One implementation, three consumers: the answer file at load, the resolved
    questionnaire before anything is acted on, and the file this run writes for
    the next machine. A run that cannot finish should refuse before it changes
    the machine, not after the longest step in it: a storage key found missing
    inside the storage step's own action costs an edited hosts file and a
    multi-minute proxy build before anything is said about it.

    Each message names the key that answers it. That is what makes an unattended
    failure fixable from wherever the operator actually is.
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyString()][AllowNull()][string]$SetupType = '',
        [AllowEmptyString()][AllowNull()][string]$StorageKind = '',
        [AllowEmptyString()][AllowNull()][string]$LocalRoot = '',
        [AllowEmptyString()][AllowNull()][string]$NetworkPath = '',
        [AllowEmptyString()][AllowNull()][string]$NetworkUser = '',
        [AllowEmptyString()][AllowNull()][string]$StashNetworkPath = '',
        [AllowEmptyString()][AllowNull()][string]$StashNetworkUser = '',
        [AllowEmptyString()][AllowNull()][string]$OnFailure = '',
        [AllowEmptyString()][AllowNull()][string]$LabName = '',
        [string]$SyzygyAddress,
        $RetireLocalServices
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($SetupType -eq 'worker') {
        if ([string]::IsNullOrWhiteSpace($SyzygyAddress)) { $problems.Add('syzygy.address is required for a pool worker.') }
        if ($null -ne $RetireLocalServices -and $RetireLocalServices -isnot [bool]) {
            $problems.Add('syzygy.retireLocalServices must be true or false.')
        }
        return $problems.ToArray()
    }
    if ($SetupType -notin @('standalone', 'lab')) {
        $problems.Add("setup.type must be 'standalone', 'lab' or 'worker' (got '$SetupType').")
    }
    $isLabSet = ($SetupType -eq 'lab')
    if ($StorageKind -notin @('local', 'nas', 'none')) {
        $problems.Add("storage.kind must be 'local', 'nas' or 'none' (got '$StorageKind').")
    }
    if ($isLabSet -and $StorageKind -eq 'none') {
        $problems.Add("storage.kind 'none' is not valid for a lab: the stash service and the pool configuration store both need shared storage.")
    }
    if ($OnFailure -notin @('stop', 'local')) {
        $problems.Add("storage.onFailure must be 'stop' or 'local' (got '$OnFailure').")
    }
    if ($StorageKind -eq 'nas' -and (-not $NetworkPath -or -not $NetworkUser)) {
        $problems.Add("storage.kind 'nas' needs both storage.networkPath and storage.networkUser.")
    }
    if ($StorageKind -eq 'nas' -and (-not $StashNetworkPath -or -not $StashNetworkUser)) {
        $problems.Add("storage.kind 'nas' needs both storage.stashStorageNetworkPath and storage.stashStorageNetworkUser, or existing stash coordinates in test.config.yml.")
    }
    # Required for kind 'local' only, and deliberately not for the NAS fallback:
    # a NAS that mounts is the expected outcome and never needs the key, so
    # demanding it up front would refuse a run that was going to be fine. The
    # fallback carries its own check at the point it becomes the operator's last
    # resort, and the answer-file writer warns about the gap.
    if ($StorageKind -eq 'local' -and -not $LocalRoot) {
        $problems.Add("an unattended local-storage run needs storage.localRoot in the answer file (e.g. localRoot: '/srv'): New-LocalLabStorage.ps1 asks where the lab's storage should live, and with nobody there to answer it the run would hang instead of failing")
    }
    if ($isLabSet -and -not $LabName) {
        $problems.Add('lab.name is required for a lab.')
    }
    # Emitted one per problem, NOT as a single wrapped array: the callers collect
    # with @(...) and report each message on its own line, and an empty result has
    # to collect as an empty list rather than as one empty array.
    return $problems.ToArray()
}

function Set-SetupProjectUrl {
<#
.SYNOPSIS
    Point repositories.projectUrl in test.config.yml at a project repository
    without overwriting a URL the operator already chose.
.DESCRIPTION
    An operator who pointed projectUrl at their own project repository -- the
    documented way to test something other than yuruna-project -- must not have
    it replaced by the script's built-in default just for re-running setup. Only
    a value the operator supplied for this run (-FromAnswerFile) wins over one
    already in the file; the default fills a blank and otherwise leaves what is
    there alone.

    A replacement is reported as "projectUrl: previous -> new" on the console,
    never as the new value alone. A line naming only the new value reads as
    confirmation to the operator whose value was just replaced, and the cycles
    that follow then test the wrong project while every check stays green,
    because the telemetry agrees with the configuration it was handed.

    A line-level edit, deliberately: a full YAML round-trip through
    ConvertTo-Yaml would drop this file's comments, which are most of its
    documentation. The read and the write hold the config's write lock
    (Use-TestConfigLock), so a runner or the status page's editor writing at
    the same time cannot have its change dropped by this one; the bytes being
    replaced go to the config's journal under the writer name
    setup-project-url, and the write is the atomic temp-and-rename every other
    config writer uses. The lock, journal and writer come from Test.ConfigSync,
    which the config step imports before calling this.
.OUTPUTS
    An object with Outcome ('kept', 'filled' or 'replaced'), Previous and
    Current.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Read inside the block handed to Use-TestConfigLock, which the rule does not follow.')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$ProjectUrl,
        [switch]$FromAnswerFile
    )
    $cmdlet = $PSCmdlet
    return Use-TestConfigLock -Path $ConfigPath -Action {
        $snapshot = Get-YurunaConfigDocument -Id test-config -Path $ConfigPath -SkipParse
        $text = [string]$snapshot.Text
        $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
        $lines = [string[]]($text -split '\r?\n')
        $index = -1
        $indent = ''
        $existing = ''
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^(\s*)projectUrl\s*:\s*(.*)$') {
                $indent = $Matches[1]
                $existing = "$($Matches[2])".Trim().Trim('"', "'")
                $index = $i
                break
            }
        }
        if ($index -lt 0) { throw "no projectUrl key found in $ConfigPath to set" }
        if ($existing -and -not $FromAnswerFile) {
            Write-SetupDetail "projectUrl kept as $existing (already set in $ConfigPath; set setup.projectUrl in an answer file to change it)"
            return [pscustomobject]@{ Outcome = 'kept'; Previous = $existing; Current = $existing }
        }
        if ($existing -eq $ProjectUrl) {
            Write-SetupDetail "projectUrl already $existing in $ConfigPath"
            return [pscustomobject]@{ Outcome = 'kept'; Previous = $existing; Current = $existing }
        }
        $lines[$index] = "${indent}projectUrl: $ProjectUrl"
        if ($cmdlet.ShouldProcess($ConfigPath, "set projectUrl to $ProjectUrl")) {
            $updated = $lines -join $newline
            if ($existing) {
                Write-SetupDetail "projectUrl: $existing -> $ProjectUrl (replaced in $ConfigPath by setup.projectUrl from the answer file)"
            } else {
                Write-SetupDetail "projectUrl: (blank) -> $ProjectUrl"
            }
            $write = Set-YurunaConfigDocument -Id test-config -Path $ConfigPath -Text $updated `
                -Writer 'setup-project-url' -Confirm:$false
            if ($write.PreviousPath) { Write-SetupDetail "Previous configuration is recoverable at $($write.PreviousPath)" }
        }
        if ($existing) {
            return [pscustomobject]@{ Outcome = 'replaced'; Previous = $existing; Current = $ProjectUrl }
        }
        return [pscustomobject]@{ Outcome = 'filled'; Previous = ''; Current = $ProjectUrl }
    }
}

function Get-StorageAliasTier {
<#
.SYNOPSIS
    One record per configured storage tier: the server NAME its alias is keyed on
    and the share path that name came from. Empty when storage is unconfigured.
.DESCRIPTION
    Read from test.config.yml rather than from this run's answers, because the
    hosts file has to agree with what the RUNNER will later mount, and that is
    the file -- not the questionnaire. The two tiers are returned separately: a
    machine can legitimately carry a different server name per tier.
.OUTPUTS
    System.Collections.Hashtable[]  @{ Name; NetworkPath }
#>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.PoolStorage.psm1')
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
    $tiers = [System.Collections.Generic.List[hashtable]]::new()
    $cfg = Get-YurunaConfigContent -Id test-config -Path $ConfigPath
    foreach ($storage in @(
        (Get-YurunaPoolStorageConfig  -Config $cfg -WarningAction SilentlyContinue),
        (Get-YurunaStashStorageConfig -Config $cfg -WarningAction SilentlyContinue))) {
        if (-not $storage -or -not $storage.NetworkPath) { continue }
        $name = Get-PoolStorageServerName -NetworkPath $storage.NetworkPath
        if (-not $name) { continue }
        if ($tiers.Name -contains $name) { continue }
        $tiers.Add(@{ Name = $name; NetworkPath = $storage.NetworkPath })
    }
    return $tiers.ToArray()
}

function Get-StorageServedElsewhere {
<#
.SYNOPSIS
    Every pool or stash mount on this machine that is served by SOMETHING OTHER
    than this machine, one record per mount. Empty on a machine that mounts
    nothing, and on one whose mounts are answered by its own SMB server.
.DESCRIPTION
    Neither the config nor the hosts file can answer this. Both say 'ypool-nas',
    and that name means the NAS on a machine that has one and this machine on a
    machine that serves its own shares -- identical text either way, with the
    same share paths, the same account and the same mount points behind it. An
    established SMB session never re-resolves its server name either, so a mount
    made against a NAS goes on working long after the alias was repointed at
    loopback: the name reads local while the socket is still crossing the LAN.

    So the peer is read from the SESSION (Resolve-PoolStorageMountPeer), and when
    a platform cannot be made to say, from the other thing no alias can forge --
    whether this machine publishes the share at all. A machine that serves no
    such share cannot be the machine answering for it.

    When neither settles it the mount is returned with an 'unknown' verdict
    rather than a guess, so the caller can report what it could not establish
    instead of unmounting on a hunch.
.OUTPUTS
    System.Collections.Hashtable[]  @{ Kind; MountPoint; Remote; Server; Verdict; Reason }
#>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()
    $found = [System.Collections.Generic.List[hashtable]]::new()
    try {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.PoolStorage.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.LocalLabStorage.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
        if (-not (Test-Path -LiteralPath $ConfigPath)) { return $found.ToArray() }
        $cfg = Get-YurunaConfigContent -Id test-config -Path $ConfigPath
        $platform = Get-LocalLabStoragePlatform
        # Enumerated once: the answer is the same for every mount, and the list is
        # what makes "an address of this machine" mean anything.
        $localAddress = @(Get-PoolStorageHostAddress)
        $tiers = @(
            @{ Kind = 'pool';  Storage = (Get-YurunaPoolStorageConfig  -Config $cfg -WarningAction SilentlyContinue) },
            @{ Kind = 'stash'; Storage = (Get-YurunaStashStorageConfig -Config $cfg -WarningAction SilentlyContinue) }
        )
        foreach ($tier in $tiers) {
            $storage = $tier.Storage
            if (-not $storage -or -not $storage.NetworkPath -or -not $storage.LocalPath) { continue }
            foreach ($mount in @(Get-PoolStorageTierMount -Config $storage)) {
                $peer = Resolve-PoolStorageMountPeer -MountPoint $mount.MountPoint -ServerName $mount.HostName
                # The share the MOUNT names, not the one the config asks for. The
                # two differ exactly when this machine is carrying another
                # machine's share layout, which is the case being detected.
                $serves = if (Get-LocalLabStorageServedPath -NetworkPath $mount.Remote -Platform $platform) { 'yes' } else { 'no' }
                $owner = Get-PoolStorageMountOwnership -PeerAddress $peer.Address -LocalAddress $localAddress -HostServesShare $serves
                Write-SetupDetail "$($tier.Kind) mount $($mount.MountPoint) [$($mount.Remote)]: $($owner.Verdict) -- $($peer.Evidence)"
                if ($owner.Verdict -eq 'local') { continue }
                $found.Add(@{
                    Kind       = $tier.Kind
                    MountPoint = [string]$mount.MountPoint
                    Remote     = [string]$mount.Remote
                    Server     = [string]$mount.HostName
                    Verdict    = [string]$owner.Verdict
                    Reason     = [string]$owner.Reason
                })
            }
        }
    } catch {
        # Reported, never swallowed: this is the check that decides whether the
        # run is about to build local storage on top of a live NAS mount, and a
        # silent empty answer from it reads exactly like a clean machine.
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_fe8311a330cc8284' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    return $found.ToArray()
}

function Import-YamlModule {
<#
.SYNOPSIS
    Import powershell-yaml without its alias creation narrating itself under
    -WhatIf, or its exports under -logLevel Verbose.
.DESCRIPTION
    powershell-yaml creates two aliases at import, and New-Alias supports
    ShouldProcess -- so a preview run prints "What if: New Alias" twice before
    the task list it was actually asked for. Both preferences have to be cleared
    in the GLOBAL scope: a module's top-level code resolves preference variables
    up the module/global chain, not through the caller's dynamic scope, so
    setting them locally (or in a child scope) has no effect -- and that is also
    why -Verbose:$false on the call below would not reach the module's own
    nested imports. Same suppression as Import-SetupModule, which cannot be used
    here because this import is by module NAME and must not be -Force'd.
#>
    $priorWhatIf  = $global:WhatIfPreference
    $priorVerbose = $global:VerbosePreference
    try {
        $global:WhatIfPreference  = $false
        $global:VerbosePreference = 'SilentlyContinue'
        Import-Module powershell-yaml -Verbose:$false
    } finally {
        $global:WhatIfPreference  = $priorWhatIf
        $global:VerbosePreference = $priorVerbose
    }
}

function Read-Choice {
<#
.SYNOPSIS
    Ask a numbered question. Returns the chosen option's Value.
.DESCRIPTION
    Never prompts on an unattended run: with an answer file the value is already
    known, and a Read-Host here is exactly the stall that makes a remote setup
    hang with nobody present to answer it.

    Every outcome is logged with how it was reached -- typed, taken by pressing
    Enter, or never asked. A log that records only the value cannot answer the
    question actually asked of it later: did anyone choose this?
#>
    param(
        [Parameter(Mandatory)][string]$Question,
        [Parameter(Mandatory)][hashtable[]]$Option,
        [Parameter(Mandatory)]$Default,
        [string]$ConfigKey = ''
    )
    $label = { param($Value) ($Option | Where-Object { $_.Value -eq $Value } | Select-Object -First 1).Label }
    if ($Script:Unattended) {
        Write-SetupLogLine -Level 'ASK' -Message "$Question -- not asked (unattended)"
        Write-SetupLogLine -Level 'ANSWER' -Message "$Default -- $(& $label $Default) (unattended default)"
        return $Default
    }
    Assert-YurunaPromptable -Question $Question -ParameterName '-AnswerFile' -ConfigKey $ConfigKey
    $answerHint = if ($ConfigKey) { "set $ConfigKey in -AnswerFile" } else { 'provide -AnswerFile' }
    Write-SetupMessage ''
    Write-SetupMessage $Question
    for ($i = 0; $i -lt $Option.Count; $i++) {
        $marker = if ($Option[$i].Value -eq $Default) { ' (default)' } else { '' }
        Write-SetupMessage ("  [{0}] {1}{2}" -f ($i + 1), $Option[$i].Label, $marker)
    }
    while ($true) {
        $inputValue = Read-Host 'Choice'
        if ($null -eq $inputValue) {
            throw "Setup input is closed while asking '$Question'. Re-run interactively or $answerHint."
        }
        $answer = $inputValue.Trim()
        if (-not $answer) {
            Write-SetupLogLine -Level 'ANSWER' -Message "$Default -- $(& $label $Default) (Enter: default)"
            return $Default
        }
        $n = 0
        if ([int]::TryParse($answer, [ref]$n) -and $n -ge 1 -and $n -le $Option.Count) {
            Write-SetupLogLine -Level 'ANSWER' -Message "$($Option[$n - 1].Value) -- $($Option[$n - 1].Label) (typed: $answer)"
            return $Option[$n - 1].Value
        }
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_19cd199193631c68' -Arguments @{ count = "$($Option.Count)" })
    }
}

function Read-Text {
<#
.SYNOPSIS
    Resolve text while keeping a missing required answer at its own question.
.DESCRIPTION
    Enter accepts an existing nonempty default. A required field with no default
    must be answered before the next question is shown, so a recoverable omission
    cannot turn into a fatal configuration error at the end of the questionnaire.
#>
    param(
        [Parameter(Mandatory)][string]$Question,
        [string]$Default = '',
        [string]$ConfigKey = '',
        [switch]$Required
    )
    $requiredName = if ($ConfigKey) { $ConfigKey } else { $Question }
    if ($Script:Unattended) {
        Write-SetupLogLine -Level 'ASK' -Message "$Question -- not asked (unattended)"
        if ($Required -and [string]::IsNullOrWhiteSpace($Default)) {
            throw "$requiredName is required for unattended setup. Set it in -AnswerFile or configure it in config/current/test.config.yml before re-running."
        }
        Write-SetupLogLine -Level 'ANSWER' -Message "$Default (unattended default)"
        return $Default
    }
    Assert-YurunaPromptable -Question $Question -ParameterName '-AnswerFile' -ConfigKey $ConfigKey
    $answerHint = if ($ConfigKey) { "set $ConfigKey in -AnswerFile" } else { 'provide -AnswerFile' }
    $suffix = if ($Default) { " [$Default]" } else { '' }
    while ($true) {
        Write-SetupLogLine -Level 'ASK' -Message "$Question$suffix"
        $inputValue = Read-Host "$Question$suffix"
        if ($null -eq $inputValue) {
            throw "Setup input is closed while asking '$Question'. Re-run interactively or $answerHint."
        }
        $answer = $inputValue.Trim()
        $value = if ($answer) { $answer } else { $Default }
        if ($Required -and [string]::IsNullOrWhiteSpace($value)) {
            Write-SetupLogLine -Level 'ANSWER' -Message "'' (rejected: $requiredName is required)"
            Write-SetupMessage "$requiredName is required. Enter a value; a blank answer only keeps a nonempty default."
            continue
        }
        Write-SetupLogLine -Level 'ANSWER' -Message $(if ($answer) { "$answer (typed)" } else { "$(if ($Default) { $Default } else { "''" }) (Enter: default)" })
        return $value
    }
}

function Test-DashboardAlias {
<#
.SYNOPSIS
    Does the dashboard alias resolve to this proxy right now?
.DESCRIPTION
    Asked of the resolver rather than of a flag this run sets, so one answer
    covers all three ways the alias can be right: written a moment ago, already
    correct before the run started, or -- on a lab, where it is never published
    -- correctly absent. A flag would have to be set correctly on every one of
    those paths and read long after the step that set it.
.OUTPUTS
    [bool] $true when Name resolves to ProxyIp.
#>
    [OutputType([bool])]
    param(
        [AllowEmptyString()][string]$Name = '',
        [AllowEmptyString()][string]$ProxyIp = ''
    )
    if (-not $Name -or -not $ProxyIp) { return $false }
    # An unresolvable name throws rather than returning nothing, and "not
    # published" is an ordinary answer here, not a failure.
    $resolved = try { [System.Net.Dns]::GetHostAddresses($Name) } catch { @() }
    return (@($resolved | ForEach-Object { $_.IPAddressToString }) -contains $ProxyIp)
}

function Write-DashboardHint {
<#
.SYNOPSIS
    Where to look at what this run built, and when its service links go live.
.DESCRIPTION
    A run that ends "ready" tells the operator what it built but not where to
    look at it. The hosts dashboard is that place, and it is useful even on a
    standalone host -- it shows this machine and its extension services, which
    is exactly what someone re-running setup was trying to confirm.

    The second line is the one that prevents a support question. A service VM is
    created and started in under a minute, but its daemon does not exist until
    the guest has installed a Go toolchain and compiled it -- ten minutes to the
    better part of an hour. Until then the dashboard has a row for the service
    and no link on it, because the address a link needs comes from the daemon's
    own announce, and there is no daemon yet to announce. Nothing is wrong at
    that moment and nothing needs doing; saying so here is cheaper than an
    operator concluding the run half-failed and starting over.

    Gated on the proxy address alone, and not on whether a step failed: that
    address is READ FROM the proxy's own state, so having one means the proxy
    came up and Grafana is there to answer. A run that failed elsewhere is
    exactly when an operator wants to see what did come up.

    http, not https. Grafana in the proxy guest serves plain HTTP on :3000 --
    the aggregator is the service that uses TLS, on :9400 -- so an https link
    here would simply fail to connect.

    The alias is offered as the one to keep, and the address is still printed
    beside it. The name survives the cache VM being rebuilt onto a new DHCP
    lease, which is what makes it worth bookmarking; the address is what an
    operator needs the moment the name is the thing that is wrong, and having
    both on screen is the difference between diagnosing that and re-running
    setup to find out.
.PARAMETER AliasName
    The hosts-file name published for this dashboard, or empty when this run did
    not publish one -- a lab, or a standalone run whose alias step did not get
    that far. Never printed unpublished: a name nothing resolves reads as a
    broken install.
#>
    param(
        [AllowEmptyString()][string]$ProxyIp = '',
        [AllowEmptyString()][string]$AliasName = ''
    )
    if (-not $ProxyIp) { return }
    $path = '/d/yuruna-pool/yuruna-hosts'
    Write-SetupMessage ''
    if ($AliasName) {
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_b831671d51bb8258' -Arguments @{ aliasName = "${AliasName}"; path = "$path" })
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_977327e4a8e5b75a' -Arguments @{ proxyIp = "${ProxyIp}"; path = "$path" })
    } else {
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_748e4216448e7f0d' -Arguments @{ proxyIp = "${ProxyIp}"; path = "$path" })
    }
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_3d27e61ad4660394')
}

function Write-SetupReport {
    Write-SetupMessage ''
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_ccb71d2cb4689150')
    if ($Script:Done.Count -gt 0) {
        Write-SetupMessage 'Done:'
        foreach ($d in $Script:Done) { Write-SetupMessage "  - $d" }
    }
    if ($Script:Skipped.Count -gt 0) {
        Write-SetupMessage ''
        Write-SetupMessage 'Skipped:'
        foreach ($s in $Script:Skipped) { Write-SetupMessage "  - $s" }
    }
    # Printed, and not counted toward the exit code. A warning the closing report
    # never shows is a warning that scrolled past twenty minutes ago, which is how
    # a host settles into running permanently degraded while every run says it is
    # set up.
    if ($Script:Warned.Count -gt 0) {
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_bdbf233b751e53a0')
        foreach ($w in $Script:Warned) { Write-SetupMessage "  - $w" }
    }
    # Between Skipped and Failed, and never counted toward the exit code: a
    # blocked step is the CONSEQUENCE of a failure that is already in the Failed
    # list, so counting it again would report one broken thing as two.
    if ($Script:Blocked.Count -gt 0) {
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_6fd9ccb12f673bfb')
        foreach ($b in $Script:Blocked) { Write-SetupMessage "  - $b" }
    }
    if ($Script:Failed.Count -gt 0) {
        Write-SetupMessage ''
        Write-SetupMessage 'Failed:'
        foreach ($f in $Script:Failed) { Write-SetupMessage "  - $f" }
    }
    Write-SetupMessage '========'
    # Named on the console, not only in the file: the operator who needs the log
    # is the one whose run just failed, and they should not have to know where
    # this script keeps it.
    if ($Script:LogFile) { Write-SetupMessage "Log: $Script:LogFile" }
}

function Write-SetupPreview {
<#
.SYNOPSIS
    Show the ordered plan for a setup preview.
#>
    param([string]$SetupType, [string]$HostFolderName)
    Write-SetupMessage ''
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_a5d3784c19c2e8f7' -Arguments @{ setupType = "$SetupType"; hostFolderName = "$HostFolderName" })
    foreach ($p in $Script:Plan) { Write-SetupMessage "  $p" }
    Write-SetupMessage ''
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_5e3e34e68522ecb2')
    if ($Script:LogFile) { Write-SetupMessage "Log: $Script:LogFile" }
}

# --- REGION: Finish runner setup
function Invoke-SetupHostConfiguration {
    if (-not $WhatIfPreference) { Write-SetupMessage 'Enabling test automation...' }
    [void](Invoke-SetupStep -Name 'Configure host settings (Enable-TestAutomation -SkipPoolStorage)' -Action {
        # Setup owns storage, including the mounts made during worker enrollment.
        # Exit 2 means the host settings were applied with conditions still unmet.
        # Windows reports the conditions that remain after its own retries.
        # See https://yuruna.link/4213a0b3-01a9
        $hostSettingsArguments = @('-SkipPoolStorage')
        if ($IsWindows) { $hostSettingsArguments += '-ReportConditions' }
        $capturedOutput = @()
        $code = Invoke-RepoScript -Path (Join-Path $TestRoot 'lab/Enable-TestAutomation.ps1') `
            -Arguments $hostSettingsArguments -TolerateFailure -CapturedOutput ([ref]$capturedOutput)
        if ($code -eq 0) { return }

        $conditions = @(Get-SetupHostAutomationCondition -OutputLine $capturedOutput)
        $summary = if ($conditions.Count) { $conditions -join '. ' }
            elseif ($code -eq 2) { 'Some host conditions still need attention' }
            else { "Enable-TestAutomation.ps1 exited $code" }
        $summary += '. See the setup log.'
        if ($code -eq 2) {
            Add-UnmetCondition -Reason $summary
        } else {
            throw $summary
        }
    })
}

function Invoke-SetupConfigValidation {
    param([bool]$ExpectStorageConfigured)

    # The caller knows whether setup asked for shared storage.
    $gateArguments = @{
        TestRoot = $TestRoot
        ConfigPath = $ConfigPath
        CallerName = 'setup.ps1'
        ExpectStorageConfigured = $ExpectStorageConfigured
    }
    [void](Invoke-SetupStep -Name 'Validate the configuration (Test-Config gate)' -Action {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.ConfigPreflight.psm1')
        $gate = Invoke-ConfigGate @gateArguments
        # The gate's whole job is to describe this machine, so fold its transcript into the
        # log unconditionally and BEFORE the throw, at CHILD level. Control sequences come
        # off here too.
        # See https://yuruna.link/4213a0b3-01af
        foreach ($gateLine in @($gate.lines)) {
            $plain = ConvertTo-PlainLogText -Text "$gateLine"
            if ($plain.Trim()) { Write-SetupLogLine -Level 'CHILD' -Message "  $plain" }
        }
        foreach ($warningLine in $gate.warningLines) {
            if ($warningLine) { Write-SetupWarning $warningLine }
        }
        # Re-emitted as warnings: Invoke-SetupStep diverts the information stream into the run log, so the
        # reason would never reach the console below the banner. Warnings are not diverted.
        if ($gate.skipped) { throw 'Test-Config did not run. See the setup log.' }
        if (-not $gate.passed) {
            foreach ($failLine in @($gate.failureLines)) {
                $plainFail = ConvertTo-PlainLogText -Text "$failLine"
                if ($plainFail.Trim()) { Write-SetupWarning "  $plainFail" }
            }
            # Include the log path because the closing report repeats this detail
            # without the gate's console output.
            throw "Test-Config reported failures (exit $($gate.exitCode)) -- listed above, and in full in $Script:LogFile"
        }
    })
}

function Invoke-SetupFinalCheck {
    param([bool]$RunTests, [bool]$ExpectStorageConfigured)

    if ($Script:Failed.Count -gt 0) { return $false }
    $enableAutomation = $RunTests
    if ($RunTests -and -not $Script:Unattended -and -not $WhatIfPreference) {
        # Child scripts cannot prompt. This question belongs to setup and runs
        # before it starts the next captured child process.
        $childNonInteractive = $env:YURUNA_NONINTERACTIVE
        try {
            $env:YURUNA_NONINTERACTIVE = $setupEnvironment.NonInteractive
            $enableAutomation = Read-Choice -Question 'Run Enable-TestAutomation now?' -Default $false -ConfigKey 'setup.runTests' -Option @(
                @{ Label = (Format-YurunaOperatorMessage -Key 'automation.prompt_yes'); Value = $true }
                @{ Label = (Format-YurunaOperatorMessage -Key 'automation.prompt_no'); Value = $false }
            )
        } finally {
            $env:YURUNA_NONINTERACTIVE = $childNonInteractive
        }
    }
    if ($enableAutomation) { Invoke-SetupHostConfiguration }
    else { Add-SkippedStep -Description 'Configure host settings (automation declined or disabled)' }
    Invoke-SetupConfigValidation -ExpectStorageConfigured $ExpectStorageConfigured
    return $enableAutomation
}

function Write-SetupRunnerHandoff {
    param([bool]$AutomationEnabled)

    if (-not $AutomationEnabled -or $AnswerFile -or $WhatIfPreference -or
        $Script:Failed.Count -gt 0 -or $Script:Warned.Count -gt 0) { return }
    if ($ReportRunnerReady) { Exit-Setup $Script:RunnerReadyExitCode }
    Set-Location -LiteralPath $TestRoot
    Write-SetupMessage ''
    Write-SetupMessage 'pwsh -NoProfile -File ./Start-Runner.ps1'
}

# --- REGION: Preflight
Import-SetupModule (Join-Path $RepoRoot 'automation/Yuruna.HostRedirect.psm1')
# Yuruna.Common in its own right: Yuruna.HostRedirect imports it into its OWN
# session state, which does not put the helpers in reach of this script.
Import-SetupModule (Join-Path $RepoRoot 'automation/Yuruna.Common.psm1')
# Test.HostDetection directly: Yuruna.HostRedirect keeps its own
# Import-HostDetectionModule private, and Get-HostType / Get-HostFolder are what
# this needs.
Import-SetupModule (Join-Path $RepoRoot 'test/modules/Test.HostDetection.psm1')
$HostType = Get-HostType
if (-not $HostType) {
    Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_2beedb6fff0f94ac')
    Exit-Setup 1
}
$HostFolderName = (Get-HostFolder $HostType) -replace '^host[/\\]', ''

Write-SetupMessage ''
Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_2fbfbb8a667a9470' -Arguments @{ hostFolderName = "$HostFolderName" })
Write-SetupMessage "Repo: $RepoRoot"
if ($Script:LogFile) { Write-SetupMessage "Log:  $Script:LogFile" }

# macOS / Linux: refuse to run as root, BEFORE anything is written. A whole-run sudo
# breaks the result: every artifact lands under root's home, where the hypervisor,
# running as the operator, cannot reach it.
# See https://yuruna.link/4213a0b3-01b5
if (-not $IsWindows) {
    $uid = $null
    try { $uid = (& id -u 2>$null) } catch { Write-SetupVerbose "id -u probe: $($_.Exception.Message)" }
    if ("$uid".Trim() -eq '0') {
        $asUser = if ($env:SUDO_USER) { $env:SUDO_USER } else { 'your own account' }
        Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_09f0b1c12db44484' -Arguments @{ hOME = "$env:HOME"; asUser = "$asUser" })
        Exit-Setup 1
    }
}

# Windows: elevate ONCE, up front. Enable-TestAutomation and all three Start-*VM
# scripts each refuse without Administrator, so a non-elevated run would get
# four steps in and then fail on every one that matters.
if ($IsWindows) {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        if ($WhatIfPreference) {
            # A preview changes nothing, so it needs no elevation -- and
            # relaunching here would be worse than useless: Start-Process itself
            # honors -WhatIf, so the elevated run would never start and this
            # script would exit 0 as though the preview had succeeded.
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_f0cbbc50ffd86b13')
        } else {
            Write-SetupMessage ''
            Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_a34795a8608f486f')
            Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_9676f7771566a233')
            $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-ReportRunnerReady')
            if ($Script:Rebuild) { $relaunchArgs += '-Rebuild' }
            if ($AnswerFile) { $relaunchArgs += @('-AnswerFile', (Resolve-Path -LiteralPath $AnswerFile).Path) }
            # The elevated run continues this log rather than opening its own, so the record stays under the
            # name the operator started with. The path is passed as an argument: the RunAs process is created
            # by the AppInfo service, which does not reliably carry the parent's environment.
            if ($Script:LogFile) { $relaunchArgs += @('-LogPath', $Script:LogFile) }
            # The level travels as an argument for the same reason the log path
            # does: RunAs builds the process through the AppInfo service, so the
            # $env:YURUNA_LOG_LEVEL this run published does not reliably reach
            # it. Resolved rather than $logLevel verbatim, so a level that came
            # from test.config.yml survives the elevation too.
            $relaunchArgs += @('-logLevel', $EffectiveLogLevel)
            try {
                # -Confirm:$false so an ambient $ConfirmPreference cannot turn the
                # relaunch into a prompt that the elevated child never sees.
                $proc = Start-Process -FilePath (Get-CurrentPwshPath) -ArgumentList $relaunchArgs -Verb RunAs -PassThru -Wait -Confirm:$false
                if (-not $proc) { throw 'the elevated process did not start' }
                Write-SetupLogLine -Level 'NOTE' -Message 'the elevated run''s record is the block above, in this same file'
                if ($proc.ExitCode -eq $Script:RunnerReadyExitCode) {
                    Write-SetupRunnerHandoff -AutomationEnabled $true
                    Exit-Setup 0
                }
                Exit-Setup ([int]$proc.ExitCode)
            } catch {
                Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_a2a19cf79b334375' -Arguments @{ message = "$($_.Exception.Message)"; pSCommandPath = "$PSCommandPath" })
                Exit-Setup 1
            }
        }
    }
}

# --- REGION: Answers
$Script:Unattended = [bool]$AnswerFile
$answers = $null
if ($AnswerFile) {
    if (-not (Test-Path -LiteralPath $AnswerFile)) {
        Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_58ff80ccf6e0d414' -Arguments @{ answerFile = "$AnswerFile" })
        Exit-Setup 1
    }
    Import-YamlModule
    try {
        $answers = Get-YurunaConfigContent -Id 'setup-answers:input' -Path $AnswerFile -RepoRoot $RepoRoot -ThrowOnError
    } catch {
        if ($_.Exception.Message -like '*does not contain a mapping.') {
            Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_844deaf41917277b' -Arguments @{ answerFile = "$AnswerFile" })
        } else {
            Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_c684c661d5615781' -Arguments @{ answerFile = "$AnswerFile"; message = "$($_.Exception.Message)" })
        }
        Exit-Setup 1
    }
    # A mistyped SECTION takes every key under it with it, silently, and the run
    # then proceeds on defaults that look deliberate in the log. Warned rather
    # than refused: a file carrying an extra section for another tool is the
    # operator's business.
    $knownSections = @('setup', 'storage', 'lab', 'syzygy')
    $strays = @($answers.Keys | Where-Object { $_ -notin $knownSections })
    if ($strays.Count -gt 0) {
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_9ee6bb00d3a4a86f' -Arguments @{ answerFile = "$AnswerFile"; join = "$($strays -join ', ')"; join2 = "$($knownSections -join ', ')" })
    }
}

function Get-Answer {
<#
.SYNOPSIS
    One value from the answer file by 'section.key' path, or $null.
#>
    param([Parameter(Mandatory)][string]$Path)
    if (-not $answers) { return $null }
    $node = $answers
    foreach ($part in ($Path -split '\.')) {
        if ($node -isnot [System.Collections.IDictionary] -or -not $node.Contains($part)) { return $null }
        $node = $node[$part]
    }
    return $node
}

function Get-DecisionSource {
<#
.SYNOPSIS
    How a resolved answer was arrived at, for the log.
.DESCRIPTION
    Three outcomes and they are not interchangeable: the operator supplied it,
    the operator was asked, or nobody chose it and the script's own default
    stood. The last one is the one worth being able to find later.
#>
    param([Parameter(Mandatory)][bool]$FromAnswerFile)
    if ($FromAnswerFile) { return 'answer file' }
    if ($Script:Unattended) { return 'default -- absent from the answer file' }
    return 'asked'
}

$setupType = Get-Answer 'setup.type'
$setupTypeSource = Get-DecisionSource -FromAnswerFile ([bool]$setupType)
if (-not $setupType) {
    $joinSyzygy = -not $Script:Unattended -and (Read-Choice -Question 'Join lab with Syzygy server?' -Default $false -ConfigKey 'setup.type' -Option @(
        @{ Label = (Format-YurunaOperatorMessage -Key 'automation.prompt_yes'); Value = $true }
        @{ Label = (Format-YurunaOperatorMessage -Key 'automation.prompt_no'); Value = $false }
    ))
    if ($joinSyzygy) {
        $setupType = 'worker'
    } else {
        $setupType = Read-Choice -Question 'What are you setting up?' -Default 'standalone' -ConfigKey 'setup.type' -Option @(
            @{ Label = 'Standalone host -- one machine that runs tests by itself'; Value = 'standalone' }
            @{ Label = 'Lab -- a beacon other machines join (shared storage + services + a pool)'; Value = 'lab' }
        )
    }
}
if ($setupType -notin @('standalone', 'lab', 'worker')) {
    Write-SetupError (Format-YurunaOperatorMessage -Key 'automation.operator_df08720fd08e0df4' -Arguments @{ setupType = "$setupType" })
    Exit-Setup 1
}
$isLab = ($setupType -eq 'lab')
$isWorker = ($setupType -eq 'worker')
$elevationReason = @(
    'host settings -- display sleep, screen lock, power management',
    $(if ($isWorker) { 'reading and retiring this machine''s own SMB shares, then mounting the Syzygy SMB shares' }
      else { 'local SMB shares and their mount points, when storage lives on this machine' }),
    'the hosts-file aliases that point ypool-nas / ystash-nas at this machine or at the NAS',
    'clearing state a previous sudo run left behind'
)
$syzygyAddress = ''
$syzygyLab = $null
$retireLocalServices = $false
if ($isWorker) {
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.SyzygyDiscovery.psm1')
    $syzygyAddress = [string](Get-Answer 'syzygy.address')
    if (-not $syzygyAddress -and -not $Script:Unattended) {
        $syzygyAddress = Read-Text -Question "Syzygy $(Get-YurunaSyzygyDashboardLabel)" -Required -ConfigKey 'syzygy.address'
    }
    $syzygyAddress = Resolve-YurunaSyzygyDashboardAddress -Address $syzygyAddress
    $retirementAnswer = Get-Answer 'syzygy.retireLocalServices'
    $workerProblems = @(Test-SetupAnswerSet -SetupType 'worker' -SyzygyAddress $syzygyAddress -RetireLocalServices $retirementAnswer)
    if ($workerProblems.Count) {
        foreach ($problem in $workerProblems) { Write-SetupError $problem }
        Exit-Setup 1
    }
    $retireLocalServices = $retirementAnswer -eq $true
    if (-not $WhatIfPreference) {
        try {
            Write-SetupMessage 'Retrieving configuration from the Syzygy lab...'
            Import-SetupModule (Join-Path $TestRoot 'modules/Test.SyzygyWorker.psm1')
            $syzygyLab = Get-YurunaSyzygyLab -Address $syzygyAddress
            # Asked here, before the conversion probe, because on macOS that
            # probe reads the share list with sudo: the run's one ask has to be
            # the explained one, not a bare prompt from inside a probe.
            $Script:ElevationOk = Initialize-SetupElevation -Reason $elevationReason -QuestionsFollow
            if ($Script:ElevationOk) { Start-SudoKeepAlive }
            $conversion = Get-YurunaSyzygyConversionState -RepoRoot $RepoRoot -HostType $HostType
        } catch {
            Write-SetupError "Syzygy worker discovery failed. $($_.Exception.Message)"
            Exit-Setup 1
        }
        if ($conversion.RequiresConsent) {
            if ($conversion.ServiceVMs.Count) { Write-SetupMessage "Service VMs to retire: $($conversion.ServiceVMs -join ', ')" }
            if ($conversion.Shares.Count) { Write-SetupMessage "SMB shares to withdraw: $($conversion.Shares -join ', ')" }
            if (-not $Script:Unattended) {
                $retireLocalServices = Read-Choice -Question 'Convert this host and retire its local service VMs and SMB shares?' `
                    -Default $false -ConfigKey 'syzygy.retireLocalServices' -Option @(
                        @{ Label = 'Yes -- convert this host to a pool worker'; Value = $true }
                        @{ Label = 'No -- cancel the join'; Value = $false }
                    )
            }
            if (-not $retireLocalServices) {
                Write-SetupError 'The join requires retirement of local services. Confirm conversion interactively or authorize it with syzygy.retireLocalServices in the answer file.'
                Exit-Setup 1
            }
        }
    }
}

$runTestsAnswer = Get-Answer 'setup.runTests'
$runTestsSource = if ($isWorker -and $null -eq $runTestsAnswer) { 'pool worker default' } else { Get-DecisionSource -FromAnswerFile ($null -ne $runTestsAnswer) }
$runTests = if ($null -ne $runTestsAnswer) {
    if ($runTestsAnswer -is [bool]) { $runTestsAnswer }
    elseif ([string]$runTestsAnswer -match '^(?i:true|yes|on|1)$') { $true }
    elseif ([string]$runTestsAnswer -match '^(?i:false|no|off|0)$') { $false }
    else { throw "setup.runTests must be a boolean or yes/no value." }
} elseif ($isWorker) {
    $true
} else {
    (Read-Choice -Question 'Should this machine run tests itself?' -Default $true -ConfigKey 'setup.runTests' -Option @(
        @{ Label = 'Yes -- configure host settings (display sleep, screen lock, firewall)'; Value = $true }
        @{ Label = 'No -- this machine only hosts services'; Value = $false }
    ))
}

$projectUrl = Get-Answer 'setup.projectUrl'
$projectUrlFromAnswer = ($null -ne $projectUrl)
$projectUrlSource = if ($projectUrlFromAnswer) { 'answer file' }
                    elseif ($isWorker) { 'this host or its pool assignment' }
                    else { 'script default -- never asked' }
if (-not $projectUrlFromAnswer -and -not $isWorker) { $projectUrl = $DefaultProjectUrl }

$storageKind = if ($isWorker) { 'syzygy' } else { Get-Answer 'storage.kind' }
$storageKindSource = if ($isWorker) { 'Syzygy lab' } else { Get-DecisionSource -FromAnswerFile ([bool]$storageKind) }
if (-not $storageKind) {
    $storageOptions = @(
        @{ Label = 'This machine -- stand up local SMB shares here (New-LocalLabStorage)'; Value = 'local' }
        @{ Label = 'An existing NAS share'; Value = 'nas' }
    )
    # 'none' is standalone-only: a lab without shared storage is not a lab -- the
    # stash service and the pool configuration store both live on it.
    if (-not $isLab) { $storageOptions += @{ Label = 'None -- skip shared storage and the stash service'; Value = 'none' } }
    $storageKind = Read-Choice -Question 'Where should pool and stash storage live?' `
        -Default $(if ($isLab) { 'nas' } else { 'local' }) -ConfigKey 'storage.kind' -Option $storageOptions
}

$storageNetworkPath = [string](Get-Answer 'storage.networkPath')
$storageNetworkUser = [string](Get-Answer 'storage.networkUser')
$storageStashNetworkPath = [string](Get-Answer 'storage.stashStorageNetworkPath')
$storageStashNetworkUser = [string](Get-Answer 'storage.stashStorageNetworkUser')
# Captured before the prompts below, which overwrite the values with what the
# operator types -- after them there is no telling the two sources apart.
$storageNetworkFromFile = [bool]$storageNetworkPath
$storageStashNetworkFromFile = [bool]$storageStashNetworkPath
$nasStorageTiers = @()
if ($storageKind -eq 'nas') {
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.ConfigServiceSync.psm1')
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.LabStorageSetup.psm1')
    $existingSetupConfig = if (Test-Path -LiteralPath $ConfigPath) { Get-YurunaConfigContent -Id test-config -Path $ConfigPath -NoCache } else { $null }
    $nasDefaults = @(Resolve-LabNasStorageTier -Config $existingSetupConfig -HostType $HostType)
    # Enter at a share question takes the share shown. An unattended run is
    # shown nothing, so it still refuses a share nobody named rather than
    # mounting the conventional one.
    $poolShareDefault = if ($nasDefaults[0].NetworkPath) { $nasDefaults[0].NetworkPath } elseif (-not $Script:Unattended) { '//ypool-nas/work/yuruna.pool' } else { '' }
    $stashShareDefault = if ($nasDefaults[1].NetworkPath) { $nasDefaults[1].NetworkPath } elseif (-not $Script:Unattended) { '//ystash-nas/work/yuruna.stash' } else { '' }
    if (-not $storageNetworkPath) { $storageNetworkPath = Read-Text -Question 'NAS share for the pool' -Default $poolShareDefault -Required -ConfigKey 'storage.networkPath' }
    if (-not $storageNetworkUser) { $storageNetworkUser = Read-Text -Question 'Pool NAS account' -Default $(if ($nasDefaults[0].NetworkUser) { $nasDefaults[0].NetworkUser } else { 'yuruna-pool' }) -Required -ConfigKey 'storage.networkUser' }
    if (-not $storageStashNetworkPath) {
        Write-SetupMessage 'The stash needs its own existing NAS share. It may be on the same NAS as the pool; enter its actual share path, or press Enter to keep the one shown.'
        $storageStashNetworkPath = Read-Text -Question 'NAS share for the stash' -Default $stashShareDefault -Required -ConfigKey 'storage.stashStorageNetworkPath'
    }
    if (-not $storageStashNetworkUser) { $storageStashNetworkUser = Read-Text -Question 'Stash NAS account' -Default $(if ($nasDefaults[1].NetworkUser) { $nasDefaults[1].NetworkUser } else { 'yuruna-stash' }) -Required -ConfigKey 'storage.stashStorageNetworkUser' }
    $nasStorageTiers = @(Resolve-LabNasStorageTier -Config $existingSetupConfig -HostType $HostType `
        -NetworkPath $storageNetworkPath -NetworkUser $storageNetworkUser `
        -StashNetworkPath $storageStashNetworkPath -StashNetworkUser $storageStashNetworkUser)
}

# Resolved BEFORE the storage root, because whether the root is needed at all
# depends on it: a NAS run that is allowed to fall back to local shares runs the
# same child, with the same argv, as a run that chose local outright.
$storageOnFailure = [string](Get-Answer 'storage.onFailure')
$storageOnFailureSource = if ($storageOnFailure) { 'answer file' } else { 'default -- never asked' }
if (-not $storageOnFailure) { $storageOnFailure = 'stop' }

# Where local shares live. Settled here rather than in New-LocalLabStorage: that
# script runs as a child with its stdin closed, so the question it would ask
# reaches nobody. Not asked either -- the platform convention is the answer for
# every machine that has not said otherwise, and an operator who wants a
# different one says so with storage.localRoot in an answer file.
$storageLocalRoot = [string](Get-Answer 'storage.localRoot')
$localRootFromFile = [bool]$storageLocalRoot
if ($storageKind -eq 'local' -and -not $storageLocalRoot) {
    $storageLocalRoot = Resolve-LocalStorageRoot -Unattended $Script:Unattended
}
if (-not $storageLocalRoot -and $storageKind -eq 'nas' -and $storageOnFailure -eq 'local' -and $Script:Unattended) {
    Write-SetupWarning ("storage.onFailure is 'local' but storage.localRoot is not set. A NAS that mounts never needs it; " +
                        'an unreachable one would stop here instead of falling back. Add the key to cover both.')
}

$labName = ''
$labNameSource = ''
if ($isLab) {
    $labName = [string](Get-Answer 'lab.name')
    $labNameSource = Get-DecisionSource -FromAnswerFile ([bool]$labName)
    if (-not $labName) { $labName = Read-Text -Question 'Lab beacon name' -Default ([Environment]::MachineName.ToLowerInvariant()) -ConfigKey 'lab.name' }
}
# The Syzygy's pool is NOT asked about and has no answer-file key: a lab with no pool
# is one no host can be enrolled into, so it is derived at the end of the run from the
# storage this run configured. The obsolete lab.createDefaultPool key is ignored.
# See https://yuruna.link/4213a0b3-01a6
if ($isLab -and $null -ne (Get-Answer 'lab.createDefaultPool')) {
    Write-SetupWarning ("lab.createDefaultPool in the answer file is obsolete and was ignored: the lab's Syzygy pool is now " +
                        'always ensured from the configured pool storage. Remove the key to silence this.')
}

# The resolved questionnaire, in one block, before any of it is acted on. The
# inline ANSWER lines above record each exchange as it happened; this records
# what the run is about to DO, which is what a later reader compares the machine
# against.
Write-SetupLogLine -Level 'PLAN' -Message 'Resolved answers:'
Add-SetupDecision -Name 'setup.type'              -Value $setupType          -Source $setupTypeSource
Add-SetupDecision -Name 'setup.runTests'          -Value $runTests           -Source $runTestsSource
Add-SetupDecision -Name 'setup.projectUrl'        -Value $projectUrl         -Source $projectUrlSource
Add-SetupDecision -Name 'storage.kind'            -Value $storageKind        -Source $storageKindSource
# Where the value came FROM is the whole point of this line: a silent default
# nobody records is how a machine ends up with its storage somewhere the
# operator never chose, and no way to find out when. It must never name
# New-LocalLabStorage as the asker either -- under Invoke-RepoScript that child
# cannot ask, in either mode.
$localRootSource = if ($localRootFromFile) { 'answer file' }
                   elseif ($storageLocalRoot -and $Script:StorageRootSource) { $Script:StorageRootSource }
                   elseif ($storageLocalRoot) { 'platform convention -- not asked' }
                   elseif ($storageKind -eq 'local') { 'not set -- the run will stop naming the key' }
                   else { "not needed -- storage.kind is '$storageKind'" }
# 'asked' is a claim, and it is only true where the questions are reachable: the
# NAS pair is never put to an operator who chose local or no storage at all.
$networkSource = if ($storageKind -ne 'nas') { "not asked -- storage.kind is '$storageKind'" }
                 else { Get-DecisionSource -FromAnswerFile $storageNetworkFromFile }
Add-SetupDecision -Name 'storage.localRoot'       -Value $storageLocalRoot   -Source $localRootSource
Add-SetupDecision -Name 'storage.networkPath'     -Value $storageNetworkPath -Source $networkSource
Add-SetupDecision -Name 'storage.networkUser'     -Value $storageNetworkUser -Source $networkSource
$stashNetworkSource = if ($storageKind -ne 'nas') { "not asked -- storage.kind is '$storageKind'" }
                      else { Get-DecisionSource -FromAnswerFile $storageStashNetworkFromFile }
Add-SetupDecision -Name 'storage.stashStorageNetworkPath' -Value $storageStashNetworkPath -Source $stashNetworkSource
Add-SetupDecision -Name 'storage.stashStorageNetworkUser' -Value $storageStashNetworkUser -Source $stashNetworkSource
Add-SetupDecision -Name 'storage.onFailure'       -Value $storageOnFailure   -Source $storageOnFailureSource
if ($isLab) {
    Add-SetupDecision -Name 'lab.name'              -Value $labName -Source $labNameSource
    Add-SetupDecision -Name 'lab pool'              -Value 'ensure syzygy-<host type>-<suffix>' -Source 'always -- derived from the configured pool storage'
}
if ($isWorker) {
    Add-SetupDecision -Name 'syzygy.address' -Value $syzygyAddress -Source (Get-DecisionSource -FromAnswerFile $Script:Unattended)
    Add-SetupDecision -Name 'syzygy.retireLocalServices' -Value $retireLocalServices -Source (Get-DecisionSource -FromAnswerFile ($null -ne $retirementAnswer))
    if ($syzygyLab) {
        if ($syzygyLab.DownloadAgentBaseUrl) {
            Add-SetupDecision -Name 'Download agent' -Value $syzygyLab.DownloadAgentBaseUrl -Source 'Syzygy service registry'
        } else { Write-SetupWarning 'Syzygy has no reachable download agent. This host can join and discover the agent when it is available.' }
        Add-SetupDecision -Name 'Configuration reference' -Value $syzygyLab.ReferenceBaseUrl -Source 'Syzygy host registry'
    }
}

# The whole answer set, checked once, before a single byte of this machine has
# changed. A run that cannot finish should refuse here and name the key, not
# discover the gap inside the storage step -- by which point an unattended run
# has rewritten the hosts file and paid for a multi-minute proxy build.
$answerProblems = @(Test-SetupAnswerSet -SetupType $setupType -StorageKind $storageKind `
    -LocalRoot $storageLocalRoot -NetworkPath $storageNetworkPath -NetworkUser $storageNetworkUser `
    -StashNetworkPath $storageStashNetworkPath -StashNetworkUser $storageStashNetworkUser `
    -OnFailure $storageOnFailure -LabName $labName -SyzygyAddress $syzygyAddress -RetireLocalServices $retireLocalServices)
if ($answerProblems.Count -gt 0) {
    foreach ($problem in $answerProblems) { Write-SetupError $problem }
    if ($AnswerFile) { Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_86ef52add548f1a6' -Arguments @{ answerFile = "$AnswerFile" }) }
    Exit-Setup 1
}

# The disclosure moves with the decision. New-LocalLabStorage prints this itself
# before its own confirmation, and setup answers that confirmation on the
# operator's behalf (see Get-LocalLabStorageArgument) -- so the enumeration has
# to exist where the consent is actually taken, which is the question above.
if ($storageKind -eq 'local') {
    Write-SetupMessage ''
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_fecdb825feac6c33' -Arguments @{ storageLocalRoot = "$storageLocalRoot" })
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_bf62fc801f72e42d')
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_06024f72c4a294e2')
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_11dfac53e0602112')
}

# --- REGION: Root-artifact scan
# What a previous `sudo` run left behind, found and asked about. Read-only here; the
# chown / umount / kill that acts on these answers is a step further down. The asking
# has to happen HERE, above the sentence that promises nothing else will ask: inside a
# step the question would go to the log, leaving a bare prompt.
# See https://yuruna.link/4213a0b3-01a7
$Script:RootArtifactPorts = @(8080, 8443)
$Script:RootArtifactFound = @()
$Script:RootArtifactClear = @()
if (-not $IsWindows -and -not $WhatIfPreference) {
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.RootArtifact.psm1')
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.PortOwner.psm1')
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
    # The CONFIGURED ports, so a checkout moved off the defaults is not checked
    # against ports it never uses.
    try {
        if (Test-Path -LiteralPath $ConfigPath) {
            $cfg = Get-YurunaConfigContent -Id test-config -Path $ConfigPath -NoCache
            $hostServicePort = Get-TestConfigValue -Config $cfg -Path 'hostService.port'
            $configPort = Get-TestConfigValue -Config $cfg -Path 'configService.port'
            $Script:RootArtifactPorts = @($(if ($hostServicePort) { [int]$hostServicePort } else { 8080 }),
                                          $(if ($configPort) { [int]$configPort } else { 8443 }))
        }
    } catch { Write-SetupVerbose "service-port read for the root sweep: $($_.Exception.Message)" }

    $Script:RootArtifactFound = @(Get-YurunaRootArtifact -RepoRoot $RepoRoot -Port $Script:RootArtifactPorts)
    if ($Script:RootArtifactFound.Count -gt 0) {
        Write-YurunaRootArtifactReport -Artifact $Script:RootArtifactFound
        foreach ($artifact in $Script:RootArtifactFound) {
            Write-SetupLogLine -Level 'ROOT' -Message "$($artifact.Kind): $($artifact.Summary)"
        }
        # An answer file is consent to a setup, not to reaching into another
        # account's processes and files, so an unattended run clears nothing. The
        # step below turns that into a stop or a warning depending on whether what
        # was found actually blocks this run.
        if (-not $Script:Unattended) {
            foreach ($artifact in $Script:RootArtifactFound) {
                $question = '  {0} -- {1}?' -f $artifact.Summary, $(if ($artifact.Blocking) { 'Clear it now' } else { 'Remove it now' })
                $choice = Read-Choice -Question $question -Default $true -Option @(
                    @{ Label = 'Yes -- run the commands above with sudo (you may be prompted for your password)'; Value = $true }
                    @{ Label = 'No -- leave it and continue'; Value = $false }
                )
                if ($choice) { $Script:RootArtifactClear += $artifact }
            }
        }
    }
}

# --- REGION: 0. One authorization, then nothing may ask again
# The last point at which the operator still owns the terminal. Every step below
# runs with its output captured into the run log, and a prompt raised under
# capture is invisible: the question goes to a file while stdin stays the
# keyboard, so the run waits forever for a keystroke nobody knows to press. The
# credential is taken here, once, and the contract that forbids any later
# question is published into the environment every child inherits.
try {
$nasCredentialError = ''
if ($storageKind -eq 'nas' -and -not $WhatIfPreference) {
    try {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Extension.psm1')
        $null = @(Import-Extension -Area 'authentication' -RequireSingle)
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Lab.psm1')
        Initialize-LabNasCredential -Tier $nasStorageTiers -Unattended $Script:Unattended -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail}
    } catch {
        # Credential preparation belongs to the NAS attempt. Deferring its
        # failure lets the operator's existing stop/local policy decide what
        # follows, just as it does for an unreachable share.
        $nasCredentialError = $_.Exception.Message
        Write-SetupWarning $nasCredentialError
    }
}
# The service VMs mount the shares at the address this machine resolves for the
# NAS name, so a name it does not resolve is asked for here, while the terminal
# is still the operator's; the mount step writes it to the hosts file. Like the
# credential, a failure is left for storage.onFailure to decide.
$nasAddressError = ''
$nasAddresses = [ordered]@{}
if ($storageKind -eq 'nas' -and -not $WhatIfPreference) {
    try { $nasAddresses = Read-LabNasAddress -Tier $nasStorageTiers -Unattended $Script:Unattended }
    catch {
        $nasAddressError = $_.Exception.Message
        Write-SetupWarning $nasAddressError
    }
}
if (-not $WhatIfPreference) {
    $Script:ElevationOk = Initialize-SetupElevation -Reason $elevationReason
    if ($Script:ElevationOk) { Start-SudoKeepAlive }
    # Published AFTER the prime so the prime itself is allowed to ask. From here
    # on Initialize-SudoCache declines silently and Invoke-YurunaSudo adds -n, so
    # a root operation that cannot proceed fails fast and says so instead of
    # stalling on a password prompt no one can see.
    $env:YURUNA_NONINTERACTIVE = '1'
    if ($Script:ElevationOk) { $env:YURUNA_SUDO_PRIMED = '1' }
    Write-SetupMessage ''
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_95bd2668cfa67b2b')
}

# --- REGION: 1. Preflight checks
if (-not $isWorker) {
    [void](Invoke-SetupStep -Name 'Preflight: network subnet connectivity check' -Critical -Action {
        if (-not (Test-NetworkSubnetConnectivity)) {
            throw "Machine network firewall rules restrict outbound /24 subnet traffic. Adjust firewall rules and re-run setup."
        }
    })
}

# This is the one place a missing hypervisor can stop the run cheaply and
# legibly. Without the probe the run gets through host settings, storage, the
# hosts aliases and the proxy teardown before dying inside a child -- having
# already rewritten /etc/hosts and wiped the machine-wide proxy configuration.
# Get-HostType only WARNS about the same conditions, because it is also called
# by the bootstrapper's own fresh-machine paths, so the hard check belongs here.
[void](Invoke-SetupStep -Name 'Preflight: pwsh, hypervisor, powershell-yaml, disk and memory headroom' -Critical -Action {
    $bootstrap = "Run the bootstrapper first: install/$HostFolderName.*"
    # pwsh is running this, so its presence is not in question -- the version is.
    # A child pwsh resolved from PATH can be a different, older build than the one
    # the operator started, and every step after this runs in one.
    $childPwsh = Get-CurrentPwshPath
    if (-not $childPwsh -or -not (Test-Path -LiteralPath $childPwsh)) {
        throw "the pwsh executable running this script could not be located, so no step could start a child. $bootstrap"
    }
    Write-SetupDetail "child pwsh: $childPwsh ($($PSVersionTable.PSVersion))"
    if ($IsMacOS) {
        if (-not (Test-Path -LiteralPath '/Applications/UTM.app')) {
            throw "UTM is not installed at /Applications/UTM.app; every VM step needs it. $bootstrap"
        }
        # utmctl ships INSIDE the app bundle, so an installed UTM whose bundle is
        # not on PATH fails minutes later at the first VM operation.
        if (-not (Get-Command utmctl -ErrorAction SilentlyContinue) -and
            -not (Test-Path -LiteralPath '/Applications/UTM.app/Contents/MacOS/utmctl')) {
            throw "UTM is installed but utmctl was not found on PATH or in the app bundle. $bootstrap"
        }
    } elseif ($IsWindows) {
        if (-not (Get-Service -Name vmms -ErrorAction SilentlyContinue)) {
            throw "the Hyper-V management service (vmms) is not present; every VM step needs it. $bootstrap"
        }
    } elseif ($IsLinux) {
        if (-not (Test-Path -LiteralPath '/dev/kvm')) {
            throw "/dev/kvm is missing (kvm module not loaded, or VT-x/SVM disabled in firmware). $bootstrap"
        }
        if (-not (Get-Command virsh -ErrorAction SilentlyContinue)) {
            throw "virsh is not on PATH; every VM step needs libvirt. $bootstrap"
        }
    }
    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw "powershell-yaml is not installed. $bootstrap"
    }
    $home_ = if ($env:HOME) { $env:HOME } else { $env:USERPROFILE }
    Write-SetupDiskHeadroom -Path $home_ -IncludeServices:(-not $isWorker) -IncludeTestGuests:$runTests
    # After the powershell-yaml check above, which is what reading test.config.yml
    # for the download-agent decision depends on.
    if (-not $isWorker) { Write-SetupMemoryHeadroom -StorageKind $storageKind -Lab:$isLab }
    Write-SetupDetail "host type: $HostType"
})

# --- REGION: 1b. Root-artifact clearing
# What a previous `sudo` run left behind, cleared BEFORE anything is written: two of
# the things this finds are what make the writing fail. Only the acting half is here;
# the scan and the questions ran above.
# See https://yuruna.link/4213a0b3-01a8
if (-not $IsWindows) {
    [void](Invoke-SetupStep -Name 'Check for state left behind by a previous sudo run' -Critical -Action {
        if ($Script:RootArtifactFound.Count -eq 0) {
            Write-SetupDetail 'no root-owned yuruna state on this machine.'
            return
        }
        if ($Script:Unattended) {
            $blocking = @($Script:RootArtifactFound | Where-Object { $_.Blocking })
            if ($blocking.Count -eq 0) {
                Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_58e0bb2082b9b937')
                return
            }
            throw ("$($blocking.Count) root-owned leftover(s) block this run and an unattended run will not clear them " +
                   '(that means chown / umount / kill against another account). Run the commands listed above, or re-run ' +
                   'this script interactively to be asked about each one.')
        }

        foreach ($artifact in $Script:RootArtifactClear) {
            # -Confirm:$false: the question already asked IS the confirmation, and
            # the function's ConfirmImpact High would otherwise ask a second time
            # for the same decision -- from inside a step, where nobody sees it.
            if (Clear-YurunaRootArtifact -Artifact $artifact -Confirm:$false) {
                Write-SetupDetail "cleared: $($artifact.Summary)"
            } else {
                Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_b31e13c9f6666800' -Arguments @{ summary = "$($artifact.Summary)" })
            }
        }

        # Re-scan rather than trusting the clear results: an unmount that reported
        # success can still leave the point busy, and the question that matters is
        # what the machine looks like NOW.
        $left = @(Get-YurunaRootArtifact -RepoRoot $RepoRoot -Port $Script:RootArtifactPorts | Where-Object { $_.Blocking })
        if ($left.Count -gt 0) {
            throw ("$($left.Count) root-owned leftover(s) still block this run: " +
                   "$(($left | ForEach-Object { $_.Summary }) -join '; '). Clear them with the commands listed above and re-run.")
        }
    })
}

# --- REGION: 2. Config
[void](Invoke-SetupStep -Name 'Create or refresh test.config.yml from the template' -Critical -AlreadyDone {
    # NAS answers must reach the file even when no project URL was supplied.
    # Other runs are already configured when the file exists and no URL changed.
    (Test-Path -LiteralPath $ConfigPath) -and -not $projectUrl -and $storageKind -ne 'nas'
} -Action {
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.ConfigSync.psm1')
    $template = Get-YurunaConfigPath -Id test-config -RepoRoot $RepoRoot -Template
    if (Test-Path -LiteralPath $template) {
        if (-not $isWorker -or -not (Test-Path -LiteralPath $ConfigPath)) {
            $reconciliation = Update-YurunaConfigDocument -Id test-config -Path $ConfigPath -RepoRoot $RepoRoot -Writer 'setup' -Confirm:$false
            if ($reconciliation.Removed.Count -gt 0) {
                Add-UnmetCondition -Reason (Format-YurunaOperatorMessage -Key 'runner.config_reconciliation_dropped' -Arguments @{
                    keys = $reconciliation.Removed -join ', '
                    previousPath = $reconciliation.PreviousPath
                })
            }
        }
    } elseif (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "neither $ConfigPath nor its template ($template) exists"
    }
    if ($projectUrl) {
        [void](Set-SetupProjectUrl -ConfigPath $ConfigPath -ProjectUrl $projectUrl -FromAnswerFile:$projectUrlFromAnswer)
    }
    if ($storageKind -eq 'nas') {
        [void](Set-LabNasStorageConfig -ConfigPath $ConfigPath -RepoRoot $RepoRoot -Tier $nasStorageTiers -Report ${function:Write-SetupMessage} -Confirm:$false)
    }
})

# --- REGION: 3. Folders
[void](Invoke-SetupStep -Name 'Create the image, VM, log and runtime folders' -Action {
    $base = if ($env:HOME) { $env:HOME } else { $env:USERPROFILE }
    # The VM root is per-platform and the step name is not. macOS keeps guest
    # bundles under 'guest.nosync' -- the suffix is what keeps multi-gigabyte VM
    # disks out of iCloud sync -- so creating the Linux 'vms' directory there
    # leaves an empty folder that nothing ever writes to, inside a synced tree,
    # and invites an operator to fill it by hand.
    $vmRoot = if ($IsMacOS) { 'yuruna/guest.nosync' } else { 'yuruna/vms' }
    foreach ($d in @(
        (Join-Path $base 'yuruna/image'),
        (Join-Path $base $vmRoot),
        (Join-Path $TestRoot 'status/log'),
        (Join-Path $TestRoot 'status/runtime')
    )) {
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    }
})

# --- REGION: 4. Host settings
# Local service VMs need their virtualization services before provisioning.
if (-not $isWorker) {
    if ($runTests) { Invoke-SetupHostConfiguration }
    else { Add-SkippedStep -Description 'Host settings (this machine was declared services-only)' }
}

# --- REGION: 4b. Join an existing Syzygy lab -- worker
# The lab serves its storage and services. Finish the worker against the joined configuration.
if ($isWorker) {
    [void](Invoke-SetupStep -Name "Join the Syzygy lab at $syzygyAddress" -Critical -Action {
        if ($runTests -and $retireLocalServices -and $conversion.ServiceVMs.Count -and ($IsWindows -or $IsLinux)) {
            # Teardown needs the VM manager even though host automation runs after the join.
            $virtualization = Start-VirtualizationServiceIfStopped -Confirm:$false
            Write-SetupDetail "VM manager for local service retirement: $($virtualization.Outcome) ($($virtualization.Reason))"
        }
        $membership = Join-YurunaSyzygy -RepoRoot $RepoRoot -Lab $syzygyLab -RetireLocalServices:$retireLocalServices -Confirm:$false
        $Script:SyzygyPoolId = [string]$membership.PoolId
        Write-SetupDetail ("Pool membership $($membership.PoolId) (added: $($membership.Added))")
        if (-not $membership.PoolId -and -not $WhatIfPreference) {
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.setup_worker_unassigned')
        }
    })
    $automationEnabled = Invoke-SetupFinalCheck -RunTests $runTests -ExpectStorageConfigured $true
    if ($WhatIfPreference) {
        Write-SetupPreview -SetupType $setupType -HostFolderName $HostFolderName
        Exit-Setup 0
    }
    if (-not $AnswerFile) {
        # Written every run, as the main answer file is: the path is fixed, so
        # keeping an earlier file would point the next machine at answers this
        # run did not use.
        $answerOut = Get-YurunaConfigPath -Id 'setup-answers:worker' -RepoRoot $RepoRoot
        try {
            $doc = New-SetupAnswerDocument -SetupType $setupType -RunTests $automationEnabled -SyzygyAddress $syzygyAddress
            Import-YamlModule
            $null = Set-YurunaConfigDocument -Id 'setup-answers:worker' -RepoRoot $RepoRoot -Content $doc -Writer 'setup-answers' -Confirm:$false
            Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_a0ec8f6ea6d810ce' -Arguments @{ answerOut = "$answerOut" })
        } catch {
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_116716ac2e661aef' -Arguments @{ answerOut = "$answerOut"; message = "$($_.Exception.Message)" })
        }
    }
    Write-SetupReport
    if ($Script:Failed.Count -gt 0) {
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.setup_worker_unfinished')
        Exit-Setup 1
    }
    if ($Script:Warned.Count -eq 0) {
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.setup_worker_complete' -Arguments @{ poolId = "$Script:SyzygyPoolId" })
    }
    Write-SetupRunnerHandoff -AutomationEnabled $automationEnabled
    Exit-Setup 0
}

# --- REGION: 5. Storage
# CRITICAL whenever storage was asked for: everything after it needs the shares or
# writes state that presumes them. Later steps read the FACT this region records, not a
# local boolean.
# See https://yuruna.link/4213a0b3-01aa
if ($storageKind -eq 'none') {
    # An explicit fact, not an absent one: the steps that need storage report
    # "not requested" and are filed as skips, rather than reading as a cascade
    # from a failure that never happened.
    $Script:Facts['storage'] = 'declined'
    Add-SkippedStep -Description 'Shared storage, and with it the stash service (storage.kind = none)'
} elseif ($storageKind -eq 'local') {
    # Detected BEFORE the steps, because a machine moving off another server's
    # storage has to be told so where the sentence can be read as a whole, and
    # because the same answer decides whether the step below has anything to do.
    # Read-only: nothing here changes the machine, so a preview run reaches it
    # too and reports the same move it would make.
    $Script:StorageTakeover = @(Get-StorageServedElsewhere)
    $storageLeaving = @($Script:StorageTakeover | Where-Object { $_.Verdict -eq 'remote' })
    if ($storageLeaving.Count -gt 0) {
        $leavingServer = (@($storageLeaving | ForEach-Object { $_.Server } | Sort-Object -Unique) -join ', ')
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_3e64c84b3fef9e73')
        foreach ($mount in $storageLeaving) {
            Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_cc2e6d3f0701ae2f' -FormatValues ($mount.Kind, $mount.Remote, $mount.MountPoint) -FormatBindings @{ kind = '0,-5'; remote = '1'; mountPoint = '2' })
            Write-SetupMessage ("        {0}" -f $mount.Reason)
        }
        # A preview has to describe the same move without claiming it happened.
        Write-SetupMessage $(if ($WhatIfPreference) {
            'Storage was asked for as local, so this run would end those connections and serve'
        } else {
            'Storage was asked for as local, so this run ends those connections and serves'
        })
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_2becfac1438e0c34')
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_16adc8435da55782' -Arguments @{ leavingServer = "$leavingServer" })
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_228896e3eb28a705')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_c1e63b1cf5008b04')
        Write-SetupMessage ''
        Write-SetupDetail "storage currently served by $leavingServer; this run moves it to this machine"
    }
    # Said here as well as in the step's outcome, because a preview never reaches
    # the step -- and "who serves this could not be established" is the one
    # answer an operator has to see BEFORE a run, while they can still look.
    $storageUnsure = @($Script:StorageTakeover | Where-Object { $_.Verdict -ne 'remote' })
    if ($storageUnsure.Count -gt 0) {
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_e52adc6735b99987')
        foreach ($mount in $storageUnsure) {
            Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_cc2e6d3f0701ae2f' -FormatValues ($mount.Kind, $mount.Remote, $mount.MountPoint) -FormatBindings @{ kind = '0,-5'; remote = '1'; mountPoint = '2' })
            Write-SetupMessage ("        {0}" -f $mount.Reason)
        }
        Write-SetupMessage ''
    }
    # CRITICAL, and ahead of the storage step rather than inside it. The new local
    # shares mount at the very points these hold, so a mount that stays behind is
    # not a cosmetic leftover: New-LocalLabStorage would either fail against the
    # occupied point or -- because an SMB client reuses ONE session per server
    # name -- succeed against the server that is being left, and report ready.
    [void](Invoke-SetupStep -Name 'Stop using storage served by another machine' -Critical -Provides 'storage-owner' -AlreadyDone {
        (@($Script:StorageTakeover).Count -eq 0)
    } -Action {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.PoolStorage.psm1')
        # 'unknown' is not acted on. The evidence could not say who serves these,
        # and unmounting a machine's own storage on a hunch is a worse outcome
        # than leaving a mount in place and saying so: the storage step's own
        # share-table check still refuses to skip over storage this machine does
        # not serve.
        foreach ($mount in @($Script:StorageTakeover | Where-Object { $_.Verdict -ne 'remote' })) {
            Add-UnmetCondition -Reason "left $($mount.MountPoint) [$($mount.Remote)] mounted -- $($mount.Reason)"
        }
        $holder = if ($IsWindows) { 'openfiles /query' } else { "lsof '<mount>'" }
        foreach ($mount in @($Script:StorageTakeover | Where-Object { $_.Verdict -eq 'remote' })) {
            Write-SetupDetail "unmounting $($mount.MountPoint) [$($mount.Remote)] -- $($mount.Reason)"
            $released = Dismount-PoolStorageShare -MountPoint $mount.MountPoint
            if ($released.Ok) { continue }
            if ($released.Busy) {
                throw ("$($mount.MountPoint) [$($mount.Remote)] is in use, so it was left mounted and nothing in flight to it " +
                       "was discarded. Close what is holding it ($holder) and re-run.")
            }
            throw ("could not unmount $($mount.MountPoint) [$($mount.Remote)]" +
                   $(if ($released.Detail) { ": $($released.Detail)" } else { '' }))
        }
        # Asked again rather than assumed: an unmount that reports success and
        # leaves the mount standing is exactly the shape of failure this step
        # exists to end, and the next step mounts over these points.
        $stillThere = @(Get-StorageServedElsewhere | Where-Object { $_.Verdict -eq 'remote' })
        if ($stillThere.Count -gt 0) {
            throw ("$(($stillThere | ForEach-Object { $_.MountPoint }) -join ', ') is still served by another machine after being unmounted")
        }
    })
    [void](Invoke-SetupStep -Name 'Stand up local pool and stash shares (New-LocalLabStorage)' -Critical -Provides 'storage' -Requires 'storage-owner' -AlreadyDone {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.PoolStorage.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.LocalLabStorage.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
        $cfg = Get-YurunaConfigContent -Id test-config -Path $ConfigPath
        $platform = Get-LocalLabStoragePlatform
        # A mounted share and the host alias are NOT enough to call this done: what
        # tells a NAS config from local shares is what THIS machine publishes in its OS
        # share table.
        # See https://yuruna.link/4213a0b3-01ab
        $tiers = @(
            (Get-YurunaPoolStorageConfig  -Config $cfg -WarningAction SilentlyContinue),
            (Get-YurunaStashStorageConfig -Config $cfg -WarningAction SilentlyContinue)
        )
        # Both tiers, because the step stands up both: a run interrupted between
        # them leaves a machine that serves its pool and not its stash, and
        # skipping on the pool alone is what would make that permanent.
        if (@($tiers | Where-Object { $_ }).Count -ne $tiers.Count) { return $false }
        foreach ($tier in $tiers) {
            if (-not $tier.LocalPath) { return $false }
            $stoodUp = Test-LocalLabStorageTierStoodUp `
                -ServedPath (Get-LocalLabStorageServedPath -NetworkPath $tier.NetworkPath -Platform $platform) `
                -AliasIsLocal ([bool](Test-PoolStorageServerIsLocal -NetworkPath $tier.NetworkPath)) `
                -Mounted ([bool](Test-YurunaPoolStorageMounted -Config $tier))
            if (-not $stoodUp) { return $false }
        }
        return $true
    } -Action {
        $storageArgs = Get-LocalLabStorageArgument -LabName $labName -LocalRoot $storageLocalRoot
        [void](Invoke-RepoScript -Path (Join-Path $TestRoot 'lab/New-LocalLabStorage.ps1') -Arguments $storageArgs)
    })
} else {
    # NOT critical on its own: an unreachable NAS is ordinary -- it is down, or a
    # VPN is not up yet -- and storage.onFailure below is the operator's stated
    # policy for exactly that. The failure becomes terminal there, or the fallback
    # takes over and IS critical.
    $nasFailureIndex = $Script:Failed.Count
    $ok = Invoke-SetupStep -Name "Mount the NAS share $storageNetworkPath" -Provides 'storage' -Action {
        if ($nasCredentialError) { throw $nasCredentialError }
        if ($nasAddressError) { throw $nasAddressError }
        if ($nasAddresses.Count -gt 0) {
            Import-SetupModule (Join-Path $TestRoot 'modules/Test.LocalLabStorage.psm1')
            Set-LabNasHostAlias -Address $nasAddresses -RepoRoot $RepoRoot -Report ${function:Write-SetupMessage} -Confirm:$false
        }
        Invoke-LabNasStorage -Tier $nasStorageTiers -Detail ${function:Write-SetupDetail} -Confirm:$false
    }
    if (-not $ok) {
        # storage.onFailure decides, in BOTH modes, and it is the only thing that
        # does. Asking here instead puts a question below the point at which the
        # run promised nothing else would ask, and makes an interactive run take
        # a different path from an unattended one over the same machine state --
        # so what an operator tests by hand is not what their answer file does.
        Write-SetupDetail "the NAS did not mount; storage.onFailure is '$storageOnFailure' ($storageOnFailureSource)."
        if ($storageOnFailure -eq 'local') {
            if (-not $storageLocalRoot) { $storageLocalRoot = Resolve-LocalStorageRoot -Unattended $Script:Unattended }
            if (-not $storageLocalRoot) {
                Write-SetupReport
                Write-SetupError ("The local fallback needs storage.localRoot: New-LocalLabStorage runs with its stdin " +
                                  "closed and cannot be asked where the lab's storage should live. Add the key to the " +
                                  'answer file and re-run.')
                Exit-Setup 1
            }
            $fallbackOk = Invoke-SetupStep -Name 'Fall back to local pool and stash shares (New-LocalLabStorage)' -Critical -Provides 'storage' -Action {
                $storageArgs = Get-LocalLabStorageArgument -LabName $labName -LocalRoot $storageLocalRoot
                [void](Invoke-RepoScript -Path (Join-Path $TestRoot 'lab/New-LocalLabStorage.ps1') -Arguments $storageArgs)
            }
            if ($fallbackOk) {
                if ($Script:Failed.Count -gt $nasFailureIndex -and
                    $Script:Failed[$nasFailureIndex].StartsWith("Mount the NAS share $storageNetworkPath -- ", [StringComparison]::Ordinal)) {
                    $Script:Failed.RemoveAt($nasFailureIndex)
                }
                Add-WarnedStep -Description "NAS $storageNetworkPath unreachable; fell back to local shares (storage.onFailure = local)"
                $storageKind = 'local'
            }
        } else {
            Write-SetupReport
            Write-SetupError ("Storage is not configured and storage.onFailure is 'stop'. Nothing further will run. " +
                              "Set storage.onFailure to 'local' (with storage.localRoot) to stand up local shares instead.")
            Exit-Setup 1
        }
    }
}

# --- REGION: 5b. Hosts aliases -- standalone
# Standalone is the mode where nothing else owns these lines, and a stale alias SUCCEEDS
# against the wrong server. -Requires 'storage' is keyed on the RESULT, not on the
# answer.
# See https://yuruna.link/4213a0b3-01ac
if (-not $isLab -and $storageKind -eq 'local') {
    [void](Invoke-SetupStep -Name 'Point the pool and stash aliases at this machine (hosts file)' -Requires 'storage' -AlreadyDone {
        $tiers = @(Get-StorageAliasTier)
        if ($tiers.Count -eq 0) { return $false }
        foreach ($tier in $tiers) {
            if (-not (Test-PoolStorageServerIsLocal -NetworkPath $tier.NetworkPath)) { return $false }
        }
        return $true
    } -Action {
        $tiers = @(Get-StorageAliasTier)
        if ($tiers.Count -eq 0) {
            throw "no networkStorage server names are set in $ConfigPath, so there is no alias to point anywhere. Re-run the storage step first."
        }
        # Set-LocalLabStorageHostAlias, not a hosts-file edit of our own: it owns
        # the loopback address the local shares are published on, and the elevated
        # re-launch the hosts file needs on macOS and Linux.
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.LocalLabStorage.psm1')
        $names = @($tiers | ForEach-Object { $_.Name })
        $written = Set-LocalLabStorageHostAlias -RepoRoot $RepoRoot -Name $names
        Write-SetupDetail "$written of $($names.Count) alias(es) rewritten: $($names -join ', ')"
    })
} elseif (-not $isLab) {
    # storage.kind nas / none. The right address is the operator's NAS, which this
    # script has no way to learn -- they gave a name, not an address. But a name
    # resolving to LOOPBACK is knowably wrong here: it is what a previous
    # local-storage run left behind, and it silently redirects the mount to this
    # machine. Reported rather than repaired, with the line to delete.
    [void](Invoke-SetupStep -Name 'Check the pool and stash aliases in the hosts file' -Action {
        $stale = @(Get-StorageAliasTier | Where-Object { Test-PoolStorageServerIsLocal -NetworkPath $_.NetworkPath })
        if ($stale.Count -eq 0) { return }
        $hostsFile = if ($IsWindows) { "$env:SystemRoot\System32\drivers\etc\hosts" } else { '/etc/hosts' }
        throw ("$(($stale | ForEach-Object { $_.Name }) -join ', ') still resolve(s) to this machine, which is left over from local " +
               "shares and would point the mount at this host instead of the NAS. Remove those line(s) from $hostsFile " +
               "(or run: pwsh automation/Set-HostAlias.ps1 -ComputerName <name>, with no -IPAddress, elevated) and re-run.")
    })
}

# --- REGION: 6. Caching proxy
$proxyIp = ''
# The proxy's bring-up adopts a healthy VM, so stopping it first would force a full
# rebuild and discard the warm cache: tear down only when the reuse check (or -Rebuild)
# says so. @(if ...) rather than $(if ... else { @() }): an empty branch collapses to
# $null and appends an empty argv entry.
# See https://yuruna.link/4213a0b3-01ad
Invoke-ServiceVMEnsure -Service 'caching-proxy service' -RosterKey 'caching-proxy' -Critical `
    -StopScript 'Stop-CachingProxyServiceVM.ps1' -StartScript 'Start-CachingProxyServiceVM.ps1' `
    -StartArguments @(
        if ($Script:Rebuild) { '-ForceRebuild' }
        # A beacon's cache answers the whole pool, so it gets the larger cache
        # profile; every other host builds the default, sized to leave its own
        # test guests their memory. Derived from the setup type rather than
        # remembered, so a rebuild on a machine that later became a lab beacon
        # resizes with it instead of keeping whatever the first run happened to
        # choose.
        if ($isLab) { '-Lab' }
    )
if (-not $WhatIfPreference) {
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.CachingProxyService.psm1')
    try {
        $state = Read-CachingProxyServiceState
        if ($state -and $state.ipAddress) { $proxyIp = [string]$state.ipAddress }
    } catch { Write-SetupVerbose "proxy state read: $($_.Exception.Message)" }
}

# --- REGION: 6b. Aggregator readiness
# The aggregator URL is baked into each dependent guest's seed once, and an empty value is never
# re-resolved for the life of that VM. The aggregator runs inside the proxy guest, so waiting for
# it without the proxy only delays a known failure. This guard is not a path the run normally takes.
[void](Invoke-SetupStep -Name 'Wait for the pool-aggregator service to answer (up to 15 min)' -Critical -Requires 'caching-proxy' -Action {
    $ready = if ($proxyIp) { Wait-YurunaAggregatorReady -ProxyAddress $proxyIp } else { Wait-YurunaAggregatorReady }
    if (-not $ready) {
        throw ("the pool-aggregator service did not become ready. Creating the stash or pool-control VM now would bake an " +
               "EMPTY aggregator URL into its seed, which never re-resolves -- the service would run but never appear on " +
               "the dashboard. Check it inside the proxy VM with 'journalctl -u pool-aggregator-service -n 50', then re-run this script.")
    }
})

# --- REGION: 7. Stash service
# The reason comes from the model rather than a hand-written string: the service
# exits 1 without configured storage, and "not requested" and "did not succeed"
# are different things to tell an operator about the same missing service.
Invoke-ServiceVMEnsure -Service 'stash service' -RosterKey 'stash' -Requires 'storage' `
    -StopScript 'Stop-StashServiceVM.ps1' -StartScript 'Start-StashServiceVM.ps1'

# --- REGION: 8. Bind config to the local proxy
[void](Invoke-SetupStep -Name 'Point test.config.yml at this machine''s caching proxy' -Action {
    if (-not $proxyIp) { throw 'the caching proxy VM did not report an IP address' }
    Import-SetupModule (Join-Path $TestRoot 'modules/Test.CachingProxyService.psm1')
    [void](Set-CachingProxyGitMirrorEnrollment -ConfigPath $ConfigPath -ProxyIp $proxyIp -Confirm:$false)
})

# --- REGION: 8b. Dashboard alias -- standalone
# The dashboard is the one URL an operator types by hand, and it is addressed by a DHCP
# lease: the alias makes the name the durable part. Standalone only; the port stays in
# the URL.
# See https://yuruna.link/4213a0b3-01ae
if (-not $isLab) {
    [void](Invoke-SetupStep -Name "Point the $Script:DashboardAliasName alias at the caching proxy (hosts file)" -AlreadyDone {
        Test-DashboardAlias -Name $Script:DashboardAliasName -ProxyIp $proxyIp
    } -Action {
        if (-not $proxyIp) { throw 'the caching proxy VM did not report an IP address, so there is no address to point the alias at' }
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.LocalLabStorage.psm1')
        $written = Set-YurunaHostAlias -RepoRoot $RepoRoot -Name @($Script:DashboardAliasName) -IPAddress $proxyIp
        if ($written -lt 1) { throw "the $Script:DashboardAliasName alias was not written to the hosts file" }
        Write-SetupDetail "$Script:DashboardAliasName -> $proxyIp"
    })
}

# --- REGION: 9. Validate
Invoke-SetupConfigValidation -ExpectStorageConfigured ($storageKind -ne 'none')

# --- REGION: 9b. Download-agent service
# Non-critical by design. A lab shares images across its hosts, so the service VM runs by default
# there; a standalone host gains nothing from it. An explicit downloadAgentService.enabled overrides
# the mode default either way, and the VM can always be started by hand
# (test/service/Start-DownloadAgentServiceVM.ps1).
$downloadAgentEnabled = $isLab
$downloadAgentStated  = $null
if (-not $WhatIfPreference) { $downloadAgentStated = Get-DownloadAgentServiceEnabledValue -Path $ConfigPath }
if ($null -ne $downloadAgentStated) { $downloadAgentEnabled = [bool]$downloadAgentStated }
if (-not $downloadAgentEnabled) {
    if ($null -ne $downloadAgentStated) {
        Add-SkippedStep -Description 'Download-agent service (downloadAgentService.enabled is false)'
    } else {
        Add-SkippedStep -Description 'Download-agent service (standalone default: start it with test/service/Start-DownloadAgentServiceVM.ps1, or set downloadAgentService.enabled: true)'
    }
} else {
    # -Requires 'storage': the agent has nowhere to put the images without the
    # pool share, and whether that is a choice or a casualty is exactly what the
    # closing report has to get right.
    Invoke-ServiceVMEnsure -Service 'download-agent service' -RosterKey 'download-agent' -Requires 'storage' `
        -StopScript 'Stop-DownloadAgentServiceVM.ps1' -StartScript 'Start-DownloadAgentServiceVM.ps1'
}

# --- REGION: 10-13. Lab only
$configurationGitUrl = ''
if ($isLab) {
    [void](Invoke-SetupStep -Name 'Enroll this machine into its own lab (Set-LabToken)' -Action {
        if (-not $proxyIp) { throw 'no caching-proxy address is known, so there is nothing to enroll against' }
        # The 6-char code rotates about once a minute, so it is read here rather
        # than asked for -- an operator could not type one fast enough to still
        # be valid. The aggregator serves /metrics to its own VM only, so the
        # code is read where the dashboard's 'Lab token' tile reads it: the
        # Prometheus data source on the proxy's Grafana.
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.SyzygyDiscovery.psm1')
        $proxyBase = [UriBuilder]::new('http', $proxyIp).Uri.GetLeftPart([UriPartial]::Authority)
        $code = try { Get-YurunaSyzygyLabToken -Lab @{ ProxyBaseUrl = $proxyBase } }
        catch { Write-SetupVerbose "lab code read: $($_.Exception.Message)"; '' }
        if (-not $code) { throw "could not read the lab token from the dashboard at ${proxyIp}:3000; its 'Lab token' tile shows it, and 'pwsh test/lab/Set-LabToken.ps1 -LabToken <code> -CachingProxyService $proxyIp -BounceHostService' finishes this step" }
        [void](Invoke-RepoScript -Path (Join-Path $TestRoot 'lab/Set-LabToken.ps1') `
            -Arguments @($code, '-CachingProxyService', $proxyIp, '-BounceHostService', '-NonInteractive'))
    })

    # Always, and derived rather than asked: the configuration store lives on whatever pool
    # storage this run ended up with. -Requires 'storage' because it lives ON that
    # storage; without it the run reports a SECOND failure for one broken thing.
    # See https://yuruna.link/4213a0b3-01a6
    [void](Invoke-SetupStep -Name "Ensure the lab's Syzygy pool exists" -Requires 'storage' -Action {
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.PoolStorage.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Config.psm1')
        Import-SetupModule (Join-Path $TestRoot 'modules/Test.Syzygy.psm1')
        # The pool-control VM names this pool to a joining host, with the same
        # address suffix. A 'default' pool from an older lab stays beside it.
        $syzygyPoolId = Get-SyzygyName -RepoRoot $RepoRoot -HostType $HostType
        $cfg  = Get-YurunaConfigContent -Id test-config -Path $ConfigPath -NoCache
        $pool = Get-YurunaPoolStorageConfig -Config $cfg -WarningAction SilentlyContinue
        if (-not $pool -or -not $pool.LocalPath) { throw 'pool storage has no localPath, so the configuration store has nowhere to live' }
        # The WRITABLE local path through the mount. The http:// URL apache
        # serves is read-only by design and push-fails; without an explicit
        # writable URL New-Pool exits "No configuration store URL".
        $script:configurationGitUrl = Join-Path $pool.LocalPath 'pool-configuration.git'
        # -IfMissing leaves an existing pool as the operator configured it,
        # without a commit. New-Pool seeds the bare store if the pool folder
        # does not have one, so a NAS tier can start without running New-Lab.
        [void](Invoke-RepoScript -Path (Join-Path $TestRoot 'pool/New-Pool.ps1') `
            -Arguments @('-PoolId', $syzygyPoolId, '-IfMissing', '-ConfigurationGitUrl', $script:configurationGitUrl))
    })

    [void](Invoke-SetupStep -Name 'Validate the pool configuration store' -Requires 'storage' -Action {
        if (-not $configurationGitUrl) { throw 'no configuration store URL was resolved' }
        [void](Invoke-RepoScript -Path (Join-Path $TestRoot 'pool/Test-PoolConfiguration.ps1') -Arguments @('-ConfigurationGitUrl', $configurationGitUrl))
    })

    # Runs last among the lab steps, after the configuration store exists: the pool-control daemon
    # serves that store and points the caching proxy's read-only /pool-configuration.git route at it
    # as it comes up, so an earlier bring-up publishes an alias to nothing. It also compiles inside the
    # guest and is the longest step, so the quick enrollment and pool steps run first.
    Invoke-ServiceVMEnsure -Service 'pool-control service' -RosterKey 'pool-control' `
        -StopScript 'Stop-PoolControlServiceVM.ps1' -StartScript 'Start-PoolControlServiceVM.ps1'
}

# --- REGION: -WhatIf stops here
if ($WhatIfPreference) {
    Write-SetupPreview -SetupType $setupType -HostFolderName $HostFolderName
    Exit-Setup 0
}

# --- REGION: Write the answer file this run used
$answerOut = Get-YurunaConfigPath -Id "setup-answers:$setupType" -RepoRoot $RepoRoot
if (-not $AnswerFile) {
    # The resolved values, not the answers as given: an interactive run's storage
    # root is settled during the questionnaire, so writing the blank it started
    # from emits a file this same reader refuses -- advertised, in the same
    # breath, as the way to set up the next machine.
    $answerGap = @(Test-SetupAnswerSet -SetupType $setupType -StorageKind $storageKind `
        -LocalRoot $storageLocalRoot -NetworkPath $storageNetworkPath -NetworkUser $storageNetworkUser `
        -StashNetworkPath $storageStashNetworkPath -StashNetworkUser $storageStashNetworkUser `
        -OnFailure $storageOnFailure -LabName $labName)
    # Covers the combination the strict check deliberately allows: a NAS run that
    # is permitted to fall back to local shares needs the root only if the NAS is
    # down, so the run is not refused over it -- but a file that carries the gap
    # forward to another machine should say so.
    if (-not $storageLocalRoot -and $storageKind -eq 'nas' -and $storageOnFailure -eq 'local') {
        $answerGap += "storage.localRoot (unset, and storage.onFailure is 'local')"
    }
    try {
        $doc = New-SetupAnswerDocument -SetupType $setupType -RunTests $runTests -ProjectUrl $projectUrl `
            -StorageKind $storageKind -LocalRoot $storageLocalRoot -NetworkPath $storageNetworkPath `
            -NetworkUser $storageNetworkUser -StashNetworkPath $storageStashNetworkPath `
            -StashNetworkUser $storageStashNetworkUser -OnFailure $storageOnFailure -LabName $labName
        Import-YamlModule
        $null = Set-YurunaConfigDocument -Id "setup-answers:$setupType" -RepoRoot $RepoRoot -Content $doc -Writer 'setup-answers' -Confirm:$false
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_a0ec8f6ea6d810ce' -Arguments @{ answerOut = "$answerOut" })
        # Written anyway, then warned about. The path is fixed per setup type, so
        # refusing to write leaves the PREVIOUS run's file sitting exactly where
        # this message points -- a file that looks current and is not is worse
        # than one that stops with the key named.
        if ($answerGap.Count -gt 0) {
            Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_4cd81329e032794c' -Arguments @{ answerOut = "$answerOut"; join = "$($answerGap -join '; ')" })
        }
    } catch {
        # A WARNING, not a verbose note. The operator has just answered a
        # questionnaire believing the answers were kept for the next machine, and
        # a note nobody sees at the default log level leaves them holding a file
        # that does not exist. The usual cause is the file already being there
        # owned by root, from a run that was started with sudo.
        Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_116716ac2e661aef' -Arguments @{ answerOut = "$answerOut"; message = "$($_.Exception.Message)" })
    }
}

# --- REGION: Report
Write-SetupReport

# A non-critical step that failed still leaves the run here. Saying "ready" and
# exiting 0 over a Failed list is the same defect this whole feature exists to
# prevent -- green while broken -- and a CI caller reading only the exit code
# would never learn otherwise. So the banner and the exit code both tell the
# truth, and the run still reports everything it DID manage.
$hadFailures = ($Script:Failed.Count -gt 0)
Write-SetupMessage ''
if ($hadFailures) {
    Write-SetupWarning (Format-YurunaOperatorMessage -Key 'automation.operator_2cc4e66e0035e6a7' -Arguments @{ count = "$($Script:Failed.Count)" })
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_4212a91ebd33d406')
    # Named, not generic: a verbatim re-run repeats every switch that made this run
    # expensive, and -Rebuild is only safe to drop when the proxy came up and the
    # storage it was built against stands.
    # See https://yuruna.link/4213a0b3-01b0
    if ($Script:Rebuild -and $Script:Done -contains 'Start the caching-proxy service VM' -and
        [string]$Script:Facts['storage'] -eq 'ok') {
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_0b8563c838574b32')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_521d33a2b84cdcd4')
    }
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_a020fcb6f53ad8cd' -Arguments @{ pSCommandPath = "$PSCommandPath"; invokedWith = "$Script:InvokedWith" })
}

# "Ready" is a claim about the machine, so a run that left conditions unmet has to
# qualify it: those are exactly the ones nothing in this script can clear, and a
# closing line that reads the same either way is how a host settles into running
# permanently degraded.
$unmetTail = if ($Script:Warned.Count -gt 0) { " $($Script:Warned.Count) condition(s) still need you -- see the list above." } else { '' }
if ($isLab) {
    Write-SetupMessage $(if ($hadFailures) { "Lab `"$labName`" is INCOMPLETE -- see the failures above." } else { "Lab `"$labName`" is ready. This machine is the lab beacon.$unmetTail" })
    if ($proxyIp) {
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_5c07f5289661e7e1')
        Write-SetupMessage "  http://${proxyIp}:3000"
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_f6931515ec49fa8a')
        Write-SetupMessage "  pwsh test/lab/Set-LabToken.ps1 -CachingProxyService $proxyIp -LabToken <code from the tile>"
    }
    if ($storageKind -eq 'local') {
        Write-SetupMessage ''
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_9a305d78bd89da96')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_0889da7a4985af01')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_53d63125deb58dff')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_a2fd0c17817a279f')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_e6d55325874daa86')
        Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_990b0100f26b0d55')
    }
    Write-SetupMessage ''
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_fe8635d4be96c860')
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_159f23f7bbf09a33')
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_9aae0dfbbf78d36e')
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_287506e0d1314af9')
    Write-SetupMessage (Format-YurunaOperatorMessage -Key 'automation.operator_de05acb3122a8284')
} else {
    Write-SetupMessage $(if ($hadFailures) { 'Standalone host is INCOMPLETE -- see the failures above.' } else { "Standalone host is ready.$unmetTail" })
}
Write-DashboardHint -ProxyIp $proxyIp -AliasName $(
    if (Test-DashboardAlias -Name $Script:DashboardAliasName -ProxyIp $proxyIp) { $Script:DashboardAliasName } else { '' })
Write-SetupMessage ''
Write-SetupRunnerHandoff -AutomationEnabled $runTests

# The config gate is deliberately non-critical -- a validation failure should not
# throw away a proxy VM that came up correctly -- but it must not be reported as
# success either.
Exit-Setup $(if ($hadFailures) { 1 } else { 0 })

} finally {
    Stop-SudoKeepAlive
    $env:YURUNA_NONINTERACTIVE = $setupEnvironment.NonInteractive
    $env:YURUNA_SUDO_PRIMED = $setupEnvironment.SudoPrimed
}
