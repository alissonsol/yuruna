<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42eaea7b-b54f-495c-bbdc-838c8758fced
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS Yuruna.Component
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

Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking
$yurunaRoot = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath "../..")
$validationModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Validation.psm1"
Import-Module -Name $validationModulePath
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath "Yuruna.DynamicExpression.psm1")
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Result.psm1') -Global -Force
# New-YurunaTimestampedBackup: the shared timestamped-backup step, so the
# timestamp format cannot drift between the three publishers.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Common.psm1') -Global -Force
# Set-ExpandedVariableHashtable + Set-ExpandedResourcesOutput live in
# Yuruna.VariableExpansion. Component passes -NoExpand because its
# layering happens at the YAML level -- ExpandString here would
# interpolate against whatever happens to be in env at the moment,
# which is exactly what the layered model is meant to avoid.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.VariableExpansion.psm1') -Global -Force
# Registry-login dispatch wiring for the component-push pipeline --
# see docs/authentication.md#component-registry-login.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Component.Registry.psm1') -Global -Force
# Protect-YurunaSecretText: the one redaction rule every deployment phase logs through.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Retry.psm1') -Global -Force
# The deployment phase ledger: a retry after the workloads phase failed reuses this
# phase's pass when its inputs are unchanged and its images are still pushed.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.DeploymentPhaseLedger.psm1') -Global -Force
Remove-Item Env:DOCKER_BUILDKIT -Force -ErrorAction SilentlyContinue

<#
.SYNOPSIS
    The image a successful docker push published, as <repository>@<digest>,
    read from the push's own output; $null when the output does not name both.
.DESCRIPTION
    docker push opens with "The push refers to repository [<repository>]" and
    ends with "<tag>: digest: sha256:<hex> size: <bytes>". A push through
    another tool, or output cut before either line, yields $null, and the
    phase is then never reused: nothing would show that the image is still
    there.
#>
function Get-ComponentPushedImage {
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $repository = [regex]::Matches($Text, 'The push refers to repository \[(?<repository>[^\]\s]+)\]')
    $digest = [regex]::Matches($Text, '(?m)^\S+: digest: (?<digest>sha256:[0-9a-f]{64}) size: \d+')
    if ($repository.Count -eq 0 -or $digest.Count -eq 0) { return $null }
    return ($repository[$repository.Count - 1].Groups['repository'].Value + '@' + $digest[$digest.Count - 1].Groups['digest'].Value)
}

<#
.SYNOPSIS
    $true when every image a components pass pushed still answers in its
    registry, by digest; any doubt -- no image recorded, no docker, a refusal,
    a call stopped at its bound -- is $false, and the phase runs.
.DESCRIPTION
    --insecure lets the probe reach a plain-HTTP registry such as the local
    one the examples run. It only decides whether a rebuild can be skipped;
    what the cluster pulls is unaffected.
#>
function Test-ComponentImagePresent {
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Reference)
    $references = @($Reference | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($references.Count -eq 0) { return $false }
    $seconds = (Get-YurunaCommandTimeout -Call 'image presence').Seconds
    foreach ($image in $references) {
        $outcome = @{}
        $global:LASTEXITCODE = 0
        try {
            $null = Invoke-YurunaToolWithDeadline -Label "docker manifest inspect $image" -TimeoutSeconds $seconds -Outcome $outcome -ScriptBlock { & docker manifest inspect --insecure $image *>&1 } 3>$null
        } catch {
            Write-Verbose "image presence probe for ${image}: $($_.Exception.Message)"
            return $false
        }
        if ($outcome['TimedOut'] -or $global:LASTEXITCODE -ne 0) { return $false }
    }
    return $true
}

<#
.SYNOPSIS
    Publish the components of a configuration through the deployment phase ledger.
.DESCRIPTION
    The inputs are components.yml, resources.output.yml and the project's
    components folder; a retry after the workloads phase failed reuses an
    earlier pass while they are unchanged and every image it pushed still
    answers in its registry (Yuruna.DeploymentPhaseLedger).
#>
function Publish-ComponentList {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        $ProjectRoot,
        $ConfigSubfolder
    )
    $resolvedProjectRoot = [string]$ProjectRoot
    $resolvedConfigSubfolder = [string]$ConfigSubfolder
    $pushedImage = [System.Collections.Generic.List[string]]::new()
    $inputPath = [ordered]@{
        'config/components.yml'       = Join-Path -Path $resolvedProjectRoot -ChildPath "config/$resolvedConfigSubfolder/components.yml"
        'config/resources.output.yml' = Join-Path -Path $resolvedProjectRoot -ChildPath "config/$resolvedConfigSubfolder/resources.output.yml"
        'project/components'          = Join-Path -Path $resolvedProjectRoot -ChildPath 'components'
    }
    return (Invoke-YurunaDeployPhase -ProjectRoot $resolvedProjectRoot -ConfigSubfolder $resolvedConfigSubfolder -Phase 'components' -InputPath $inputPath `
        -Operation { Invoke-ComponentListPublish -ProjectRoot $ProjectRoot -ConfigSubfolder $ConfigSubfolder -PushedImage $pushedImage } `
        -Evidence { @{ images = [string[]]@(if (-not $pushedImage.Contains('')) { $pushedImage }) } } `
        -OutputTest { param($Evidence) Test-ComponentImagePresent -Reference @($Evidence['images']) })
}

function Invoke-ComponentListPublish {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        $ProjectRoot,
        $ConfigSubfolder,
        # Receives each component's pushed image, or '' for a push whose image
        # could not be read from its output.
        [System.Collections.Generic.List[string]]$PushedImage = [System.Collections.Generic.List[string]]::new()
    )

    # --- REGION: https://yuruna.link/42d69dfa-003d
    # Split the inner script block's pipeline: hashtables become the manifest
    # (via $state, which the ForEach-Object child scope can mutate), and every
    # other line routes to the host via Out-Default so phase output
    # cannot array-wrap the manifest returned to callers.
    $state = @{ manifest = $null }
    & {
    param($ProjectRoot, $ConfigSubfolder, $PushedImage)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (!(Confirm-ComponentList $ProjectRoot $ConfigSubfolder)) { return (New-YurunaResultManifest -Success $false -ErrorMessage "Confirm-ComponentList failed for $ProjectRoot / $ConfigSubfolder" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
    Write-Debug "---- Publishing Components"
    # For each component: merge variables (resources global + resources.output
    # + component-level globals + component locals), run buildCommand from the
    # folder, then tag and push to the registry. Commands come from components.yml.

    $componentsFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/components.yml"
    if (-Not (Test-Path -Path $componentsFile)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_3b76598616520aa3' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "File not found: $componentsFile" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
    $componentsYaml = Read-YamlFile $componentsFile
    if ($null -eq $componentsYaml) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_ba98150f5b113567' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $true -Skipped $true -DurationMs $sw.ElapsedMilliseconds); }
    if ($null -eq $componentsYaml.components) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_ba98150f5b113567' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $true -Skipped $true -DurationMs $sw.ElapsedMilliseconds); }

    $workFolder = Join-Path -Path $ProjectRoot -ChildPath ".yuruna/$ConfigSubfolder/components"
    $null = New-Item -ItemType Directory -Force -Path $workFolder -ErrorAction SilentlyContinue
    $workFolder = Resolve-Path -Path $workFolder
    New-YurunaTimestampedBackup -SourceFile $componentsFile -WorkFolder $workFolder -Prefix 'components'

    $resourcesOutputFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.output.yml"
    $resourcesOutputYaml = $null
    if (Test-Path -Path $resourcesOutputFile) {
        $resourcesOutputYaml = Read-YamlFile $resourcesOutputFile
    }

    # Verbatim to env (-NoExpand): layering is done at the YAML level.
    Set-ExpandedResourcesOutput -ResourcesOutputYaml $resourcesOutputYaml -NoExpand
    Set-ExpandedVariableHashtable -Variables $componentsYaml.globalVariables -NoExpand

    $componentsPath = Join-Path -Path $ProjectRoot -ChildPath "components/"

    # Per-environment docker log and final-rc sidecar, truncated at the start of the run
    # so a re-run does not inherit stale output. docker.rc holds the LAST observed exit code.
    # See https://yuruna.link/42e568c8-000a
    $dockerLogFile = Join-Path -Path $workFolder -ChildPath "docker.stderr.log"
    $dockerRcFile  = Join-Path -Path $workFolder -ChildPath "docker.rc"
    Remove-Item -LiteralPath $dockerLogFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $dockerRcFile  -Force -ErrorAction SilentlyContinue

    function Protect-ComponentCommandText {
        param([string]$Text)
        return (Protect-YurunaSecretText -Text $Text)
    }

    # A phase stopped at commandTimeoutSeconds ends as tool_timeout, which the
    # host routes like a hang the step watchdog ends; one that failed on its own
    # ends as tool_failed.
    function Get-ComponentPhaseFailureClass {
        if ($phaseTail.timedOut) { return 'tool_timeout' }
        return 'tool_failed'
    }

    # The redacted end of the last phase's output, which decides whether a
    # failed build attempt is worth another (buildRetry), and whether that
    # phase was stopped at commandTimeoutSeconds.
    $phaseTail = @{ text = ''; timedOut = $false }

    function Invoke-ComponentCommand {
        # Each phase has its own supervised process so a stuck native child is
        # bounded without terminating the publisher. A private state sidecar
        # preserves environment changes made by PowerShell preprocessors.
        param([string]$Phase, [string]$Command, [switch]$Sensitive)
        $phaseWatch = [Diagnostics.Stopwatch]::StartNew()
        $phaseTail.text = ''
        $phaseTail.timedOut = $false
        $secrets = Get-YurunaSecretValue
        function Protect-ComponentText {
            param([string]$Text)
            return (Protect-YurunaSecretText -Text $Text -SecretValue $secrets)
        }
        function Write-ComponentRecord {
            param([string]$Text)
            $text = Protect-ComponentText $Text
            Add-Content -LiteralPath $dockerLogFile -Value $text -ErrorAction Stop
            Write-Information $text -InformationAction Continue
        }
        $loggedCommand = if ($Sensitive) { '<command withheld>' } else { Protect-ComponentText $Command }
        Write-ComponentRecord "== [$Phase] $loggedCommand == phase=begin utc=$([DateTime]::UtcNow.ToString('o')) timeoutSeconds=$commandTimeout"
        $native = $null
        $stateFolder = $null
        $rc = 1
        $outcome = 'launch_failed'
        $buffers = @{ stdout = ''; stderr = '' }
        try {
            $stateFolder = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-component-' + [guid]::NewGuid().ToString('N'))
            if ($IsWindows) {
                $null = [IO.Directory]::CreateDirectory($stateFolder)
                $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
                $acl = [Security.AccessControl.DirectorySecurity]::new()
                $acl.SetAccessRuleProtection($true, $false)
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
                Set-Acl -LiteralPath $stateFolder -AclObject $acl -ErrorAction Stop
            } else {
                $null = [IO.Directory]::CreateDirectory($stateFolder, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
            }
            $stateFile = Join-Path $stateFolder 'environment.json'
            $childScript = @'
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$global:LASTEXITCODE = 0
[Console]::Out.WriteLine("[command pid=$PID utc=$([DateTime]::UtcNow.ToString('o'))]")
$comparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
$initial = [Collections.Generic.Dictionary[string,string]]::new($comparer)
foreach ($entry in Get-ChildItem Env:) { $initial[$entry.Name] = $entry.Value }
$code = 1
try {
    & ([scriptblock]::Create($env:YURUNA_COMPONENT_COMMAND)) *>&1 | ForEach-Object { [Console]::Out.WriteLine([string]$_) }
    $code = $global:LASTEXITCODE
} catch {
    [Console]::Error.WriteLine($_.ToString())
} finally {
    $changed = [Collections.Generic.List[object]]::new()
    foreach ($entry in Get-ChildItem Env:) {
        if (-not $initial.ContainsKey($entry.Name) -or $initial[$entry.Name] -cne $entry.Value) { $changed.Add(@{ name = $entry.Name; value = $entry.Value }) }
        [void]$initial.Remove($entry.Name)
    }
    @{ changed = @($changed.ToArray()); removed = @($initial.Keys); location = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path } | ConvertTo-Json -Depth 3 -Compress |
        Set-Content -LiteralPath $env:YURUNA_COMPONENT_STATE -Encoding utf8 -ErrorAction Stop
}
exit $code
'@
            function Write-ComponentOutput {
                param([string]$Text)
                if (-not $Text) { return }
                Add-Content -LiteralPath $dockerLogFile -Value $Text -NoNewline -ErrorAction Stop
                $phaseTail.text += $Text
                if ($phaseTail.text.Length -gt 16384) { $phaseTail.text = $phaseTail.text.Substring($phaseTail.text.Length - 16384) }
                $message = [Management.Automation.HostInformationMessage]::new()
                $message.Message = $Text
                $message.NoNewLine = $true
                Write-Information $message -InformationAction Continue
            }
            function Send-ComponentOutput {
                param([string]$Stream, [switch]$Final)
                $text = $buffers[$Stream]
                if (-not $text) { return }
                # Keep only a suffix that could become a secret after the next
                # read. This also protects partial credentials at a capture cap.
                $hold = 0
                foreach ($secret in $secrets) {
                    for ($length = [Math]::Min($text.Length, $secret.Length - 1); $length -gt $hold; $length--) {
                        if ($text.EndsWith($secret.Substring(0, $length), [StringComparison]::Ordinal)) { $hold = $length; break }
                    }
                }
                $emit = if ($Final) { $text.Length } else { $text.Length - $hold }
                $masked = [bool[]]::new($emit)
                foreach ($secret in $secrets) {
                    $offset = 0
                    while ($offset -lt $text.Length) {
                        $index = $text.IndexOf($secret, $offset, [StringComparison]::Ordinal)
                        if ($index -lt 0 -or $index -ge $emit) { break }
                        [Array]::Fill[bool]($masked, $true, $index, [Math]::Min($secret.Length, $emit - $index))
                        $offset = $index + 1
                    }
                }
                if ($Final -and $hold -gt 0) { [Array]::Fill[bool]($masked, $true, $text.Length - $hold, $hold) }
                $safe = [Text.StringBuilder]::new()
                $insideSecret = $false
                for ($offset = 0; $offset -lt $emit; $offset++) {
                    if ($masked[$offset]) {
                        if (-not $insideSecret) { [void]$safe.Append('<redacted>') }
                        $insideSecret = $true
                    } else {
                        [void]$safe.Append($text[$offset])
                        $insideSecret = $false
                    }
                }
                Write-ComponentOutput $safe.ToString()
                $buffers[$Stream] = $text.Substring($emit)
            }
            $handler = {
                param($Chunk, $Stream)
                $buffers[$Stream] += $Chunk
                Send-ComponentOutput -Stream $Stream
            }
            $native = Invoke-BoundedNativeCommand -FilePath (Get-PwshApplicationPath) `
                -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $childScript) `
                -WorkingDirectory $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path -TimeoutSeconds $commandTimeout `
                -Environment @{ YURUNA_COMPONENT_COMMAND = $Command; YURUNA_COMPONENT_STATE = $stateFile } `
                -MaxCapturedChars 1048576 -OutputHandler $handler
            $rc = $native.ExitCode
            # Only a kill issued at the cap counts. A drain that did not finish
            # (a read fault, or a descendant holding the pipes after the tool
            # exited) did not stop the tool, so it stays a tool failure.
            $phaseTail.timedOut = [bool]$native.TimedOut
            $outcome = if (-not $native.Started) { 'launch_failed' } elseif ($native.KillFailed) { 'kill_failed' } elseif ($native.TimedOut) { 'timed_out' } elseif ($native.DrainTimedOut) { 'drain_incomplete' } else { 'completed' }
            foreach ($stream in 'stdout', 'stderr') {
                Send-ComponentOutput -Stream $stream -Final
            }
            if ($native.OutputTruncated) { Write-ComponentRecord '[output truncated at 1048576 characters per stream]' }
            if ($native.OutputHandlerError) { throw "Component evidence writer failed: $($native.OutputHandlerError)" }
            if ($native.StartError) { Write-ComponentRecord "[launch error] $($native.StartError)" }
            if ($native.Started -and -not $native.TimedOut -and -not $native.DrainTimedOut) {
                if (-not (Test-Path -LiteralPath $stateFile) -or (Get-Item -LiteralPath $stateFile).Length -gt 1048576) {
                    throw 'Component environment state is missing or exceeds its bound.'
                }
                $environmentState = Get-Content -Raw -LiteralPath $stateFile | ConvertFrom-Json -AsHashtable
                foreach ($name in $environmentState.removed) { [Environment]::SetEnvironmentVariable($name, $null) }
                foreach ($entry in $environmentState.changed) { [Environment]::SetEnvironmentVariable($entry.name, $entry.value) }
                Set-Location -LiteralPath $environmentState.location -ErrorAction Stop
            }
            if ($native.DrainTimedOut -or $native.KillFailed) { $rc = 124 }
        } catch {
            $rc = 1
            if ($outcome -eq 'completed') { $outcome = 'evidence_failed' }
            Write-ComponentRecord "[phase error] $($_.Exception.Message)"
        } finally {
            $processID = if ($native) { $native.ProcessID } else { 0 }
            $killFailed = if ($native) { $native.KillFailed } else { $false }
            try {
                Write-ComponentRecord "`n== [$Phase] phase=end utc=$([DateTime]::UtcNow.ToString('o')) pid=$processID exit=$rc outcome=$outcome killFailed=$killFailed elapsedMs=$($phaseWatch.ElapsedMilliseconds) =="
            } finally {
                try { Set-Content -LiteralPath $dockerRcFile -Value $rc -NoNewline }
                finally {
                    if ($stateFolder) { Remove-Item -LiteralPath $stateFolder -Recurse -Force -ErrorAction SilentlyContinue }
                    $global:LASTEXITCODE = $rc
                }
            }
        }
    }

    foreach ($component in $componentsYaml.components) {
        $commandTimeout = 600
        $configuredTimeout = if ($component.Contains('commandTimeoutSeconds')) { $component['commandTimeoutSeconds'] } else { $componentsYaml.globalVariables['commandTimeoutSeconds'] }
        if ($null -ne $configuredTimeout -and (-not [int]::TryParse([string]$configuredTimeout, [ref]$commandTimeout) -or $commandTimeout -lt 1 -or $commandTimeout -gt 3600)) {
            return (New-YurunaResultManifest -Success $false -ErrorMessage 'commandTimeoutSeconds must be an integer between 1 and 3600.' -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds)
        }
        $buildAttempts = 1
        $configuredAttempts = if ($component.Contains('buildRetry')) { $component['buildRetry'] } else { $componentsYaml.globalVariables['buildRetry'] }
        if ($null -ne $configuredAttempts -and (-not [int]::TryParse([string]$configuredAttempts, [ref]$buildAttempts) -or $buildAttempts -lt 1 -or $buildAttempts -gt 10)) {
            return (New-YurunaResultManifest -Success $false -ErrorMessage 'buildRetry must be an integer between 1 and 10.' -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds)
        }
        $projectName = $component['project']
        if ([string]::IsNullOrEmpty($projectName)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_c6903487e18366b6' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "component.project cannot be null or empty in file: $componentsFile" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
        $projectNameExpanded = $ExecutionContext.InvokeCommand.ExpandString($projectName)
        Write-Verbose "$projectName = $projectNameExpanded"
        $projectName = $projectNameExpanded
        Set-Item -Path Env:projectName -Value ${projectName}
        $buildPath = $component['buildPath']
        if ([string]::IsNullOrEmpty($buildPath)) {
            $buildPath = $projectName;
        }
        $buildPath = $ExecutionContext.InvokeCommand.ExpandString($buildPath)

        $buildFolder = Resolve-Path -Path (Join-Path -Path $ProjectRoot -ChildPath "components/$buildPath")
        if (-Not (Test-Path -Path $buildFolder)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_22827d1698f66f24' -Arguments @{ buildFolder = "$buildFolder"; componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "Components folder not found: $buildFolder (used in $componentsFile)" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
        Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_337741d0b21e8f43' -Arguments @{ projectName = "$projectName"; buildFolder = "$buildFolder" })

        # No string expansion for the components script here; values are
        # layered in order: resources globals, resources.output, components
        # globals, component locals. Each layer is also pushed to env via
        # the helper's per-key Set-Item.
        $componentVars = [ordered]@{}
        Set-ExpandedResourcesOutput -ResourcesOutputYaml $resourcesOutputYaml -Sink $componentVars -NoExpand
        Set-ExpandedVariableHashtable -Variables $componentsYaml.globalVariables -Sink $componentVars -NoExpand
        Set-ExpandedVariableHashtable -Variables $component.variables -Sink $componentVars -NoExpand

        $buildCommand = $component['buildCommand']
        if ([string]::IsNullOrEmpty($buildCommand)) { $buildCommand = $componentsYaml.globalVariables['buildCommand'] }
        if ([string]::IsNullOrEmpty($buildCommand)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_1277101be3303544' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "buildCommand cannot be null or empty in $componentsFile (both globalVariables and component level)" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }

        $dockerfile = Join-Path -Path $buildFolder -ChildPath "Dockerfile"
        if (-Not (Test-Path -Path $dockerfile)) { $dockerfile = Join-Path -Path $buildFolder -ChildPath "dockerfile"; }
        if (-Not (Test-Path -Path $dockerfile)) { $dockerfile = Join-Path -Path $buildFolder -ChildPath "$projectName-dockerfile"; }
        if (-Not (Test-Path -Path $dockerfile)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_4d056a8f44de93c4' -Arguments @{ buildFolder = "$buildFolder" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "Missing dockerfile in folder: $buildFolder" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }

        $componentVars['project'] = $projectName
        $componentVars['buildPath'] = $buildPath
        $componentVars['dockerfile'] = $dockerfile
        foreach ($key in $componentVars.Keys) {
            $value = $componentVars[$key]
            if ([string]::IsNullOrEmpty($value)) { Write-Debug "WARNING: empty value for $key" }
            Set-Item -Path Env:$key -Value ${value}
            Write-Debug (Protect-ComponentCommandText "$projectName[Env:$key] is $(Get-Content -Path Env:$key)")
        }

        Push-Location $componentsPath -ErrorAction Stop
        try {
        $preProcessor = $componentVars['preProcessor']
        if ([string]::IsNullOrEmpty($preProcessor)) { $preProcessor = $componentsYaml.globalVariables['preProcessor'] }
        if (-Not ([string]::IsNullOrEmpty($preProcessor))) {
            $executionCommand = $ExecutionContext.InvokeCommand.ExpandString($preProcessor)
        $displayCommand = Protect-ComponentCommandText $executionCommand
            Write-Information "preProcessor: $displayCommand"
            Invoke-ComponentCommand -Phase "preProcessor[$projectName]" -Command $executionCommand
            if (-Not (0 -eq $LASTEXITCODE)) {
                Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_69144d64953b7a98' -Arguments @{ lastExitCode = "$LASTEXITCODE"; executionCommand = "$displayCommand" })
                # A non-zero tool exit is a failure: report success=$false so a
                # consumer keying on `success` (Complete-YurunaRun, diagnostics)
                # catches it. The exit code + failureClass carry the triage
                # detail. Deriving success from the ambient $ErrorActionPreference
                # instead would let a failed build/tag/push masquerade as a pass
                # at the framework defaults (EAP stays 'Continue').
                return (New-YurunaResultManifest -Success $false -ErrorMessage "preProcessor[$projectName] exit ${LASTEXITCODE}: $displayCommand" -FailureClass (Get-ComponentPhaseFailureClass) -ExitCode $LASTEXITCODE -DurationMs $sw.ElapsedMilliseconds);
            }
        }

        $executionCommand = $ExecutionContext.InvokeCommand.ExpandString($buildCommand)
        $displayCommand = Protect-ComponentCommandText $executionCommand
        Write-Debug "Build: $displayCommand"
        if ($buildAttempts -gt 1) {
            # See https://yuruna.link/42e568c8-000c
            # Another attempt only while the failed one's output names a passing
            # fault (a registry or proxy that dropped the connection); a compile
            # error fails at once. Each attempt is its own phase section of
            # docker.stderr.log.
            $buildRun = Invoke-WithYurunaRetry -Label "build[$projectName]" -MaxAttempts $buildAttempts `
                -ScriptBlock { Invoke-ComponentCommand -Phase "build[$projectName]" -Command $executionCommand } `
                -ShouldRetry { param($info) $null = $info; Test-YurunaTransientFailure -Output $phaseTail.text }
            $global:LASTEXITCODE = [int]$buildRun.LastExit
        } else {
            Invoke-ComponentCommand -Phase "build[$projectName]" -Command $executionCommand
        }
        if (-Not (0 -eq $LASTEXITCODE)) {
            Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_04b616b009d4b902' -Arguments @{ lastExitCode = "$LASTEXITCODE"; executionCommand = "$displayCommand" })
            return (New-YurunaResultManifest -Success $false -ErrorMessage "build[$projectName] exit ${LASTEXITCODE}: $displayCommand" -FailureClass (Get-ComponentPhaseFailureClass) -ExitCode $LASTEXITCODE -DurationMs $sw.ElapsedMilliseconds);
        }

        $postProcessor = $componentVars['postProcessor']
        if ([string]::IsNullOrEmpty($postProcessor)) { $postProcessor = $componentsYaml.globalVariables['postProcessor'] }
        if (-Not ([string]::IsNullOrEmpty($postProcessor))) {
            $executionCommand = $ExecutionContext.InvokeCommand.ExpandString($postProcessor)
        $displayCommand = Protect-ComponentCommandText $executionCommand
            Write-Information "postProcessor: $displayCommand"
            Invoke-ComponentCommand -Phase "postProcessor[$projectName]" -Command $executionCommand
            if (-Not (0 -eq $LASTEXITCODE)) {
                Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_1976f6226f942cc8' -Arguments @{ lastExitCode = "$LASTEXITCODE"; executionCommand = "$displayCommand" })
                return (New-YurunaResultManifest -Success $false -ErrorMessage "postProcessor[$projectName] exit ${LASTEXITCODE}: $displayCommand" -FailureClass (Get-ComponentPhaseFailureClass) -ExitCode $LASTEXITCODE -DurationMs $sw.ElapsedMilliseconds);
            }
        }
        }
        finally {
            Pop-Location
        }

        $tagCommand = $component['tagCommand']
        if ([string]::IsNullOrEmpty($tagCommand)) { $tagCommand = $componentsYaml.globalVariables['tagCommand']; }
        if ([string]::IsNullOrEmpty($tagCommand)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_564abb9d3abeae2e' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "tagCommand cannot be null or empty in $componentsFile (both globalVariables and component level)" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
        $pushCommand = $component['pushCommand']
        if ([string]::IsNullOrEmpty($pushCommand)) { $pushCommand = $componentsYaml.globalVariables['pushCommand']; }
        if ([string]::IsNullOrEmpty($pushCommand)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_59d1126624ee215b' -Arguments @{ componentsFile = "$componentsFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "pushCommand cannot be null or empty in $componentsFile (both globalVariables and component level)" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
        $executionCommand = $ExecutionContext.InvokeCommand.ExpandString($tagCommand)
        $displayCommand = Protect-ComponentCommandText $executionCommand
        Write-Debug "Tag: $displayCommand"
        Invoke-ComponentCommand -Phase "tag[$projectName]" -Command $executionCommand
        if (-Not (0 -eq $LASTEXITCODE)) {
            Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_134bb283b64fa9b9' -Arguments @{ lastExitCode = "$LASTEXITCODE"; executionCommand = "$displayCommand" })
            return (New-YurunaResultManifest -Success $false -ErrorMessage "tag[$projectName] exit ${LASTEXITCODE}: $displayCommand" -FailureClass (Get-ComponentPhaseFailureClass) -ExitCode $LASTEXITCODE -DurationMs $sw.ElapsedMilliseconds);
        }

        # Registry login dispatched through Yuruna.Component.Registry
        # (Azure ACR, ECR, GAR, Docker Hub, generic). $null means "no
        # provider matched or this provider opted out" -- silently skip
        # the phase and let the operator's pre-existing docker
        # credential helper handle the push.
        $registryLocation = $([Environment]::GetEnvironmentVariable("${env:registryName}.registryLocation"))
        $loginCommand = Resolve-ComponentRegistryLogin -RegistryLocation $registryLocation
        if ($loginCommand) {
            # Providers leave credential environment references intact for the
            # PowerShell pipeline; interpolating them into source both executes
            # secret text as code and exposes it through command diagnostics.
            $executionCommand = "$loginCommand *>&1"
            Invoke-ComponentCommand -Phase "registryLogin[$projectName]" -Command $executionCommand -Sensitive | Write-Verbose
            if (-Not (0 -eq $LASTEXITCODE)) {
                Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_0966db03993b9bcb' -Arguments @{ lastExitCode = "$LASTEXITCODE"; executionCommand = '<command withheld>' })
                return (New-YurunaResultManifest -Success $false -ErrorMessage "registryLogin[$projectName] exit ${LASTEXITCODE}: <command withheld>" -FailureClass (Get-ComponentPhaseFailureClass) -ExitCode $LASTEXITCODE -DurationMs $sw.ElapsedMilliseconds);
            }
        }

        $executionCommand = $ExecutionContext.InvokeCommand.ExpandString($pushCommand)
        $displayCommand = Protect-ComponentCommandText $executionCommand
        Write-Debug "Push: $displayCommand"
        Invoke-ComponentCommand -Phase "push[$projectName]" -Command $executionCommand
        if (-Not (0 -eq $LASTEXITCODE)) {
            Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_a15f59ef0d1479f4' -Arguments @{ lastExitCode = "$LASTEXITCODE"; executionCommand = "$displayCommand" })
            return (New-YurunaResultManifest -Success $false -ErrorMessage "push[$projectName] exit ${LASTEXITCODE}: $displayCommand" -FailureClass (Get-ComponentPhaseFailureClass) -ExitCode $LASTEXITCODE -DurationMs $sw.ElapsedMilliseconds);
        }
        $PushedImage.Add([string](Get-ComponentPushedImage -Text $phaseTail.text))
    }

    return (New-YurunaResultManifest -Success $true -DurationMs $sw.ElapsedMilliseconds);

    } $ProjectRoot $ConfigSubfolder $PushedImage | ForEach-Object {
        if ($_ -is [System.Collections.IDictionary]) {
            $state.manifest = $_
        }
        else {
            $_ | Out-Default
        }
    }

    if ($null -eq $state.manifest) {
        return (New-YurunaResultManifest -Success $false -ErrorMessage 'Publish-ComponentList produced no manifest' -FailureClass 'unknown')
    }
    return $state.manifest
}

Export-ModuleMember -Function * -Alias *
