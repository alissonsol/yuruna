<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42311ffa-42b0-4315-961e-121394721d42
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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
    A developer toolset for cross-cloud Kubernetes-based applications.

    .DESCRIPTION
    A developer toolset for cross-cloud Kubernetes-based applications.

    .PARAMETER Operation
    Valid operations: resources, components, workloads, validate, requirements, clear.

    .PARAMETER ProjectRoot
    Base folder for the operations.

    .PARAMETER ConfigSubfolder
    Configuration subfolder.

    .PARAMETER LogLevel
    One of Error|Warning|Information|Verbose|Debug. Each level shows
    itself + all higher-priority streams (Error highest). Default 'Error'.

    .INPUTS
    Template files.

    .OUTPUTS
    Helper application output.

    .EXAMPLE
    C:\PS> Invoke-Yuruna.ps1 resources website localhost
    Deploys resources using OpenTofu as helper.

    .EXAMPLE
    C:\PS> Invoke-Yuruna.ps1 components website localhost
    Build and push components to registry.

    .EXAMPLE
    C:\PS> Invoke-Yuruna.ps1 workloads website localhost
    Deploy workloads using Helm as helper.

    .LINK
    Online version: https://yuruna.com
#>

param (
    [string]$Operation=$null,
    [string]$ProjectRoot=$null,
    [string]$ConfigSubfolder=$null,
    [ValidateSet('Error','Warning','Information','Verbose','Debug', IgnoreCase = $true)]
    [string]$LogLevel='Error'
)

# --- REGION: Log level
# See https://yuruna.link/42e220c4-0019
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Yuruna.LogLevel.psm1') -Global -Force
Set-YurunaLogLevel -LogLevel $LogLevel

# --- REGION: Resolve roots
# See https://yuruna.link/42e220c4-0019
$roots = Resolve-YurunaRootSet -ScriptRoot $PSScriptRoot -ProjectRoot $ProjectRoot -ConfigSubfolder $ConfigSubfolder
if (-not $roots) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_36db573bfe1ac885') -WarningAction Continue
    exit 1
}
$yurunaRoot = $roots.YurunaRoot
$ProjectRoot = $roots.ProjectRoot
# --- REGION: Transcript path
# See https://yuruna.link/42e220c4-0019
$transcriptFileName = Resolve-YurunaTranscriptPath
# --- REGION: Import operation modules
Get-Module Yuruna.* | Remove-Module *>&1 | Write-Verbose
$requirementsModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Requirement.psm1"
$clearModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Clear.psm1"
$validationModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Validation.psm1"
$resourcesModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Resource.psm1"
$componentsModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Component.psm1"
$workloadsModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Workload.psm1"
Import-Module -Name $requirementsModulePath -Force
Import-Module -Name $clearModulePath -Force
Import-Module -Name $validationModulePath -Force
Import-Module -Name $resourcesModulePath -Force
Import-Module -Name $componentsModulePath -Force
Import-Module -Name $workloadsModulePath -Force

# --- REGION: Run operation
# The harness starts and stops the transcript, so an operation that throws
# still ends it and still reports a result: a manifest for the deploy phases,
# a false result for the yes-or-no ones. The usage text stays outside it:
# output inside the harness is the operation's result.
$result = $false
if ($Operation -in @('requirements', 'clear', 'validate', 'resources', 'components', 'workloads')) {
    $booleanOperation = $Operation -in @('requirements', 'clear', 'validate')
    $result = Invoke-YurunaEntryPoint -TranscriptFile $transcriptFileName -BooleanResult:$booleanOperation -Operation {
        switch -Exact ($Operation)
        {
            'requirements' { Confirm-RequirementList }
            'clear' { Clear-Configuration $ProjectRoot $ConfigSubfolder }
            'validate' { Confirm-Configuration $ProjectRoot $ConfigSubfolder }
            'resources' { Publish-ResourceList $ProjectRoot $ConfigSubfolder }
            'components' { Publish-ComponentList $ProjectRoot $ConfigSubfolder }
            'workloads' { Publish-WorkloadList $ProjectRoot $ConfigSubfolder }
        }
    }
}
else {
    $null = Start-Transcript $transcriptFileName
    Write-Output (Format-YurunaOperatorMessage -Key 'automation.operator_f4f81454232e5a55');
    Write-Output (Format-YurunaOperatorMessage -Key 'automation.operator_26f9c3d0c529d327');
    Write-Output (Format-YurunaOperatorMessage -Key 'automation.operator_bb12775978dc7d56');
    Write-Output (Format-YurunaOperatorMessage -Key 'automation.operator_5b2ea4673a88ff6f');
    Write-Output (Format-YurunaOperatorMessage -Key 'automation.operator_e0765f1e2dfb2c75');
    Write-Output (Format-YurunaOperatorMessage -Key 'automation.operator_8cc3b54d17ecd066');
    $null = Stop-Transcript
}

# --- REGION: Completion
# See https://yuruna.link/42e220c4-0019
$isOk = $false
if ($result -is [hashtable] -or $result -is [System.Collections.IDictionary]) {
    $isOk = (Test-YurunaResultManifestOk $result)
}
else {
    $isOk = [bool]$result
}
if (-Not $isOk) {
    if ($result -is [hashtable] -or $result -is [System.Collections.IDictionary]) {
        Complete-YurunaRun -Result $result -TranscriptFile $transcriptFileName
    }
    else {
        Write-Output (Get-Content -LiteralPath $transcriptFileName)
        Write-Output $result
    }
    # See https://yuruna.link/42e220c4-0019
    exit 1
}
else {
    Write-Debug "`n-- See transcript with command: Write-Output `$(Get-Content -Path $transcriptFileName)"
}
