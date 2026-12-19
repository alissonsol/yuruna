<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42fcd8c5-0a6a-4e17-b89b-9c4d030faa8e
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS Yuruna.Common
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

# Neutral leaf: dependency-free helpers shared across the automation / host / test
# layers so a single definition cannot drift between hand-copied blocks. Each
# consumer imports it -Global -Force at its top (the same pattern the operation
# modules use for Yuruna.Result / Yuruna.VariableExpansion), so the helpers resolve
# at operation time and the module holds no per-run state of its own; the one
# cached value is this process's own identity, which cannot change under it.

Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking
function New-YurunaTimestampedBackup {
    <#
    .SYNOPSIS
        Copy a source .yml into <WorkFolder>/<Prefix>.<yyyy-MM-dd-HH-mm-ss>.yml as a
        best-effort timestamped backup.
    .DESCRIPTION
        The one timestamped-backup step the component/resource/workload publishers
        share. The caller keeps ownership of the work-folder lifecycle
        (New-Item / Resolve-Path) because it reuses that folder for other artifacts;
        only the timestamp + copy + retention + verbose line live here so the
        timestamp format cannot drift between publishers. Best-effort by contract:
        -ErrorAction SilentlyContinue on the copy and the retention sweep, and
        nothing is emitted to the pipeline so a publisher's singular
        result-manifest return stays clean.

        Retention: only the newest $KeepCount backups per prefix are kept. The
        publishers run every cycle, so without a cap the dated copies accumulate
        without bound. The timestamp format sorts lexicographically ==
        chronologically, so the sweep needs no date parsing.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Best-effort backup copy of a config file (-ErrorAction SilentlyContinue by contract); ShouldProcess would not fit a publisher prelude step that never blocks on the copy result.')]
    param(
        [Parameter(Mandatory)][string]$SourceFile,
        [Parameter(Mandatory)][string]$WorkFolder,
        [Parameter(Mandatory)][string]$Prefix,
        [int]$KeepCount = 20
    )
    $dtTime = '{0}' -f ([system.string]::format('{0:yyyy-MM-dd-HH-mm-ss}', (Get-Date)))
    $backupFile = Join-Path -Path $WorkFolder -ChildPath "$Prefix.$dtTime.yml"
    Copy-Item "$SourceFile" -Destination $backupFile -Recurse -Container -ErrorAction SilentlyContinue
    Write-Verbose "Backup of: $SourceFile copied to: $backupFile"
    if ($KeepCount -gt 0) {
        # The name filter is deliberately narrow (exact prefix + the dated-yml
        # shape) so the sweep can never touch the live config or any
        # non-backup artifact sharing the work folder.
        $stale = @(Get-ChildItem -LiteralPath $WorkFolder -File -Filter "$Prefix.*.yml" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match ('^' + [regex]::Escape($Prefix) + '\.\d{4}(-\d{2}){5}\.yml$') } |
            Sort-Object -Property Name -Descending |
            Select-Object -Skip $KeepCount)
        foreach ($old in $stale) {
            Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-HostProxyBackupPath {
<#
.SYNOPSIS
    Return the absolute path of the host-proxy backup JSON file, creating
    its parent state directory if it doesn't already exist.
.DESCRIPTION
    $HOME/.yuruna/host-proxy.backup.json is the source of truth for
    Clear-HostProxy's restore; its mere existence is also the "are we
    currently promoted?" flag. Same path on every host -- this lives in the
    cross-host Yuruna.Common leaf rather than per-host Yuruna.Host.psm1.
.OUTPUTS
    System.String
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $stateDir = Join-Path $HOME '.yuruna'
    if (-not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }
    return (Join-Path $stateDir 'host-proxy.backup.json')
}

function ConvertTo-ProxyHostPort {
<#
.SYNOPSIS
    Parse "http://host:port" into separate host / port fields.
.DESCRIPTION
    WinINet ProxyServer takes "host:port", macOS networksetup takes
    server + port as separate args -- callers consume different
    fragments of the URL.
.OUTPUTS
    [hashtable] @{ Host; Port; HostPort; Url }
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Url)
    if ($Url -notmatch '^https?://([^:/]+):(\d+)/?$') {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_cfcb46f2db95508a' -Arguments @{ url = "$Url" })
    }
    return @{
        Host     = $matches[1]
        Port     = [int]$matches[2]
        HostPort = "$($matches[1]):$($matches[2])"
        Url      = "http://$($matches[1]):$($matches[2])/"
    }
}

# Get-PortMapStatePath's no-`-RuntimeDir` branch calls Initialize-YurunaRuntimeDir
# (owned by framework/runner/modules/Test.YurunaDirectory.psm1). That is a soft, call-time
# dependency resolved from the caller's session, NOT imported here: this leaf
# stays dependency-free, and every host/status caller passes -RuntimeDir so the
# branch is never taken outside the test harness (which imports Test.YurunaDirectory).
function Get-PortMapStatePath {
<#
.SYNOPSIS
    Return the path of the port-map state JSON. Cross-host: same name
    in $env:YURUNA_RUNTIME_DIR / data/runtime on every platform.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$RuntimeDir)
    if (-not $RuntimeDir) {
        $RuntimeDir = Initialize-YurunaRuntimeDir
    } elseif (-not (Test-Path $RuntimeDir)) {
        New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
    }
    return (Join-Path $RuntimeDir 'caching-proxy-service-port-map.json')
}

function Test-AdministratorAccess {
<#
.SYNOPSIS
    Returns $true on Windows when the current process is elevated; $false
    on every other host (admin is a Windows-specific concept).
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if (-not $IsWindows) { return $false }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PwshApplicationPath {
<#
.SYNOPSIS
    Absolute path of the pwsh EXECUTABLE to hand another program, or 'pwsh'
    when it cannot be resolved from PATH.
.DESCRIPTION
    Deliberately resolved through PATH (Get-Command -CommandType Application)
    rather than [Environment]::ProcessPath. On a Homebrew PowerShell those are
    different files: PATH finds brew's wrapper, which exports DOTNET_ROOT before
    exec'ing the runtime, while ProcessPath is the libexec apphost the wrapper
    exec'd -- launching THAT directly is how a nested pwsh ends up unable to
    find libhostfxr. Never use ProcessPath to re-launch pwsh.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $resolved = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($resolved -and $resolved.Source) { return $resolved.Source }
    return 'pwsh'
}

function Get-SudoPwshArgumentList {
<#
.SYNOPSIS
    Builds the argument vector for running a PowerShell script under sudo:
    @([-n] [-E] <pwsh> -NoProfile -File <script> <script args...>). Pure apart
    from the PATH lookup for pwsh.
.DESCRIPTION
    Two things have to be right or the child never reaches the script.

    The environment. macOS PowerShell installed from the Homebrew FORMULA is
    framework-dependent on brew's dotnet and finds its runtime through
    DOTNET_ROOT, exported by the wrapper on PATH. sudo's env_reset drops that
    variable, so the child starts, fails to locate libhostfxr, and exits 131 --
    before reading a line of the script, and with an error that names .NET
    rather than the caller. -E preserves it.

    -E is macOS-only on purpose. Linux ships a self-contained
    /opt/microsoft/powershell/7 that needs nothing preserved, and a sudoers rule
    carrying NOSETENV there REJECTS -E outright -- so adding it unconditionally
    would break the hosts that work today. The durable machine-wide fix on macOS
    is /etc/dotnet/install_location_<arch>; install/macos.utm.sh writes it.

    The interpreter. Passed as an absolute path from Get-PwshApplicationPath so
    the child is the same PowerShell the caller is using.
.PARAMETER ScriptPath
    Script for pwsh to run with -File.
.PARAMETER ScriptArgument
    Arguments appended after the script path.
.PARAMETER NonInteractive
    Adds sudo -n, so a cold sudo timestamp fails immediately instead of blocking
    on a password prompt no one is watching.
.PARAMETER Prompt
    Replaces sudo's default prompt (sudo -p). Supply one whenever the elevation
    interrupts a run that has been talking about OTHER credentials.

    sudo's bare "Password:" names neither the account nor the reason, and these
    runs surface it in the worst possible context: seconds after lines about
    vault keys, tokens, and storage-account credentials fetched from another
    host. The password it wants is none of those -- it is the operator's own
    login password on this machine -- and an operator who reads the prompt as
    continuous with what came before answers with the credential the output was
    just discussing. Every attempt is then rejected by a system that is working
    exactly as designed, which is the least diagnosable way to fail.

    sudo expands %u to the invoking user, so a prompt built with it stays right
    on a host where the account differs from whoever wrote the caller. Build it
    with Get-YurunaSudoPrompt. Without one, an interactive vector carries the
    standard prompt naming the script.
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$ScriptArgument = @(),
        [switch]$NonInteractive,
        [string]$Prompt = ''
    )
    $sudoOption = @()
    if ($NonInteractive) { $sudoOption += '-n' }
    if ($IsMacOS)        { $sudoOption += '-E' }
    # After -n: a prompt is pointless when -n guarantees there will not be one,
    # but harmless, and ordering the option list this way keeps the vector
    # readable in a transcript.
    if (-not $Prompt -and -not $NonInteractive) { $Prompt = Get-YurunaSudoPrompt -Reason "run $(Split-Path -Leaf $ScriptPath) as root" -IncludeNotice }
    if ($Prompt)         { $sudoOption += @('-p', $Prompt) }
    return [string[]]@($sudoOption + @((Get-PwshApplicationPath), '-NoProfile', '-File', $ScriptPath) + $ScriptArgument)
}

function Test-YurunaSudoRefusal {
<#
.SYNOPSIS
    $true when sudo's output is sudo REFUSING to run the command, rather than the
    command running and failing. Pure (classifies text).
.DESCRIPTION
    The exit code cannot separate the two -- sudo exits 1 for "wrong password",
    "no tty" and "not permitted" alike, and so do plenty of ordinary commands --
    so only the text distinguishes an elevation problem from a work problem, and
    the two need opposite responses: one needs an /etc/sudoers.d rule and hands on
    the host, the other needs the command looked at.

    The wording depends on WHICH sudo is installed, and both spellings must be
    recognized on every host because the same code runs on all of them:
      * sudo (C)    "a password is required", "a terminal is required",
                    "no tty present", "may not run", "is not in the sudoers file"
      * sudo-rs     "interactive authentication is required"
    Ubuntu ships sudo-rs as the default sudo from 25.10 on. A matcher that knows
    only the C wording does not fail loudly as hosts upgrade -- it quietly stops
    recognizing refusals, and every caller then reports something else as the
    cause.
.PARAMETER Output
    Combined stdout+stderr from the sudo invocation; empty and $null are accepted.
.OUTPUTS
    [bool] $true when sudo refused.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowEmptyString()][AllowNull()][string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    return [bool]("$Output" -match '(?i)(a password is required|a terminal is required|no tty present|interactive authentication is required|may not run|is not in the sudoers file|not allowed to execute|no askpass)')
}

function Get-YurunaSudoNoticeLine {
    <# .SYNOPSIS
        Format the same reason list for an early console notice and a native prompt.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string[]]$Reasons = @(), [switch]$Prompting)
    $border = '  +---------------------------------------------------------------+'
    $border
    $heading = Format-YurunaOperatorMessage -Key 'runner.operator_c88e562e75b59971'
    $rows = @($heading)
    if ($Reasons.Count) {
        foreach ($reason in $Reasons) { $rows += "    * $reason" }
    } else {
        $rows += Format-YurunaOperatorMessage -Key 'runner.operator_83d80b6c49723386'
    }
    if ($Prompting) { $rows += Format-YurunaOperatorMessage -Key 'runner.operator_5c7f305d982ab7e1' }
    # A worker can build a command for another terminal but have no console
    # of its own. In that case only character counts are available.
    try {
        $console = $Host.UI.RawUI
        $null = $console.LengthInBufferCells(' ')
    } catch { $console = $null }
    foreach ($row in $rows) {
        # Use terminal cells for wide characters. Wrap paths even when they
        # contain no spaces, so the operator can see the entire reason.
        $rest = ($row -replace '[\x00-\x1f\x7f]', ' ').TrimEnd()
        while ($rest.Length) {
            $take = [Math]::Min(61, $rest.Length)
            while ($console -and $console.LengthInBufferCells($rest.Substring(0, $take)) -gt 61) { $take-- }
            if ($take -lt $rest.Length -and $rest[$take] -ne ' ') {
                $space = $rest.LastIndexOf(' ', $take - 1)
                if ($space -gt 6) { $take = $space }
            }
            $part = $rest.Substring(0, $take)
            $width = if ($console) { $console.LengthInBufferCells($part) } else { $part.Length }
            $padding = ' ' * (61 - $width)
            "  | $part$padding |"
            $rest = $rest.Substring($take).TrimStart()
            if ($rest) { $rest = "      $rest" }
        }
    }
    $border
}

function Get-YurunaSudoPrompt {
<#
.SYNOPSIS
    The password prompt for sudo -p, in yellow, naming why root is needed.
.DESCRIPTION
    sudo's own "Password:" names neither the account nor the reason, and an
    operator reading it right after lines about vault keys, tokens or storage
    accounts answers with the credential those lines discussed. The prompt
    names the reason, says the password is the login password of the account
    on this machine (%u, which sudo expands), and is yellow like every sudo
    ask, so it reads as a request and not as a stalled run. A % in the reason
    is doubled, since sudo expands its own escapes in a prompt.
.PARAMETER Reason
    What root is needed for, completing "to ...". Without one, the prompt says
    the step that is running needs it.
.PARAMETER IncludeNotice
    Include the reason box in a one-off command's prompt. Only sudo knows
    whether its policy requires a password for that specific command.
.PARAMETER Bootstrap
    If the language is unknown at module import, use English.
.OUTPUTS
    [string] the prompt.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Reason = '', [switch]$IncludeNotice, [switch]$Bootstrap)
    $text = ($Reason -replace '[\x00-\x1f\x7f]', ' ').Trim().TrimEnd('.')
    if (-not $text) { $text = 'run this step' }
    $esc = [char]27
    $notice = ''
    if ($IncludeNotice) {
        $notice = "`n" + ((Get-YurunaSudoNoticeLine -Reasons @($text)) -join "`n") + "`n"
    }
    $body = "$notice[sudo] Administrator rights are necessary to $text." -replace '%', '%%'
    $prompt = Format-YurunaPasswordPrompt -Context "$body Enter the login password for %u on this machine." -Bootstrap:$Bootstrap
    return "$esc[33m${prompt}: $esc[0m"
}

function Write-YurunaSudoNotice {
<#
.SYNOPSIS
    Show an optional explanation followed by a yellow box listing the reasons
    the script needs sudo. Use Prompting only when a password will be requested.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '',
        Justification = 'The notice belongs on the console next to sudo''s own prompt, in yellow; callers often discard the success stream.')]
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$Line = @(),
        [AllowEmptyCollection()][string[]]$Reasons = @(),
        [switch]$Prompting
    )
    foreach ($text in $Line) { Write-Host $text -ForegroundColor Yellow }
    if ($PSBoundParameters.ContainsKey('Reasons')) {
        foreach ($text in (Get-YurunaSudoNoticeLine -Reasons $Reasons -Prompting:$Prompting)) {
            Write-Host $text -ForegroundColor Yellow
        }
    }
}

function Request-YurunaSudoAuthorization {
<#
.SYNOPSIS
    Ask the operator for sudo: a yellow notice that says why, then sudo's own
    prompt, also yellow and naming the same reason.
.DESCRIPTION
    Every explicit sudo password ask goes through here, so each one looks the
    same and carries its motivation. A credential that is already warm is
    renewed silently: a notice announcing a password nobody is then asked for
    is the confusing half of the exchange. The caller decides whether an ask is
    allowed at all (an unattended run, a console that cannot answer).
.PARAMETER Reason
    What root is needed for, completing "to ...".
.PARAMETER Notice
    Optional context to show before the reason box.
.OUTPUTS
    [bool] $true when sudo authorized the account.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Reason, [AllowEmptyCollection()][string[]]$Notice = @())
    $PSNativeCommandUseErrorActionPreference = $false
    & sudo -n -v 2>$null
    if ($LASTEXITCODE -eq 0) { return $true }
    Write-YurunaSudoNotice -Line $Notice -Reasons @($Reason) -Prompting
    & sudo -p (Get-YurunaSudoPrompt -Reason $Reason) -v
    return ($LASTEXITCODE -eq 0)
}

function Invoke-YurunaSudo {
<#
.SYNOPSIS
    Run one command under sudo, adding -n on the unattended path so a cold sudo
    timestamp fails immediately instead of blocking on a password prompt.
.DESCRIPTION
    THE PROBLEM THIS SOLVES. The test runner spawns its inner cycle with the
    call operator, so the inner inherits the launch terminal. sudo reads the
    password from /dev/tty, NOT from stdin -- redirecting or closing stdin does
    nothing. A bare `& sudo ...` anywhere in the cycle therefore parks the whole
    host on a prompt nobody is present to answer, while runner.heartbeat (a
    thread pool timer) keeps ticking and the dashboard keeps showing the last
    cycle's green. Passing -n turns that indefinite stall into an immediate,
    attributable failure.

    WHEN -n IS ADDED. Whenever $env:YURUNA_NONINTERACTIVE is '1' -- set by the
    outer runner around every inner spawn, and by the inner on itself. An
    operator running a host script by hand has no such variable, keeps the
    interactive behavior, and can still be prompted once, which is correct:
    they are watching.

    WHEN IT THROWS. If sudo reports that it needs a password (or a terminal, or
    that the account may not run the command), that is not a transient error:
    every later elevated call this cycle fails the same way, and the host needs
    hands on it. Throwing once, with the exact /etc/sudoers.d rule to install,
    beats twenty silent no-ops that leave the cycle "green but wrong". Pass
    -TolerateBlocked for a caller that genuinely wants to continue degraded.
.PARAMETER Argument
    The command and its arguments, e.g. @('systemctl','daemon-reload').
.PARAMETER InputText
    Text piped to the command's stdin. This is how root-owned files get written
    across the codebase (`$body | sudo tee /etc/...`), and it is why the stdin
    of the child cannot simply be closed: tee needs it for the payload, while
    sudo takes the password from /dev/tty regardless.
.PARAMETER TolerateBlocked
    Return the result instead of throwing when sudo says it needs a password.
.PARAMETER Reason
    What root is needed for, shown in sudo's password prompt when it asks.
    Without one, the prompt names the command.
.OUTPUTS
    [hashtable] @{ ExitCode; Output; Blocked }.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string[]]$Argument,
        [string]$InputText,
        [switch]$TolerateBlocked,
        [string]$Reason = ''
    )
    # Pinned locally so THIS function's exit-code contract governs regardless of
    # the caller's preferences. A non-zero sudo is the NORMAL path here -- it is
    # what "the timestamp is cold" and "this account may not run that" both look
    # like -- and with $PSNativeCommandUseErrorActionPreference true it becomes a
    # terminating error instead, thrown before the refusal below is recognized.
    # The caller then gets "Program sudo ended with non-zero exit code" in place
    # of the /etc/sudoers.d rule that repairs the host.
    $PSNativeCommandUseErrorActionPreference = $false
    $unattended = ($env:YURUNA_NONINTERACTIVE -eq '1')
    # The command sudo was asked to run is the first element that is not one of
    # sudo's OWN options. Callers legitimately lead with them --
    # Get-SudoPwshArgumentList emits '-E' on macOS -- and taking element 0 blindly
    # names a flag as the command, in the prompt below and in the sudoers rule
    # the refusal message prints.
    $argv = @($Argument)
    $cmd = ''
    for ($i = 0; $i -lt $argv.Count; $i++) {
        $token = "$($argv[$i])"
        if ($token -notlike '-*') { $cmd = $token; break }
        # These carry a value in the NEXT token; skipping only the flag would
        # mistake that value for the command name.
        if ($token -in @('-u', '-g', '-p', '-C', '-r', '-t', '-h')) { $i++ }
    }
    if (-not $cmd) { $cmd = "$($argv[0])" }
    $sudoArgs = @()
    if ($unattended) { $sudoArgs += '-n' }
    else {
        $why = if ($Reason) { $Reason } else { "run $(Split-Path -Leaf $cmd) as root" }
        $sudoArgs += @('-p', (Get-YurunaSudoPrompt -Reason $why -IncludeNotice))
    }
    $sudoArgs += $Argument

    $raw = if ($PSBoundParameters.ContainsKey('InputText')) {
        $InputText | & sudo @sudoArgs 2>&1
    } else {
        & sudo @sudoArgs 2>&1
    }
    $rc  = $LASTEXITCODE
    $out = (@($raw) | ForEach-Object { "$_" }) -join "`n"

    $blocked = ($rc -ne 0) -and (Test-YurunaSudoRefusal -Output $out)
    $result = @{ ExitCode = $rc; Output = $out; Blocked = $blocked }
    if (-not $blocked) { return $result }

    $who  = try { "$(& '/usr/bin/id' -un 2>$null)".Trim() } catch { "$($env:USER)".Trim() }
    $full = (Get-Command -CommandType Application -Name (Split-Path -Leaf "$cmd") -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $full) { $full = $cmd }
    $msg = @(
        "Elevation required and no operator is present: sudo refused '$cmd'."
        "  Account: $who"
        "  sudo:    $($out.Trim())"
        '  This cannot be repaired remotely -- it needs onsite/console access:'
        "    echo '$who ALL=(root) NOPASSWD: $full' | sudo tee /etc/sudoers.d/yuruna-runner >/dev/null"
        '    sudo chmod 0440 /etc/sudoers.d/yuruna-runner && sudo visudo -cf /etc/sudoers.d/yuruna-runner'
    ) -join [Environment]::NewLine

    if ($TolerateBlocked) {
        Write-Warning $msg
        return $result
    }
    throw $msg
}

function Test-YurunaNonInteractiveHostArgument {
<#
.SYNOPSIS
    Whether a pwsh command line carries -NonInteractive in any spelling pwsh
    itself accepts.
.DESCRIPTION
    pwsh matches its own switches by prefix: -NonInteractive, -noni and every
    length in between, in any letter case, after one or two dashes (or a
    slash on Windows). Only those spellings count; a longer word that merely
    starts with "noni" is not the switch.

    Every token after the executable is examined, including the ones after
    -Command or -File that belong to the script rather than to pwsh. Reading
    such a token as a request for no prompts errs toward the non-prompt path,
    which is safe; missing the real switch is not, because the first prompt
    then throws.
.PARAMETER ArgumentList
    The process command line, executable first, as
    [Environment]::GetCommandLineArgs() returns it.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyCollection()][string[]]$ArgumentList)
    $switchName = 'noninteractive'
    # pwsh accepts the en dash, em dash and horizontal bar as a switch dash too.
    $dashes = [char[]]@('-', [char]0x2013, [char]0x2014, [char]0x2015)
    $tokens = @($ArgumentList)
    for ($i = 1; $i -lt $tokens.Count; $i++) {
        $token = ([string]$tokens[$i]).Trim()
        if ($token.Length -lt 2) { continue }
        $first = $token[0]
        $key = $null
        if ($dashes -contains $first) {
            $key = $token.Substring(1)
            if ($key.Length -gt 0 -and $key[0] -eq $first) { $key = $key.Substring(1) }
        } elseif ($first -eq '/' -and $IsWindows) {
            $key = $token.Substring(1)
        }
        if ($null -eq $key -or $key.Length -lt 4 -or $key.Length -gt $switchName.Length) { continue }
        if ($switchName.StartsWith($key, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-YurunaCanPrompt {
<#
.SYNOPSIS
    Whether a question asked from this process can actually reach a person who is
    able to answer it.
.DESCRIPTION
    THE PROBLEM THIS SOLVES. Three incompatible spellings of this one question are
    otherwise in circulation -- an environment variable, a console probe, and a
    -Force/-NonInteractive parameter -- and a call site that picks the wrong one
    for its calling context looks exactly like a correct one on review. This is the
    single spelling; each clause below has on its own been the whole reason a run
    stalled.

    ORDER MATTERS. The environment contract is checked FIRST. A parent that has
    taken the run's one authorization publishes that nothing after it may ask, and
    that answer stays correct on a console which still looks interactive -- which
    is precisely the case a redirect probe alone gets wrong.

    Redirected OUTPUT disqualifies as firmly as redirected input. A prompt whose
    text lands in a captured log while stdin is still the keyboard is a run waiting
    on a keystroke nobody knows to press, and that is a worse outcome than an
    honest failure because nothing on screen says what it is waiting for.

    A pwsh started with -NonInteractive cannot prompt even on a live terminal:
    Read-Host and every other prompt throw "PowerShell is in NonInteractive
    mode" instead of asking. Such a process is often exactly the one on a
    console (the libvirt group relaunch runs its child that way), so the host's
    own command line is read as well, and a call site takes its non-prompt
    path instead of crashing at its first question.

    On macOS and Linux [Environment]::UserInteractive is unconditionally $true, so
    the redirect probes and the environment contract carry the whole decision
    there; the UserInteractive clause earns its keep on Windows.
.OUTPUTS
    [bool] -- $true only when a real operator can both SEE the question and ANSWER it.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if ($env:YURUNA_NONINTERACTIVE -eq '1') { return $false }
    try {
        if (Test-YurunaNonInteractiveHostArgument -ArgumentList ([Environment]::GetCommandLineArgs())) { return $false }
    } catch {
        # A host that cannot report its command line gives no evidence
        # either way; the console probes below still decide.
        Write-Verbose "Test-YurunaCanPrompt: command line unreadable: $($_.Exception.Message)"
    }
    try {
        if ([Console]::IsInputRedirected)        { return $false }
        if ([Console]::IsOutputRedirected)       { return $false }
        if (-not [Environment]::UserInteractive) { return $false }
    } catch {
        # A host with no console object at all (a service, a bare remoting
        # runspace) throws rather than answering. There is nobody there either way.
        return $false
    }
    return $true
}

function Assert-YurunaPromptable {
<#
.SYNOPSIS
    Throw -- naming the parameter or config key that answers the question in
    advance -- when a question cannot reach anybody.
.DESCRIPTION
    A caller that cannot ask has two honest options: fail, or invent an answer.
    Inventing one is never safe here. Defaulting a consent gate is a silent yes,
    and defaulting a path creates real accounts, shares and mounts somewhere no
    operator chose. So this throws, and the message carries the fix: a remote
    operator repairs the run in one round trip instead of reading source to work
    out which switch suppresses which prompt.

    No parameter is mandatory on purpose. A mandatory parameter is itself a prompt,
    and a guard that can stall the run it exists to keep from stalling is worthless.
.PARAMETER Question
    The question that cannot be asked, quoted back so the message says what is
    actually missing.
.PARAMETER ParameterName
    The switch or parameter that supplies the answer up front, e.g. '-Root'.
.PARAMETER ConfigKey
    The configuration key that supplies the answer up front, for callers whose
    answer lives in a file rather than on the command line.
#>
    [CmdletBinding()]
    param(
        [string]$Question,
        [string]$ParameterName,
        [string]$ConfigKey
    )
    if (Test-YurunaCanPrompt) { return }
    $what = if ([string]::IsNullOrWhiteSpace($Question)) { 'A question' } else { $Question.Trim() }
    $how = @()
    if ($ParameterName) { $how += "pass $ParameterName" }
    if ($ConfigKey)     { $how += "set $ConfigKey" }
    $tail = if ($how.Count) { " Answer it in advance: $($how -join ', or ')." } else { '' }
    throw "$what -- this run cannot ask: no operator can see the question or answer it.$tail"
}

function Get-CachingProxyServicePort {
<#
.SYNOPSIS
    Resolve the client-facing caching-proxy-service port for one of the supported
    schemes (http / https / ftp), honoring per-scheme env-var overrides
    with squid-style defaults.
.DESCRIPTION
    Reads `$env:YURUNA_CACHING_PROXY_SERVICE_<SCHEME>_PORT`. Empty / missing /
    non-integer values fall through to the squid defaults: 3128 for HTTP,
    3129 for HTTPS, 3128 for FTP. The FTP knob is reserved for callers
    extending the harness (squid handles FTP via HTTP CONNECT today, so
    out-of-the-box code uses 3128 -- same value as HTTP).

    Companion to YURUNA_CACHING_PROXY_SERVICE_IP: clients that need to point at
    a non-default external squid (different IP AND/OR different port)
    set both knobs together.
.OUTPUTS
    [int]
.EXAMPLE
    Get-CachingProxyServicePort                       # 3128 (or override)
    Get-CachingProxyServicePort -Scheme https         # 3129 (or override)
#>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [ValidateSet('http','https','ftp')]
        [string]$Scheme = 'http'
    )
    $envVar = "YURUNA_CACHING_PROXY_SERVICE_$($Scheme.ToUpperInvariant())_PORT"
    $val = [System.Environment]::GetEnvironmentVariable($envVar)
    if ($val) {
        $parsed = 0
        if ([int]::TryParse($val, [ref]$parsed) -and $parsed -gt 0 -and $parsed -lt 65536) {
            return $parsed
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_baf284244c809741' -Arguments @{ envVar = "${envVar}"; val = "$val" })
    }
    switch ($Scheme) {
        'http'  { return 3128 }
        'https' { return 3129 }
        'ftp'   { return 3128 }
    }
}

function Test-IPv4Address {
<#
.SYNOPSIS
    Strict IPv4 dotted-quad validator.
.DESCRIPTION
    Returns $true iff the input is a canonical decimal IPv4 address:
    exactly four dot-separated octets, each octet is digits-only with no
    leading zero (except the lone digit '0'), and each numeric value is
    in 0..255. Rejects "999.999.999.999", "01.2.3.4", "1.2.3", "1.2.3.4 ",
    null, empty, and shortened forms.

    Provided here because the loose regex '^\d+\.\d+\.\d+\.\d+$' accepts
    out-of-range octets and gives false confidence (downstream TCP
    connect fails, but only after we've already passed validation).
    [System.Net.IPAddress]::TryParse is not strict enough either -- it
    accepts shortened/hex/octal forms.
.OUTPUTS
    [bool]
.EXAMPLE
    Test-IPv4Address '192.168.1.1'        # True
    Test-IPv4Address '999.999.999.999'    # False
    Test-IPv4Address '01.2.3.4'           # False (leading zero)
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Position = 0, ValueFromPipeline = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Address
    )
    process {
        if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
        $parts = $Address -split '\.'
        if ($parts.Count -ne 4) { return $false }
        foreach ($p in $parts) {
            if ($p -notmatch '^(?:0|[1-9]\d{0,2})$') { return $false }
            if ([int]$p -gt 255) { return $false }
        }
        return $true
    }
}

function Test-Ipv6Address {
<#
.SYNOPSIS
    Strict IPv6 validator.
.DESCRIPTION
    Returns $true iff the input parses as a canonical IPv6 address.
    Accepts the standard hex-colon forms ("::1", "fe80::1", full
    "2001:db8:0:0:0:0:0:1"), the IPv4-mapped form ("::ffff:192.0.2.1"),
    and a trailing zone-id ("fe80::1%en0", "fe80::1%3" -- RFC 4007/6874);
    the zone is host-local, stripped before parsing.

    Implementation uses [System.Net.IPAddress]::TryParse and then
    requires AddressFamily=InterNetworkV6 so an IPv4 input ("1.2.3.4")
    that TryParse happily accepts is rejected here. URL-bracket forms
    ("[::1]", "[::1]:8080") are rejected because brackets are URL
    syntax, not part of the address.
.OUTPUTS
    [bool]
.EXAMPLE
    Test-Ipv6Address '::1'                      # True
    Test-Ipv6Address 'fe80::1%en0'              # True
    Test-Ipv6Address 'gggg::1'                  # False
    Test-Ipv6Address '1.2.3.4'                  # False (v4, not v6)
    Test-Ipv6Address '[::1]'                    # False (URL brackets)
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Position = 0, ValueFromPipeline = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Address
    )
    process {
        if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
        # Reject URL-bracket forms ("[::1]", "[::1]:8080"). .NET 7+'s
        # IPAddress.TryParse silently accepts them, but brackets are URL
        # syntax, not part of the address itself.
        if ($Address -match '[\[\]]') { return $false }
        # RFC 4007 zone-id is not part of the address; strip before parse.
        $candidate = $Address
        $pct = $candidate.IndexOf('%')
        if ($pct -ge 0) { $candidate = $candidate.Substring(0, $pct) }
        # Reject any whitespace inside the address (TryParse may tolerate
        # leading/trailing whitespace in some runtimes).
        if ($candidate -match '\s') { return $false }
        $ip = $null
        if (-not [System.Net.IPAddress]::TryParse($candidate, [ref]$ip)) { return $false }
        return $ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6
    }
}

function Test-YurunaServiceHealth {
    <#
    .SYNOPSIS
        Probes a service health endpoint with bounded retries and no proxy.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Address,
        [int]$DefaultPort = 80,
        [int]$Attempts = 3,
        [int]$TimeoutSeconds = 10,
        [int]$BackoffMs = 500,
        [scriptblock]$Request = { param($Uri, $Timeout) Invoke-WebRequest -Uri $Uri -NoProxy -TimeoutSec $Timeout -ErrorAction Stop }
    )
    $target = $Address.Trim()
    if (-not $target) { return $false }
    $target = Format-IPUrlHost -Address $target
    if ($DefaultPort -ne 80 -and ($target -notmatch ':' -or $target -match '^\[[^\]]+\]$')) { $target = "${target}:$DefaultPort" }
    $url = "http://$target/healthz"
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        if ($attempt -gt 1 -and $BackoffMs -gt 0) { Start-Sleep -Milliseconds $BackoffMs }
        try {
            Write-Verbose "Health probe $url attempt $attempt."
            $response = & $Request $url $TimeoutSeconds
            if ([int]$response.StatusCode -eq 200) { return $true }
            Write-Verbose "Health probe $url attempt $attempt returned HTTP $($response.StatusCode)."
        } catch { Write-Verbose "Health probe $url attempt $attempt failed: $($_.Exception.Message)" }
    }
    return $false
}

function Format-IPUrlHost {
<#
.SYNOPSIS
    Returns the input wrapped in square brackets when it is a valid
    IPv6 address; otherwise returns it unchanged.
.DESCRIPTION
    Used when embedding an IP into a URL host component (RFC 3986 /
    6874). IPv6 needs to be bracketed so the URL's colon-prefixed
    port doesn't get glued onto the address; IPv4 addresses and DNS
    hostnames are passed through verbatim.
.OUTPUTS
    [string]
.EXAMPLE
    Format-IPUrlHost '192.168.1.1'        # 192.168.1.1
    Format-IPUrlHost '2001:db8::1'        # [2001:db8::1]
    Format-IPUrlHost 'host.local'         # host.local
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Position = 0, Mandatory, ValueFromPipeline = $true)]
        [AllowEmptyString()]
        [string]$Address
    )
    process {
        if (Test-Ipv6Address $Address) { return "[$Address]" }
        return $Address
    }
}

function Test-IPAddress {
<#
.SYNOPSIS
    True if input is a valid IPv4 OR IPv6 address.
.DESCRIPTION
    Convenience wrapper for callsites that legitimately accept either
    family -- operator-set env vars, parameters, files written by the
    harness. Internally combines Test-IPv4Address and Test-Ipv6Address;
    rejects the same edge cases each does (out-of-range octets, garbage
    hex, URL-bracket forms, shortened-IPv4 forms, etc.).
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Position = 0, ValueFromPipeline = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Address
    )
    process {
        return ((Test-IPv4Address $Address) -or (Test-Ipv6Address $Address))
    }
}

function Select-YurunaRoutableAddress {
<#
.SYNOPSIS
    Pick the address a host should actually dial out of a candidate list.
.DESCRIPTION
    One definition of "an address worth returning", because guest address
    discovery asks the same question from many places -- three sources in the
    libvirt driver, two stages in the Hyper-V driver, the standalone fallbacks
    in the SSH module -- and every copy of the rule is another place for it to
    drift. Drift here is not cosmetic: an unfiltered answer hands a caller
    169.254.x or ::1 as though it were the guest, and the connect failure that
    follows names the address rather than the discovery that produced it.

    The rule has two halves. IPv4 is preferred over IPv6 whenever both are
    offered, because the port-map forwarders bind v4 sockets -- but a v6 address
    is still returned when no v4 exists, so a v6-only guest resolves rather than
    reading as absent. And loopback and link-local are rejected in both
    families: they are syntactically fine and provably not the guest.

    Order within a family is preserved, so a caller that has already sorted its
    candidates by preference keeps that ordering.
.PARAMETER Address
    Candidate addresses, in the caller's own preference order. Blanks and
    non-addresses are ignored rather than rejected, so a caller can pass raw
    parse output without pre-cleaning it.
.OUTPUTS
    [string] the chosen address, or $null when no candidate qualifies.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][AllowNull()][string[]]$Address)
    if (-not $Address) { return $null }
    $v4 = @()
    $v6 = @()
    foreach ($candidate in $Address) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $trimmed = $candidate.Trim()
        if (Test-IPv4Address $trimmed) {
            if ($trimmed -notmatch '^(127\.|169\.254\.)') { $v4 += $trimmed }
            continue
        }
        if (Test-Ipv6Address $trimmed) {
            if ($trimmed -inotmatch '^(::1$|fe80:)') { $v6 += $trimmed }
        }
    }
    if ($v4.Count) { return [string]$v4[0] }
    if ($v6.Count) { return [string]$v6[0] }
    return $null
}

function Get-YurunaGitInstallRoot {
    <#
    .SYNOPSIS
        The install root of Git for Windows, from the path of its git.exe.
    .DESCRIPTION
        Git for Windows puts git.exe on PATH from <root>\cmd, and carries
        bin\git.exe and mingw64\bin\git.exe too. Its bundled tools
        (usr\bin\openssl.exe, bin\bash.exe) are found under that root whether
        Git was installed for the machine (Program Files) or for one account
        (%LOCALAPPDATA%\Programs\Git). Either separator is accepted, so the
        answer does not depend on the platform the code runs on.
    .PARAMETER GitPath
        The resolved path of git.exe.
    .OUTPUTS
        [string] the root, or $null when the path is not one of those three.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$GitPath)
    if ("$GitPath" -match '\A(?<root>.+?)[\\/](?:cmd|bin|mingw64[\\/]bin)[\\/]git(?:\.exe)?\z') { return $Matches['root'] }
    return $null
}

# --- REGION: Get-YurunaHostDataRoot
function Get-YurunaHostDataRoot {
    <#
    .SYNOPSIS
        Resolve the checkout directory for persistent host data such as KVM disks and local SMB backing files.
    .DESCRIPTION
        Git ignores this directory. Keep the SMB files, VM disks and runner files in different directories.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))

    return (Join-Path $RepoRoot 'data')
}

function ConvertTo-Sha512CryptHash {
<#
.SYNOPSIS
    Returns the SHA-512 ($6$) crypt hash for a plaintext password.
    Cross-host helper for guest user-data / autoinstall password fields.
.DESCRIPTION
    Wraps `openssl passwd -6` with two non-negotiable guarantees:

    1. The plaintext is passed AFTER the `--` end-of-options marker.
       A plaintext may legitimately begin with `-` (an operator-supplied
       vault password, for one). Without `--`,
       `openssl passwd -6 -4aWj*CRw` parses `-4aWj*CRw` as an unknown
       option flag, prints `passwd: Use -help for summary` to stderr,
       returns nothing on stdout, and exits non-zero. The cycle then
       writes a malformed (or empty) HASH_PLACEHOLDER into cloud-init
       user-data and the guest comes up with no working password.
       Any future password-handling consumer should pass plaintext
       AFTER `--` (or via stdin) for the same reason.

    2. The shape of the result is validated (`$6$...`) before return.
       Older openssl builds lack `-6`; we surface a clear error rather
       than substituting a bogus hash.

    Platform-specific binary probe (Git for Windows paths, Homebrew
    paths, PATH fallback on Linux) lives here, shared by the three
    parallel per-host New-GuestVM.ps1 scripts so the path logic stays in one
    place instead of drifting across copies.

    The plaintext is briefly visible in the openssl process's argv
    while it runs (process listings). This is acceptable in the
    repo's threat model: vault.yml itself stores plaintext on disk
    (see framework/runner/extension/authentication/default.psm1 -- Set-Password
    docstring), and the harness runs in a private dev context.
    `-stdin` is the stricter alternative but introduces a CRLF/encoding
    surface on Windows pwsh that the `--` form sidesteps.
.PARAMETER Plaintext
    The plaintext password to hash. Must be nonempty.
.PARAMETER OpenSslPath
    Optional explicit path to an openssl binary, bypassing the probe.
    Mostly useful for tests.
.OUTPUTS
    [string] -- the `$6$<salt>$<hash>` crypt string.
#>
    [CmdletBinding()]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingPlainTextForPassword', '',
        Justification = 'Plaintext IS the input; this function exists to convert it to a hash. Vault context is plaintext-on-disk by design.')]
    param(
        [Parameter(Mandatory)][string]$Plaintext,
        [string]$OpenSslPath
    )
    if (-not $Plaintext) { throw (Format-YurunaOperatorMessage -Key 'automation.operator_e89fa5a7953b2b69') }

    $candidates = @()
    if ($OpenSslPath) {
        $candidates += $OpenSslPath
    } else {
        if ($IsWindows) {
            # Git installed for one account lives under its profile, not under
            # Program Files: the copy beside the git.exe on PATH comes first.
            $gitRoot = Get-YurunaGitInstallRoot -GitPath (Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
            if ($gitRoot) { $candidates += @("$gitRoot\usr\bin\openssl.exe", "$gitRoot\mingw64\bin\openssl.exe") }
            $candidates += @(
                "$env:ProgramFiles\Git\usr\bin\openssl.exe",
                "$env:ProgramFiles\Git\mingw64\bin\openssl.exe",
                "$env:ProgramFiles\OpenSSL-Win64\bin\openssl.exe",
                "${env:ProgramFiles(x86)}\OpenSSL-Win32\bin\openssl.exe"
            )
        } elseif ($IsMacOS) {
            $candidates += @(
                '/opt/homebrew/opt/openssl@3/bin/openssl',
                '/opt/homebrew/opt/openssl/bin/openssl',
                '/usr/local/opt/openssl@3/bin/openssl',
                '/usr/local/opt/openssl/bin/openssl'
            )
        }
        $candidates += 'openssl'
    }

    foreach ($p in $candidates) {
        if ($p -ne 'openssl' -and -not (Test-Path -LiteralPath $p)) { continue }
        try {
            # `--` MUST stay -- a leading dash in $Plaintext would
            # otherwise be parsed as an option. See function description.
            $raw = (& $p passwd -6 -- $Plaintext 2>$null)
            if ($LASTEXITCODE -eq 0 -and $raw) {
                $hash = ([string]$raw).Trim()
                if ($hash.StartsWith('$6$')) {
                    Write-Verbose "ConvertTo-Sha512CryptHash: hashed via '$p'"
                    return $hash
                }
            }
        } catch {
            Write-Verbose "ConvertTo-Sha512CryptHash: '$p' not usable: $($_.Exception.Message)"
        }
    }
    throw (Format-YurunaOperatorMessage -Key 'automation.operator_d8870f8f0c55a665' -Arguments @{ join = "$($candidates -join ', ')" })
}

function ConvertTo-YurunaMacAddress {
<#
.SYNOPSIS
    Normalize and validate a MAC address to canonical AA:BB:CC:DD:EE:FF.
.DESCRIPTION
    Accepts the three common notations -- colon-separated, dash-separated,
    and bare 12-hex-digit -- and returns the canonical uppercase
    colon-separated form. Callers reformat from the canonical form to
    their platform's native notation (Hyper-V StaticMacAddress takes bare
    hex; virt-install and UTM config.plist take colons).

    Returns $null (with a Warning naming the reason) when the input is
    not a usable unicast MAC:
      * not 12 hex digits after separator removal, or mixed separators;
      * multicast (first octet's least-significant bit set) -- DHCP
        cannot lease to a multicast source address;
      * all-zeros -- rejected by every hypervisor.

    Additionally warns (but still returns the MAC) when the
    locally-administered bit (0x02 of the first octet) is NOT set: a
    globally-unique OUI address can collide with real hardware on the
    LAN. Pick from the x2/x6/xA/xE second-hex-digit ranges to stay safe.
.OUTPUTS
    [string] canonical MAC, or $null when invalid.
.EXAMPLE
    ConvertTo-YurunaMacAddress '02-11-22-33-44-55'   # '02:11:22:33:44:55'
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$MacAddress)

    $trimmed = $MacAddress.Trim()
    # One notation at a time: colon-separated, dash-separated, or bare.
    # A permissive strip-all-separators pass would accept mixed forms
    # like '02:11-22...' that are more likely typos than intent.
    if ($trimmed -notmatch '^([0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{2}(-[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{12})$') {
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_3c501632d2ed2862' -Arguments @{ macAddress = "$MacAddress" })
        return $null
    }
    $bare = ($trimmed -replace '[:-]', '').ToUpperInvariant()
    if ($bare -eq '000000000000') {
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_a6692253a1a34a18' -Arguments @{ macAddress = "$MacAddress" })
        return $null
    }
    $firstOctet = [Convert]::ToInt32($bare.Substring(0, 2), 16)
    if ($firstOctet -band 0x01) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_5d063be800d28f8d' -Arguments @{ macAddress = "$MacAddress" })
        return $null
    }
    if (-not ($firstOctet -band 0x02)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_951861044b696fe1' -Arguments @{ macAddress = "$MacAddress" })
    }
    return (($bare -split '(..)' | Where-Object { $_ }) -join ':')
}

function Get-YurunaHostMacSeed {
<#
.SYNOPSIS
    The stable per-host string the guest MAC derivation is keyed on.
.DESCRIPTION
    Prefers this host's Yuruna id (runtime/host.uuid) -- opaque, stable across
    reboots, and preserved by the reimage-reclaim flow, so a rebuilt host keeps
    handing its guests the same MACs and therefore the same DHCP leases.

    Falls back to the machine's hostname when no id exists yet (a host that has
    never completed a cycle). The fallback is deliberately NOT a random value: a
    random seed would give every guest a new MAC on every build, which is the
    behavior this whole mechanism exists to remove.
.OUTPUTS
    [string] a nonempty seed.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowEmptyString()][string]$HostID = '')

    if (-not [string]::IsNullOrWhiteSpace($HostID)) { return $HostID.Trim() }
    foreach ($dir in @($env:YURUNA_RUNTIME_DIR, (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'data/runtime'))) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        $uuidFile = Join-Path $dir 'host.uuid'
        if (Test-Path -LiteralPath $uuidFile) {
            try {
                $uuid = (Get-Content -Raw -LiteralPath $uuidFile -ErrorAction Stop).Trim()
                if (-not [string]::IsNullOrWhiteSpace($uuid)) { return $uuid }
            } catch { Write-Verbose "Get-YurunaHostMacSeed: unreadable $uuidFile" }
        }
    }
    try { $name = [System.Net.Dns]::GetHostName() } catch { $name = '' }
    if (-not [string]::IsNullOrWhiteSpace($name)) {
        Write-Verbose "Get-YurunaHostMacSeed: no host.uuid yet; keying guest MACs on hostname '$name'."
        return $name.Trim()
    }
    return 'yuruna-unidentified-host'
}

function Get-YurunaGuestMacAddress {
<#
.SYNOPSIS
    The deterministic MAC for one (Yuruna host, VM name) pair: the same host
    rebuilding the same guest always gets the same address back.
.DESCRIPTION
    See ../../docs/network.md#defining-deterministic-guest-mac-addresses for why
    this exists and the 42:HH:HH:VV:VV:VV layout it produces.
.PARAMETER VMName
    The name to key on. Callers building a guest pass the identity that guest
    will keep for its whole life -- its cloud-init hostname where the sequence
    declares one, the VM name otherwise -- NOT necessarily the name the VM
    carries at the moment of the call. A guest is built in a per-kind slot and
    promoted out of it, and keying on the transient name would move its address
    mid-life; see Test-YurunaGuestMacMatchesName for what that costs.
.PARAMETER HostID
    Override the host seed. Omitted, it is resolved from runtime/host.uuid.
.OUTPUTS
    [string] canonical uppercase MAC, e.g. '42:A3:F1:9C:22:0B'.
.EXAMPLE
    Get-YurunaGuestMacAddress -VMName 'test-guest.ubuntu.server.24-01'
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter()][AllowEmptyString()][string]$HostID = ''
    )
    $seed = Get-YurunaHostMacSeed -HostID $HostID
    # Case- and whitespace-insensitive: an operator retyping a VM name with
    # different casing must not produce a second MAC for the same slot.
    $seedKey = $seed.Trim().ToLowerInvariant()
    $vmKey   = "$seedKey|$($VMName.Trim().ToLowerInvariant())"

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hostHash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($seedKey))
        $vmHash   = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($vmKey))
    } finally { $sha.Dispose() }

    $octets = @('42') +
              @($hostHash[0..1] | ForEach-Object { $_.ToString('X2') }) +
              @($vmHash[0..2]   | ForEach-Object { $_.ToString('X2') })
    $mac = $octets -join ':'
    # Round-trip through the validator so this function can never emit something
    # the platform writers would reject; it also normalizes the casing.
    $checked = ConvertTo-YurunaMacAddress -MacAddress $mac
    if (-not $checked) { throw "Get-YurunaGuestMacAddress produced an invalid MAC '$mac' for VM '$VMName'." }
    return $checked
}

function Test-YurunaGuestMacMatchesName {
<#
.SYNOPSIS
    Is this NIC still carrying the address that $VMName derives?
.DESCRIPTION
    The question a rename has to answer before it touches a NIC. A guest is
    built in a per-kind slot and promoted out of it, and the address it carries
    tells you which of the two it belongs to:

      * derived from the name being left behind -- the address belongs to the
        NAME, not the guest. Leaving it there strands the slot's address on a VM
        that no longer answers to that name, and the next build of the slot asks
        for one already in use. It has to move with the rename.
      * anything else -- the guest was pinned to its own durable identity at
        build time and has been running on that address ever since. Moving it
        re-DHCPs a guest whose own state may already record its address (a
        kubeadm control plane pins one into certificates, etcd URLs and every
        kubeconfig), which no reboot recovers from.

    Comparison is notation-insensitive: hypervisors report the NIC in whichever
    of the three forms they prefer (Hyper-V bare hex, libvirt lowercase colons,
    UTM uppercase colons), and all three must compare equal to the canonical
    derived value.
.PARAMETER MacAddress
    The address the NIC currently carries, in any notation
    ConvertTo-YurunaMacAddress accepts. Empty or unparseable returns $false --
    an address that could not be read is not evidence of a match.
.PARAMETER VMName
    The name to derive the comparison address from.
.PARAMETER HostID
    Override the host seed. Omitted, it is resolved from runtime/host.uuid.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$MacAddress,
        [Parameter(Mandatory)][string]$VMName,
        [Parameter()][AllowEmptyString()][string]$HostID = ''
    )
    if ([string]::IsNullOrWhiteSpace($MacAddress)) { return $false }
    # Normalize by hand rather than through ConvertTo-YurunaMacAddress: this is
    # a question, not an assertion, and a NIC carrying something unparseable is
    # a legitimate "no" that must not print a warning on the way out.
    $bare = ($MacAddress.Trim() -replace '[:-]', '').ToUpperInvariant()
    if ($bare -notmatch '^[0-9A-F]{12}$') { return $false }
    $derived = (Get-YurunaGuestMacAddress -VMName $VMName -HostID $HostID) -replace ':', ''
    return ($bare -eq $derived)
}

# --- REGION: Rename address ledger
# What each rename left on a VM's primary NIC, for the rename that undoes it.
# Global, so the defensive -Force re-imports of this module between a rename
# and the rename back keep it; process memory, built even under -WhatIf.
if (-not (Get-Variable -Name 'YurunaRenameMacLedger' -Scope Global -ErrorAction SilentlyContinue)) {
    Set-Variable -Name 'YurunaRenameMacLedger' -Scope Global -Value @{} -WhatIf:$false -Confirm:$false
}
$script:RenameMacLedger = Get-Variable -Name 'YurunaRenameMacLedger' -Scope Global -ValueOnly

function ConvertTo-YurunaBareMac {
    # Twelve uppercase hex digits, or '' for an address that cannot be read.
    param([AllowEmptyString()][string]$MacAddress)
    if ([string]::IsNullOrWhiteSpace($MacAddress)) { return '' }
    $bare = ($MacAddress.Trim() -replace '[:-]', '').ToUpperInvariant()
    if ($bare -notmatch '^[0-9A-F]{12}$') { return '' }
    return $bare
}

function Resolve-YurunaRenameMac {
<#
.SYNOPSIS
    The address a VM's primary NIC should carry after a rename, or '' to leave
    the address it has.
.DESCRIPTION
    Test-YurunaGuestMacMatchesName decides which addresses move with a rename:
    one derived from the name being left belongs to that name, and takes the
    address the new name derives. Applied again in the other direction, that
    rule does not undo itself. A guest pinned at build time to an identity equal
    to the name it is promoted to -- a guest whose hostname is its snapshot id --
    keeps its address on the way in, and on the way back carries exactly the
    address the name being left derives, so the rule would move it.

    So a rename that returns a VM to the name it had before restores the address
    it carried under that name, as recorded by Register-YurunaRenameMac, while
    the NIC still carries what that earlier rename left on it. Every other
    rename follows the rule.
.PARAMETER MacAddress
    The address the NIC carries now, in any notation ConvertTo-YurunaMacAddress
    accepts.
.PARAMETER VMName
    The name being left.
.PARAMETER NewName
    The name the VM is renamed to.
.PARAMETER HostID
    Override the host seed. Omitted, it is resolved from runtime/host.uuid.
.OUTPUTS
    [string] the canonical uppercase address to write, or ''.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$MacAddress,
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$NewName,
        [Parameter()][AllowEmptyString()][string]$HostID = ''
    )
    $current = ConvertTo-YurunaBareMac -MacAddress $MacAddress
    $earlier = $script:RenameMacLedger["$($NewName.Trim().ToLowerInvariant())|$($VMName.Trim().ToLowerInvariant())"]
    if ($current -and $earlier -and $earlier.After -eq $current) {
        if ($earlier.Before -eq $current) { return '' }
        # Formatted here rather than through ConvertTo-YurunaMacAddress: the
        # address being restored is the one the NIC had, and that validator
        # warns about an address it did not derive.
        return (($earlier.Before -split '(..)' | Where-Object { $_ }) -join ':')
    }
    if (Test-YurunaGuestMacMatchesName -MacAddress $MacAddress -VMName $VMName -HostID $HostID) {
        return Get-YurunaGuestMacAddress -VMName $NewName -HostID $HostID
    }
    return ''
}

function Register-YurunaRenameMac {
<#
.SYNOPSIS
    Record the address a completed rename left on a VM's primary NIC, so the
    rename that undoes it can restore the one before (Resolve-YurunaRenameMac).
.PARAMETER VMName
    The name the rename left.
.PARAMETER NewName
    The name the VM carries now.
.PARAMETER Before
    The address the NIC carried before the rename.
.PARAMETER After
    The address it carries now.
#>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$NewName,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Before,
        [Parameter(Mandatory)][AllowEmptyString()][string]$After
    )
    $from = $VMName.Trim().ToLowerInvariant()
    $to = $NewName.Trim().ToLowerInvariant()
    # The rename this one undid is spent; a later rename back is a new decision.
    $null = $script:RenameMacLedger.Remove("$to|$from")
    $beforeBare = ConvertTo-YurunaBareMac -MacAddress $Before
    $afterBare = ConvertTo-YurunaBareMac -MacAddress $After
    if ($beforeBare -and $afterBare) { $script:RenameMacLedger["$from|$to"] = @{ Before = $beforeBare; After = $afterBare } }
    else { $null = $script:RenameMacLedger.Remove("$from|$to") }
}

function ConvertTo-IPv4UInt32 {
<#
.SYNOPSIS
    Convert a dotted-quad IPv4 string to its 32-bit numeric value.
.DESCRIPTION
    Folds the four octets by hand rather than going through
    [System.Net.IPAddress]::GetAddressBytes() + [BitConverter]::ToUInt32.
    GetAddressBytes returns network (big-endian) order, and BitConverter
    reads host order, so on a little-endian machine that pair silently
    reverses the octets. The reversed value still compares cleanly against
    another reversed value, but NOT against a mask -- the bug surfaces only
    as a wrong subnet verdict, never as an exception. Manual folding has no
    endianness to get wrong.

    Returns $null when the input is not a strict dotted-quad, so callers
    can treat "unparseable" and "out of range" identically.
.OUTPUTS
    [System.Nullable[uint32]] the numeric address, or $null.
.EXAMPLE
    ConvertTo-IPv4UInt32 '192.168.64.2'   # 3232251906
#>
    [CmdletBinding()]
    [OutputType([uint32])]
    param(
        [Parameter(Position = 0)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Address
    )
    if (-not (Test-IPv4Address $Address)) { return $null }
    $o = $Address -split '\.'
    return [uint32](([uint32]$o[0] * 16777216) + ([uint32]$o[1] * 65536) + ([uint32]$o[2] * 256) + [uint32]$o[3])
}

function Get-HostIPv4Subnet {
<#
.SYNOPSIS
    Enumerate the live IPv4 subnets the host is directly attached to.
.DESCRIPTION
    Returns one object per usable IPv4 interface address, carrying the
    numeric address, numeric mask and numeric network so callers can do
    membership tests without re-parsing.

    Parses `/sbin/ifconfig` on macOS rather than using
    [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
    or `ipconfig getiflist`. Both of those OMIT the vmnet bridge (bridge100)
    that every UTM guest is attached to, so a membership test built on them
    rejects every legitimate guest address. `ifconfig` with no arguments is
    the only enumeration on macOS that lists it.

    macOS prints the netmask in HEX (`netmask 0xffffff00`), not dotted-quad.
    Code that parses it as an address yields a mask of 0, which makes every
    candidate compare as on-link -- a guard that looks like it works and
    silently permits nothing. The hex form is required here.

    Loopback (127.0.0.0/8) and link-local (169.254.0.0/16) addresses are
    excluded: a candidate must never be judged reachable because it happens
    to share a subnet with lo0 or an autoconfigured stub.

    On a non-macOS host, or when the enumeration yields nothing, an EMPTY
    array is returned. Callers must treat empty as "unknown", never as
    "nothing is on-link" -- see Get-IPv4OnLinkVerdict.
.PARAMETER IfconfigText
    Pre-captured `ifconfig` output to parse instead of invoking it. Lets
    callers and tests exercise the parser against a fixed interface table.
.OUTPUTS
    [pscustomobject[]] with Address, AddressValue, MaskValue, NetworkValue,
    PrefixLength.
#>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([string]$IfconfigText)

    $text = $IfconfigText
    if (-not $PSBoundParameters.ContainsKey('IfconfigText')) {
        if (-not $IsMacOS) { return @() }
        try {
            $text = (& /sbin/ifconfig 2>$null) -join "`n"
        } catch {
            Write-Debug "Get-HostIPv4Subnet: ifconfig enumeration failed: $($_.Exception.Message)"
            return @()
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return @() }

    $result = @()
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -notmatch '^\s+inet (\d+\.\d+\.\d+\.\d+)\s+netmask\s+0x([0-9a-fA-F]{8})') { continue }
        $addr = $Matches[1]
        $maskHex = $Matches[2]
        if ($addr -match '^(127\.|169\.254\.)') { continue }
        $addrVal = ConvertTo-IPv4UInt32 $addr
        if ($null -eq $addrVal) { continue }
        $maskVal = [uint32][Convert]::ToUInt32($maskHex, 16)
        # A zero mask would make every candidate on-link. Treat it as an
        # unusable entry rather than an all-permitting one.
        if ($maskVal -eq [uint32]0) { continue }
        $prefix = 0
        for ($bit = 31; $bit -ge 0; $bit--) {
            if (($maskVal -shr $bit) -band [uint32]1) { $prefix++ } else { break }
        }
        $result += [pscustomobject]@{
            Address      = $addr
            AddressValue = $addrVal
            MaskValue    = $maskVal
            NetworkValue = [uint32]($addrVal -band $maskVal)
            PrefixLength = $prefix
        }
    }
    return , ([pscustomobject[]]$result)
}

function Get-TcpConnectionOutcome {
<#
.SYNOPSIS
    Connect to $IPAddress:$Port within $TimeoutMs and report WHAT happened, not
    merely whether it worked.
.DESCRIPTION
    A failed TCP connect carries two opposite diagnoses and a bool cannot hold
    either of them:

      * 'refused' -- the peer sent an RST. The host is up and the path to it
        works; nothing is listening on that port. A service is down, restarting,
        or was never started. It comes back in milliseconds.
      * 'timeout' -- nothing answered before the deadline. Now the PATH is the
        suspect: a peer that vanished, a bridge that stopped forwarding, an
        uplink that roamed, or a peer too loaded to accept.

    Collapsing those into "did not answer within Ns" sends the reader hunting
    through the network for a fault that is entirely inside the peer, and throws
    away the tell that distinguishes them -- the elapsed time. Tens of
    milliseconds against a 3000 ms budget is not a timeout, it is a refusal.

    ElapsedMs is returned for exactly that reason: a caller that prints it makes
    the distinction legible even to a reader who does not know these outcomes
    exist.
.PARAMETER TimeoutMs
    Deadline for the connect. Bounds only the 'timeout' verdict; a refusal
    returns as fast as the peer answers.
.OUTPUTS
    [hashtable] @{
        Outcome   = 'reachable' | 'refused' | 'timeout' | 'unreachable' | 'error'
        Reachable = [bool] Outcome -eq 'reachable'
        ElapsedMs = [int]
        Detail    = socket error text, '' when there was none
        SocketErrorCode = socket error enum name, '' when there was none
        SocketAddressFamily = connected socket family, '' when unknown
        RemoteAddress = connected peer IP, '' when no connection was established
        RemoteAddressFamily = connected peer IP family, '' when unknown
    }
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$IPAddress,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 3000
    )
    $sw      = [System.Diagnostics.Stopwatch]::StartNew()
    $tcp     = New-Object System.Net.Sockets.TcpClient
    $outcome = 'timeout'
    $detail  = ''
    $socketErrorCode = ''
    $socketAddressFamily = ''
    $remoteAddress = ''
    $remoteAddressFamily = ''
    try {
        $async = $tcp.BeginConnect($IPAddress, $Port, $null, $null)
        if ($async.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            # The wait completing means the operation FINISHED, not that it
            # succeeded -- a refusal completes it just as much as a connect
            # does. EndConnect is what surfaces which, and calling it is also
            # what releases the async operation instead of abandoning it.
            try {
                $tcp.EndConnect($async)
                $outcome = if ($tcp.Connected) { 'reachable' } else { 'refused' }
                if ($tcp.Connected) {
                    # Reading Client before hostname dialing can initialize a
                    # socket and change the runtime's address selection. Capture
                    # the actual connected socket only after it has succeeded.
                    $socketAddressFamily = [string]$tcp.Client.AddressFamily
                    $peer = $tcp.Client.RemoteEndPoint.Address
                    if ($peer.IsIPv4MappedToIPv6) { $peer = $peer.MapToIPv4() }
                    $remoteAddress = $peer.ToString()
                    $remoteAddressFamily = [string]$peer.AddressFamily
                }
            } catch {
                $detail = $_.Exception.Message
                # The SocketException can arrive wrapped; walk to it rather
                # than matching on message text, which is localized.
                $ex = $_.Exception
                while ($ex -and -not ($ex -is [System.Net.Sockets.SocketException])) { $ex = $ex.InnerException }
                $socketErrorCode = if ($ex) { [string]$ex.SocketErrorCode } else { '' }
                switch ($socketErrorCode) {
                    'ConnectionRefused'  { $outcome = 'refused' }
                    'HostUnreachable'    { $outcome = 'unreachable' }
                    'NetworkUnreachable' { $outcome = 'unreachable' }
                    'HostDown'           { $outcome = 'unreachable' }
                    'TimedOut'           { $outcome = 'timeout' }
                    default              { $outcome = 'error' }
                }
            }
        }
    } catch {
        $detail  = $_.Exception.Message
        $outcome = 'error'
        $ex = $_.Exception
        while ($ex -and -not ($ex -is [System.Net.Sockets.SocketException])) { $ex = $ex.InnerException }
        $socketErrorCode = if ($ex) { [string]$ex.SocketErrorCode } else { '' }
    } finally {
        $tcp.Close()
        $sw.Stop()
    }
    return @{
        Outcome   = $outcome
        Reachable = ($outcome -eq 'reachable')
        ElapsedMs = [int]$sw.ElapsedMilliseconds
        Detail    = $detail
        SocketErrorCode = $socketErrorCode
        SocketAddressFamily = $socketAddressFamily
        RemoteAddress = $remoteAddress
        RemoteAddressFamily = $remoteAddressFamily
    }
}

function Get-TcpOutcomeExplanation {
<#
.SYNOPSIS
    One sentence saying what a Get-TcpConnectionOutcome result means and where to
    go looking. Shared so every caller phrases the same finding the same way.
.PARAMETER Outcome
    A Get-TcpConnectionOutcome hashtable.
.PARAMETER Endpoint
    How to name the target in the sentence, e.g. "192.168.64.4:3128".
.OUTPUTS
    [string]
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Outcome,
        [Parameter(Mandatory)][string]$Endpoint
    )
    $ms = [int]$Outcome.ElapsedMs
    switch ([string]$Outcome.Outcome) {
        'reachable'   { return "$Endpoint accepted in ${ms} ms." }
        'refused'     { return "$Endpoint REFUSED the connection in ${ms} ms -- the host answered, so the network path is fine and nothing is listening on that port. The service is down, restarting, or was never started." }
        'timeout'     { return "$Endpoint did not answer within ${ms} ms -- nothing responded at all, so the path is the suspect: the peer is gone, a bridge stopped forwarding, the uplink roamed, or the peer is too loaded to accept." }
        'unreachable' { return "$Endpoint is unreachable after ${ms} ms -- the network rejected the route before any peer was contacted (no interface, no route, or a host that is down)." }
        default       { return "$Endpoint could not be probed after ${ms} ms: $($Outcome.Detail)" }
    }
}

function Get-IPv4OnLinkVerdict {
<#
.SYNOPSIS
    Decide whether an IPv4 address sits on a subnet the host is attached to.
.DESCRIPTION
    Returns one of three values:
      'onlink'  -- the address is inside a live host interface's subnet;
      'offlink' -- host subnets are known and the address is in none of them;
      'unknown' -- no host subnet could be enumerated, or the address is
                   unparseable.

    The tri-state is deliberate. An address that is not on any live subnet
    can only leave the host by the default route, where nothing answers for
    it -- rejecting it converts a long connect-timeout into an immediate
    "not found" and lets the caller keep looking. But an enumeration that
    comes back empty proves nothing, and collapsing that to 'offlink' would
    reject every address and turn a working discovery into a hard failure.
    Callers must act only on 'offlink' and let 'unknown' pass through.

    Membership is exact netmask arithmetic, not a leading-octet string
    compare: a /20 or /23 bridge is common enough that a hard-coded /24
    assumption both admits and rejects the wrong addresses.
.PARAMETER IPAddress
    The candidate IPv4 address.
.PARAMETER Subnet
    Pre-enumerated host subnets from Get-HostIPv4Subnet. Supplied by
    callers that test many candidates against one table, and by tests that
    need a fixed table.
.OUTPUTS
    [string] 'onlink' | 'offlink' | 'unknown'
.EXAMPLE
    Get-IPv4OnLinkVerdict -IPAddress '192.168.65.42'   # 'offlink' when the
                                                       # host has no such NIC
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][AllowNull()][string]$IPAddress,
        [pscustomobject[]]$Subnet
    )
    $candidate = ConvertTo-IPv4UInt32 $IPAddress
    if ($null -eq $candidate) { return 'unknown' }
    $table = $Subnet
    if (-not $PSBoundParameters.ContainsKey('Subnet')) { $table = Get-HostIPv4Subnet }
    if (-not $table -or $table.Count -eq 0) { return 'unknown' }
    foreach ($s in $table) {
        if (([uint32]($candidate -band $s.MaskValue)) -eq $s.NetworkValue) { return 'onlink' }
    }
    return 'offlink'
}

function Get-PoolFacingIpv4Segment {
<#
.SYNOPSIS
    The IPv4 network this host reaches the rest of the lab over, or $null
    when it cannot be determined.
.DESCRIPTION
    A host runs two kinds of guest network: the LAN it shares with every
    other machine, and a hypervisor-private one only it can see (the macOS
    shared vmnet, a Hyper-V Default Switch, libvirt's virbr0). Both look
    identical from the host -- an RFC 1918 address on a live interface,
    answering probes -- so a service VM on the private one is confirmed by
    its own host and then unreachable for everyone else.

    Telling them apart needs the routing table, not the address: the
    network carrying the route OFF this machine is the one other machines
    are on. A UDP socket "connected" to an address that is not local
    performs exactly that route lookup and nothing else -- UDP connect
    sends no packet -- and its local endpoint is the address the kernel
    would source from. The interface owning that address supplies the
    mask.

    Returns $null on any inconclusive step (no route, no matching
    interface, no mask available). Callers MUST treat $null as "unknown"
    and permit, never as "nothing is on the segment" -- the same tri-state
    discipline as Get-IPv4OnLinkVerdict.
.PARAMETER ReferenceAddress
    An address to resolve the route toward. Defaults to a documentation
    address (RFC 5737 TEST-NET-1), which is unallocated and therefore
    guaranteed to resolve through the DEFAULT route rather than a local
    one; nothing is ever sent to it. Pass a real lab address (the caching
    proxy) when the pool is reached over a route other than the default.
.OUTPUTS
    [pscustomobject] with Address, AddressValue, MaskValue, NetworkValue,
    PrefixLength -- the same shape Get-HostIPv4Subnet emits -- or $null.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$ReferenceAddress = '192.0.2.1')

    $local = $null
    $socket = $null
    try {
        $reference = $null
        if (-not [System.Net.IPAddress]::TryParse($ReferenceAddress, [ref]$reference)) { return $null }
        if ($reference.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $null }
        $socket = [System.Net.Sockets.Socket]::new(
            [System.Net.Sockets.AddressFamily]::InterNetwork,
            [System.Net.Sockets.SocketType]::Dgram,
            [System.Net.Sockets.ProtocolType]::Udp)
        # Port 9 (discard). Connect on a datagram socket only binds the local
        # end to the route's source address; no datagram is sent.
        $socket.Connect($reference, 9)
        $endpoint = [System.Net.IPEndPoint]$socket.LocalEndPoint
        if ($endpoint) { $local = $endpoint.Address.ToString() }
    } catch {
        Write-Debug "Get-PoolFacingIpv4Segment: route lookup toward '$ReferenceAddress' failed: $($_.Exception.Message)"
        return $null
    } finally {
        if ($socket) { $socket.Dispose() }
    }
    if (-not (Test-IPv4Address $local)) { return $null }

    $addrVal = ConvertTo-IPv4UInt32 $local
    if ($null -eq $addrVal) { return $null }
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            foreach ($unicast in $nic.GetIPProperties().UnicastAddresses) {
                if ($unicast.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                if ($unicast.Address.ToString() -ne $local) { continue }
                # IPv4Mask is not implemented on every platform/interface; a
                # missing or zero mask would make every address compare as
                # on-segment, so it is treated as unknown instead.
                $maskVal = ConvertTo-IPv4UInt32 ([string]$unicast.IPv4Mask)
                if ($null -eq $maskVal -or $maskVal -eq [uint32]0) { continue }
                $prefix = 0
                for ($bit = 31; $bit -ge 0; $bit--) {
                    if (($maskVal -shr $bit) -band [uint32]1) { $prefix++ } else { break }
                }
                return [pscustomobject]@{
                    Address      = $local
                    AddressValue = $addrVal
                    MaskValue    = $maskVal
                    NetworkValue = [uint32]($addrVal -band $maskVal)
                    PrefixLength = $prefix
                }
            }
        }
    } catch {
        Write-Debug "Get-PoolFacingIpv4Segment: interface enumeration failed: $($_.Exception.Message)"
    }
    # macOS fallback: .NET's enumeration is the portable path, but the mask it
    # reports is not available on every platform/interface. Get-HostIPv4Subnet
    # reads the same interfaces out of ifconfig, where the mask always is.
    foreach ($subnet in (Get-HostIPv4Subnet)) {
        if ($subnet.Address -ne $local) { continue }
        return $subnet
    }
    return $null
}

function Get-IPv4PoolSegmentVerdict {
<#
.SYNOPSIS
    Decide whether an IPv4 address is one the REST OF THE LAB could reach,
    or one that exists only inside this host.
.DESCRIPTION
    Returns one of three values:
      'onsegment'  -- the address shares this host's pool-facing network;
      'offsegment' -- the pool-facing network is known and the address is
                      not on it (the signature of a guest sitting on a
                      hypervisor-private network: the macOS shared vmnet,
                      a Hyper-V Default Switch, libvirt's virbr0);
      'unknown'    -- the pool-facing network could not be determined, or
                      the address is unparseable.

    The tri-state is deliberate, and callers must act ONLY on 'offsegment'.
    An address on another routed subnet of a larger lab is 'offsegment'
    here as well, so this is a reason to stop ADVERTISING an address to
    other hosts -- something only its own host can be wrong about -- never
    a reason to stop using it locally, and never the last word: a service
    that is genuinely reachable still registers through its own announce,
    which the pool confirms by probing it.
.PARAMETER Address
    The candidate IPv4 address.
.PARAMETER Segment
    Pre-resolved pool-facing segment from Get-PoolFacingIpv4Segment.
    Supplied by callers testing several addresses against one answer, and
    by tests that need a fixed one.
.OUTPUTS
    [string] 'onsegment' | 'offsegment' | 'unknown'
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][AllowNull()][string]$Address,
        [pscustomobject]$Segment
    )
    $candidate = ConvertTo-IPv4UInt32 $Address
    if ($null -eq $candidate) { return 'unknown' }
    $seg = $Segment
    if (-not $PSBoundParameters.ContainsKey('Segment')) { $seg = Get-PoolFacingIpv4Segment }
    if (-not $seg) { return 'unknown' }
    if (([uint32]($candidate -band $seg.MaskValue)) -eq $seg.NetworkValue) { return 'onsegment' }
    return 'offsegment'
}

function Select-DhcpLeaseIPAddress {
<#
.SYNOPSIS
    Pick the live guest IPv4 out of macOS `/var/db/dhcpd_leases` text.
.DESCRIPTION
    The macOS shared-NAT DHCP server files each lease as a `{ ... }` block
    keyed by the name the guest sent, and NEVER prunes blocks for guests
    that no longer exist. Two things follow, and both have bitten:

    1. The name is the guest's own hostname, which is the VM name only when
       no sequence pinned `variables.hostname`. When one is pinned the guest
       registers under THAT name, and every block still filed under the VM
       name belongs to a predecessor. Those blocks match, so a VM-name
       lookup does not come back empty -- it comes back with a dead address,
       frequently on a subnet the host has since stopped serving. Callers
       pass -Name in priority order (pinned hostname first, VM name second)
       so the guest is found whichever name it registered under.

    2. Several blocks can carry the same name: the live guest plus stale
       leases from deleted predecessors that reused the name. The lease's
       hw_address can be a DHCP DUID, so name-only lookups cannot rely on
       it. The live guest keeps RENEWING while a dead one's
       lease only ages, so the largest `lease=` expiry is the live one. A
       block with no parseable `lease=` cannot prove it is renewing and is
       skipped outright rather than allowed to displace one that can.

    Candidates are additionally filtered by -OnLinkVerdict. Only an explicit
    'offlink' rejects; 'unknown' is accepted, because an empty interface
    enumeration proves nothing and must not collapse into rejecting every
    candidate -- when the host subnets cannot be enumerated, selection falls
    back to the lease-expiry tie-break alone.
.PARAMETER LeaseText
    Full text of the lease file.
.PARAMETER Name
    Names to try, most specific first. The first name that yields an
    acceptable address wins; later names are not consulted.
.PARAMETER OnLinkVerdict
    Script block taking one IPv4 string and returning 'onlink' | 'offlink' |
    'unknown'. Defaults to Get-IPv4OnLinkVerdict against the live host.
.PARAMETER CurrentEthernetMac
    Require an unexpired lease whose type-1 hardware address matches this
    colon-separated Ethernet MAC. DHCP DUIDs do not qualify.
.OUTPUTS
    [string] the selected IPv4, or $null when no name yields one.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$LeaseText,
        [Parameter(Mandatory)][string[]]$Name,
        [scriptblock]$OnLinkVerdict,
        [ValidatePattern('^(?:[0-9a-f]{1,2}:){5}[0-9a-f]{1,2}$')][string]$CurrentEthernetMac
    )
    if ([string]::IsNullOrWhiteSpace($LeaseText)) { return $null }
    if (-not $OnLinkVerdict) {
        # Enumerate once for the whole scan; Get-VMIP runs inside polling
        # loops, and shelling out per candidate block would be a real cost.
        $subnetTable = Get-HostIPv4Subnet
        $OnLinkVerdict = { param($ip) Get-IPv4OnLinkVerdict -IPAddress $ip -Subnet $subnetTable }.GetNewClosure()
    }
    $blocks = [regex]::Matches($LeaseText, '\{[^}]*\}')
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $macNeedle = $CurrentEthernetMac -replace '\b0([0-9a-f])', '$1'
    foreach ($candidateName in $Name) {
        if ([string]::IsNullOrWhiteSpace($candidateName)) { continue }
        # Compile the name pattern once per name; building it inside the
        # block loop forces a fresh regex compile for every block.
        $namePattern = "(?m)^\s*name=$([regex]::Escape($candidateName))\s*$"
        $bestIP = $null
        $bestLease = [int64]-1
        foreach ($b in $blocks) {
            $text = $b.Value
            if ($text -notmatch $namePattern) { continue }
            if ($text -notmatch "(?m)^\s*ip_address=(\d+\.\d+\.\d+\.\d+)\s*$") { continue }
            $ip = [string]$Matches[1]
            if (-not (Test-IPv4Address $ip)) { continue }
            if ($text -notmatch "(?m)^\s*lease=0x([0-9a-fA-F]+)\s*$") { continue }
            $leaseVal = [Convert]::ToInt64($Matches[1], 16)
            if ($CurrentEthernetMac -and ($leaseVal -le $now -or
                $text -notmatch '(?m)^\s*hw_address=1,((?:[0-9a-f]{1,2}:){5}[0-9a-f]{1,2})\s*$' -or
                ($Matches[1] -replace '\b0([0-9a-f])', '$1') -ne $macNeedle)) { continue }
            if ((& $OnLinkVerdict $ip) -eq 'offlink') {
                Write-Debug "Select-DhcpLeaseIPAddress: rejecting lease $ip for '$candidateName' -- not on any live host interface subnet, so it is unreachable except by the default route."
                continue
            }
            # Strict -gt so an equal or lower expiry block later in the file
            # cannot displace a more recently renewed one already recorded.
            if ($leaseVal -gt $bestLease) { $bestLease = $leaseVal; $bestIP = $ip }
        }
        if ($bestIP) { return $bestIP }
    }
    return $null
}

function Select-StaleDhcpLeaseBlock {
<#
.SYNOPSIS
    Pick the lease blocks in macOS `/var/db/dhcpd_leases` that a name lookup
    could mistake for a live guest, and that provably are not one.
.DESCRIPTION
    macOS files each lease under the name the guest sent and never prunes, so
    a VM name that is rebuilt accumulates one block per incarnation. Only the
    newest is real; the rest are indistinguishable from it to a name lookup
    except by expiry, which is the whole reason Select-DhcpLeaseIPAddress has
    to guess at all. During the seconds a freshly built guest has not yet
    taken its lease, that guess necessarily lands on a predecessor.

    Removing the predecessors removes the guess. What is selected:

      * only names carrying MORE than one block -- a name with a single block
        is the only answer a lookup can give for it, right or wrong, and
        deleting it changes nothing except to lose history;
      * never the largest-expiry block of a name, which is the live guest by
        the same rule Select-DhcpLeaseIPAddress selects it by;
      * never a block whose address is confirmed to be in use, whatever the
        expiry says. -InUseVerdict is the caller's reachability test, and it
        is the veto: an address that answers belongs to something running, and
        an expiry-based heuristic does not get to overrule an observation.
        Its 'unknown' is not a veto -- a probe that could not be run proves
        nothing, and treating that as in-use would select nothing on a host
        where probing is unavailable.

    Blocks with no parseable name, address, or expiry are left alone: they
    cannot be shown stale, and this is a file the DHCP server owns.
.PARAMETER LeaseText
    Full text of the lease file.
.PARAMETER Name
    Restrict to these guest names. Empty (the default) considers every name.
.PARAMETER InUseVerdict
    Script block taking one IPv4 string, returning 'inuse' | 'free' | 'unknown'.
    Defaults to treating everything as 'unknown' -- a caller that wants the
    veto passes a real probe.
.OUTPUTS
    Zero or more [pscustomobject] @{ Name; IpAddress; LeaseExpiry; Text },
    newest-expiry first within each name. Callers must normalize with @().
#>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$LeaseText,
        [string[]]$Name = @(),
        [scriptblock]$InUseVerdict
    )
    if ([string]::IsNullOrWhiteSpace($LeaseText)) { return }
    if (-not $InUseVerdict) { $InUseVerdict = { 'unknown' } }
    $wanted = @($Name | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

    $parsed = New-Object System.Collections.Generic.List[pscustomobject]
    foreach ($b in [regex]::Matches($LeaseText, '\{[^}]*\}')) {
        $text = $b.Value
        if ($text -notmatch '(?m)^\s*name=(.+?)\s*$') { continue }
        $blockName = [string]$Matches[1]
        if ($wanted.Count -gt 0 -and $wanted -notcontains $blockName) { continue }
        if ($text -notmatch '(?m)^\s*ip_address=(\d+\.\d+\.\d+\.\d+)\s*$') { continue }
        $ip = [string]$Matches[1]
        if (-not (Test-IPv4Address $ip)) { continue }
        if ($text -notmatch '(?m)^\s*lease=0x([0-9a-fA-F]+)\s*$') { continue }
        [void]$parsed.Add([pscustomobject]@{
            Name        = $blockName
            IpAddress   = $ip
            LeaseExpiry = [Convert]::ToInt64($Matches[1], 16)
            Text        = $text
        })
    }

    foreach ($group in ($parsed | Group-Object -Property Name)) {
        if ($group.Count -le 1) { continue }
        # Sort once and drop the head: the largest expiry is the live guest,
        # by the same rule the resolver picks it. Ties keep both -- two blocks
        # with one expiry cannot be told apart, so neither is provably stale.
        $ordered = @($group.Group | Sort-Object -Property LeaseExpiry -Descending)
        $keepExpiry = $ordered[0].LeaseExpiry
        foreach ($block in $ordered) {
            if ($block.LeaseExpiry -eq $keepExpiry) { continue }
            $verdict = 'unknown'
            try { $verdict = [string](& $InUseVerdict $block.IpAddress) }
            catch { Write-Debug "Select-StaleDhcpLeaseBlock: the in-use probe for $($block.IpAddress) failed: $_" }
            if ($verdict -eq 'inuse') {
                Write-Debug "Select-StaleDhcpLeaseBlock: keeping $($block.IpAddress) for '$($block.Name)' -- it answers, so the expiry is not the whole story."
                continue
            }
            $block
        }
    }
}

function Remove-DhcpLeaseBlockText {
<#
.SYNOPSIS
    Return `$LeaseText` with the given blocks removed, or the text unchanged
    when none of them are present.
.DESCRIPTION
    Works on the exact block strings Select-StaleDhcpLeaseBlock captured, so
    the caller never re-parses and cannot drift from what it decided to
    remove. A block that is no longer found is skipped rather than treated as
    an error: the DHCP server rewrites this file whenever a lease moves, and
    a block that vanished under us is already gone.

    Only whole `{ ... }` blocks and the newline that follows them are cut, so
    the surviving text stays exactly the shape the DHCP server wrote.
.PARAMETER LeaseText
    Full text of the lease file.
.PARAMETER Block
    Objects carrying a .Text property holding the verbatim block.
.OUTPUTS
    [string] the resulting file text.
#>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure string transform: returns new text and touches nothing. The caller that writes the lease file is the one carrying ShouldProcess.')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$LeaseText,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Block
    )
    $text = [string]$LeaseText
    foreach ($b in @($Block)) {
        $blockText = [string]$b.Text
        if ([string]::IsNullOrEmpty($blockText)) { continue }
        $index = $text.IndexOf($blockText, [System.StringComparison]::Ordinal)
        if ($index -lt 0) { continue }
        $end = $index + $blockText.Length
        # Take the block's trailing newline with it so removals do not leave a
        # growing run of blank lines behind.
        if ($end -lt $text.Length -and $text[$end] -eq "`r") { $end++ }
        if ($end -lt $text.Length -and $text[$end] -eq "`n") { $end++ }
        $text = $text.Remove($index, $end - $index)
    }
    return $text
}

function Get-UtmGuestSeedHostname {
<#
.SYNOPSIS
    Read the hostname a UTM guest was seeded with, or fall back to the VM name.
.DESCRIPTION
    A sequence can pin `variables.hostname`, which the per-guest New-YurunaVM
    substitutes into the cloud-init meta-data as `local-hostname:` before
    baking the seed ISO. The guest then DHCP-registers under that name, not
    under the VM name, so anything keyed on the VM name is looking for the
    wrong string.

    The baked seed at <bundle>/Data/seed.iso is the only durable record of
    that value on the host: New-YurunaVM removes its private staging workspace
    on every exit.
    ISO9660 stores the file uncompressed, so the raw bytes can be searched
    directly -- no `hdiutil attach` and no mount point to clean up.

    Degrades to $VMName and never throws. Guests whose meta-data hardcodes
    a hostname, guests with no cloud-init seed at all, and a bundle that has
    not been built yet must all keep working; a missing seed means "no
    hostname was pinned", which is exactly the VM-name case.
.PARAMETER VMName
    The VM name, used both to locate the bundle and as the fallback.
.PARAMETER BundleRoot
    Directory holding the `<VMName>.utm` bundles.
.OUTPUTS
    [string] the pinned hostname, or $VMName.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [string]$BundleRoot = (Join-Path $HOME '.yuruna/guest.nosync')
    )
    try {
        $seedPath = Join-Path $BundleRoot "$VMName.utm" -AdditionalChildPath 'Data', 'seed.iso'
        if (-not (Test-Path -LiteralPath $seedPath)) { return $VMName }
        # Latin1 round-trips every byte to a char, so a binary image can be
        # regexed without a decoder rejecting or substituting anything.
        $bytes = [System.IO.File]::ReadAllBytes($seedPath)
        $text = [System.Text.Encoding]::Latin1.GetString($bytes)
        if ($text -match '(?m)^local-hostname:\s*(\S+)\s*$') {
            $pinned = $Matches[1]
            if (-not [string]::IsNullOrWhiteSpace($pinned)) { return [string]$pinned }
        }
    } catch {
        Write-Debug "Get-UtmGuestSeedHostname: seed read failed for ${VMName}: $($_.Exception.Message)"
    }
    return $VMName
}

function ConvertTo-MemoryStartupBytes {
<#
.SYNOPSIS
    Parse a memory size (plain bytes, or a KB/MB/GB/TB-suffixed number) into an
    [int64] byte count.
.DESCRIPTION
    Normalizes the value of a sequence `variables.memoryStartupBytes` for the
    per-guest New-GuestVM.ps1 scripts, so an author can write `34359738368`,
    `32768MB`, or `32GB` interchangeably. Suffixes are binary (1 KB = 1024
    bytes), matching PowerShell's own `1MB`/`1GB` literals -- so `32GB` yields
    the same 34359738368 the scripts would get from a raw `32GB` literal.

    Empty / whitespace / null returns 0 -- the "unset; keep the per-guest
    default" sentinel every caller checks with `-gt 0`. A non-numeric value, a
    bad suffix, or a nonpositive size throws so a typo fails the build loudly
    instead of silently reverting to the default.
.PARAMETER Value
    The raw sequence-variable value (already stringified by the planner cascade).
.OUTPUTS
    [int64] byte count, or 0 when unset.
#>
    [OutputType([int64])]
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'The noun mirrors the memoryStartupBytes sequence variable it parses and the Hyper-V MemoryStartupBytes property it feeds; a singular rename would break that one-to-one mapping with the field name authors write.')]
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return [int64]0 }
    $t = $Value.Trim()
    $m = [regex]::Match($t, '^(?<num>\d+)\s*(?<unit>KB|MB|GB|TB|KiB|MiB|GiB|TiB|B)?$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_c8d5acba93bb94a2' -Arguments @{ value = "$Value" })
    }
    $num  = [int64]$m.Groups['num'].Value
    $unit = $m.Groups['unit'].Value.ToUpperInvariant()
    # PowerShell's 1KB/1MB/1GB/1TB literals are binary multipliers; reuse them so
    # a suffixed value and the equivalent bare literal agree to the byte.
    $mult = switch ($unit) {
        'KB'  { 1KB } 'KIB' { 1KB }
        'MB'  { 1MB } 'MIB' { 1MB }
        'GB'  { 1GB } 'GIB' { 1GB }
        'TB'  { 1TB } 'TIB' { 1TB }
        default { 1 }   # bytes / explicit 'B' / no suffix
    }
    $bytes = [int64]$num * [int64]$mult
    if ($bytes -le 0) {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_4e2d63d457a25a3e' -Arguments @{ value = "$Value" })
    }
    return $bytes
}

# Service-VM sizing/overhead methodology: see
# ../../docs/architecture.md#service-vm-memory-budget -- Yuruna.Common.psm1
$script:ServiceVMResidentOverheadFactor = 1.24

# See ../../docs/architecture.md#service-vm-memory-budget for why this reserve is
# fixed rather than a fraction of installed memory. -- Yuruna.Common.psm1
$script:HostMemoryReserveMb = 8192

function Get-GuestBuilderMemoryMiB {
<#
.SYNOPSIS
    The guest memory size, in MiB, that a per-guest New-GuestVM.ps1 states as a
    literal. 0 when it states none.
.DESCRIPTION
    The builders ARE the source of truth for how large a service guest is, so
    this reads them rather than keeping a second copy of the numbers that would
    then have to be kept in step by hand. Each host writes the size in its own
    hypervisor's terms, so all three shapes are recognized:

      * UTM       -- the config.plist placeholder substituted with an MB count;
      * libvirt   -- virt-install's --memory, also MiB;
      * Hyper-V   -- -MemoryStartupBytes / -MemoryMaximumBytes, in bytes, written
                     as a PowerShell size literal.

    A builder that computes its size from a parameter (the general-purpose
    guests take -MemoryStartupBytes from the sequence) states no literal, and
    that reads as 0 -- "not knowable from the source" -- never as a guess. A
    caller must treat 0 as unknown and say so, because a wrong number here would
    be spent in an arithmetic an operator is asked to trust.

    The LARGEST of several statements wins: a builder that creates a VM and then
    pins the same size names it more than once, and if those ever disagree the
    bigger one is what the host has to carry.
.PARAMETER Text
    The builder's source text.
.OUTPUTS
    [int] MiB, or 0.
#>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return 0 }
    $sizes = [System.Collections.Generic.List[int64]]::new()
    foreach ($m in [regex]::Matches($Text, "__MEMORY_SIZE__'\s*,\s*'(\d+)'")) {
        [void]$sizes.Add([int64]$m.Groups[1].Value)
    }
    # A builder whose size is a parameter still states it, as that parameter's
    # default -- and that default is what a run which passes nothing will
    # commit. Reading it keeps the arithmetic honest for the builders that took
    # a sizing parameter without turning their number into a guess: a parameter
    # with no literal default still yields nothing here.
    foreach ($m in [regex]::Matches($Text, '\[int\]\$MemoryMiB\s*=\s*(\d+)')) {
        [void]$sizes.Add([int64]$m.Groups[1].Value)
    }
    # A builder that hands the size to the shared UTM bundle helper names it as -MemoryMiB <MiB>.
    foreach ($m in [regex]::Matches($Text, '(?<![\w$])-MemoryMiB\s+(\d+)\b')) {
        [void]$sizes.Add([int64]$m.Groups[1].Value)
    }
    foreach ($m in [regex]::Matches($Text, "'--memory'\s*,\s*'(\d+)'")) {
        [void]$sizes.Add([int64]$m.Groups[1].Value)
    }
    foreach ($m in [regex]::Matches($Text, '-Memory(?:Startup|Maximum)Bytes\s+(\d+(?:KB|MB|GB|TB)?)\b',
                                    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
        # Reuses the sequence-variable parser so '12GB' here and '12GB' in a
        # sequence resolve to the same byte count.
        $bytes = 0
        try { $bytes = ConvertTo-MemoryStartupBytes $m.Groups[1].Value } catch { $bytes = 0 }
        if ($bytes -gt 0) { [void]$sizes.Add([int64]($bytes / 1MB)) }
    }
    if ($sizes.Count -eq 0) { return 0 }
    return [int](($sizes | Measure-Object -Maximum).Maximum)
}

function Get-CachingProxyMemoryProfile {
<#
.SYNOPSIS
    The cache VM's RAM and squid cache_mem, as one inseparable pair.
.DESCRIPTION
    These two numbers may never be chosen independently. Swap is masked inside
    the guest, so an over-subscribed cache_mem is an unrecoverable OOM rather
    than a slowdown, and squid's resident set runs about a gigabyte above
    cache_mem for sslcrtd children, connection buffers and in-RAM hot objects.
    Returning them together is what stops one being tuned without the other.

    The smaller pairing is the default, because the host that runs the cache
    beside the stash, the download agent and its own test guests is the ordinary
    case, and every gigabyte here is one those guests cannot have. It is also
    the safer direction to be wrong in: a cache sized for a shared beacon on a
    machine that is not one takes memory from the guests under test, while a
    beacon sized as an ordinary host only shrinks its in-RAM hot set -- the
    on-disk cache_dir is untouched, so a memory miss still lands on local disk
    instead of the network.

    What both pairings hold constant is the headroom above squid, not a
    proportion of the VM: cache_mem + the ~1 GB of resident set above it leaves
    4 GB either way, which is the 2 GB zot needs plus 2 GB for the rest of the
    stack. That is the arithmetic a third pairing has to satisfy -- 3 GB in
    8 GB and 7 GB in 12 GB are 37 % and 58 % of their VMs, so a proportion
    carried across would land in the wrong place.

    -Lab opts into the larger pairing, for a beacon whose cache answers every
    machine in the pool and whose hot set is therefore worth more of the host:
    7 GB cache_mem inside 12 GB leaves roughly 2 GB for the zot registry and
    2 GB for the rest of the stack.
.PARAMETER Lab
    Size for a shared Syzygy host rather than a host that runs tests itself.
.OUTPUTS
    [hashtable] VmMemoryMb, SquidCacheMem (a squid size string).
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([switch]$Lab)
    if ($Lab) { return @{ VmMemoryMb = 12288; SquidCacheMem = '7 GB' } }
    return @{ VmMemoryMb = 8192;  SquidCacheMem = '3 GB' }
}

function Get-ServiceGuestMemoryMiB {
<#
.SYNOPSIS
    The guest memory a service VM will be built with on this host, in MiB.
    0 when the builder is absent or states no literal size.
.DESCRIPTION
    Locates the per-host builder for one service and reads its size out of it.
    The Start-*VM.ps1 scripts give the host driver the path
    <RepoRoot>/framework/host/<HostFolder>/guest.<Key>-service. The roster key
    omits the -service suffix of the extension name. The builder path includes
    that suffix.

    Never throws. An unreadable or missing builder is reported as 0 -- unknown --
    so a preflight can say which service it could not size instead of failing on
    a host layout it does not recognize.
.PARAMETER RepoRoot
    Repository root.
.PARAMETER HostFolder
    Host driver folder name, e.g. 'macos.utm' (no 'framework/host/' prefix).
.PARAMETER Key
    Service roster key: caching-proxy, stash, pool-control, download-agent.
.OUTPUTS
    [int] MiB, or 0.
#>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostFolder,
        [Parameter(Mandatory)][string]$Key
    )
    try {
        $builder = Join-Path $RepoRoot 'framework/host' -AdditionalChildPath $HostFolder, "guest.$Key-service", 'New-GuestVM.ps1'
        if (-not (Test-Path -LiteralPath $builder)) { return 0 }
        return (Get-GuestBuilderMemoryMiB -Text (Get-Content -Raw -LiteralPath $builder))
    } catch {
        Write-Debug "Get-ServiceGuestMemoryMiB($HostFolder/$Key): $($_.Exception.Message)"
        return 0
    }
}

function Select-SetupServiceVMKey {
<#
.SYNOPSIS
    The service VMs a setup run will actually bring up, as roster keys, in
    bring-up order.
.DESCRIPTION
    Only what THIS run starts. The four services are not a fixed set: shared
    storage is what the stash and the download agent write to, so a host that
    declined storage entirely never builds either of them, and the pool control
    service exists only for a lab. Charging a standalone host for services it
    will not start would raise an alarm about memory it is never going to spend.

    The caching proxy is unconditional -- it is the machine the pool services run
    on, and every guest install goes through it. A standalone host's default set
    stops there plus the stash: every further gigabyte a service VM holds is one
    the test guests on the same machine cannot have, so the download agent joins
    only when the config asks for it (a lab runs it by default -- its whole point
    is sharing images across the pool's hosts).
.PARAMETER StorageKind
    The resolved storage.kind. Anything other than 'none' means the shares exist,
    including the empty string: unknown must not read as "no storage", which is
    the answer that hides two services.
.PARAMETER Lab
    This run is setting up a lab.
.PARAMETER DownloadAgentEnabled
    downloadAgentService.enabled as the config states it: $true/$false when the
    operator said so, $null when the key is absent. Unstated resolves by mode --
    on for a lab, off for a standalone host (start it by hand with
    Start-DownloadAgentVM.ps1 when wanted).
.OUTPUTS
    [string[]] roster keys.
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyString()][AllowNull()][string]$StorageKind = '',
        [switch]$Lab,
        [AllowNull()][nullable[bool]]$DownloadAgentEnabled = $null
    )
    $keys = [System.Collections.Generic.List[string]]::new()
    [void]$keys.Add('caching-proxy')
    $hasStorage = ("$StorageKind".Trim() -ne 'none')
    if ($hasStorage) { [void]$keys.Add('stash') }
    $agentOn = if ($null -ne $DownloadAgentEnabled) { [bool]$DownloadAgentEnabled } else { [bool]$Lab }
    if ($hasStorage -and $agentOn) { [void]$keys.Add('download-agent') }
    if ($Lab) { [void]$keys.Add('pool-control') }
    return [string[]]$keys.ToArray()
}

function Get-ServiceVMMemoryVerdict {
<#
.SYNOPSIS
    Whether this host can carry the service VMs a run is about to start, with
    the arithmetic that says so.
.DESCRIPTION
    Three levels, and only one of them is an opinion:

      'ok'      -- the host keeps its reserve once the service VMs are resident;
      'warn'    -- it does not, and the message names what it would be left with;
      'unknown' -- either the host's memory or every service's size could not be
                   read, so there is no arithmetic to report.

    WARN, never a hard stop. The configured size is what the hypervisor commits,
    not what the guest touches, and every platform here overcommits: a host whose
    sum exceeds installed memory can still complete a build, slowly, by
    compressing and paging. There is no measurement that says a given
    over-commitment CANNOT work, so refusing to run would block hosts that work
    today, and a preflight that stops a working host is worse than a run that
    finishes with a warning in its report.

    What it counts is what this run brings up. A service VM left running by an
    earlier setup that this one no longer starts still holds its memory, and is
    not in this sum -- the figure is about the plan, not a snapshot of the host.
.PARAMETER Service
    One row per service to be started, with Name (roster key) and MemoryMiB.
    MemoryMiB of 0 means the size could not be read; those rows are named in the
    message and make the total a floor rather than being guessed at.
.PARAMETER HostMemoryMiB
    Installed physical memory, from Get-HostPhysicalMemoryMiB. 0 when unknown.
.OUTPUTS
    [pscustomobject] Level, CommittedMb, ResidentMb, HostMemoryMiB, RemainingMb,
    ReserveMb, NeededMb, Message, Summary.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowNull()][pscustomobject[]]$Service,
        [Parameter(Mandatory)][int]$HostMemoryMiB
    )
    $rows      = @($Service | Where-Object { $_ -and $_.Name })
    $known     = @($rows | Where-Object { [int]$_.MemoryMiB -gt 0 })
    $unsized   = @($rows | Where-Object { [int]$_.MemoryMiB -le 0 } | ForEach-Object { [string]$_.Name })
    $committed = 0
    foreach ($row in $known) { $committed += [int]$row.MemoryMiB }
    $resident  = [int][Math]::Round($committed * $script:ServiceVMResidentOverheadFactor)
    $reserve   = [int]$script:HostMemoryReserveMb
    $remaining = [int]$HostMemoryMiB - $resident
    $needed    = $resident + $reserve
    $gb        = { param($mb) Format-YurunaOperatorMessage -Key 'automation.memory_size' -FormatValues ([double]$mb / 1024) -FormatBindings @{ size = '0:0.0' } }

    # The per-service breakdown is what makes the total checkable by hand -- and
    # is dropped for a single service, where it would only restate the total.
    $list = if ($known.Count -gt 1) {
        ' (' + (($known | ForEach-Object { '{0} {1}' -f $_.Name, (& $gb ([int]$_.MemoryMiB)) }) -join ', ') + ')'
    } else { '' }
    # Named, not folded into the total. A service whose builder could not be read
    # still starts, so the figures are a floor and the operator is told which
    # service is missing from them rather than being handed a guess.
    $floorNote = if ($unsized.Count -gt 0 -and $known.Count -gt 0) {
        Format-YurunaOperatorMessage -Key 'automation.memory_unsized_floor' -Arguments @{ count = $unsized.Count; names = ($unsized -join ', ') }
    } else { '' }

    $verdict = [ordered]@{
        Level        = 'unknown'
        CommittedMb  = $committed
        ResidentMb   = $resident
        HostMemoryMiB = [int]$HostMemoryMiB
        RemainingMb  = $remaining
        ReserveMb    = $reserve
        NeededMb     = $needed
        Message      = ''
        Summary      = ''
    }
    if ($known.Count -eq 0 -or $HostMemoryMiB -le 0) {
        $missing = if ($rows.Count -eq 0) { (Format-YurunaOperatorMessage -Key 'automation.operator_41fce0708182b250') }
                   elseif ($known.Count -eq 0) { (Format-YurunaOperatorMessage -Key 'automation.operator_1fde11cd758abf02' -Arguments @{ join = "$($unsized -join ', ')" }) }
                   else { (Format-YurunaOperatorMessage -Key 'automation.operator_00010ebe540ede32') }
        $verdict.Message = (Format-YurunaOperatorMessage -Key 'automation.operator_77e3426b7eb34748' -Arguments @{ missing = "$missing"; floorNote = "$floorNote" })
        $verdict.Summary = (Format-YurunaOperatorMessage -Key 'automation.operator_d984bd8b6c4ca252')
        return [pscustomobject]$verdict
    }

    # 'sized' appears only when something could not be read, so the count in the
    # sentence always matches the services the total is actually made of.
    $plan = if ($unsized.Count -gt 0) {
        Format-YurunaOperatorMessage -Key 'automation.memory_sized_plan' -Arguments @{ count = $known.Count }
    } else {
        Format-YurunaOperatorMessage -Key 'automation.memory_plan' -Arguments @{ count = $known.Count }
    }
    if ($remaining -ge $reserve) {
        $verdict.Level   = 'ok'
        $verdict.Message = (Format-YurunaOperatorMessage -Key 'automation.operator_4aff59adcc34fceb' -Arguments @{ count = $known.Count } -FormatValues ((& $gb $HostMemoryMiB), $plan, $known.Count, (& $gb $committed), $list,
                            (& $gb $resident), (& $gb $remaining), $floorNote) -FormatBindings @{ hostMemoryMb = '0'; plan = '1'; committed = '3'; list = '4'; resident = '5'; remaining = '6'; floorNote = '7' })
        # Phrased without an article in front of the host size: the figure is
        # formatted at run time and '8.0 GB' would need 'an' where '32.0 GB'
        # needs 'a'.
        $verdict.Summary = (Format-YurunaOperatorMessage -Key 'automation.operator_11aa67846cf16f87' -FormatValues ((& $gb $committed), (& $gb $HostMemoryMiB), (& $gb $remaining)) -FormatBindings @{ committed = '0'; hostMemoryMb = '1'; remaining = '2' })
        return [pscustomobject]$verdict
    }

    # See https://yuruna.link/4213a0b3-000a
    $names  = @($rows | ForEach-Object { [string]$_.Name })
    $isLab  = $names -contains 'pool-control'
    $lever  = [System.Collections.Generic.List[string]]::new()
    $shared = @($rows | Where-Object { $_.Name -in @('stash', 'download-agent') })
    if (-not $isLab -and $shared.Count -gt 0) {
        $sharedMb = 0
        foreach ($row in $shared) { $sharedMb += [int][Math]::Max(0, [int]$row.MemoryMiB) }
        $sharedSize = if ($sharedMb -gt 0) { " ($(& $gb $sharedMb))" } else { '' }
        # Named off the PLAN, not off the pair the setting is capable of dropping.
        # A run whose download agent is already switched off would otherwise be
        # told it saves that guest too, while the size beside the sentence counts
        # only the stash -- and a lever whose name and figure disagree is the one
        # sentence here an operator can catch being wrong.
        $sharedNames = if ($shared.Count -eq 2) { Format-YurunaOperatorMessage -Key 'automation.memory_service_names' -Arguments @{ first = [string]$shared[0].Name; second = [string]$shared[1].Name } } else { [string]$shared[0].Name }
        [void]$lever.Add((Format-YurunaOperatorMessage -Key 'automation.operator_a07107e65b3dc315' -Arguments @{ sharedNames = "$sharedNames"; count = $shared.Count; sharedSize = "$sharedSize" }))
    }
    if ($names -contains 'download-agent') {
        $daMb = [int][Math]::Max(0, [int](@($rows | Where-Object { $_.Name -eq 'download-agent' })[0].MemoryMiB))
        $daSize = if ($daMb -gt 0) { " ($(& $gb $daMb))" } else { '' }
        [void]$lever.Add((Format-YurunaOperatorMessage -Key 'automation.operator_2cf639068f11200e' -Arguments @{ daSize = "$daSize" }))
    }
    $levers = if ($lever.Count -gt 0) { Format-YurunaOperatorMessage -Key 'automation.memory_reclaim' -Arguments @{ options = ($lever -join '; ') } }
              elseif ($isLab) { (Format-YurunaOperatorMessage -Key 'automation.operator_cb7cb002c87ecc4f') }
              else { (Format-YurunaOperatorMessage -Key 'automation.operator_912a7349029915c6') }

    $shortfall = if ($remaining -ge 0) {
        (Format-YurunaOperatorMessage -Key 'automation.operator_44b14d5da1878689' -FormatValues ((& $gb $remaining)) -FormatBindings @{ value = '0' })
    } else {
        (Format-YurunaOperatorMessage -Key 'automation.operator_7564908a891ca5fd' -FormatValues ((& $gb $resident), (& $gb $HostMemoryMiB), (& $gb ([Math]::Abs($remaining)))) -FormatBindings @{ resident = '0'; hostMemoryMb = '1'; remaining = '2' })
    }
    $verdict.Level   = 'warn'
    $verdict.Message = (Format-YurunaOperatorMessage -Key 'automation.operator_d79ea1202ce9e895' -Arguments @{ count = $known.Count } -FormatValues ($shortfall, (& $gb $HostMemoryMiB), $plan, $known.Count, (& $gb $committed), $list,
                        (& $gb $resident), (& $gb $reserve), (& $gb $needed), $levers, $floorNote) -FormatBindings @{ shortfall = '0'; hostMemoryMb = '1'; plan = '2'; committed = '4'; list = '5'; resident = '6'; reserve = '7'; needed = '8'; levers = '9'; floorNote = '10' })
    $verdict.Summary = if ($remaining -ge 0) {
        (Format-YurunaOperatorMessage -Key 'automation.operator_c61cf155a222f155' -FormatValues ((& $gb $committed), (& $gb $HostMemoryMiB), (& $gb $remaining), (& $gb $reserve)) -FormatBindings @{ committed = '0'; hostMemoryMb = '1'; remaining = '2'; reserve = '3' })
    } else {
        (Format-YurunaOperatorMessage -Key 'automation.operator_93fe53da38102f00' -FormatValues ((& $gb $committed), (& $gb $HostMemoryMiB), (& $gb ([Math]::Abs($remaining)))) -FormatBindings @{ committed = '0'; hostMemoryMb = '1'; remaining = '2' })
    }
    return [pscustomobject]$verdict
}

function Get-HostPhysicalMemoryMiB {
<#
.SYNOPSIS
    Installed physical memory in MiB, or 0 when this host will not report it.
.DESCRIPTION
    One reading per platform, each the figure that counts the memory the machine
    actually has rather than what is free right now:

      * macOS   -- sysctl hw.memsize (bytes). The absolute path is tried first:
                   /usr/sbin is not on PATH in every non-login shell;
      * Linux   -- /proc/meminfo MemTotal, which is stated in kB;
      * Windows -- Win32_ComputerSystem TotalPhysicalMemory (bytes), which is
                   installed memory less what the firmware reserved -- the amount
                   the OS can actually hand out, which is the useful one here.

    Free memory is deliberately NOT what this returns. A hypervisor allocation is
    held for as long as the VM runs, so the question is what the machine has to
    divide up, not what happens to be unused at the moment the run starts.

    Never throws. 0 means "not knowable here", and a caller must report that
    rather than substituting a default -- an invented host size would be spent in
    an arithmetic presented to an operator as fact.
.OUTPUTS
    [int] MiB, or 0.
#>
    [CmdletBinding()]
    [OutputType([int])]
    param()
    try {
        if ($IsMacOS) {
            $sysctl = if (Test-Path -LiteralPath '/usr/sbin/sysctl') { '/usr/sbin/sysctl' } else { 'sysctl' }
            $raw = & $sysctl -n hw.memsize 2>$null
            $bytes = 0L
            if ([int64]::TryParse("$raw".Trim(), [ref]$bytes) -and $bytes -gt 0) { return [int]($bytes / 1MB) }
            return 0
        }
        if ($IsLinux) {
            foreach ($line in (Get-Content -LiteralPath '/proc/meminfo' -ErrorAction Stop)) {
                if ($line -match '^MemTotal:\s+(\d+)\s*kB\s*$') { return [int]([int64]$Matches[1] / 1024) }
            }
            return 0
        }
        if ($IsWindows) {
            $total = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
            if ($total -gt 0) { return [int]([int64]$total / 1MB) }
            return 0
        }
    } catch {
        Write-Debug "Get-HostPhysicalMemoryMiB: $($_.Exception.Message)"
    }
    return 0
}

function Get-YurunaServiceVMName {
<#
.SYNOPSIS
    The default VM names for the four managed service roles.
.DESCRIPTION
    Concurrency guards exist to keep leftover TEST guests from competing with a
    cycle. These four are the opposite kind of VM: the cycle consumes them. The
    caching proxy serves every guest install, the stash service receives the
    build's binaries, the pool control service serves the configuration store, and the
    download agent serves the guest images every host would otherwise fetch
    from the origin itself.
    Stopping one at cycle start -- or refusing to start because one is running --
    does not free the host; it removes something the cycle is about to require.

    There is one definition because there is more than one guard, and a name
    present in one list and missing from the other produces the worst outcome of
    the two: a service stopped by the first guard, then a refusal from the second
    because it is somehow still running. Syzygy derives names from the host
    address; guards also recognize these through Test-YurunaSyzygyServiceVMName.
    Callers that let an operator rename a service VM pass the new name explicitly.
.OUTPUTS
    System.String[]
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    return [string[]]@('yuruna-caching-proxy-service', 'yuruna-stash-service', 'yuruna-pool-control-service', 'yuruna-download-agent-service')
}

function Test-YurunaSyzygyServiceVMName {
<#
.SYNOPSIS
    Test whether a name follows the Syzygy service VM naming convention.
.DESCRIPTION
    The suffix is a decimal IPv4 octet or the final hexadecimal group of an
    IPv6 address. Recognize these names even if the host's address has changed.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$VMName)
    return $VMName -cmatch '\Ayuruna-(?:caching-proxy|stash|pool-control|download-agent)-[0-9a-f]{1,4}\z'
}

function Select-NameByPrefix {
<#
.SYNOPSIS
    Filter VM names to those starting with any of $Prefix.
.DESCRIPTION
    Shared by every host driver's Get-VMName so "matches the prefix"
    means the same thing on UTM, Hyper-V and libvirt. Matching is
    literal and case-insensitive: VM names are compared the way the
    hypervisors themselves treat them, and a prefix is a plain string,
    never a wildcard pattern -- an operator prefix containing [ or *
    would otherwise silently behave as a character class and sweep VMs
    it was never meant to name.

    An empty or absent prefix set selects everything. That makes
    Get-VMName with no -Prefix a full inventory call, and it keeps a
    caller that resolved its prefix list to nothing from silently
    matching nothing when it meant "no filter".
.PARAMETER Name
    Candidate names.
.PARAMETER Prefix
    Zero or more literal name prefixes.
.OUTPUTS
    [string[]] the matching names, in input order.
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [string[]]$Name,
        [string[]]$Prefix
    )
    $candidates = @($Name | Where-Object { $_ })
    if ($candidates.Count -eq 0) { return [string[]]@() }
    $wanted = @($Prefix | Where-Object { $_ })
    if ($wanted.Count -eq 0) { return [string[]]$candidates }
    $matched = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $candidates) {
        foreach ($p in $wanted) {
            if ($candidate.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) {
                [void]$matched.Add($candidate)
                break
            }
        }
    }
    return $matched.ToArray()
}

function Initialize-BoundedNativeCleanup {
<#
.SYNOPSIS
    Load runspace-independent delegates for bounded native-process cleanup.
#>
    [CmdletBinding()]
    param()
    if ('Yuruna.NativeCleanup' -as [type]) { return }
    # Native process cleanup can block inside the runtime. C# delegates run
    # independently of PowerShell's runspace, so the caller can keep its cap
    # even when tree enumeration or a redirected stream's disposal stalls.
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;
namespace Yuruna {
    public static class NativeCleanup {
        sealed class KillAttempt {
            public long RequestedTicks;
        }
        // The same numbers on every Linux architecture PowerShell runs on.
        const int SignalKill = 9;
        const int SignalStop = 19;
        const int NoSuchProcess = 3;
        [DllImport("libc", EntryPoint = "kill", SetLastError = true)]
        static extern int SendSignal(int processId, int signal);
        // The parent of a process as its stat file names it, or -1 for a
        // process that is gone or unreadable. The command name between the
        // parentheses may itself hold spaces and parentheses, so the parent
        // is located from the last ')'.
        static int ReadLinuxParent(string processDirectory, byte[] buffer) {
            int length;
            try {
                using (SafeFileHandle handle = File.OpenHandle(processDirectory + "/stat"))
                    length = RandomAccess.Read(handle, buffer, 0);
            }
            catch (IOException) { return -1; }
            catch (UnauthorizedAccessException) { return -1; }
            int close = length > 0 ? Array.LastIndexOf(buffer, (byte)')', length - 1, length) : -1;
            int index = close + 4;
            if (close < 0 || index >= length) return -1;
            int parent = 0;
            for (; index < length && buffer[index] != (byte)' '; index++) {
                int digit = buffer[index] - (byte)'0';
                if (digit < 0 || digit > 9) return -1;
                parent = parent * 10 + digit;
            }
            return parent;
        }
        static bool LinuxTreeHoldsCaller(int root, byte[] buffer) {
            int id = Environment.ProcessId;
            while (id > 0) {
                if (id == root) return true;
                id = ReadLinuxParent("/proc/" + id.ToString(CultureInfo.InvariantCulture), buffer);
            }
            return false;
        }
        static bool SignalLinux(int id, int signal, ref bool clean) {
            if (SendSignal(id, signal) == 0) return true;
            if (Marshal.GetLastPInvokeError() != NoSuchProcess) clean = false;
            return false;
        }
        // Reject a tree containing the caller. Stop each parent before listing its children.
        // A failed walk returns false after cleanup. Signal failures clear clean.
        // See https://yuruna.link/42e220c4-0019
        static bool TryKillLinuxTree(Process process, out bool clean) {
            clean = true;
            var stopped = new HashSet<int>();
            try {
                // A process seen to exit is never signaled: its id may
                // already name another process.
                if (process.HasExited) return true;
                int root = process.Id;
                var buffer = new byte[512];
                if (LinuxTreeHoldsCaller(root, buffer)) { clean = false; return true; }
                if (!SignalLinux(root, SignalStop, ref clean)) return true;
                stopped.Add(root);
                var level = new List<int> { root };
                while (level.Count > 0) {
                    var parents = new HashSet<int>(level);
                    var children = new List<int>();
                    foreach (string directory in Directory.EnumerateDirectories("/proc")) {
                        int id;
                        if (!int.TryParse(Path.GetFileName(directory), NumberStyles.None, CultureInfo.InvariantCulture, out id)) continue;
                        if (!parents.Contains(ReadLinuxParent(directory, buffer))) continue;
                        // Stopped before its parent dies, a child can neither
                        // exit and orphan its own children nor start more.
                        if (SignalLinux(id, SignalStop, ref clean)) { stopped.Add(id); children.Add(id); }
                    }
                    foreach (int id in level) { SignalLinux(id, SignalKill, ref clean); stopped.Remove(id); }
                    level = children;
                }
                return true;
            }
            catch {
                foreach (int id in stopped) SendSignal(id, SignalKill);
                return false;
            }
        }
        public static Task ObserveExit(Process process) {
            var source = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            process.Exited += (sender, args) => source.TrySetResult(true);
            process.EnableRaisingEvents = true;
            if (process.HasExited) source.TrySetResult(true);
            return source.Task;
        }
        public static Task<bool> KillTree(Process process) {
            return KillTree(process, 0);
        }
        public static long KillRequestedTicks(Task task) {
            var attempt = task == null ? null : task.AsyncState as KillAttempt;
            return attempt == null ? 0 : Interlocked.Read(ref attempt.RequestedTicks);
        }
        public static Task<bool> KillTree(Process process, long deadlineTicks) {
            // Cleanup must start even when native I/O and other callers have
            // occupied every shared worker. A dedicated thread also keeps a
            // blocked process-table walk off the caller's deadline.
            return Task.Factory.StartNew(state => {
                var attempt = (KillAttempt)state;
                try {
                    if (deadlineTicks > 0) {
                        long ticks = deadlineTicks - Stopwatch.GetTimestamp();
                        int remaining = ticks > 0 ? (int)Math.Ceiling(ticks * 1000.0 / Stopwatch.Frequency) : 0;
                        if (remaining > 0) {
                            if (process.WaitForExit(remaining)) return true;
                        } else if (process.HasExited) { return true; }
                    }
                    Interlocked.Exchange(ref attempt.RequestedTicks, Stopwatch.GetTimestamp());
                    bool clean;
                    if (OperatingSystem.IsLinux() && TryKillLinuxTree(process, out clean))
                        return clean || process.HasExited;
                    process.Kill(true);
                    return true;
                }
                catch {
                    try { return process.HasExited; }
                    catch { return false; }
                }
            }, new KillAttempt(), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        }
        public static Task DisposeAsync(Process process, CancellationTokenSource cancellation, Task kill) {
            return Task.Run(async () => {
                try { cancellation.Cancel(); } catch { }
                // Kill and Dispose must not race over the same process handle.
                if (kill != null) { try { await kill.ConfigureAwait(false); } catch { } }
                try { process.Dispose(); } catch { }
                try { cancellation.Dispose(); } catch { }
            });
        }
        public static Task KillDirect(int id, long startTicks) {
            return Task.Factory.StartNew(() => {
                try {
                    using (var process = Process.GetProcessById(id)) {
                        // A reused PID must never turn cleanup into a signal to
                        // a process this invocation did not start.
                        if (process.StartTime.ToUniversalTime().Ticks == startTicks)
                            process.Kill();
                    }
                } catch { }
            }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        }
    }
}
'@
}

function Invoke-BoundedNativeTreeKill {
<#
.SYNOPSIS
    Kill the process tree a bounded native command started.
.DESCRIPTION
    The single place Invoke-BoundedNativeCommand issues its kill, so a test
    can substitute a kill that fails without needing a process the current
    user cannot signal.

    Deliberately not SupportsShouldProcess and not named with a
    state-changing verb: an ambient -WhatIf would otherwise turn the kill
    into a no-op and leave a timed-out child running past the cap its
    caller was promised.

    The kill signals the child and every descendant it can still enumerate.
    On Linux the descendants are found from one stat file per process;
    elsewhere Process.Kill($true) finds them. A descendant that already
    detached itself (a double fork re-parents it to init) is not reached,
    and an application the tool asked a window server or service manager to
    launch was never a descendant at all, so a successful kill is not proof
    that everything the tool started has stopped.
.PARAMETER Process
    The started child process.
.PARAMETER DeadlineTimestamp
    Absolute Stopwatch timestamp at which to kill a still-running child.
    Zero issues the kill immediately. Arming it before output handling keeps
    the deadline independent of the supervising runspace.
.OUTPUTS
    Task[bool], completed with whether the kill succeeded. It never waits for
    process-tree enumeration on the calling thread.
#>
    [CmdletBinding()]
    [OutputType([System.Threading.Tasks.Task])]
    param(
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [ValidateRange(0, [long]::MaxValue)][long]$DeadlineTimestamp = 0
    )
    return [Yuruna.NativeCleanup]::KillTree($Process, $DeadlineTimestamp)
}

function Invoke-BoundedNativeCleanup {
<#
.SYNOPSIS
    Cancel pending reads and dispose native-process resources off the caller.
.OUTPUTS
    System.Threading.Tasks.Task
#>
    [CmdletBinding()]
    [OutputType([System.Threading.Tasks.Task])]
    param(
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][System.Threading.CancellationTokenSource]$Cancellation,
        [AllowNull()][System.Threading.Tasks.Task]$KillTask
    )
    return [Yuruna.NativeCleanup]::DisposeAsync($Process, $Cancellation, $KillTask)
}

function Invoke-BoundedNativeCommand {
<#
.SYNOPSIS
    Run a native command under a wall-clock cap with stdin closed and both
    output streams captured and size-bounded, killing the process tree if the
    cap is reached.
.DESCRIPTION
    `& tool args` inherits the caller's stdin, stdout and stderr and then waits
    with no bound. On an unattended host both halves of that are load-bearing:

      * A tool that reaches for the terminal -- a credential prompt, a consent
        dialog, anything that opens the controlling tty -- stops its whole
        process group with SIGTTIN/SIGTTOU when the caller is not the
        foreground job, and nobody is there to resume it.
      * A tool that talks to a wedged system service simply never returns.
        macOS `osascript` and `utmctl` both ride Apple Events, and an
        unresponsive tccd, appleeventsd or target application blocks the call
        indefinitely -- the tools carry no timeout of their own.

    Either way the caller stops making progress, and the only thing left that
    can end the wait is the runner's step watchdog, which ends the
    whole cycle over a single unanswered probe. Bounding the call turns that
    into a verdict the caller can act on in seconds.

    Closing stdin is what makes an interactive prompt fail rather than wait;
    redirecting both output streams keeps the child off the caller's terminal
    so it can never become a background reader of one.

    A timeout is reported as exit code 124, matching timeout(1) and the other
    bounded wrappers in the repo, with TimedOut set so a caller can tell it
    apart from a tool that ran and refused.

    The immediate child exiting is not the same event as its output streams
    reaching end of file: a client that backgrounds real work in a helper
    process (or simply forks) can exit itself while a descendant keeps both
    pipes open. `WaitForExit` returning `$true` only proves the direct child
    is gone. This function tracks stream end-of-file as a separate condition
    from process exit and never blocks past its own cap waiting for either --
    in particular it never touches an async read task's result before
    confirming, through a bounded wait, that the task has actually finished;
    doing so blocks the calling thread for as long as the task takes to
    complete, which can be far longer than any cap the caller thought they
    were getting. `DrainTimedOut` reports exactly that situation: the streams
    did not reach EOF inside the cap, so the captured output may be
    incomplete and must not be read as a complete answer. A read that faults
    (a decoder that refuses the child's bytes, a broken handle) is reported
    the same way: that stream is not polled again, and whatever it did not
    deliver is unknown, which is not end of file.

    The cap covers the whole call, cleanup included. A child still running
    when only a cleanup reserve of the cap is left -- a tenth of the cap, at
    least half a second and at most one second -- is killed, and the kill,
    the confirmation that the child exited and the last drain of both pipes
    are only awaited inside that reserve. The kill is armed at launch, so a
    scheduling pause or output observer cannot postpone it. Cleanup delegates run independently
    of the caller, so a stalled runtime cleanup cannot extend the cap. The
    floor is sized for the kill itself:
    finding the descendants means walking the whole process table, and a
    reserve smaller than that walk reports a child it did kill as a failed
    kill and returns after the cap. Process.Kill($true) reads every thread
    of every process on the way, which takes well over 100 ms on an idle
    host and grows with the host's thread count and load, so on Linux the
    walk reads one stat file per process instead. A descendant that escaped
    the kill (it detached before the kill enumerated the tree) can hold both
    pipes open for as long as it lives; the call still returns by the cap and
    reports DrainTimedOut. The price is that a tool gets the cap minus the
    reserve to run: 14 seconds of the default 15, half a second of a
    one-second cap.

    A kill that succeeded does not prove that every descendant, or an
    application the tool launched through a window server, has stopped.
    Validate ownership and postconditions separately. A killed or timed-out
    mutation has an unknown outcome -- the tool may have acted before it was
    killed -- so resolve it with a fresh postcondition probe instead of
    replaying the action from its exit code.

    Never wrap a detached spawn in this primitive: `open -a UTM`, an
    osascript dialog watchdog, a port forwarder, or anything else that is
    meant to outlive the call. The timeout kills the process tree, which is
    the very process the caller meant to leave running. Bound only its launch
    acknowledgment and verify the launched process by identity afterward.

    Captured output is capped at `MaxCapturedChars` per stream. Once a stream
    hits the cap this function keeps reading (and discarding) from it rather
    than stopping: an OS pipe has a finite buffer, and a reader that simply
    stops taking bytes leaves a still-running, unbounded-output child blocked
    on its next write for as long as it lives -- exactly the kind of hang
    this primitive exists to prevent. `OutputTruncated` reports when either
    stream was cut.
.PARAMETER FilePath
    Command to run: a name resolved on PATH, or a full path to an executable.
.PARAMETER ArgumentList
    Arguments passed through verbatim -- no shell, so no quoting to undo.
.PARAMETER TimeoutSeconds
    Wall-clock cap covering the entire call: launch, execution, the kill of a
    child that outlives it, and draining both streams. Default 15s: long
    enough that a merely busy host still answers, short enough that a wedged
    one is reported inside a preamble rather than by the watchdog. Longer
    provisioning callers may use up to 2147483 seconds, the largest whole
    second cap whose milliseconds fit a bounded Task.Wait call.
.PARAMETER Environment
    Extra environment variables for the child only.
.PARAMETER RemoveEnvironmentVariable
    Inherited variable names to remove from the child before applying Environment.
    The parent environment is unchanged; an explicit Environment value wins.
.PARAMETER WorkingDirectory
    Optional working directory for the child process.
.PARAMETER OutputHandler
    Optional fast callback receiving a retained output chunk and its stream name
    (stdout or stderr) while the child is running. Output past MaxCapturedChars
    is drained without calling the handler. Handler failures are recorded in
    OutputHandlerError while the process remains supervised.
.PARAMETER IdleHandler
    Optional fast callback, called with no arguments when a wait slice of up
    to half a second ends with no output and the child still running, such as
    to redraw a progress line whose clock must keep moving. Like the output
    handler it runs on the caller's thread. A failure is recorded in
    OutputHandlerError, and neither handler is called again.
.PARAMETER StopWhen
    Optional callback that runs while the child process is active.
    If the callback gives `$true`, the function stops the process tree and sets StoppedEarly.
    If the callback gives an error, the function sets OutputHandlerError and continues to wait.
.PARAMETER MaxCapturedChars
    Per-stream cap on retained output. Defaults to 256K characters, generous
    for any diagnostic tool this wraps while keeping a runaway or malicious
    writer from growing this call's memory without bound.
.PARAMETER StreamEncoding
    Optional encoding for both output streams. SSH callers use UTF-8 for
    guest output; other native tools retain their platform encoding.
.PARAMETER Deadline
    A shared deadline from New-YurunaDeadline. The cap becomes the lesser of
    TimeoutSeconds and the deadline's remaining time. With less than one
    second remaining nothing is resolved or launched: Started and TimedOut
    stay $false and DeadlineExhausted is $true, because a call that was never
    issued must not read as a tool that failed to answer.
.OUTPUTS
    [hashtable] @{ ExitCode; StdOut; StdErr; TimedOut; Started; DrainTimedOut;
    KillFailed; OutputTruncated; ElapsedMs; DeadlineExhausted; ProcessID;
    StartError; StartWin32Error; CleanupPending; KillRequestedAtMs;
    KillTaskStatus; KillTaskSucceeded; ExitObserved }.
    Started is $false when the command could not be found or launched, or
    when the deadline left no time to issue it; ExitCode then stays -1 and
    both streams are empty. TimedOut with ExitCode 124 means the child was
    still running at the cap and was killed. DrainTimedOut means a stream had
    not reached EOF when this call returned, or a read of it faulted, so
    StdOut/StdErr may be incomplete even though ExitCode is real. KillFailed
    means the kill threw, or the child was not observed to exit before the
    cap. OutputTruncated means a stream was cut at MaxCapturedChars.
    DeadlineExhausted means nothing was launched because the shared deadline
    had under one second left. ProcessID is the direct child's PID, 0 when
    nothing started. StartError retains the launch exception detail, and
    StartWin32Error the system error code of a launch the system refused (0
    otherwise), so a caller can classify that refusal by its code.
    CleanupPending reports asynchronous resource disposal still in progress;
    it does not invalidate fully drained output from a process that exited
    normally. Gate
    any reading of the output as a complete answer on
    Test-BoundedNativeResultComplete.
    Kill timing fields distinguish delayed supervision or dispatch from a slow
    process-tree kill. ExitObserved reports whether the direct child's exit
    was confirmed.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [ValidateRange(1, 2147483)][int]$TimeoutSeconds = 15,
        [hashtable]$Environment,
        [string]$WorkingDirectory,
        [scriptblock]$OutputHandler,
        [scriptblock]$IdleHandler,
        [ValidateRange(4096, 67108864)][int]$MaxCapturedChars = 262144,
        [System.Text.Encoding]$StreamEncoding,
        [ValidateNotNull()][psobject]$Deadline,
        [string[]]$RemoveEnvironmentVariable = @(),
        [scriptblock]$StopWhen
    )
    $result = @{
        ExitCode = -1; StdOut = ''; StdErr = ''; TimedOut = $false; StoppedEarly = $false; Started = $false
        DrainTimedOut = $false; KillFailed = $false; OutputTruncated = $false; ElapsedMs = 0
        DeadlineExhausted = $false; ProcessID = 0; StartError = ''; StartWin32Error = 0; CleanupPending = $false; OutputHandlerError = ''
        KillRequestedAtMs = -1L; KillTaskStatus = 'NotStarted'; KillTaskSucceeded = $false; ExitObserved = $false
    }
    $startedAtTicks = [System.Diagnostics.Stopwatch]::GetTimestamp()
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $capMs = [long]$TimeoutSeconds * 1000
    if ($PSBoundParameters.ContainsKey('Deadline')) {
        $deadlineRemainingMs = [long](Get-YurunaDeadlineRemainingMs -Deadline $Deadline)
        if ($deadlineRemainingMs -lt 1000) {
            Write-Verbose "Invoke-BoundedNativeCommand: '$FilePath' not launched; the shared deadline has ${deadlineRemainingMs} ms left."
            $result.DeadlineExhausted = $true
            $result.ElapsedMs = $stopwatch.ElapsedMilliseconds
            return $result
        }
        $capMs = [Math]::Min($capMs, $deadlineRemainingMs)
    }
    # The reserve is carved out of the cap, never added to it: the kill, the
    # exit confirmation and the last drain must all fit before the cap. The
    # 500 ms floor covers the process-table walk that finds the tree.
    $reserveMs = [long][Math]::Min(1000, [Math]::Max(500, [Math]::Floor($capMs / 10)))
    $execMs    = $capMs - $reserveMs

    $resolved = (Get-Command -CommandType Application -Name $FilePath -ErrorAction SilentlyContinue |
        Select-Object -First 1).Source
    if (-not $resolved -and (Test-Path -LiteralPath $FilePath -PathType Leaf)) { $resolved = $FilePath }
    if (-not $resolved) {
        Write-Verbose "Invoke-BoundedNativeCommand: '$FilePath' was not found."
        $result.ElapsedMs = $stopwatch.ElapsedMilliseconds
        return $result
    }
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $resolved
    foreach ($argument in $ArgumentList) { [void]$psi.ArgumentList.Add([string]$argument) }
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardInput  = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    if ($StreamEncoding) {
        $psi.StandardOutputEncoding = $StreamEncoding
        $psi.StandardErrorEncoding = $StreamEncoding
    }
    foreach ($name in $RemoveEnvironmentVariable) { [void]$psi.Environment.Remove($name) }
    if ($Environment) {
        foreach ($key in $Environment.Keys) { $psi.Environment["$key"] = [string]$Environment[$key] }
    }
    Initialize-BoundedNativeCleanup
    $proc = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        Write-Verbose "Invoke-BoundedNativeCommand: could not start '$resolved': $($_.Exception.Message)"
        $result.StartError = $_.Exception.Message
        # PowerShell wraps the exception the launch threw in one for the method
        # call; the system's refusal carries its code on the one inside.
        $launch = $_.Exception
        if ($launch -is [System.Management.Automation.MethodInvocationException] -and $launch.InnerException) { $launch = $launch.InnerException }
        if ($launch -is [System.ComponentModel.Win32Exception]) { $result.StartWin32Error = [int]$launch.NativeErrorCode }
        $result.ElapsedMs = $stopwatch.ElapsedMilliseconds
        return $result
    }
    $result.Started   = $true
    $result.ProcessID = [int]$proc.Id
    $processStartTicks = 0L
    try { $processStartTicks = $proc.StartTime.ToUniversalTime().Ticks } catch { $null = $_ }
    # Closed rather than left open and empty: a child that reads stdin gets EOF
    # and gives up, where an open pipe leaves it waiting on input never coming.
    try { $proc.StandardInput.Close() } catch { $null = $_ }

    $cts = [System.Threading.CancellationTokenSource]::new()

    $outBuf     = [char[]]::new(8192)
    $errBuf     = [char[]]::new(8192)
    $outSb      = [System.Text.StringBuilder]::new()
    $errSb      = [System.Text.StringBuilder]::new()
    $outTrunc   = $false
    $errTrunc   = $false
    $outEof     = $false
    $errEof     = $false
    $readFault  = $false
    $exited     = $false
    $killIssued = $false
    $killThrew  = $false
    $killTask   = $null
    $deadlineTask = $null
    $nextCheckMs = 500L

    # Appends at most enough of Buffer to fill Builder to MaxChars, then keeps
    # silently discarding: the caller's own next ReadAsync call is what
    # actually keeps draining the pipe, this only decides what to keep.
    function Add-BoundedNativeChunk {
        param([System.Text.StringBuilder]$Builder, [char[]]$Buffer, [int]$Count, [int]$MaxChars, [ref]$Truncated)
        if ($Truncated.Value) { return }
        $room = $MaxChars - $Builder.Length
        if ($room -le 0) { $Truncated.Value = $true; return }
        $take = [Math]::Min($room, $Count)
        [void]$Builder.Append($Buffer, 0, $take)
        if ($take -lt $Count) { $Truncated.Value = $true }
    }

    # See https://yuruna.link/4213a0b3-000b
    $outTask  = $proc.StandardOutput.ReadAsync([Memory[char]]::new($outBuf), $cts.Token).AsTask()
    $errTask  = $proc.StandardError.ReadAsync([Memory[char]]::new($errBuf), $cts.Token).AsTask()
    $exitTask = [Yuruna.NativeCleanup]::ObserveExit($proc)

    $killDeadlineTicks = $startedAtTicks + [long]($execMs * [Diagnostics.Stopwatch]::Frequency / 1000.0)
    try {
        $killTask = Invoke-BoundedNativeTreeKill -Process $proc -DeadlineTimestamp $killDeadlineTicks
    } catch {
        $alreadyGone = $false
        try { $alreadyGone = $proc.HasExited } catch { $alreadyGone = $false }
        if (-not $alreadyGone) {
            $killThrew = $true
            Write-Verbose "Invoke-BoundedNativeCommand: arming cleanup for '$resolved' (pid $($result.ProcessID)) failed: $($_.Exception.Message)"
        }
    }

    # One loop covers execution and cleanup. Until the kill the loop runs to
    # the execution window; once the child has exited or been killed it runs
    # to the cap, pumping whichever of exit, stdout and stderr is still
    # pending, so the post-kill join is bounded by the same cap.
    while (-not ($outEof -and $errEof -and $exited)) {
        $elapsed = $stopwatch.ElapsedMilliseconds
        if ([Yuruna.NativeCleanup]::KillRequestedTicks($killTask) -gt 0) { $killIssued = $true }
        if (-not $exited -and -not $killIssued -and $elapsed -ge $execMs) {
            try { $exited = $exitTask.IsCompleted -or $proc.HasExited } catch { $null = $_ }
            if (-not $exited) { $killIssued = $true; $result.KillRequestedAtMs = $elapsed }
            continue
        }
        if ($StopWhen -and -not $killIssued -and $elapsed -ge $nextCheckMs -and -not $exitTask.IsCompleted) {
            try { $stop = & $StopWhen } catch {
                $result.OutputHandlerError = $_.Exception.Message
                $StopWhen = $null
                continue
            }
            $elapsed = $stopwatch.ElapsedMilliseconds
            $nextCheckMs = $elapsed + 500
            if ($stop -is [bool] -and $stop -and $elapsed -lt $execMs -and -not $exitTask.IsCompleted) {
                # Keep the timer active until the child process stops.
                $deadlineTask = $killTask
                $killIssued = $true
                $result.StoppedEarly = $true
                $capMs = $elapsed + $reserveMs
                try { $killTask = Invoke-BoundedNativeTreeKill -Process $proc }
                catch { $killThrew = $true }
            }
            continue
        }
        $limit     = if ($exited -or $killIssued) { $capMs } else { $execMs }
        $remaining = $limit - $elapsed
        if ($remaining -le 0) { break }
        $pending = [System.Collections.Generic.List[System.Threading.Tasks.Task]]::new()
        if (-not $outEof) { [void]$pending.Add($outTask) }
        if (-not $errEof) { [void]$pending.Add($errTask) }
        if (-not $exited) { [void]$pending.Add($exitTask) }
        # Short slices after the kill so the join notices the cap promptly.
        $sliceCap = if ($killIssued) { 100 } else { 500 }
        $slice = [int][Math]::Min($sliceCap, $remaining)
        if ($slice -le 0) { break }
        $idx = [System.Threading.Tasks.Task]::WaitAny($pending.ToArray(), $slice)
        if ($idx -lt 0) {
            if ($IdleHandler -and -not $exited -and -not $killIssued -and -not $result.OutputHandlerError) {
                try { & $IdleHandler | Out-Null } catch { $result.OutputHandlerError = $_.Exception.Message }
            }
            continue
        }
        $finished = $pending[$idx]
        if ($finished -eq $exitTask -and -not $exited) {
            $exited = $true
            try { $null = $exitTask.GetAwaiter().GetResult() } catch { $null = $_ }
        }
        if ($finished -eq $outTask -and -not $outEof) {
            $n = 0
            # A faulted read ends the polling of this stream but is not end
            # of file: what the child wrote past the fault is unknown, so
            # the capture is reported incomplete, as an unfinished drain is.
            try { $n = $outTask.GetAwaiter().GetResult() } catch {
                $outEof = $true; $readFault = $true
                Write-Verbose "Invoke-BoundedNativeCommand: reading stdout of '$resolved' failed: $($_.Exception.Message)"
            }
            if ($n -le 0) { $outEof = $true }
            else {
                if ($OutputHandler -and -not $result.OutputHandlerError) {
                    $take = [Math]::Min($n, [Math]::Max(0, $MaxCapturedChars - $outSb.Length))
                    if ($take -gt 0) {
                        try { & $OutputHandler ([string]::new($outBuf, 0, $take)) 'stdout' | Out-Null }
                        catch { $result.OutputHandlerError = $_.Exception.Message }
                    }
                }
                Add-BoundedNativeChunk -Builder $outSb -Buffer $outBuf -Count $n -MaxChars $MaxCapturedChars -Truncated ([ref]$outTrunc)
                $outTask = $proc.StandardOutput.ReadAsync([Memory[char]]::new($outBuf), $cts.Token).AsTask()
            }
        }
        if ($finished -eq $errTask -and -not $errEof) {
            $n = 0
            try { $n = $errTask.GetAwaiter().GetResult() } catch {
                $errEof = $true; $readFault = $true
                Write-Verbose "Invoke-BoundedNativeCommand: reading stderr of '$resolved' failed: $($_.Exception.Message)"
            }
            if ($n -le 0) { $errEof = $true }
            else {
                if ($OutputHandler -and -not $result.OutputHandlerError) {
                    $take = [Math]::Min($n, [Math]::Max(0, $MaxCapturedChars - $errSb.Length))
                    if ($take -gt 0) {
                        try { & $OutputHandler ([string]::new($errBuf, 0, $take)) 'stderr' | Out-Null }
                        catch { $result.OutputHandlerError = $_.Exception.Message }
                    }
                }
                Add-BoundedNativeChunk -Builder $errSb -Buffer $errBuf -Count $n -MaxChars $MaxCapturedChars -Truncated ([ref]$errTrunc)
                $errTask = $proc.StandardError.ReadAsync([Memory[char]]::new($errBuf), $cts.Token).AsTask()
            }
        }
    }

    # A scheduling pause can expire the cap while a read has already placed
    # bytes in its buffer. Retain those bytes without another read, wait, or
    # callback; an unfinished stream still reports an incomplete drain.
    if (-not $outEof -and $outTask.IsCompletedSuccessfully) {
        $n = $outTask.GetAwaiter().GetResult()
        if ($n -le 0) { $outEof = $true }
        else { Add-BoundedNativeChunk -Builder $outSb -Buffer $outBuf -Count $n -MaxChars $MaxCapturedChars -Truncated ([ref]$outTrunc) }
    }
    if (-not $errEof -and $errTask.IsCompletedSuccessfully) {
        $n = $errTask.GetAwaiter().GetResult()
        if ($n -le 0) { $errEof = $true }
        else { Add-BoundedNativeChunk -Builder $errSb -Buffer $errBuf -Count $n -MaxChars $MaxCapturedChars -Truncated ([ref]$errTrunc) }
    }
    $result.DrainTimedOut   = $readFault -or -not ($outEof -and $errEof)
    $result.OutputTruncated = ($outTrunc -or $errTrunc)
    $result.StdOut          = $outSb.ToString()
    $result.StdErr          = $errSb.ToString()
    # A kill that returned just as the cap ran out leaves the loop before a
    # WaitAny slice could observe the exit; one non-blocking look keeps a
    # child that really is gone from being reported as a failed kill.
    if (-not $exited) {
        try { $exited = $exitTask.IsCompleted -or $proc.HasExited } catch { $null = $_ }
    }
    $requestedTicks = [Yuruna.NativeCleanup]::KillRequestedTicks($killTask)
    if ($requestedTicks -gt 0) {
        $killIssued = $true
        $result.KillRequestedAtMs = [long](($requestedTicks - $startedAtTicks) * 1000.0 / [Diagnostics.Stopwatch]::Frequency)
    }
    if ($killIssued) {
        $result.TimedOut = -not $result.StoppedEarly
        if ($result.TimedOut) { $result.ExitCode = 124 }
        # Tree enumeration may be the operation that stalled. An independently
        # opened, identity-checked handle can still stop the direct client.
        if (-not $exited -and $processStartTicks -gt 0) {
            $null = [Yuruna.NativeCleanup]::KillDirect($result.ProcessID, $processStartTicks)
        }
    } else {
        # Reaching here without a kill means the loop only ended after the
        # child's exit was observed, so ExitCode is safe to read.
        $result.ExitCode = [int]$proc.ExitCode
    }
    # Keep the process handle open until all tasks stop.
    $joinTask = $killTask
    if ($deadlineTask) { $joinTask = [System.Threading.Tasks.Task]::WhenAll($deadlineTask, $killTask) }
    $cleanupTask = Invoke-BoundedNativeCleanup -Process $proc -Cancellation $cts -KillTask $joinTask
    $cleanupRemaining = [int][Math]::Max(0, $capMs - $stopwatch.ElapsedMilliseconds)
    if ($cleanupRemaining -gt 0) { $null = $cleanupTask.Wait($cleanupRemaining) }
    $result.CleanupPending = -not $cleanupTask.IsCompleted
    $result.ExitObserved = $exited
    if ($killIssued) {
        # The exit notification can beat the kill delegate's return. Assess
        # completion after the bounded cleanup join, not that earlier race.
        $killFinished = $null -ne $killTask -and $killTask.IsCompletedSuccessfully
        $killSucceeded = $killFinished -and $killTask.Result
        $result.KillTaskSucceeded = $killSucceeded
        $result.KillFailed = ($killThrew -or -not $exited -or -not $killSucceeded)
        if ($killTask) {
            $result.KillTaskStatus = $killTask.Status.ToString()
        }
    }
    $result.ElapsedMs = $stopwatch.ElapsedMilliseconds
    return $result
}

function Test-BoundedNativeResultComplete {
<#
.SYNOPSIS
    $true only when an Invoke-BoundedNativeCommand result is a complete
    answer: the tool was launched, exited on its own inside the cap, and both
    streams were read to the end without truncation.
.DESCRIPTION
    A probe or classifier that reads a tool's output as "responsive",
    "absent", "stopped" or "nothing running" must first know it has all of
    the output. A timed-out, killed, drain-incomplete, truncated or
    never-issued call has an unknown answer, and treating its partial output
    as complete turns "could not tell" into a positive verdict. An absent key
    counts as false, so a result hashtable from an older mock or wrapper that
    predates a flag still classifies.
.PARAMETER Result
    The hashtable returned by Invoke-BoundedNativeCommand.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowNull()][System.Collections.IDictionary]$Result)
    if ($null -eq $Result) { return $false }
    if (-not [bool]$Result['Started']) { return $false }
    foreach ($flag in @('TimedOut', 'StoppedEarly', 'DrainTimedOut', 'OutputTruncated', 'KillFailed', 'DeadlineExhausted')) {
        if ([bool]$Result[$flag]) { return $false }
    }
    return $true
}

function Get-YurunaSaturatedTick {
<#
.SYNOPSIS
    Base plus Offset clamped to the [long] range instead of overflowing.
.DESCRIPTION
    PowerShell widens an overflowing [long] sum to [double] silently, and a
    later [long] cast of that double throws. A deadline built from a huge
    budget, or reserved below a tiny expiry, must saturate instead.
.OUTPUTS
    [long]
#>
    [CmdletBinding()]
    [OutputType([long])]
    param(
        [Parameter(Mandatory)][long]$Base,
        [Parameter(Mandatory)][long]$Offset
    )
    if ($Offset -gt 0 -and $Base -gt ([long]::MaxValue - $Offset)) { return [long]::MaxValue }
    if ($Offset -lt 0 -and $Base -lt ([long]::MinValue - $Offset)) { return [long]::MinValue }
    return [long]($Base + $Offset)
}

function New-YurunaDeadline {
<#
.SYNOPSIS
    Build a boot-relative deadline from a budget in milliseconds, comparable
    across process boundaries on this host, or carve a child deadline out of
    a parent one.
.DESCRIPTION
    [System.Diagnostics.Stopwatch] resets whenever the process that started it
    exits, so it cannot describe a deadline that must survive the sg group
    re-exec in Invoke-LibvirtGroupReExecIfNeeded, or any other relaunch: the
    child process needs to recompute "how much is left" on its own, without
    the parent's Stopwatch object. [Environment]::TickCount64 is a signed
    64-bit count of milliseconds since boot that every process on the same
    host reads from the same clock, so passing the absolute expiry tick --
    not a remaining-seconds count computed once and never revisited -- lets
    any later process on this host, including one that received only a
    plain [long] over a command line or environment variable, recompute the
    true remaining time at the moment it asks.

    Only ExpiryTick is meant to cross a process boundary; reconstruct a
    deadline object from it with New-YurunaDeadlineFromExpiry rather than
    passing this object itself, which pwsh -File cannot transport anyway.

    The Child set carves phases out of one monotonic budget so no phase can
    outlive the whole: the child expires ReserveMilliseconds before its
    parent, and no later than TotalMs from now when that is given.
    A child is never later than its parent and may already be expired; that
    is a zero remaining time, not an error. It inherits the parent's clock.
.PARAMETER TotalMs
    Budget set: the budget from the current tick. Child set: an optional
    upper bound on the child's own length, measured from now.
.PARAMETER ClockTicks
    Injected clock for tests: a script block returning the current tick as a
    [long]. Defaults to { [Environment]::TickCount64 }.
.PARAMETER Parent
    Child set: the deadline this one is carved from.
.PARAMETER ReserveMilliseconds
    Child set: time held back from the parent for the phases that follow.
.OUTPUTS
    [pscustomobject] @{ ExpiryTick; ClockTicks }. Treat ExpiryTick as
    immutable once returned; nothing in this module mutates it.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory record only; nothing on disk or in process state changes, so ShouldProcess would be theater.')]
    [CmdletBinding(DefaultParameterSetName = 'Budget')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Budget')]
        [Parameter(ParameterSetName = 'Child')]
        [ValidateRange(0, [long]::MaxValue)][long]$TotalMs,
        [Parameter(ParameterSetName = 'Budget')][scriptblock]$ClockTicks,
        [Parameter(Mandatory, ParameterSetName = 'Child')]
        [ValidateScript({ $null -ne $_.PSObject.Properties['ExpiryTick'] })]
        [psobject]$Parent,
        [Parameter(ParameterSetName = 'Child')]
        [ValidateRange(0, [long]::MaxValue)][long]$ReserveMilliseconds = 0
    )
    if ($PSCmdlet.ParameterSetName -eq 'Child') {
        $clock  = if ($Parent.ClockTicks) { $Parent.ClockTicks } else { { [Environment]::TickCount64 } }
        $expiry = Get-YurunaSaturatedTick -Base ([long]$Parent.ExpiryTick) -Offset (-$ReserveMilliseconds)
        if ($PSBoundParameters.ContainsKey('TotalMs')) {
            $now = [long](& $clock)
            $expiry = [Math]::Min($expiry, (Get-YurunaSaturatedTick -Base $now -Offset $TotalMs))
        }
        return New-YurunaDeadlineFromExpiry -ExpiryTick $expiry -ClockTicks $clock
    }
    $clock = if ($ClockTicks) { $ClockTicks } else { { [Environment]::TickCount64 } }
    $now = [long](& $clock)
    return New-YurunaDeadlineFromExpiry -ExpiryTick (Get-YurunaSaturatedTick -Base $now -Offset $TotalMs) -ClockTicks $clock
}

function New-YurunaDeadlineFromExpiry {
<#
.SYNOPSIS
    Wrap an already-computed boot-relative expiry tick -- received from a
    parent process, an admitted request's journal, or a relaunch -- as a
    deadline object with the same Get-YurunaDeadlineRemainingMs /
    Test-YurunaDeadlineExpired surface as New-YurunaDeadline.
.PARAMETER ExpiryTick
    A value from [Environment]::TickCount64 on this same host, plus whatever
    budget the original caller applied.
.PARAMETER MaximumMilliseconds
    The receiving entry's own allowance. The stored expiry is the earlier of
    ExpiryTick and now plus this value, so a value supplied over a command
    line can shorten the budget but never enlarge it, and a value already in
    the past stays expired.
.PARAMETER ClockTicks
    Injected clock for tests; see New-YurunaDeadline.
.OUTPUTS
    [pscustomobject] @{ ExpiryTick; ClockTicks }
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory record only; nothing on disk or in process state changes, so ShouldProcess would be theater.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][long]$ExpiryTick,
        [ValidateRange(0, [long]::MaxValue)][long]$MaximumMilliseconds,
        [scriptblock]$ClockTicks
    )
    $clock = if ($ClockTicks) { $ClockTicks } else { { [Environment]::TickCount64 } }
    $expiry = $ExpiryTick
    if ($PSBoundParameters.ContainsKey('MaximumMilliseconds')) {
        $now = [long](& $clock)
        $expiry = [Math]::Min($expiry, (Get-YurunaSaturatedTick -Base $now -Offset $MaximumMilliseconds))
    }
    return [pscustomobject]@{
        PSTypeName = 'Yuruna.Deadline'
        ExpiryTick = [long]$expiry
        ClockTicks = $clock
    }
}

function Get-YurunaDeadlineRemainingMs {
<#
.SYNOPSIS
    Milliseconds left on a deadline built by New-YurunaDeadline or
    New-YurunaDeadlineFromExpiry, floored at zero.
.OUTPUTS
    [long]
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'The plural is the unit, not a collection: a duration is named <Name>Ms so a bare number cannot be read in the wrong unit.')]
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)][ValidateNotNull()]$Deadline)
    $clock = if ($Deadline.ClockTicks) { $Deadline.ClockTicks } else { { [Environment]::TickCount64 } }
    $now = [long](& $clock)
    return [Math]::Max([long]0, (Get-YurunaSaturatedTick -Base ([long]$Deadline.ExpiryTick) -Offset (-$now)))
}

function Test-YurunaDeadlineExpired {
<#
.SYNOPSIS
    $true once a deadline's remaining time has reached zero.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][ValidateNotNull()]$Deadline)
    return (Get-YurunaDeadlineRemainingMs -Deadline $Deadline) -le 0
}

function Get-YurunaDeadlineBoundedSeconds {
<#
.SYNOPSIS
    Remaining whole seconds on a deadline, clamped to a native call's own
    ceiling, or $null when there is no usable time left.
.DESCRIPTION
    Invoke-BoundedNativeCommand declares -TimeoutSeconds as
    [ValidateRange(1, 3600)], and Invoke-UtmctlProbe / Invoke-MacBoundedTool
    narrow that further to 600: passing a computed remainder of 0 or a
    fractional second below 1 throws a parameter-binding error at the call
    site instead of returning a structured refusal. Every call that derives
    its timeout from a shared deadline checks the remaining time through this
    function first and skips the call entirely on $null, rather than ever
    passing a sub-one-second value through to a [ValidateRange(1, ...)]
    parameter.
.PARAMETER Ceiling
    The target parameter's own upper bound (600 for Invoke-UtmctlProbe /
    Invoke-MacBoundedTool, 3600 for Invoke-BoundedNativeCommand itself).
.PARAMETER ReserveMilliseconds
    Time to keep back for the work that follows the call -- a poll's next
    probe, a cleanup step -- subtracted before the whole seconds are counted.
.OUTPUTS
    [Nullable[int]]
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'The plural is the unit, not a collection: a duration is named <Name>Seconds so a bare number cannot be read in the wrong unit.')]
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()]$Deadline,
        [ValidateRange(1, 3600)][int]$Ceiling = 3600,
        [ValidateRange(0, [long]::MaxValue)][long]$ReserveMilliseconds = 0
    )
    $remainingMs = Get-YurunaDeadlineRemainingMs -Deadline $Deadline
    $usableMs = Get-YurunaSaturatedTick -Base $remainingMs -Offset (-$ReserveMilliseconds)
    $seconds = [Math]::Floor($usableMs / 1000.0)
    if ($seconds -lt 1) { return $null }
    return [int][Math]::Min([double]$seconds, [double]$Ceiling)
}

function Wait-YurunaDeadlineInterval {
<#
.SYNOPSIS
    Sleep for a poll or backoff interval without sleeping past a deadline.
.DESCRIPTION
    A fixed Start-Sleep inside a deadline-bounded loop is how a loop that
    checks its deadline on every iteration still overruns it: the last sleep
    begins with a second left and ends thirty seconds later. This sleeps the
    lesser of the interval and the deadline's remaining time, and reports
    whether any time is left afterwards so the caller's loop can stop.
.PARAMETER Deadline
    A deadline from New-YurunaDeadline.
.PARAMETER Milliseconds
    The interval the caller wanted to wait.
.PARAMETER Sleep
    Injected sleeper for tests: a script block taking the milliseconds to
    sleep. Defaults to Start-Sleep.
.OUTPUTS
    [bool] $true when the deadline still has time left after the wait.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()]$Deadline,
        [Parameter(Mandatory)][ValidateRange(0, 3600000)][int]$Milliseconds,
        [scriptblock]$Sleep
    )
    $remainingMs = Get-YurunaDeadlineRemainingMs -Deadline $Deadline
    $sleepMs = [int][Math]::Min([long]$Milliseconds, $remainingMs)
    if ($sleepMs -gt 0) {
        if ($Sleep) { $null = & $Sleep $sleepMs } else { Start-Sleep -Milliseconds $sleepMs }
    }
    return ((Get-YurunaDeadlineRemainingMs -Deadline $Deadline) -gt 0)
}

function Get-YurunaOSName {
<#
.SYNOPSIS
    The current OS as the lowercase platform token the private-state and
    I/O helpers key their tables on: linux, macos or windows.
.OUTPUTS
    [string]
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($IsWindows) { return 'windows' }
    if ($IsMacOS) { return 'macos' }
    return 'linux'
}

function Get-YurunaIOFailureKind {
<#
.SYNOPSIS
    Classify a file-system exception into the small set of outcomes a caller
    can act on differently.
.DESCRIPTION
    A lock or record writer has to tell "someone else holds this" (retry
    within a bounded wait) apart from permanent failures (a missing parent,
    a full or read-only disk, denied access) that no amount of retrying
    fixes. .NET raises most of these as a plain IOException -- a missing
    directory is a DirectoryNotFoundException, which is itself an
    IOException -- so a catch on the IOException type alone reports a
    missing directory as contention and spins on it.

    Classification is by exception type first, then by HResult, never by
    message text: messages are localized and reworded between runtime
    versions. On
    Unix .NET puts the raw errno in an IOException's HResult, and errno
    numbers differ between Linux and macOS, so the platform selects the
    table. On Windows the HResult is the Win32 error in HRESULT form.

    PowerShell wraps exceptions thrown by a .NET method call in a
    MethodInvocationException; that wrapper, a TargetInvocationException and
    a single-inner AggregateException are unwrapped first.
.PARAMETER Exception
    The caught exception ($_.Exception in a catch block).
.PARAMETER Platform
    linux, macos or windows; defaults to the current OS. A test passes it to
    classify another platform's codes.
.OUTPUTS
    [string] sharing-violation, access-denied, parent-missing, not-found,
    disk-full, read-only or io-error.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][System.Exception]$Exception,
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    $current = $Exception
    for ($depth = 0; $depth -lt 16; $depth++) {
        $inner = $null
        if ($current -is [System.Management.Automation.MethodInvocationException] -or
            $current -is [System.Reflection.TargetInvocationException]) {
            $inner = $current.InnerException
        } elseif ($current -is [System.AggregateException] -and $current.InnerExceptions.Count -eq 1) {
            $inner = $current.InnerExceptions[0]
        }
        if ($null -eq $inner) { break }
        $current = $inner
    }
    if ($current -is [System.UnauthorizedAccessException]) { return 'access-denied' }
    if ($current -is [System.IO.DirectoryNotFoundException]) { return 'parent-missing' }
    if ($current -is [System.IO.FileNotFoundException]) { return 'not-found' }
    if ($current -isnot [System.IO.IOException]) { return 'io-error' }

    $hr = [int]$current.HResult
    if ($Platform -eq 'windows') {
        # HRESULT_FROM_WIN32: facility 7 in the high word, the Win32 error in
        # the low word.
        if (($hr -band -65536) -ne -2147024896) { return 'io-error' }
        switch ($hr -band 0xFFFF) {
            32      { return 'sharing-violation' }  # ERROR_SHARING_VIOLATION
            33      { return 'sharing-violation' }  # ERROR_LOCK_VIOLATION
            112     { return 'disk-full' }          # ERROR_DISK_FULL
            39      { return 'disk-full' }          # ERROR_HANDLE_DISK_FULL
            5       { return 'access-denied' }      # ERROR_ACCESS_DENIED
            19      { return 'read-only' }          # ERROR_WRITE_PROTECT
            3       { return 'parent-missing' }     # ERROR_PATH_NOT_FOUND
            2       { return 'not-found' }          # ERROR_FILE_NOT_FOUND
            default { return 'io-error' }
        }
    }
    $wouldBlock = if ($Platform -eq 'macos') { 35 } else { 11 }
    $quota      = if ($Platform -eq 'macos') { 69 } else { 122 }
    if ($hr -eq $wouldBlock) { return 'sharing-violation' }
    if ($hr -eq 28 -or $hr -eq $quota) { return 'disk-full' }
    if ($hr -eq 30) { return 'read-only' }
    if ($hr -eq 13 -or $hr -eq 1) { return 'access-denied' }
    if ($hr -eq 20) { return 'parent-missing' }
    if ($hr -eq 2) { return 'not-found' }
    return 'io-error'
}

function Resolve-YurunaCanonicalPath {
<#
.SYNOPSIS
    Resolve every symbolic link and junction in a path, component by
    component, without launching a process.
.DESCRIPTION
    Two spellings of one directory -- a checkout reached through a symlink,
    a home directory under a linked volume -- must compare equal before a
    containment check (is this private root inside a served tree?) or a lock
    namespace decision can be trusted. GetFullPath only collapses `.` and
    `..` lexically; it never looks at the disk.

    Each existing component is checked for a link target; a relative target
    resolves against the directory that holds the link, and `..` applies to
    the already-resolved path, so a link followed by `..` lands where the
    kernel would. Components that do not exist yet are appended as written,
    so a path about to be created still canonicalizes. More than MaxLinks
    link hops reports a loop instead of spinning.
.PARAMETER Path
    Absolute or relative (to the current file-system location) path.
.PARAMETER MaxLinks
    Link hops allowed before the walk is declared a loop (the POSIX
    SYMLOOP_MAX default is 40).
.OUTPUTS
    [pscustomobject] @{ Resolved; Path; Reason ok|link-loop|error; LinkCount }
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [ValidateRange(1, 128)][int]$MaxLinks = 40
    )
    $linkCount = 0
    try {
        $full = $Path
        if (-not [System.IO.Path]::IsPathRooted($full)) {
            $base = (Get-Location -PSProvider FileSystem).ProviderPath
            $full = [System.IO.Path]::Combine($base, $full)
        }
        $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
        $root = [System.IO.Path]::GetPathRoot($full)
        $queue = [System.Collections.Generic.List[string]]::new()
        foreach ($part in $full.Substring($root.Length).Split($separators)) { [void]$queue.Add($part) }
        $current = $root
        $missing = $false
        while ($queue.Count -gt 0) {
            $component = $queue[0]
            $queue.RemoveAt(0)
            if ([string]::IsNullOrEmpty($component) -or $component -eq '.') { continue }
            if ($component -eq '..') {
                $parent = [System.IO.Path]::GetDirectoryName($current)
                $current = if ($parent) { $parent } else { $root }
                continue
            }
            $candidate = [System.IO.Path]::Combine($current, $component)
            if ($missing) { $current = $candidate; continue }
            $info = [System.IO.FileInfo]::new($candidate)
            $target = $info.LinkTarget
            if ($target) {
                $linkCount++
                if ($linkCount -gt $MaxLinks) {
                    return [pscustomobject]@{ Resolved = $false; Path = $null; Reason = 'link-loop'; LinkCount = $linkCount }
                }
                $rest = @($queue)
                $queue.Clear()
                if ([System.IO.Path]::IsPathRooted($target)) {
                    $current = [System.IO.Path]::GetPathRoot($target)
                    $target = $target.Substring($current.Length)
                }
                foreach ($part in $target.Split($separators)) { [void]$queue.Add($part) }
                foreach ($part in $rest) { [void]$queue.Add($part) }
                continue
            }
            if ([System.IO.Directory]::Exists($candidate) -or [System.IO.File]::Exists($candidate)) {
                $current = $candidate
            } else {
                $missing = $true
                $current = $candidate
            }
        }
        $resolvedPath = $current
        if ($resolvedPath.Length -gt $root.Length) { $resolvedPath = $resolvedPath.TrimEnd($separators) }
        return [pscustomobject]@{ Resolved = $true; Path = $resolvedPath; Reason = 'ok'; LinkCount = $linkCount }
    } catch {
        Write-Verbose "Resolve-YurunaCanonicalPath: '$Path' could not be resolved: $($_.Exception.Message)"
        return [pscustomobject]@{ Resolved = $false; Path = $null; Reason = 'error'; LinkCount = $linkCount }
    }
}

function Test-YurunaPathWithin {
<#
.SYNOPSIS
    $true when Path equals Container or lies under it, compared the way the
    platform's default file system compares names.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Container,
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    $comparison = if ($Platform -eq 'linux') { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $p = $Path.TrimEnd($separators)
    $c = $Container.TrimEnd($separators)
    if ([string]::IsNullOrEmpty($c)) { return $true }
    if ([string]::Equals($p, $c, $comparison)) { return $true }
    foreach ($sep in $separators) {
        if ($p.StartsWith($c + $sep, $comparison)) { return $true }
    }
    return $false
}

function Get-YurunaPathDriveInfo {
<#
.SYNOPSIS
    The mount that holds a path, with its drive type and file-system name.
.DESCRIPTION
    Lock exclusion and record durability are properties of the file system
    that holds the file, and a network file system gives neither the
    exclusion nor the durability a local one does. Only the names of the
    mounts are enumerated; the type and format are then read for the single
    mount with the longest prefix of the path, so a hung, unrelated network
    mount elsewhere on the host is never queried.
.PARAMETER Path
    Any path; it is canonicalized first so a link into another mount is
    attributed to the mount it really lives on.
.OUTPUTS
    [pscustomobject] @{ Resolved; MountPoint; DriveType; File system; Reason ok|no-mount|error }
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path)
    $record = [ordered]@{ Resolved = $false; MountPoint = $null; DriveType = $null; FileSystem = $null; Reason = 'error' }
    try {
        $canonical = Resolve-YurunaCanonicalPath -Path $Path
        if (-not $canonical.Resolved) { return [pscustomobject]$record }
        $platform = Get-YurunaOSName
        $best = $null
        foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
            $name = [string]$drive.Name
            if (-not (Test-YurunaPathWithin -Path $canonical.Path -Container $name -Platform $platform)) { continue }
            if ($null -eq $best -or $name.TrimEnd('/', '\').Length -gt ([string]$best.Name).TrimEnd('/', '\').Length) { $best = $drive }
        }
        if ($null -eq $best) { $record.Reason = 'no-mount'; return [pscustomobject]$record }
        $record.MountPoint = [string]$best.Name
        $record.DriveType  = [string]$best.DriveType
        try { $record.FileSystem = [string]$best.DriveFormat } catch { $record.FileSystem = $null }
        $record.Resolved = $true
        $record.Reason   = 'ok'
    } catch {
        Write-Verbose "Get-YurunaPathDriveInfo: '$Path': $($_.Exception.Message)"
    }
    return [pscustomobject]$record
}

function Get-YurunaUnixPathStat {
<#
.SYNOPSIS
    Owner, group, mode and identity of a Unix path from PowerShell's own
    stat surface, or $null when it cannot be read.
.DESCRIPTION
    The file-system provider's UnixStat gives the owning uid and gid without
    a `stat` process, and without GNU (-c) versus BSD (-f) flag differences.
    It is read through Get-Item -Force (Get-Item hides dotfiles otherwise;
    raw DirectoryInfo carries no UnixStat) with a short retry, because the
    provider can briefly miss a path this process just created.
.OUTPUTS
    [pscustomobject] @{ UserId; GroupId; Inode; DeviceId } or $null
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        try {
            $item = Get-Item -Force -LiteralPath $Path -ErrorAction Stop
            $stat = $item.UnixStat
            if ($null -ne $stat) {
                return [pscustomobject]@{
                    UserId = [long]$stat.UserId; GroupId = [long]$stat.GroupId
                    Inode = [string]$stat.Inode; DeviceId = [string]$stat.DeviceId
                }
            }
        } catch { $null = $_ }
        Start-Sleep -Milliseconds 20
    }
    return $null
}

function Get-YurunaPathOwnerID {
<#
.SYNOPSIS
    The owner of a path: the numeric uid on Unix, the owner SID on Windows.
.DESCRIPTION
    Read in-process first (UnixStat on Unix, the ACL owner on Windows). On
    Unix a bounded `stat` is the fallback, with the flag spelling of the
    platform's stat: BSD stat rejects GNU's `-c`, and an owner check that
    silently skips itself when that call fails passes a directory it never
    examined. When neither source answers the result is unresolved; callers
    refuse rather than treat an unknown owner as a match.
.PARAMETER Path
    The file or directory to examine. A symbolic link is examined itself,
    not its target.
.PARAMETER TimeoutSeconds
    Cap for the fallback `stat` process.
.PARAMETER Platform
    linux, macos or windows; defaults to the current OS. A test passes it to
    exercise the other platform's fallback flags.
.OUTPUTS
    [pscustomobject] @{ Resolved; OwnerId [string]; Reason ok|not-found|lookup-failed }
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [ValidateRange(1, 60)][int]$TimeoutSeconds = 5,
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    $present = [System.IO.Directory]::Exists($Path) -or [System.IO.File]::Exists($Path) -or
        [bool]([System.IO.FileInfo]::new($Path).LinkTarget)
    if (-not $present) { return [pscustomobject]@{ Resolved = $false; OwnerId = $null; Reason = 'not-found' } }

    if ($Platform -eq 'windows') {
        try {
            $sid = (Get-Acl -LiteralPath $Path -ErrorAction Stop).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            if ($sid) { return [pscustomobject]@{ Resolved = $true; OwnerId = [string]$sid; Reason = 'ok' } }
        } catch {
            Write-Verbose "Get-YurunaPathOwnerID: ACL owner of '$Path' unreadable: $($_.Exception.Message)"
        }
        return [pscustomobject]@{ Resolved = $false; OwnerId = $null; Reason = 'lookup-failed' }
    }

    $stat = Get-YurunaUnixPathStat -Path $Path
    if ($null -ne $stat) {
        return [pscustomobject]@{ Resolved = $true; OwnerId = [string]$stat.UserId; Reason = 'ok' }
    }
    $format = if ($Platform -eq 'macos') { '-f' } else { '-c' }
    $native = Invoke-BoundedNativeCommand -FilePath 'stat' -ArgumentList @($format, '%u', $Path) -TimeoutSeconds $TimeoutSeconds
    if ((Test-BoundedNativeResultComplete -Result $native) -and $native.ExitCode -eq 0) {
        $text = ([string]$native.StdOut).Trim()
        if ($text -match '^\d+$') {
            return [pscustomobject]@{ Resolved = $true; OwnerId = $text; Reason = 'ok' }
        }
    }
    return [pscustomobject]@{ Resolved = $false; OwnerId = $null; Reason = 'lookup-failed' }
}

function Get-YurunaCurrentOwnerID {
<#
.SYNOPSIS
    The identity this process runs as, in the same form Get-YurunaPathOwnerID
    reports owners: the effective uid on Unix, the user SID on Windows.
.DESCRIPTION
    On Unix one bounded `id` call (run with LC_ALL=C, since GNU id translates
    its field labels) gives the effective uid, the primary gid and both
    names. Its leading uid= and gid= fields are the REAL ids; when the
    effective ids differ (a setuid or setgid launch) it adds euid= and egid=
    fields, and those win, because file ownership and access checks use the
    effective ids. The answer is cached for the life of the process once it
    succeeds, since a process cannot change its own identity here. A failed
    lookup is never cached and never guessed: callers refuse on Resolved
    $false.
.PARAMETER TimeoutSeconds
    Cap for the `id` process. The first native process a pwsh session
    launches can take seconds on a loaded host, and a lookup that gives up
    leaves every caller without a private root, so the cap is the bounded
    call's own default for a merely busy host.
.OUTPUTS
    [pscustomobject] @{ Resolved; OwnerId [string]; UserName; IsRoot; Elevated;
    PrimaryGroupId; PrimaryGroupName; Reason ok|lookup-failed }
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([ValidateRange(1, 60)][int]$TimeoutSeconds = 15)
    if ($script:YurunaCurrentOwnerCache) { return $script:YurunaCurrentOwnerCache }
    $record = [ordered]@{
        Resolved = $false; OwnerId = $null; UserName = $null; IsRoot = $false; Elevated = $false
        PrimaryGroupId = $null; PrimaryGroupName = $null; Reason = 'lookup-failed'
    }
    if ($IsWindows) {
        try {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $record.OwnerId  = [string]$identity.User.Value
            $record.UserName = [string]$identity.Name
            $record.IsRoot   = ($record.OwnerId -eq 'S-1-5-18')
            $record.Elevated = [bool](Test-AdministratorAccess)
            $record.Resolved = $true
            $record.Reason   = 'ok'
        } catch {
            Write-Verbose "Get-YurunaCurrentOwnerID: Windows identity unreadable: $($_.Exception.Message)"
        }
    } else {
        $native = Invoke-BoundedNativeCommand -FilePath 'id' -TimeoutSeconds $TimeoutSeconds -Environment @{ LC_ALL = 'C' }
        $text = [string]$native.StdOut
        if ((Test-BoundedNativeResultComplete -Result $native) -and $native.ExitCode -eq 0 -and
            $text -match '^uid=(\d+)(?:\(([^)]*)\))?\s+gid=(\d+)(?:\(([^)]*)\))?') {
            $userID    = [string]$Matches[1]
            $userName  = [string]$Matches[2]
            $groupID   = [string]$Matches[3]
            $groupName = [string]$Matches[4]
            if ($text -match '(?:^|\s)euid=(\d+)(?:\(([^)]*)\))?') {
                $userID   = [string]$Matches[1]
                $userName = [string]$Matches[2]
            }
            if ($text -match '(?:^|\s)egid=(\d+)(?:\(([^)]*)\))?') {
                $groupID   = [string]$Matches[1]
                $groupName = [string]$Matches[2]
            }
            $record.OwnerId          = $userID
            $record.UserName         = if ($userName) { $userName } else { [Environment]::UserName }
            $record.PrimaryGroupId   = $groupID
            $record.PrimaryGroupName = if ($groupName) { $groupName } else { $null }
            $record.IsRoot           = ($record.OwnerId -eq '0')
            $record.Elevated         = $record.IsRoot
            $record.Resolved         = $true
            $record.Reason           = 'ok'
        }
    }
    $output = [pscustomobject]$record
    if ($output.Resolved) { $script:YurunaCurrentOwnerCache = $output }
    return $output
}

function Get-YurunaPasswdHome {
<#
.SYNOPSIS
    The home directory the account database records for the current user,
    or $null when it cannot be looked up.
.DESCRIPTION
    $HOME is an inherited environment variable: `sudo` without -H, a service
    manager or an operator's shell can each hand a process a HOME that is not
    the account's. Two processes of one account with different HOME values
    would resolve two different private roots and two lock namespaces for
    one hypervisor. Linux reads `getent passwd <uid>`, macOS reads the
    directory service's NFSHomeDirectory, both bounded; Windows reads the
    profile folder the OS reports.
.OUTPUTS
    [string] or $null
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform,
        [ValidateRange(1, 60)][int]$TimeoutSeconds = 15
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    if ($Platform -eq 'windows') {
        $profileDir = [Environment]::GetFolderPath('UserProfile')
        if ([string]::IsNullOrWhiteSpace($profileDir)) { return $null }
        return $profileDir
    }
    $owner = Get-YurunaCurrentOwnerID -TimeoutSeconds $TimeoutSeconds
    if (-not $owner.Resolved) { return $null }
    if ($Platform -eq 'macos') {
        if (-not $owner.UserName) { return $null }
        $native = Invoke-BoundedNativeCommand -FilePath 'dscl' -TimeoutSeconds $TimeoutSeconds `
            -ArgumentList @('.', '-read', "/Users/$($owner.UserName)", 'NFSHomeDirectory')
        if ((Test-BoundedNativeResultComplete -Result $native) -and $native.ExitCode -eq 0 -and
            ([string]$native.StdOut) -match '(?m)^NFSHomeDirectory:\s*(\S.*?)\s*$') {
            return [string]$Matches[1]
        }
        return $null
    }
    $native = Invoke-BoundedNativeCommand -FilePath 'getent' -ArgumentList @('passwd', $owner.OwnerId) -TimeoutSeconds $TimeoutSeconds
    if ((Test-BoundedNativeResultComplete -Result $native) -and $native.ExitCode -eq 0) {
        $fields = ([string]$native.StdOut).Trim() -split ':'
        if ($fields.Count -ge 7 -and $fields[5]) { return [string]$fields[5] }
    }
    return $null
}

function Test-YurunaPrivateOwnerMatch {
<#
.SYNOPSIS
    Whether a private-state directory's owner is the current identity.
.DESCRIPTION
    One rule for the root and every subdirectory under it, so the two checks
    cannot drift apart. On Windows a directory an elevated process creates is
    owned by the Administrators group (S-1-5-32-544) rather than by the user,
    so that owner is accepted exactly when the current process is elevated.
    An unknown owner or identity never matches.
.PARAMETER OwnerID
    Get-YurunaPathOwnerID's OwnerId for the directory.
.PARAMETER CurrentOwner
    The Get-YurunaCurrentOwnerID record.
.PARAMETER Platform
    linux, macos or windows.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][AllowEmptyString()][string]$OwnerID,
        [Parameter(Mandatory)][psobject]$CurrentOwner,
        [Parameter(Mandatory)][ValidateSet('linux', 'macos', 'windows')][string]$Platform
    )
    if ([string]::IsNullOrEmpty($OwnerID) -or -not $CurrentOwner.Resolved -or [string]::IsNullOrEmpty([string]$CurrentOwner.OwnerId)) {
        return $false
    }
    if ([string]::Equals($OwnerID, [string]$CurrentOwner.OwnerId, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return ($Platform -eq 'windows' -and
        [string]::Equals($OwnerID, 'S-1-5-32-544', [StringComparison]::OrdinalIgnoreCase) -and
        [bool]$CurrentOwner.Elevated)
}

function Test-YurunaUserPrivateGroup {
<#
.SYNOPSIS
    Whether a group is this user's private group: the account's primary group,
    carrying the user's own name, with no other listed member.
.DESCRIPTION
    A group-writable .yuruna is safe only when nobody else is in the group;
    another member could otherwise swap host-repair for a directory of
    their own between check and use. The name convention alone does not
    prove that, so the group is read with a bounded `getent group <gid>`: its
    name must equal the user name and its member list must be empty or name
    only this user. A lookup that does not answer completely is a refusal.

    sg and newgrp change the process's effective primary group without
    changing the account's private group. When those ids differ, the passwd
    entry must still identify this user and name the directory's group as
    the account's primary group; a different process group alone is not a
    reason to reject an otherwise private directory.

    Accounts whose primary group is this gid are not enumerated: listing
    every account is unbounded on a host backed by a directory service, and
    the name convention stands in for that part. Linux is the only platform
    read this way; elsewhere the answer is $false, so a group-writable
    `.yuruna` there is refused.
.PARAMETER GroupID
    The numeric group id that owns the directory.
.PARAMETER CurrentOwner
    The Get-YurunaCurrentOwnerID record.
.PARAMETER Platform
    linux, macos or windows; defaults to the current OS.
.PARAMETER TimeoutSeconds
    Cap for the `getent` process.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$GroupID,
        [Parameter(Mandatory)][psobject]$CurrentOwner,
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform,
        [ValidateRange(1, 60)][int]$TimeoutSeconds = 5
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    if ($Platform -ne 'linux') { return $false }
    $userName = [string]$CurrentOwner.UserName
    if (-not $CurrentOwner.Resolved -or [string]::IsNullOrEmpty($userName) -or $GroupID -notmatch '^\d+$') {
        return $false
    }
    if ([string]::Equals([string]$CurrentOwner.PrimaryGroupId, $GroupID, [StringComparison]::Ordinal)) {
        if (-not [string]::Equals([string]$CurrentOwner.PrimaryGroupName, $userName, [StringComparison]::Ordinal)) { return $false }
    } else {
        $userID = [string]$CurrentOwner.OwnerId
        if ($userID -notmatch '^\d+$') { return $false }
        $account = Invoke-BoundedNativeCommand -FilePath 'getent' -ArgumentList @('passwd', $userID) -TimeoutSeconds $TimeoutSeconds
        if (-not (Test-BoundedNativeResultComplete -Result $account) -or $account.ExitCode -ne 0) { return $false }
        $accountLines = @(([string]$account.StdOut) -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($accountLines.Count -ne 1) { return $false }
        $accountFields = $accountLines[0] -split ':'
        if ($accountFields.Count -ne 7 -or
            -not [string]::Equals($accountFields[0], $userName, [StringComparison]::Ordinal) -or
            -not [string]::Equals($accountFields[2], $userID, [StringComparison]::Ordinal) -or
            -not [string]::Equals($accountFields[3], $GroupID, [StringComparison]::Ordinal)) {
            return $false
        }
    }
    $native = Invoke-BoundedNativeCommand -FilePath 'getent' -ArgumentList @('group', $GroupID) -TimeoutSeconds $TimeoutSeconds
    if (-not (Test-BoundedNativeResultComplete -Result $native) -or $native.ExitCode -ne 0) { return $false }
    $lines = @(([string]$native.StdOut) -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -ne 1) { return $false }
    $fields = $lines[0].Trim() -split ':', 4
    if ($fields.Count -lt 3) { return $false }
    if (-not [string]::Equals($fields[0], $userName, [StringComparison]::Ordinal) -or
        -not [string]::Equals($fields[2], $GroupID, [StringComparison]::Ordinal)) {
        return $false
    }
    $members = if ($fields.Count -ge 4) { @($fields[3] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { @() }
    foreach ($member in $members) {
        if (-not [string]::Equals($member, $userName, [StringComparison]::Ordinal)) { return $false }
    }
    return $true
}

function Test-YurunaCallerWhatIf {
<#
.SYNOPSIS
    Whether a preview is in force for the advanced function that passed its
    own $PSCmdlet.
.DESCRIPTION
    A function in this module resolves $WhatIfPreference through this
    module's scopes and the global one only. A -WhatIf given to an advanced
    function in another module sets the variable in that module's session
    state, so a call from there into this module would read $false and
    create what the preview promised to leave alone. The calling
    function's $PSCmdlet.SessionState is its caller's session state, so the
    variable is read there as well.
.PARAMETER Cmdlet
    The calling advanced function's $PSCmdlet.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([System.Management.Automation.PSCmdlet]$Cmdlet)
    if ($WhatIfPreference) { return $true }
    if ($null -eq $Cmdlet) { return $false }
    try {
        return [bool]$Cmdlet.SessionState.PSVariable.GetValue('WhatIfPreference')
    } catch {
        Write-Verbose "Test-YurunaCallerWhatIf: caller preference unreadable: $($_.Exception.Message)"
        return $false
    }
}

function Confirm-YurunaPrivateDirectory {
    <# .SYNOPSIS
    Creates and verifies a plain owned directory, optionally securing owner-only access.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Private protocol helper; caller passes its resolved create/preview policy.')]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Platform,
        [Parameter(Mandatory)]$CurrentOwner, [bool]$CreateAllowed, [bool]$SecurePermissions = $true)
    $result = [ordered]@{ Resolved = $false; Reason = 'resolve-failed'; IoKind = $null }
    $ownerOnly = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
    if ([IO.FileInfo]::new($Path).LinkTarget) { $result.Reason = 'reparse-point'; return [pscustomobject]$result }
    if (-not [IO.Directory]::Exists($Path)) {
        if ([IO.File]::Exists($Path)) { return [pscustomobject]$result }
        if (-not $CreateAllowed) { $result.Reason = 'absent'; return [pscustomobject]$result }
        try {
            if ($Platform -eq 'windows') { $null = [IO.Directory]::CreateDirectory($Path) }
            else {
                # Set Unix owner-only permissions in the create call, with no
                # interval in which group or other users can enter.
                $null = [IO.Directory]::CreateDirectory($Path, $ownerOnly)
            }
        } catch { $result.Reason = 'create-failed'; $result.IoKind = Get-YurunaIOFailureKind $_.Exception; return [pscustomobject]$result }
    }
    # A new DirectoryInfo sees provider state afresh. A short visibility lag
    # after creation can make an immediate Exists check say false.
    $info = $null
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $candidate = [IO.DirectoryInfo]::new($Path)
        if ($candidate.Exists) { $info = $candidate; break }
        Start-Sleep -Milliseconds 20
    }
    if (-not $info) { return [pscustomobject]$result }
    if ($info.LinkTarget -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $result.Reason = 'reparse-point'; return [pscustomobject]$result }
    $owner = Get-YurunaPathOwnerID -Path $Path -Platform $Platform
    if (-not $CurrentOwner.Resolved -or -not $owner.Resolved) { $result.Reason = 'owner-unverified'; return [pscustomobject]$result }
    if (-not (Test-YurunaPrivateOwnerMatch -OwnerID $owner.OwnerId -CurrentOwner $CurrentOwner -Platform $Platform)) { $result.Reason = 'owner-mismatch'; return [pscustomobject]$result }
    if ($SecurePermissions) {
        try {
            if ($Platform -eq 'windows') {
                $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
                $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
                $isPrivate = {
                    param($Value)
                    $foreign = @($Value.Access | Where-Object {
                        $sid = $null
                        try { $sid = $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { $sid = $null }
                        $sid -ne $identity.Value
                    })
                    return ($Value.AreAccessRulesProtected -and $foreign.Count -eq 0)
                }
                if (-not (& $isPrivate $acl)) {
                    if (-not $CreateAllowed) { $result.Reason = 'permission-loose'; return [pscustomobject]$result }
                    $acl.SetAccessRuleProtection($true, $false)
                    foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRule($rule) }
                    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
                    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
                    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
                }
                if (-not (& $isPrivate $acl)) { $result.Reason = 'permission-failed'; return [pscustomobject]$result }
            } else {
                $mode = [IO.File]::GetUnixFileMode($Path)
                if ($mode -ne $ownerOnly) {
                    if (-not $CreateAllowed) { $result.Reason = 'permission-loose'; return [pscustomobject]$result }
                    [IO.File]::SetUnixFileMode($Path, $ownerOnly)
                    $mode = [IO.File]::GetUnixFileMode($Path)
                }
                if ($mode -ne $ownerOnly) { $result.Reason = 'permission-failed'; return [pscustomobject]$result }
            }
        } catch { $result.Reason = 'permission-failed'; $result.IoKind = Get-YurunaIOFailureKind $_.Exception; return [pscustomobject]$result }
    }
    $result.Resolved = $true; $result.Reason = 'ok'
    return [pscustomobject]$result
}

function Move-YurunaLegacyPrivateStateRoot {
<#
.SYNOPSIS
    Move the private state root from its earlier leaf, host-refresh, to
    host-repair, re-keying the records whose names and kinds changed with it.
.DESCRIPTION
    Get-YurunaPrivateStateRoot calls this before it creates host-repair, after
    `.yuruna` and the target location passed every check. Nothing happens when
    no legacy root exists.

    A legacy root beside a host-repair root is a conflict: nothing is merged,
    moved or created, and both paths are reported. Without create rights
    (-NoCreate or a preview) a legacy root is left in place and reported as
    pending, so a read-only caller never mistakes it for an absent root.

    The legacy root moves only when it is a plain directory this user owns,
    no entry under it is a link or owned by anyone else (ownership is never
    changed), and no lock under it is held: every *.lock under it, searched
    recursively, is opened exclusively without waiting. On Unix those handles
    stay open across the rename, because an advisory lock follows the inode.
    On Windows they are released before the renames, because an open handle
    inside a directory makes the move fail, and a failed move is reported as
    pending with the legacy root left in place.

    Before the directory moves, each record whose name or kind changed is
    written under its new name inside the legacy root:
      * host-refresh.journal (kind host-refresh.request-journal) becomes
        host-operation.journal (kind host-operation.request-journal), a fresh
        critical record read back before it counts; request, reservation and
        tombstone rows of kind host-refresh become host-repair, and nothing
        else in the payload changes;
      * host-refresh.auto-budget.record becomes host-repair.auto-budget.record,
        with kind host-repair-auto-budget in its header and payload;
      * host-refresh.auto-streak.json becomes host-repair.auto-streak.json,
        with kind host-repair-auto-streak, through a temporary file.
    A record that does not read as valid is copied byte for byte under its new
    name, so its reader finds it exactly as unreadable as before and keeps
    holding the work it guards. The old files stay authoritative until the
    directory has moved: a retry first discards new-name copies an earlier
    attempt left, then writes them again. host-refresh.lock and
    host-refresh.admission.lock are renamed to host-operation.lock and
    host-operation.admission.lock; everything else moves unchanged.

    Every moved item is reported as `previous -> new`.
.PARAMETER StateDirectory
    The checked .yuruna directory.
.PARAMETER Root
    The host-repair root that does not exist yet.
.PARAMETER Platform
    linux, macos or windows.
.PARAMETER CurrentOwner
    The Get-YurunaCurrentOwnerID record.
.PARAMETER CreateAllowed
    The resolver's create policy; $false leaves the legacy root in place.
.OUTPUTS
    [pscustomobject] @{ Status none|moved|refused; Reason; IoKind }. Reason
    is the resolver Reason when Status is refused: migration-pending,
    migration-conflict, or the check that failed on the legacy root.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Private protocol helper; caller passes its resolved create/preview policy.')]
    param(
        [Parameter(Mandatory)][string]$StateDirectory,
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Platform,
        [Parameter(Mandatory)]$CurrentOwner,
        [bool]$CreateAllowed
    )
    $result = [ordered]@{ Status = 'none'; Reason = $null; IoKind = $null }
    $legacy = Join-Path $StateDirectory 'host-refresh'
    $legacyLinked = [bool]([IO.FileInfo]::new($legacy).LinkTarget)
    if (-not $legacyLinked -and -not [IO.Directory]::Exists($legacy)) { return [pscustomobject]$result }
    $refuse = {
        param([string]$Reason, [string]$IoKind)
        $result.Status = 'refused'; $result.Reason = $Reason; $result.IoKind = $IoKind
        [pscustomobject]$result
    }
    if ([IO.Directory]::Exists($Root) -or [IO.File]::Exists($Root) -or [IO.FileInfo]::new($Root).LinkTarget) {
        $conflict = Format-YurunaOperatorMessage -Key 'automation.private_state_migration_conflict' -Arguments @{ legacy = $legacy; current = $Root }
        if ($CreateAllowed) { Write-Warning $conflict } else { Write-Verbose $conflict }
        return (& $refuse 'migration-conflict' $null)
    }
    if ($legacyLinked) { return (& $refuse 'reparse-point' $null) }
    if (-not $CreateAllowed) { return (& $refuse 'migration-pending' $null) }
    $checked = Confirm-YurunaPrivateDirectory -Path $legacy -Platform $Platform -CurrentOwner $CurrentOwner -CreateAllowed $true
    if (-not $checked.Resolved) { return (& $refuse $checked.Reason $checked.IoKind) }

    # Walk the tree without following links, so neither the owner scan nor
    # the lock probe can reach outside the legacy root.
    $lockFiles = [System.Collections.Generic.List[string]]::new()
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($legacy)
    try {
        while ($pending.Count -gt 0) {
            foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())) {
                if ([IO.FileInfo]::new($entry).LinkTarget) { return (& $refuse 'reparse-point' $null) }
                $owner = Get-YurunaPathOwnerID -Path $entry -Platform $Platform
                if (-not $owner.Resolved) { return (& $refuse 'owner-unverified' $null) }
                if (-not (Test-YurunaPrivateOwnerMatch -OwnerID $owner.OwnerId -CurrentOwner $CurrentOwner -Platform $Platform)) {
                    return (& $refuse 'owner-mismatch' $null)
                }
                if ([IO.Directory]::Exists($entry)) { $pending.Push($entry) }
                elseif ($entry.EndsWith('.lock', [StringComparison]::Ordinal)) { $lockFiles.Add($entry) }
            }
        }
    } catch {
        return (& $refuse 'migration-pending' (Get-YurunaIOFailureKind -Exception $_.Exception))
    }

    $handles = [System.Collections.Generic.List[IO.FileStream]]::new()
    $release = {
        foreach ($handle in $handles) {
            try { $handle.Dispose() } catch { Write-Verbose "Move-YurunaLegacyPrivateStateRoot: releasing '$($handle.Name)' failed: $($_.Exception.Message)" }
        }
        $handles.Clear()
    }
    $moved = [System.Collections.Generic.List[object]]::new()
    $retired = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($lockFile in $lockFiles) {
            try {
                $handles.Add([IO.FileStream]::new($lockFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None))
            } catch {
                Write-Verbose "Move-YurunaLegacyPrivateStateRoot: '$lockFile' is in use: $($_.Exception.Message)"
                # Only a creating resolve reaches the lock probe, so the
                # operator always sees which process to stop.
                Write-Warning (Format-YurunaOperatorMessage -Key 'automation.private_state_migration_lock_held' -Arguments @{ legacy = $legacy; lockFile = $lockFile })
                return (& $refuse 'migration-pending' (Get-YurunaIOFailureKind -Exception $_.Exception))
            }
        }

        $recordCommands = $null
        $jsonOption = @{}
        if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOption.DateKind = 'String' }
        $removeFile = { param([string]$Path) if ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) } }
        $renameKinds = {
            param($Payload, [string[]]$Collections, [string]$OldKind, [string]$NewKind)
            foreach ($name in $Collections) {
                foreach ($row in @($Payload[$name])) {
                    if ($row -is [System.Collections.IDictionary] -and [string]$row['kind'] -ceq $OldKind) { $row['kind'] = $NewKind }
                }
            }
            if ([string]$Payload['kind'] -ceq $OldKind) { $Payload['kind'] = $NewKind }
        }
        $records = @(
            @{ Old = 'host-refresh.journal'; New = 'host-operation.journal'; OldKind = 'host-refresh.request-journal'
                NewKind = 'host-operation.request-journal'; MaxBytes = 4194304; Collections = @('requests', 'reservations', 'tombstones')
                RowOld = 'host-refresh'; RowNew = 'host-repair' }
            @{ Old = 'host-refresh.auto-budget.record'; New = 'host-repair.auto-budget.record'; OldKind = 'host-refresh-auto-budget'
                NewKind = 'host-repair-auto-budget'; MaxBytes = 1048576; Collections = @()
                RowOld = 'host-refresh-auto-budget'; RowNew = 'host-repair-auto-budget' }
        )
        foreach ($spec in $records) {
            $oldPath = Join-Path $legacy $spec.Old
            $newPath = Join-Path $legacy $spec.New
            if (-not ([IO.File]::Exists($oldPath) -or [IO.File]::Exists("$oldPath.prev"))) { continue }
            & $removeFile $newPath
            & $removeFile "$newPath.prev"
            if ($null -eq $recordCommands) {
                if (-not (Get-Command -Name Write-YurunaCriticalRecord -CommandType Function -ErrorAction Ignore)) {
                    Import-Module ([IO.Path]::Combine((Split-Path -Parent (Split-Path -Parent $PSScriptRoot)), 'framework', 'runner', 'modules', 'Test.CriticalRecord.psm1')) -DisableNameChecking -ErrorAction Stop
                }
                $recordCommands = $true
            }
            $read = Read-YurunaCriticalRecord -Path $oldPath -Kind $spec.OldKind -MaxBytes $spec.MaxBytes
            if ($read.Status -in @('io-error', 'io-timeout')) { return (& $refuse 'migration-pending' $read.Status) }
            if ($read.Status -eq 'ok') {
                $payload = $read.Payload
                & $renameKinds $payload $spec.Collections $spec.RowOld $spec.RowNew
                $write = Write-YurunaCriticalRecord -Path $newPath -Kind $spec.NewKind -Payload $payload -ExpectedGeneration 0 -MaxBytes $spec.MaxBytes -Confirm:$false
                $check = if ($write.Committed) { Read-YurunaCriticalRecord -Path $newPath -Kind $spec.NewKind -MaxBytes $spec.MaxBytes } else { $null }
                if (-not $check -or $check.Status -ne 'ok' -or $check.Degraded) {
                    Write-Verbose "Move-YurunaLegacyPrivateStateRoot: '$newPath' was not written ($($write.Reason))."
                    return (& $refuse 'migration-pending' $write.IoKind)
                }
            } else {
                foreach ($suffix in @('', '.prev')) {
                    if ([IO.File]::Exists("$oldPath$suffix")) { [IO.File]::Copy("$oldPath$suffix", "$newPath$suffix") }
                }
            }
            foreach ($suffix in @('', '.prev')) {
                if ([IO.File]::Exists("$oldPath$suffix")) {
                    $retired.Add("$($spec.Old)$suffix")
                    $moved.Add(@("$oldPath$suffix", (Join-Path $Root "$($spec.New)$suffix")))
                }
            }
        }

        $streakOld = Join-Path $legacy 'host-refresh.auto-streak.json'
        $streakNew = Join-Path $legacy 'host-repair.auto-streak.json'
        if ([IO.File]::Exists($streakOld)) {
            & $removeFile $streakNew
            $bytes = [IO.File]::ReadAllBytes($streakOld)
            try {
                $streak = ConvertFrom-Json -InputObject ([Text.UTF8Encoding]::new($false, $true).GetString($bytes)) -AsHashtable -ErrorAction Stop @jsonOption
            } catch { $streak = $null }
            if ($streak -is [System.Collections.IDictionary]) {
                & $renameKinds $streak @() 'host-refresh-auto-streak' 'host-repair-auto-streak'
                $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $streak -Depth 8 -Compress))
            }
            $temp = "$streakNew.$([Guid]::NewGuid().ToString('N')).tmp"
            [IO.File]::WriteAllBytes($temp, $bytes)
            [IO.File]::Move($temp, $streakNew)
            $retired.Add('host-refresh.auto-streak.json')
            $moved.Add(@($streakOld, (Join-Path $Root 'host-repair.auto-streak.json')))
        }

        if ($Platform -eq 'windows') { & $release }
        foreach ($lock in @(@('host-refresh.lock', 'host-operation.lock'), @('host-refresh.admission.lock', 'host-operation.admission.lock'))) {
            $oldLock = Join-Path $legacy $lock[0]
            $newLock = Join-Path $legacy $lock[1]
            if ([IO.File]::Exists($oldLock) -and -not [IO.File]::Exists($newLock)) {
                [IO.File]::Move($oldLock, $newLock)
                $moved.Add(@($oldLock, (Join-Path $Root $lock[1])))
            }
        }
        [IO.Directory]::Move($legacy, $Root)
    } catch {
        Write-Verbose "Move-YurunaLegacyPrivateStateRoot: '$legacy' was not moved: $($_.Exception.Message)"
        return (& $refuse 'migration-pending' (Get-YurunaIOFailureKind -Exception $_.Exception))
    } finally {
        & $release
    }

    Write-Warning (Format-YurunaOperatorMessage -Key 'automation.private_state_moved' -Arguments @{ previous = $legacy; current = $Root })
    foreach ($item in $moved) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'automation.private_state_moved' -Arguments @{ previous = $item[0]; current = $item[1] })
    }
    # The old names are no longer read by anything once the directory has moved.
    foreach ($leaf in $retired) {
        try { & $removeFile (Join-Path $Root $leaf) } catch { Write-Verbose "Move-YurunaLegacyPrivateStateRoot: '$leaf' was not removed: $($_.Exception.Message)" }
    }
    $result.Status = 'moved'
    return [pscustomobject]$result
}

function Get-YurunaPrivateStateRoot {
<#
.SYNOPSIS
    Resolve, and on first use create and secure, the private per-host-owner
    application-data root at $HOME/.yuruna/host-repair, beside the existing
    cross-host per-user state Get-HostProxyBackupPath already keeps at
    $HOME/.yuruna.
.DESCRIPTION
    Everything the host-repair protocol treats as authoritative -- the
    lifetime single-flight lock, the request journal, the recovery snapshot
    -- has to live outside every HTTP-served root. The host service can supply
    files from the repository and some directories in data/. Keep the
    private files outside these directories, regardless of the file names. A single owning runtime is registered under
    this root by the host operation journal; this function only resolves and
    secures the directory.

    Every check fails closed. The root is refused, rather than degraded to an
    OS-temp fallback or a weaker location, when:
      * HOME is unset (no-home), or -VerifyHome finds it differs from the
        account's home (home-mismatch): two HOME values for one account
        would give two lock namespaces for one hypervisor;
      * .yuruna or host-repair is a symbolic link or reparse point
        (reparse-point) -- there is no legitimate reason for this path to be
        an alias, and chasing a link reopens the redirect risk it closes;
      * the canonical root is inside, or contains, a served tree
        (served-tree), or sits on a network file system (network-filesystem),
        where neither the lock's exclusion nor the record's durability holds;
      * the mount that would hold the root cannot be identified
        (resolve-failed): a file system that cannot be named cannot be shown
        to be local -- a Windows home on a UNC share matches no drive letter;
      * either directory's owner is not this user (owner-mismatch), or the
        owner cannot be read at all (owner-unverified) -- an unknown owner is
        a refusal, never a pass;
      * .yuruna is writable by other users (parent-untrusted), who could
        swap host-repair for their own directory between check and use.
        Group write is accepted only on Linux and only for a user-private
        group: this account's primary group, carrying the user's own name, with
        no other member in the account database (a lookup that does not
        answer refuses). The directory is shared with other tools, so it is
        never re-moded;
      * host-repair cannot be locked to owner-only access, 0700 on Unix or
        an ACL granting only the current identity on Windows
        (permission-failed), or, without create rights, is looser than that
        (permission-loose);
      * a directory cannot be created (create-failed) or found again right
        after creation (resolve-failed);
      * the earlier root, $HOME/.yuruna/host-refresh, is still in place
        beside host-repair (migration-conflict), or could not be moved yet
        (migration-pending); see Move-YurunaLegacyPrivateStateRoot.

    With -NoCreate, and whenever $WhatIfPreference is set -- globally, in
    this module, or for the caller, including an advanced function in
    another module that was given -WhatIf -- nothing is created, moved or
    re-moded: a missing root is 'absent', a loose one 'permission-loose', and
    an earlier root not yet moved 'migration-pending', never 'absent'. A
    preview therefore observes without writing.
.PARAMETER NoCreate
    Observe only: create nothing, change no permission.
.PARAMETER VerifyHome
    Compare $HOME with the account database's home directory. A lookup that
    cannot answer leaves HomeVerified 'unverified' without refusing; a caller
    about to do disruptive work refuses on that itself.
.PARAMETER ServedRoot
    Directories an HTTP server exposes (repository, runtime, log). The root
    must be neither inside one nor contain one; aliases are compared by
    their canonical paths.
.PARAMETER HomePath
    Test seam: the home directory to use instead of $HOME.
.OUTPUTS
    [pscustomobject] @{ Resolved; Path; Reason; CanonicalPath; IoKind;
    File system; DriveType; OwnerVerified; HomeVerified }. Trust Path only
    when Resolved is $true; Path keeps the textual $HOME/.yuruna/host-repair
    spelling and CanonicalPath the resolved one. Reason is one of: ok,
    absent, no-home, home-mismatch, create-failed, resolve-failed,
    reparse-point, owner-mismatch, owner-unverified, parent-untrusted,
    permission-failed, permission-loose, network-filesystem, served-tree,
    migration-pending, migration-conflict.
    HomeVerified is verified, mismatch, unverified or not-requested.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [switch]$NoCreate,
        [switch]$VerifyHome,
        [string[]]$ServedRoot,
        [Parameter(DontShow)][string]$HomePath
    )
    $record = [ordered]@{
        Resolved = $false; Path = $null; Reason = $null; CanonicalPath = $null; IoKind = $null
        FileSystem = $null; DriveType = $null; OwnerVerified = $false
        HomeVerified = if ($VerifyHome) { 'unverified' } else { 'not-requested' }
    }
    $platform = Get-YurunaOSName
    $createAllowed = -not ($NoCreate -or (Test-YurunaCallerWhatIf -Cmdlet $PSCmdlet))
    $homeDir = if ($PSBoundParameters.ContainsKey('HomePath')) { $HomePath } else { $HOME }
    if ([string]::IsNullOrWhiteSpace($homeDir)) {
        $record.Reason = 'no-home'
        return [pscustomobject]$record
    }
    $stateDir = Join-Path $homeDir '.yuruna'
    $root     = Join-Path $stateDir 'host-repair'
    $comparison = if ($platform -eq 'linux') { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }

    if ($VerifyHome) {
        $accountHome = Get-YurunaPasswdHome -Platform $platform
        if ($accountHome) {
            $given    = Resolve-YurunaCanonicalPath -Path $homeDir
            $recorded = Resolve-YurunaCanonicalPath -Path $accountHome
            if ($given.Resolved -and $recorded.Resolved) {
                if ([string]::Equals($given.Path, $recorded.Path, $comparison)) {
                    $record.HomeVerified = 'verified'
                } else {
                    $record.HomeVerified = 'mismatch'
                    $record.Reason = 'home-mismatch'
                    return [pscustomobject]$record
                }
            }
        }
    }

    # A link at either component is refused before anything is created
    # inside it, and again after creation below.
    foreach ($component in @($stateDir, $root)) {
        if ([System.IO.FileInfo]::new($component).LinkTarget) {
            $record.Reason = 'reparse-point'
            return [pscustomobject]$record
        }
    }

    # Containment and file-system checks run on the path as it would be
    # created, so a root that would land in a served tree or on a network
    # mount is refused before a directory appears there.
    $canonical = Resolve-YurunaCanonicalPath -Path $root
    if (-not $canonical.Resolved) {
        $record.Reason = 'resolve-failed'
        return [pscustomobject]$record
    }
    $record.CanonicalPath = $canonical.Path
    foreach ($served in @($ServedRoot | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        $servedCanonical = Resolve-YurunaCanonicalPath -Path $served
        $servedPath = if ($servedCanonical.Resolved) { $servedCanonical.Path } else { $served }
        if ((Test-YurunaPathWithin -Path $canonical.Path -Container $servedPath -Platform $platform) -or
            (Test-YurunaPathWithin -Path $servedPath -Container $canonical.Path -Platform $platform)) {
            $record.Reason = 'served-tree'
            return [pscustomobject]$record
        }
    }
    # An unidentified mount is refused like a network one: skipping the check
    # would accept exactly the location it exists to exclude.
    $drive = Get-YurunaPathDriveInfo -Path $canonical.Path
    if (-not $drive.Resolved) {
        Write-Verbose "Get-YurunaPrivateStateRoot: no mount identified for '$($canonical.Path)' ($($drive.Reason))."
        $record.Reason = 'resolve-failed'
        return [pscustomobject]$record
    }
    $record.FileSystem = $drive.FileSystem
    $record.DriveType  = $drive.DriveType
    if ($drive.DriveType -eq 'Network') {
        $record.Reason = 'network-filesystem'
        return [pscustomobject]$record
    }

    $currentOwner = Get-YurunaCurrentOwnerID
    $checked = Confirm-YurunaPrivateDirectory -Path $stateDir -Platform $platform -CurrentOwner $currentOwner -CreateAllowed $createAllowed -SecurePermissions $false
    if (-not $checked.Resolved) {
        $record.Reason = $checked.Reason; $record.IoKind = $checked.IoKind
        return [pscustomobject]$record
    }

    if ($platform -ne 'windows') {
        try {
            $parentMode = [System.IO.File]::GetUnixFileMode($stateDir)
        } catch {
            $record.IoKind = Get-YurunaIOFailureKind -Exception $_.Exception
            $record.Reason = 'parent-untrusted'
            return [pscustomobject]$record
        }
        if ($parentMode -band [System.IO.UnixFileMode]::OtherWrite) {
            $record.Reason = 'parent-untrusted'
            return [pscustomobject]$record
        }
        if ($parentMode -band [System.IO.UnixFileMode]::GroupWrite) {
            $parentStat = Get-YurunaUnixPathStat -Path $stateDir
            $privateGroup = ($null -ne $parentStat) -and
                (Test-YurunaUserPrivateGroup -GroupID ([string]$parentStat.GroupId) -CurrentOwner $currentOwner -Platform $platform)
            if (-not $privateGroup) {
                $record.Reason = 'parent-untrusted'
                return [pscustomobject]$record
            }
        }
    }
    # The legacy root moves only into a trusted parent, and before host-repair
    # is created: a host-repair created first would leave the two roots side
    # by side, which is refused.
    $migration = Move-YurunaLegacyPrivateStateRoot -StateDirectory $stateDir -Root $root -Platform $platform -CurrentOwner $currentOwner -CreateAllowed $createAllowed
    if ($migration.Status -eq 'refused') {
        $record.Reason = $migration.Reason; $record.IoKind = $migration.IoKind
        return [pscustomobject]$record
    }
    $checked = Confirm-YurunaPrivateDirectory -Path $root -Platform $platform -CurrentOwner $currentOwner -CreateAllowed $createAllowed -SecurePermissions $false
    if (-not $checked.Resolved) {
        $record.Reason = $checked.Reason; $record.IoKind = $checked.IoKind
        return [pscustomobject]$record
    }
    $record.OwnerVerified = $true
    $secured = Confirm-YurunaPrivateDirectory -Path $root -Platform $platform -CurrentOwner $currentOwner -CreateAllowed $createAllowed
    if (-not $secured.Resolved) {
        $record.Reason = $secured.Reason; $record.IoKind = $secured.IoKind
        return [pscustomobject]$record
    }

    $record.Resolved = $true
    $record.Path     = $root
    $record.Reason   = 'ok'
    return [pscustomobject]$record
}

function Get-YurunaPrivateStatePath {
<#
.SYNOPSIS
    The path of one file, optionally inside one subdirectory, under the
    private state root, with the same checks the root gets.
.DESCRIPTION
    One helper for every channel, hop and service script, so nothing composes
    its own path under $HOME/.yuruna/host-repair and nothing introduces a
    second application-data location. Names are restricted to a plain
    file-name shape, so no caller value can climb out of the root or name a
    hidden file. The subdirectory is created owner-only (unless -NoCreate or
    an ambient $WhatIfPreference), link- and owner-checked; the leaf file is
    never created, and a leaf that is already a link is refused.
.PARAMETER Name
    File name: a letter or digit, then up to 127 letters, digits, dots,
    underscores or hyphens.
.PARAMETER Subdirectory
    Optional directory name under the root, same shape as Name.
.PARAMETER NoCreate
    Observe only; see Get-YurunaPrivateStateRoot.
.PARAMETER VerifyHome
    See Get-YurunaPrivateStateRoot.
.PARAMETER ServedRoot
    See Get-YurunaPrivateStateRoot.
.PARAMETER HomePath
    Test seam: the home directory to use instead of $HOME.
.OUTPUTS
    [pscustomobject] with the Get-YurunaPrivateStateRoot fields; Path and
    CanonicalPath name the leaf. Reason adds invalid-name.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name,
        [AllowEmptyString()][string]$Subdirectory,
        [switch]$NoCreate,
        [switch]$VerifyHome,
        [string[]]$ServedRoot,
        [Parameter(DontShow)][string]$HomePath
    )
    $namePattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'
    $invalid = ($Name -cnotmatch $namePattern) -or
        ($PSBoundParameters.ContainsKey('Subdirectory') -and $Subdirectory -cnotmatch $namePattern)
    if ($invalid) {
        return [pscustomobject][ordered]@{
            Resolved = $false; Path = $null; Reason = 'invalid-name'; CanonicalPath = $null; IoKind = $null
            FileSystem = $null; DriveType = $null; OwnerVerified = $false
            HomeVerified = if ($VerifyHome) { 'unverified' } else { 'not-requested' }
        }
    }
    $createAllowed = -not ($NoCreate -or (Test-YurunaCallerWhatIf -Cmdlet $PSCmdlet))
    $rootArguments = @{ NoCreate = (-not $createAllowed); VerifyHome = $VerifyHome }
    if ($PSBoundParameters.ContainsKey('ServedRoot')) { $rootArguments.ServedRoot = $ServedRoot }
    if ($PSBoundParameters.ContainsKey('HomePath')) { $rootArguments.HomePath = $HomePath }
    $root = Get-YurunaPrivateStateRoot @rootArguments
    if (-not $root.Resolved) { return $root }

    $record = [ordered]@{}
    foreach ($property in $root.PSObject.Properties) { $record[$property.Name] = $property.Value }
    $platform = Get-YurunaOSName
    $directory = $root.Path
    $canonicalDirectory = $root.CanonicalPath
    $fail = {
        param([string]$Reason)
        $record.Resolved = $false
        $record.Path = $null
        $record.CanonicalPath = $null
        $record.Reason = $Reason
        [pscustomobject]$record
    }

    if ($PSBoundParameters.ContainsKey('Subdirectory')) {
        $directory = Join-Path $root.Path $Subdirectory
        $canonicalDirectory = Join-Path $root.CanonicalPath $Subdirectory
        $checked = Confirm-YurunaPrivateDirectory -Path $directory -Platform $platform -CurrentOwner (Get-YurunaCurrentOwnerID) -CreateAllowed $createAllowed
        if (-not $checked.Resolved) { $record.IoKind = $checked.IoKind; return (& $fail $checked.Reason) }
    }

    $leaf = Join-Path $directory $Name
    if ([System.IO.FileInfo]::new($leaf).LinkTarget) { return (& $fail 'reparse-point') }
    $record.Resolved      = $true
    $record.Path          = $leaf
    $record.CanonicalPath = Join-Path $canonicalDirectory $Name
    $record.Reason        = 'ok'
    return [pscustomobject]$record
}

function Get-YurunaGuestChannelKey {
<#
.SYNOPSIS
    This host's guest-channel key, 64 lowercase hex characters, or '' when there
    is none and -Create was not given.
.DESCRIPTION
    The key lets a guest tell its own host's host service from any other
    responder at an address it was handed: every seed this host renders carries
    it, and /livecheck?nonce= answers with an HMAC under it
    (Get-YurunaGuestChannelProof). Generated once from a CSPRNG and kept in the
    private state root (guest-channel/guest-channel.key, owner-only), so the key
    outlives checkouts and rebuilds; losing it means guests built before must be
    rebuilt before they trust this host again.
.PARAMETER Create
    Generate the key when it does not exist yet.
.PARAMETER HomePath
    Test seam: the home directory, as for Get-YurunaPrivateStatePath.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([switch]$Create, [Parameter(DontShow)][string]$HomePath)
    $stateArguments = @{ Name = 'guest-channel.key'; Subdirectory = 'guest-channel'; NoCreate = (-not $Create) }
    if ($HomePath) { $stateArguments.HomePath = $HomePath }
    $info = Get-YurunaPrivateStatePath @stateArguments
    if (-not $info.Path) { return '' }
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        if (Test-Path -LiteralPath $info.Path -PathType Leaf) {
            $text = ([IO.File]::ReadAllText($info.Path)).Trim()
            if ($text -cmatch '^[0-9a-f]{64}$') { return $text }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.guest_channel_key_unreadable' -Arguments @{ path = "$($info.Path)" })
            return ''
        }
        if (-not $Create -or -not $PSCmdlet.ShouldProcess($info.Path, 'Create the guest-channel key')) { return '' }
        $bytes = [byte[]]::new(32)
        [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
        $key = [Convert]::ToHexString($bytes).ToLowerInvariant()
        $temp = $info.Path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        $options = [IO.FileStreamOptions]::new()
        $options.Mode = [IO.FileMode]::CreateNew
        $options.Access = [IO.FileAccess]::Write
        $options.Share = [IO.FileShare]::None
        if (-not $IsWindows) { $options.UnixCreateMode = [IO.UnixFileMode]'UserRead, UserWrite' }
        try {
            $stream = [IO.FileStream]::new($temp, $options)
            try {
                $payload = [Text.Encoding]::ASCII.GetBytes($key + "`n")
                $stream.Write($payload, 0, $payload.Length)
                $stream.Flush($true)
            } finally { $stream.Dispose() }
            # No overwrite: when two processes create at once, the first key wins
            # and the loser reads it on the next pass.
            try { [IO.File]::Move($temp, $info.Path, $false); return $key } catch [IO.IOException] { Write-Verbose 'guest-channel key created concurrently' }
        } finally {
            if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
        }
    }
    return ''
}

function Get-YurunaGuestChannelProof {
<#
.SYNOPSIS
    The HMAC a host answers with on its guest channel: hex(HMAC-SHA256) under the
    guest-channel key of "yuruna-<scope>/1", the host ID, the guest's nonce and
    any further values, one per line.
.DESCRIPTION
    Bound to an audience (the host ID) and a scope (livecheck, archive-digest,
    test-config), so a proof for one question or one host never answers
    another. The key is used as the ASCII bytes of its hex form, which is what
    `openssl dgst -sha256 -hmac` takes on a guest.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][AllowEmptyString()][string]$HostID,
        [Parameter(Mandatory)][string]$Nonce,
        [string]$Scope = 'livecheck',
        [string[]]$Value = @()
    )
    $message = "yuruna-$Scope/1`n$HostID`n$Nonce" + (($Value | ForEach-Object { "`n$_" }) -join '')
    $hmac = [Security.Cryptography.HMACSHA256]::new([Text.Encoding]::ASCII.GetBytes($Key))
    try { return [Convert]::ToHexString($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($message))).ToLowerInvariant() }
    finally { $hmac.Dispose() }
}

function Get-BoundedNativeOutputLine {
<#
.SYNOPSIS
    Split an Invoke-BoundedNativeCommand result's captured streams into the
    line array a bare `& tool` call returns.
.DESCRIPTION
    Native output arrives from the bounded runner as one string, while code
    that parses tool output expects PowerShell's line-per-element array.
    Converting in one place keeps "what counts as a line" from drifting
    between the callers.

    A timed-out or unlaunched command yields an empty array: there is no
    output to interpret, and inventing an empty string as a line would let a
    caller's first-element read succeed with nothing in it. A drained-short
    or truncated result still yields the lines it has, since returning none
    would turn partial output into "nothing running"; a caller that needs a
    complete answer checks Test-BoundedNativeResultComplete first.
.PARAMETER Result
    The hashtable returned by Invoke-BoundedNativeCommand.
.PARAMETER IncludeError
    Append stderr lines after stdout, for a caller that ran the tool to read
    its complaint rather than its answer.
.OUTPUTS
    [string[]]
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][hashtable]$Result,
        [switch]$IncludeError
    )
    if (-not $Result.Started -or $Result.TimedOut) { return [string[]]@() }
    $text = [string]$Result.StdOut
    if ($IncludeError -and $Result.StdErr) { $text = ($text.TrimEnd("`r", "`n") + "`n" + [string]$Result.StdErr) }
    if ([string]::IsNullOrEmpty($text)) { return [string[]]@() }
    # Only the trailing empty element is dropped, and only when the text ended
    # on a newline. Interior blank lines are real output -- `pmset -g custom`
    # separates its AC and battery blocks with one -- and a filter that removed
    # every empty element would renumber the rows a caller indexes by position.
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($text -split "`r?`n")) { [void]$lines.Add([string]$line) }
    while ($lines.Count -gt 0 -and [string]::IsNullOrEmpty($lines[$lines.Count - 1])) {
        $lines.RemoveAt($lines.Count - 1)
    }
    return [string[]]$lines.ToArray()
}

function Invoke-YurunaTcpProbeSet {
    <#
    .SYNOPSIS
        Parallel TCP connects to a set of endpoints within one bounded wait.
    .DESCRIPTION
        Every connect starts at once and one wait covers them all, so the
        cost of a set is the slowest answer or the cap, never the sum. Every
        socket is disposed before returning; a connect still pending at the
        cap is 'timeout'.
    .OUTPUTS
        [hashtable] Id -> answered|refused|timeout|no-address
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Target,
        [Parameter(Mandatory)][ValidateRange(0, 600000)][int]$TimeoutMs
    )
    $outcome = @{}
    $pending = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($t in @($Target)) {
            $id = [string]$t.Id
            $address = [string]$t.Address
            $port = [int]$t.Port
            if ([string]::IsNullOrWhiteSpace($address) -or $port -le 0 -or $port -gt 65535) { $outcome[$id] = 'no-address'; continue }
            if ($TimeoutMs -le 0) { $outcome[$id] = 'timeout'; continue }
            $client = [System.Net.Sockets.TcpClient]::new()
            try {
                $ip = $null
                $task = if ([System.Net.IPAddress]::TryParse($address, [ref]$ip)) { $client.ConnectAsync($ip, $port) } else { $client.ConnectAsync($address, $port) }
                $pending.Add([pscustomobject]@{ Id = $id; Client = $client; Task = $task })
            } catch {
                $outcome[$id] = 'refused'
                $client.Dispose()
            }
        }
        if ($pending.Count -gt 0) {
            $tasks = [System.Threading.Tasks.Task[]]@($pending | ForEach-Object { $_.Task })
            try { $null = [System.Threading.Tasks.Task]::WaitAll($tasks, $TimeoutMs) } catch { $null = $_ }
            foreach ($entry in $pending) {
                $status = $entry.Task.Status
                $outcome[$entry.Id] = if ($status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion -and $entry.Client.Connected) { 'answered' }
                                      elseif ($entry.Task.IsCompleted) { 'refused' }
                                      else { 'timeout' }
            }
        }
    } finally {
        foreach ($entry in $pending) {
            try { $entry.Client.Dispose() } catch { $null = $_ }
            # A connect still in flight faults once its socket is gone; the
            # fault is observed here so it never surfaces as an unobserved
            # task exception later.
            try { $null = $entry.Task.Exception } catch { $null = $_ }
        }
    }
    return $outcome
}

function Get-YurunaProcessIdentityLiveness {
    <#
    .SYNOPSIS
        alive, dead or unknown for a recorded process identity, without
        launching anything.
    .DESCRIPTION
        A pid alone is never identity: a live process whose start time differs
        from the record by more than the tolerance is a recycled pid, so the
        recorded process is dead. A live pid whose start time cannot be read,
        or a record without a start time, is unknown -- and callers treat
        unknown as alive.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]$ProcessID,
        [AllowNull()]$StartTimeUnixMs,
        [ValidateRange(0, 60000)][long]$ToleranceMs = 2000
    )
    $processNumber = 0
    if ($null -eq $ProcessID -or -not [int]::TryParse("$ProcessID", [ref]$processNumber) -or $processNumber -le 0) { return 'unknown' }
    $process = $null
    try {
        $process = [System.Diagnostics.Process]::GetProcessById($processNumber)
    } catch [System.ArgumentException] {
        return 'dead'
    } catch {
        return 'unknown'
    }
    $live = $null
    try { $live = [long][DateTimeOffset]::new($process.StartTime).ToUnixTimeMilliseconds() } catch { $live = $null }
    $recorded = [long]0
    if ($null -eq $StartTimeUnixMs -or -not [long]::TryParse("$StartTimeUnixMs", [ref]$recorded) -or $recorded -le 0) { return 'unknown' }
    if ($null -eq $live) { return 'unknown' }
    if ([Math]::Abs($live - $recorded) -le $ToleranceMs) { return 'alive' }
    return 'dead'
}

function Get-YurunaProcessStartUtc {
    <#
    .SYNOPSIS
        A process's start time in UTC, or $null when it is not running or its
        start time cannot be read. Callers convert to the unit they record.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][int]$ProcessID)
    $process = $null
    try {
        $process = [System.Diagnostics.Process]::GetProcessById($ProcessID)
        return $process.StartTime.ToUniversalTime()
    } catch {
        return $null
    } finally {
        if ($process) { $process.Dispose() }
    }
}

# --- REGION: PID-file locks
# A new lock can still be empty. Allow the owner time to write its PID and UTC start ticks.
# See https://yuruna.link/42e220c4-0019
$script:PidFileLockWriteGraceSeconds = 10

function Read-YurunaPidFileLockText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    try {
        return [System.IO.File]::ReadAllText($Path)
    } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        return $null
    } catch {
        return ''
    }
}

function Add-YurunaPidFileLockFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Body)
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        try { $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        return $true
    } catch {
        return $false
    }
}

function Test-YurunaPidFileLockBodyLive {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Path)
    $holder = $null
    try { $holder = ConvertFrom-Json -InputObject $Text -ErrorAction Stop } catch { $holder = $null }
    if ($null -eq $holder -or -not $holder.PSObject.Properties['pid']) {
        try { return (([datetime]::UtcNow - [System.IO.File]::GetLastWriteTimeUtc($Path)).TotalSeconds -lt $script:PidFileLockWriteGraceSeconds) } catch { return $false }
    }
    try {
        if (-not $holder.pid -or -not $holder.PSObject.Properties['startTicks'] -or -not $holder.startTicks) { return $false }
        $start = Get-YurunaProcessStartUtc -ProcessID ([int]$holder.pid)
        if ($null -eq $start) { return $false }
        # Process.StartTime on Unix has sub-millisecond cross-process rounding.
        return ([Math]::Abs($start.Ticks - [long]$holder.startTicks) -le [TimeSpan]::TicksPerSecond)
    } catch {
        return $false
    }
}

function Test-YurunaPidFileLockLive {
    <#
    .SYNOPSIS
        Whether the PID-file lock at Path is held by a running process, or is
        still being written by the process that created it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    $text = Read-YurunaPidFileLockText -Path $Path
    if ($null -eq $text) { return $false }
    return (Test-YurunaPidFileLockBodyLive -Text $text -Path $Path)
}

function Enter-YurunaPidFileLock {
    <#
    .SYNOPSIS
        Takes the PID-file lock at Path for this process, reclaiming it once
        when its holder is gone. $true when this process now holds it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    $start = Get-YurunaProcessStartUtc -ProcessID $PID
    $body = ConvertTo-Json -Compress -InputObject ([ordered]@{ pid = $PID; startTicks = $(if ($start) { $start.Ticks } else { $null }) })
    if (Add-YurunaPidFileLockFile -Path $Path -Body $body) { return $true }
    $judged = Read-YurunaPidFileLockText -Path $Path
    if ($null -eq $judged) { return (Add-YurunaPidFileLockFile -Path $Path -Body $body) }
    if (Test-YurunaPidFileLockBodyLive -Text $judged -Path $Path) { return $false }
    $taken = '{0}.{1}.stale' -f $Path, [guid]::NewGuid().ToString('N')
    try { [System.IO.File]::Move($Path, $taken) } catch { return $false }
    $takenText = Read-YurunaPidFileLockText -Path $taken
    if ($takenText -cne $judged) {
        # When the put-back loses to a third process, the holder whose lock was
        # taken keeps running beside it; dropping the taken copy keeps the
        # runtime folder clean either way.
        try { [System.IO.File]::Move($taken, $Path) } catch { Remove-Item -LiteralPath $taken -Force -ErrorAction SilentlyContinue }
        return $false
    }
    Remove-Item -LiteralPath $taken -Force -ErrorAction SilentlyContinue
    return (Add-YurunaPidFileLockFile -Path $Path -Body $body)
}

function Exit-YurunaPidFileLock {
    <#
    .SYNOPSIS
        Releases the PID-file lock at Path, but only while this process holds
        it, so a reclaim by another process is never undone.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    $text = Read-YurunaPidFileLockText -Path $Path
    if ($null -eq $text) { return $true }
    $owner = 0
    try { $owner = [int](ConvertFrom-Json -InputObject $text -ErrorAction Stop).pid } catch { $owner = 0 }
    if ($owner -eq $PID) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
    return $true
}

# --- REGION: Orphaned runtime IPC entries
# Match only known runtime pipes and sockets. An uncertain owner may still be running.
# See https://yuruna.link/42e220c4-0019
$script:YurunaRuntimeIpcPattern = [ordered]@{
    'clr-debug-pipe'    = '^clr-debug-pipe-(?<pid>\d+)-(?<key>\d+)-(?:in|out)$'
    'dotnet-diagnostic' = '^dotnet-diagnostic-(?<pid>\d+)-(?<key>\d+)-socket$'
    'pshost-pipe'       = '^CoreFxPipe_PSHost\.[0-9A-Fa-f]+\.(?<pid>\d+)\.[^.]+\.(?<name>[^.]+)$'
}

function Get-YurunaTempRoot {
    <#
    .SYNOPSIS
        The temp folders this host's processes write to.
    .DESCRIPTION
        The process temp path ([IO.Path]::GetTempPath(), which reads TMPDIR on
        Unix and TMP/TEMP on Windows each time it is called), and on Unix also
        /tmp when that differs: a process started without TMPDIR -- a sudo
        child, a launchd job, an SSH session with a scrubbed environment --
        falls back to /tmp, so on macOS the two folders fill independently.
    .OUTPUTS
        [string[]] existing directories, without trailing separators, distinct.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    $roots = [System.Collections.Generic.List[string]]::new()
    $comparer = if ($IsWindows) { [System.StringComparer]::OrdinalIgnoreCase } else { [System.StringComparer]::Ordinal }
    $seen = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $candidates = @([System.IO.Path]::GetTempPath())
    if (-not $IsWindows) { $candidates += '/tmp' }
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $trimmed = $candidate.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
        if (-not $trimmed) { $trimmed = [string][System.IO.Path]::DirectorySeparatorChar }
        $resolved = $trimmed
        try {
            $info = [System.IO.DirectoryInfo]::new($trimmed)
            if (-not $info.Exists) { continue }
            if ($info.LinkTarget) { $resolved = $info.ResolveLinkTarget($true).FullName.TrimEnd('/') }
        } catch { continue }
        if ($seen.Add($resolved)) { $roots.Add($trimmed) }
    }
    return [string[]]$roots.ToArray()
}

function Get-YurunaRuntimeIpcEntry {
    <#
    .SYNOPSIS
        Parse one temp-folder entry name as a .NET runtime IPC entry.
    .OUTPUTS
        [pscustomobject] @{ Kind; ProcessID; Key; ProcessName } or $null for
        any other name. Key is the owner's start-time key from the name, or
        $null for the PowerShell host pipe, whose name carries a different
        encoding but ends with the owner's process name instead.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyString()][string]$Name)
    foreach ($kind in $script:YurunaRuntimeIpcPattern.Keys) {
        $match = [regex]::Match($Name, $script:YurunaRuntimeIpcPattern[$kind])
        if (-not $match.Success) { continue }
        $processID = 0
        if (-not [int]::TryParse($match.Groups['pid'].Value, [ref]$processID) -or $processID -le 0) { return $null }
        $key = if ($match.Groups['key'].Success) { $match.Groups['key'].Value } else { $null }
        $processName = if ($match.Groups['name'].Success) { $match.Groups['name'].Value } else { $null }
        return [pscustomobject]@{ Kind = $kind; ProcessID = $processID; Key = $key; ProcessName = $processName }
    }
    return $null
}

function Get-YurunaRuntimeIpcOwnerState {
    <#
    .SYNOPSIS
        alive or dead for the process a runtime IPC entry names.
    .DESCRIPTION
        On Linux the key in the entry name is the owner's start time in clock
        ticks since boot, field 22 of /proc/<pid>/stat, so a recycled pid is
        told apart exactly: a live pid with a different start time is a
        different process and the entry's owner is dead. /proc also answers
        for a thread id, so a dead owner's pid that the kernel has since
        handed to a thread of another process is dead too (its Tgid differs).
        The PowerShell host pipe carries no start time; its owner's process
        name stands in, and a live pid running a different program is a
        recycled pid. Elsewhere a live pid with a matching name counts as the
        owner. Anything that cannot be read counts as alive: a sweep that
        guesses wrong deletes a live process's debugger or diagnostic
        endpoint, so it never guesses.
    .PARAMETER ProcessName
        The owner's process name from the entry, when the entry carries one.
    .PARAMETER ProcRoot
        The procfs mount; a test points it at a fake tree.
    .PARAMETER Platform
        linux, macos or windows; defaults to the current OS.
    .OUTPUTS
        [string] 'alive' or 'dead'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, [int]::MaxValue)][int]$ProcessID,
        [AllowNull()][AllowEmptyString()][string]$Key,
        [AllowNull()][AllowEmptyString()][string]$ProcessName,
        [string]$ProcRoot = '/proc',
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    if ($Platform -eq 'linux') {
        $statPath = [System.IO.Path]::Combine($ProcRoot, "$ProcessID", 'stat')
        if (-not [System.IO.File]::Exists($statPath)) {
            # /proc itself unreadable says nothing about this pid.
            if (-not [System.IO.Directory]::Exists($ProcRoot)) { return 'alive' }
            return 'dead'
        }
        try {
            $statusPath = [System.IO.Path]::Combine($ProcRoot, "$ProcessID", 'status')
            if ([System.IO.File]::Exists($statusPath)) {
                $tgid = [regex]::Match([System.IO.File]::ReadAllText($statusPath), '(?m)^Tgid:\s*(\d+)')
                if ($tgid.Success -and $tgid.Groups[1].Value -ne "$ProcessID") { return 'dead' }
            }
            $text = [System.IO.File]::ReadAllText($statPath)
            # The command name is parenthesized and may hold spaces or ')';
            # the fields after the LAST ')' start at field 3.
            $close = $text.LastIndexOf(')')
            if (-not [string]::IsNullOrEmpty($Key)) {
                $fields = $text.Substring($close + 1).Trim() -split '\s+'
                if ($fields.Count -gt 19) { return $(if ($fields[19] -eq $Key) { 'alive' } else { 'dead' }) }
                return 'alive'
            }
            if (-not [string]::IsNullOrEmpty($ProcessName)) {
                $open = $text.IndexOf('(')
                if ($open -ge 0 -and $close -gt $open) {
                    $command = $text.Substring($open + 1, $close - $open - 1)
                    return $(if (Test-YurunaProcessNameMatch -Observed $command -Expected $ProcessName) { 'alive' } else { 'dead' })
                }
            }
        } catch {
            Write-Verbose "Get-YurunaRuntimeIpcOwnerState: '$statPath' unreadable: $($_.Exception.Message)"
        }
        return 'alive'
    }
    try {
        $process = [System.Diagnostics.Process]::GetProcessById($ProcessID)
        if (-not [string]::IsNullOrEmpty($ProcessName) -and
            -not (Test-YurunaProcessNameMatch -Observed $process.ProcessName -Expected $ProcessName)) { return 'dead' }
        return 'alive'
    } catch [System.ArgumentException] {
        return 'dead'
    } catch {
        return 'alive'
    }
}

function Test-YurunaProcessNameMatch {
    <#
    .SYNOPSIS
        Whether a running process's name is the name an entry recorded.
    .DESCRIPTION
        Kernels cut the command name short (15 characters on Linux, 16 on
        macOS), and the recorded name may have been cut the same way or not,
        so a name that is a leading part of the other at a cut length still
        matches. Anything else is a different program.
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyString()][string]$Observed,
        [AllowEmptyString()][string]$Expected
    )
    if ([string]::IsNullOrEmpty($Observed) -or [string]::IsNullOrEmpty($Expected)) { return $true }
    if ($Observed -ceq $Expected) { return $true }
    $shorter, $longer = if ($Observed.Length -lt $Expected.Length) { $Observed, $Expected } else { $Expected, $Observed }
    return ($shorter.Length -ge 15 -and $longer.StartsWith($shorter, [System.StringComparison]::Ordinal))
}

function Remove-YurunaOrphanedRuntimeIpc {
    <#
    .SYNOPSIS
        Remove the .NET runtime IPC entries whose owner process is gone.
    .DESCRIPTION
        Only entries that match one of the three runtime name shapes exactly,
        are owned by this user, and whose owner is dead by
        Get-YurunaRuntimeIpcOwnerState are removed; an entry that is not a
        FIFO or socket, another user's entry, or one whose owner cannot be
        ruled alive is left alone. Each folder is listed once, and the work is
        capped so a folder holding millions of entries cannot stall the
        caller: what is left over is removed by the next call.

        Windows keeps these as named pipes, outside %TEMP%, so there is
        nothing to do there and the result says so.
    .PARAMETER TempRoot
        Folders to sweep. Default: Get-YurunaTempRoot.
    .PARAMETER MaxEntries
        Upper bound on the entries examined per call, across all folders.
    .PARAMETER ProcRoot
        Passed to Get-YurunaRuntimeIpcOwnerState.
    .PARAMETER Platform
        linux, macos or windows; defaults to the current OS.
    .OUTPUTS
        [pscustomobject] Applicable, Examined, Removed, KeptAlive,
        SkippedForeign, Failed, ByKind (removed count per kind), Roots.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [string[]]$TempRoot,
        [ValidateRange(1, 10000000)][int]$MaxEntries = 200000,
        [string]$ProcRoot = '/proc',
        [ValidateSet('linux', 'macos', 'windows')][string]$Platform
    )
    if (-not $Platform) { $Platform = Get-YurunaOSName }
    $summary = [ordered]@{
        Applicable = ($Platform -ne 'windows'); Examined = 0; Removed = 0; KeptAlive = 0
        SkippedForeign = 0; Failed = 0; ByKind = [ordered]@{}; Roots = [string[]]@()
    }
    if (-not $summary.Applicable) { return [pscustomobject]$summary }
    if (-not $PSBoundParameters.ContainsKey('TempRoot')) { $TempRoot = Get-YurunaTempRoot }
    $summary.Roots = [string[]]@($TempRoot)
    $owner = Get-YurunaCurrentOwnerID
    if (-not $owner.Resolved) { return [pscustomobject]$summary }
    $me = [long]$owner.OwnerId
    $action = Format-YurunaOperatorMessage -Key 'automation.runtime_ipc_remove_action'
    foreach ($root in @($TempRoot)) {
        if ($summary.Examined -ge $MaxEntries) { break }
        $items = @()
        try { $items = @(Get-ChildItem -LiteralPath $root -Force -File -ErrorAction Stop) } catch {
            Write-Verbose "Remove-YurunaOrphanedRuntimeIpc: '$root' unreadable: $($_.Exception.Message)"
            continue
        }
        foreach ($item in $items) {
            if ($summary.Examined -ge $MaxEntries) { break }
            $entry = Get-YurunaRuntimeIpcEntry -Name $item.Name
            if (-not $entry) { continue }
            $summary.Examined++
            $stat = $item.UnixStat
            if ($null -eq $stat -or [long]$stat.UserId -ne $me) { $summary.SkippedForeign++; continue }
            # A regular file or directory under one of these names is not the
            # runtime's, whatever it is called.
            if ([string]$stat.ItemType -notin @('NamedPipe', 'Socket')) { $summary.SkippedForeign++; continue }
            if ((Get-YurunaRuntimeIpcOwnerState -ProcessID $entry.ProcessID -Key $entry.Key -ProcessName $entry.ProcessName -ProcRoot $ProcRoot -Platform $Platform) -ne 'dead') {
                $summary.KeptAlive++
                continue
            }
            if (-not $PSCmdlet.ShouldProcess($item.FullName, $action)) { continue }
            try {
                [System.IO.File]::Delete($item.FullName)
                $summary.Removed++
                $summary.ByKind[$entry.Kind] = 1 + [int]$(if ($summary.ByKind.Contains($entry.Kind)) { $summary.ByKind[$entry.Kind] } else { 0 })
            } catch {
                $summary.Failed++
                Write-Verbose "Remove-YurunaOrphanedRuntimeIpc: '$($item.FullName)': $($_.Exception.Message)"
            }
        }
    }
    return [pscustomobject]$summary
}

# --- REGION: Stale harness temp entries
# The temp names the harness and its tests create, each with the code that
# creates it. Only these are ever removed, and only past their age: a broad
# 'yuruna-*' match would also take an operator's own working folders, and the
# folders kept on purpose are left out here by design -- the transcript folder
# prunes itself, the OCR helpers are content-addressed caches, a failing
# accessibility run leaves its generated pages to open, and the performance
# capture's .zip is the deliverable. Test.TempHousekeeping holds every row to a
# creating site that still exists.
$script:YurunaStaleTempPattern = [ordered]@{
    # Production
    'serial-capture'        = @{ Pattern = '^yuruna-serial-.+\.(?:log|state\.json)$'; Source = 'framework/host/windows.hyper-v/modules/Yuruna.Host.psm1'; Literal = 'yuruna-serial-' }
    'dhcp-capture'          = @{ Pattern = '^yuruna-dhcp-.+\.(?:etl|pcap)$'; Source = 'framework/host/windows.hyper-v/modules/Yuruna.Host.psm1'; Literal = 'yuruna-dhcp-' }
    # A bounded Hyper-V call's request, left behind when its caller was killed
    # before the child read and deleted it.
    'hyperv-call'           = @{ Pattern = '^yuruna-hyperv-call-[0-9a-f]{32}\.xml$'; Source = 'framework/host/windows.hyper-v/modules/Import-LifecycleHelper.ps1'; Literal = 'yuruna-hyperv-call-' }
    'squid-ca'              = @{ Pattern = '^yuruna-squid-ca(?:-[0-9a-f]{32})?\.pem$'; Source = 'framework/host/modules/Yuruna.HostDownload.psm1'; Literal = 'yuruna-squid-ca-' }
    'status-bounce'         = @{ Pattern = '^yuruna-status-bounce-\d+\.log(?:\.out|\.err)?$'; Source = 'framework/runner/modules/Test.HostConfigSync.psm1'; Literal = 'yuruna-status-bounce-' }
    'host-performance'      = @{ Pattern = '^yuruna-host-performance-\d{8}T\d{6}Z-[0-9a-f]{32}$'; Source = 'framework/automation/Export-HostPerformanceEvidence.ps1'; Literal = 'yuruna-host-performance-' }
    'preflight-sidecar'     = @{ Pattern = '^yuruna-preflight-[0-9a-f]{32}\.json$'; Source = 'framework/runner/modules/Test.ConfigPreflight.psm1'; Literal = 'yuruna-preflight-' }
    'execpolicy-log'        = @{ Pattern = '^yuruna-execpolicy-.+-\d+\.log$'; Source = 'operate/New-LocalTestUser.ps1'; Literal = 'yuruna-execpolicy-' }
    'move-cache-askpass'    = @{ Pattern = '^yuruna-move-cache-[0-9a-f]{32}$'; Source = 'operate/service/Move-SquidCache.ps1'; Literal = 'yuruna-move-cache-' }
    'gpg-home'              = @{ Pattern = '^yuruna-gpg-[0-9a-f]{32}$'; Source = 'framework/host/modules/Yuruna.Image.psm1'; Literal = 'yuruna-gpg-' }
    'installer-copy'        = @{ Pattern = '^yuruna-windows-hyper-v-[0-9a-f]{32}\.ps1$'; Source = 'install/Install-YurunaHyperVHost.ps1'; Literal = 'yuruna-windows-hyper-v-' }
    # tapOn's doubled copy of a frame, left behind when its process was
    # killed before the finally that removes it ran.
    'tapon-frame'           = @{ Pattern = '^yuruna-tapon-[0-9a-f]{32}\.png$'; Source = 'framework/runner/modules/Test.SequenceEngine.psm1'; Literal = 'yuruna-tapon-' }
    # The guest wrapper's; a guest prunes them on its next run, and a host has
    # them only from test runs of the wrapper.
    'fae-recorder'          = @{ Pattern = '^yuruna-fae-recorder\.[A-Za-z0-9]{8}$'; Source = 'framework/automation/fetch-and-execute.sh'; Literal = 'yuruna-fae-recorder.' }
    'fae-profile'           = @{ Pattern = '^yuruna-fae-profile\.[A-Za-z0-9]{6,32}$'; Source = 'framework/automation/fetch-and-execute.sh'; Literal = 'yuruna-fae-profile.' }
    # Tools and test runs
    'suite-temp'            = @{ Pattern = '^yrn-suite-[0-9a-f]{12}$'; Source = 'framework/tools/Invoke-TestSuite.ps1'; Literal = 'yrn-suite-' }
    'run-temp'              = @{ Pattern = '^yrn-run-[0-9a-f]{12}$'; Source = 'framework/tools/Invoke-TestSuite.ps1'; Literal = 'yrn-run-' }
    'go-stage'              = @{ Pattern = '^yuruna-gotest-[0-9a-f]{32}$'; Source = 'framework/tools/Invoke-GoTest.ps1'; Literal = 'yuruna-gotest-' }
    'go-test-temp'          = @{ Pattern = '^yrn-go-[0-9a-f]{12}$'; Source = 'framework/tools/Invoke-GoTest.ps1'; Literal = 'yrn-go-' }
    'lint-batch'            = @{ Pattern = '^yuruna-lint-[0-9a-f]{32}$'; Source = 'framework/tools/Invoke-Lint.ps1'; Literal = 'yuruna-lint-' }
    'a11y-profile'          = @{ Pattern = '^yuruna-a11y-[0-9a-f]{12}$'; Source = 'framework/tools/Invoke-AccessibilityCheck.ps1'; Literal = 'yuruna-a11y-' }
    'browser-profile'       = @{ Pattern = '^yuruna-browser-profile-[0-9a-f]{32}$'; Source = 'framework/runner/modules/Test.Assert.psm1'; Literal = 'yuruna-browser-profile' }
    'parser-test'           = @{ Pattern = '^yrn-(?:parser-follow|parser-missing|truncate)-\d+$'; Source = 'framework/runner/extension/caching-proxy-parser-service/main_linux_test.go'; Literal = 'yrn-parser-follow-' }
    'project-map-test'      = @{ Pattern = '^yuruna-project-map-[0-9a-f]{32}$'; Source = 'framework/runner/modules/Test.ProjectLocaleMap.Tests.ps1'; Literal = 'yuruna-project-map' }
    'dlagent-test'          = @{ Pattern = '^yrn-dlagent(?:-client)?-\d+$'; Source = 'framework/runner/modules/Test.DownloadAgent.Tests.ps1'; Literal = 'yrn-dlagent-client-' }
    'configpreflight-test'  = @{ Pattern = '^yuruna-configpreflight-[0-9a-f]{32}$'; Source = 'framework/runner/modules/Test.ConfigPreflight.Tests.ps1'; Literal = 'yuruna-configpreflight' }
    'image-test'            = @{ Pattern = '^yuruna-image-test-[0-9a-f]{32}$'; Source = 'framework/host/modules/Yuruna.Image.Tests.ps1'; Literal = 'yuruna-image-test' }
    'non-destructive-test'  = @{ Pattern = '^yuruna-non-destructive-[0-9a-f]{32}$'; Source = 'framework/runner/modules/Test.HostServiceNonDestructive.Tests.ps1'; Literal = 'yuruna-non-destructive' }
    'chain-test'            = @{ Pattern = '^yrn-chain-[0-9a-f]{32}$'; Source = 'framework/runner/modules/Test.RunnerThreeProcess.Tests.ps1'; Literal = 'yrn-chain' }
    'utmctl-outside-test'   = @{ Pattern = '^utmctl-outside-[0-9a-f]{32}$'; Source = 'framework/runner/modules/Test.UtmctlOutsideDriver.Tests.ps1'; Literal = 'utmctl-outside' }
    'status-test'           = @{ Pattern = '^yrn-status-test-[0-9a-z]{8}\.[0-9a-z]{3}$'; Source = 'framework/runner/modules/Test.Status.Tests.ps1'; Literal = 'yrn-status-test' }
    'localization-lock'     = @{ Pattern = '^yuruna-localization-[0-9a-f]{64}\.lock$'; Source = 'dev-only/localization-pro/Import-Localization.ps1'; Literal = 'yuruna-localization-' }
}

function Test-YurunaPowerShellTranscriptFile {
    <#
    .SYNOPSIS
        Whether a temp file is a PowerShell transcript named by
        GetTempFileName -- the unnamed transcripts that an entry point naming
        its transcript that way leaves, such as one from an older checkout.
    .DESCRIPTION
        The name alone (tmpXXXX.tmp) belongs to every program that calls
        GetTempFileName, so the file must also begin with the header
        Start-Transcript writes. Reads at most the first 512 bytes.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.IO.FileInfo]$File)
    if ($File.Name -notmatch '^tmp[0-9A-Za-z]{4,8}\.tmp$' -or $File.Length -lt 40) { return $false }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        $buffer = [byte[]]::new([Math]::Min(512, [int]$File.Length))
        $read = $stream.Read($buffer, 0, $buffer.Length)
        $head = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read).TrimStart([char]0xFEFF)
        return ($head.StartsWith('**********************') -and $head.Contains('PowerShell transcript start'))
    } catch {
        return $false
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Test-YurunaRunTempLive {
    <#
    .SYNOPSIS
        Whether a run master folder belongs to a run that is still going.
    .DESCRIPTION
        The coordinator of a test run holds an exclusive lock on run.lock inside
        its master folder for the whole run. The lock is released by the
        operating system when the process ends, killed or not, so a master
        whose lock can be taken is left by a run that is gone. A missing lock
        file means the run never got as far as taking it. Any other failure to
        read the lock counts as live: removing a running master is the one
        outcome this check exists to prevent.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    $lockPath = Join-Path $Path 'run.lock'
    if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) { return $false }
    $probe = $null
    try {
        $probe = [IO.File]::Open($lockPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        return $false
    } catch {
        return $true
    } finally {
        if ($probe) { $probe.Dispose() }
    }
}

function Remove-YurunaStaleTempEntry {
    <#
    .SYNOPSIS
        Remove the harness's own temp files and folders that are past their
        age: what a killed cycle, a killed suite, a killed test run or an
        earlier version left.
    .DESCRIPTION
        An entry is removed only when its name matches a row of the harness's
        own name table (or it is an unnamed PowerShell transcript, see
        Test-YurunaPowerShellTranscriptFile), it was last written more than
        -MinimumAgeHours ago, and on Unix it is owned by this user. A run master
        folder (yrn-run-*) is also kept while its run still holds the master's
        lock, however old it is. Anything else in the temp folder is never
        touched. Runs at cycle start, when every process of the previous cycle
        has exited, so an entry that old has no writer left. Bounded and never
        throws.
    .PARAMETER TempRoot
        Folders to sweep. Default: Get-YurunaTempRoot.
    .PARAMETER MinimumAgeHours
        Age below which nothing is removed.
    .PARAMETER MaxEntries
        Upper bound on the entries examined per call, across all folders.
    .PARAMETER Now
        The reference time; a test passes it.
    .OUTPUTS
        [pscustomobject] Examined, Removed, KeptYoung, KeptLive, SkippedForeign,
        Failed, ByKind (removed count per row), Roots.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [string[]]$TempRoot,
        [ValidateRange(0, 8760)][double]$MinimumAgeHours = 12,
        [ValidateRange(1, 10000000)][int]$MaxEntries = 200000,
        [datetime]$Now = [datetime]::UtcNow
    )
    $summary = [ordered]@{
        Examined = 0; Removed = 0; KeptYoung = 0; KeptLive = 0; SkippedForeign = 0; Failed = 0
        ByKind = [ordered]@{}; Roots = [string[]]@()
    }
    if (-not $PSBoundParameters.ContainsKey('TempRoot')) { $TempRoot = Get-YurunaTempRoot }
    $summary.Roots = [string[]]@($TempRoot)
    $me = $null
    if (-not $IsWindows) {
        $owner = Get-YurunaCurrentOwnerID
        if (-not $owner.Resolved) { return [pscustomobject]$summary }
        $me = [long]$owner.OwnerId
    }
    $cutoff = $Now.ToUniversalTime().AddHours(-$MinimumAgeHours)
    $action = Format-YurunaOperatorMessage -Key 'automation.stale_temp_remove_action'
    foreach ($root in @($TempRoot)) {
        if ($summary.Examined -ge $MaxEntries) { break }
        $items = @()
        try { $items = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop) } catch {
            Write-Verbose "Remove-YurunaStaleTempEntry: '$root' unreadable: $($_.Exception.Message)"
            continue
        }
        foreach ($item in $items) {
            if ($summary.Examined -ge $MaxEntries) { break }
            $kind = $null
            foreach ($row in $script:YurunaStaleTempPattern.Keys) {
                if ($item.Name -match $script:YurunaStaleTempPattern[$row].Pattern) { $kind = $row; break }
            }
            if (-not $kind -and $item -is [System.IO.FileInfo] -and (Test-YurunaPowerShellTranscriptFile -File $item)) { $kind = 'unnamed-transcript' }
            if (-not $kind) { continue }
            $summary.Examined++
            if ($null -ne $me) {
                $stat = $item.UnixStat
                if ($null -eq $stat -or [long]$stat.UserId -ne $me) { $summary.SkippedForeign++; continue }
            }
            # A link is removed as itself, never followed: Remove-Item on a
            # link to a directory must not reach into the target.
            if ($item.LastWriteTimeUtc -gt $cutoff) { $summary.KeptYoung++; continue }
            if ($kind -eq 'run-temp' -and (Test-YurunaRunTempLive -Path $item.FullName)) { $summary.KeptLive++; continue }
            if (-not $PSCmdlet.ShouldProcess($item.FullName, $action)) { continue }
            try {
                if ($item.LinkTarget) { $item.Delete() }
                elseif ($item -is [System.IO.DirectoryInfo]) { Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop }
                else { Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop }
                $summary.Removed++
                $summary.ByKind[$kind] = 1 + [int]$(if ($summary.ByKind.Contains($kind)) { $summary.ByKind[$kind] } else { 0 })
            } catch {
                $summary.Failed++
                Write-Verbose "Remove-YurunaStaleTempEntry: '$($item.FullName)': $($_.Exception.Message)"
            }
        }
    }
    return [pscustomobject]$summary
}

function Get-YurunaStaleTempPattern {
    <#
    .SYNOPSIS
        The harness temp-name table Remove-YurunaStaleTempEntry sweeps, for
        tests and documentation.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary] row -> @{ Pattern; Source; Literal }.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()
    return $script:YurunaStaleTempPattern
}

function Format-YurunaVirtualizationProbeDiagnostic {
    <# .SYNOPSIS
        Shared host virtualization record/diagnostic factory. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = [regex]::Replace($Text, '\x1B\[[0-9;?]*[ -/]*[@-~]', '')
    $clean = [regex]::Replace($clean, '\x1B[@-Z\\-_]', '')
    $clean = [regex]::Replace($clean, '[\x00-\x1F\x7F-\x9F]+', ' ')
    $clean = [regex]::Replace($clean, ' {2,}', ' ').Trim()
    if ($clean.Length -gt 1024) { $clean = $clean.Substring(0, 1024) }
    return $clean
}

function New-YurunaVirtualizationStartAction {
    <# .SYNOPSIS
        Shared host virtualization record/diagnostic factory. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory record only; nothing on disk or in process state changes.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][ValidateSet('unit-start', 'service-start', 'network-start', 'wait', 'app-launch')][string]$Kind,
        [AllowEmptyString()][string]$Before = '',
        [AllowEmptyString()][string]$After = '',
        [Parameter(Mandatory)][ValidateSet('started', 'already-running', 'socket-live', 'refused', 'failed', 'unknown', 'skipped', 'preview')][string]$Result,
        [Parameter(Mandatory)][string]$Reason,
        [AllowEmptyCollection()][string[]]$Command = @(),
        [AllowNull()][Nullable[int]]$ExitCode = $null,
        [bool]$TimedOut = $false,
        [long]$ElapsedMs = 0
    )
    return [pscustomobject]@{
        target    = $Target
        kind      = $Kind
        before    = $Before
        after     = $After
        result    = $Result
        reason    = $Reason
        command   = [string[]]@($Command)
        exitCode  = $ExitCode
        timedOut  = $TimedOut
        elapsedMs = $ElapsedMs
    }
}

function New-YurunaVirtualizationStartResult {
    <# .SYNOPSIS
        Shared host virtualization record/diagnostic factory. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory record only; nothing on disk or in process state changes.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [ValidateSet('started', 'already-running', 'refused', 'failed', 'unknown', 'unavailable', 'preview', '')][string]$Outcome = '',
        [AllowEmptyString()][string]$Reason = '',
        [Parameter(Mandatory)][string]$Layout,
        [AllowEmptyCollection()][object[]]$Action = @(),
        [Parameter(Mandatory)][string]$ObservedUtc,
        [long]$ElapsedMs
    )
    $rows = @($Action | Where-Object { $null -ne $_ })
    if (-not $Outcome) {
        $Outcome = 'already-running'
        foreach ($candidate in 'failed', 'unknown', 'started', 'preview') {
            $first = @($rows | Where-Object { $_.result -eq $candidate }) | Select-Object -First 1
            if ($first) { $Outcome = $candidate; $Reason = [string]$first.reason; break }
        }
        if ($Outcome -eq 'already-running') {
            $Reason = if (@($rows | Where-Object { $_.result -eq 'socket-live' }).Count -gt 0) { 'socket-live' } else { 'already-running' }
        }
    }
    return [pscustomobject]@{
        PSTypeName    = 'Yuruna.VirtualizationStartResult'
        schemaVersion = 1
        hostPlatform      = $HostPlatform
        outcome       = $Outcome
        reason        = $Reason
        layout        = $Layout
        actions       = [object[]]$rows
        observedUtc   = $ObservedUtc
        elapsedMs     = $ElapsedMs
    }
}

function Get-Utf8TextIssue {
    <#
    .SYNOPSIS
        Returns encoding, normalization, control, and bidi-balance problems.
    .PARAMETER Bytes
        The exact bytes to validate without repairing or normalizing them.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
    $problems = [Collections.Generic.List[string]]::new()
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { $problems.Add('starts with a UTF-8 BOM') }
    try { $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes) }
    catch { $problems.Add("is not valid UTF-8: $($_.Exception.Message)"); return $problems.ToArray() }
    $replacement = $text.IndexOf([char]0xFFFD)
    if ($replacement -ge 0) { $problems.Add("carries U+FFFD at index $replacement, so it was decoded wrong before it was written") }
    # IsNormalized tests the actual Unicode form; a culture-aware string
    # comparison could report equal for bytes that produce different digests.
    if (-not $text.IsNormalized([Text.NormalizationForm]::FormC)) { $problems.Add('is not NFC-normalized, so equal-looking text would compare unequal') }
    $runs = [Collections.Generic.Stack[int]]::new()
    $invalidBidi = $false
    # Bidirectional controls must be paired: an unmatched control can change
    # the direction of text rendered after the catalog message ends.
    foreach ($match in [regex]::Matches($text, '[\u0000-\u0008\u000B\u000C\u000E-\u001F\u202A-\u202E\u2066-\u2069]')) {
        $code = [int]$match.Value[0]
        if ($code -lt 0x20) { $problems.Add(("carries control character U+{0:X4} at index {1}" -f $code, $match.Index)); continue }
        if ($code -in @(0x202A, 0x202B, 0x202D, 0x202E)) { $runs.Push(0x202C); continue }
        if ($code -in @(0x2066, 0x2067, 0x2068)) { $runs.Push(0x2069); continue }
        if ($runs.Count -eq 0) { $invalidBidi = $true; continue }
        if ($runs.Pop() -ne $code) { $invalidBidi = $true }
    }
    if ($invalidBidi -or $runs.Count -ne 0) { $problems.Add('leaves a bidi run unclosed or incorrectly paired, so direction can leak into whatever renders next') }
    return $problems.ToArray()
}

function ConvertFrom-YurunaPemCertificate {
    <#
    .SYNOPSIS
        Decodes exactly one PEM certificate through the portable DER constructor.
    .PARAMETER Pem
        The certificate text; bundles and extra payload are refused.
    #>
    [CmdletBinding()]
    [OutputType([Security.Cryptography.X509Certificates.X509Certificate2])]
    param([Parameter(Mandatory)][string]$Pem)
    $match = [regex]::Match($Pem.Trim().TrimStart([char]0xFEFF), '\A-----BEGIN CERTIFICATE-----\s*(?<payload>[A-Za-z0-9+/=\s]+)\s*-----END CERTIFICATE-----\z')
    if (-not $match.Success) { throw [FormatException]::new('Expected exactly one PEM certificate.') }
    $der = [Convert]::FromBase64String(($match.Groups['payload'].Value -replace '\s', ''))
    return [Security.Cryptography.X509Certificates.X509Certificate2]::new($der)
}

function Save-YurunaHostProxyBackup {
    <#
    .SYNOPSIS
        Preserve the host proxy state before its first promotion.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][scriptblock]$ReadState,
        [Parameter(Mandatory)][string]$PromotedTo)
    if (-not (Test-Path -LiteralPath $Path)) {
        $state = & $ReadState
        $state['timestamp'] = [DateTime]::UtcNow.ToString('o')
        $state['promotedTo'] = $PromotedTo
        $state | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_e7819cb03343b1e1' -Arguments @{ backupPath = "$Path" })
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_d8f19d509742ffe8' -Arguments @{ backupPath = "$Path" })
    }
}

function Read-YurunaHostProxyBackup {
    <#
    .SYNOPSIS
        Read saved platform proxy state or report a malformed backup.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    catch { Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_bea0e70f89d3d54c' -Arguments @{ backupPath = "$Path"; message = "$($_.Exception.Message)" }); return $null }
}

function Remove-YurunaHostProxyBackup {
    <#
    .SYNOPSIS
        Remove the saved proxy state after restoring or disabling the proxy.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if ((Test-Path -LiteralPath $Path) -and $PSCmdlet.ShouldProcess($Path, 'Remove proxy backup')) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    }
}

function New-YurunaVirtualizationProbeRecord {
    <#
    .SYNOPSIS
        Build the common probe schema from driver evidence and a sanitized diagnostic.
    .DESCRIPTION
        The one builder of the record every driver's Invoke-VirtualizationProbe
        returns and the repair worker synthesizes. Its consumers branch on the
        state and the reason, so both are checked here: a state outside the three
        the schema names, or a reason that is not a lowercase token, is a driver
        bug that would otherwise pass every gate it reaches unnoticed.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory record only; nothing on disk or in process state changes.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][ValidateSet('Responsive', 'Unresponsive', 'Undetermined')][string]$State,
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,63}$', Options = 'None')][string]$Reason,
        [bool]$Started,
        [bool]$TimedOut,
        [bool]$DeadlineExhausted,
        [bool]$Corroborated,
        [Parameter(Mandatory)][string]$ObservedUtc,
        [long]$ObservedTick,
        [long]$ElapsedMs,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Evidence,
        [AllowEmptyString()][string]$Diagnostic = ''
    )
    return [pscustomobject]@{
        PSTypeName        = 'Yuruna.VirtualizationProbe'
        schemaVersion     = 1
        hostPlatform          = $HostPlatform
        state             = $State
        reason            = $Reason
        started           = $Started
        timedOut          = $TimedOut
        deadlineExhausted = $DeadlineExhausted
        corroborated      = $Corroborated
        observedUtc       = $ObservedUtc
        observedTick      = $ObservedTick
        elapsedMs         = $ElapsedMs
        evidence          = [pscustomobject]$Evidence
        diagnostic        = $Diagnostic
    }
}

# sudo reads SUDO_PROMPT when a call gives no -p, so every sudo this process
# starts without a reason of its own still asks in yellow and says why. An
# operator's own SUDO_PROMPT is kept.
if (-not $env:SUDO_PROMPT) { $env:SUDO_PROMPT = Get-YurunaSudoPrompt -Bootstrap }

Export-ModuleMember -Function New-YurunaVirtualizationProbeRecord, Save-YurunaHostProxyBackup, Read-YurunaHostProxyBackup, Remove-YurunaHostProxyBackup, ConvertFrom-YurunaPemCertificate, Get-Utf8TextIssue, Test-YurunaServiceHealth, Invoke-YurunaTcpProbeSet, Get-YurunaProcessIdentityLiveness, Get-YurunaProcessStartUtc, Test-YurunaPidFileLockLive, Enter-YurunaPidFileLock, Exit-YurunaPidFileLock, Get-YurunaOSName, Format-YurunaVirtualizationProbeDiagnostic, New-YurunaVirtualizationStartAction, New-YurunaVirtualizationStartResult, New-YurunaTimestampedBackup, Get-HostProxyBackupPath, ConvertTo-ProxyHostPort, Get-PortMapStatePath, Test-AdministratorAccess, Get-PwshApplicationPath, Get-SudoPwshArgumentList, Get-YurunaSudoPrompt, Write-YurunaSudoNotice, Request-YurunaSudoAuthorization, Invoke-YurunaSudo, Test-YurunaSudoRefusal, Test-YurunaCanPrompt, Assert-YurunaPromptable, Get-CachingProxyServicePort, Get-CachingProxyMemoryProfile, Test-IPv4Address, Test-Ipv6Address, Format-IPUrlHost, Test-IPAddress, Select-YurunaRoutableAddress, ConvertTo-Sha512CryptHash, Get-YurunaGitInstallRoot, Get-YurunaHostDataRoot, ConvertTo-YurunaMacAddress, Get-YurunaHostMacSeed, Get-YurunaGuestMacAddress, Test-YurunaGuestMacMatchesName, Resolve-YurunaRenameMac, Register-YurunaRenameMac, ConvertTo-IPv4UInt32, Get-HostIPv4Subnet, Get-IPv4OnLinkVerdict, Get-PoolFacingIpv4Segment, Get-IPv4PoolSegmentVerdict, Get-TcpConnectionOutcome, Get-TcpOutcomeExplanation, Select-DhcpLeaseIPAddress, Select-StaleDhcpLeaseBlock, Remove-DhcpLeaseBlockText, Get-UtmGuestSeedHostname, ConvertTo-MemoryStartupBytes, Get-GuestBuilderMemoryMiB, Get-ServiceGuestMemoryMiB, Select-SetupServiceVMKey, Get-ServiceVMMemoryVerdict, Get-HostPhysicalMemoryMiB, Select-NameByPrefix, Get-YurunaServiceVMName, Test-YurunaSyzygyServiceVMName, Invoke-BoundedNativeCommand, Get-BoundedNativeOutputLine, Test-BoundedNativeResultComplete, New-YurunaDeadline, New-YurunaDeadlineFromExpiry, Get-YurunaDeadlineRemainingMs, Test-YurunaDeadlineExpired, Get-YurunaDeadlineBoundedSeconds, Wait-YurunaDeadlineInterval, Get-YurunaIOFailureKind, Get-YurunaTempRoot, Get-YurunaRuntimeIpcEntry, Get-YurunaRuntimeIpcOwnerState, Test-YurunaProcessNameMatch, Remove-YurunaOrphanedRuntimeIpc, Test-YurunaPowerShellTranscriptFile, Remove-YurunaStaleTempEntry, Get-YurunaStaleTempPattern, Resolve-YurunaCanonicalPath, Get-YurunaPathDriveInfo, Get-YurunaPathOwnerID, Get-YurunaCurrentOwnerID, Get-YurunaPrivateStateRoot, Get-YurunaPrivateStatePath, Get-YurunaGuestChannelKey, Get-YurunaGuestChannelProof
