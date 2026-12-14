<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42f0a42c-b27f-4bec-ab95-98fd930ad13d
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test lock single-flight host-operation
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.SingleFlightLock.psm1') -DisableNameChecking

Export-ModuleMember -Function Enter-YurunaSingleFlightLock, Exit-YurunaSingleFlightLock, Read-YurunaSingleFlightLockMetadata, Clear-YurunaSingleFlightLock, Get-YurunaSingleFlightLockState, Test-YurunaSingleFlightLockOwned, Get-YurunaLockRank, Get-YurunaSingleFlightLockQualification
