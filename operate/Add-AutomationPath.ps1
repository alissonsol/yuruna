<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b12429-cc5c-4bad-b0f3-72cc2ef90475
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

# The script adds 'framework/automation' to PATH for this session. It also saves
# the path for new sessions and system restarts.
# The repository root is the parent of the script directory. The script does not use
# `git rev-parse`. On some computers, Git stops with "fatal: detected dubious ownership
# in repository" and tells the user to add the path to safe.directory. The script cannot
# know that path before it starts.
$repoRoot = Split-Path -Parent $PSScriptRoot
$automationPath = Join-Path $repoRoot "framework/automation"

if (-not (Test-Path $automationPath)) {
    Write-Error "Automation folder not found: $automationPath"
    return
}

if ($env:PATH -split [IO.Path]::PathSeparator -notcontains $automationPath) {
    $env:PATH = $env:PATH + [IO.Path]::PathSeparator + $automationPath
    Write-Output "Added to current session PATH: $automationPath"
} else {
    Write-Output "Already in current session PATH: $automationPath"
}

# Persist to user-level PATH.
if ($IsWindows -or $env:OS -eq "Windows_NT") {
    $userPath = [System.Environment]::GetEnvironmentVariable("PATH", "User")
    $userPaths = $userPath -split ";"
    if ($userPaths -notcontains $automationPath) {
        # Append (not prepend) so the automation dir never shadows a
        # system tool of the same name; split+filter drops any empty
        # segment so an empty/edge User PATH can't leave a leading ';'
        # (an empty PATH entry is the current directory on Windows).
        $newUserPath = ((@($userPath -split ';') + $automationPath) | Where-Object { $_ }) -join ';'
        [System.Environment]::SetEnvironmentVariable("PATH", $newUserPath, "User")
        Write-Output "Persisted to user PATH (Windows registry): $automationPath"
        # SetEnvironmentVariable('User') writes the registry but does not
        # broadcast into open shells, so it only reaches terminals started
        # afterward. The current session was already patched above.
        Write-Output "Open a new terminal for the persisted PATH change to take effect."
    } else {
        Write-Output "Already in user PATH (Windows registry): $automationPath"
    }
} else {
    # Linux/macOS: add to PowerShell profile
    $profilePath = $PROFILE.CurrentUserAllHosts
    $profileDir = Split-Path $profilePath -Parent
    if (-not (Test-Path $profileDir)) {
        New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    }
    $exportLine = "`$env:PATH = `$env:PATH + [IO.Path]::PathSeparator + `"$automationPath`""
    $guardStart = "# BEGIN Add-AutomationToPath"
    $guardEnd   = "# END Add-AutomationToPath"
    $block = @"
$guardStart
if (`$env:PATH -split [IO.Path]::PathSeparator -notcontains "$automationPath") {
    $exportLine
}
$guardEnd
"@
    if (-not (Test-Path $profilePath) -or -not (Select-String -Path $profilePath -Pattern ([regex]::Escape($guardStart)) -Quiet)) {
        Add-Content -Path $profilePath -Value "`n$block"
        Write-Output "Persisted to PowerShell profile: $profilePath"
        # The profile is sourced only by shells started afterward, so the persisted
        # entry reaches new terminals; the current session was already patched above.
        Write-Output "Open a new terminal for the persisted PATH change to take effect."
    } else {
        Write-Output "Already persisted in PowerShell profile: $profilePath"
    }
}
