<#PSScriptInfo
.VERSION 2026.12.18
.GUID 426a341c-7627-4ced-878b-96844d5d7165
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS Yuruna.Resource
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
# Loaded -Global so downstream modules and the parent shell can use
# New-YurunaResultManifest and Test-YurunaResultManifestOk on the values
# this module returns.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Result.psm1') -Global -Force
# New-YurunaTimestampedBackup: the shared timestamped-backup step, so the
# timestamp format cannot drift between the three publishers.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Common.psm1') -Global -Force
# --- REGION: https://yuruna.link/4220a755-0003
# Shared retry policy with the guest-side framework/automation/yuruna-retry.sh.
# -Global -Force, as for its two neighbors: a private copy would be re-exported
# by the Export-ModuleMember -Function * below and replace the importer's own.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Retry.psm1') -Global -Force
# The deployment phase ledger: a retry after a later phase failed reuses this
# phase's pass when its inputs and outputs are unchanged.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.DeploymentPhaseLedger.psm1') -Global -Force

$globalVariables = [ordered]@{}

# Tail size sized to capture a typical tofu Error block (header + 1-2
# frame lines + provider message) without flooding the test-runner log
# on a multi-screen warning dump. Full rationale:
# https://yuruna.link/42d69dfa-0035
$script:tofuStderrTailLines = 30

function Get-TofuStderrTail {
    [OutputType([string])]
    param([string] $tofuLogFile)
    if ([string]::IsNullOrEmpty($tofuLogFile) -or -Not (Test-Path -LiteralPath $tofuLogFile)) {
        return ""
    }
    $tail = Get-Content -LiteralPath $tofuLogFile -Tail $script:tofuStderrTailLines -ErrorAction SilentlyContinue
    if ($null -eq $tail) { return "" }
    return "`n--- tail of $tofuLogFile (last $script:tofuStderrTailLines lines) ---`n" + ($tail -join "`n")
}

function Save-ResourceOutput {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal manifest persistence; the publishing operation owns the mutation.')]
    [CmdletBinding()]
    param([string]$Path, [System.Collections.IDictionary]$Resources)

    # A partial apply must remain discoverable even when a process stops while
    # replacing its outputs. Keep the prior complete manifest until rename.
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporaryPath, (ConvertTo-Yaml $Resources), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporaryPath, $Path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }
    }
}

function Publish-ResourceListHelper {
    [OutputType([hashtable])]
    [CmdletBinding(PositionalBinding=$false)]
    param (
        [string] $ProjectRoot,
        [string] $ConfigSubfolder,
        [bool] $isInitialization
    )

    Write-Debug "     isInitialization: $isInitialization"
    # For each resource in resources.yml: copy template to .yuruna work folder,
    # apply variables, run tofu apply there (creates local .terraform that
    # tofu destroy will reuse).

    $resourcesFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.yml"
    if (-Not (Test-Path -Path $resourcesFile)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_b400ae75394f002b' -Arguments @{ resourcesFile = "$resourcesFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "File not found: $resourcesFile" -FailureClass 'config_error'); }
    $yaml = Read-YamlFile $resourcesFile

    if ($isInitialization) {
        $script:globalVariables = [ordered]@{}
        # runID is the configuration's identity: resource names carry it, so one
        # drawn again at every run made the second run create a second set of
        # resources beside the first, which nothing then managed or destroyed.
        # The value an earlier run recorded is kept.
        $recordedRunID = $null
        $recordedOutputFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.output.yml"
        if (Test-Path -LiteralPath $recordedOutputFile) {
            $recorded = Read-YamlFile $recordedOutputFile
            if ($recorded -is [System.Collections.IDictionary] -and $recorded['globalVariables'] -is [System.Collections.IDictionary] -and
                -not [string]::IsNullOrWhiteSpace([string]$recorded['globalVariables']['runID'])) {
                $recordedRunID = [string]$recorded['globalVariables']['runID']
            }
        }
        # Global variables are saved expanded after first time so resources.output
        # can reuse them.
        if ((-Not ($null -eq $yaml.globalVariables)) -and (-Not ($null -eq $yaml.globalVariables.Keys))) {
            $keys = @($yaml.globalVariables.Keys)
            foreach ($key in $keys) {
                $value = if ($key -ceq 'runID' -and $recordedRunID) {
                    Write-Verbose "resources.globalVariables[runID] keeps $recordedRunID, recorded by an earlier run."
                    $recordedRunID
                } else { $ExecutionContext.InvokeCommand.ExpandString($yaml.globalVariables[$key]) }
                Write-Debug "resources.globalVariables[$key] = $value"
                Set-Item -Path Env:$key -Value ${value}
                $yaml.globalVariables[$key] = $value
                $globalVariables.Add($key, $value)
            }
        }
    }
    else {
        $resourcesOutputFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.output.yml"
        $yamlExpanded = @{}
        if (Test-Path -LiteralPath $resourcesOutputFile) {
            $previousOutputs = Read-YamlFile $resourcesOutputFile
            if ($previousOutputs -isnot [System.Collections.IDictionary] -or $previousOutputs.Count -eq 0) {
                throw "Resource output manifest must be a nonempty mapping: $resourcesOutputFile"
            }
            foreach ($key in $previousOutputs.Keys) { $yamlExpanded[$key] = $previousOutputs[$key] }
        }
        $yamlExpanded['globalVariables'] = $globalVariables
        Save-ResourceOutput -Path $resourcesOutputFile -Resources $yamlExpanded
    }

    if ($null -eq $yaml.resources) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_1510c154a8ab2b3e' -Arguments @{ resourcesFile = "$resourcesFile" }); return (New-YurunaResultManifest -Success $true -Skipped $true); }
    foreach ($resource in $yaml.resources) {
        $resourceName = $resource['name']
        $resourceNameExpanded = $ExecutionContext.InvokeCommand.ExpandString($resourceName)
        Write-Verbose "$resourceName = $resourceNameExpanded"
        $resourceName = $resourceNameExpanded
        $resourceTemplate = $resource['template']
        if ([string]::IsNullOrEmpty($resourceName)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_8673902ca1f57300' -Arguments @{ resourcesFile = "$resourcesFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "Resource without name in file: $resourcesFile" -FailureClass 'config_error'); }
        # Empty template: just naming an already-existing resource
        if (![string]::IsNullOrEmpty($resourceTemplate)) {
            $templateFolder = Join-Path -Path $ProjectRoot -ChildPath "resources/$resourceTemplate" -ErrorAction SilentlyContinue
            if (($null -eq $templateFolder) -or (-Not (Test-Path -Path $templateFolder))) {
                $templateFolder = Join-Path -Path $yurunaRoot  -ChildPath "framework/deployment/resources/$resourceTemplate" -ErrorAction SilentlyContinue
                if (($null -eq $templateFolder) -or (-Not (Test-Path -Path $templateFolder))) {
                    Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_d227328570c74937' -Arguments @{ resourceTemplate = "$resourceTemplate"; resourcesFile = "$resourcesFile" });
                    return (New-YurunaResultManifest -Success $false -ErrorMessage "Resources template not found: $resourceTemplate (used in $resourcesFile)" -FailureClass 'config_error');
                }
            }
            # Every tofu call for the resource is bounded; commandTimeoutSeconds
            # on the resource, or in globalVariables, replaces the built-in
            # bound of each call, as it does for a component.
            $timeoutBound = Get-YurunaCommandTimeout -Call 'tofu init' -Entry $resource -GlobalVariables $yaml.globalVariables
            if (-not $timeoutBound.Valid) {
                return (New-YurunaResultManifest -Success $false -ErrorMessage "commandTimeoutSeconds must be an integer between 1 and 3600 (resource '$resourceName' in $resourcesFile)." -FailureClass 'config_error')
            }
            if ($isInitialization) {
                Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_8e17815082cb03cd' -Arguments @{ resourceName = "$resourceName"; templateFolder = "$templateFolder" })
            }
            else {
                Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_d7820c1435d6f83d' -Arguments @{ resourceName = "$resourceName"; templateFolder = "$templateFolder" })
            }
            # Atomic template refresh via a staging directory, so a cycle
            # never observes a half-applied template. Swap order, rollback,
            # the .workfolder.complete marker, the -ErrorAction Stop rule
            # and the tofu silent-cascade trap it guards against:
            # docs/architecture.md#atomic-resource-work-folder-staging
            $workFolderRoot = Join-Path -Path $ProjectRoot -ChildPath ".yuruna/$ConfigSubfolder/resources/$resourceName"
            $workFolderNew  = "$workFolderRoot.new"
            $workFolderOld  = "$workFolderRoot.old"
            # SIGKILL between the two swap moves leaves only <workFolder>.old
            # on disk and the rollback catch never runs; restoring here, before
            # any other staging step, keeps the next `tofu apply` from running
            # against a stateless folder and destroying live cloud resources.
            # Full signature: docs/architecture.md#atomic-resource-work-folder-staging
            if (-not (Test-Path -LiteralPath $workFolderRoot) -and (Test-Path -LiteralPath $workFolderOld)) {
                Write-Verbose "Deploy-Resource: recovering '$resourceName' from .old (prior-cycle SIGKILL between swap moves)."
                Move-Item -LiteralPath $workFolderOld -Destination $workFolderRoot -Force
            }
            # A folder that was initialized before -- a run again after a pass,
            # or after a failure -- is initialized again: tofu init is
            # idempotent, the plan is read-only and the apply changes only what
            # differs from the carried-over state. Refusing here made every
            # second run fail, and the advice to clear first destroyed the
            # resources it found.
            if (Test-Path -LiteralPath $workFolderNew) {
                Remove-Item -LiteralPath $workFolderNew -Recurse -Force
            }
            $null = New-Item -ItemType Directory -Force -Path $workFolderNew
            Copy-Item -Path "$templateFolder/*" -Destination $workFolderNew -Recurse -Container -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $workFolderRoot) {
                # Local state (including backups and named workspaces) is the
                # authority for already-created resources; templates cannot replace it.
                $stateNames = @(Get-ChildItem -LiteralPath $workFolderRoot -Force -Filter '*.tfstate*' -ErrorAction Stop | Select-Object -ExpandProperty Name)
                foreach ($carryOver in @('.terraform', '.terraform.lock.hcl', 'tofu.planfile') + $stateNames) {
                    $src = Join-Path -Path $workFolderRoot -ChildPath $carryOver
                    if (Test-Path -LiteralPath $src) {
                        Copy-Item -LiteralPath $src -Destination $workFolderNew -Recurse -Force -ErrorAction Stop
                    }
                }
                if (Test-Path -LiteralPath $workFolderOld) {
                    Remove-Item -LiteralPath $workFolderOld -Recurse -Force
                }
                Move-Item -LiteralPath $workFolderRoot -Destination $workFolderOld
                try {
                    Move-Item -LiteralPath $workFolderNew -Destination $workFolderRoot
                } catch {
                    Move-Item -LiteralPath $workFolderOld -Destination $workFolderRoot -Force
                    throw
                }
                Remove-Item -LiteralPath $workFolderOld -Recurse -Force -ErrorAction SilentlyContinue
            } else {
                Move-Item -LiteralPath $workFolderNew -Destination $workFolderRoot
            }
            $workFolder = Resolve-Path -Path $workFolderRoot
            # .workfolder.complete marker: proves staging+swap finished.
            # A watchdog kill before the marker write leaves either no
            # work folder or the previous cycle's unchanged copy --
            # never a half-applied template that tofu would silently
            # consume.
            $completeMarker = Join-Path -Path $workFolder -ChildPath '.workfolder.complete'
            Set-Content -LiteralPath $completeMarker -Value ([DateTime]::UtcNow.ToString('o')) -Encoding utf8NoBOM -ErrorAction Stop

            Set-Item -Path Env:resourceName -Value ${resourceName}
            $terraformVarsFile = Join-Path -Path $workFolder -ChildPath "terraform.tfvars.json"
            $legacyVarsFile = Join-Path $workFolder 'terraform.tfvars'
            if (Test-Path -LiteralPath $legacyVarsFile) { Remove-Item -LiteralPath $legacyVarsFile -Force -ErrorAction Stop }
            $resolvedTerraformVars = [ordered]@{}
            $terraformVars = [ordered]@{}
            foreach ($key in $globalVariables.Keys) {
                $value = $globalVariables[$key]
                $terraformVars[$key] = $value
                Set-Item -Path Env:$key -Value ${value}
            }
            if (-Not ($null -eq $resource.variables)) {
                foreach ($key in $resource.variables.Keys) {
                    $value = $resource.variables[$key]
                    $terraformVars[$key] = $value
                    Write-Verbose "resourceVariables[$key] = $value"
                    Set-Item -Path Env:$key -Value ${value}
                }
            }
            foreach ($key in $terraformVars.Keys) {
                $value = $terraformVars[$key]
                # Globals were expanded when read; only local overrides still
                # contain expressions. Expanding a resolved secret interprets its dollars.
                if ($null -ne $resource.variables -and $resource.variables.Contains($key)) {
                    $value = $ExecutionContext.InvokeCommand.ExpandString($value)
                }
                if ([string]::IsNullOrEmpty($value)) { Write-Debug "WARNING: empty value for $key" }
                $resolvedTerraformVars[$key] = [string]$value
                Set-Item -Path Env:$key -Value ${value}
            }
            [IO.File]::WriteAllText($terraformVarsFile, ($resolvedTerraformVars | ConvertTo-Json -Depth 32), [Text.UTF8Encoding]::new($false))
            Push-Location $workFolder -ErrorAction Stop
            try {

                # Per-resource tofu stderr/stdout log. Stable path so re-runs
                # overwrite -- the latest attempt is what matters.
                $tofuLogFile = Join-Path -Path $workFolder -ChildPath "tofu.stderr.log"
                Remove-Item -LiteralPath $tofuLogFile -Force -ErrorAction SilentlyContinue
                # Exit-code sidecar (tofu.rc) next to tofu.stderr.log so the
                # postmortem diagnostic's rc-scan resolves the tofu outcome; the
                # retry helper rewrites it on each init / apply / output pass.
                $tofuRcFile = Join-Path -Path $workFolder -ChildPath "tofu.rc"
                Remove-Item -LiteralPath $tofuRcFile -Force -ErrorAction SilentlyContinue

                # azurerm 4.x no longer inherits the subscription from the Azure
                # CLI's active context (az login + az account set): the provider
                # requires an explicit subscription_id or ARM_SUBSCRIPTION_ID and
                # otherwise fails at plan time. Derive it from the CLI context so
                # the documented az-login flow keeps working; an operator who
                # exports ARM_SUBSCRIPTION_ID beforehand takes precedence.
                if (($resourceTemplate -like 'azure/*') -and [string]::IsNullOrEmpty($env:ARM_SUBSCRIPTION_ID)) {
                    $azSubscriptionID = ''
                    $azOutcome = @{}
                    $azSeconds = (Get-YurunaCommandTimeout -Call 'az account' -Entry $resource -GlobalVariables $yaml.globalVariables).Seconds
                    try {
                        $azLines = @(Invoke-YurunaToolWithDeadline -Label 'az account show' -TimeoutSeconds $azSeconds -Outcome $azOutcome -ScriptBlock { & az account show --query id --output tsv 2>$null } 3>$null)
                        if (-not $azOutcome['TimedOut']) { $azSubscriptionID = [string]($azLines | Select-Object -First 1) }
                    } catch { $azSubscriptionID = '' }
                    if ([string]::IsNullOrWhiteSpace($azSubscriptionID)) {
                        Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_227db199c3c8f906')
                    }
                    else {
                        Set-Item -Path Env:ARM_SUBSCRIPTION_ID -Value $azSubscriptionID.Trim()
                        Write-Verbose "ARM_SUBSCRIPTION_ID derived from the Azure CLI active subscription."
                    }
                }

                Write-Debug "OpenTofu init"
                # --- REGION: https://yuruna.link/4220a755-0003
                # Shared Yuruna.Retry backoff; TF_PLUGIN_CACHE_DIR (set by
                # Publish-ResourceList before this helper runs) keeps every
                # later attempt off the network.
                # docs/architecture.md#shared-transient-failure-retry-policy
                $retryResult = Invoke-TofuInitWithRetry -ResourceName $resourceName -LogPath $tofuLogFile -RcFile $tofuRcFile -TimeoutSeconds $timeoutBound.Seconds
                if (-not $retryResult.Success) {
                    # A download tofu named failing is the cause; the registry
                    # hint is only a guess for an init that named none.
                    $fetchFailure = $retryResult.FetchFailure
                    $failure = if ($fetchFailure) {
                        Format-YurunaOperatorMessage -Key 'automation.tofu_init_fetch_failed' -Arguments @{ resourceName = "$resourceName"; attempts = "$($retryResult.Attempts)"; lastExit = "$($retryResult.LastExit)"; url = "$($fetchFailure.Url)"; reason = "$($fetchFailure.Error)"; tofuLogFile = "$tofuLogFile" }
                    } else {
                        Format-YurunaOperatorMessage -Key 'automation.operator_fa548dc8b72a02c6' -Arguments @{ resourceName = "$resourceName"; attempts = "$($retryResult.Attempts)"; lastExit = "$($retryResult.LastExit)"; tofuLogFile = "$tofuLogFile" }
                    }
                    $failure += (Get-TofuStderrTail $tofuLogFile)
                    # A call stopped at its deadline throws TimeoutException,
                    # which the phase reports as tool_timeout.
                    if ($retryResult.TimedOut) { throw [System.TimeoutException]::new($failure) }
                    throw $failure
                }

                Write-Debug "Executing tofu command from $workFolder"
                # --- REGION: https://yuruna.link/42d69dfa-0034
                $planFile = Join-Path -Path $workFolder -ChildPath "tofu.planfile"
                # tofu plan and the saved-planfile apply are safe to re-run on a
                # transient failure: plan is read-only, and a saved-planfile apply
                # re-applies the same plan. The refreshing-apply fallback is NOT --
                # it recomputes the plan, so a retry after a partial apply is not
                # safely idempotent and must fail loudly.
                $retryableTofu = $true
                $applyCall = 'tofu apply'
                if ($isInitialization) {
                    $resolvedCommand = "tofu plan -input=false -compact-warnings -out=`"$planFile`""
                    $applyCall = 'tofu plan'
                }
                else {
                    if (Test-Path -LiteralPath $planFile) {
                        $resolvedCommand = "tofu apply -input=false -auto-approve `"$planFile`""
                    }
                    else {
                        Write-Verbose "Planfile not found at $planFile; falling back to refreshing apply."
                        $resolvedCommand = "tofu apply -input=false -auto-approve"
                        $retryableTofu = $false
                    }
                }
                # See https://yuruna.link/4213a0b3-000f
                $dynExprCmd = Get-Command Invoke-DynamicExpression
                $transientTest = Get-Command Test-YurunaTransientFailure
                $applyBlock = { & $dynExprCmd -Command $resolvedCommand *>&1 }.GetNewClosure()
                $applyShouldRetry = {
                    param($info)
                    if (-not $retryableTofu) { return $false }
                    return [bool](& $transientTest -Output $info.Output)
                }.GetNewClosure()
                if (-not $isInitialization) {
                    # Apply can create resources before failing. Register ownership
                    # first, then replace this placeholder only after outputs succeed.
                    $yamlExpanded[$resourceName] = @{}
                    Save-ResourceOutput -Path $resourcesOutputFile -Resources $yamlExpanded
                }
                $applySeconds = (Get-YurunaCommandTimeout -Call $applyCall -Entry $resource -GlobalVariables $yaml.globalVariables).Seconds
                $applyRetry = Invoke-WithYurunaRetry -Label $resolvedCommand -ScriptBlock $applyBlock -LogPath $tofuLogFile -RcFile $tofuRcFile -ShouldRetry $applyShouldRetry -TimeoutSeconds $applySeconds
                $applyLog  = $applyRetry.LastOutput
                $applyExit = $applyRetry.LastExit
                $applyLog | ForEach-Object { Write-Verbose ([string]$_) }
                if ($applyExit -ne 0) {
                    $failure = (Format-YurunaOperatorMessage -Key 'automation.operator_fcd2c71f3eb5ddd2' -Arguments @{ resolvedCommand = "$resolvedCommand"; resourceName = "$resourceName"; applyExit = "$applyExit"; tofuLogFile = "$tofuLogFile" }) + (Get-TofuStderrTail $tofuLogFile)
                    if ($applyRetry.TimedOut) { throw [System.TimeoutException]::new($failure) }
                    throw $failure
                }

                if (-Not $isInitialization) {
                    # `tofu output -json` crosses the network too (remote state
                    # backends) and hits the same lock / 5xx transients, so retry
                    # it on the shared classifier. The retry helper merges streams
                    # with 2>&1, so filter out ErrorRecords (stderr) before the
                    # parse -- a stray warning line must not corrupt the JSON.
                    $outputShouldRetry = {
                        param($info)
                        return [bool](& $transientTest -Output $info.Output)
                    }.GetNewClosure()
                    $outputSeconds = (Get-YurunaCommandTimeout -Call 'tofu output' -Entry $resource -GlobalVariables $yaml.globalVariables).Seconds
                    $outputRetry = Invoke-WithYurunaRetry -Label (Format-YurunaOperatorMessage -Key 'automation.operator_e08ec6745a750a1d' -Arguments @{ resourceName = "$resourceName" }) -LogPath $tofuLogFile -RcFile $tofuRcFile -ShouldRetry $outputShouldRetry -ScriptBlock { & tofu output -json } -TimeoutSeconds $outputSeconds
                    $outputExit = $outputRetry.LastExit
                    $jsonOutput = (@($outputRetry.LastOutput) | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ }) -join "`n"
                    if ($outputExit -ne 0) {
                        $failure = (Format-YurunaOperatorMessage -Key 'automation.operator_f6bd22fdf471e472' -Arguments @{ resourceName = "$resourceName"; outputExit = "$outputExit"; tofuLogFile = "$tofuLogFile" }) + (Get-TofuStderrTail $tofuLogFile)
                        if ($outputRetry.TimedOut) { throw [System.TimeoutException]::new($failure) }
                        throw $failure
                    }
                    if ([string]::IsNullOrWhiteSpace($jsonOutput)) {
                        throw (Format-YurunaOperatorMessage -Key 'automation.operator_2c034a64269ac7d5' -Arguments @{ resourceName = "$resourceName"; templateFolder = "$templateFolder" })
                    }
                    $terraformYaml = $jsonOutput | ConvertFrom-Json
                    # --- REGION: https://yuruna.link/42d69dfa-0032
                    $propsList = @($terraformYaml.PSObject.Properties)
                    if ($propsList.Count -eq 0) {
                        throw ((Format-YurunaOperatorMessage -Key 'automation.operator_70a25bee43fda5e2' -Arguments @{ resourceName = "$resourceName"; templateFolder = "$templateFolder"; tofuLogFile = "$tofuLogFile" }) + (Get-TofuStderrTail $tofuLogFile))
                    }
                    $yamlExpanded[$resourceName] = $terraformYaml
                    Save-ResourceOutput -Path $resourcesOutputFile -Resources $yamlExpanded
                }
            }
            finally {
                Pop-Location
            }
        }
    }

    if (-Not $isInitialization) {
        if ((Get-Item $resourcesOutputFile).Length -gt 0) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_64dbb21dc24464dc' -Arguments @{ resourcesOutputFile = "$resourcesOutputFile" }); }
    }

    return (New-YurunaResultManifest -Success $true);
}

<#
.SYNOPSIS
    What a resources pass leaves behind for the deploy ledger: the hash of
    resources.output.yml and the work folders of the resources it holds
    outputs for.
#>
function Get-ResourceOutputEvidence {
    [OutputType([hashtable])]
    param([string]$ProjectRoot, [string]$ConfigSubfolder)
    $outputFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.output.yml"
    if (-not (Test-Path -LiteralPath $outputFile -PathType Leaf)) { return $null }
    $outputs = Read-YamlFile $outputFile
    $names = @()
    if ($outputs -is [System.Collections.IDictionary]) {
        # An empty mapping is the ownership placeholder of an apply that did
        # not finish; only resources with outputs have a state worth checking.
        $names = @($outputs.Keys | Where-Object { $_ -ne 'globalVariables' -and $outputs[$_] -is [System.Collections.IDictionary] -and $outputs[$_].Count -gt 0 } | ForEach-Object { [string]$_ })
    }
    return @{ outputSha256 = (Get-FileHash -LiteralPath $outputFile -Algorithm SHA256).Hash.ToLowerInvariant(); workFolders = $names }
}

<#
.SYNOPSIS
    $true while what a resources pass recorded is still in place: the same
    resources.output.yml, and each resource's completed work folder with its
    state (a local *.tfstate, or the backend record of a remote one).
#>
function Test-ResourceOutputPresent {
    [OutputType([bool])]
    param([string]$ProjectRoot, [string]$ConfigSubfolder, $Evidence)
    if ($Evidence -isnot [System.Collections.IDictionary] -or [string]::IsNullOrEmpty([string]$Evidence['outputSha256'])) { return $false }
    $outputFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.output.yml"
    if (-not (Test-Path -LiteralPath $outputFile -PathType Leaf)) { return $false }
    if ((Get-FileHash -LiteralPath $outputFile -Algorithm SHA256).Hash.ToLowerInvariant() -cne [string]$Evidence['outputSha256']) { return $false }
    foreach ($name in @($Evidence['workFolders'])) {
        if ([string]::IsNullOrEmpty([string]$name)) { continue }
        $folder = Join-Path -Path $ProjectRoot -ChildPath ".yuruna/$ConfigSubfolder/resources/$name"
        if (-not (Test-Path -LiteralPath (Join-Path $folder '.workfolder.complete') -PathType Leaf)) { return $false }
        $localState = @(Get-ChildItem -LiteralPath $folder -Filter '*.tfstate' -File -Force -ErrorAction SilentlyContinue)
        if ($localState.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $folder '.terraform/terraform.tfstate') -PathType Leaf)) { return $false }
    }
    return $true
}

<#
.SYNOPSIS
    Publish the resources of a configuration through the deployment phase ledger.
.DESCRIPTION
    The inputs are resources.yml and the project and framework template
    folders; a retry after a later phase failed reuses an earlier pass while
    they and its outputs are unchanged (Yuruna.DeploymentPhaseLedger). A tofu call
    stopped at its deadline ends the phase as tool_timeout.
#>
function Publish-ResourceList {
    [OutputType([hashtable])]
    param (
        $ProjectRoot,
        $ConfigSubfolder
    )
    $resolvedProjectRoot = [string]$ProjectRoot
    $resolvedConfigSubfolder = [string]$ConfigSubfolder
    $inputPath = [ordered]@{
        'config/resources.yml' = Join-Path -Path $resolvedProjectRoot -ChildPath "config/$resolvedConfigSubfolder/resources.yml"
        'project/resources'    = Join-Path -Path $resolvedProjectRoot -ChildPath 'resources'
        'framework/resources'  = Join-Path -Path "$yurunaRoot" -ChildPath 'framework/deployment/resources'
    }
    return (Invoke-YurunaDeployPhase -ProjectRoot $resolvedProjectRoot -ConfigSubfolder $resolvedConfigSubfolder -Phase 'resources' -InputPath $inputPath `
        -Operation { Invoke-ResourceListPublish $ProjectRoot $ConfigSubfolder } `
        -Evidence { Get-ResourceOutputEvidence -ProjectRoot $resolvedProjectRoot -ConfigSubfolder $resolvedConfigSubfolder } `
        -OutputTest { param($Evidence) Test-ResourceOutputPresent -ProjectRoot $resolvedProjectRoot -ConfigSubfolder $resolvedConfigSubfolder -Evidence $Evidence })
}

function Invoke-ResourceListPublish {
    [OutputType([hashtable])]
    param (
        $ProjectRoot,
        $ConfigSubfolder
    )

    $sw = [Diagnostics.Stopwatch]::StartNew()
    Write-Debug "---- Publishing Resources"
    # Two-pass tofu run; see
    # https://yuruna.link/42d69dfa-0034
    if (!(Confirm-ResourceList $ProjectRoot $ConfigSubfolder)) { return (New-YurunaResultManifest -Success $false -ErrorMessage "Confirm-ResourceList failed for $ProjectRoot / $ConfigSubfolder" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }

    # Unattended-mode signal: silences tofu's interactive hints and the
    # curses progress UI (the latter trips pwsh-on-Linux Write-Progress).
    Set-Item -Path Env:TF_IN_AUTOMATION -Value "1"

    # --- REGION: https://yuruna.link/42d69dfa-003c
    # On-disk provider cache shared across resources and cycles, so later
    # `tofu init` calls reuse already-fetched plugins instead of re-downloading
    # (survives the registry-5xx-burst class a per-attempt retry cannot).
    if (-not $env:TF_PLUGIN_CACHE_DIR) {
        $defaultPluginCache = Join-Path -Path $ProjectRoot -ChildPath ".yuruna/tofu-plugin-cache"
        $null = New-Item -ItemType Directory -Force -Path $defaultPluginCache -ErrorAction SilentlyContinue
        Set-Item -Path Env:TF_PLUGIN_CACHE_DIR -Value (Resolve-Path -LiteralPath $defaultPluginCache).Path
    }

    $resourcesFile = Join-Path -Path $ProjectRoot -ChildPath "config/$ConfigSubfolder/resources.yml"
    if (-Not (Test-Path -Path $resourcesFile)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_b400ae75394f002b' -Arguments @{ resourcesFile = "$resourcesFile" }); return (New-YurunaResultManifest -Success $false -ErrorMessage "File not found: $resourcesFile" -FailureClass 'config_error' -DurationMs $sw.ElapsedMilliseconds); }
    $workFolder = Join-Path -Path $ProjectRoot -ChildPath ".yuruna/$ConfigSubfolder/resources"
    $null = New-Item -ItemType Directory -Force -Path $workFolder -ErrorAction SilentlyContinue
    $workFolder = Resolve-Path -Path $workFolder
    New-YurunaTimestampedBackup -SourceFile $resourcesFile -WorkFolder $workFolder -Prefix 'resources'

    # Helper returns a result manifest -- branch on its .success key
    # (Test-YurunaResultManifestOk handles null/missing-key defensively).
    $initResult = Publish-ResourceListHelper -ProjectRoot $ProjectRoot -ConfigSubfolder $ConfigSubfolder -isInitialization $true
    if (Test-YurunaResultManifestOk $initResult) {
        $applyResult = Publish-ResourceListHelper -ProjectRoot $ProjectRoot -ConfigSubfolder $ConfigSubfolder -isInitialization $false
        # Preserve the helper's failureClass/errorMessage/exitCode but stamp
        # the outer wall-clock duration so the manifest reflects total work.
        $applyResult['durationMs'] = $sw.ElapsedMilliseconds
        return $applyResult
    }

    $initResult['durationMs'] = $sw.ElapsedMilliseconds
    return $initResult
}

Export-ModuleMember -Function * -Alias *
