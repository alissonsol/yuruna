<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42483736-4c90-4f3e-b602-9b7c1511b13e
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna mcp stdio json-rpc automation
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
    Serve the core framework's entry points over MCP on stdio.
.DESCRIPTION
    Serve one client over stdio without a network listener or a separate
    credential. Run each automation script in a child process and interpret
    its result according to that entry point's contract.
    See https://yuruna.link/42fffc2c-0011
    See https://yuruna.link/42e220c4-0019
.PARAMETER RepoRoot
    Repository root. Defaults to the enlistment this script lives in.
.EXAMPLE
    pwsh -NoProfile -File operate/service/Start-FrameworkMcpServer.ps1

    Serves MCP on stdio. Point a client at that command; there is nothing to
    connect to and nothing to authenticate.
#>

[CmdletBinding()]
param(
    [string]$RepoRoot
)

# --- REGION: Initialize service runtime
Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$script:RepoRoot      = $RepoRoot
$script:AutomationDir = Join-Path $RepoRoot 'framework/automation'
$script:ProtocolVersion = '2025-06-18'

# --- REGION: Get-McpServerVersion
# See https://yuruna.link/42fffc2c-000f
function Get-McpServerVersion {
    <#
    .SYNOPSIS
        The version this server reports, read from the enlistment's VERSION file.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $path = Join-Path $script:RepoRoot 'VERSION'
    if (Test-Path -LiteralPath $path) {
        $value = (Get-Content -LiteralPath $path -TotalCount 1) -replace '\s', ''
        if ($value) { return $value }
    }
    return 'dev'
}

function Get-UnboundParameterName {
    <#
    .SYNOPSIS
        The named arguments a script cannot bind, out of the ones about to be passed.
    .DESCRIPTION
        Ask PowerShell's binder which arguments the script accepts before a
        simple script can silently collect unknown names in $args.
        See https://yuruna.link/42e220c4-0019
    .OUTPUTS
        [string[]] the argument names that the script cannot bind.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$Argument = @()
    )
    $unbound = [Collections.Generic.List[string]]::new()
    if (-not $Argument -or $Argument.Count -eq 0) { return $unbound.ToArray() }

    $command = $null
    try { $command = Get-Command -Name $ScriptPath -CommandType ExternalScript -ErrorAction Stop }
    catch { $command = $null }

    foreach ($token in $Argument) {
        $name = "$token"
        if (-not $name.StartsWith('-')) { continue }
        $name = $name.TrimStart('-')
        # -Name:Value is one token carrying both.
        if ($name -match '^(?<n>[^:]+):') { $name = $Matches['n'] }
        if (-not $name) { continue }
        # A script that will not even load cannot be shown to accept anything,
        # and passing an argument it might silently drop is the failure this
        # guards. Refusing is the safe answer.
        if (-not $command) { $unbound.Add($name); continue }
        try { $null = $command.ResolveParameter($name) }
        catch { $unbound.Add($name) }
    }
    return $unbound.ToArray()
}

function Invoke-McpEntryPoint {
    <#
    .SYNOPSIS
        Runs one automation entry point as a child pwsh and returns what it did.
    .DESCRIPTION
        Capture both streams and the transcript path in a separate process
        so a script's exit and preference changes cannot affect the server.
        See https://yuruna.link/42e220c4-0019
    .OUTPUTS
        [hashtable] ExitCode, Stdout, Stderr, TranscriptPath.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Script,
        [string[]]$ScriptArgument = @()
    )
    $path = Join-Path $script:AutomationDir $Script
    if (-not (Test-Path -LiteralPath $path)) {
        return @{ ExitCode = 127; Stdout = ''; Stderr = (Format-YurunaOperatorMessage -Key 'runner.mcp_missing_entry' -Arguments @{ path = $path }); TranscriptPath = '' }
    }
    # See https://yuruna.link/42e220c4-0019
    $undeclared = @(Get-UnboundParameterName -ScriptPath $path -Argument $ScriptArgument)
    if ($undeclared.Count) {
        return @{ ExitCode = 126; Stdout = ''; TranscriptPath = ''; Refused = $true
            Stderr = (Format-YurunaOperatorMessage -Key 'runner.mcp_unbound_parameter' -Arguments @{ script = $Script; parameters = ($undeclared -join ', ') }) }
    }
    $outFile = [IO.Path]::GetTempFileName()
    $errFile = [IO.Path]::GetTempFileName()
    # Named per run: two tool calls in flight must not share one record, and the
    # server has to be able to say which call a transcript belongs to.
    $transcriptFile = Join-Path ([IO.Path]::GetTempPath()) (
        'yuruna-mcp-' + [Guid]::NewGuid().ToString('n') + '.transcript.txt')
    $priorTranscript = $env:YURUNA_TRANSCRIPT_PATH
    try {
        $pwsh = (Get-Process -ID $PID).Path
        if (-not $pwsh) { $pwsh = 'pwsh' }
        $argv = @('-NoProfile', '-NonInteractive', '-File', $path) + $ScriptArgument
        # Start-Process hands the child this process's environment, so the name
        # travels without changing any entry point's argument vector -- and an
        # entry point that writes no transcript simply ignores it.
        $env:YURUNA_TRANSCRIPT_PATH = $transcriptFile
        $psi = [Diagnostics.ProcessStartInfo]::new($pwsh)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        foreach ($argument in $argv) { $psi.ArgumentList.Add([string]$argument) }
        $proc = [Diagnostics.Process]::Start($psi)
        try {
            $stdout = $proc.StandardOutput.ReadToEndAsync()
            $stderr = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $nativeExit = $proc.ExitCode
            [IO.File]::WriteAllText($outFile, $stdout.GetAwaiter().GetResult())
            [IO.File]::WriteAllText($errFile, $stderr.GetAwaiter().GetResult())
        } finally { $proc.Dispose() }
        # Kept, and reported, only for a failed run that actually wrote there.
        # A path to a file that does not exist is worse than no pointer -- it
        # reads as a transcript the caller failed to open -- and a successful
        # run's record is one nothing will ever ask for, so keeping it would
        # leave a file behind on every call.
        $written = ''
        if ($nativeExit -ne 0 -and
            (Test-Path -LiteralPath $transcriptFile -PathType Leaf) -and
            (Get-Item -LiteralPath $transcriptFile).Length -gt 0) {
            $written = $transcriptFile
        }
        return @{
            ExitCode       = $nativeExit
            Stdout         = (Get-Content -Raw -LiteralPath $outFile -ErrorAction SilentlyContinue)
            Stderr         = (Get-Content -Raw -LiteralPath $errFile -ErrorAction SilentlyContinue)
            TranscriptPath = $written
        }
    } finally {
        $env:YURUNA_TRANSCRIPT_PATH = $priorTranscript
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
        # A kept transcript is deliberately left behind: the pointer is the
        # useful half of a failure, and a caller reads it after this returns.
        # Everything else goes, so a long-lived server does not fill the
        # temporary directory one call at a time.
        if (-not $written) {
            Remove-Item -LiteralPath $transcriptFile -Force -ErrorAction SilentlyContinue
        }
    }
}

# --- REGION: Get-McpToolTable
function Get-McpToolTable {
    <#
    .SYNOPSIS
        The tool table: every core entry point this server exposes.
    .DESCRIPTION
        ReadOnly is a claim about the script, not a convenience. The three Test-*
        gates and the two reporters change nothing an operator could observe later;
        everything else writes configuration or deletes state.

        Destructive is narrower still: only Remove-DeploymentResource discards something that
        calling it again cannot bring back.
    .OUTPUTS
        [object[]]
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param()
    # No tool takes an argument. The entry points resolve their own scope from
    # the root set, and none of them declares a config-file parameter -- an
    # input advertised here that no script accepts is worse than none, because
    # eight of the ten have no [CmdletBinding()] and would absorb it into $args
    # and run against the default while the caller believed otherwise.
    $noArgs = '{"type":"object","properties":{}}'
    return @(
        @{ Name = 'yuruna_test_configuration'; Script = 'Test-DeploymentConfig.ps1'; ReadOnly = $true;  Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_test_configuration') }
        @{ Name = 'yuruna_test_requirement';   Script = 'Test-Requirement.ps1';   ReadOnly = $true;  Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_test_requirement') }
        @{ Name = 'yuruna_test_runtime';       Script = 'Test-Runtime.ps1';       ReadOnly = $true;  Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_test_runtime') }
        @{ Name = 'yuruna_system_diagnostic';  Script = 'Get-SystemDiagnostic.ps1'; ReadOnly = $true; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_system_diagnostic') }
        @{ Name = 'yuruna_dependency_version'; Script = 'Compare-DependencyVersion.ps1'; ReadOnly = $true; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_dependency_version') }
        @{ Name = 'yuruna_set_component';      Script = 'Publish-Component.ps1';      ReadOnly = $false; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_set_component') }
        @{ Name = 'yuruna_set_resource';       Script = 'Deploy-Resource.ps1';       ReadOnly = $false; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_set_resource') }
        @{ Name = 'yuruna_set_workload';       Script = 'Deploy-Workload.ps1';       ReadOnly = $false; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_set_workload') }
        @{ Name = 'yuruna_set_host_alias';     Script = 'Set-HostAlias.ps1';      ReadOnly = $false; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_set_host_alias') }
        @{ Name = 'yuruna_invoke_clear';       Script = 'Remove-DeploymentResource.ps1';       ReadOnly = $false; Destructive = $true; Schema = $noArgs
           Description = (Format-YurunaOperatorMessage -Key 'runner.mcp_yuruna_invoke_clear') }
    )
}

# --- REGION: ConvertTo-McpToolResult
function ConvertTo-McpToolResult {
    <#
    .SYNOPSIS
        Turns an entry point's run into the result a tool reports.
    .DESCRIPTION
        One place decides what "it worked" means, so the three different answers the
        entry points give cannot each grow their own reader.
    .OUTPUTS
        [hashtable]
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$Tool,
        [Parameter(Mandatory)][hashtable]$Run
    )
    $stdout = "$($Run.Stdout)"
    $stderr = "$($Run.Stderr)"

    # A top-level return can print False and still exit zero.
    # See https://yuruna.link/42e220c4-0019
    $lines   = @($stdout -split "`r?`n" | Where-Object { $_.Trim() })
    $verdict = if ($lines.Count) { $lines[-1].Trim() } else { '' }
    $boolVerdict = $verdict -match '^(True|False)$'

    # Answered before the per-tool arms. Those arms describe how each script
    # reports ITS OWN outcome, and one of them is "always ok, the problems are in
    # the report" -- correct for a run that happened, and a false pass for one
    # that was refused before it started.
    if ($Run.Refused) {
        return @{ ok = $false; exitCode = $Run.ExitCode; output = $stdout; stderr = $stderr
                  note = (Format-YurunaOperatorMessage -Key 'runner.mcp_refused'); noteCode = 'mcp_refused' }
    }

    switch ($Tool.Name) {
        'yuruna_test_runtime' {
            # No exit statement anywhere in the script: the verdict is the last
            # nonempty line it printed. Reading $LASTEXITCODE here would report
            # success for every run, including a failing one.
            $ok = $verdict -match '^(True|true)$'
            return @{ ok = $ok; verdict = $verdict; output = $stdout; stderr = $stderr
                      note = (Format-YurunaOperatorMessage -Key 'runner.mcp_runtime_verdict'); noteCode = 'mcp_runtime_verdict' }
        }
        'yuruna_system_diagnostic' {
            # Always exits 0. Saying "ok" off the exit code would report a host
            # with problems as healthy.
            return @{ ok = $true; output = $stdout; stderr = $stderr
                      note = (Format-YurunaOperatorMessage -Key 'runner.mcp_diagnostic_verdict'); noteCode = 'mcp_diagnostic_verdict' }
        }
        'yuruna_dependency_version' {
            # The one native JSON emitter: passed through rather than re-wrapped,
            # so a caller parses the same bytes the script produced.
            $parsed = $null
            try { $parsed = $stdout | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
            if ($null -ne $parsed) {
                # Exit 1 here means a pin has drifted, which is what the report
                # is FOR. It exists so a CI gate can fail a build on drift; a
                # caller that asked for the report got it, and calling that an
                # error would make "there are updates" indistinguishable from
                # "the report could not be produced".
                return @{ ok = $true; json = $parsed; exitCode = $Run.ExitCode; stderr = $stderr
                          note = (Format-YurunaOperatorMessage -Key 'runner.mcp_dependency_drift'); noteCode = 'mcp_dependency_drift' }
            }
            return @{ ok = ($Run.ExitCode -eq 0); output = $stdout; stderr = $stderr
                      note = (Format-YurunaOperatorMessage -Key 'runner.mcp_dependency_invalid_json'); noteCode = 'mcp_dependency_invalid_json' }
        }
        'yuruna_set_host_alias' {
            # Neither an exit statement nor a transcript. A thrown error is all
            # there is, and it lands on stderr.
            $ok = ($Run.ExitCode -eq 0) -and -not $stderr.Trim()
            return @{ ok = $ok; output = $stdout; stderr = $stderr
                      note = (Format-YurunaOperatorMessage -Key 'runner.mcp_host_alias_verdict'); noteCode = 'mcp_host_alias_verdict' }
        }
    }

    $ok = ($Run.ExitCode -eq 0)
    $result = @{ ok = $ok; exitCode = $Run.ExitCode; output = $stdout; stderr = $stderr }
    if ($boolVerdict -and $verdict -match '^False$') {
        $result['ok'] = $false
        $result['verdict'] = $verdict
        $result['note'] = Format-YurunaOperatorMessage -Key 'runner.mcp_false_verdict'
        $result['noteCode'] = 'mcp_false_verdict'
    }
    # The transcript pointer is a field the run carries, never a line recognized
    # in what it printed. Matching a word in rendered output makes that word a
    # wire format: it changes with the host's language and with any rewording,
    # and both changes look like a run that simply wrote no transcript.
    if ($Run.ExitCode -ne 0 -and "$($Run.TranscriptPath)") {
        $result['transcript'] = [string]$Run.TranscriptPath
    }
    return $result
}

# --- REGION: Invoke-McpMethod
function Invoke-McpMethod {
    <#
    .SYNOPSIS
        Answers one JSON-RPC request. Returns $null for a notification.
    .OUTPUTS
        [hashtable] or $null
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][object]$Request)

    $id = $Request.id
    # A notification has no id and takes no response at all -- not an empty one.
    if ($null -eq $id) { return $null }

    switch ($Request.method) {
        'initialize' {
            return @{ jsonrpc = '2.0'; id = $id; result = @{
                protocolVersion = $script:ProtocolVersion
                capabilities    = @{ tools = @{ listChanged = $false } }
                serverInfo      = @{ name = 'yuruna-core'; version = (Get-McpServerVersion) }
            } }
        }
        'ping' { return @{ jsonrpc = '2.0'; id = $id; result = @{} } }
        'tools/list' {
            $tools = @(Get-McpToolTable | Sort-Object { $_.Name } | ForEach-Object {
                @{
                    name        = $_.Name
                    description = $_.Description
                    inputSchema = ($_.Schema | ConvertFrom-Json)
                    annotations = @{
                        readOnlyHint    = [bool]$_.ReadOnly
                        destructiveHint = [bool]$_.Destructive
                        idempotentHint  = $false
                    }
                }
            })
            return @{ jsonrpc = '2.0'; id = $id; result = @{ tools = $tools } }
        }
        'tools/call' {
            $name = $Request.params.name
            $tool = @(Get-McpToolTable | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
            if (-not $tool) {
                return @{ jsonrpc = '2.0'; id = $id; error = @{ code = -32602; message = (Format-YurunaOperatorMessage -Key 'runner.mcp_unknown_tool' -Arguments @{ name = $name }) } }
            }
            $scriptArgs = @()
            if ($tool.Name -eq 'yuruna_dependency_version') { $scriptArgs += '-AsJson' }

            $run    = Invoke-McpEntryPoint -Script $tool.Script -ScriptArgument $scriptArgs
            $result = ConvertTo-McpToolResult -Tool $tool -Run $run
            return @{ jsonrpc = '2.0'; id = $id; result = @{
                isError = -not [bool]$result.ok
                content = @(@{ type = 'text'; text = ($result | ConvertTo-Json -Depth 12) })
            } }
        }
    }
    return @{ jsonrpc = '2.0'; id = $id; error = @{ code = -32601; message = (Format-YurunaOperatorMessage -Key 'runner.mcp_unknown_method' -Arguments @{ method = $Request.method }) } }
}

# --- REGION: Invoke-McpLoop
function Invoke-McpLoop {
    <#
    .SYNOPSIS
        Reads newline-delimited JSON-RPC from a reader and writes replies to stdout.
    .DESCRIPTION
        Separated from the process wiring so the golden tests drive the same loop
        the operator does, instead of a restatement of it.

        Nothing but a JSON-RPC frame may reach stdout: the client parses that stream
        and a stray Write-Host would corrupt the session. Diagnostics go to stderr.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][System.IO.TextReader]$Reader,
        [Parameter(Mandatory)][System.IO.TextWriter]$Writer
    )
    while ($null -ne ($line = $Reader.ReadLine())) {
        if (-not $line.Trim()) { continue }
        $request = $null
        try {
            $request = $line | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $Writer.WriteLine((@{ jsonrpc = '2.0'; error = @{ code = -32700; message = (Format-YurunaOperatorMessage -Key 'runner.mcp_invalid_json') } } | ConvertTo-Json -Compress -Depth 6))
            $Writer.Flush()
            continue
        }
        $response = $null
        try {
            $response = Invoke-McpMethod -Request $request
        } catch {
            $response = @{ jsonrpc = '2.0'; id = $request.id; error = @{ code = -32603; message = "$($_.Exception.Message)" } }
        }
        if ($null -ne $response) {
            $Writer.WriteLine(($response | ConvertTo-Json -Compress -Depth 20))
            $Writer.Flush()
        }
    }
}

# --- REGION: Serve MCP over stdio
# Dot-sourcing lets the suites exercise the loop without starting a server.
if ($env:YURUNA_MCP_SERVER_NO_RUN -eq '1') { return }

Invoke-McpLoop -Reader ([Console]::In) -Writer ([Console]::Out)
