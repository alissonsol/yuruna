<#PSScriptInfo
.VERSION 2026.12.18
.GUID 425b1941-f370-4155-9842-47cbe6837b47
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

<#
.SYNOPSIS
    Install Yuruna on a Windows host with Hyper-V.
.DESCRIPTION
    Keep this file in 7-bit ASCII without a byte order mark (BOM).
    In PowerShell 5.1, `irm | iex` reads each byte.
    A BOM or a non-ASCII character can stop the script at line 1
    before PowerShell reads the parameters.
#>

# See https://yuruna.link/429fb30b
[CmdletBinding()]
param(
    [string]$YurunaDir    = (Join-Path $HOME 'git/yuruna'),
    [string]$YurunaRepo   = 'https://github.com/alissonsol/yuruna.git',
    [string]$YurunaBranch = 'main',
    # --- REGION: https://yuruna.link/429fb30b-0006
    [switch]$PinVersion,
    [switch]$SkipPreflight,
    # Use administrator permissions to install Git and the GitHub CLI
    # for all accounts. The installer also installs windows_exporter.
    # For an attended installation without -AllUsers, the installer can
    # run without administrator permissions if no step must have them.
    # In this mode, if windows_exporter is missing, the runner installs
    # it at the start of its initial cycle.
    # With -Unattended, the installer ignores -AllUsers.
    [switch]$AllUsers,
    # The installer makes one log for the installation.
    # Each time the installer starts again, it uses the same file.
    # Usually, you do not have to set this parameter.
    [string]$LogPath,
    # The host controller uses this option for the installation step
    # of a host update. For this step, the installer must start in
    # PowerShell 7 with administrator permissions. The host must have
    # a Yuruna checkout.
    # If a runner is active, the installer stops before it makes changes.
    # The installer shows no prompts and opens no windows.
    [switch]$Unattended,
    # With -Unattended and -UpgradePowerShell, the installer only upgrades
    # PowerShell 7. The host controller starts this step in Windows PowerShell.
    [switch]$UpgradePowerShell,
    [ValidatePattern('^$|^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')][string]$RequestID = '',
    [ValidateRange(0, 9999)][int]$Attempt = 0,
    # Set by the UAC relaunch, never by an operator: what the unelevated first
    # stage could not install for its own account (base64 UTF-8, one line per
    # issue), and that account's SID, which the elevated stage compares with
    # its own.
    [ValidatePattern('^[A-Za-z0-9+/=]*$')][string]$FirstStageNote = '',
    [ValidatePattern('^$|^S-1-[0-9-]+$')][string]$FirstStageSid = ''
)

$ErrorActionPreference = 'Stop'
# Native tools (winget, git, dism) signal status through their EXIT CODE, and several exit
# non-zero on benign results. Calls that matter check $LASTEXITCODE. PowerShell 7.4+ can turn
# any non-zero native exit into a terminating error, so the preference is pinned off (a no-op
# on PS 5.1).
$PSNativeCommandUseErrorActionPreference = $false

# The bytes this process runs, hashed before anything else can rewrite the file:
# the elevated stage runs only a copy that still matches them.
$script:InstallerSelfSha256 = ''
if ($PSCommandPath) {
    try { $script:InstallerSelfSha256 = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant() } catch { $script:InstallerSelfSha256 = '' }
}

$script:YurunaRepoPublic  = 'https://github.com/alissonsol/yuruna.git'
$script:YurunaRepoPrivate = 'https://github.com/alissonsol/yurunadev.git'

# --- REGION: https://yuruna.link/429fb30b-0008
$script:YurunaBranchExplicit = $PSBoundParameters.ContainsKey('YurunaBranch')

# The step a failure ends on stays the one the record names.
function Write-Step { param([string]$m) if ($m -and -not $script:InstallError) { $script:InstallStep = $m }; Write-Output "==> $m" }
function Write-InstallerWarning { param([string]$m) Write-Warning $m }
function Write-InstallerError  { param([string]$m) Write-Error $m }

# Resolve -YurunaDir to a full path before anything reads it. Every later use is
# a rename source/target, a `git -C` argument, or a value forwarded verbatim to
# a relaunched child -- and the checkout preflight moves this process's working
# directory out of the tree, after which a relative path would resolve against a
# different folder than the operator typed it in.
try {
    if (-not [System.IO.Path]::IsPathRooted($YurunaDir)) {
        $YurunaDir = Join-Path (Get-Location).ProviderPath $YurunaDir
    }
    $YurunaDir = [System.IO.Path]::GetFullPath($YurunaDir)
    if ($YurunaDir.Length -gt 3) { $YurunaDir = $YurunaDir.TrimEnd('\') }
} catch {
    Write-InstallerWarning "Could not resolve -YurunaDir '$YurunaDir' to a full path: $($_.Exception.Message)"
}

# --- REGION: Unattended mode
# Before the controller starts the installer, it reads the protocol marker.
# A previous installer can stop because it does not accept -Unattended.
#
# An unattended installation runs no Git commands and stops no services
# or VMs. It keeps the status directory, recovery capsule and baseline.
# It starts no editor or -NoExit shell and does not wait for input.
# If a PowerShell upgrade is necessary, the installer records pwshUpgrade
# in the result. The controller does the upgrade in a different step.
$script:YurunaUnattendedProtocolVersion = 1
# Each new process gets -Unattended, -RequestID and -Attempt.
# These values identify the same request and attempt in the result.
# Clear -AllUsers before the installer can start a new process or do a step.
if ($Unattended) { $AllUsers = $false }
$script:InstallStep = ''
$script:InstallReason = ''
# A failure whose cause the installation result names with a token of its own.
function Stop-InstallRefused {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Records a reason token and ends the run; it changes nothing on the host.')]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Message)
    $script:InstallReason = $Reason
    Write-InstallerError $Message
}

# --- REGION: Get-PwshMachineRecovery
function Get-PwshMachineRecovery {
    @'
PowerShell 7.7 and later use MSIX in WinGet. For a machine-wide copy, run
winget install --id Microsoft.PowerShell --exact --source winget --scope machine --installer-type msix
from an elevated Windows PowerShell window. If WinGet cannot provision the MSIX,
download the signed .msixbundle from https://github.com/PowerShell/PowerShell/releases/latest
and provision it from elevated Windows PowerShell:
  Add-AppxProvisionedPackage -Online -PackagePath C:\path\to\PowerShell.msixbundle -SkipLicense
Sign in as the account that runs Yuruna and check pwsh --version in a new console.
If a legacy MSI still comes first on PATH, resolve that separately before rerunning.
'@
}

# --- REGION: PowerShell upgrade for the host controller
# The host controller's Windows PowerShell shim runs the upgrade between two
# controller runs. The shim writes its own result file. WinGet exit -1978335189
# means no applicable upgrade.
if ($UpgradePowerShell) {
    if (-not $Unattended -or $PSVersionTable.PSEdition -eq 'Core') {
        Write-InstallerWarning '-UpgradePowerShell runs with -Unattended under Windows PowerShell only.'
        exit 2
    }
    Write-Step 'Upgrading PowerShell 7 via winget'
    & winget upgrade --id 'Microsoft.PowerShell' --exact --silent --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity
    $upgradeExit = $LASTEXITCODE
    if ($upgradeExit -eq -1978335189) { $upgradeExit = 0 }
    if ($upgradeExit -ne 0) { Write-InstallerWarning (Get-PwshMachineRecovery) }
    exit $upgradeExit
}

# --- REGION: Deferred issues
# Every nonfatal problem is recorded here as well as printed where it happens:
# hundreds of lines scroll past, and the closing summary is what survives.
# Nothing here stops the run, but a problem must not pass unmentioned either.
$script:YurunaIssue = [System.Collections.Generic.List[string]]::new()
function Add-InstallIssue {
    param([Parameter(Mandatory)][string]$Message)
    [void]$script:YurunaIssue.Add($Message)
    Write-InstallerWarning $Message
}

# --- REGION: Installation log
# See https://yuruna.link/429fb30b-0003
$script:InstallLogActive = $false

function Resolve-InstallLogPath {
    [OutputType([string])]
    param([string]$Provided)
    if ($Provided) { return $Provided }
    $baseDir = Join-Path $HOME '.yuruna/logs'
    return (Join-Path $baseDir ('windows.hyper-v.install.{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss')))
}

function Start-InstallLog {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Best-effort transcript toggle; -WhatIf is meaningless and the install must proceed even if logging fails.')]
    param([string]$Path)
    if (-not $Path -or $script:InstallLogActive) { return }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force -ErrorAction SilentlyContinue | Out-Null
    }
    try {
        Start-Transcript -Path $Path -Append -ErrorAction Stop | Out-Null
        $script:InstallLogActive = $true
    } catch {
        Write-Warning "Could not start install transcript at ${Path}: $($_.Exception.Message)"
    }
}

function Stop-InstallLog {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Best-effort transcript toggle; -WhatIf is meaningless.')]
    param()
    if (-not $script:InstallLogActive) { return }
    try { Stop-Transcript -ErrorAction SilentlyContinue | Out-Null } catch { $null = $_ }
    $script:InstallLogActive = $false
}

# --- REGION: Machine-readable installation result
# See https://yuruna.link/429fb30b-001f
function Write-InstallationResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Best-effort installation result of this run; it must be written even under a failed install.')]
    param([string]$Outcome = '')
    if ($UpgradePowerShell) { return }
    try {
        if (-not $Outcome) {
            $Outcome = if (-not $script:InstallSucceeded) { 'failed' }
                elseif ($script:RestartNeeded) { 'restart-required' }
                elseif ($script:YurunaIssue.Count -gt 0) { 'succeeded-with-issues' }
                else { 'succeeded' }
        }
        $version = ''
        $versionFile = Join-Path $YurunaDir 'VERSION'
        if (Test-Path -LiteralPath $versionFile) { $version = ([IO.File]::ReadAllText($versionFile)).Trim() }
        $record = [ordered]@{
            schema      = 1
            installer   = 'windows.hyper-v'
            version     = $version
            outcome     = $Outcome
            exitCode    = $(if ($Outcome -eq 'failed') { 1 } else { 0 })
            issues      = @($script:YurunaIssue | ForEach-Object { [string]$_ })
            log         = [string]$LogPath
            finishedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
            requestId   = $(if ($RequestID) { $RequestID } else { $null })
            attempt     = $(if ($Attempt -gt 0) { $Attempt } else { $null })
            unattended  = [bool]$Unattended
            reason      = $null
            pwshUpgrade = $null
            restartRequired = [bool]$script:RestartNeeded
            step        = [string]$script:InstallStep
        }
        if ($Unattended -and $Outcome -eq 'failed') {
            $record.reason = $(if ($script:InstallReason) { $script:InstallReason } else { 'installer_failed' })
        }
        if ($Unattended -and $script:PwshUpgrade) {
            $record.pwshUpgrade = [ordered]@{ from = [string]$script:PwshUpgrade.From; to = [string]$script:PwshUpgrade.To; pending = $true }
        }
        $json = ConvertTo-Json -InputObject $record -Depth 3 -Compress
        $dir = Join-Path $HOME '.yuruna'
        New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        $file = Join-Path $dir 'install-result.json'
        [IO.File]::WriteAllText($file, $json + "`n", (New-Object System.Text.UTF8Encoding $false))
        if ($LogPath) { Copy-Item -LiteralPath $file -Destination ($LogPath -replace '\.log$', '.result.json') -Force -ErrorAction SilentlyContinue }
    } catch { $null = $_ }
}

$LogPath = Resolve-InstallLogPath -Provided $LogPath

# --- REGION: Preflight: Windows only
if (-not ($IsWindows -or $env:OS -eq 'Windows_NT')) {
    Write-InstallerError 'This installer only supports Windows.'
}

# --- REGION: Preflight: Hyper-V-capable Windows edition
# See https://yuruna.link/42ad660e-0014
# Unlike the soft tested-baseline warnings below, this is not negotiable: Home and
# S mode editions ship no Hyper-V platform, so nothing later in the run can make the
# harness's VMs possible. Abort here, before UAC and the winget installs.
function Assert-HyperVCapableEdition {
    $os = $null
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    } catch {
        # Can't read the edition here -- defer to the elevated DISM feature
        # probe (the authority) rather than risk a false abort on a capable box.
        Write-Verbose "Win32_OperatingSystem query failed: $($_.Exception.Message); deferring the Hyper-V edition gate to the elevated DISM probe."
        return
    }
    if (-not $os) { return }
    $caption = [string]$os.Caption
    # Editions known not to ship the Hyper-V platform. The CIM
    # value is language-independent; Caption is display-only and must never
    # decide whether installation continues.
    $incapableSkus = 2, 3, 5, 11, 26, 34, 36, 37, 38, 39, 40, 41, 47, 64,
        98, 99, 100, 101, 178, 179, 183, 185
    if ([int]$os.OperatingSystemSKU -notin $incapableSkus) { return }
    Write-InstallerError @"
This Windows edition cannot run Hyper-V, which the Yuruna test harness requires.

  Detected edition: $caption

Hyper-V is available only on Windows 11/10 Pro, Enterprise, or Education, or on
Windows Server. Windows Home and S mode editions do not include the Hyper-V
platform, so there is nothing this installer can enable to make it work.

To run Yuruna on this machine, upgrade it to a Hyper-V-capable edition (for
example Windows 11 Pro) or use a different host. Aborting now, before any
packages are installed or the Hyper-V feature is touched.
"@
}

# --- REGION: Preflight: host architecture
# See https://yuruna.link/42e220c4-0015
# Prefer native machine architecture when bootstrapping from PowerShell 5.1.
function Get-HostArchitecture {
    [OutputType([string])]
    param()
    $candidate = New-Object System.Collections.Generic.List[string]
    try {
        $machineEnv = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name 'PROCESSOR_ARCHITECTURE' -ErrorAction Stop
        $null = $candidate.Add([string]$machineEnv.PROCESSOR_ARCHITECTURE)
    } catch {
        Write-Verbose "Machine-wide PROCESSOR_ARCHITECTURE could not be read: $($_.Exception.Message)"
    }
    $runtimeInfo = 'System.Runtime.InteropServices.RuntimeInformation' -as [type]
    if ($runtimeInfo) {
        $osArch = $runtimeInfo.GetProperty('OSArchitecture')
        if ($osArch) {
            try {
                $null = $candidate.Add([string]$osArch.GetValue($null, $null))
            } catch {
                Write-Verbose "RuntimeInformation.OSArchitecture could not be read: $($_.Exception.Message)"
            }
        }
    }
    foreach ($name in 'PROCESSOR_ARCHITEW6432', 'PROCESSOR_ARCHITECTURE') {
        $null = $candidate.Add([string][Environment]::GetEnvironmentVariable($name))
    }
    # The first source naming an architecture the harness runs on wins. A source
    # naming anything else is kept only so the warning can print a name.
    $unsupported = ''
    foreach ($value in $candidate) {
        if (-not $value) { continue }
        if ($value -match '^(AMD64|X64|x86[_-]64)$') { return 'AMD64' }
        if ($value -match '^(ARM64|AARCH64)$')       { return 'ARM64' }
        if (-not $unsupported) { $unsupported = $value }
    }
    if ($unsupported) { return $unsupported }
    return 'unknown'
}

# --- REGION: Preflight: system requirements
function Test-SystemRequirement {
    $issues = New-Object System.Collections.Generic.List[string]
    # Recommendations print alongside the issues and gate nothing. A shortfall
    # belongs here rather than in $issues when a machine below the line still
    # runs the harness correctly, only slower.
    $advice = New-Object System.Collections.Generic.List[string]
    $os = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { $null = $issues.Add("could not read Win32_OperatingSystem: $($_.Exception.Message)") }
    $caption = if ($os) { $os.Caption } else { 'unknown' }
    if ($os) {
        $build = 0
        [void][int]::TryParse(
            [string]$os.BuildNumber,
            [Globalization.NumberStyles]::Integer,
            [Globalization.CultureInfo]::InvariantCulture,
            [ref]$build)
        $productType = [int]$os.ProductType
        $incapableSkus = 2, 3, 5, 11, 26, 34, 36, 37, 38, 39, 40, 41, 47, 64,
            98, 99, 100, 101, 178, 179, 183, 185
        $isWindows11ProClass = $productType -eq 1 -and $build -ge 22000 -and
            [int]$os.OperatingSystemSKU -notin $incapableSkus
        $isWindowsServer = $productType -in 2, 3 -and
            [int]$os.OperatingSystemSKU -notin $incapableSkus
        if (-not ($isWindows11ProClass -or $isWindowsServer)) {
            $null = $issues.Add("Windows edition '$caption' detected (need Windows 11 Pro/Enterprise/Education or Windows Server with Hyper-V)")
        }
    }
    # AMD64 and ARM64 hosts are both supported; anything else (x86, and the
    # arm32 a source can still name) cannot run the guests.
    $archEnv = Get-HostArchitecture
    if ($archEnv -notin @('AMD64', 'ARM64')) {
        $null = $issues.Add("architecture '$archEnv' detected (need AMD64/x86_64 or ARM64)")
    }
    $cores = 0
    try {
        $cores = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property NumberOfCores -Sum).Sum
    } catch {
        Write-Verbose "Win32_Processor query failed: $($_.Exception.Message); treating physical-core count as 0."
    }
    if (-not $cores) { $cores = 0 }
    # Core count advises, it never gates. The harness runs correctly below 16 --
    # serialized and slower -- and no ARM64 Windows machine on the market has 16
    # physical cores, so gating here would turn a speed difference into a
    # refusal of an entire supported host class.
    if ($cores -lt 16) {
        $null = $advice.Add("$cores physical cores detected; 16+ recommended (fewer cores mean slower, more serialized test runs)")
    }
    $memGB = 0
    if ($os) { $memGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 0) }
    if ($memGB -lt 32) {
        $null = $issues.Add("${memGB}GB RAM detected (need 32GB+)")
    }
    $freeGB = 0
    $sysDriveLetter = $env:SystemDrive
    try {
        $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$sysDriveLetter'" -ErrorAction Stop
        if ($disk) { $freeGB = [math]::Round($disk.FreeSpace / 1GB, 0) }
    } catch {
        Write-Verbose "Win32_LogicalDisk query for $sysDriveLetter failed: $($_.Exception.Message); treating free space as 0 GB."
    }
    if ($freeGB -lt 512) {
        $null = $issues.Add("${freeGB}GB free on $sysDriveLetter (need 512GB+)")
    }
    if ($issues.Count -eq 0) {
        Write-Step "System OK: $caption, $archEnv, $cores cores, ${memGB}GB RAM, ${freeGB}GB free on $sysDriveLetter"
        foreach ($a in $advice) { Write-InstallerWarning "Recommended: $a" }
        return
    }
    # A host in service already runs below whatever it misses: recorded, not asked.
    if ($Unattended) {
        foreach ($i in $issues) { Add-InstallIssue "Below the tested baseline: $i" }
        foreach ($a in $advice) { Write-InstallerWarning "Recommended: $a" }
        return
    }
    Write-Warning ''
    Write-Warning '========'
    Write-Warning '  System does not meet Yuruna TESTED requirements:'
    foreach ($i in $issues) { Write-Warning "    - $i" }
    if ($advice.Count -gt 0) {
        Write-Warning ''
        Write-Warning '  Recommended, but not blocking:'
        foreach ($a in $advice) { Write-Warning "    - $a" }
    }
    Write-Warning ''
    Write-Warning '  Tested baseline (Windows host):'
    Write-Warning '    32GB RAM, 512GB free, Windows 11 Pro/Enterprise/Education'
    Write-Warning '    or Windows Server with Hyper-V on AMD64, 16+ cores.'
    Write-Warning ''
    Write-Warning '  Continuing is permitted but UNTESTED; the test harness may'
    Write-Warning '  fail in ways the core development team cannot reproduce.'
    Write-Warning '========'
    Write-Warning ''
    # Answered by number, as every question in the project is: 1 and 2 read
    # the same on every locale and keyboard, where a letter does not.
    Write-Warning 'Continue anyway?'
    Write-Warning '  [1] Yes'
    Write-Warning '  [2] No (default)'
    while ($true) {
        $ans = ([string](Read-Host 'Choice')).Trim()
        if ($ans -eq '1') { break }
        if ($ans -in '', '2') { Write-InstallerError 'Aborted by user (system requirements not met).' }
        Write-Warning '  Enter a number between 1 and 2.'
    }
    Write-Warning 'Proceeding despite unmet requirements.'
}

if (-not $SkipPreflight) {
    Assert-HyperVCapableEdition
    Test-SystemRequirement
}

# --- REGION: Preflight: display scaling
# See https://yuruna.link/429fb30b-0022
function Test-DisplayScaling {
    $asSignedDword = {
        param($raw)
        if ($null -eq $raw) { return 0 }
        $n = [int64]$raw
        if ($n -gt [int32]::MaxValue) { return [int32]($n - 0x100000000) } else { return [int32]$n }
    }

    $issues = New-Object System.Collections.Generic.List[string]

    $perMonRoot = 'HKCU:\Control Panel\Desktop\PerMonitorSettings'
    if (Test-Path -LiteralPath $perMonRoot) {
        $monKeys = Get-ChildItem -LiteralPath $perMonRoot -Recurse -ErrorAction SilentlyContinue |
                   Where-Object { $_.PSIsContainer }
        foreach ($mon in $monKeys) {
            $props = Get-ItemProperty -LiteralPath $mon.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $props) { continue }
            if (-not ($props.PSObject.Properties.Name -contains 'DpiValue')) { continue }
            $current     = & $asSignedDword $props.DpiValue
            $recommended = if ($props.PSObject.Properties.Name -contains 'RecommendedDpiValue') {
                               & $asSignedDword $props.RecommendedDpiValue
                           } else { 0 }
            $target = -$recommended
            if ($current -ne $target) {
                $offsetSteps = $current - $target
                $percent = 100 + ($offsetSteps * 25)
                $null = $issues.Add("Monitor $($mon.PSChildName): $percent% display scale (DpiValue=$current, recommended offset=$recommended)")
            }
        }
    }

    $dp = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue
    $logPixels = if ($dp -and ($dp.PSObject.Properties.Name -contains 'LogPixels')) {
                     & $asSignedDword $dp.LogPixels
                 } else { 96 }
    if ($logPixels -ne 96) {
        $percent = [math]::Round(($logPixels / 96.0) * 100)
        $null = $issues.Add("System DPI (LogPixels): $logPixels ($percent%)")
    }

    $ap = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Accessibility' -ErrorAction SilentlyContinue
    $tsf = if ($ap -and ($ap.PSObject.Properties.Name -contains 'TextScaleFactor')) {
               [int]$ap.TextScaleFactor
           } else { 100 }
    if ($tsf -ne 100) {
        $null = $issues.Add("Accessibility TextScaleFactor: $tsf% (Settings > Accessibility > Text size)")
    }

    if ($issues.Count -eq 0) {
        Write-Step 'Display scaling: all sources at 100% (good for OCR).'
        return
    }

    Write-Warning ''
    Write-Warning '========'
    Write-Warning '  Display / text scaling is not 100%:'
    foreach ($i in $issues) { Write-Warning "    - $i" }
    Write-Warning ''
    Write-Warning '  Yuruna OCR (Tesseract on VM screenshots) degrades when host'
    Write-Warning '  DPI is above 100%. The install will proceed; AFTER install,'
    Write-Warning '  run Enable-TestAutomation.ps1 to reset display scale to 100%'
    Write-Warning '  (then sign out / back in for it to take effect):'
    Write-Warning "    pwsh `"$YurunaDir\framework\host\windows.hyper-v\Enable-TestAutomation.ps1`""
    Write-Warning '========'
    Write-Warning ''
}

if (-not $SkipPreflight) {
    Test-DisplayScaling
}

# --- REGION: Single-fetch materialization
# See https://yuruna.link/429fb30b-001a
Get-ChildItem -LiteralPath $env:TEMP -Filter 'yuruna-windows-hyper-v-*.ps1' -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }

if (-not $PSCommandPath) {
    $installerUrl = 'https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1'
    # Always past the CDN cache: a cached copy can be older than the one this
    # console is running, and the materialized file is what every later stage runs.
    $cacheBuster = if ($env:YurunaCacheContent) { $env:YurunaCacheContent } else { (Get-Date -Format 'yyyyMMddHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
    $installerUrl += '?nocache=' + [uri]::EscapeDataString($cacheBuster)
    $matTmp = Join-Path $env:TEMP ('yuruna-windows-hyper-v-' + [guid]::NewGuid().ToString('N') + '.ps1')
    Write-Step 'Materializing installer to a temp file (single fetch; relaunches use -File)'
    $src = Invoke-RestMethod $installerUrl
    # BOM-less UTF-8: Set-Content -Encoding UTF8 emits a BOM on PS5.1 that breaks
    # the relaunched -File at the param block.
    [System.IO.File]::WriteAllText($matTmp, $src, (New-Object System.Text.UTF8Encoding $false))
    $currentShellExe = $null
    try { $currentShellExe = (Get-Process -ID $PID).Path } catch { $currentShellExe = $null }
    if (-not $currentShellExe) { $currentShellExe = 'powershell.exe' }
    # Preflight already ran in this iex process, so the -File child skips it.
    $matArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File', $matTmp, '-SkipPreflight')
    if ($PSBoundParameters.ContainsKey('YurunaDir'))    { $matArgs += @('-YurunaDir',    $YurunaDir) }
    if ($PSBoundParameters.ContainsKey('YurunaRepo'))   { $matArgs += @('-YurunaRepo',   $YurunaRepo) }
    if ($PSBoundParameters.ContainsKey('YurunaBranch')) { $matArgs += @('-YurunaBranch', $YurunaBranch) }
    if ($PinVersion) { $matArgs += '-PinVersion' }
    if ($AllUsers) { $matArgs += '-AllUsers' }
    if ($Unattended) { $matArgs += '-Unattended' }
    if ($RequestID) { $matArgs += @('-RequestID', $RequestID) }
    if ($Attempt) { $matArgs += @('-Attempt', $Attempt) }
    $matArgs += @('-LogPath', $LogPath)   # forward the one log file to every stage
    & $currentShellExe $matArgs
    # Keep an interactive irm|iex console open so the handoff log stays visible.
    # A shell explicitly launched to run a command still propagates the result.
    $childExit = $LASTEXITCODE
    if ($null -eq $childExit) { $childExit = 0 }
    $global:LASTEXITCODE = $childExit
    if ([Environment]::GetCommandLineArgs() -match '^-(?:NonInteractive|Command|c|File|f|EncodedCommand|ec)$') {
        exit $childExit
    }
    return
}

# --- REGION: Elevation announcement
# Announce what may need Administrator and read whether this session holds it.
# An attended run without -AllUsers skips the UAC relaunch further down only
# when the machine-level probe below shows that no step needs an
# Administrator token.
# See https://yuruna.link/429fb30b-001b
$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $Unattended) {
@'

  +---------------------------------------------------------------+
  |  This installer may need Administrator privileges for:        |
  |    * winget package installs (PowerShell 7, Git, ADK, ...)    |
  |    * enabling the Hyper-V Windows Feature (via DISM.exe)      |
  |  A run that needs any of them, or runs with -AllUsers, is     |
  |  elevated as a whole, shows ONE UAC prompt unless the shell   |
  |  is already elevated, and upgrades every installed            |
  |  machine-wide package. Without -AllUsers the test runner      |
  |  installs windows_exporter itself at its first cycle, and a   |
  |  host where every machine-wide step is already in place runs  |
  |  unelevated, with no UAC prompt, and upgrades none of them.   |
  |  All of the above are run automatically -- you do NOT need    |
  |  to type any command yourself.                                |
  +---------------------------------------------------------------+

'@ | Write-Output
}

# --- REGION: Process identity
# Defined ahead of the unattended preflight, which asks whether a runner is alive.
# A recycled PID can belong to another pwsh -- the shell that launched this
# installer is one -- so a PID-file entry must also run a Yuruna script or have
# started within two seconds of its .start record.
# See https://yuruna.link/429fb30b-000b
function Test-YurunaPidFileOwner {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][int]$ProcessID,
        [AllowEmptyString()][string]$CommandLine,
        [Parameter(Mandatory)][string[]]$Pattern,
        [string]$StartFile
    )
    if ($CommandLine) {
        foreach ($pat in $Pattern) { if ($CommandLine -like "*$pat*") { return $true } }
    }
    if (-not $StartFile -or -not (Test-Path -LiteralPath $StartFile)) { return $false }
    try {
        $recorded = [datetime]::Parse((Get-Content -LiteralPath $StartFile -Raw -ErrorAction Stop).Trim(),
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        $live = (Get-Process -ID $ProcessID -ErrorAction Stop).StartTime.ToUniversalTime()
        return ([Math]::Abs(($live - $recorded).TotalSeconds) -le 2)
    } catch {
        return $false
    }
}

# A runner of this checkout is alive: a pid file names a live owner, or a
# PowerShell process runs one of its scripts.
function Test-YurunaRunnerAlive {
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$YurunaDir)
    $patterns = @('Start-TestRunner.ps1', 'Invoke-InnerRunner.ps1', 'Debug-TestSequence.ps1')
    $commandLines = @{}
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue)) {
        if ($p.CommandLine -and [int]$p.ProcessID -ne $PID) { $commandLines[[int]$p.ProcessID] = [string]$p.CommandLine }
    }
    foreach ($commandLine in $commandLines.Values) {
        foreach ($pat in $patterns) { if ($commandLine -like "*$pat*") { return $true } }
    }
    $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $YurunaDir 'data\runtime' }
    foreach ($pidName in 'runner.pid', 'inner.pid') {
        $pidFile = Join-Path $runtimeDir $pidName
        if (-not (Test-Path -LiteralPath $pidFile)) { continue }
        $n = 0
        try { if (-not [int]::TryParse((Get-Content -LiteralPath $pidFile -Raw -ErrorAction Stop).Trim(), [ref]$n)) { continue } } catch { continue }
        if (-not (Get-Process -ID $n -ErrorAction SilentlyContinue)) { continue }
        $startFile = Join-Path $runtimeDir ($pidName -replace '\.pid$', '.start')
        if (Test-YurunaPidFileOwner -ProcessID $n -CommandLine ([string]$commandLines[$n]) -Pattern $patterns -StartFile $startFile) { return $true }
    }
    return $false
}

# --- REGION: Preflight: an unattended run needs a provisioned host
# A first install asks things of a person; an unattended run refuses it. Every
# refusal here comes before the first change. It follows the elevation probe
# above: the caller is already elevated and the host already provisioned, so
# there is no UAC relaunch, no PowerShell bootstrap and no first install. A live
# runner is a refusal too: the host controller stops what must stop, with its
# identity check, and the installer stops nothing.
if ($Unattended) {
    if (-not $isAdmin) { Stop-InstallRefused -Reason 'not_elevated' -Message 'An unattended run starts elevated; it never asks for consent.' }
    if ($PSVersionTable.PSVersion.Major -lt 7 -or -not (Test-Path -LiteralPath (Join-Path $YurunaDir '.git')) -or
        -not (Test-Path -LiteralPath (Join-Path $YurunaDir 'operate\Start-TestRunner.ps1'))) {
        Stop-InstallRefused -Reason 'not_provisioned' -Message "No framework checkout at $YurunaDir run under PowerShell 7; an unattended run only updates a host that already runs the framework."
    }
    if (Test-YurunaRunnerAlive -YurunaDir $YurunaDir) { Stop-InstallRefused -Reason 'runner_present' -Message 'A Yuruna runner is still running; an unattended run stops nothing.' }
}

# --- REGION: Find-YurunaTesseract
function Find-YurunaTesseract {
    [CmdletBinding()]
    [OutputType([string])]
    param([switch]$MachineOnly)

    if (-not $MachineOnly) {
        $command = Get-Command tesseract -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { return $command.Source }
    }
    $roots = @([Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'))
    if (-not $MachineOnly -and $env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'Programs') }
    foreach ($root in $roots) {
        if (-not $root) { continue }
        $path = Join-Path $root 'Tesseract-OCR\tesseract.exe'
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    }
    return $null
}

# --- REGION: Required machine-level steps
# An attended run without -AllUsers stays unelevated when nothing it would do
# needs an Administrator token, a checkout an elevated run cloned included (git
# refuses another owner's repository, "dubious ownership"); otherwise it
# relaunches elevated and the list says why.
# See https://yuruna.link/429fb30b-001b
function Get-YurunaMachineStepNeed {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$YurunaDir,
        [string]$WindowsDir = $env:WINDIR,
        [string]$HomeDir = $HOME,
        [string]$AccountSid = $(if ($IsWindows -or $PSVersionTable.PSEdition -eq 'Desktop') { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } else { '' }),
        [scriptblock]$OwnerOf = { param($Path) (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value }
    )
    $need = @()
    foreach ($package in @(
            @{ Id = 'Microsoft.PowerShell'; Name = 'PowerShell 7' }
            @{ Id = 'Microsoft.WindowsADK'; Name = 'Windows ADK' }
            @{ Id = 'SoftwareFreedomConservancy.QEMU'; Name = 'QEMU' }
            @{ Id = 'tesseract-ocr.tesseract'; Name = 'Tesseract OCR' })) {
        $listed = winget list --id $package.Id --exact --source winget --accept-source-agreements 2>$null | Select-String -SimpleMatch $package.Id
        if (-not $listed -and $package.Id -eq 'tesseract-ocr.tesseract') {
            $listed = (winget list --id 'UB-Mannheim.TesseractOCR' --exact --source winget --accept-source-agreements 2>$null |
                Select-String -SimpleMatch 'UB-Mannheim.TesseractOCR') -or (Find-YurunaTesseract)
        }
        if (-not $listed) { $need += $package.Name }
    }
    $deployed = [bool](Get-Service -Name vmms -ErrorAction SilentlyContinue) -and
        (Test-Path -LiteralPath (Join-Path $WindowsDir 'System32\virtmgmt.msc'))
    if (-not $deployed) { $need += 'the Hyper-V feature' }
    $statusRoot = Join-Path $YurunaDir 'data'
    $runnerState = @('runtime', 'perf', 'log', 'extension', 'captures', 'ssh' | Where-Object { Test-Path -LiteralPath (Join-Path $statusRoot $_) }) +
        @('host-repair', 'host-refresh' | Where-Object { Test-Path -LiteralPath (Join-Path (Join-Path $HomeDir '.yuruna') $_) })
    if ($runnerState.Count -gt 0) { $need += 'the state a test runner left' }
    # git reads the owner of the work tree and of .git; one it cannot read
    # counts as another owner.
    foreach ($path in @($YurunaDir, (Join-Path $YurunaDir '.git'))) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $owner = $null
        try { $owner = & $OwnerOf $path } catch { $owner = $null }
        if (-not $owner -or $owner -ne $AccountSid) { $need += 'a checkout an elevated run created'; break }
    }
    return $need
}
$script:RunUnelevated = $false
$script:MachineStepNeed = @()
# Package ids an unelevated run left at their version, for the closing list.
$script:LeftForElevation = @{}
if (-not $isAdmin -and -not $Unattended -and -not $AllUsers -and (Get-Command winget -ErrorAction SilentlyContinue)) {
    $script:MachineStepNeed = @(Get-YurunaMachineStepNeed -YurunaDir $YurunaDir)
    $script:RunUnelevated = ($script:MachineStepNeed.Count -eq 0)
}

# --- REGION: Packages for the current user
# An attended run without -AllUsers installs Git and the GitHub CLI that are
# absent for this account alone, before the UAC relaunch: winget's user scope
# needs no elevation, and the elevated stage then finds them and upgrades them
# where they are. Only an account that can elevate goes first, so a run that
# will be refused at the prompt changes nothing; a dismissed prompt leaves the
# copies in place and the next run reuses them. Tesseract stays with the
# elevated stage: whether its installer runs unelevated, and where it then
# puts the files, has not been shown on a host.
function Test-YurunaCanElevate {
    $groups = @(& whoami /groups /fo csv 2>$null)
    return [bool]($groups | Select-String -SimpleMatch '"S-1-5-32-544"')
}
$script:FirstStageNotes = @()
$script:FirstStageInstalled = @()
if (-not $isAdmin -and -not $Unattended -and -not $AllUsers -and -not $script:RunUnelevated -and (Get-Command winget -ErrorAction SilentlyContinue) -and (Test-YurunaCanElevate)) {
    foreach ($package in @(@{ Id = 'Git.Git'; Name = 'Git' }, @{ Id = 'GitHub.cli'; Name = 'GitHub CLI' })) {
        $listed = winget list --id $package.Id --exact --source winget --accept-source-agreements 2>$null | Select-String -SimpleMatch $package.Id
        if ($listed) { continue }
        Write-Step "  installing $($package.Name) for $env:USERNAME alone (winget --scope user)"
        winget install --id $package.Id --exact --silent --source winget --scope user `
            --accept-package-agreements --accept-source-agreements --disable-interactivity
        if ($LASTEXITCODE -ne 0) {
            $script:FirstStageNotes += "winget could not install $($package.Name) for $env:USERNAME alone (exit $LASTEXITCODE), so the elevated stage installed it for the machine."
        } else {
            $script:FirstStageInstalled += $package.Name
        }
    }
}

# --- REGION: New-ElevatedInstallerCommand
# The elevated stage must not run a file in a folder this account can write: a
# process at the same unelevated level could replace it between the UAC prompt
# and the elevated read. The elevated shell therefore starts from an encoded
# command, not the file: it copies the installer into a new folder only
# Administrators and SYSTEM can write, checks the copy against the SHA-256 this
# process took of its own file at startup, and runs the copy.
function New-ElevatedInstallerCommand {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds a command string; changes nothing.')]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$Sha256,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Parameter
    )
    $quote = { param($value) "'" + ([string]$value).Replace("'", "''") + "'" }
    $entries = foreach ($name in $Parameter.Keys) {
        $value = $Parameter[$name]
        if ($value -is [bool]) { "$name = `$$($value.ToString().ToLowerInvariant())" } else { "$name = $(& $quote $value)" }
    }
    $script = @"
`$ErrorActionPreference = 'Stop'
`$source = $(& $quote $SourcePath)
`$expected = $(& $quote $Sha256)
`$dir = Join-Path `$env:ProgramData ('yuruna\installer-' + [guid]::NewGuid().ToString('N'))
`$security = New-Object System.Security.AccessControl.DirectorySecurity
`$security.SetAccessRuleProtection(`$true, `$false)
foreach (`$sid in @('S-1-5-32-544', 'S-1-5-18')) {
    `$security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier `$sid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
}
if (`$PSVersionTable.PSVersion.Major -ge 6) { [void][System.IO.FileSystemAclExtensions]::CreateDirectory(`$security, `$dir) } else { [void][System.IO.Directory]::CreateDirectory(`$dir, `$security) }
`$target = Join-Path `$dir 'Install-YurunaHyperVHost.ps1'
[System.IO.File]::Copy(`$source, `$target)
`$actual = (Get-FileHash -LiteralPath `$target -Algorithm SHA256).Hash.ToLowerInvariant()
if (`$actual -ne `$expected) {
    Remove-Item -LiteralPath `$dir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Warning "The installer at `$source changed after it started (SHA-256 `$actual, expected `$expected); refusing to run it elevated."
    Start-Sleep -Seconds 60
    exit 1
}
`$parameters = @{ $($entries -join '; ') }
& `$target @parameters
`$ok = `$?
`$code = if (`$ok) { 0 } elseif (`$LASTEXITCODE) { `$LASTEXITCODE } else { 1 }
Remove-Item -LiteralPath `$dir -Recurse -Force -ErrorAction SilentlyContinue
if ((Split-Path -Leaf `$source) -match '^yuruna-windows-hyper-v-[0-9a-fA-F]{32}\.ps1`$') { Remove-Item -LiteralPath `$source -Force -ErrorAction SilentlyContinue }
exit `$code
"@
    return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
}

if (-not $isAdmin -and -not $script:RunUnelevated) {
    if ($script:MachineStepNeed.Count -gt 0) {
        Write-Step "Relaunching elevated (UAC prompt) for: $($script:MachineStepNeed -join ', ')"
    } else {
        Write-Step 'Relaunching elevated (UAC prompt)'
    }
    $currentShellExe = $null
    try { $currentShellExe = (Get-Process -ID $PID).Path } catch { $currentShellExe = $null }
    if (-not $currentShellExe) { $currentShellExe = 'powershell.exe' }
    # $PSCommandPath is always set here (the materialization gate above relaunches
    # the irm|iex case via -File), so the elevated child runs from a file and
    # never re-fetches in the elevated context.
    if (-not $script:InstallerSelfSha256) { Write-InstallerError "Could not hash the installer file $PSCommandPath; refusing to elevate a file that cannot be checked." }
    $elevatedParameter = [ordered]@{ SkipPreflight = $true; LogPath = $LogPath }
    if ($PSBoundParameters.ContainsKey('YurunaDir'))    { $elevatedParameter['YurunaDir']    = $YurunaDir }
    if ($PSBoundParameters.ContainsKey('YurunaRepo'))   { $elevatedParameter['YurunaRepo']   = $YurunaRepo }
    if ($PSBoundParameters.ContainsKey('YurunaBranch')) { $elevatedParameter['YurunaBranch'] = $YurunaBranch }
    if ($PinVersion) { $elevatedParameter['PinVersion'] = $true }
    if ($AllUsers) { $elevatedParameter['AllUsers'] = $true }
    if ($Unattended) { $elevatedParameter['Unattended'] = $true }
    if ($RequestID) { $elevatedParameter['RequestID'] = $RequestID }
    if ($Attempt) { $elevatedParameter['Attempt'] = $Attempt }
    $elevatedParameter['FirstStageSid'] = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($script:FirstStageNotes.Count -gt 0) {
        $elevatedParameter['FirstStageNote'] = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($script:FirstStageNotes -join "`n")))
    }
    $encoded = New-ElevatedInstallerCommand -SourcePath $PSCommandPath -Sha256 $script:InstallerSelfSha256 -Parameter $elevatedParameter
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
    # The elevated window closes the moment it finishes or fails, so name the
    # log file here -- in THIS window, which stays open -- before launching it.
    Write-Step ''
    Write-Step 'The elevated window will write a full installation log to:'
    Write-Step "    $LogPath"
    Write-Step 'If that window closes before finishing, open that file to see where it stopped.'
    Write-Step ''
    try {
        Start-Process -FilePath $currentShellExe -Verb RunAs -ArgumentList $argList
    } catch {
        # A standard user gets a credential prompt here rather than a consent
        # prompt, and dismissing it lands as a Win32 exception whose text names
        # neither the account nor the right it is missing.
        Write-Step ''
        Write-Step "Could not start the elevated window: $($_.Exception.Message)"
        Write-Step "$env:USERNAME is not a local administrator, or the prompt was dismissed."
        Write-Step 'From an account that is one, add it and sign back in:'
        Write-Step "  Add-LocalGroupMember -Member '$env:USERNAME' ``"
        Write-Step "    -Group (Get-LocalGroup | Where-Object { `$_.SID.Value -eq 'S-1-5-32-544' }).Name"
        if ($script:FirstStageInstalled.Count -gt 0) {
            Write-Step "Installed for $env:USERNAME before the prompt, and kept for the next run: $($script:FirstStageInstalled -join ', ')."
        }
        exit 1
    }
    return
}

# Elevated from here on, unless every machine-level step is already in place.
# Begin the on-disk transcript so a failure in this window (which closes on
# exit) is recoverable afterward, and echo the path.
# A terminating error outside the main try (a preflight refusal) still leaves
# an installation result; the error then still ends the run.
trap {
    Write-InstallationResult -Outcome 'failed'
    break
}
Start-InstallLog -Path $LogPath
if ($script:InstallLogActive) {
    Write-Step "Logging this $(if ($script:RunUnelevated) { 'unelevated' } else { 'elevated' }) session to: $LogPath"
} else {
    Write-InstallerWarning "Proceeding WITHOUT an install transcript (could not open $LogPath)."
}

Write-Step "Yuruna Windows installer starting"
if ($script:RunUnelevated) {
    Write-Step 'Every machine-wide step is already in place: this run stays unelevated, asks for no UAC prompt and upgrades no machine-wide package (-AllUsers runs elevated and upgrades them).'
}
# What the unelevated first stage reported. A UAC prompt answered with another
# account's credentials makes this stage another user, which does not see that
# account's own packages and installs them for the machine.
if ($FirstStageNote) {
    foreach ($line in ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($FirstStageNote)) -split "`n")) {
        if ($line) { Add-InstallIssue $line }
    }
}
if ($FirstStageSid -and $FirstStageSid -ne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) {
    Add-InstallIssue "The UAC prompt was answered by another account than the one that started this installer ($FirstStageSid), so this stage installs for $env:USERNAME and the machine, not for that account: its checkout, modules and per-user packages land in this account's profile."
}
Write-Step "  repo   : $YurunaRepo ($YurunaBranch)"
Write-Step "  target : $YurunaDir"
Write-Step "  shell  : $((Get-Process -ID $PID).ProcessName) (PowerShell $($PSVersionTable.PSVersion))"

# --- REGION: PowerShell 7 bootstrap
# Windows PowerShell 5.x installs pwsh and re-executes this file under it.
# See https://yuruna.link/429fb30b-001b
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Step 'Bootstrapping PowerShell 7 (Windows PowerShell 5.x detected)'
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-InstallerError @'
winget is not available on this system. Install "App Installer" from the
Microsoft Store (or update Windows) and re-run this script.
'@
    }
    $pwshPkg = winget list --id 'Microsoft.PowerShell' --exact --source winget --accept-source-agreements 2>$null |
        Select-String -SimpleMatch 'Microsoft.PowerShell'
    if (-not $pwshPkg) {
        Write-Step '  installing PowerShell 7 via winget (all users)'
        # --scope machine, not the default: a per-user install lands under the
        # installing account's profile, where no other account on the host can
        # execute it. The Yuruna test account is a different account, and it
        # has to run pwsh as itself -- see operate/New-LocalTestUser.ps1.
        winget install --id 'Microsoft.PowerShell' --exact --silent --source winget `
            --scope machine `
            --accept-package-agreements --accept-source-agreements `
            --disable-interactivity
        if ($LASTEXITCODE -ne 0) {
            Write-InstallerError "winget install Microsoft.PowerShell exited $LASTEXITCODE.`n$(Get-PwshMachineRecovery)"
        }
    } elseif ($script:RunUnelevated) {
        Write-Step '  PowerShell 7 already installed -- left at its version (this run is not elevated)'
    } else {
        # Bootstrap runs in Windows PowerShell, separate from the pwsh.exe
        # being upgraded. The main package loop defers its own upgrade.
        Write-Step '  PowerShell 7 already installed -- upgrading if outdated'
        winget upgrade --id 'Microsoft.PowerShell' --exact --silent --source winget `
            --accept-package-agreements --accept-source-agreements `
            --disable-interactivity 2>&1 |
            Where-Object { $_ -notmatch 'No applicable upgrade|No installed package' } |
            ForEach-Object { Write-Output "     $_" }
        if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne -1978335189) {
            Add-InstallIssue "PowerShell upgrade via winget exited $LASTEXITCODE.`n$(Get-PwshMachineRecovery)"
        }
    }
    $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' +
                [Environment]::GetEnvironmentVariable('Path','User')
    $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwshCmd) {
        Write-InstallerError @'
pwsh.exe is still not on PATH after the winget install. Open a NEW
elevated PowerShell window (so it inherits the updated Machine PATH) and
re-run this installer.
'@
    }
    Write-Step "  Re-executing under $($pwshCmd.Source)"
    # $PSCommandPath is always set here (materialization gate above) -- relaunch
    # from the file under pwsh, never re-fetch.
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File', "`"$PSCommandPath`"", '-SkipPreflight')
    if ($PSBoundParameters.ContainsKey('YurunaDir'))    { $argList += @('-YurunaDir',    "`"$YurunaDir`"") }
    if ($PSBoundParameters.ContainsKey('YurunaRepo'))   { $argList += @('-YurunaRepo',   "`"$YurunaRepo`"") }
    if ($PSBoundParameters.ContainsKey('YurunaBranch')) { $argList += @('-YurunaBranch', "`"$YurunaBranch`"") }
    if ($PinVersion) { $argList += '-PinVersion' }
    if ($AllUsers) { $argList += '-AllUsers' }
    if ($Unattended) { $argList += '-Unattended' }
    if ($RequestID) { $argList += @('-RequestID', $RequestID) }
    if ($Attempt) { $argList += @('-Attempt', $Attempt) }
    if ($FirstStageSid) { $argList += @('-FirstStageSid', $FirstStageSid) }
    if ($FirstStageNote) { $argList += @('-FirstStageNote', $FirstStageNote) }
    $argList += @('-LogPath', "`"$LogPath`"")
    # Hand the transcript off to the PS7 child (it re-opens the same file with
    # -Append); release our handle first so its Start-Transcript does not
    # collide on the open file.
    Stop-InstallLog
    & $pwshCmd.Source $argList
    return
}

# --- REGION: Private installer recovery state
# This capsule also lives in Test.SingleInstance; the standalone installer must
# keep working when no checkout modules can be loaded.
function Invoke-YurunaInstallerState {
    <#
    .SYNOPSIS
        Capture or restore private installer recovery state without a module dependency.
    .DESCRIPTION
        Embedded verbatim in each standalone installer. Capture runs before
        stopping a runner; restore validates the candidate runner before any
        config seeding. Existing different files are never overwritten. The
        frozen launch record is retained for an explicit operator start, and
        never changes the live record's cleanExit flag.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Installer transaction helper; capture and restore are explicit actions with fail-closed validation.')]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateSet('Capture', 'Restore', 'Read')][string]$Action,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$SnapshotPath,
        [string]$RuntimeDir,
        [string]$PrivateRoot
    )
    $ErrorActionPreference = 'Stop'
    $comparison = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    $repo = [IO.Path]::GetFullPath($RepoRoot).TrimEnd('/', '\')
    $defaultConfig = Join-Path $repo 'config/current/test.config.yml'
    $legacyConfig = Join-Path $repo 'operate/test.config.yml'
    $canonicalPath = {
        param([string]$Path)
        try {
            if (-not [IO.Path]::IsPathRooted($Path)) {
                $Path = [IO.Path]::Combine((Get-Location -PSProvider FileSystem).ProviderPath, $Path)
            }
            $separator = [IO.Path]::DirectorySeparatorChar
            $separators = [char[]]@($separator, [IO.Path]::AltDirectorySeparatorChar)
            $root = [IO.Path]::GetPathRoot($Path)
            $current = $root
            $remaining = $Path.Substring($root.Length)
            $links = 0
            $missing = $false
            # Consume segments in order so .. after a link applies to its target.
            while ($remaining) {
                $part, $remaining = $remaining.Split($separators, 2)
                if ($part -in '', '.') { continue }
                if ($part -eq '..') {
                    $current = [IO.Path]::GetDirectoryName($current) ?? $root
                    continue
                }
                $candidate = [IO.Path]::Combine($current, $part)
                if (-not $missing) {
                    $target = [IO.FileInfo]::new($candidate).LinkTarget
                    if ($target) {
                        if (++$links -gt 40) { return $null }
                        if ([IO.Path]::IsPathRooted($target)) {
                            $root = [IO.Path]::GetPathRoot($target)
                            $current = $root
                            $target = $target.Substring($root.Length)
                        }
                        $remaining = "$target$separator$remaining"
                        continue
                    }
                    $missing = -not ([IO.Directory]::Exists($candidate) -or [IO.File]::Exists($candidate))
                }
                $current = $candidate
            }
            return $current
        } catch {
            return $null
        }
    }
    $runtimeExplicit = -not [string]::IsNullOrEmpty($RuntimeDir) -or -not [string]::IsNullOrEmpty($env:YURUNA_RUNTIME_DIR)
    if (-not $RuntimeDir) { $RuntimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $repo 'data/runtime' } }
    $runtime = [IO.Path]::GetFullPath($RuntimeDir).TrimEnd('/', '\')
    $snapshot = [IO.Path]::GetFullPath($SnapshotPath)
    foreach ($served in @($repo, $runtime)) {
        if ($snapshot.StartsWith($served + [IO.Path]::DirectorySeparatorChar, $comparison)) {
            throw 'Installer recovery state must be outside the checkout and runtime directory.'
        }
    }
    $hashBytes = { param([byte[]]$Value) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Value)).ToLowerInvariant() }
    $readBytes = {
        param([string]$Path, [long]$Limit)
        $info = [IO.FileInfo]::new($Path)
        if ($info.LinkTarget -or -not $info.Exists -or $info.Length -gt $Limit) { throw "Installer state file is missing, linked, or too large: $Path" }
        [byte[]]$value = [IO.File]::ReadAllBytes($Path)
        if ($value.Length -gt $Limit) { throw "Installer state file grew beyond its limit: $Path" }
        return ,$value
    }
    $jsonOption = @{}
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOption.DateKind = 'String' }
    $validateLaunch = {
        param($Launch)
        if ($null -eq $Launch) { return }
        if ($Launch -isnot [Collections.IDictionary] -or $Launch.schemaVersion -ne 1 -or $Launch.runnerProtocolVersion -ne 1) {
            throw 'Installer launch record has an unsupported schema or runner protocol.'
        }
        $scriptPath = Join-Path $repo 'operate/Start-TestRunner.ps1'
        if (-not [string]::Equals([IO.Path]::GetFullPath([string]$Launch.scriptPath), $scriptPath, $comparison) -or
            -not [string]::Equals([IO.Path]::GetFullPath([string]$Launch.repoRoot).TrimEnd('/', '\'), $repo, $comparison)) {
            throw 'Installer launch record belongs to another checkout.'
        }
        if ($Launch.parameters -isnot [Collections.IDictionary] -or $Launch.environment -isnot [Collections.IDictionary]) {
            throw 'Installer launch record has no validated parameters or environment.'
        }
        # A runner started before the host service took that name records the
        # option as NoStatusService. Reading it under its current name keeps an
        # upgrade from refusing that host's own launch evidence; the runner's
        # command line accepts only the current name.
        if ($Launch.parameters.Contains('NoStatusService') -and -not $Launch.parameters.Contains('NoHostService')) {
            $Launch.parameters['NoHostService'] = $Launch.parameters['NoStatusService']
            $Launch.parameters.Remove('NoStatusService')
            if ($Launch.Contains('explicitlyBound')) {
                $Launch.explicitlyBound = @(@($Launch.explicitlyBound) | ForEach-Object { if ($_ -ceq 'NoStatusService') { 'NoHostService' } else { $_ } })
            }
        }
        $names = @('ConfigPath', 'NoGitPull', 'NoHostService', 'SkipPreCycleConfigCheck', 'CycleDelaySeconds', 'LogLevel')
        if ($Launch.parameters.Count -ne $names.Count) { throw 'Installer launch record has an incomplete option set.' }
        $command = Get-Command -Name $scriptPath -CommandType ExternalScript -ErrorAction Stop
        foreach ($name in $names) {
            if (-not $Launch.parameters.Contains($name)) { throw "Installer launch record lacks option $name." }
            $meta = $null
            try { $meta = $command.ResolveParameter($name) } catch { $meta = $null }
            if (-not $meta -or $meta.Name -cne $name) { throw "Candidate runner does not accept recorded option $name." }
            $value = $Launch.parameters[$name]
            if ($null -eq $value) { continue }
            if ($meta.SwitchParameter) {
                if ($value -isnot [bool]) { throw "Recorded option $name must be Boolean." }
                continue
            }
            $converted = [Management.Automation.LanguagePrimitives]::ConvertTo($value, $meta.ParameterType)
            foreach ($attribute in @($meta.Attributes)) {
                $valid = $true
                if ($attribute -is [Management.Automation.ValidateSetAttribute]) {
                    $comparer = if ($attribute.IgnoreCase) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
                    $valid = @($attribute.ValidValues | Where-Object { $comparer.Equals([string]$_, [string]$converted) }).Count -gt 0
                } elseif ($attribute -is [Management.Automation.ValidateRangeAttribute]) {
                    $valid = ($null -eq $attribute.MinRange -or $converted -ge $attribute.MinRange) -and
                        ($null -eq $attribute.MaxRange -or $converted -le $attribute.MaxRange)
                } elseif ($attribute -is [Management.Automation.ValidatePatternAttribute]) {
                    $valid = [regex]::IsMatch([string]$converted, $attribute.RegexPattern, $attribute.Options)
                } elseif ($attribute -is [Management.Automation.ValidateNotNullOrEmptyAttribute]) {
                    $valid = -not [string]::IsNullOrEmpty([string]$converted)
                }
                if (-not $valid) { throw "Recorded option $name is invalid for the candidate runner." }
            }
        }
        if (-not [IO.Path]::IsPathRooted([string]$Launch.parameters.ConfigPath)) { throw 'Recorded ConfigPath is not absolute.' }
        foreach ($name in $Launch.environment.Keys) {
            if ([string]$name -cnotmatch '^YURUNA_[A-Z0-9_]+$' -or $Launch.environment[$name] -isnot [string]) {
                throw 'Installer launch record has an invalid environment entry.'
            }
        }
    }
    $readLaunch = {
        param([string]$Path)
        # The public protocol is a bounded ASCII header plus UTF-8 JSON.
        # Refuse damaged evidence instead of inferring launch defaults.
        $raw = & $readBytes $Path 1048576
        $lineEnd = [Array]::IndexOf($raw, [byte]10)
        if ($lineEnd -lt 1 -or $lineEnd -gt 4096) { throw 'Installer launch record has a malformed header.' }
        $header = [Text.Encoding]::ASCII.GetString($raw, 0, $lineEnd) | ConvertFrom-Json -AsHashtable @jsonOption
        if ($header.format -cne 'yuruna.critical-record' -or $header.version -ne 1 -or $header.kind -cne 'runner-launch' -or $header.generation -lt 1) {
            throw 'Installer launch record has an unsupported header.'
        }
        $payload = [byte[]]::new($raw.Length - $lineEnd - 1)
        [Array]::Copy($raw, $lineEnd + 1, $payload, 0, $payload.Length)
        if ($header.payloadBytes -ne $payload.Length -or $header.payloadSha256 -cne (& $hashBytes $payload)) {
            throw 'Installer launch record checksum failed.'
        }
        return [Text.UTF8Encoding]::new($false, $true).GetString($payload) | ConvertFrom-Json -AsHashtable -Depth 64 @jsonOption
    }
    if ($Action -eq 'Capture') {
        if ([IO.File]::Exists($snapshot)) { throw "Installer snapshot already exists: $snapshot" }
        $launch = $null
        if (-not $PrivateRoot) {
            $PrivateRoot = Join-Path $HOME '.yuruna/host-repair'
            # Code that predates the host-repair root keeps its launch records
            # under host-refresh until a later resolver moves that root, and the
            # runner being upgraded may be that code, so the earlier root is read
            # when it is the only one.
            $earlierRoot = Join-Path $HOME '.yuruna/host-refresh'
            if (-not [IO.Directory]::Exists($PrivateRoot) -and [IO.Directory]::Exists($earlierRoot)) { $PrivateRoot = $earlierRoot }
        }
        if (([IO.DirectoryInfo]::new($PrivateRoot)).LinkTarget) { throw 'Installer launch state root is linked.' }
        if (-not $runtimeExplicit -and [IO.Directory]::Exists($PrivateRoot)) {
            $recordMatches = @()
            $records = @([IO.Directory]::EnumerateFiles($PrivateRoot, 'runner-launch.*.record'))
            if ($records.Count -gt 128) { throw 'Too many runner launch records; select YURUNA_RUNTIME_DIR explicitly.' }
            foreach ($candidatePath in $records) {
                $candidate = & $readLaunch $candidatePath
                if (-not [string]::Equals([string]$candidate.repoRoot, $repo, $comparison)) { continue }
                $alive = $false
                try {
                    $process = [Diagnostics.Process]::GetProcessById([int]$candidate.runner.pid)
                    $started = [DateTimeOffset]::new($process.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
                    $alive = $started -eq [long]$candidate.runner.startTimeUnixMs
                    $process.Dispose()
                } catch { $alive = $false }
                $recordMatches += @{ record = $candidate; alive = $alive }
            }
            $live = @($recordMatches | Where-Object { $_.alive })
            if ($live.Count -eq 1) { $recordMatches = $live }
            if ($recordMatches.Count -gt 1) { throw 'Multiple recorded runtimes use this checkout; select YURUNA_RUNTIME_DIR explicitly before upgrade.' }
            if ($recordMatches.Count -eq 1) { $runtime = [IO.Path]::GetFullPath([string]$recordMatches[0].record.runtimeDir).TrimEnd('/', '\') }
            if ($snapshot.StartsWith($runtime + [IO.Path]::DirectorySeparatorChar, $comparison)) {
                throw 'Installer recovery state must be outside the recorded runtime directory.'
            }
        }
        $keyPath = if ($IsLinux) { $runtime } else { $runtime.ToLowerInvariant() }
        $key = (& $hashBytes ([Text.Encoding]::UTF8.GetBytes($keyPath))).Substring(0, 16)
        $recordPath = Join-Path $PrivateRoot "runner-launch.$key.record"
        if ([IO.File]::Exists($recordPath)) {
            $launch = & $readLaunch $recordPath
            & $validateLaunch $launch
            if (-not [string]::Equals([IO.Path]::GetFullPath([string]$launch.runtimeDir).TrimEnd('/', '\'), $runtime, $comparison)) {
                throw 'Installer launch record belongs to another runtime directory.'
            }
        } elseif ([IO.File]::Exists("$recordPath.prev") -or [IO.File]::Exists((Join-Path $runtime 'runner.pid'))) {
            throw 'Runner launch evidence is missing; choose the configuration and launch options before stopping or upgrading this runner.'
        }
        $configPath = $defaultConfig
        if ($launch) {
            $configPath = [string]$launch.parameters.ConfigPath
            $recordedPath = & $canonicalPath $configPath
            $legacyPath = & $canonicalPath $legacyConfig
            if ($recordedPath -and $legacyPath -and [string]::Equals($recordedPath, $legacyPath, $comparison)) {
                $configPath = $defaultConfig
            }
        }
        $configs = @()
        foreach ($path in @($configPath, $defaultConfig) | Select-Object -Unique) {
            if (-not [IO.File]::Exists($path)) {
                if ($launch -and $path -eq $configPath) { throw "Recorded configuration is missing: $path" }
                continue
            }
            $bytes = & $readBytes $path 4194304
            $config = @{ path = $path; bytes = [Convert]::ToBase64String($bytes); sha256 = (& $hashBytes $bytes) }
            if ($IsWindows) { $config.sddl = (Get-Acl -LiteralPath $path).Sddl }
            else { $config.unixMode = [int][IO.File]::GetUnixFileMode($path) }
            $configs += $config
        }
        if (-not $launch -and $configs.Count -eq 0) { return $null }
        $state = @{ schema = 'yuruna.installer-state/v1'; repoRoot = $repo; configPath = $configPath; privateRoot = $PrivateRoot
            launchRecord = $launch; configurations = $configs; capturedUtc = [DateTime]::UtcNow.ToString('o') }
        $parent = Split-Path $snapshot -Parent
        $directory = [IO.DirectoryInfo]::new($parent)
        if ($directory.LinkTarget) { throw 'Installer snapshot directory is linked.' }
        if ($directory.Exists -and @($directory.EnumerateFileSystemInfos()).Count -ne 0) {
            throw 'Installer snapshot requires a dedicated empty directory.'
        }
        if ($IsWindows) {
            $null = [IO.Directory]::CreateDirectory($parent)
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
            $acl.SetOwner($identity)
            $acl.SetAccessRuleProtection($true, $false)
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
            Set-Acl -LiteralPath $parent -AclObject $acl
        } else {
            $null = [IO.Directory]::CreateDirectory($parent, [IO.UnixFileMode]448)
            [IO.File]::SetUnixFileMode($parent, [IO.UnixFileMode]448)
        }
        [IO.File]::WriteAllText($snapshot, ($state | ConvertTo-Json -Depth 64), [Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) { [IO.File]::SetUnixFileMode($snapshot, [IO.UnixFileMode]384) }
        return $state
    }
    $snapshotDirectory = [IO.DirectoryInfo]::new((Split-Path $snapshot -Parent))
    if ($snapshotDirectory.LinkTarget) { throw 'Installer snapshot directory is linked.' }
    if (-not $IsWindows -and (([int][IO.File]::GetUnixFileMode($snapshotDirectory.FullName) -band 63) -ne 0 -or
            ([int][IO.File]::GetUnixFileMode($snapshot) -band 63) -ne 0)) {
        throw 'Installer snapshot permissions must restrict access to its owner.'
    }
    $savedBytes = & $readBytes $snapshot 16777216
    $state = [Text.UTF8Encoding]::new($false, $true).GetString($savedBytes) | ConvertFrom-Json -AsHashtable -Depth 64 @jsonOption
    if ($state.schema -cne 'yuruna.installer-state/v1' -or -not [string]::Equals([string]$state.repoRoot, $repo, $comparison)) {
        throw "Installer snapshot does not identify this checkout: $snapshot"
    }
    & $validateLaunch $state.launchRecord
    if (@($state.configurations).Count -eq 0) { throw 'Installer snapshot has no saved configuration.' }
    # Validate every file before the first write, so an incompatible runner or
    # changed external configuration cannot leave a partially restored setup.
    foreach ($config in @($state.configurations)) {
        $fullConfig = [IO.Path]::GetFullPath([string]$config.path)
        if (-not [string]::Equals($fullConfig, [string]$state.configPath, $comparison) -and
            -not [string]::Equals($fullConfig, $defaultConfig, $comparison) -and
            -not [string]::Equals($fullConfig, $legacyConfig, $comparison)) {
            throw 'Installer snapshot contains an unrelated configuration path.'
        }
        $bytes = [Convert]::FromBase64String([string]$config.bytes)
        if ((& $hashBytes $bytes) -cne [string]$config.sha256) { throw "Installer configuration snapshot hash failed: $snapshot" }
        if ($Action -eq 'Restore' -and [IO.File]::Exists([string]$config.path)) {
            $present = & $readBytes ([string]$config.path) 4194304
            if ((& $hashBytes $present) -cne [string]$config.sha256) { throw "Configuration changed after capture; recovery snapshot retained at $snapshot" }
        } elseif ($Action -eq 'Restore' -and -not [IO.File]::Exists([string]$config.path) -and -not ([string]$config.path).StartsWith($repo + [IO.Path]::DirectorySeparatorChar, $comparison)) {
            throw "External configuration is missing; recovery snapshot retained at $snapshot"
        }
    }
    if ($Action -eq 'Restore') {
        foreach ($config in @($state.configurations)) {
            if (-not [IO.File]::Exists([string]$config.path)) {
                $options = [IO.FileStreamOptions]::new()
                $options.Mode = [IO.FileMode]::CreateNew
                $options.Access = [IO.FileAccess]::Write
                $options.Share = [IO.FileShare]::None
                if (-not $IsWindows) { $options.UnixCreateMode = [IO.UnixFileMode][int]$config.unixMode }
                $stream = [IO.FileStream]::new([string]$config.path, $options)
                $stream.Dispose()
                if ($IsWindows) {
                    $acl = [Security.AccessControl.FileSecurity]::new()
                    $acl.SetSecurityDescriptorSddlForm([string]$config.sddl)
                    Set-Acl -LiteralPath ([string]$config.path) -AclObject $acl
                }
                [IO.File]::WriteAllBytes([string]$config.path, [Convert]::FromBase64String([string]$config.bytes))
            }
        }
    }
    return $state
}

function Get-YurunaInstallerConfigPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $current = Join-Path $RepoRoot 'config/current/test.config.yml'
    if (-not $env:YURUNA_CONFIG_PATH) { return $current }
    $legacy = Join-Path $RepoRoot 'operate/test.config.yml'
    $canonicalPath = {
        param([string]$Path)
        $MaxLinks = 40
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
    $legacyPath = & $canonicalPath $legacy
    $selectedPath = & $canonicalPath $env:YURUNA_CONFIG_PATH
    if ($legacyPath.Resolved -and $selectedPath.Resolved -and
        [string]::Equals($legacyPath.Path, $selectedPath.Path, [StringComparison]::OrdinalIgnoreCase)) {
        return $current
    }
    return $env:YURUNA_CONFIG_PATH
}

# --- REGION: Host service port lookup
# Read hostService.port from test.config.yml WITHOUT powershell-yaml: the
# module may not be installed yet at this point in the bootstrap. Returns 0
# when the file/key is absent so the caller falls back to the 8080 default.
function Get-HostServicePort {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$ConfigPath)
    try {
        $lines = Get-Content -LiteralPath $ConfigPath -ErrorAction Stop
    } catch {
        Write-Verbose "Could not read $ConfigPath for the host service port: $($_.Exception.Message)"
        return 0
    }
    $inBlock = $false
    foreach ($line in $lines) {
        if ($line -match '^\s*#') { continue }
        if ($line -match '^hostService:\s*$') { $inBlock = $true; continue }
        if ($inBlock) {
            if ($line -match '^\S') { break }                 # next top-level key ends the block
            if ($line -match '^\s+port:\s*(\d+)') { return [int]$Matches[1] }
        }
    }
    return 0
}

# --- REGION: https://yuruna.link/429fb30b-000a
# Stop Yuruna processes before renaming the checkout.
# taskkill /T /F is deliberate: a soft Ctrl+C only requests "exit after the
# current cycle", which can pin the checkout for a full VM cycle. VMs untouched.
function Stop-YurunaProcess {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$YurunaDir)

    $candidatePids = New-Object System.Collections.Generic.List[int]

    # One process listing serves the command-line match in (2) and the
    # identity check of every PID read in (1); each Win32_Process query
    # enumerates the whole process table.
    $patterns = @('Start-TestRunner.ps1','Invoke-InnerRunner.ps1','Debug-TestSequence.ps1','Start-HostService.ps1','.host-service.ps1','Start-SyzygyService.ps1','.syzygy-service.ps1','Start-HostAddressBeacon.ps1','Start-ConfigurationService.ps1')
    $commandLines = @{}
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue)) {
        if ($p.CommandLine) { $commandLines[[int]$p.ProcessID] = [string]$p.CommandLine }
    }

    # (1) PID files under the runtime dir (env override wins, else the
    #     <testRoot>/status/runtime default the runner uses).
    $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR }
                  elseif ($YurunaDir) { Join-Path $YurunaDir 'data\runtime' }
                  else { $null }
    if ($runtimeDir -and (Test-Path -LiteralPath $runtimeDir)) {
        foreach ($pidName in 'runner.pid','inner.pid','server.pid') {
            $pidFile = Join-Path $runtimeDir $pidName
            if (-not (Test-Path -LiteralPath $pidFile)) { continue }
            try {
                $raw = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction Stop).Trim()
                $n = 0
                if (-not [int]::TryParse($raw, [ref]$n)) { continue }
                $startFile = Join-Path $runtimeDir ($pidName -replace '\.pid$', '.start')
                if (Test-YurunaPidFileOwner -ProcessID $n -CommandLine ([string]$commandLines[$n]) -Pattern $patterns -StartFile $startFile) {
                    $candidatePids.Add($n)
                } else {
                    Write-Verbose "  skipping pid $n from ${pidName}: it runs no Yuruna script and its start time does not match (stale/recycled PID file?)"
                }
            } catch { Write-Verbose "Could not read ${pidFile}: $($_.Exception.Message)" }
        }
    }

    # (2) Command-line pattern match.
    foreach ($entry in $commandLines.GetEnumerator()) {
        foreach ($pat in $patterns) {
            if ($entry.Value -like "*$pat*") { $candidatePids.Add([int]$entry.Key); break }
        }
    }

    # (3) Service-port listener(s): the configured host-service port plus the
    #     8080 default, and the Syzygy service's 8081 default.
    $ports = New-Object System.Collections.Generic.List[int]
    $ports.Add(8080)
    $ports.Add(8081)
    if ($YurunaDir) {
        $cfg = Get-YurunaInstallerConfigPath -RepoRoot $YurunaDir
        if (Test-Path -LiteralPath $cfg) {
            $configuredPort = Get-HostServicePort -ConfigPath $cfg
            if ($configuredPort -gt 0) { $ports.Add($configuredPort) }
        }
    }
    foreach ($port in ($ports | Select-Object -Unique)) {
        try {
            $conns = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
            foreach ($c in $conns) { if ($c.OwningProcess) { $candidatePids.Add([int]$c.OwningProcess) } }
        } catch { Write-Verbose "port $port check skipped: $($_.Exception.Message)" }
    }

    # Never target our own process; dedupe so a service found via two channels
    # is killed once.
    $targetPids = @($candidatePids | Where-Object { $_ -gt 0 -and $_ -ne $PID } | Select-Object -Unique)
    if ($targetPids.Count -eq 0) {
        Write-Step '  no running Yuruna runner / host service found'
        return
    }

    # Wait only on PIDs actually stopped: port 8080's http.sys owner (pid 4) never exits.
    # See https://yuruna.link/429fb30b-000a
    $stoppedPids = New-Object System.Collections.Generic.List[int]

    foreach ($targetPid in $targetPids) {
        $proc  = Get-Process -ID $targetPid -ErrorAction SilentlyContinue
        if (-not $proc) { continue }   # already gone (e.g. killed as a child of an earlier target's tree)
        # Identity-validate: only stop actual PowerShell processes (the runner /
        # inner / host service are all pwsh). A PID read from a stale PID file
        # may have been recycled by the OS to an unrelated process -- never
        # taskkill /T /F an innocent recycled PID's whole tree.
        if ($proc.ProcessName -notmatch '^(pwsh|powershell)$') {
            Write-Verbose "  skipping pid $targetPid ($($proc.ProcessName)) -- not a PowerShell process (stale/recycled PID file?)"
            continue
        }
        $label = "$($proc.ProcessName) (pid $targetPid)"
        if (-not $PSCmdlet.ShouldProcess($label, 'Force-stop Yuruna service and its child processes')) { continue }
        Write-Step "  stopping $label and its child processes"
        # taskkill /T /F hard-terminates the whole tree. Guard the native call:
        # taskkill exits 128 when the PID is already gone (it may have died as a
        # child of an earlier target's /T tree), and under this script's
        # $ErrorActionPreference='Stop' + $PSNativeCommandUseErrorActionPreference
        # (default $true on PS 7.4+) a non-zero native exit throws -- which would
        # abort the whole install. Swallow it and fall back to Stop-Process.
        try {
            & taskkill.exe /PID $targetPid /T /F *>$null
        } catch {
            Write-Verbose "taskkill /PID $targetPid failed ($($_.Exception.Message)); falling back to Stop-Process."
            Stop-Process -ID $targetPid -Force -ErrorAction SilentlyContinue
        }
        $stoppedPids.Add($targetPid)
    }

    # Wait for every process we stopped to actually exit before returning -- the
    # caller renames the checkout aside next (Assert-YurunaCheckoutMovable + the
    # update/re-clone), which fails while any of these still holds a handle
    # inside the tree.
    if ($stoppedPids.Count -eq 0) { return }
    $deadline = (Get-Date).AddSeconds(20)
    $alive = @()
    do {
        $alive = @($stoppedPids | Where-Object { Get-Process -ID $_ -ErrorAction SilentlyContinue })
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    if ($alive.Count -gt 0) {
        Write-InstallerWarning "  PID(s) $($alive -join ', ') did not exit within 20s and may still hold the checkout; re-run the installer if the update step reports the checkout is in use."
    }
}

# --- REGION: https://yuruna.link/429fb30b-000d
# Invariant: always [System.IO.Directory]::Move; sibling destinations only.
function Move-YurunaDirectory {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To
    )
    if (-not $PSCmdlet.ShouldProcess($From, "Rename to '$To'")) { return $false }
    try {
        [System.IO.Directory]::Move($From, $To)
    } catch {
        # Unwrap the MethodInvocationException so callers report the underlying
        # "Access to the path ... is denied" rather than a nested calling-Move
        # sentence the operator has to read past.
        $inner = $_.Exception
        if ($inner.InnerException) { $inner = $inner.InnerException }
        throw $inner
    }
    return $true
}

# A re-clone that fails must not leave the host with no checkout: whatever the
# clone left is removed and the checkout moved aside is put back, then used as
# it was, as the shell installers' reclone_checkout does. $false when it could
# not be put back, so the caller stops and names where it is.
function Restore-YurunaCheckoutAfterFailedClone {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Backup,
        [Parameter(Mandatory)][string]$Remote,
        [Parameter(Mandatory)][string]$Branch,
        [int]$ExitCode
    )
    if (-not $PSCmdlet.ShouldProcess($Path, "Put back '$Backup'")) { return $false }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue }
    # Something still at the path would take the moved checkout inside it.
    if (Test-Path -LiteralPath $Path) { return $false }
    try { $null = Move-YurunaDirectory -From $Backup -To $Path } catch { return $false }
    Add-InstallIssue "Re-cloning from $Remote ('$Branch') failed (exit $ExitCode), so the previous checkout was put back at $Path and used as-is. Re-run the installer once the remote and the ref are reachable."
    return $true
}

# --- REGION: Preflight: the checkout is not held open
# See https://yuruna.link/429fb30b-000e
# A failed probe WARNS and the install continues -- it never vetoes the run.
function Test-YurunaPathInside {
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Path, [Parameter(Mandatory)][string]$Root)
    if (-not $Path) { return $false }
    return ($Path -eq $Root -or $Path.StartsWith($Root + '\', [System.StringComparison]::OrdinalIgnoreCase))
}

# Merge a probe directory back over the checkout. Both names exist after a copy-then-delete
# move, which leaves the repo unusable until they are one directory. The sides are disjoint
# except for byte-identical files whose delete did not run, so overwriting is safe. Remove
# the probe only when every entry came back.
function Restore-YurunaCheckoutFromProbe {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Probe,
        [Parameter(Mandatory)][string]$Checkout
    )
    if (-not $PSCmdlet.ShouldProcess($Probe, "Merge back into '$Checkout'")) { return $false }
    $prefix = $Probe.TrimEnd('\').Length
    $failed = 0
    $copied = 0
    foreach ($item in @(Get-ChildItem -LiteralPath $Probe -Recurse -Force -ErrorAction SilentlyContinue)) {
        $rel  = $item.FullName.Substring($prefix).TrimStart('\')
        $dest = Join-Path $Checkout $rel
        try {
            if ($item.PSIsContainer) {
                if (-not (Test-Path -LiteralPath $dest)) {
                    New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop | Out-Null
                }
            } else {
                $destDir = Split-Path -Parent $dest
                if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
                    New-Item -ItemType Directory -Path $destDir -Force -ErrorAction Stop | Out-Null
                }
                Copy-Item -LiteralPath $item.FullName -Destination $dest -Force -ErrorAction Stop
                $copied++
            }
        } catch {
            $failed++
            Write-InstallerWarning "  could not restore '$rel': $($_.Exception.Message)"
        }
    }
    if ($failed -gt 0) {
        Write-InstallerWarning "  restored $copied file(s), $failed failed -- leaving '$Probe' in place."
        return $false
    }
    Write-Step "  restored $copied file(s) into $Checkout"
    Remove-Item -LiteralPath $Probe -Recurse -Force -ErrorAction SilentlyContinue
    return $true
}

function Assert-YurunaCheckoutMovable {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Dir)

    $full  = [System.IO.Path]::GetFullPath($Dir).TrimEnd('\')
    $probe = "$full.locktest"

    # Drop a self-inflicted lock: a working directory inside the tree pins every parent against
    # rename. Set-Location moves only the PowerShell location, so the OS-level directory has to
    # move too. See https://yuruna.link/429fb30b-000e
    $parent = Split-Path -Parent $full
    $psCwd  = [System.IO.Path]::GetFullPath((Get-Location).ProviderPath).TrimEnd('\')
    $osCwd  = ''
    try { $osCwd = [System.IO.Path]::GetFullPath([System.Environment]::CurrentDirectory).TrimEnd('\') }
    catch { $osCwd = '' }
    $stepped = $false
    if (Test-YurunaPathInside -Path $psCwd -Root $full) {
        Set-Location -LiteralPath $parent
        $stepped = $true
    }
    if (Test-YurunaPathInside -Path $osCwd -Root $full) {
        try {
            [System.IO.Directory]::SetCurrentDirectory($parent)
            $stepped = $true
        } catch {
            Write-InstallerWarning "Could not move this process's working directory out of '$Dir' ($($_.Exception.Message)); it will keep the checkout pinned against a rename."
        }
    }
    if ($stepped) {
        Write-InstallerWarning "Stepped out of '$Dir' -- the installer was launched from inside the checkout, which would block updating it."
    }

    # Recover from a probe an interrupted run left behind: the whole checkout under the probe name,
    # or the tree split across both names. This runs before the nothing-to-move check because .git
    # can sit on the probe side, and a checkout without .git reads as "never cloned".
    if ((Test-Path -LiteralPath $probe) -and -not (Test-Path -LiteralPath $full)) {
        Write-InstallerWarning "Found the checkout under the probe name '$probe' -- renaming it back to '$Dir'."
        try {
            $null = Move-YurunaDirectory -From $probe -To $full
        } catch {
            Write-InstallerError "'$Dir' is missing and could not be renamed back from '$probe': $($_.Exception.Message). Rename it back manually, then re-run."
        }
    }
    if (Test-Path -LiteralPath $probe) {
        Write-InstallerWarning "Part of the checkout is under '$probe' -- merging it back into '$Dir'."
        if (-not (Restore-YurunaCheckoutFromProbe -Probe $probe -Checkout $full)) {
            Write-InstallerError "Could not merge '$probe' back into '$Dir'. Copy its contents over '$Dir' manually (they belong to that checkout), remove it, then re-run."
        }
    }

    # A first-time clone creates the dir, so there is nothing to move.
    if (-not (Test-Path -LiteralPath (Join-Path $full '.git'))) { return }

    $probeMoved = $false
    try {
        $probeMoved = Move-YurunaDirectory -From $full -To $probe
    } catch {
        Write-InstallerWarning ''
        Write-InstallerWarning '========'
        Write-InstallerWarning "  The Yuruna checkout cannot be renamed right now:"
        Write-InstallerWarning "    $Dir"
        Write-InstallerWarning "    $($_.Exception.Message)"
        Write-InstallerWarning ''
        Write-InstallerWarning '  Nothing was moved -- the checkout is untouched. Updating it'
        Write-InstallerWarning '  with git does not need the rename, so the install continues;'
        Write-InstallerWarning '  only a re-clone (needed when the pull cannot fast-forward)'
        Write-InstallerWarning '  would fail here.'
        Write-InstallerWarning ''
        Write-InstallerWarning '  To clear it: close any shell sitting inside the checkout'
        Write-InstallerWarning '  (cd elsewhere) and any editor (VS Code) or Explorer window'
        Write-InstallerWarning '  holding it open.'
        Write-InstallerWarning '========'
        Write-InstallerWarning ''
        return
    }
    if (-not $probeMoved) { return }

    # The tree is under the probe name now, so getting it back matters more than
    # anything the probe was testing. Retry: a scanner or indexer that grabbed
    # the directory in the last few milliseconds clears on its own.
    $restoreError = 'the rename did not run'
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            if (Move-YurunaDirectory -From $probe -To $full) { return }
        } catch {
            $restoreError = $_.Exception.Message
            Start-Sleep -Milliseconds 400
        }
    }
    Write-InstallerError "Verified '$Dir' is movable but could not restore it from the probe name '$probe': $restoreError. Rename '$probe' back to '$Dir' manually, then re-run."
}

# --- REGION: Preserve running service VMs
# See https://yuruna.link/429fb30b-000c
function Test-CachingProxyServiceRunning {
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$VMName = 'yuruna-caching-proxy-service')
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { return $false }
    $vm = Get-VM -Name $VMName -ErrorAction SilentlyContinue
    return ($vm -and $vm.State -eq 'Running')
}

$script:InstallSucceeded    = $false
$script:InstallError        = $null
$script:YurunaBackupCreated = $null
try {

if (Test-CachingProxyServiceRunning) {
    Write-Step 'yuruna-caching-proxy-service VM is running -- preserving cached content (no Stop-YurunaVM / Remove-YurunaVM in this installer)'
}

# Unattended, nothing is stopped and no recovery state is captured: the host
# controller stopped what had to stop, with its identity check, and holds the
# launch record; the listener keeps serving and the checkout does not move. A
# live runner was refused by the preflight.
$script:InstallerSnapshotPath = Join-Path $HOME ('.yuruna/installer-state/' + [guid]::NewGuid().ToString('N') + '/state.json')
if ($Unattended) {
    Write-Step 'Leaving the host service running (unattended)'
} else {
$capturedInstallerState = Invoke-YurunaInstallerState -Action Capture -RepoRoot $YurunaDir -SnapshotPath $script:InstallerSnapshotPath
if ($capturedInstallerState) { Write-Step "Private installer recovery state: $script:InstallerSnapshotPath" }

Write-Step 'Stopping anything that would block a repo update (runner + host service; VMs preserved)'
Stop-YurunaProcess -YurunaDir $YurunaDir

Write-Step 'Checking the Yuruna checkout is not locked by a shell / editor / Explorer'
Assert-YurunaCheckoutMovable -Dir $YurunaDir
}

# --- REGION: winget availability
# See https://yuruna.link/429fb30b-001c
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-InstallerError @'
winget is not available on this system. Install "App Installer" from the
Microsoft Store (or update Windows) and re-run this script.
'@
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$FriendlyName = $ID,
        # 'machine' for anything a second account on this host has to run;
        # winget's default otherwise, which some packages only ship per-user.
        [ValidateSet('', 'machine', 'user')][string]$Scope = '',
        [string]$Version
    )
    # Only on install: an upgrade keeps the scope the installed copy has, and
    # asking for a different one there fails the upgrade instead of moving it.
    $scopeArg = if ($Scope) { @('--scope', $Scope) } else { @() }
    $versionArg = if ($Version) { @('--version', $Version) } else { @() }
    $installed = winget list --id $ID --exact --source winget --accept-source-agreements 2>$null |
        Select-String -SimpleMatch $ID
    # Unelevated, only a copy installed for this account is upgraded: winget
    # would raise a UAC prompt of its own for a machine-wide one. An absent
    # package is installed for this account alone.
    $userCopy = $null
    if ($installed -and $script:RunUnelevated) {
        $userCopy = winget list --id $ID --exact --source winget --scope user --accept-source-agreements 2>$null |
            Select-String -SimpleMatch $ID
    }
    if (-not $installed -and $script:RunUnelevated -and -not $Scope) { $scopeArg = @('--scope', 'user') }
    if ($installed -and $script:RunUnelevated -and -not $userCopy) {
        $script:LeftForElevation[$ID] = $true
        Write-Step "  $FriendlyName is installed for the machine -- left at its version (this run is not elevated)"
    } elseif ($installed) {
        # Unelevated, the upgrade is held to this account's copy: a machine-wide
        # copy of the same id would be ambiguous or raise a UAC prompt.
        $upgradeScopeArg = if ($script:RunUnelevated) { @('--scope', 'user') } else { @() }
        Write-Step "  upgrading $FriendlyName (if outdated)"
        winget upgrade --id $ID --exact --silent --source winget @upgradeScopeArg @versionArg `
            --accept-package-agreements --accept-source-agreements `
            --disable-interactivity 2>&1 |
            Where-Object { $_ -notmatch 'No applicable upgrade|No installed package' } |
            ForEach-Object { Write-Output "     $_" }
        # winget exits non-zero when nothing is outdated, which is a success
        # here; the filter above already dropped those two messages, so only a
        # real failure is worth recording.
        if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne -1978335189) {
            Add-InstallIssue "winget could not upgrade $FriendlyName (exit $LASTEXITCODE); the version already on this machine is what the rest of the install used."
        }
    } else {
        Write-Step "  installing $FriendlyName"
        winget install --id $ID --exact --silent --source winget @scopeArg @versionArg `
            --accept-package-agreements --accept-source-agreements `
            --disable-interactivity
        if ($LASTEXITCODE -ne 0) {
            Add-InstallIssue "winget could not install $FriendlyName (exit $LASTEXITCODE). Re-running this installer retries it."
        }
    }
}

# --- REGION: winget package versions
# The installed version of one package and, when winget has a newer one, the
# version it would upgrade to, read from its `winget list` row. The table's
# headers follow the display language, so the row is read by its tokens: the
# package id, the installed version, the available version when there is one,
# then the source. A row that cannot be found reads as $null: unknown, not current.
function ConvertFrom-WingetListRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Line,
        [Parameter(Mandatory)][string]$ID
    )
    foreach ($text in @($Line)) {
        $tokens = @(([string]$text).Trim() -split '\s+' | Where-Object { $_ })
        $at = -1
        for ($i = 0; $i -lt $tokens.Count; $i++) {
            if ($tokens[$i] -ieq $ID) { $at = $i; break }
        }
        if ($at -lt 0) { continue }
        $rest = New-Object System.Collections.Generic.List[string]
        $i = $at + 1
        while ($i -lt $tokens.Count) {
            # winget writes '< 2.1' for a version it can only bound.
            if (($tokens[$i] -eq '<' -or $tokens[$i] -eq '>') -and ($i + 1) -lt $tokens.Count) {
                $rest.Add($tokens[$i] + ' ' + $tokens[$i + 1])
                $i += 2
                continue
            }
            $rest.Add($tokens[$i])
            $i++
        }
        if ($rest.Count -gt 0 -and $rest[$rest.Count - 1] -ieq 'winget') { $rest.RemoveAt($rest.Count - 1) }
        if ($rest.Count -eq 0) { continue }
        $available = $null
        if ($rest.Count -ge 2) { $available = $rest[1] }
        return [pscustomobject]@{ Installed = $rest[0]; Available = $available }
    }
    return $null
}

function Get-WingetPackageVersion {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ID)
    $listed = @(winget list --id $ID --exact --source winget --accept-source-agreements 2>$null | ForEach-Object { "$_" })
    return (ConvertFrom-WingetListRow -Line $listed -ID $ID)
}

# --- REGION: Get-WindowsAdkTargetVersion
function Get-WindowsAdkTargetVersion {
    [CmdletBinding()]
    [OutputType([version])]
    param([AllowEmptyString()][string]$Installed)

    # The 26100 ADK covers the regular Windows fleet. The 28000 ADK targets
    # 26H1 and has the same winget package ID and minimum OS. Keep existing
    # 28000 installations on their servicing family instead of crossing it.
    # https://learn.microsoft.com/windows-hardware/get-started/adk-install
    $target = if ($Installed -match '^10\.1\.28000\.') { [version]'10.1.28000.3481' } else { [version]'10.1.26100.9457' }
    $versions = @(winget show --id 'Microsoft.WindowsADK' --exact --source winget --versions --accept-source-agreements --disable-interactivity 2>$null)
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in $versions) {
            $candidate = $null
            if ([version]::TryParse(([string]$line).Trim(), [ref]$candidate) -and $candidate.Major -eq 10 -and
                $candidate.Minor -eq 1 -and $candidate.Build -eq $target.Build -and $candidate -gt $target) {
                $target = $candidate
            }
        }
    }
    $present = $null
    if ([version]::TryParse($Installed, [ref]$present) -and $present -gt $target) { return $present }
    return $target
}

# --- REGION: Get-YurunaTesseractVersion
function Get-YurunaTesseractVersion {
    [CmdletBinding()]
    [OutputType([version])]
    param([AllowEmptyString()][string]$Path, [switch]$ManagedMachine)

    if (-not $Path) { return $null }
    $version = $null
    try {
        $fileVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path).ProductVersion
        if ($fileVersion -match '^v?(\d+\.\d+\.\d+(?:\.\d+)?)' -and [version]::TryParse($Matches[1], [ref]$version)) { return $version }
        # Some managed builds have no file version resource. Probe only the
        # machine package in Program Files, never an executable from a user path.
        if ($ManagedMachine) {
            $banner = & $Path --version 2>$null | Select-Object -First 1
            if ($LASTEXITCODE -eq 0 -and $banner -match '^tesseract\s+v?(\d+\.\d+\.\d+(?:\.\d+)?)' -and
                [version]::TryParse($Matches[1], [ref]$version)) { return $version }
        }
    } catch { Write-Verbose "Could not verify Tesseract at '$Path': $($_.Exception.Message)" }
    return $null
}

# --- REGION: PowerShell upgrade after this run
# An active interpreter can block package activation or be closed by its
# installer. The Windows PowerShell helper waits for pwsh to exit, verifies
# the active version after WinGet finishes, then opens the handoff window.
# See https://yuruna.link/429fb30b-001b
function Get-PwshUpgradePlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Edition,
        [AllowNull()]$Listed,
        [string]$RunningVersion
    )
    # Windows PowerShell upgrades pwsh itself in the bootstrap stage.
    if ($Edition -ne 'Core' -or $null -eq $Listed) { return $null }
    $installed = if ($RunningVersion) { $RunningVersion } else { [string]$Listed.Installed }
    $actual = $null
    $recorded = $null
    $available = $null
    # WinGet's fourth zero is MSIX's package revision, absent from pwsh -v.
    $zeroRevision = '^(\d+\.\d+\.\d+)\.0$'
    if (-not [version]::TryParse(($installed -replace $zeroRevision, '$1'), [ref]$actual)) { return $null }
    if ([version]::TryParse(([string]$Listed.Installed -replace $zeroRevision, '$1'), [ref]$recorded) -and $recorded -gt $actual) {
        # A newer package is already registered. Another upgrade cannot make
        # an old copy earlier on PATH yield to the newer command.
        return [pscustomobject]@{ From = $installed; To = [string]$Listed.Installed; ActivationPending = $true }
    }
    if (-not [version]::TryParse(([string]$Listed.Available -replace $zeroRevision, '$1'), [ref]$available) -or
        $actual -ge $available) { return $null }
    return [pscustomobject]@{ From = $installed; To = [string]$Listed.Available; ActivationPending = $false }
}

function New-PwshUpgradeHelperScript {
    <#
    .SYNOPSIS
        The Windows PowerShell script that runs the PowerShell upgrade once the installer has exited.
    .DESCRIPTION
        Pure; returns the script text. It runs under powershell.exe, so it uses
        nothing PowerShell 5.1 lacks. It waits at most WaitSeconds for the
        installer's process, and writes a line that starts with 'RESULT:' last,
        which the next run of the installer reads back.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds a script string; changes nothing.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][int]$InstallerProcessID,
        [Parameter(Mandatory)][string]$UpgradeLogPath,
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To,
        [AllowEmptyString()][string]$HandoffCommand = '',
        [AllowEmptyString()][string]$HelperDirectory = '',
        [ValidateRange(1, 86400)][int]$WaitSeconds = 7200,
        # The pwsh the upgrade leaves behind, found by name after the upgrade.
        [ValidateNotNullOrEmpty()][string]$PwshName = 'pwsh'
    )
    $quote = { param($value) "'" + ([string]$value).Replace("'", "''") + "'" }
    $head = @(
        "`$log = $(& $quote $UpgradeLogPath)"
        "`$from = $(& $quote $From)"
        "`$to = $(& $quote $To)"
        "`$installer = $InstallerProcessID"
        "`$waitMs = $([int64]$WaitSeconds * 1000)"
        "`$handoff = $(& $quote $HandoffCommand)"
        "`$helperDir = $(& $quote $HelperDirectory)"
        "`$pwshName = $(& $quote $PwshName)"
        "`$recovery = $(& $quote (Get-PwshMachineRecovery))"
    ) -join "`r`n"
    $body = @'
$ErrorActionPreference = 'Continue'
function Write-UpgradeLog {
    param([string]$Message)
    Add-Content -LiteralPath $log -Value ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') + ' ' + $Message) -ErrorAction SilentlyContinue
}
Write-UpgradeLog ('PowerShell ' + $from + ' -> ' + $to + ': waiting for the installer (process ' + $installer + ') to exit')
$process = Get-Process -ID $installer -ErrorAction SilentlyContinue
if ($process -and -not $process.WaitForExit($waitMs)) {
    Write-UpgradeLog ('RESULT: not run -- the installer was still running after ' + ($waitMs / 60000) + ' minutes; upgrade from Windows PowerShell with: winget upgrade --id Microsoft.PowerShell')
    exit 1
}
Write-UpgradeLog 'running: winget upgrade --id Microsoft.PowerShell --exact --silent --source winget'
$output = & winget upgrade --id 'Microsoft.PowerShell' --exact --silent --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1
$code = $LASTEXITCODE
foreach ($line in @($output)) {
    $text = ([string]$line).Trim()
    if ($text) { Write-UpgradeLog ('  ' + $text) }
}
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
if ($machinePath) { $env:Path = $machinePath + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') }
$pwsh = Get-Command $pwshName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$now = ''
if ($pwsh) { $now = [string](& $pwsh.Source -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>$null | Select-Object -First 1) }
if (-not $now) { $now = 'unknown' }
# -1978335189 is winget's "no applicable upgrade".
$targetVersion = $null
$activeVersion = $null
$zeroRevision = '^(\d+\.\d+\.\d+)\.0$'
$verified = [version]::TryParse(($to -replace $zeroRevision, '$1'), [ref]$targetVersion) -and
    [version]::TryParse(($now -replace $zeroRevision, '$1'), [ref]$activeVersion) -and $activeVersion -ge $targetVersion
$upgradeFailed = $code -notin 0, -1978335189
if ($upgradeFailed) {
    $verdict = 'failed'
} elseif (-not $verified) {
    $verdict = 'target version not active'
} elseif ($code -eq 0) {
    $verdict = 'upgraded'
} else {
    $verdict = 'no applicable upgrade'
}
if (-not $verified) { Write-UpgradeLog $recovery }
Write-UpgradeLog ('RESULT: ' + $verdict + ' (winget exit ' + $code + '); pwsh is now ' + $now)
if ($handoff) {
    if ($pwsh) {
        try { Start-Process -FilePath $pwsh.Source -ArgumentList @('-NoExit', '-NoLogo', '-EncodedCommand', $handoff) | Out-Null }
        catch { Write-UpgradeLog ('could not open the pwsh window for the next steps: ' + $_.Exception.Message) }
    } else {
        Write-UpgradeLog 'could not open the pwsh window for the next steps: pwsh is not on PATH'
    }
}
if ($helperDir) { Remove-Item -LiteralPath $helperDir -Recurse -Force -ErrorAction SilentlyContinue }
if ($upgradeFailed -or -not $verified) { exit 1 }
'@
    return ($head + "`r`n" + ($body -replace "`r?`n", "`r`n"))
}

function Start-PwshUpgradeAfterExit {
    <#
    .SYNOPSIS
        Write the upgrade script into a new folder only Administrators and SYSTEM can write, and start it hidden under Windows PowerShell.
    .DESCRIPTION
        The script runs elevated, so it never sits in a folder this account
        could write unelevated, for the reason the elevated stage itself runs
        from such a folder. Any failure is thrown for the caller to report.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runs only from the installer, which already acts without confirmation.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$UpgradeLogPath,
        [AllowEmptyString()][string]$HandoffCommand = ''
    )
    $dir = Join-Path $env:ProgramData ('yuruna\pwsh-upgrade-' + [guid]::NewGuid().ToString('N'))
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-32-544', 'S-1-5-18')) {
        $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier $sid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    [void][System.IO.FileSystemAclExtensions]::CreateDirectory($security, $dir)
    $helper = Join-Path $dir 'upgrade-powershell.ps1'
    $text = New-PwshUpgradeHelperScript -InstallerProcessID $PID -UpgradeLogPath $UpgradeLogPath -From $Plan.From -To $Plan.To `
        -HandoffCommand $HandoffCommand -HelperDirectory $dir
    [IO.File]::WriteAllText($helper, $text, [Text.Encoding]::ASCII)
    $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $shell -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$helper`"") | Out-Null
}

# The RESULT line of the newest upgrade log an earlier run left in this folder.
function Get-LastPwshUpgradeResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyString()][string]$LogDirectory)
    if (-not $LogDirectory -or -not (Test-Path -LiteralPath $LogDirectory -PathType Container)) { return $null }
    $newest = Get-ChildItem -LiteralPath $LogDirectory -Filter '*.pwsh-upgrade.log' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if (-not $newest) { return $null }
    $result = @(Get-Content -LiteralPath $newest.FullName -ErrorAction SilentlyContinue | Where-Object { "$_" -match '\sRESULT: ' }) | Select-Object -Last 1
    # Each line starts with its UTC time.
    if ($result) { $result = "$result" -replace '^\S+\s+', '' } else { $result = 'no RESULT line: the upgrade did not finish, or is still running' }
    return [pscustomobject]@{ Path = $newest.FullName; Result = $result }
}

# --- REGION: Install platform packages
Write-Step 'Installing / upgrading required packages via winget'
# Bootstrap can upgrade pwsh from Windows PowerShell. Under pwsh, defer the
# upgrade to a Windows PowerShell helper after this process exits.
# See https://yuruna.link/429fb30b-001b
$script:PwshUpgrade = $null
$script:HandoffCommand = ''
if ($PSVersionTable.PSEdition -eq 'Core') {
    $earlierUpgrade = Get-LastPwshUpgradeResult -LogDirectory (Split-Path -Parent $LogPath)
    if ($earlierUpgrade) {
        Write-Step "  the PowerShell upgrade an earlier run left: $($earlierUpgrade.Result) (log: $($earlierUpgrade.Path))"
    }
    $pwshListed = $null
    try { $pwshListed = Get-WingetPackageVersion -ID 'Microsoft.PowerShell' } catch { $pwshListed = $null }
    $pwshPlan = Get-PwshUpgradePlan -Edition $PSVersionTable.PSEdition -Listed $pwshListed -RunningVersion ([string]$PSVersionTable.PSVersion)
    if ($pwshPlan -and -not $pwshPlan.ActivationPending) { $script:PwshUpgrade = $pwshPlan }
    if ($script:PwshUpgrade -and $script:RunUnelevated) {
        # The upgrade helper runs elevated from a folder only Administrators can
        # write, which an unelevated run cannot create.
        Write-Step "  PowerShell 7 is the running interpreter ($($PSVersionTable.PSVersion)); winget offers $($script:PwshUpgrade.To) -- left for an elevated run (this one is not elevated)"
        $script:LeftForElevation['Microsoft.PowerShell'] = $true
        $script:PwshUpgrade = $null
    } elseif ($script:PwshUpgrade -and $Unattended) {
        Write-Step "  PowerShell 7 is the running interpreter ($($PSVersionTable.PSVersion)); winget offers $($script:PwshUpgrade.To) -- recorded for the host controller, which upgrades it after this run"
    } elseif ($script:PwshUpgrade) {
        Write-Step "  PowerShell 7 is the running interpreter ($($PSVersionTable.PSVersion)); winget offers $($script:PwshUpgrade.To) -- the upgrade runs in a separate Windows PowerShell process once this installer exits (upgrading now would terminate it)"
    } elseif ($pwshPlan -and $pwshPlan.ActivationPending) {
        Add-InstallIssue "WinGet lists PowerShell $($pwshPlan.To) but this installer is running $($pwshPlan.From). Run Get-Command pwsh -All as the Yuruna account and check PATH or the MSIX registration.`n$(Get-PwshMachineRecovery)"
    } elseif ($pwshListed) {
        Write-Step "  PowerShell 7 is the running interpreter ($($PSVersionTable.PSVersion)); winget reported no newer version for it"
    } else {
        # The version check at the end still says whether it meets the floor.
        Write-Step "  PowerShell 7 is the running interpreter ($($PSVersionTable.PSVersion)); winget did not report its package, so no upgrade is scheduled. Update it from Windows PowerShell: winget upgrade --id Microsoft.PowerShell"
    }
} else {
    Install-WingetPackage -ID 'Microsoft.PowerShell'          -FriendlyName 'PowerShell 7' -Scope machine
}
# With -AllUsers, Git and the GitHub CLI are installed for the machine by name:
# without a scope winget picks one, and both publish a user-scope installer.
$machineScopeForAllUsers = if ($AllUsers) { 'machine' } else { '' }
Install-WingetPackage -ID 'Git.Git'                           -FriendlyName 'Git (brings openssl.exe used by Ubuntu guest New-GuestVM.ps1 password hashing)' -Scope $machineScopeForAllUsers
$adkInstalled = Get-WingetPackageVersion -ID 'Microsoft.WindowsADK'
$adkTarget = Get-WindowsAdkTargetVersion -Installed ([string]$adkInstalled.Installed)
if ([string]$adkTarget -eq $adkInstalled.Installed) {
    Write-Step "  Windows ADK $adkTarget already installed"
} else {
    Install-WingetPackage -ID 'Microsoft.WindowsADK' -FriendlyName 'Windows ADK (Deployment Tools / oscdimg)' -Version ([string]$adkTarget)
}
Install-WingetPackage -ID 'SoftwareFreedomConservancy.QEMU'   -FriendlyName 'QEMU tools (qemu-img converts the qcow2 cloud images every extension-service guest boots from to VHDX)'

# --- REGION: Tesseract package selection
$tesseractManaged = Get-WingetPackageVersion -ID 'tesseract-ocr.tesseract'
$tesseractPath = Find-YurunaTesseract
$tesseractMachinePath = Find-YurunaTesseract -MachineOnly
$tesseractKnownMachine = [bool]($tesseractManaged -and $tesseractPath -and $tesseractPath -ieq $tesseractMachinePath)
$tesseractActive = Get-YurunaTesseractVersion -Path $tesseractPath -ManagedMachine:$tesseractKnownMachine
$tesseractRegistered = $null
$tesseractMeasuredManaged = [version]::TryParse([string]$tesseractManaged.Installed, [ref]$tesseractRegistered) -and
    $tesseractActive -and $tesseractActive -le $tesseractRegistered
if (-not $tesseractManaged -and (Get-WingetPackageVersion -ID 'UB-Mannheim.TesseractOCR')) {
    Write-InstallerWarning 'WinGet could not match the existing Tesseract installation to tesseract-ocr.tesseract. The legacy installation was kept. Review its installation and language data before migrating.'
} elseif ($tesseractPath -and -not ($tesseractKnownMachine -and $tesseractMeasuredManaged)) {
    Write-Step "  keeping Tesseract at '$tesseractPath'; WinGet did not identify it as the managed machine version"
} else {
    Install-WingetPackage -ID 'tesseract-ocr.tesseract' -FriendlyName 'Tesseract OCR'
}

# --- REGION: Host metrics exporter
# The host's own memory, CPU, disk and VM state as a scrapeable endpoint. A
# Hyper-V host can refuse a VM's memory allocation over a commit-charge spike
# that has cleared a minute later, and nothing else on the machine records the
# commit charge or the commit limit at that instant. Enable-TestAutomation.ps1
# converges its collectors, port and firewall scope afterward.
# Without -AllUsers an attended run only upgrades an installed exporter; the
# runner installs an absent one at its first cycle.
# See https://yuruna.link/429fb30b-001b
$exporterListed = $null
if (-not ($Unattended -or $AllUsers)) {
    try { $exporterListed = Get-WingetPackageVersion -ID 'Prometheus.WindowsExporter' } catch { $exporterListed = $null; Write-Verbose "winget did not list windows_exporter: $($_.Exception.Message)" }
}
if ($Unattended -or $AllUsers -or $exporterListed) {
    Install-WingetPackage -ID 'Prometheus.WindowsExporter'        -FriendlyName 'windows_exporter (publishes this host memory commit, CPU, disk and Hyper-V VM state on :9182)' -Scope machine
} else {
    Write-Step '  leaving windows_exporter to the test runner, which installs it at its first cycle (-AllUsers installs it now)'
}
Install-WingetPackage -ID 'GitHub.cli'                        -FriendlyName 'GitHub CLI (gh) -- run `gh auth login` after install to authenticate' -Scope $machineScopeForAllUsers

Write-Step 'Refreshing PATH in current session'
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path','User')

foreach ($cmd in 'git','pwsh') {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
        Write-InstallerWarning "$cmd not yet on PATH -- you may need to open a new terminal."
    }
}

$tesseractPath = Find-YurunaTesseract
if ($tesseractPath) {
    $tesseractManaged = Get-WingetPackageVersion -ID 'tesseract-ocr.tesseract'
    $tesseractKnownMachine = [bool]($tesseractManaged -and $tesseractPath -ieq (Find-YurunaTesseract -MachineOnly))
    $tesseractActive = Get-YurunaTesseractVersion -Path $tesseractPath -ManagedMachine:$tesseractKnownMachine
    if (-not $tesseractActive -or $tesseractActive -lt [version]'5.5.5') {
        $versionText = if ($tesseractActive) { "active version $tesseractActive" } else { 'active version unverified' }
        Write-InstallerWarning "Tesseract ($versionText at '$tesseractPath'): releases below 5.5.5 lack upstream security fixes. See https://github.com/tesseract-ocr/tesseract/releases/tag/5.5.5."
    }
}

# An executable in another user's profile is private to that user. An MSIX
# execution alias is per user even when its package is provisioned for all
# users, so check provisioning before treating the alias as user-only.
$pwshResolved = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pwshResolved -and $pwshResolved.Source -and $env:USERPROFILE) {
    $profileRoot = (Split-Path -Parent $env:USERPROFILE).TrimEnd('\') + '\'
    if ($pwshResolved.Source.StartsWith($profileRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $provisioned = $false
        if ($pwshResolved.Source -match '\\Microsoft\\WindowsApps\\' -and -not $script:RunUnelevated) {
            try {
                $provisioned = [bool](Get-AppxProvisionedPackage -Online -ErrorAction Stop |
                    Where-Object DisplayName -EQ 'Microsoft.PowerShell' | Select-Object -First 1)
            } catch { Write-Verbose "Could not read PowerShell MSIX provisioning: $($_.Exception.Message)" }
        }
        if (-not $provisioned) {
            Add-InstallIssue "Could not confirm PowerShell is available to other accounts ($($pwshResolved.Source)).`n$(Get-PwshMachineRecovery)"
        }
    }
}

# --- REGION: PowerShell modules
# Before the installer installs the pinned gallery package, it makes sure that
# the SHA-512 of the package agrees with the pin. The gallery gives this value
# as PackageHash in base64.
# The other host installers and framework/runner/modules/Test.HostGit.psm1 use
# the same pin. The module can install the package without this script.
# Test.HostGitInstall compares all copies of the pin.
# See https://yuruna.link/429fb30b-0016
$script:YurunaGalleryModulePin = @{
    'powershell-yaml' = @{ Version = '0.4.12'; Sha512 = 'Vc5DLyw7hLsCL6yFlSvzsdUUWmgfqoM35XmRavtKOz37GHBg3p+vWxaO/9wS8MbptzWspdUBcVRGSqAdlJmtUg==' }
}

# The standalone installer runs before the checkout exists. It needs its own copy
# of the function in framework/tools/Install-TestModule.ps1.
function Install-YurunaPinnedGalleryModule {
    <#
    .SYNOPSIS
        Install one gallery package named in the pin table, refusing any download whose SHA-512 differs from the pin.
    .DESCRIPTION
        Lays the module out the way PowerShellGet does (<root>/<Name>/<Version>/...),
        without the NuGet packaging entries. The files land in a sibling staging
        directory first and move into place in one rename, so an interrupted
        install never leaves a half module that Get-Module -ListAvailable would
        report as installed. Any failure is thrown for the caller to report in
        its own way.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$Name,
        # PowerShell's CurrentUser module directory unless a caller names another:
        # Documents on Windows, the XDG data directory elsewhere.
        [string]$ModuleRoot
    )
    $pin = $script:YurunaGalleryModulePin[$Name]
    if (-not $pin) { throw "$Name has no pinned version" }
    if (-not $ModuleRoot) {
        if ($IsWindows) {
            $ModuleRoot = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell/Modules'
        } else {
            $data = if ($env:XDG_DATA_HOME) { $env:XDG_DATA_HOME } else { Join-Path $HOME '.local/share' }
            $ModuleRoot = Join-Path $data 'powershell/Modules'
        }
    }
    $package = Join-Path ([IO.Path]::GetTempPath()) ("yuruna-$Name-$($pin.Version)-" + [guid]::NewGuid().ToString('N') + '.nupkg')
    $staging = ''
    try {
        $uri = "https://www.powershellgallery.com/api/v2/package/$([uri]::EscapeDataString($Name))/$([uri]::EscapeDataString($pin.Version))"
        Invoke-WebRequest -Uri $uri -OutFile $package -TimeoutSec 300 -MaximumRedirection 5 -ErrorAction Stop | Out-Null
        $sha = [Security.Cryptography.SHA512]::Create()
        try { $actual = [Convert]::ToBase64String($sha.ComputeHash([IO.File]::ReadAllBytes($package))) } finally { $sha.Dispose() }
        if ($actual -cne $pin.Sha512) { throw "the package SHA-512 $actual does not match the pinned $($pin.Sha512)" }
        $nameDir = Join-Path $ModuleRoot $Name
        [void][IO.Directory]::CreateDirectory($nameDir)
        $staging = Join-Path $nameDir (".$($pin.Version)." + [guid]::NewGuid().ToString('N') + '.staging')
        $stagingFull = [IO.Path]::GetFullPath($staging) + [IO.Path]::DirectorySeparatorChar
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($package)
        try {
            foreach ($entry in $zip.Entries) {
                $relative = [uri]::UnescapeDataString($entry.FullName)
                if (-not $entry.Name) { continue }
                if ($relative -eq '[Content_Types].xml' -or $relative -like '_rels/*' -or $relative -like 'package/*' -or
                    ($relative -notmatch '/' -and $relative -like '*.nuspec')) { continue }
                $destination = [IO.Path]::GetFullPath((Join-Path $staging $relative))
                if (-not $destination.StartsWith($stagingFull, [StringComparison]::Ordinal)) {
                    throw "package entry $($entry.FullName) escapes the module directory"
                }
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destination, $false)
            }
        } finally { $zip.Dispose() }
        if (-not (Test-Path -LiteralPath (Join-Path $staging "$Name.psd1") -PathType Leaf)) {
            throw "package carries no $Name.psd1 manifest"
        }
        $target = Join-Path $nameDir $pin.Version
        if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
        [IO.Directory]::Move($staging, $target)
    } catch {
        if ($staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        throw
    } finally {
        Remove-Item -LiteralPath $package -Force -ErrorAction SilentlyContinue
    }
}

# A copy older than the pin is raised to it. The pin installs beside the older
# copy, and Import-Module by name loads the highest version, so the pin is the
# one every runner loads.
function Install-YurunaYamlModule {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runs only from the installer, which already acts without confirmation.')]
    [CmdletBinding()]
    [OutputType([void])]
    param()
    $yamlVersion = $script:YurunaGalleryModulePin['powershell-yaml'].Version
    $installed = Get-Module -ListAvailable -Name powershell-yaml -ErrorAction SilentlyContinue |
        Sort-Object Version -Descending | Select-Object -First 1
    if ($installed -and $installed.Version -ge [version]$yamlVersion) {
        Write-Step "  powershell-yaml $($installed.Version) already installed"
        return
    }
    if ($installed) {
        Write-Step "  powershell-yaml $($installed.Version) is older than the pinned $yamlVersion -- installing $yamlVersion (CurrentUser scope)"
    } else {
        Write-Step "  installing powershell-yaml $yamlVersion (CurrentUser scope)"
    }
    try {
        Install-YurunaPinnedGalleryModule -Name 'powershell-yaml'
    } catch {
        if ($installed) {
            Add-InstallIssue "Installing powershell-yaml $yamlVersion failed, so the older $($installed.Version) stays in use: $($_.Exception.Message)"
        } else {
            Add-InstallIssue "Installing powershell-yaml $yamlVersion failed: $($_.Exception.Message)"
            Write-InstallerWarning "  Invoke-ProjectCycle.ps1 will refuse to run until this is fixed."
        }
        Write-InstallerWarning "  Try manually: Install-Module powershell-yaml -RequiredVersion $yamlVersion -Scope CurrentUser"
    }
}

Write-Step 'Installing required PowerShell modules'
Install-YurunaYamlModule

# --- REGION: Hyper-V feature
# See https://yuruna.link/429fb30b-001d and https://yuruna.link/429fb30b-001e
Write-Step 'Enabling Hyper-V Windows Feature (if not already enabled)'
if ($script:RunUnelevated) {
    # DISM needs an Administrator token; the machine-level probe found the vmms
    # service and Hyper-V Manager, which a deployed feature carries.
    Write-Step '  Hyper-V already enabled and deployed'
} else {
    $dismExe = Join-Path $env:WINDIR 'System32\dism.exe'
    $infoOut  = & $dismExe /English /Online /Get-FeatureInfo /FeatureName:Microsoft-Hyper-V-All 2>&1
    $infoExit = $LASTEXITCODE
    if ($infoExit -ne 0) {
        if ($infoOut -match '0x800f080c' -or $infoOut -match 'Feature name .* is unknown') {
            Write-InstallerError @'
Hyper-V is not available on this Windows edition, so the test harness cannot run.

DISM reports the Microsoft-Hyper-V-All feature is unknown on this SKU, which
means a Windows Home or S mode edition with no Hyper-V platform. Upgrade to
Windows 11 Pro/Enterprise/Education or Windows Server, or use a different host.
(The pre-flight edition check normally stops this before elevation; it was
reached here only because preflight was skipped or the edition was unrecognized.)
'@
        } else {
            Write-InstallerError "dism.exe /Get-FeatureInfo exited $infoExit. Output:`n$($infoOut -join [Environment]::NewLine)"
        }
    } else {
        $state = 'Unknown'
        foreach ($line in $infoOut) {
            if ($line -match '^State\s*:\s*(\S+)') { $state = $Matches[1]; break }
        }
        if ($state -eq 'Enabled') {
            $vmmsExists     = [bool](Get-Service -Name vmms -ErrorAction SilentlyContinue)
            $virtmgmtExists = Test-Path -LiteralPath (Join-Path $env:WINDIR 'System32\virtmgmt.msc')
            if ($vmmsExists -and $virtmgmtExists) {
                Write-Step '  Hyper-V already enabled and deployed'
            } else {
                Write-InstallerWarning '  Hyper-V reports Enabled but the components are not deployed yet'
                if (-not $vmmsExists)     { Write-InstallerWarning '    (vmms service is missing)' }
                if (-not $virtmgmtExists) { Write-InstallerWarning '    (virtmgmt.msc is missing)' }
                Write-InstallerWarning '  This means a Windows RESTART from a previous run of this'
                Write-InstallerWarning '  installer is still pending. Reboot and re-run to finish.'
                $script:RestartNeeded = $true
            }
        } else {
            Write-Step "  current state: $state -- enabling"
            $enableOut  = & $dismExe /English /Online /Enable-Feature /FeatureName:Microsoft-Hyper-V-All /All /NoRestart /Quiet 2>&1
            $enableExit = $LASTEXITCODE
            if ($enableExit -eq 0 -or $enableExit -eq 3010) {
                Write-InstallerWarning 'Hyper-V was just enabled -- a RESTART is required before Start-TestRunner will work.'
                $script:RestartNeeded = $true
            } else {
                Write-InstallerError "dism.exe /Enable-Feature exited $enableExit. Output:`n$($enableOut -join [Environment]::NewLine)"
            }
        }
    }
}

# --- REGION: Preserve checkout state
# See https://yuruna.link/429fb30b-0012
$TestStatusSubdirs = @('runtime', 'perf', 'log', 'extension', 'captures', 'ssh', 'image', 'vms', 'lab-storage', 'work')
$ConfigStoreSubdirs = @('config/current', 'config/previous', 'vault/current', 'vault/previous')
# --- REGION: Move-YurunaStatusFromCheckout
# See https://yuruna.link/429fb30b-0012
function Move-YurunaStatusFromCheckout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To
    )
    $paths = @($TestStatusSubdirs | ForEach-Object { "data/$_" }) + $ConfigStoreSubdirs
    if ([IO.Directory]::Exists((Join-Path $From 'data'))) { Write-Step "Moving data runtime state from $From" }
    foreach ($sub in $paths) {
        $bsub = Join-Path $From $sub
        if (-not (Test-Path -LiteralPath $bsub -PathType Container)) { continue }
        $dsub = Join-Path $To $sub
        $label = $sub.Replace('/', '\')
        if (Test-Path -LiteralPath $dsub) {
            Add-InstallIssue "Did not move $label from ${From}: the fresh clone already has $dsub. The state is still at $bsub."
            continue
        }
        try {
            $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $dsub))
            $null = Move-YurunaDirectory -From $bsub -To $dsub
        } catch {
            Add-InstallIssue "Could not move $label from $From into the fresh clone ($($_.Exception.Message)); it is still at $bsub."
        }
    }
}

function Initialize-YurunaInstallerConfigStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$RepoRoot)
    foreach ($relativePath in $ConfigStoreSubdirs) {
        $path = Join-Path $RepoRoot $relativePath
        if ([IO.Directory]::Exists($path) -or -not $PSCmdlet.ShouldProcess($path, 'Create private configuration folder')) { continue }
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.SetOwner($owner)
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                $owner, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
        $null = [IO.FileSystemAclExtensions]::CreateDirectory($acl, $path)
    }
}

# --- REGION: Tolerate a v / no-v tag mismatch
# See https://yuruna.link/429fb30b-0007
function Resolve-YurunaRef {
    [OutputType([string])]
    param([string]$GitExe, [string]$Remote, [string]$Ref)
    if (-not $GitExe -or -not $Remote -or -not $Ref) { return $Ref }
    $variant = $null
    if     ($Ref -match '^v(\d{4}\.\d{2}\.\d{2}(\.\d+)?)$') { $variant = $Matches[1] }
    elseif ($Ref -match '^(\d{4}\.\d{2}\.\d{2}(\.\d+)?)$')  { $variant = "v$Ref" }
    if (-not $variant) { return $Ref }
    $prev = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'   # never block on a credential prompt during the probe
    try {
        & $GitExe ls-remote --exit-code $Remote "refs/tags/$Ref" "refs/heads/$Ref" *> $null
        if ($LASTEXITCODE -eq 0) { return $Ref }                 # requested form exists -- prefer it
        & $GitExe ls-remote --exit-code $Remote "refs/tags/$variant" "refs/heads/$variant" *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-InstallerWarning "Requested ref '$Ref' not found on $Remote; using existing variant '$variant' (canonical Yuruna release tags are bare CalVer, no 'v')."
            return $variant
        }
    } finally {
        if ($null -eq $prev) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue } else { $env:GIT_TERMINAL_PROMPT = $prev }
    }
    # Neither form resolves. For a CalVer-shaped ref this usually means the
    # pinned release tag has not been published yet (the VERSION/installer pin
    # ran ahead of the tag). Surface that before the clone fails on it.
    Write-InstallerWarning "Neither '$Ref' nor '$variant' resolves on $Remote -- the pinned release tag may not be published yet. To install the latest unreleased code, re-run with -YurunaBranch main."
    return $Ref
}

# --- REGION: Development repo pulls latest main, not a release tag
# See https://yuruna.link/429fb30b-0008
function Resolve-YurunaDevBranch {
    [OutputType([string])]
    param([string]$Basename, [string]$Ref)
    if ($Basename -eq 'yurunadev' -and -not $script:YurunaBranchExplicit -and $Ref -ne 'main') {
        # The name is interpolated rather than written into the sentence. Shipped
        # text is copied verbatim into the generated translation catalogs, which
        # carry no allowlist for the private development source, so a literal name
        # here reaches a published artifact that may not carry it. The compared
        # value is the same name, so the line a reader sees does not change.
        Write-InstallerWarning "$Basename is a development repo (tagged only at release) -- tracking latest 'main' instead of '$Ref'"
        return 'main'
    }
    return $Ref
}

# --- REGION: Clone / update the repo
# Unattended, the host update's source phase owns the checkout: no git command
# runs from here through the pin, which keeps a pin, a ring hold and
# -NoGitPull intact.
if ($Unattended) {
    Write-Step "Using the checkout at $YurunaDir as it is (unattended: no fetch, pull, clone or renormalize)"
} else {
$gitCmd = Get-Command git -ErrorAction SilentlyContinue
$gitExe = if ($gitCmd) { $gitCmd.Source } else { $null }
if (-not $gitExe) { Write-InstallerError 'git not found after install -- open a new terminal and re-run.' }

$parent = Split-Path -Parent $YurunaDir
if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }


if (Test-Path (Join-Path $YurunaDir '.git')) {
    Write-Step "Updating existing Yuruna checkout at $YurunaDir"
    $actualRemote   = (& $gitExe -C $YurunaDir remote get-url origin 2>$null)
    if ($actualRemote) { $actualRemote = ([string]$actualRemote).Trim() } else { $actualRemote = '' }
    $remoteForBase  = $actualRemote.TrimEnd('/')
    $remoteForBase  = $remoteForBase -replace '\.git$',''
    $remoteBasename = ($remoteForBase -replace '.*[\\/:]',  '')
    if ($actualRemote) {
        Write-Step "  remote : $actualRemote"
    } else {
        Write-Step "  remote : (none -- 'git remote get-url origin' returned nothing)"
    }

    $skipPull = $false
    if ($remoteBasename -eq 'yurunadev') {
        $prevGitTermPrompt = $env:GIT_TERMINAL_PROMPT
        $env:GIT_TERMINAL_PROMPT = '0'
        try {
            & $gitExe ls-remote --exit-code $actualRemote HEAD *> $null
        } finally {
            if ($null -eq $prevGitTermPrompt) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
            else { $env:GIT_TERMINAL_PROMPT = $prevGitTermPrompt }
        }
        if ($LASTEXITCODE -ne 0) {
            Write-InstallerWarning ''
            Write-InstallerWarning '========'
            Write-InstallerWarning "  $actualRemote requires GitHub authentication to pull, and"
            Write-InstallerWarning "  the current credentials don't grant access (or no credentials"
            Write-InstallerWarning '  are configured).'
            Write-InstallerWarning ''
            Write-InstallerWarning '  Authenticate first, then re-run this installer:'
            Write-InstallerWarning '    gh auth login     # interactive GitHub CLI sign-in'
            Write-InstallerWarning '    # OR configure an SSH key with read access to the repo'
            Write-InstallerWarning ''
            Write-InstallerWarning "  Continuing this run WITHOUT updating $YurunaDir --"
            Write-InstallerWarning '  existing on-disk content will be used as-is.'
            Write-InstallerWarning '========'
            Write-InstallerWarning ''
            $skipPull = $true
        }
    }

    if (-not $skipPull) {
        $YurunaBranch = Resolve-YurunaDevBranch -Basename $remoteBasename -Ref $YurunaBranch
        if ($actualRemote) { $YurunaBranch = Resolve-YurunaRef -GitExe $gitExe -Remote $actualRemote -Ref $YurunaBranch }
        # --force so a remote-moved release tag overwrites the stale local one. A
        # CalVer tag (YYYY.MM.DD) can point at different commits in the public vs
        # development repo, so a plain `fetch --tags` hits "would clobber existing
        # tag" and git exits non-zero. PSNativeCommandUseErrorActionPreference is
        # $false here so that does not throw, but without --force the moved tag is
        # silently never adopted; warn on any residual non-zero so it is visible.
        & $gitExe -C $YurunaDir fetch --tags --force origin
        if ($LASTEXITCODE -ne 0) {
            Write-InstallerWarning "git fetch reported rejected/partial tag updates (exit $LASTEXITCODE) -- continuing; checkout/pull below will surface anything fatal."
        }
        & $gitExe -C $YurunaDir checkout $YurunaBranch
        $checkoutExit = $LASTEXITCODE
        if ($checkoutExit -eq 0) {
            # Match the shell installers' { checkout && pull } semantics: only pull when the
            # branch switch actually succeeded. A failed checkout must trigger the same move-
            # aside-and-re-clone rescue as a failed pull, otherwise the update proceeds on the
            # wrong ref.
            & $gitExe -C $YurunaDir pull --ff-only origin $YurunaBranch 2>&1 | ForEach-Object {
                if ($_ -match 'Already up to date|Fast-forward|Updating') { Write-Output "     $_" }
                else { Write-InstallerWarning $_ }
            }
            $pullExit = $LASTEXITCODE
        }
        else {
            Write-InstallerWarning "git checkout $YurunaBranch failed (exit $checkoutExit) -- skipping pull; moving the existing checkout aside and re-cloning."
            $pullExit = $checkoutExit
        }
        if ($pullExit -ne 0) {
            # Seconds-precision stamp so re-running the installer within
            # the same minute (transient git failure -> immediate retry)
            # doesn't collide on the destination directory and abort the
            # rename below.
            $stamp = Get-Date -Format 'yyyy-MM-dd.HH-mm-ss'
            $YurunaBackupDir = "$YurunaDir.backup.$stamp"
            Write-InstallerWarning "git pull --ff-only failed (exit $pullExit) -- moving the existing checkout aside and re-cloning."
            Write-InstallerWarning "  from: $YurunaDir"
            Write-InstallerWarning "  to:   $YurunaBackupDir"
            try {
                $null = Move-YurunaDirectory -From $YurunaDir -To $YurunaBackupDir
            } catch {
                Write-InstallerError "Could not move '$YurunaDir' to '$YurunaBackupDir': $($_.Exception.Message). The checkout was left untouched. Close any shells / editors / Explorer windows holding the path open, then re-run this installer."
            }
            $script:YurunaBackupCreated = $YurunaBackupDir

            # Cap the backup-dir history at N=3 newest. Without this prune,
            # every failed-pull re-clone leaves another <YurunaDir>.backup.*
            # behind; on a long-lived host that's tens of multi-GB copies
            # silently chewing disk. Sort by name (timestamp-prefixed so
            # lexicographic == chronological), keep newest 3, delete rest.
            try {
                $parentDir   = Split-Path -Parent $YurunaDir
                $baseName    = Split-Path -Leaf   $YurunaDir
                $allBackups  = @(Get-ChildItem -LiteralPath $parentDir -Directory -Filter "$baseName.backup.*" -ErrorAction SilentlyContinue |
                    Sort-Object Name -Descending)
                if ($allBackups.Count -gt 3) {
                    $toDelete = $allBackups[3..($allBackups.Count - 1)]
                    foreach ($d in $toDelete) {
                        Write-InstallerWarning "  pruning old backup: $($d.FullName)"
                        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
                    }
                }
            } catch {
                Write-InstallerWarning "  backup-dir prune skipped (nonfatal): $($_.Exception.Message)"
            }

            $recloneRemote = if ($actualRemote) { $actualRemote } else { $YurunaRepo }
            Write-Step "Cloning fresh Yuruna into $YurunaDir from $recloneRemote"
            & $gitExe clone --branch $YurunaBranch $recloneRemote $YurunaDir
            $cloneExit = $LASTEXITCODE
            if ($cloneExit -ne 0) {
                if (-not (Restore-YurunaCheckoutAfterFailedClone -Path $YurunaDir -Backup $YurunaBackupDir -Remote $recloneRemote -Branch $YurunaBranch -ExitCode $cloneExit -Confirm:$false)) {
                    Write-InstallerError "Re-cloning from $recloneRemote ('$YurunaBranch') failed (exit $cloneExit) and the previous checkout could not be put back. It is at $YurunaBackupDir, with its data runtime state inside."
                }
                $script:YurunaBackupCreated = $null
            } else {
                Move-YurunaStatusFromCheckout -From $YurunaBackupDir -To $YurunaDir
            }
        }
    }
} else {
    $cloneBasename = (($YurunaRepo.TrimEnd('/') -replace '\.git$','') -replace '.*[\\/:]','')
    $YurunaBranch  = Resolve-YurunaDevBranch -Basename $cloneBasename -Ref $YurunaBranch
    $YurunaBranch = Resolve-YurunaRef -GitExe $gitExe -Remote $YurunaRepo -Ref $YurunaBranch
    Write-Step "Cloning Yuruna into $YurunaDir from $YurunaRepo"
    & $gitExe clone --branch $YurunaBranch $YurunaRepo $YurunaDir
    if ($LASTEXITCODE -ne 0) { Write-InstallerError "git clone --branch $YurunaBranch failed (exit $LASTEXITCODE) -- the branch/tag '$YurunaBranch' may not exist on $YurunaRepo. No checkout was created." }
}

# --- REGION: Renormalize line endings under .gitattributes
if (Test-Path (Join-Path $YurunaDir '.git')) {
    Write-Step 'Renormalizing repo line endings (per .gitattributes)'
    & $gitExe -C $YurunaDir config core.autocrlf input | Out-Null

    $existingIncludes = @(& $gitExe -C $YurunaDir config --get-all include.path 2>$null)
    if ($existingIncludes -notcontains '../.gitconfig.yuruna') {
        & $gitExe -C $YurunaDir config --local --add include.path '../.gitconfig.yuruna' | Out-Null
        Write-Step '  Enabled pull.rebase via .gitconfig.yuruna include'
    }

    & $gitExe -C $YurunaDir update-index --refresh 2>&1 | Out-Null
    & $gitExe -C $YurunaDir diff-index --quiet HEAD -- 2>&1 | Out-Null
    $repoDirty = ($LASTEXITCODE -ne 0)

    if ($repoDirty) {
        Write-InstallerWarning '  Working tree has uncommitted changes -- only renormalizing the index.'
        & $gitExe -C $YurunaDir add --renormalize . | Out-Null
        Write-InstallerWarning '  After resolving local changes, run: git checkout HEAD -- .'
    } else {
        & $gitExe -C $YurunaDir rm -r --cached --quiet . | Out-Null
        & $gitExe -C $YurunaDir reset --hard HEAD 2>&1 | Out-Null
        Write-Step '  Working tree rebuilt under current .gitattributes (LF for *.sh, etc.)'
    }
}

# --- REGION: Pin to the current release
# Opt-in through -PinVersion.
# See https://yuruna.link/429fb30b-0006
if ($PinVersion -and -not $script:YurunaBranchExplicit -and (Test-Path (Join-Path $YurunaDir '.git'))) {
    $versionFile = Join-Path $YurunaDir 'VERSION'
    if (Test-Path -LiteralPath $versionFile) {
        $pinTag = (Get-Content -LiteralPath $versionFile -Raw).Trim()
        Write-Step "Pinning to release $pinTag (from VERSION) -- this host will NOT auto-update"
        & $gitExe -C $YurunaDir checkout $pinTag 2>&1 | ForEach-Object { Write-Output "     $_" }
        if ($LASTEXITCODE -ne 0) {
            Write-InstallerWarning "Could not check out '$pinTag' (the release tag may not be published yet) -- leaving the host on 'main' (it will auto-update). Re-run -PinVersion after the tag is cut, or use -YurunaBranch <tag>."
        }
    } else {
        Write-InstallerWarning "No VERSION file at $versionFile -- cannot resolve a release to pin; leaving the host on 'main'."
    }
}
if (Test-Path -LiteralPath $script:InstallerSnapshotPath) {
    Initialize-YurunaInstallerConfigStorage -RepoRoot $YurunaDir -Confirm:$false
    $null = Invoke-YurunaInstallerState -Action Restore -RepoRoot $YurunaDir -SnapshotPath $script:InstallerSnapshotPath
    Write-Step "Recorded runner options retained. After setup, explicitly start with: pwsh '$YurunaDir/operate/lab/Start-CapturedRunner.ps1' -SnapshotPath '$script:InstallerSnapshotPath'"
}
}

# --- REGION: Seed test.config.yml from template
Initialize-YurunaInstallerConfigStorage -RepoRoot $YurunaDir -Confirm:$false
$cfg = Join-Path $YurunaDir 'config/current/test.config.yml'
$tpl = Join-Path $YurunaDir 'config/template/test.config.yml.template'
if (-not (Test-Path -LiteralPath $cfg) -and (Test-Path -LiteralPath $tpl)) {
    Write-Step 'Creating config\current\test.config.yml from template (review before running tests)'
    [IO.File]::Copy($tpl, $cfg, $false)
}

# --- REGION: Baseline reset: remove test-* VMs
# Unattended, skipped: a cycle that ended has removed its VMs, a VM kept for
# diagnosis must stay, and the VMs of a cycle the update ended are the next
# cycle's to remove.
$removeTestVMs = Join-Path $YurunaDir 'operate\Remove-TestVM.ps1'
if ($Unattended) {
    Write-Step 'Leaving test-* VMs to the next cycle (unattended)'
} elseif ($script:RestartNeeded) {
    Write-InstallerWarning 'Skipping operate\Remove-TestVM.ps1 until after the pending Hyper-V restart.'
} elseif ($script:RunUnelevated) {
    Write-Step "Leaving test-* VMs: removing them needs an elevated shell (pwsh -File `"$removeTestVMs`")"
} elseif (Test-Path $removeTestVMs) {
    $pwshCmd3 = Get-Command pwsh -ErrorAction SilentlyContinue
    $pwshExe3 = if ($pwshCmd3) { $pwshCmd3.Source } else { $null }
    if (-not $pwshExe3) {
        Write-InstallerWarning 'pwsh not on PATH yet -- skipping operate\Remove-TestVM.ps1. Open a new terminal and run it manually.'
    } else {
        Write-Step 'Removing test-* VMs left over from previous cycles (cache VM preserved)'
        & $pwshExe3 -NoLogo -NoProfile -File $removeTestVMs
        if ($LASTEXITCODE -ne 0) {
            Write-InstallerWarning "Remove-TestVM.ps1 exited $LASTEXITCODE; continuing install."
        }
    }
} else {
    Write-InstallerWarning "operate\Remove-TestVM.ps1 not found under $YurunaDir -- skipping test-VM cleanup."
}

# --- REGION: Test modules
# Pester 6 and PSScriptAnalyzer. The version policy lives in framework\tools\Install-TestModule.ps1,
# shared by the installer of every host platform, so it runs once the checkout exists.
# Each MODULE-ISSUE line it prints reaches the closing summary; a missing test module
# does not stop the install. A child pwsh keeps the gallery calls' preference changes
# and loaded PowerShellGet out of this session.
function Install-YurunaTestModule {
    param([Parameter(Mandatory)][string]$Root)
    $moduleScript = Join-Path $Root 'framework/tools/Install-TestModule.ps1'
    if (-not (Test-Path -LiteralPath $moduleScript)) {
        Write-InstallerWarning "framework\tools\Install-TestModule.ps1 not found under $Root -- skipping the test modules."
        return
    }
    $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwshCmd) {
        Add-InstallIssue "pwsh is not on PATH yet, so Pester 6 and PSScriptAnalyzer were not installed. Open a new terminal and run: pwsh -File `"$moduleScript`""
        return
    }
    Write-Step 'Installing the PowerShell modules the tests need (Pester 6, PSScriptAnalyzer)'
    # Inherited through powershell.exe, the module path carries Windows
    # PowerShell's per-user directory, so a Pester installed only for Windows
    # PowerShell would count as present and never be installed where pwsh
    # looks. Only that entry is dropped for the child: unsetting the whole
    # variable instead would also lose a user-scoped PSModulePath, which pwsh
    # merges back only when the variable is set.
    $savedModulePath = $env:PSModulePath
    $windowsPowerShellUserModules = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell' |
        Join-Path -ChildPath 'Modules'
    try {
        $env:PSModulePath = (@("$savedModulePath" -split [IO.Path]::PathSeparator) | Where-Object {
                $_ -and $_.TrimEnd('\', '/') -ne $windowsPowerShellUserModules.TrimEnd('\', '/')
            }) -join [IO.Path]::PathSeparator
        $reported = @(& $pwshCmd.Source -NoLogo -NoProfile -File $moduleScript 2>&1)
        $code = $LASTEXITCODE
    } finally {
        $env:PSModulePath = $savedModulePath
    }
    foreach ($line in $reported) {
        $text = "$line"
        if ($text -match '^MODULE-ISSUE: (.+)$') {
            Add-InstallIssue $Matches[1]
        } elseif ($text) {
            Write-Output $text
        }
    }
    if ($code -ne 0) {
        Add-InstallIssue "framework\tools\Install-TestModule.ps1 could not run (exit $code), so Pester 6 and PSScriptAnalyzer may be missing -- see the output above."
    }
}
Install-YurunaTestModule -Root $YurunaDir

# --- REGION: Host configuration
# See https://yuruna.link/429fb30b-0015
# Windows leaves host settings to the operator, so this names the command to run.
$setHost = Join-Path $YurunaDir 'framework\host\windows.hyper-v\Enable-TestAutomation.ps1'
Write-Step ''
Write-Step 'Host configuration (test-host setup) is NOT auto-applied.'
Write-Step 'To enable this machine as a test host (disables display timeout'
Write-Step $(if ($script:RunUnelevated) { 'and screen lock so Hyper-V screen captures stay readable), run from an elevated pwsh window (Run as administrator):' } else { 'and screen lock so Hyper-V screen captures stay readable), run:' })
Write-Step "    pwsh `"$setHost`""

$script:InstallSucceeded = $true

} catch {
    $script:InstallError = $_
} finally {
    # --- REGION: Done summary
    # See https://yuruna.link/429fb30b-001f
    # The shell installers print their Backup notice on its own; here each outcome
    # carries it, the handoff banner on success and this console otherwise.
    Write-Output ''
    Write-Output '========'
    if ($script:InstallSucceeded) {
        Write-Output '   INSTALLATION RESULT: SUCCESS'
    } else {
        Write-Output '   INSTALLATION RESULT: FAILED'
    }
    Write-Output '========'
    Write-Output ''

    if (-not $script:InstallSucceeded) {
        if ($script:InstallError) {
            Write-Warning ("Installer error: " + $script:InstallError.Exception.Message)
            if ($script:InstallError.InvocationInfo -and $script:InstallError.InvocationInfo.PositionMessage) {
                Write-Warning $script:InstallError.InvocationInfo.PositionMessage
            }
        }
        Write-Output ''
        Write-Output 'The installer did not complete. Review the messages above,'
        Write-Output 'address the problem, and re-run this script. Re-running is'
        Write-Output 'safe -- completed steps are skipped.'
        Write-Output ''
        Write-Output ("Full log of this run: " + $LogPath)
        if ($script:YurunaBackupCreated) {
            Write-Output ''
            Write-Output '========'
            Write-Output 'NOTE: a backup of your previous Yuruna checkout was created'
            Write-Output "  earlier in this run because 'git pull --ff-only' could"
            Write-Output '  not advance the local repo. The backup is on disk even'
            Write-Output '  though a later install step failed.'
            Write-Output ''
            Write-Output ("  Backup location: " + $script:YurunaBackupCreated)
            Write-Output ''
            Write-Output 'Review the backup for any local edits you want to preserve.'
            Write-Output 'When you no longer need it, delete it manually:'
            Write-Output ("  Remove-Item -Recurse -Force '" + $script:YurunaBackupCreated + "'")
            Write-Output '========'
        }
    }
    elseif ($script:RestartNeeded) {
        Write-Warning 'RESTART REQUIRED'
        Write-Warning '  Hyper-V needs a Windows restart to finish activation.'
        Write-Warning '  (Either it was just enabled in this run, or a previous'
        Write-Warning '   run enabled it and the reboot is still pending.)'
        Write-Warning '  After the reboot, re-run this installer -- it will finish'
        Write-Warning '  the remaining steps, open notepad for test.config.yml if'
        Write-Warning '  needed (and Hyper-V Manager when the run is elevated), and'
        Write-Warning '  drop you at a pwsh prompt in the operate directory.'
        if ($script:YurunaBackupCreated) {
            Write-Warning ''
            Write-Warning '========'
            Write-Warning 'NOTE: a backup of your previous Yuruna checkout was created'
            Write-Warning "  earlier in this run because 'git pull --ff-only' could"
            Write-Warning '  not advance the local repo.'
            Write-Warning ''
            Write-Warning ("  Backup location: " + $script:YurunaBackupCreated)
            Write-Warning ''
            Write-Warning 'Review the backup for any local edits you want to preserve.'
            Write-Warning 'When you no longer need it, delete it manually:'
            Write-Warning ("  Remove-Item -Recurse -Force '" + $script:YurunaBackupCreated + "'")
            Write-Warning '========'
        }
    }
    elseif ($Unattended) {
        Write-Step 'Unattended: no handoff window, editor or shell is opened'
    }
    else {
        # --- REGION: Handoff window
        # See https://yuruna.link/429fb30b-0020
        Write-Step 'Finishing up -- opening handoff windows'

        $hypervOpened = $false
        if ($script:RunUnelevated) {
            # Hyper-V Manager raises a UAC prompt of its own for this account.
            Write-Step '  not opening Hyper-V Manager (this run is not elevated)'
        } else {
            try {
                Write-Step '  launching Hyper-V Manager (virtmgmt.msc)'
                Start-Process -FilePath 'virtmgmt.msc' | Out-Null
                $hypervOpened = $true
            } catch {
                Write-InstallerWarning ('  could not launch virtmgmt.msc: ' + $_.Exception.Message)
            }
        }

        $notepadOpened = $false
        $testDirFinal = Join-Path $YurunaDir 'operate'
        $cfgFinal     = Join-Path $YurunaDir 'config/current/test.config.yml'
        $tplFinal     = Join-Path $YurunaDir 'config/template/test.config.yml.template'
        if ((Test-Path -LiteralPath $cfgFinal) -and (Test-Path -LiteralPath $tplFinal)) {
            $cfgHash = (Get-FileHash -LiteralPath $cfgFinal -Algorithm SHA256).Hash
            $tplHash = (Get-FileHash -LiteralPath $tplFinal -Algorithm SHA256).Hash
            if ($cfgHash -eq $tplHash) {
                Write-Step '  test.config.yml is unchanged from the template -- opening notepad for review'
                try {
                    Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $cfgFinal + '"') | Out-Null
                    $notepadOpened = $true
                } catch {
                    Write-InstallerWarning ('  could not launch notepad: ' + $_.Exception.Message)
                }
            } else {
                Write-Step '  test.config.yml already customized -- leaving as-is'
            }
        }

        $testDirForScript = $testDirFinal -replace "'", "''"
        $lines = New-Object System.Collections.Generic.List[string]
        $null = $lines.Add("Set-Location -LiteralPath '$testDirForScript'")
        $null = $lines.Add("Write-Host ''")
        $null = $lines.Add("Write-Host '========' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host '  Yuruna installer finished -- continue working here.' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host '========' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host ''")
        $null = $lines.Add("Write-Host 'NEXT STEPS:' -ForegroundColor Cyan")
        if ($hypervOpened) {
            $null = $lines.Add("Write-Host '  * Hyper-V Manager is open -- dismiss the first-run dialog,' -ForegroundColor Cyan")
            $null = $lines.Add("Write-Host '    then close that window.' -ForegroundColor Cyan")
        }
        if ($notepadOpened) {
            $null = $lines.Add("Write-Host '  * notepad is open on test.config.yml -- edit values for' -ForegroundColor Cyan")
            $null = $lines.Add("Write-Host '    your environment, then save and close notepad.' -ForegroundColor Cyan")
        }
        $null = $lines.Add("Write-Host '  * (Optional) To enable this machine as a test host (display timeout' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host '    and screen lock off so Hyper-V screen captures stay readable):' -ForegroundColor Cyan")
        if ($script:RunUnelevated) {
            $null = $lines.Add("Write-Host '    from an elevated pwsh window (Run as administrator), in this folder:' -ForegroundColor Cyan")
        }
        $null = $lines.Add("Write-Host '      pwsh ..\framework\host\windows.hyper-v\Enable-TestAutomation.ps1' -ForegroundColor Cyan")
        if ($script:RunUnelevated) {
            $null = $lines.Add("Write-Host '  * Run the test harness from an elevated pwsh window' -ForegroundColor Cyan")
            $null = $lines.Add("Write-Host '    (Run as administrator), in this folder:' -ForegroundColor Cyan")
        } else {
            $null = $lines.Add("Write-Host '  * Run the test harness from THIS window:' -ForegroundColor Cyan")
        }
        $null = $lines.Add("Write-Host '      pwsh .\Start-TestRunner.ps1' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host '  * Authenticate the GitHub CLI (one-time, optional):' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host '      gh auth login' -ForegroundColor Cyan")
        $null = $lines.Add("Write-Host ''")
        if ($script:YurunaBackupCreated) {
            $backupForScript = $script:YurunaBackupCreated -replace "'", "''"
            $null = $lines.Add("Write-Host '========' -ForegroundColor Yellow")
            $null = $lines.Add("Write-Host 'IMPORTANT: a backup of your previous Yuruna checkout was created' -ForegroundColor Yellow")
            $null = $lines.Add('Write-Host "  because ''git pull --ff-only'' could not advance the local repo." -ForegroundColor Yellow')
            $null = $lines.Add("Write-Host ''")
            $null = $lines.Add("Write-Host '  Backup location: $backupForScript' -ForegroundColor Yellow")
            $null = $lines.Add("Write-Host ''")
            $null = $lines.Add("Write-Host 'Review the backup for any local edits you want to preserve.' -ForegroundColor Yellow")
            $null = $lines.Add("Write-Host 'When you no longer need it, delete it manually:' -ForegroundColor Yellow")
            $null = $lines.Add("Write-Host '  Remove-Item -Recurse -Force ''$backupForScript''' -ForegroundColor Yellow")
            $null = $lines.Add("Write-Host '========' -ForegroundColor Yellow")
            $null = $lines.Add("Write-Host ''")
        }
        $null = $lines.Add("Write-Host 'Re-running the installer is safe; it upgrades winget packages' -ForegroundColor DarkGray")
        $null = $lines.Add("Write-Host 'and fast-forwards the Yuruna checkout.' -ForegroundColor DarkGray")
        $null = $lines.Add("Write-Host ''")
        $welcomeScript = $lines -join "`r`n"

        $encoded = [Convert]::ToBase64String(
            [System.Text.Encoding]::Unicode.GetBytes($welcomeScript))

        $shellOpened = $false
        $pwshCmd3 = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($script:PwshUpgrade) {
            # The PowerShell upgrade that starts once this run exits closes every
            # pwsh, so a window opened now would close under the operator; the
            # upgrade opens it when it is done.
            $script:HandoffCommand = $encoded
            Write-Step ('  the pwsh window at ' + $testDirFinal + ' opens once the PowerShell upgrade after this run finishes')
            $shellOpened = $true
        } elseif ($pwshCmd3) {
            Write-Step ('  opening a new pwsh window at ' + $testDirFinal)
            try {
                Start-Process -FilePath $pwshCmd3.Source -ArgumentList @(
                    '-NoExit','-NoLogo','-EncodedCommand', $encoded
                ) | Out-Null
                $shellOpened = $true
            } catch {
                Write-InstallerWarning ('  could not open a new pwsh window: ' + $_.Exception.Message)
            }
        } else {
            Write-InstallerWarning '  pwsh not on PATH -- could not open a new shell.'
        }

        if (-not $shellOpened) {
            Write-Output ''
            Write-Output '========'
            Write-Output '   HANDOFF WINDOW DID NOT OPEN -- DO THIS MANUALLY:'
            Write-Output '========'
            if ($hypervOpened) {
                Write-Output '   * Hyper-V Manager is open -- dismiss the first-run dialog,'
                Write-Output '     then close that window.'
            }
            if ($notepadOpened) {
                Write-Output '   * notepad is open on test.config.yml -- edit values for'
                Write-Output '     your environment, then save and close notepad.'
            }
            Write-Output '   * (Optional) Enable this machine as a test host (display timeout'
            Write-Output '     and screen lock off so Hyper-V screen captures stay readable):'
            if ($script:RunUnelevated) { Write-Output '     from an elevated pwsh window (Run as administrator):' }
            Write-Output ("       pwsh `"" + (Join-Path $YurunaDir 'framework\host\windows.hyper-v\Enable-TestAutomation.ps1') + "`"")
            Write-Output $(if ($script:RunUnelevated) { '   * Open a new elevated pwsh window (Run as administrator), then run:' } else { '   * Open a new pwsh window, then run:' })
            Write-Output ("       cd `"$testDirFinal`"")
            Write-Output  '       pwsh .\Start-TestRunner.ps1'
            Write-Output '   * Authenticate the GitHub CLI (one-time, optional):'
            Write-Output '       gh auth login'
            Write-Output '========'
            if ($script:YurunaBackupCreated) {
                Write-Output ''
                Write-Output '========'
                Write-Output 'IMPORTANT: a backup of your previous Yuruna checkout was created'
                Write-Output "  because 'git pull --ff-only' could not advance the local repo."
                Write-Output ''
                Write-Output ("  Backup location: " + $script:YurunaBackupCreated)
                Write-Output ''
                Write-Output 'Review the backup for any local edits you want to preserve.'
                Write-Output 'When you no longer need it, delete it manually:'
                Write-Output ("  Remove-Item -Recurse -Force '" + $script:YurunaBackupCreated + "'")
                Write-Output '========'
            }
            Write-Output ''
            Write-Output 'This window will close automatically in 60 seconds.'
            Start-Sleep -Seconds 60
        }
    }
}

# --- REGION: qemu-img precedence
function Get-QemuImgPrecedenceNote {
    <#
    .SYNOPSIS
        What to tell the operator about which qemu-img the harness runs.
    .DESCRIPTION
        Pure. Takes the record Resolve-QemuImgCommand -Detailed produced (in a
        child pwsh, as JSON, so versions arrive as strings) and returns the
        line to print and, when the bare name `qemu-img` resolves to an OLDER
        copy than the one the harness picks, a warning naming both. The QEMU
        package this installer manages never joins PATH, so any other qemu-img
        that does is what a prompt runs; the usual one is the Cloudbase 2.3.0
        port from winget's cloudbase.qemu-img or Chocolatey's qemu-img. The
        harness is not affected by it, so this is a warning, not an issue.
    .OUTPUTS
        [hashtable] Step (string or $null) and Warning (string or $null).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()]$Resolution)
    $note = @{ Step = $null; Warning = $null }
    if ($null -eq $Resolution -or [string]::IsNullOrWhiteSpace([string]$Resolution.Path)) { return $note }
    $chosenVersion = [string]$Resolution.Version
    $note.Step = "  qemu-img the harness uses: $(if ($chosenVersion) { $chosenVersion } else { 'version unknown' }) at $($Resolution.Path)"
    $namePath = [string]$Resolution.NamePath
    if ([string]::IsNullOrWhiteSpace($namePath) -or $namePath -ieq [string]$Resolution.Path) { return $note }
    $nameVersion = [string]$Resolution.NameVersion
    $older = $true
    $parsedName = $null; $parsedChosen = $null
    if ([version]::TryParse($nameVersion, [ref]$parsedName) -and [version]::TryParse($chosenVersion, [ref]$parsedChosen)) {
        $older = $parsedName -lt $parsedChosen
    }
    if (-not $older) { return $note }
    $nameText = if ($nameVersion) { "qemu-img $nameVersion" } else { 'a qemu-img that reports no version' }
    $note.Warning = "  'qemu-img' at a prompt runs $nameText at $namePath, which is first on PATH ahead of the $chosenVersion copy the harness uses. " +
        "Anything that runs qemu-img by name gets the older one. It is usually the Cloudbase port: remove it with " +
        "'winget uninstall --id cloudbase.qemu-img' or 'choco uninstall qemu-img', or take its folder off PATH."
    return $note
}

if (Test-Path -LiteralPath (Join-Path $YurunaDir 'framework/host/modules/Yuruna.Image.psm1')) {
    # The resolver lives in the checkout; a child pwsh keeps its module out of
    # this session, and the path travels in the environment so no quoting of
    # it can break the command line.
    $env:YURUNA_IMAGE_MODULE = Join-Path $YurunaDir 'framework/host/modules/Yuruna.Image.psm1'
    try {
        $resolutionJson = & pwsh -NoProfile -NonInteractive -Command @'
Import-Module $env:YURUNA_IMAGE_MODULE -DisableNameChecking -ErrorAction Stop
$r = Resolve-QemuImgCommand -Detailed
[pscustomobject]@{ Path = $r.Path; Version = "$($r.Version)"; NamePath = $r.NamePath; NameVersion = "$($r.NameVersion)" } | ConvertTo-Json -Compress
'@ 2>$null
        $resolution = $null
        if ($resolutionJson) { $resolution = (@($resolutionJson) -join '') | ConvertFrom-Json -ErrorAction Stop }
        $precedence = Get-QemuImgPrecedenceNote -Resolution $resolution
        if ($precedence.Step) { Write-Step $precedence.Step }
        if ($precedence.Warning) { Write-InstallerWarning $precedence.Warning }
    } catch {
        Write-InstallerWarning "  could not tell which qemu-img the harness uses ($($_.Exception.Message))."
    } finally {
        Remove-Item -LiteralPath 'Env:YURUNA_IMAGE_MODULE' -ErrorAction SilentlyContinue
    }
}

# --- REGION: Minimum version check
# See https://yuruna.link/429fb30b-0002
# Check managed tools only; Windows Update owns the in-box curl.
# Report shortfalls without upgrading the running PowerShell process.
$requirementScript = Join-Path $YurunaDir 'framework/automation/Test-Requirement.ps1'
if (Test-Path -LiteralPath $requirementScript) {
    Write-Step 'Checking installed versions against the required floors'
    try {
        $reported = & pwsh -NoProfile -File $requirementScript `
            -Tool 'PowerShell,git,qemu-img,oscdimg' -WarnOnly 2>$null
        foreach ($line in @($reported)) {
            if ("$line" -match '^REQUIREMENT-ISSUE: (.+)$') { Add-InstallIssue $Matches[1] }
        }
    } catch {
        Write-InstallerWarning "  the version check could not run ($($_.Exception.Message)); versions were not verified."
    }
}

# --- REGION: Newer versions available
# Advisory: what each source this installer uses still offers above what is
# installed after the upgrades above, and why this run did not take it. It
# never adds an issue, and a lookup that cannot answer reads as unknown, not
# current. See https://yuruna.link/429fb30b-0002
function Format-NewerVersionReport {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Entry)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('Newer versions available')
    foreach ($item in @($Entry)) {
        if ($null -eq $item) { continue }
        if ($item.Unknown) {
            $lines.Add("  $($item.Name): unknown ($($item.Note))")
        } elseif ($item.Available) {
            $text = "  $($item.Name): $($item.Installed) -> $($item.Available)"
            if ($item.Note) { $text += " ($($item.Note))" }
            $lines.Add($text)
        }
    }
    if ($lines.Count -eq 1) { $lines.Add('  none: no newer applicable versions were found') }
    return $lines.ToArray()
}

# The pinned version a pin table in another script names (framework\tools\Install-TestModule.ps1
# keeps the test modules' pins), read from its source without running it.
function Get-YurunaModulePinVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $table = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$script:YurunaGalleryModulePin'
        }, $true)
    if (-not $table) { return $null }
    $hash = $table.Right.Find({ param($node) $node -is [Management.Automation.Language.HashtableAst] }, $true)
    if (-not $hash) { return $null }
    try { $value = $hash.SafeGetValue() } catch { return $null }
    if ($value -and $value[$Name] -and $value[$Name]['Version']) { return [string]$value[$Name]['Version'] }
    return $null
}

# The packages Install-WingetPackage keeps current above, plus PowerShell.
$script:YurunaWingetReportPackage = @(
    @{ Id = 'Microsoft.PowerShell'; Name = 'PowerShell 7' }
    @{ Id = 'Git.Git'; Name = 'Git' }
    @{ Id = 'Microsoft.WindowsADK'; Name = 'Windows ADK' }
    @{ Id = 'SoftwareFreedomConservancy.QEMU'; Name = 'QEMU' }
    @{ Id = 'tesseract-ocr.tesseract'; Name = 'Tesseract OCR' }
    @{ Id = 'Prometheus.WindowsExporter'; Name = 'windows_exporter' }
    @{ Id = 'GitHub.cli'; Name = 'GitHub CLI' }
)

if ($script:InstallSucceeded) {
    $newer = New-Object System.Collections.Generic.List[object]
    foreach ($package in $script:YurunaWingetReportPackage) {
        $row = $null
        $plan = $null
        try { $row = Get-WingetPackageVersion -ID $package.Id } catch { $row = $null }
        if ($package.Id -eq 'tesseract-ocr.tesseract' -and $tesseractActive) {
            if (-not $row) {
                $newer.Add([pscustomobject]@{ Name = $package.Name; Unknown = $true; Note = "active version $tesseractActive has no current WinGet registration" })
                continue
            }
            $row.Installed = [string]$tesseractActive
            $offered = $null
            if ([version]::TryParse([string]$row.Available, [ref]$offered) -and $offered -le $tesseractActive) { $row.Available = $null }
        }
        if (-not $row) {
            $newer.Add([pscustomobject]@{ Name = $package.Name; Unknown = $true; Note = 'winget list did not report it' })
            continue
        }
        if ($package.Id -eq 'Microsoft.PowerShell' -and $PSVersionTable.PSEdition -eq 'Core') {
            $plan = Get-PwshUpgradePlan -Edition 'Core' -Listed $row -RunningVersion ([string]$PSVersionTable.PSVersion)
            $row.Installed = [string]$PSVersionTable.PSVersion
            $row.Available = if ($plan) { $plan.To }
        } elseif ($package.Id -eq 'Microsoft.WindowsADK') {
            $present = $null
            if (-not [version]::TryParse($row.Installed, [ref]$present)) {
                $newer.Add([pscustomobject]@{ Name = $package.Name; Unknown = $true; Note = 'winget did not report an installed version' })
                continue
            }
            $row.Available = if ($present -lt $adkTarget) { [string]$adkTarget }
        }
        $note = $null
        if ($row.Available) {
            if ($plan -and $plan.ActivationPending) { $note = 'the newer package is installed, but pwsh resolves to the older interpreter' }
            elseif ($package.Id -eq 'Microsoft.PowerShell' -and $script:PwshUpgrade) { $note = 'upgrade runs once this installer exits' }
            elseif ($script:LeftForElevation[$package.Id]) { $note = 'this run is not elevated; an elevated run or -AllUsers upgrades it' }
            elseif ($package.Id -eq 'Microsoft.PowerShell') { $note = 'this run cannot replace the PowerShell it runs in' }
            else { $note = 'winget did not upgrade it in this run' }
        }
        $newer.Add([pscustomobject]@{ Name = $package.Name; Installed = $row.Installed; Available = $row.Available; Note = $note })
    }
    $modulePins = @(
        @{ Name = 'powershell-yaml'; Pin = $script:YurunaGalleryModulePin['powershell-yaml'].Version }
        @{ Name = 'PSScriptAnalyzer'; Pin = (Get-YurunaModulePinVersion -Path (Join-Path $YurunaDir 'framework/tools/Install-TestModule.ps1') -Name 'PSScriptAnalyzer') }
    )
    foreach ($module in $modulePins) {
        if (-not $module.Pin) {
            $newer.Add([pscustomobject]@{ Name = $module.Name; Unknown = $true; Note = 'its pinned version could not be read' })
            continue
        }
        $have = Get-Module -ListAvailable -Name $module.Name -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
        if (-not $have) {
            $newer.Add([pscustomobject]@{ Name = $module.Name; Installed = 'not installed'; Available = $module.Pin; Note = 'the pinned install did not complete in this run' })
        } elseif ($have.Version -lt [version]$module.Pin) {
            $newer.Add([pscustomobject]@{ Name = $module.Name; Installed = [string]$have.Version; Available = $module.Pin; Note = 'the pinned install did not complete in this run' })
        }
    }
    foreach ($line in (Format-NewerVersionReport -Entry $newer.ToArray())) { Write-Step $line }
}

# --- REGION: Installation summary
# The last thing printed before the transcript closes, but for the notice of a
# PowerShell upgrade that starts after the run. Every verdict is gated on the
# run's outcome, not on the issue count alone: a caught failure or a pending Hyper-V
# activation must not read as "usable".
# See https://yuruna.link/4213a0b3-01b9
$installComplete = $script:InstallSucceeded -and -not $script:RestartNeeded
if ($script:YurunaIssue.Count -gt 0) {
    Write-Output ''
    Write-Output '========'
    Write-Output ("INSTALL FINISHED WITH {0} ISSUE(S)" -f $script:YurunaIssue.Count)
    Write-Output ''
    foreach ($issue in $script:YurunaIssue) { Write-Output "  - $issue" }
    Write-Output ''
    if ($installComplete) {
        Write-Output 'The install completed and the machine is usable. Each line above is'
        Write-Output 'something that did not happen as intended -- re-running this installer'
        Write-Output 'is safe and retries every one of them.'
    } else {
        Write-Output 'Each line above is something that did not happen as intended --'
        Write-Output 're-running this installer is safe and retries every one of them.'
    }
    Write-Output '========'
} elseif ($installComplete) {
    Write-Output ''
    Write-Output 'Install finished with no issues.'
}

# --- REGION: Start the PowerShell upgrade after this run
# See https://yuruna.link/429fb30b-001b
if ($script:PwshUpgrade -and -not $Unattended) {
    $upgradeLog = [IO.Path]::ChangeExtension($LogPath, $null).TrimEnd('.') + '.pwsh-upgrade.log'
    Write-Output ''
    try {
        Start-PwshUpgradeAfterExit -Plan $script:PwshUpgrade -UpgradeLogPath $upgradeLog -HandoffCommand $script:HandoffCommand
        Write-Output ("PowerShell $($script:PwshUpgrade.From) -> $($script:PwshUpgrade.To): the upgrade starts once this installer exits, in a separate Windows PowerShell process.")
        Write-Output 'It closes every pwsh window still open, so save any work in them first.'
        if ($script:HandoffCommand) { Write-Output 'The pwsh window for the next steps opens when the upgrade is done.' }
        Write-Output ("Upgrade log: " + $upgradeLog)
    } catch {
        Write-InstallerWarning ("Could not start the PowerShell upgrade after this run ($($_.Exception.Message)). Upgrade from Windows PowerShell with: winget upgrade --id Microsoft.PowerShell")
        if ($script:HandoffCommand -and (Get-Command pwsh -ErrorAction SilentlyContinue)) {
            try {
                Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoExit', '-NoLogo', '-EncodedCommand', $script:HandoffCommand) | Out-Null
            } catch {
                Write-InstallerWarning ('  could not open a new pwsh window: ' + $_.Exception.Message)
            }
        }
    }
}

# --- REGION: Clean up temporary files
# Only the final stage reaches here (relaunch stages return earlier). When this
# run arrived via the irm|iex materialization gate, $PSCommandPath is that temp
# file -- remove it now. A crash before this point leaves it for the >1h sweep
# at the next run's top.
if ($PSCommandPath -and (Split-Path -Leaf $PSCommandPath) -match '^yuruna-windows-hyper-v-[0-9a-fA-F]{32}\.ps1$') {
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
}

# --- REGION: Closing hold
# See https://yuruna.link/429fb30b-0020
# Failure and reboot outcomes have no handoff window; hold after the complete summary.
# The 60-second delay is bounded and never asks for input.
if (-not $Unattended -and ($script:RestartNeeded -or -not $script:InstallSucceeded)) {
    Write-Output ''
    Write-Output '========'
    if ($script:RestartNeeded) {
        Write-Output '   RESTART REQUIRED -- Hyper-V is enabled but not yet active.'
        Write-Output ''
        Write-Output '   Restart Windows, then run this installer again. The second run'
        Write-Output '   finishes host configuration and leaves you at a pwsh prompt in'
        Write-Output '   the operate directory. Nothing here starts VMs until then.'
    } else {
        Write-Output '   INSTALL DID NOT COMPLETE -- review the messages above, then'
        Write-Output '   run this installer again. Completed steps are skipped.'
    }
    Write-Output ''
    Write-Output ("   Full log of this run: " + $LogPath)
    Write-Output '========'
    Write-Output ''
    Write-Output 'Pausing 60 seconds so this is readable before the window closes.'
    Start-Sleep -Seconds 60
}

Write-InstallationResult
# Close the transcript (best-effort). A hard failure earlier already flushed
# its content to disk even if this footer line is never reached.
Stop-InstallLog
if (-not $script:InstallSucceeded) { exit 1 }
