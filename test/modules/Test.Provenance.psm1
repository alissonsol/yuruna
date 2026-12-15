<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42abeebb-d197-4906-b1e6-91cfd0f2576a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking

<#
.SYNOPSIS
    Reads a two-line image metadata file written by Initialize-GuestImage.ps1.
.DESCRIPTION
    Each Initialize-GuestImage.ps1 writes a companion .txt next to the base image with:
      line 1: the ORIGINAL filename (as downloaded -- e.g. ubuntu-24.04.4-desktop-amd64.iso)
      line 2: the source URL the file was fetched from
    These feed two consumers:
      * New-GuestVM.ps1 -- emits a Provenance: line (or a warning) right after
        "Creating VM '...' using image: ..." so the transcript carries an
        audit-trail hint about where the ISO came from.
      * Start-TestRunner -- seeds each guest entry in status.json with
        provenance{Filename,Url}, letting the UI swap the card title from
        the generic "guest.ubuntu.server.24" to the actual ISO filename.
    The sidecar path is computed by swapping the image extension for .txt.
.PARAMETER BaseImagePath
    Full path to the base image (e.g. .iso / .vhdx / .qcow2). The companion
    sidecar path is derived from this by swapping the extension to .txt.
.OUTPUTS
    [hashtable] with fields:
      ProvenancePath (string), FileExists (bool), Filename (string), Url (string)
    Filename/Url are trimmed. The display URL excludes user information,
    query parameters and fragments. Absent lines surface as empty strings.
#>
function Get-BaseImageProvenance {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$BaseImagePath
    )
    $provenancePath = [System.IO.Path]::ChangeExtension($BaseImagePath, '.txt')
    $result = @{
        ProvenancePath = $provenancePath
        FileExists     = $false
        Filename       = ''
        Url            = ''
    }
    if (Test-Path -LiteralPath $provenancePath) {
        $result.FileExists = $true
        $lines = @(Get-Content -LiteralPath $provenancePath -ErrorAction SilentlyContinue)
        if ($lines.Count -ge 1 -and $null -ne $lines[0]) { $result.Filename = "$($lines[0])".Trim() }
        if ($lines.Count -ge 2 -and $null -ne $lines[1]) {
            # Keep the original sidecar local. Both status and the transcript
            # need the artifact path, never credentials or a signed query.
            $result.Url = "$($lines[1])".Trim() -replace '[?#].*$', '' -replace '(?<=://)[^/]*@', ''
        }
    }
    return $result
}

<#
.SYNOPSIS
    Emits a Provenance: / warning line based on the sidecar at $BaseImagePath.
.DESCRIPTION
    Three observable outcomes, matching the spec:
      * sidecar missing           -> Write-Warning "base image provenance file not present"
      * sidecar present, URL blank-> Write-Warning "base image provenance not present"
      * URL present               -> Write-Output  "Provenance: <url>"
    Intended to be called from each host/guest New-GuestVM.ps1 immediately after
    the "Creating VM '...' using image: ..." line so the audit-trail hint
    appears next to the image reference in the transcript.
#>
function Write-BaseImageProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseImagePath
    )
    $p = Get-BaseImageProvenance -BaseImagePath $BaseImagePath
    if (-not $p.FileExists) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_979392b3d7430581')
        return
    }
    if ([string]::IsNullOrWhiteSpace($p.Url)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ef4f353ea68ef975')
        return
    }
    # Write-Information (not Write-Verbose) so the base-image URL lands in
    # the cycle's transcript at the default logLevel. The "we cycled
    # against version X of the base image" audit trail is what an
    # autonomous remediator (and the human reviewing a notification)
    # need to correlate a failure with an upstream image rev -- gating
    # that behind -Verbose hides the only durable link.
    Write-Information "Provenance: $($p.Url)" -InformationAction Continue
}

Export-ModuleMember -Function Get-BaseImageProvenance, Write-BaseImageProvenance
