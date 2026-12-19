<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42becfc9-11ad-4fcc-b60f-652868f872ec
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test install ubuntu sudo elevation pester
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
    Behavioral Pester guard on how the Ubuntu installer decides that a run needs
    root.
.DESCRIPTION
    Before its first change, an attended run without --all-users lists the
    machine-level steps it needs root for and asks for sudo only when that list
    is not empty. Each probe needs no privilege and fails toward "required": a
    probe that cannot tell lists its step. Steps judged after the checkout (the
    minimum versions, the bridge-pin sudoers grant) ask then, and a refused prompt
    leaves that step recorded, never the run half-done.

    The bodies under test are lifted out of install/ubuntu.kvm.sh. dpkg-query,
    systemctl, getent, virsh, sg and sudo are stubs reading files the test
    writes, so no case reaches the host's packages, services or sudo.

    Throw-based assertions (no Should), so the file runs standalone.
    Run: pwsh -NoProfile -Command "Invoke-Pester -Path framework/runner/modules/Test.UbuntuInstallRequiredSteps.Tests.ps1"
#>

BeforeAll {
$here      = Split-Path -Parent $PSCommandPath
$repoRoot  = (Resolve-Path (Join-Path -Path $here -ChildPath '../../..')).Path
$installer = Join-Path $repoRoot 'install/ubuntu.kvm.sh'

Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking

if (-not (Test-Path -LiteralPath $installer)) { throw "Installer not found: $installer" }
$script:InstallerText = Get-Content -LiteralPath $installer -Raw
$script:Lifted = Get-YurunaTestShellFunction -Text $script:InstallerText -Name @(
    'yuruna_require_step', 'yuruna_holds_sudo', 'yuruna_not_performed', 'report_not_performed',
    'libvirt_system_virsh', 'libvirt_unit_ready', 'collect_required_steps',
    'yuruna_prime_sudo', 'yuruna_elevate_late', 'bridge_pin_grant_in_force')

# Every probe answers from a file under $FAKE_ROOT; a missing file is a negative
# answer, the way the real command fails.
$script:Prelude = @'
set -euo pipefail
log()  { printf 'LOG %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
die()  { printf 'DIE %s\n' "$*"; exit 1; }
sudo_notice() { printf 'NOTICE %s\n' "$*"; }
yuruna_sudo_prompt() { printf 'PROMPT(%s)' "$1"; }
note_issue() { printf 'ISSUE %s\n' "$*"; }
answer() { [[ -f "$FAKE_ROOT/$1" ]] || return 1; cat "$FAKE_ROOT/$1"; }
has() { [[ -f "$FAKE_ROOT/$1" ]]; }
dpkg-query() { answer "dpkg.${*: -1}" || true; }
systemctl() {
  local verb="$1"; shift
  [[ "$1" == --quiet ]] && shift
  has "systemctl.$verb.$1"
}
getent() { answer "group.$2"; }
group_names() { answer session.groups || true; }
is_amd_ryzen_ai_platform() { has amd.platform; }
virsh() { shift 2; has virsh.fails && return 1; answer "virsh.$1"; }
sg() { printf 'SG %s\n' "$*" >> "$FAKE_ROOT/calls"; shift 2; bash -c "$(declare -f virsh answer has); FAKE_ROOT='$FAKE_ROOT'; $1"; }
pwsh() { :; }
gh() { :; }
USER=tester
YURUNA_REQUIRED_STEPS=()
YURUNA_NOT_PERFORMED=()
YURUNA_SUDO_HELD=0
APT_PACKAGES=(qemu-utils libvirt-daemon-system git)
'@

function New-StepSandbox {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: creates a temp sandbox tree the test removes in its finally block; not user-facing state.')]
    param([hashtable]$Files = @{}, [string[]]$Without = @())
    $root = New-YurunaTestTempDir -Prefix 'yuruna-required'
    # A host the installer prepared: every package installed, both services
    # enabled and running, the account in both groups and its session too, and
    # the default network active and set to autostart.
    $prepared = @{
        'dpkg.qemu-utils' = 'install ok installed'
        'dpkg.libvirt-daemon-system' = 'install ok installed'
        'dpkg.git' = 'hold ok installed'
        'systemctl.is-enabled.libvirtd' = ''
        'systemctl.is-enabled.virtlogd' = ''
        'systemctl.is-active.libvirtd' = ''
        'systemctl.is-active.virtlogd' = ''
        'group.libvirt' = 'libvirt:x:120:other,tester'
        'group.kvm' = 'kvm:x:108:tester'
        'session.groups' = "tester`nlibvirt`nkvm"
        'virsh.net-list' = 'default'
        'virsh.net-info' = "Name:           default`nActive:         yes`nAutostart:      yes"
    }
    foreach ($name in $Without) { $prepared.Remove($name) }
    foreach ($key in $Files.Keys) { $prepared[$key] = $Files[$key] }
    foreach ($key in $prepared.Keys) {
        [IO.File]::WriteAllText((Join-Path $root $key), [string]$prepared[$key] + "`n")
    }
    return $root
}

function Invoke-StepShell {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Body)
    $text = @($script:Prelude, "FAKE_ROOT='$Root'", $script:Lifted, $Body) -join "`n"
    return Invoke-YurunaTestShell -Body $text
}

$script:ListSteps = 'collect_required_steps; for s in ${YURUNA_REQUIRED_STEPS[@]+"${YURUNA_REQUIRED_STEPS[@]}"}; do echo "STEP $s"; done; echo DONE'
}

Describe 'the probes that decide whether an attended run needs root' {
    It 'lists nothing on a host the installer already prepared' {
        $root = New-StepSandbox
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^DONE$' $r.Output $r.Output
            Assert-False ($r.Output -match 'STEP ') 'a prepared host needs no sudo for the installer''s own steps'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'lists a package that is absent, half-configured or removed with its configuration kept' {
        $root = New-StepSandbox -Files @{ 'dpkg.git' = 'deinstall ok config-files'; 'dpkg.libvirt-daemon-system' = 'install ok half-configured' } -Without @('dpkg.qemu-utils')
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP apt: install qemu-utils libvirt-daemon-system git$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'treats an idle service behind an active socket as ready, and a disabled one as required' {
        $root = New-StepSandbox -Files @{ 'systemctl.is-active.libvirtd.socket' = '' } -Without @('systemctl.is-active.libvirtd', 'systemctl.is-enabled.virtlogd')
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-False ($r.Output -match 'enable and start libvirtd') 'socket activation starts an idle libvirtd on the next connection'
            Assert-Match '(?m)^STEP systemd: enable and start virtlogd$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'lists the group and, since the network cannot be read without it, the network too' {
        $root = New-StepSandbox -Files @{ 'group.libvirt' = 'libvirt:x:120:other' }
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP groups: add tester to libvirt$' $r.Output $r.Output
            Assert-Match '(?m)^STEP libvirt: start the default network and set it to autostart \(not readable without root yet\)$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'reads the network through sg when the account joined libvirt after this session started' {
        $root = New-StepSandbox -Files @{ 'session.groups' = "tester`nkvm" }
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-False ($r.Output -match 'STEP ') $r.Output
            Assert-Match 'SG libvirt -c virsh --connect qemu:///system net-list --all --name' (Get-Content -LiteralPath (Join-Path $root 'calls') -Raw) 'the session lacks the group, so sg supplies it'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'lists an inactive network, and asks nothing for a network that does not exist' {
        $root = New-StepSandbox -Files @{ 'virsh.net-info' = "Name: default`nActive:         no`nAutostart:      yes" }
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP libvirt: start the default network and set it to autostart$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
        $root = New-StepSandbox -Files @{ 'virsh.net-list' = 'other' }
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-False ($r.Output -match 'STEP ') 'a missing network is reported later, not redefined, so it needs no root'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'lists a step it cannot judge because virsh does not answer' {
        $root = New-StepSandbox -Files @{ 'virsh.fails' = '' }
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            Assert-Match '(?m)^STEP libvirt: start the default network.*not readable without root yet\)$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'lists the AMD platform''s shadowing python3 only where that link exists' {
        $root = New-StepSandbox -Files @{ 'amd.platform' = '' }
        try {
            $r = Invoke-StepShell -Root $root -Body $script:ListSteps
            # The stub host has no /usr/local/bin/python3 link into /opt/cpython.
            if (-not (Test-Path -LiteralPath '/usr/local/bin/python3')) {
                Assert-False ($r.Output -match 'STEP python3') $r.Output
            }
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'asking for sudo once' {
    It 'refuses with 2 an account that cannot elevate, and asks nothing' {
        $root = New-StepSandbox
        try {
            $r = Invoke-StepShell -Root $root -Body 'yuruna_can_elevate() { return 1; }; sudo() { echo "SUDO $*"; }; rc=0; yuruna_prime_sudo || rc=$?; echo "RC $rc HELD $YURUNA_SUDO_HELD"'
            Assert-Match '(?m)^RC 2 HELD 0$' $r.Output $r.Output
            Assert-False ($r.Output -match 'SUDO ') 'nothing is asked of an account that cannot elevate'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'returns 1 when the prompt is refused, and holds nothing' {
        $root = New-StepSandbox
        try {
            $r = Invoke-StepShell -Root $root -Body 'yuruna_can_elevate() { return 0; }; sudo() { echo "SUDO $*"; return 1; }; rc=0; yuruna_prime_sudo || rc=$?; echo "RC $rc HELD $YURUNA_SUDO_HELD"'
            Assert-Match '(?m)^SUDO -v -p PROMPT\(make the changes shown above\)$' $r.Output $r.Output
            Assert-Match '(?m)^RC 1 HELD 0$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'asks once, however many steps ask afterward' {
        $root = New-StepSandbox
        try {
            $body = 'yuruna_can_elevate() { return 0; }; sudo() { [[ "$1" == -v ]] && echo "SUDO $*"; return 0; }; ' +
                'yuruna_prime_sudo; kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true; ' +
                'yuruna_elevate_late "a floor"; yuruna_elevate_late "the grant"; echo "HELD $YURUNA_SUDO_HELD"'
            $r = Invoke-StepShell -Root $root -Body $body
            Assert-Equal -Expected 1 -Actual @([regex]::Matches($r.Output, '(?m)^SUDO -v -p ')).Count -Because $r.Output
            Assert-Match '(?m)^HELD 1$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'stops its keepalive without holding the run''s output open' {
        # Stopping the keepalive in its sleep leaves that sleep running. A sleep
        # shim records its PID and becomes the real sleep, so the stop lands
        # mid-sleep every time; the fixture completes only when that orphan
        # does not hold its output.
        $root = New-StepSandbox
        try {
            $body = 'yuruna_can_elevate() { return 0; }; sudo() { return 0; }; real_sleep=$(command -v sleep); ' +
                'mkdir -p "$FAKE_ROOT/bin"; ' +
                'printf ''#!/usr/bin/env bash\necho $$ > "%s/sleeping"\nexec "%s" "$@"\n'' "$FAKE_ROOT" "$real_sleep" > "$FAKE_ROOT/bin/sleep"; ' +
                'chmod +x "$FAKE_ROOT/bin/sleep"; PATH="$FAKE_ROOT/bin:$PATH"; ' +
                'yuruna_prime_sudo; ' +
                'for _ in $(seq 200); do [[ -s "$FAKE_ROOT/sleeping" ]] && break; "$real_sleep" 0.1; done; ' +
                '[[ -s "$FAKE_ROOT/sleeping" ]] && echo SLEEPING; kill "$SUDO_KEEPALIVE_PID"; echo STOPPED'
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-StepShell -Root $root -Body $body
            Assert-Match '(?m)^SLEEPING$' $r.Output "the keepalive reached its sleep before it was stopped: $($r.Output)"
            Assert-Match '(?m)^STOPPED$' $r.Output $r.Output
            Assert-True ($clock.Elapsed.TotalSeconds -lt 20) "the run's output ends with the run, not with the keepalive's sleep ($($clock.Elapsed.TotalSeconds) s)"
        } finally {
            $orphan = Join-Path $root 'sleeping'
            if (Test-Path -LiteralPath $orphan) {
                $null = Invoke-YurunaTestShell -Body "kill `"`$(cat '$orphan')`" 2>/dev/null || true"
            }
            Remove-YurunaTestTempDir $root
        }
    }

    It 'starts the same keepalive in the macOS installer' {
        $keepalive = '(?m)^\s*\( while true; do sudo -n true .*\) </dev/null >/dev/null 2>&1 &$'
        $macText = Get-Content -LiteralPath (Join-Path $repoRoot 'install/macos.utm.sh') -Raw
        $ubuntu = [regex]::Match($script:InstallerText, $keepalive)
        $mac = [regex]::Match($macText, $keepalive)
        Assert-True $ubuntu.Success 'the Ubuntu keepalive runs with its standard streams on /dev/null'
        Assert-True $mac.Success 'the macOS keepalive runs with its standard streams on /dev/null'
        Assert-Equal -Expected $ubuntu.Value.Trim() -Actual $mac.Value.Trim() -Because 'one keepalive, tested once, runs in both installers'
    }

    It 'boxes all sudo reasons without truncation and shows the same yellow prompt in both installers' {
        $helpers = '(?ms)^sudo_notice\(\) \{.*?^yuruna_sudo_prompt\(\) \{[^\n]*\n.*?^export SUDO_PROMPT$'
        $macText = Get-Content -LiteralPath (Join-Path $repoRoot 'install/macos.utm.sh') -Raw
        $ubuntu = [regex]::Match($script:InstallerText, $helpers)
        $mac = [regex]::Match($macText, $helpers)
        Assert-True $ubuntu.Success 'the Ubuntu installer defines the sudo notice and prompt'
        Assert-Equal -Expected $ubuntu.Value -Actual $mac.Value -Because 'one announcement style, tested once, runs in both installers'
        $packages = 'apt: install qemu-utils libvirt-daemon-system virt-manager git'
        $longName = 'a' * 55 + '-tail'
        $r = Invoke-YurunaTestShell -Body ($ubuntu.Value + "`nsudo_notice 'needed for: x' '$packages' '$longName'`nyuruna_sudo_prompt 'make a test change'`necho`nprintf '%s\n' `"`$SUDO_PROMPT`"")
        $esc = [char]27
        $border = '  +---------------------------------------------------------------+'
        $box = @(
            "$esc[1;33m$border"
            ('  | {0,-61} |' -f 'This script needs sudo for:')
            ('  | {0,-61} |' -f '    * needed for: x')
            ('  | {0,-61} |' -f '    * apt: install qemu-utils libvirt-daemon-system')
            ('  | {0,-61} |' -f '      virt-manager git')
            ('  |     * {0} |' -f ('a' * 55))
            ('  | {0,-61} |' -f '      -tail')
            ('  | {0,-61} |' -f 'If prompted, enter your login password on this machine.')
            "$border$esc[0m"
        ) -join "`n"
        $diagnostic = $r.Output.Replace("$esc", '<ESC>')
        Assert-True ($r.Output.Contains($box)) "one yellow box keeps every reason and wraps long lines: $diagnostic"
        Assert-True ($r.Output.Contains("$esc[33m[sudo] Administrator rights are necessary to make a test change. Enter the login password for %u on this machine.`nPassword: $esc[0m")) "the prompt is yellow and says why: $diagnostic"
        Assert-True ($r.Output.Contains("necessary to run this step. Enter the login password for %u on this machine.`nPassword: $esc[0m")) 'a sudo started without -p still says why it asks'
    }

    It 'holds a credential in an unattended run without asking for one' {
        $root = New-StepSandbox
        try {
            $r = Invoke-StepShell -Root $root -Body 'YURUNA_UNATTENDED=1; sudo() { echo "SUDO $*"; }; yuruna_prime_sudo; echo "HELD $YURUNA_SUDO_HELD"'
            Assert-Match '(?m)^HELD 1$' $r.Output $r.Output
            Assert-False ($r.Output -match 'SUDO ') 'the host update provisioned the rule; an unattended run never prompts'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'reports a late step whose prompt is refused, and goes on' {
        $root = New-StepSandbox
        try {
            $body = 'yuruna_can_elevate() { return 0; }; sudo() { return 1; }; ' +
                'if yuruna_elevate_late "PowerShell is below its floor"; then echo RAN; else note_issue "left undone"; fi; echo CONTINUED'
            $r = Invoke-StepShell -Root $root -Body $body
            Assert-Match '(?m)^NOTICE PowerShell is below its floor$' $r.Output $r.Output
            Assert-Match '(?m)^ISSUE left undone$' $r.Output $r.Output
            Assert-Match '(?m)^CONTINUED$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'lists what was not performed, and prints nothing when nothing was left out' {
        $root = New-StepSandbox
        try {
            $r = Invoke-StepShell -Root $root -Body 'report_not_performed; echo EMPTY-DONE; yuruna_not_performed "virt-manager: upgrade it"; report_not_performed'
            Assert-Match '(?s)^EMPTY-DONE' $r.Output 'an empty report prints nothing'
            Assert-Match '(?m)^LOG   virt-manager: upgrade it$' $r.Output $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'the bridge-pin grant is judged from the account''s own sudo listing' {
    BeforeAll {
        $script:RuleLine = '    (root) NOPASSWD: /usr/bin/nmcli connection modify yuruna-br0 ipv4.dhcp-client-id mac ipv4.dhcp-iaid mac ipv4.dhcp-send-release yes'
        function Invoke-GrantProbe {
            param([string]$Listing, [switch]$NoFile, [switch]$ListingFails)
            $root = New-StepSandbox
            try {
                $file = Join-Path $root 'yuruna-bridge-pin'
                if (-not $NoFile) { [IO.File]::WriteAllText($file, "rule`n") }
                [IO.File]::WriteAllText((Join-Path $root 'sudo.listing'), "$Listing`n")
                $fail = if ($ListingFails) { 'return 1' } else { 'answer sudo.listing' }
                $body = "sudo() { [[ `"`$*`" == '-n -k -l' ]] || { echo `"UNEXPECTED `$*`"; return 1; }; $fail; }; " +
                    "if bridge_pin_grant_in_force '$file'; then echo IN-FORCE; else echo NOT-IN-FORCE; fi"
                return Invoke-StepShell -Root $root -Body $body
            } finally { Remove-YurunaTestTempDir $root }
        }
    }

    It 'finds the grant for this account' {
        $r = Invoke-GrantProbe -Listing "User tester may run the following commands on h:`n    (ALL : ALL) ALL`n$script:RuleLine"
        Assert-Match '(?m)^IN-FORCE$' $r.Output $r.Output
    }

    It 'accepts a bridge name an operator set' {
        $r = Invoke-GrantProbe -Listing ($script:RuleLine -replace 'yuruna-br0', 'br-lab')
        Assert-Match '(?m)^IN-FORCE$' $r.Output $r.Output
    }

    It 'does not take permission for the grant: the command has to be NOPASSWD' {
        $r = Invoke-GrantProbe -Listing "    (ALL : ALL) ALL`n    (root) /usr/bin/nmcli connection modify yuruna-br0 ipv4.dhcp-client-id mac ipv4.dhcp-iaid mac ipv4.dhcp-send-release yes"
        Assert-Match '(?m)^NOT-IN-FORCE$' $r.Output $r.Output
    }

    It 'counts a listing that needs a password, or no file, as not in force' {
        $r = Invoke-GrantProbe -Listing $script:RuleLine -ListingFails
        Assert-Match '(?m)^NOT-IN-FORCE$' $r.Output $r.Output
        $r = Invoke-GrantProbe -Listing $script:RuleLine -NoFile
        Assert-Match '(?m)^NOT-IN-FORCE$' $r.Output $r.Output
        Assert-False ($r.Output -match 'UNEXPECTED') 'the probe only lists, with -n and -k'
    }
}

Describe 'install_bridge_pin_sudoers replaces another rule visibly' {
    BeforeAll {
        $script:InstallLifted = Get-YurunaTestShellFunction -Text $script:InstallerText -Name 'install_bridge_pin_sudoers'
        function Invoke-PinInstall {
            param([string]$Previous)
            $root = New-StepSandbox
            New-Item -ItemType Directory -Path (Join-Path $root 'checkout/framework/host/ubuntu.kvm'), (Join-Path $root 'sudoers.d') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $root 'checkout/framework/host/ubuntu.kvm/yuruna-bridge-pin.sudoers'),
                "# grant`nytest ALL=(root) NOPASSWD: /usr/bin/nmcli connection modify yuruna-br0 ipv4.dhcp-client-id mac ipv4.dhcp-iaid mac ipv4.dhcp-send-release yes`n")
            $dst = Join-Path $root 'sudoers.d/yuruna-bridge-pin'
            if ($Previous) { [IO.File]::WriteAllText($dst, $Previous) }
            # The rule's fixed path is pointed at the sandbox; sudo, visudo and
            # install run as the account against it.
            $lifted = $script:InstallLifted.Replace('/etc/sudoers.d/yuruna-bridge-pin', $dst)
            $body = @(
                "YURUNA_DIR='$root/checkout'"
                'yuruna_track_tmp() { :; }'
                'sudo() { case "$1" in visudo) return 0 ;; install) shift; while [[ "$1" == -* ]]; do shift 2; done; cp "$1" "$2" ;; *) "$@" ;; esac; }'
                $lifted
                'install_bridge_pin_sudoers'
            ) -join "`n"
            $r = Invoke-StepShell -Root $root -Body $body
            return @{ Run = $r; Root = $root; Dst = $dst }
        }
    }

    It 'reports previous -> new and keeps the previous rule beside the new one' {
        $x = Invoke-PinInstall -Previous "other ALL=(root) NOPASSWD: /usr/bin/nmcli connection modify br-lab ipv4.dhcp-client-id mac ipv4.dhcp-iaid mac ipv4.dhcp-send-release yes`n"
        try {
            Assert-Match 'yuruna-bridge-pin: other ALL=\(root\) NOPASSWD: .*br-lab.* -> tester ALL=\(root\) NOPASSWD: .*yuruna-br0' $x.Run.Output $x.Run.Output
            $backup = @(Get-ChildItem -LiteralPath (Split-Path -Parent $x.Dst) -Filter 'yuruna-bridge-pin.yuruna-backup.*')
            Assert-Equal -Expected 1 -Actual $backup.Count -Because 'the previous rule is recoverable'
            Assert-Match 'br-lab' ([IO.File]::ReadAllText($backup[0].FullName)) 'the backup holds the previous rule'
            Assert-Match '^tester ALL' (@([IO.File]::ReadAllLines($x.Dst)) | Where-Object { $_ -notmatch '^#' } | Select-Object -First 1) 'the new rule names the account that ran'
        } finally { Remove-YurunaTestTempDir $x.Root }
    }

    It 'writes no backup and reports nothing when the rule is already this one' {
        $x = Invoke-PinInstall -Previous "# grant`ntester ALL=(root) NOPASSWD: /usr/bin/nmcli connection modify yuruna-br0 ipv4.dhcp-client-id mac ipv4.dhcp-iaid mac ipv4.dhcp-send-release yes`n"
        try {
            Assert-False ($x.Run.Output -match 'yuruna-bridge-pin: ') $x.Run.Output
            Assert-Equal -Expected 0 -Actual @(Get-ChildItem -LiteralPath (Split-Path -Parent $x.Dst) -Filter '*.yuruna-backup.*').Count -Because 'an unchanged rule leaves nothing behind'
        } finally { Remove-YurunaTestTempDir $x.Root }
    }
}

Describe 'the all-users switch' {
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
        $root = New-StepSandbox
        try {
            $code = "set -euo pipefail`nYURUNA_UNATTENDED=0`nfor a in `"`$@`"; do [[ `"`$a`" == --unattended ]] && YURUNA_UNATTENDED=1; done`n" +
                $script:SwitchRegion + "`necho `"MODE `$YURUNA_ALL_USERS`""
            $body = "code=`$(cat <<'YURUNA_CODE'`n$code`nYURUNA_CODE`n)`n$Invoke"
            $r = Invoke-YurunaTestShell -Body $body
            Assert-Match "(?m)^MODE $Want$" $r.Output "$Case -> $($r.Output)"
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'install/ubuntu.kvm.sh guards every privileged region' {
    It 'asks sudo -v only from yuruna_prime_sudo, and calls plain sudo only on a held credential or a required step' {
        # The regions that run plain sudo without a guard of their own each act
        # only on what a probe already listed: an absent package set, PowerShell
        # or gh, a missing group membership, or the shadowing python3 link.
        $text = $script:InstallerText
        Assert-Match '(?m)^if yuruna_holds_sudo; then\n  refresh_apt_index\nelse' $text 'the index refresh'
        Assert-Match '(?m)^if yuruna_holds_sudo; then\n  log "Installing / upgrading required apt packages"' $text 'the package set'
        Assert-Match '(?m)^if yuruna_holds_sudo; then\n  log "Enabling libvirtd \+ virtlogd"' $text 'the libvirt services'
        Assert-Match '(?m)^if yuruna_holds_sudo; then\n  ensure_default_network\nfi' $text 'the default network'
        Assert-Match '(?m)^if yuruna_holds_sudo \|\| \[\[ "\$\(pwsh_source\)" == user \]\]; then\n  bring_powershell_to_newest\nelse' $text 'the PowerShell upgrade, which this account''s own copy needs no credential for'
        Assert-Match '(?m)^if yuruna_holds_sudo; then\n  bring_amd_ryzen_ai_platform_to_floors\nelif amd_platform_floor_shortfall; then' $text 'the AMD platform floors'
        Assert-Match 'yuruna_holds_sudo \|\| \{ ! bridge_pin_grant_in_force /etc/sudoers.d/yuruna-bridge-pin && yuruna_elevate_late' $text 'the bridge-pin grant'
    }
}

Describe 'GitHub CLI apt maintenance' {
    BeforeAll {
        $script:GitHubAptFunctions = Get-YurunaTestShellFunction -Text $script:InstallerText -Name @(
            'apt_key_fingerprints', 'verify_key_fingerprints', 'apt_package_held', 'gh_apt_source_line',
            'install_gh_apt_keyring', 'rotate_gh_apt_keyring', 'gh_apt_managed', 'include_gh_apt_upgrade', 'refresh_apt_index')
        $script:GitHubAptStubs = @'
GH_APT_LIST="$FAKE_ROOT/github-cli.list"
GH_APT_KEYRING="$FAKE_ROOT/githubcli-archive-keyring.gpg"
GH_APT_KEY_FPR_NEW=current
GH_APT_KEY_FPR_OLD=legacy
GH_APT_KEY_FPR_NEW=${GH_APT_KEY_FPR_NEW^^}
GH_APT_KEY_FPR_OLD=${GH_APT_KEY_FPR_OLD^^}
yuruna_track_tmp() { :; }
retire_pwsh_noble_source() { :; }
retry_apt_update_without_pwsh_noble_source() { return 100; }
sudo() { while [[ "$1" == *=* ]]; do shift; done; "$@"; }
apt-mark() { answer holds || true; }
dpkg() {
  if [[ "$1" == --print-architecture ]]; then echo amd64; else [[ "$2 $3 $4" == '2.105.0 lt 2.107.0' ]]; fi
}
dpkg-query() {
  if [[ "$1" == -S ]]; then printf '%s: %s\n' "$(answer gh.owner)" "${@: -1}"; else echo 2.105.0; fi
}
apt-cache() {
  if [[ "$1" == policy ]]; then printf 'Candidate: 2.107.0\n'; else answer madison.gh; fi
}
apt-get() {
  printf 'APT %s\n' "$*" >> "$FAKE_ROOT/calls"
  if [[ "$1" == update ]]; then grep -x CURRENT "$GH_APT_KEYRING" >/dev/null; else ! has gh.uninstallable; fi
}
curl() { answer downloaded.key > "${@: -1}"; }
gpg() { while IFS= read -r key; do printf 'pub:::::::::\nfpr:::::::::%s:\n' "$key"; done < "${@: -1}"; }
install() { printf 'INSTALL %s\n' "${@: -1}" >> "$FAKE_ROOT/calls"; cp -- "$3" "$4"; }
unset -f gh
mkdir -p "$FAKE_ROOT/bin"
printf '#!/bin/sh\n' > "$FAKE_ROOT/bin/gh"
chmod +x "$FAKE_ROOT/bin/gh"
PATH="$(cd "$FAKE_ROOT/bin" && pwd -P):$PATH"
'@
        function Invoke-GitHubAptFixture {
            param([string]$Root, [string]$Body)
            return Invoke-StepShell -Root $Root -Body (@($script:GitHubAptStubs, $script:GitHubAptFunctions, $Body) -join "`n")
        }
    }

    It 'refreshes apt after rotating an installer-shaped source from the retired signing key' {
        $root = New-StepSandbox -Files @{ 'downloaded.key' = "CURRENT`nLEGACY"; 'githubcli-archive-keyring.gpg' = 'LEGACY' }
        try {
            $r = Invoke-GitHubAptFixture -Root $root -Body 'gh_apt_source_line > "$GH_APT_LIST"; refresh_apt_index; echo UPDATED'
            Assert-Equal 0 $r.ExitCode $r.Output
            Assert-Match '(?m)^UPDATED$' $r.Output
            $calls = Get-Content -LiteralPath (Join-Path $root 'calls') -Raw
            Assert-Match 'INSTALL [^\n]+/githubcli-archive-keyring\.gpg\nAPT update -q' $calls 'the verified ring is installed before apt reads the index'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'retains the existing keyring for <Case>' -ForEach @(
        @{ Case = 'an operator-modified source'; Key = 'LEGACY'; Download = 'CURRENT'; Source = 'echo "# operator note" >> "$GH_APT_LIST"' }
        @{ Case = 'an already current source'; Key = 'CURRENT'; Download = 'CURRENT'; Source = ':' }
        @{ Case = 'an unexpected replacement key'; Key = 'LEGACY'; Download = 'FOREIGN'; Source = ':' }
    ) {
        $root = New-StepSandbox -Files @{ 'downloaded.key' = $Download; 'githubcli-archive-keyring.gpg' = $Key }
        try {
            $r = Invoke-GitHubAptFixture -Root $root -Body ('gh_apt_source_line > "$GH_APT_LIST"; ' + $Source + '; rotate_gh_apt_keyring')
            Assert-Equal 0 $r.ExitCode $r.Output
            Assert-Equal $Key ((Get-Content -LiteralPath (Join-Path $root 'githubcli-archive-keyring.gpg') -Raw).Trim())
            Assert-False (Test-Path -LiteralPath (Join-Path $root 'calls')) 'no replacement key was installed'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'selects an apt GitHub CLI upgrade only when allowed for <Case>' -ForEach @(
        @{ Case = 'an apt-managed GitHub CLI with an available candidate'; Held = 1; Owner = 'gh'; Files = @{}; Select = $true }
        @{ Case = 'a non-sudo run'; Held = 0; Owner = 'gh'; Files = @{}; Select = $false }
        @{ Case = 'an operator-held package'; Held = 1; Owner = 'gh'; Files = @{ holds = 'gh' }; Select = $false }
        @{ Case = 'a different executable on PATH'; Held = 1; Owner = 'custom'; Files = @{}; Select = $false }
        @{ Case = 'a candidate that cannot resolve'; Held = 1; Owner = 'gh'; Files = @{ 'gh.uninstallable' = 'yes' }; Select = $false }
        @{ Case = 'a candidate absent from configured sources'; Held = 1; Owner = 'gh'; Files = @{ 'madison.gh' = '' }; Select = $false }
    ) {
        $seed = @{ 'gh.owner' = $Owner; 'madison.gh' = 'gh | 2.107.0 | https://cli.github.com/packages stable/main amd64 Packages' }
        foreach ($name in $Files.Keys) { $seed[$name] = $Files[$name] }
        $root = New-StepSandbox -Files $seed
        try {
            $r = Invoke-GitHubAptFixture -Root $root -Body "YURUNA_SUDO_HELD=$Held; include_gh_apt_upgrade; printf 'PACKAGE %s\n' `"`${APT_PACKAGES[@]}`""
            Assert-Equal 0 $r.ExitCode $r.Output
            Assert-Equal $Select ($r.Output -match '(?m)^PACKAGE gh$') $r.Output
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'a PowerShell this account installs for itself' {
    BeforeAll {
        $script:UserLifted = Get-YurunaTestShellFunction -Text $script:InstallerText -Name @('pwsh_source', 'install_pwsh_user_tarball', 'run_pwsh_source')
        function Invoke-UserPwsh {
            param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Body)
            # The release download is a stub that leaves a verified archive of
            # a fake pwsh; nothing here asks for root.
            $shellRoot = ConvertTo-ShellPath $Root
            $text = @(
                'set -euo pipefail'
                'log() { printf ''LOG %s\n'' "$*"; }'
                'die() { printf ''DIE %s\n'' "$*"; exit 1; }'
                'yuruna_cleanup_tmp_paths() { :; }'
                'sudo() { echo "UNEXPECTED sudo $*"; return 1; }'
                'powershell_deb_installed() { return 1; }'
                "HOME='$shellRoot/home'; USER=tester; ARCH=x86_64; PWSH_VERSION=7.7.0"
                'PWSH_USER_DIR="$HOME/.local/opt/microsoft/powershell/7"; PWSH_USER_LINK="$HOME/.local/bin/pwsh"'
                "fetch_pwsh_release_asset() { [[ `"`$3`" == user ]] || { echo `"UNEXPECTED staging `$3`"; return 1; }; PWSH_RELEASE_ASSET='$shellRoot/pwsh.tar.gz'; }"
                $script:UserLifted
                $Body
            ) -join "`n"
            # Git Bash otherwise copies the target, so readlink cannot show the
            # link the installer wrote. Emulated symlinks need no host privilege.
            $environment = @{}
            if ($IsWindows) {
                $environment.MSYS = (@($env:MSYS, 'winsymlinks:sys') | Where-Object { $_ }) -join ' '
                # Exercise the different /tmp mounts used by concurrent Git Bash workers.
                $environment.TMP = $environment.TEMP = Join-Path $Root 'home'
            }
            return Invoke-YurunaTestShell -Body $text -Environment $environment
        }
        function ConvertTo-ShellPath {
            param([Parameter(Mandatory)][string]$Path)
            # GNU tar treats C:\... as host:path. Keep the drive in /c/... form
            # because cygpath's /tmp can point at another worker's directory.
            if ($IsWindows -and $Path -match '^([A-Za-z]):[\\/]') {
                return '/' + $Matches[1].ToLowerInvariant() + $Path.Substring(2).Replace('\', '/')
            }
            if ($IsWindows) { return (& cygpath -u $Path) }
            return $Path
        }
        function New-PwshArchive {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: writes a fake release archive into a temp tree the test removes.')]
            param([Parameter(Mandatory)][string]$Root)
            New-Item -ItemType Directory -Path (Join-Path $Root 'payload'), (Join-Path $Root 'home') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $Root 'payload/pwsh'), "#!/bin/sh`necho 7.7.0`n")
            # Relative arguments, which every tar reads as local paths.
            Push-Location -LiteralPath $Root
            try { & tar -czf 'pwsh.tar.gz' -C 'payload' pwsh } finally { Pop-Location }
        }
    }

    It 'unpacks into the fixed directory and links it, without root' {
        $root = New-YurunaTestTempDir -Prefix 'yuruna-user-pwsh'
        try {
            New-PwshArchive -Root $root
            $r = Invoke-UserPwsh -Root $root -Body 'install_pwsh_user_tarball; readlink "$PWSH_USER_LINK"; echo "SOURCE $(pwsh_source "$PWSH_USER_LINK")"'
            Assert-False ($r.Output -match 'UNEXPECTED|DIE ') $r.Output
            Assert-Match ([regex]::Escape("$(ConvertTo-ShellPath $root)/home/.local/opt/microsoft/powershell/7/pwsh")) $r.Output 'the link names the fixed directory'
            Assert-Match '(?m)^SOURCE user$' $r.Output 'a copy in the fixed directory reads as this account''s own'
            Assert-True (Test-Path -LiteralPath (Join-Path $root 'home/.local/opt/microsoft/powershell/7/pwsh')) 'the interpreter is in place'
        } finally { Remove-YurunaTestTempDir $root }
    }

    It 'replaces the files in place on an upgrade, so the directory stays the same' {
        $root = New-YurunaTestTempDir -Prefix 'yuruna-user-pwsh'
        try {
            New-PwshArchive -Root $root
            $r = Invoke-UserPwsh -Root $root -Body 'install_pwsh_user_tarball; install_pwsh_user_tarball; ls "$PWSH_USER_DIR/.." | wc -l'
            Assert-Match '(?m)^\s*1$' $r.Output 'one directory, never one per version'
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'the host controller unit for an account with its own PowerShell' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.HostUpdate.psm1') -Force -DisableNameChecking
        $script:UnitTemplate = Join-Path $repoRoot 'framework/host/ubuntu.kvm/host-controller/yuruna-host-controller.service'
    }

    It 'is byte for byte the template''s text when no prefix is named' {
        $plain = Get-HostUpdateControllerUnitText -TemplatePath $script:UnitTemplate -Account 'runner' -ShimPath '/home/runner/shim.sh'
        $empty = Get-HostUpdateControllerUnitText -TemplatePath $script:UnitTemplate -Account 'runner' -ShimPath '/home/runner/shim.sh' -PathPrefix ''
        Assert-Equal $plain $empty 'a host whose PowerShell is machine-wide keeps the unit it has'
        Assert-False ($plain -match 'Environment=') 'no PATH line'
    }

    It 'puts the account''s bin directory in front of systemd''s default PATH' {
        $text = Get-HostUpdateControllerUnitText -TemplatePath $script:UnitTemplate -Account 'runner' -ShimPath '/home/runner/shim.sh' -PathPrefix '/home/runner/.local/bin'
        Assert-Match '(?m)^User=runner\nEnvironment="PATH=/home/runner/\.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"$' $text $text
    }

    It 'refuses a prefix that is not one absolute directory' {
        Assert-Throw { Get-HostUpdateControllerUnitText -TemplatePath $script:UnitTemplate -Account 'runner' -ShimPath '/home/runner/shim.sh' -PathPrefix 'relative/bin' }
        Assert-Throw { Get-HostUpdateControllerUnitText -TemplatePath $script:UnitTemplate -Account 'runner' -ShimPath '/home/runner/shim.sh' -PathPrefix '/a:/b' }
    }
}
