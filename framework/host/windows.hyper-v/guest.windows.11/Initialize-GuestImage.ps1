<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a337f9-dcb7-4dfa-9c51-9ddba462035e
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

<#
.SYNOPSIS
    Stages the Windows 11 install ISO for Hyper-V.

.DESCRIPTION
    The ISO goes to the host's configured VHD folder. The staged ISO already
    there or in the default Hyper-V folder, or a Win11*.iso there that
    matches the host architecture, is used; otherwise a download agent that
    holds the media serves it, or else Fido fetches it. Failing both, this
    script prints manual-download instructions and exits non-zero until the
    operator drops the ISO at the expected path. An unelevated run prints
    the same instructions. See https://yuruna.link/42ec97cd-0005
#>

# --- REGION: Log level from environment
# Reuse the caller's log module so an in-process fetch preserves its state.
Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$_logLevelMod = Join-Path $PSScriptRoot '../../../runner/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }

# --- REGION: Failure records
# See https://yuruna.link/42820e91-000a
# Record named failures before they reach the runner.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.HostProvision.psm1') -DisableNameChecking

# --- REGION: Platform guard
if (-not $IsWindows) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_5c41679836569594') -ErrorAction Continue
    exit 1
}

# --- REGION: Host architecture
# See https://yuruna.link/42e220c4-0003
# Use native OS architecture even when the current PowerShell process is emulated.
switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
    'X64' {
        $hostArch        = 'amd64'
        $fidoArch        = 'x64'
        $downloadPageUrl = "https://www.microsoft.com/en-us/software-download/windows11"
        $editionChoice   = 'Windows 11 (multi-edition ISO for x64 devices)'
        $downloadButton  = '64-bit Download'
    }
    'Arm64' {
        $hostArch        = 'arm64'
        $fidoArch        = 'arm64'
        $downloadPageUrl = "https://www.microsoft.com/en-us/software-download/windows11arm64"
        $editionChoice   = 'Windows 11 (multi-edition ISO for ARM64 devices)'
        $downloadButton  = 'ARM64 Download'
    }
    default {
        $message = Format-YurunaOperatorMessage -Key 'host.operator_1f5a3a41f93d6b9f' -Arguments @{ osArchitecture = "$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" }
        Write-YurunaProvisionResult -Kind unsupported -Message $message
        Write-Error $message -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Configuration
$baseImageName      = "host.windows.hyper-v.guest.windows.11"
$defaultDownloadDir = "C:\ProgramData\Microsoft\Windows\Virtual Hard Disks"

# --- REGION: https://yuruna.link/429f3d06-008c
$fidoUrl        = "https://raw.githubusercontent.com/pbatard/Fido/v1.72/Fido.ps1"
$fidoSha256     = "89a26b4a8be2721e610ba3f563ec44024e6cf7975938ee5b61d624d2bfbf4643"
$languageFilter = "English"

# Discard stale checkout copies. Execute only the verified per-run download.
Remove-Item -LiteralPath (Join-Path $PSScriptRoot 'Fido.ps1') -Force -ErrorAction SilentlyContinue

function Show-ManualDownloadInstruction {
    param([string]$TargetPath, [string]$TargetDir)
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_9a9f6a0905ffda91')
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_f7c147d8352a58c6')
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_9ce492cf22a68e03' -Arguments @{ downloadPageUrl = "$downloadPageUrl" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_fb4cd0846e3495d1' -Arguments @{ editionChoice = "$editionChoice" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_8256d85c6ffcd2b9')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_dee4cbb914cf0c9d')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a8aa4c0e64d394c3')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c0e6cc13a1e7926a' -Arguments @{ downloadButton = "$downloadButton" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_074cbbcc4c6229ae' -Arguments @{ targetPath = "$TargetPath" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_f43df01203b35f3d' -Arguments @{ targetDir = "$TargetDir" })
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_5a63a9ecfe4b9fc7')
}

Write-Output ""
Write-Output "== Windows 11 ISO =="

# Resolve the active Hyper-V storage root before accepting any existing ISO.
$defaultBaseFile = Join-Path $defaultDownloadDir "$baseImageName.iso"

# --- REGION: Elevation check
# See https://yuruna.link/42e220c4-0003
# Unelevated calls print the same manual-download guidance as the test runner.
if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_3e3de8bf7b8f6ba1')
    $message = Format-YurunaOperatorMessage -Key 'host.operator_93759b73418bf09d' -Arguments @{ defaultDownloadDir = "$defaultDownloadDir" }
    Write-Warning $message
    Show-ManualDownloadInstruction -TargetPath $defaultBaseFile -TargetDir $defaultDownloadDir
    Write-YurunaProvisionResult -Kind unsupported -Message $message
    exit 1
}

# --- REGION: Resolve the image directory
try {
    $downloadDir = (Get-VMHost -ErrorAction Stop).VirtualHardDiskPath
} catch {
    $message = Format-YurunaOperatorMessage -Key 'host.operator_5874e8355455ba51' -Arguments @{ message = "$($_.Exception.Message)" }
    Write-YurunaProvisionResult -Kind unsupported -Message $message
    Write-Warning $message
    exit 1
}
$baseImageFile = Join-Path $downloadDir "$baseImageName.iso"

Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e30f6e2006f710fa' -Arguments @{ downloadDir = "$downloadDir" })
if (!(Test-Path -Path $downloadDir)) {
    $message = Format-YurunaOperatorMessage -Key 'host.operator_c9c60711aada785b' -Arguments @{ downloadDir = "$downloadDir" }
    Write-Warning $message
    Show-ManualDownloadInstruction -TargetPath $baseImageFile -TargetDir $downloadDir
    Write-YurunaProvisionResult -Kind unsupported -Message $message
    exit 1
}

# --- REGION: Import host modules
# Publish-YurunaBaseImage verifies the swap before writing the origin record.
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -DisableNameChecking

# --- REGION: Seek the base image
if (-not (Test-Path -LiteralPath $baseImageFile) -and $downloadDir -ne $defaultDownloadDir -and
    (Test-Path -LiteralPath $defaultBaseFile)) {
    Copy-Item -LiteralPath $defaultBaseFile -Destination $baseImageFile -ErrorAction Stop
}
if (Test-Path -LiteralPath $baseImageFile) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_b8484d0c8d0f00c6')
    Write-Output "  File: $baseImageFile"
    exit 0
}

# --- REGION: https://yuruna.link/42e220c4-0003
# Require ARM media on ARM64; reject ARM-labeled media on AMD64 before adoption.
$adoptArchPattern = if ($hostArch -eq 'arm64') { '(?i)arm' } else { '(?i)^(?!.*arm).+' }
$existingIso = Get-ChildItem -Path $downloadDir -Filter "Win11*.iso" -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match $adoptArchPattern } |
    Select-Object -First 1
if ($existingIso) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_3a7a4395e08fe54e' -Arguments @{ hostArch = "$hostArch"; fullName = "$($existingIso.FullName)" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e7d3ecc0c4541317' -Arguments @{ baseImageFile = "$baseImageFile" })
    $previousFile = Join-Path $downloadDir "$baseImageName.previous.iso"
    $existingIsoOriginalPath = $existingIso.FullName
    try {
        $keptPrevious = Publish-YurunaBaseImage -DownloadFile $existingIsoOriginalPath -BaseImageFile $baseImageFile -PreviousFile $previousFile -ExpectedSize $existingIso.Length -Confirm:$false
    } catch {
        $message = Format-YurunaOperatorMessage -Key 'host.base_image_publish_failed' -Arguments @{ baseImageFile = "$baseImageFile"; message = "$($_.Exception.Message)" }
        Write-YurunaProvisionResult -Kind tool -Message $message
        Write-Error $message -ErrorAction Continue
        exit 1
    }
    if ($keptPrevious) {
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_05027812540d620c' -Arguments @{ previousFile = "$previousFile" })
    }
    $baseImageOrigin = Join-Path $downloadDir "$baseImageName.txt"
    Set-Content -Path $baseImageOrigin -Value @($existingIso.Name, [System.Uri]::new($existingIsoOriginalPath).AbsoluteUri)
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_69295e2d532ea585' -Arguments @{ baseImageOrigin = "$baseImageOrigin" })
    Write-Output "Done: $baseImageFile"
    exit 0
}

# --- REGION: Try the download agent
# See https://yuruna.link/42ec97cd-0005
$windowsRefused = $false
$resolverDetail = ''
$agentManualFolder = ''
$agentIsoServed = $false
$agentStagingFile = Join-Path $downloadDir "downloaded.iso"
# The host driver carries the download agent client. This script has no other
# reason to load a driver, so the import is guarded: a driver that cannot load
# is a host with no agent, not a failed image fetch.
if (-not (Get-Command -Name Resolve-DownloadAgentEndpoint -ErrorAction SilentlyContinue)) {
    try {
        Import-Module -Name (Join-Path (Split-Path -Parent $PSScriptRoot) "modules/Yuruna.Host.psm1") -Force -ErrorAction Stop
    } catch {
        Write-Verbose "Host driver did not load ($($_.Exception.Message)); no download agent will be consulted."
    }
}
if ((Get-Command -Name Resolve-DownloadAgentEndpoint -ErrorAction SilentlyContinue) -and
    (Get-Command -Name Request-DownloadAgentImage -ErrorAction SilentlyContinue)) {
    $agentProbe = Invoke-DownloadAgentFirst -HostPlatform 'windows.hyper-v' -ImageKey 'guest.windows.11' -Arch $hostArch `
        -StagingPath $agentStagingFile -ExpectedFilenamePattern $adoptArchPattern
    $agentBaseUrl = $agentProbe.BaseUrl
    $agentResult = $agentProbe.Result
    if ($agentResult -and $agentResult.outcome -eq 'downloaded') {
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_22010fb874c3c316' -Arguments @{ agentBaseUrl = "$agentBaseUrl"; filename = "$($agentResult.filename)"; agentStagingFile = "$agentStagingFile" })
        $previousFile = Join-Path $downloadDir "$baseImageName.previous.iso"
        try {
            $stagedSize = (Get-Item -LiteralPath $agentStagingFile -ErrorAction Stop).Length
            $keptPrevious = Publish-YurunaBaseImage -DownloadFile $agentStagingFile -BaseImageFile $baseImageFile -PreviousFile $previousFile -ExpectedSize $stagedSize -Confirm:$false
        } catch {
            $message = Format-YurunaOperatorMessage -Key 'host.base_image_publish_failed' -Arguments @{ baseImageFile = "$baseImageFile"; message = "$($_.Exception.Message)" }
            Write-YurunaProvisionResult -Kind tool -Message $message
            Write-Error $message -ErrorAction Continue
            exit 1
        }
        if ($keptPrevious) {
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_98c81fc58f9efc47' -Arguments @{ previousFile = "$previousFile" })
        }
        # Match the two-line filename and URL sidecar from local adoption.
        $baseImageOrigin = Join-Path $downloadDir "$baseImageName.txt"
        Set-Content -Path $baseImageOrigin -Value @([string]$agentResult.filename, $downloadPageUrl)
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_69295e2d532ea585' -Arguments @{ baseImageOrigin = "$baseImageOrigin" })
        Write-Output ""
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d30e8fed9b87e70b' -Arguments @{ baseImageFile = "$baseImageFile" })
        $agentIsoServed = $true
    } elseif ($agentResult -and $agentResult.outcome -eq 'failed') {
        $detail = if ($agentResult.error -and $agentResult.error -notmatch '://|[?#\p{C}]') { ": $($agentResult.error)" } else { '' }
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_bd4076d09a36eec5' -Arguments @{ agentBaseUrl = "$agentBaseUrl"; detail = "$detail" })
    } elseif ($agentResult) {
        $windowsRefused = [bool]$agentResult['windowsRefused']
        $agentManualFolder = [string]$agentResult['manualFallbackFolder']
        Write-Verbose "Download agent at $agentBaseUrl answered '$($agentResult.outcome)'."
    }
}
if ($agentIsoServed) { exit 0 }
if ($windowsRefused) {
    Show-ManualDownloadInstruction -TargetPath $baseImageFile -TargetDir $downloadDir
    $message = Get-WindowsImageMediaMessage -Arch $hostArch -Page $downloadPageUrl -File $baseImageFile `
        -ManualFolder $agentManualFolder -Refused
    Write-Warning $message
    Write-YurunaProvisionResult -Kind media -Message $message
    exit 1
}

# --- REGION: Try Fido (automated)
Write-Output ""
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a652e6111719f172')
# See https://yuruna.link/42e220c4-0003
# Clean up the private copy in finally, including on early success.
$fidoWork   = Join-Path ([System.IO.Path]::GetTempPath()) ('yuruna-fido-' + [Guid]::NewGuid().ToString('N'))
$fidoScript = Join-Path $fidoWork "Fido.ps1"
$downloadUrl  = $null
$downloadFile = $null

try {
    New-Item -ItemType Directory -Path $fidoWork -Force -ErrorAction Stop | Out-Null
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_389e41379c7ea679')
    Write-Output "  URL: $fidoUrl"
    Invoke-WebRequest -Uri $fidoUrl -OutFile $fidoScript -UseBasicParsing -ErrorAction Stop
    Unblock-File $fidoScript
    # Verify the pinned Fido.ps1 before running it; a hash mismatch means the
    # tagged content changed or the fetch was tampered, so fall back to the
    # manual download (caught below) instead of executing unverified code.
    $fidoActual = (Get-FileHash -LiteralPath $fidoScript -Algorithm SHA256).Hash
    if ($fidoActual -ine $fidoSha256) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.host_dd6d74db4a58cc9d' -Arguments @{ fidoSha256 = "$fidoSha256"; fidoActual = "$fidoActual" })
    }
    Write-Output "  Done."

    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_bcc868d6b0c7f0f3')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_6959d402ef57f18d' -Arguments @{ languageFilter = "$languageFilter"; fidoArch = "$fidoArch" })
    # -PlatformArch skips Fido's slow WMI CPU autodetection and keeps this
    # invocation the verbatim mirror of the download agent's, which needs
    # the parameter because Get-CimInstance does not exist off Windows.
    $resolved = @(& $fidoScript -Win 11 -Lang $languageFilter -Arch $fidoArch -PlatformArch $fidoArch -GetUrl 6>&1)
    $windowsRefused = $LASTEXITCODE -eq 3 -and ($resolved -join ' ') -match 'Sentinel marked this request as rejected'
    $downloadUrl = $resolved | Where-Object { $_ -is [string] -and $_ -match '^https://\S+$' } | Select-Object -First 1

    if (-not $downloadUrl) {
        if ($LASTEXITCODE) { $resolverDetail = "Fido $LASTEXITCODE" }
        throw (Format-YurunaOperatorMessage -Key 'exceptions.host_3229f8d0887eda42')
    }
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_1e8fd043e8ea6df3' -Arguments @{ downloadUrl = "$downloadPageUrl" })

    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_71da54de194597d7')
    $downloadFile = Join-Path $downloadDir "downloaded.iso"
    Remove-Item $downloadFile -Force -ErrorAction SilentlyContinue
    Write-Output "  Destination: $downloadFile"
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_26d58e13fc858352')

    # --- REGION: Download the image
    # See https://yuruna.link/42e220c4-0003
    # A partial transfer can resume while the signed URL remains valid.
    $saveCmd = Get-Command -Name Save-CachedHttpUri -ErrorAction SilentlyContinue
    if (-not $saveCmd) {
        Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.HostDownload.psm1') -DisableNameChecking -ErrorAction Stop
        $saveCmd = Get-Command -Name Save-CachedHttpUri -ErrorAction Stop
    }
    & $saveCmd -Uri $downloadUrl -OutFile $downloadFile

    if (-not (Test-Path $downloadFile)) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.host_870df3a8573355af')
    }

    $fileSize = (Get-Item $downloadFile).Length
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_efabc01383fdbdc6' -Arguments @{ gB = "$([math]::Round($fileSize / 1GB, 2))" })
    if ($fileSize -lt 1GB) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.host_88e5a12c10f16189')
    }

    # --- REGION: Preserve previous and finalize
    $previousFile = Join-Path $downloadDir "$baseImageName.previous.iso"
    if (Publish-YurunaBaseImage -DownloadFile $downloadFile -BaseImageFile $baseImageFile -PreviousFile $previousFile -ExpectedSize $fileSize -Confirm:$false) {
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_98c81fc58f9efc47' -Arguments @{ previousFile = "$previousFile" })
    }
    $baseImageOrigin = Join-Path $downloadDir "$baseImageName.txt"
    $originalName = [System.IO.Path]::GetFileName(([System.Uri]$downloadUrl).LocalPath)
    Set-Content -Path $baseImageOrigin -Value @($originalName, $downloadPageUrl)
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_69295e2d532ea585' -Arguments @{ baseImageOrigin = "$baseImageOrigin" })
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d30e8fed9b87e70b' -Arguments @{ baseImageFile = "$baseImageFile" })
    exit 0

} catch {
    if (-not $resolverDetail) { $resolverDetail = $_.Exception.GetType().Name }
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_a1f938bc4fb29457' -Arguments @{ value = $_.Exception.GetType().Name })
    Write-Output ""
    if ($downloadFile -and (Test-Path $downloadFile)) {
        Remove-Item $downloadFile -Force -ErrorAction SilentlyContinue
    }
} finally {
    Remove-Item -LiteralPath $fidoWork -Recurse -Force -ErrorAction SilentlyContinue
}

# --- REGION: Fallback: manual download instructions
Show-ManualDownloadInstruction -TargetPath $baseImageFile -TargetDir $downloadDir
# --- REGION: Completion
# Only the operator can supply the ISO now, so no retry of this stage helps.
$message = Get-WindowsImageMediaMessage -Arch $hostArch -Page $downloadPageUrl -File $baseImageFile `
    -ManualFolder $agentManualFolder -ResolverDetail $resolverDetail -Refused:$windowsRefused
Write-Warning $message
Write-YurunaProvisionResult -Kind media -Message $message
exit 1
