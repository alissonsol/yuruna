<#PSScriptInfo
.VERSION 2026.12.11
.GUID 42675b9a-5bd1-4cef-997e-7b46903db337
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test install macos sudo utmctl pester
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
    Behavioral Pester guard on what the macOS installer lists as needing root,
    and on when it leaves /usr/local/bin/utmctl unwritten.
.DESCRIPTION
    Every attended macOS run asks for sudo once, because the host settings step
    needs root for the settings a cycle cannot start without. What changes is
    what the credential is used for: the installer names each step up front,
    and without --all-users it writes no utmctl link where a new login shell
    already finds the bundle's utmctl (Homebrew's cask links it into its own
    bin, which /etc/paths.d/homebrew puts on every login PATH).

    The bodies under test are lifted out of install/macos.utm.sh, with the
    fixed paths they read pointed at a sandbox, so no case reads this host's
    /etc/paths, Homebrew or UTM.

    Throw-based assertions (no Should), so the file runs standalone.
    Run: pwsh -NoProfile -Command "Invoke-Pester -Path test/modules/Test.MacInstallRequiredSteps.Tests.ps1"
#>

BeforeAll {
$here      = Split-Path -Parent $PSCommandPath
$repoRoot  = (Resolve-Path (Join-Path -Path $here -ChildPath '..' -AdditionalChildPath '..')).Path
$installer = Join-Path $repoRoot 'install/macos.utm.sh'

Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking

if (-not (Test-Path -LiteralPath $installer)) { throw "Installer not found: $installer" }
$script:InstallerText = Get-Content -LiteralPath $installer -Raw
$script:Lifted = Get-YurunaTestShellFunction -Text $script:InstallerText -Name @(
    'yuruna_require_step', 'utmctl_on_login_path', 'collect_required_steps')

# A Mac in a directory: the login path files, Homebrew's prefix, the
# Applications folder and the link directory all live under $Root.
function New-MacStepSandbox {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: creates a temp sandbox tree the test removes in its finally block; not user-facing state.')]
    param([switch]$Homebrew, [switch]$Utm, [switch]$CaskLink, [switch]$SystemLink)
    $root = New-YurunaTestTempDir -Prefix 'yuruna-mac-required'
    foreach ($dir in @('etc/paths.d', 'opt/homebrew/bin', 'usr/local/bin', 'Applications')) {
        New-Item -ItemType Directory -Path (Join-Path $root $dir) -Force | Out-Null
    }
    [IO.File]::WriteAllText((Join-Path $root 'etc/paths'), "$root/usr/local/bin`n/usr/bin`n/bin`n")
    if ($Homebrew) {
        [IO.File]::WriteAllText((Join-Path $root 'opt/homebrew/bin/brew'), "#!/bin/sh`n")
        & chmod +x (Join-Path $root 'opt/homebrew/bin/brew')
        [IO.File]::WriteAllText((Join-Path $root 'etc/paths.d/homebrew'), "$root/opt/homebrew/bin`n")
    }
    $bundle = Join-Path $root 'Applications/UTM.app/Contents/MacOS/utmctl'
    if ($Utm) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $bundle) -Force | Out-Null
        [IO.File]::WriteAllText($bundle, "#!/bin/sh`n")
        & chmod +x $bundle
    }
    if ($CaskLink) { & ln -s $bundle (Join-Path $root 'opt/homebrew/bin/utmctl') }
    if ($SystemLink) { & ln -s $bundle (Join-Path $root 'usr/local/bin/utmctl') }
    return $root
}

function Invoke-MacStepShell {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Body, [int]$AllUsers = 0)
    # The fixed paths the bodies read, pointed at the sandbox.
    $lifted = $script:Lifted.Replace('/etc/paths', "$Root/etc/paths").Replace('/opt/homebrew', "$Root/opt/homebrew").Replace('/usr/local/bin/brew', "$Root/usr/local/bin/brew")
    $text = @(
        'set -euo pipefail'
        'log() { printf ''LOG %s\n'' "$*"; }'
        'stat() { printf ''another-owner''; }'
        "YURUNA_ALL_USERS=$AllUsers"
        'YURUNA_REQUIRED_STEPS=()'
        "PATH_LINK_DIR='$Root/usr/local/bin'"
        "UTM_APP='$Root/Applications/UTM.app'"
        'UTMCTL_BUNDLE="$UTM_APP/Contents/MacOS/utmctl"'
        $lifted
        $Body
    ) -join "`n"
    return Invoke-YurunaTestShell -Body $text
}

$script:ListSteps = 'collect_required_steps; for s in ${YURUNA_REQUIRED_STEPS[@]+"${YURUNA_REQUIRED_STEPS[@]}"}; do echo "STEP $s"; done; echo DONE'
}

Describe 'utmctl_on_login_path' -Skip:$IsWindows {
    It 'finds the bundle''s utmctl through a directory a login shell gets' {
        $root = New-MacStepSandbox -Homebrew -Utm -CaskLink
        try {
            $r = Invoke-MacStepShell -Root $root -Body 'if utmctl_on_login_path; then echo FOUND; else echo MISSING; fi'
            Assert-Match '(?m)^FOUND$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'leaves the link directory out, because its link is what it answers for' {
        $root = New-MacStepSandbox -Homebrew -Utm -SystemLink
        try {
            $r = Invoke-MacStepShell -Root $root -Body 'if utmctl_on_login_path; then echo FOUND; else echo MISSING; fi'
            Assert-Match '(?m)^MISSING$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'does not count a utmctl that is not the bundle''s' {
        $root = New-MacStepSandbox -Homebrew -Utm
        try {
            [IO.File]::WriteAllText((Join-Path $root 'opt/homebrew/bin/utmctl'), "#!/bin/sh`n")
            $r = Invoke-MacStepShell -Root $root -Body 'if utmctl_on_login_path; then echo FOUND; else echo MISSING; fi'
            Assert-Match '(?m)^MISSING$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'the steps an attended macOS run names before it asks for sudo' -Skip:$IsWindows {
    It 'always names the host settings step, and nothing else on a prepared Mac' {
        $root = New-MacStepSandbox -Homebrew -Utm -CaskLink
        try {
            $r = Invoke-MacStepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP host settings: ' $r.Output $r.Output
            Assert-Equal -Expected 1 -Actual @([regex]::Matches($r.Output, '(?m)^STEP ')).Count -Because $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'names Homebrew, UTM and the utmctl link on a Mac that has none of them' {
        $root = New-MacStepSandbox
        try {
            $r = Invoke-MacStepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP Homebrew: install it into ' $r.Output $r.Output
            Assert-Match '(?m)^STEP UTM: install the cask into ' $r.Output $r.Output
            Assert-Match '(?m)^STEP utmctl: link ' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'names the utmctl link with --all-users even where a login shell already finds utmctl' {
        $root = New-MacStepSandbox -Homebrew -Utm -CaskLink
        try {
            $r = Invoke-MacStepShell -Root $root -Body $script:ListSteps -AllUsers 1
            Assert-Match '(?m)^STEP utmctl: link ' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'names the takeover of a Homebrew prefix this account cannot write' {
        if ((& id -u) -eq '0') { Set-ItResult -Skipped -Because 'root can write any directory, so the prefix cannot be made unwritable' ; return }
        $root = New-MacStepSandbox -Homebrew -Utm -CaskLink
        try {
            & chmod 0555 (Join-Path $root 'opt/homebrew')
            $r = Invoke-MacStepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP Homebrew: take over .*/opt/homebrew, which belongs to another-owner$' $r.Output $r.Output
        } finally {
            & chmod 0755 (Join-Path $root 'opt/homebrew')
            Remove-YurunaTestTempDir $root
        }
    }
}

Describe 'install/macos.utm.sh writes the utmctl link only where it is needed' {
    It 'skips the link in default mode when utmctl resolves on the login PATH, and writes it otherwise' {
        $text = $script:InstallerText
        Assert-Match '(?m)^elif \(\( ! YURUNA_UNATTENDED && ! YURUNA_ALL_USERS \)\) && utmctl_on_login_path; then$' $text `
            'an unattended run and --all-users keep writing the link as before'
        Assert-Match 'sudo -n ln -sfn "\$UTMCTL_BUNDLE" "\$UTMCTL_LINK"' $text 'the link itself is written as before'
    }

    It 'asks sudo -v once, on the attended branch, after naming the steps' {
        $lines = $script:InstallerText -split "`n"
        $sudoV = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*sudo -v( |$)') { $i } })
        Assert-Equal -Expected 1 -Actual $sudoV.Count -Because 'one prompt in the file'
        $collect = [array]::IndexOf($lines, '  collect_required_steps')
        Assert-True ($collect -ge 0 -and $collect -lt $sudoV[0]) 'the steps are named before the prompt'
    }
}

Describe 'the all-users switch' -Skip:$IsWindows {
    BeforeAll {
        $m = [regex]::Match($script:InstallerText, '(?ms)^# --- REGION: All-users mode\n(.*?)\n\n')
        if (-not $m.Success) { throw 'the All-users mode region was not found' }
        $script:SwitchRegion = $m.Groups[1].Value
    }

    It 'is read from an argument, from $0 as the one-liner passes it, and from YURUNA_ALL_USERS' -ForEach @(
        @{ Case = 'argument'; Invoke = 'bash -c "$code" _ --all-users'; Want = 1 }
        @{ Case = 'dollar-zero'; Invoke = 'bash -c "$code" --all-users'; Want = 1 }
        @{ Case = 'environment'; Invoke = 'YURUNA_ALL_USERS=1 bash -c "$code" _'; Want = 1 }
        @{ Case = 'nothing'; Invoke = 'bash -c "$code" _'; Want = 0 }
        @{ Case = 'unattended'; Invoke = 'bash -c "$code" _ --unattended --all-users'; Want = 0 }
    ) {
        $code = "set -euo pipefail`nYURUNA_UNATTENDED=0`nfor a in `"`$@`"; do [[ `"`$a`" == --unattended ]] && YURUNA_UNATTENDED=1; done`n" +
            $script:SwitchRegion + "`necho `"MODE `$YURUNA_ALL_USERS`""
        $body = "code=`$(cat <<'YURUNA_CODE'`n$code`nYURUNA_CODE`n)`n$Invoke"
        $r = Invoke-YurunaTestShell -Body $body
        Assert-Match "(?m)^MODE $Want$" $r.Output "$Case -> $($r.Output)"
    }
}
