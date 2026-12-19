<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a70b09-faec-4f05-9d24-b07e35b3f8f3
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna state-file atomic-write sidecar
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.StateFile.psm1') -DisableNameChecking

Export-ModuleMember -Function Write-YurunaStateFile, Write-YurunaStateFileJson
