<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42c2bf4c-4df0-494d-8571-5945ed9ab682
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
    Installs Java (JDK), .NET SDK, Git, Visual Studio Code, and PowerShell 7 on Windows 11.
.DESCRIPTION
    Uses winget for package installation where available.
    Run this script in an elevated PowerShell terminal.
#>

# --- REGION: Elevation check
if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Output ""
    Write-Output "========"
    Write-Output "|  This script requires elevation (Run as Administrator)    |"
    Write-Output "|  Right-click PowerShell and select 'Run as Administrator' |"
    Write-Output "========"
    Write-Output ""
    # throw, not exit: under the documented `irm ... | iex` one-liner an exit
    # closes the operator's console before the reason above can be read, while
    # a throw still ends -File and -Command runs with a non-zero exit code.
    throw 'This script requires elevation (Run as Administrator).'
}

# --- REGION: Invoke-GuestWingetInstall
# See https://yuruna.link/42e220c4-0005
function Invoke-GuestWingetInstall {
    <#
    .SYNOPSIS
        Install a prerequisite or accept its documented already-present outcome.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PackageID)
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false
    $global:LASTEXITCODE = $null
    try {
        & winget install --id $PackageID --accept-source-agreements --accept-package-agreements --silent
        $wingetSucceeded = $?
        $wingetNativeExitCode = $global:LASTEXITCODE
    } catch {
        throw
    }
    $wingetExitCode = 0L
    if ($null -eq $wingetNativeExitCode -or -not [long]::TryParse([string]$wingetNativeExitCode, [ref]$wingetExitCode) -or $wingetExitCode -lt -2147483648 -or $wingetExitCode -gt 4294967295) {
        throw "Package installation failed for $PackageID without a valid native exit code."
    }
    if ($wingetExitCode -ge 2147483648) { $wingetExitCode -= 4294967296 }
    if ($wingetExitCode -notin @(0, -1978335189, -1978335135) -or ($wingetExitCode -eq 0 -and -not $wingetSucceeded)) {
        throw "Package installation failed for $PackageID (winget exit code $wingetExitCode)."
    }
}

# --- REGION: Install JDK
Write-Output ""
Write-Output ">>> Installing JDK (latest LTS OpenJDK)..."
# winget OpenJDK/Temurin ids are all major-versioned (no float), so resolve
# the current LTS from the Adoptium API and install its MSI -- no pinned major.
# --- REGION: Detect architecture
# See https://yuruna.link/42e220c4-0015
# CIM reports native ARM64 (12) even under Windows PowerShell 5.1 emulation.
$jdkProcessor = Get-CimInstance -ClassName Win32_Processor -Property Architecture -ErrorAction Stop | Select-Object -First 1
if ($null -eq $jdkProcessor) { throw 'Cannot determine the native processor architecture for the JDK installer.' }
$jdkArch = switch ($jdkProcessor.Architecture) {
    9 { 'x64' }
    12 { 'aarch64' }
    default { throw "Unsupported native processor architecture for the JDK installer: $($jdkProcessor.Architecture)." }
}
$jdkLts = (Invoke-RestMethod -UseBasicParsing -Uri 'https://api.adoptium.net/v3/info/available_releases' -ErrorAction Stop).most_recent_lts
$jdkMsi = Join-Path $env:TEMP 'temurin-jdk.msi'
try {
    if (Test-Path -LiteralPath $jdkMsi) {
        if (-not (Test-Path -LiteralPath $jdkMsi -PathType Leaf)) { throw "Expected a JDK installer file at $jdkMsi." }
        Remove-Item -LiteralPath $jdkMsi -Force -ErrorAction Stop
    }
    Invoke-WebRequest -UseBasicParsing -Uri "https://api.adoptium.net/v3/installer/latest/$jdkLts/ga/windows/$jdkArch/jdk/hotspot/normal/eclipse" -OutFile $jdkMsi -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $jdkMsi -PathType Leaf) -or (Get-Item -LiteralPath $jdkMsi -ErrorAction Stop).Length -eq 0) {
        throw 'The JDK download did not produce a nonempty installer file.'
    }
    # See https://yuruna.link/42e220c4-0005
    # These features set the machine PATH and JAVA_HOME alongside the JDK.
    $jdkInstall = Start-Process msiexec.exe -ArgumentList "/i `"$jdkMsi`" /qn /norestart ADDLOCAL=FeatureMain,FeatureEnvironment,FeatureJavaHome" -Wait -PassThru -ErrorAction Stop
    if ($null -eq $jdkInstall -or $null -eq $jdkInstall.ExitCode) { throw 'The JDK installer returned no process outcome.' }
    if ($jdkInstall.ExitCode -notin @(0, 1641, 3010)) { throw "JDK installation failed (msiexec exit code $($jdkInstall.ExitCode))." }
    if ($jdkInstall.ExitCode -ne 0) { Write-Warning "The JDK installation requires a restart (msiexec exit code $($jdkInstall.ExitCode))." }
} finally {
    if (Test-Path -LiteralPath $jdkMsi -PathType Leaf) { Remove-Item -LiteralPath $jdkMsi -Force -ErrorAction SilentlyContinue }
}
Write-Output "<<< JDK installation complete."

# --- REGION: Install .NET SDK
Write-Output ""
Write-Output ">>> Installing .NET SDK..."
# See https://yuruna.link/42e220c4-0005
# Use Microsoft's installer to follow the current .NET LTS channel.
$dotnetDir = Join-Path $env:ProgramFiles 'dotnet'
$dotnetScript = Join-Path $env:TEMP 'dotnet-install.ps1'
try {
    if (Test-Path -LiteralPath $dotnetScript) {
        if (-not (Test-Path -LiteralPath $dotnetScript -PathType Leaf)) { throw "Expected a .NET installer file at $dotnetScript." }
        Remove-Item -LiteralPath $dotnetScript -Force -ErrorAction Stop
    }
    # The installer comes from a pinned dotnet/install-scripts commit (the one
    # YURUNA_DOTNET_INSTALL_COMMIT names in automation/yuruna-versions.sh) and
    # runs only after it matches the SHA-256 computed from it at that commit;
    # dot.net serves a moving copy.
    $dotnetInstallCommit = '4a37a9f9d1a061fc389d6515100336db4e51710e'
    $dotnetInstallSha256 = '3bb07bc8025211836c1e4f9d3f6a044e55b1fb6eec518a6c78851d04e210442b'
    Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/dotnet/install-scripts/$dotnetInstallCommit/src/dotnet-install.ps1" -OutFile $dotnetScript -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $dotnetScript -PathType Leaf)) { throw 'The .NET download did not produce an installer file.' }
    $dotnetInstallActual = (Get-FileHash -Algorithm SHA256 -LiteralPath $dotnetScript -ErrorAction Stop).Hash.ToLowerInvariant()
    if ($dotnetInstallActual -ne $dotnetInstallSha256) {
        throw "dotnet-install.ps1 has SHA-256 $dotnetInstallActual; the pin is $dotnetInstallSha256. Refusing to run it."
    }
    $global:LASTEXITCODE = 0
    & $dotnetScript -Channel LTS -InstallDir $dotnetDir -ErrorAction Stop
    $dotnetInstallSucceeded = $?
    $dotnetInstallExitCode = $global:LASTEXITCODE
    if (-not $dotnetInstallSucceeded -or $dotnetInstallExitCode -ne 0) { throw ".NET installation failed (installer exit code $dotnetInstallExitCode)." }
} catch {
    throw
} finally {
    if (Test-Path -LiteralPath $dotnetScript -PathType Leaf) { Remove-Item -LiteralPath $dotnetScript -Force -ErrorAction SilentlyContinue }
}
# Register machine-wide PATH and DOTNET_ROOT after the SDK installation succeeds.
# PATH is read unexpanded and written back as REG_EXPAND_SZ: the Environment
# API would expand %VAR% entries with this process's values and store the
# result as REG_SZ, freezing them and leaving any this process lacks literal.
$envKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
try {
    $machPath = [string]$envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($machPath -notlike "*$dotnetDir*") {
        $envKey.SetValue('Path', ($machPath.TrimEnd(';') + ';' + $dotnetDir), [Microsoft.Win32.RegistryValueKind]::ExpandString)
    }
} finally {
    $envKey.Close()
}
# Set last: the Environment API announces the change to running processes,
# which then pick up the PATH written above as well.
[Environment]::SetEnvironmentVariable('DOTNET_ROOT', $dotnetDir, 'Machine')
Write-Output "<<< .NET SDK installation complete."

# --- REGION: Install Git
Write-Output ""
Write-Output ">>> Installing Git..."
Invoke-GuestWingetInstall -PackageID 'Git.Git'
Write-Output "<<< Git installation complete."

# --- REGION: Install Visual Studio Code
Write-Output ""
Write-Output ">>> Installing Visual Studio Code..."
Invoke-GuestWingetInstall -PackageID 'Microsoft.VisualStudioCode'
Write-Output "<<< Visual Studio Code installation complete."

# --- REGION: Ensure PowerShell is installed
# See https://yuruna.link/42e220c4-0005
Write-Output ""
Write-Output ">>> Checking for PowerShell 7..."
$pwshPath = Get-Command pwsh -ErrorAction SilentlyContinue
if (-not $pwshPath) {
    Write-Output "PowerShell 7 not found. Installing..."
    Invoke-GuestWingetInstall -PackageID 'Microsoft.PowerShell'
    # Refresh PATH so the newly installed PowerShell is available in this session.
    $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
    Write-Output "<<< PowerShell 7 installation complete."
} else {
    Write-Output "PowerShell 7 found at $($pwshPath.Source)"
}

# --- REGION: Install GitHub CLI
Write-Output ""
Write-Output ">>> Installing GitHub CLI..."
Invoke-GuestWingetInstall -PackageID 'GitHub.cli'
Write-Output "<<< GitHub CLI installation complete."

# --- REGION: Refresh PATH
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")

# --- REGION: Installation summary
Write-Output ""
Write-Output "== Installation Summary =="
try { java --version 2>&1 | Select-Object -First 1 } catch { Write-Output "Java: restart terminal to verify" }
try { dotnet --version } catch { Write-Output ".NET: restart terminal to verify" }
try { git --version } catch { Write-Output "Git: restart terminal to verify" }
try { code --version 2>$null | Select-Object -First 1 } catch { Write-Output "VS Code: restart terminal to verify" }
try { pwsh --version } catch { Write-Output "PowerShell 7: restart terminal to verify" }
try { gh --version 2>$null | Select-Object -First 1 } catch { Write-Output "GitHub CLI: restart terminal to verify" }
