<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42633ca0-2c76-450c-a1f8-ca4342cfa81e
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

# Clones the source context's user, cluster, and context entries into ~/.kube/config under the destinationContext name.

param (
    [string]$SourceContext=$null,
    [string]$DestinationContext=$null
)

Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking
$global:DebugPreference = "Continue"
$global:VerbosePreference = "Continue"

if ([string]::IsNullOrEmpty($SourceContext)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_44307ca3abfeb77b'); return $false; }
if ([string]::IsNullOrEmpty($DestinationContext)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_08d7d3525b3a0f99'); return $false; }

$yurunaRoot = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath "../..")
Write-Information "yuruna_root: $yurunaRoot"
Write-Information "sourceContext: $SourceContext"
Write-Information "destinationContext: $DestinationContext"

$modulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Yaml.psm1"
Import-Module -Name $modulePath

$currentConfig =  Resolve-Path -Path "~/.kube/config"
if (-Not (Test-Path -Path $currentConfig)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_afe1f122a5fe1eda' -Arguments @{ currentConfig = "$currentConfig" }); return $false; }
if ((Get-Item $currentConfig).Length -eq 0) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_196fa0e4f293a074' -Arguments @{ currentConfig = "$currentConfig" }); return $false; }

kubectl config unset contexts.$DestinationContext *>&1 | Write-Verbose

# Capture originalContext and KUBECONFIG before any mutation: use-context confirms
# sourceContext exists before the config is changed, and the finally below can then
# restore both even on an early-return path that aborts before KUBECONFIG is
# overwritten.
$originalContext = kubectl config current-context
$originalKubeConfig = (Test-Path Env:KUBECONFIG) ? $env:KUBECONFIG : $null
$tempFile = $null
kubectl config use-context $SourceContext *>&1 | Write-Verbose

# Restore both the kube context and the KUBECONFIG env var in a finally so
# every early-return failure path leaves the operator's shell on the context
# and KUBECONFIG it started with. Bare try/finally with NO catch so message-
# prefix control-flow markers still propagate to any caller.
try {
    if ($LASTEXITCODE -ne 0) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_ff01fa82ff0150ac' -Arguments @{ lastExitCode = "$LASTEXITCODE"; sourceContext = "$SourceContext" }); return $false; }
    $currentContext = kubectl config current-context
    if ($currentContext -ne $SourceContext) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_88d94868c16da4b7' -Arguments @{ sourceContext = "$SourceContext" }); return $false; }

    # --minify narrows the kubectl view to a single user/cluster/context,
    # so index 0 is always the source entry being renamed below.
    Write-Debug "`n==== ********* Copying context '$SourceContext' to '$DestinationContext' ************** =======";
    $yamlContent = $(kubectl config view --minify --raw=true -o yaml)
    if ($LASTEXITCODE -ne 0) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_dcf3166a7dd19f7f' -Arguments @{ lastExitCode = "$LASTEXITCODE"; sourceContext = "$SourceContext" }); return $false; }
    $yaml = ConvertFrom-YamlContent $yamlContent
    $yaml.users[0].name = $DestinationContext
    $yaml.clusters[0].name = $DestinationContext
    $yaml.contexts[0].name = $DestinationContext
    $yaml.contexts[0].context.cluster = $DestinationContext
    $yaml.contexts[0].context.user = $DestinationContext

    $tempFile = New-TemporaryFile
    Add-Content -Path $tempFile.FullName -Value $(ConvertTo-Yaml $yaml)

    $kubeConfig = "${currentConfig}:${tempFile}"
    if ($IsWindows) { $kubeConfig = "${currentConfig};${tempFile}"; }
    Write-Verbose "KUBECONFIG: $kubeConfig"
    Set-Item -Path Env:KUBECONFIG -Value $kubeConfig
    $combinedConfig = "${HOME}/.kube/config.yuruna"
    Remove-Item -Path $combinedConfig -Force -ErrorAction SilentlyContinue
    kubectl config view --flatten >> $combinedConfig
    # Partial output before a kubectl failure would still pass the
    # downstream file-exists/non-empty checks and clobber ~/.kube/config
    # on Move-Item, so a non-zero exit here MUST short-circuit.
    if ($LASTEXITCODE -ne 0) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_4bcda64ddc713b3c' -Arguments @{ lastExitCode = "$LASTEXITCODE" }); return $false; }

    if (-Not (Test-Path -Path $combinedConfig)) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_2f89b400662cacb4' -Arguments @{ currentConfig = "$currentConfig" }); return $false; }
    if ((Get-Item $combinedConfig).Length -eq 0) { Write-Information (Format-YurunaOperatorMessage -Key 'automation.operator_2f89b400662cacb4' -Arguments @{ currentConfig = "$currentConfig" }); return $false; }

    Move-Item -Path $combinedConfig -Destination $currentConfig -Force
}
finally {
    # The kubectl failure return above, and any throw, skip the success path.
    if ($tempFile) { Remove-Item -LiteralPath $tempFile.FullName -Force -ErrorAction SilentlyContinue }
    if ($null -ne $originalKubeConfig) {
        Set-Item -Path Env:KUBECONFIG -Value $originalKubeConfig
    } else {
        Remove-Item -Path Env:KUBECONFIG -ErrorAction SilentlyContinue
    }
    kubectl config use-context $originalContext *>&1 | Write-Verbose
}
