<#PSScriptInfo
.VERSION 2026.12.18
.GUID 426f60c6-12ae-47e8-bf91-92c9c1eadd18
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test nas credential mtls seed service pester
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
    Pins that a service guest gets its NAS password over mutual TLS at first
    boot, and that no service seed carries it.
.DESCRIPTION
    The stash, pool control and download agent seeds used to render the NAS
    password into user-data, so it sat in the seed media and in the staging
    files a failed build left behind. The guest helper is run under sh with a
    stand-in curl on PATH; the seeds are rendered with the real renderer.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
    $script:Helper = Join-Path $script:RepoRoot 'framework/automation/yuruna-nas-credential.sh'

    function Invoke-NasCredentialHelper {
        param([string]$Root, [string]$Name = 'pool', [string]$Json = '', [int]$CurlExit = 0, [switch]$NoMaterial,
            [string]$Mount = '', [switch]$Mounted, [int]$MountExit = 0, [string]$Existing, [switch]$Unanswering,
            [switch]$MountpointFails, [switch]$FindmntUnavailable, [int]$PrimaryMountExit = 0,
            [string]$Fstab, [int]$LateMountExit = 0, [int]$FlockExit = 0, [switch]$BringUp, [int]$BringUpExit = 0,
            [int]$UnmountExit = 0, [int]$LazyUnmountExit = 0, [switch]$FstabWriteFails)
        $bin = Join-Path $Root 'bin'
        $cdir = Join-Path $Root 'host-config'
        $null = New-Item -ItemType Directory -Force -Path $bin, $cdir
        Set-Content -LiteralPath (Join-Path $Root 'host.env') -Value "YURUNA_SYZYGY_SERVICE_IP=192.0.2.7`nYURUNA_SYZYGY_SERVICE_PORT=8081" -NoNewline
        Set-Content -LiteralPath (Join-Path $cdir 'config.env') -Value 'YURUNA_CONFIG_SERVICE_PORT=9443' -NoNewline
        if (-not $NoMaterial) { foreach ($f in 'ca.crt', 'client.crt', 'client.key') { Set-Content -LiteralPath (Join-Path $cdir $f) -Value 'pem' } }
        $curl = Join-Path $bin 'curl'
        [IO.File]::WriteAllText($curl, "#!/bin/sh`nprintf '%s\n' `"`$*`" > '$Root/curl.args'`nprintf '%s' '$Json'`nexit $CurlExit`n")
        & chmod +x $curl
        # Stand-ins for the refresh path: whether the share is mounted (the
        # marker file), a mount that records how it was asked to mount, the
        # bring-up lock and the bring-up script.
        $marker = Join-Path $Root 'mounted'
        if ($Mounted) { $null = New-Item -ItemType File -Force -Path $marker }
        $mountpointCheck = if ($MountpointFails) { 'exit 1' } else { "[ -e '$marker' ]" }
        $findmntCheck = if ($FindmntUnavailable) { 'exit 127' } else { "[ -e '$marker' ]" }
        [IO.File]::WriteAllText((Join-Path $bin 'mountpoint'), "#!/bin/sh`n$mountpointCheck`n")
        [IO.File]::WriteAllText((Join-Path $bin 'findmnt'), "#!/bin/sh`nprintf '%s\n' `"`$*`" > '$Root/findmnt.args'`n" +
            "case `"`$*`" in *--json*) printf '%s' '{`"filesystems`":[{`"source`":`"//nas/pool`",`"options`":`"rw,vers=3.1.1,cache=none,username=ypool,credentials=/old/cred,password=old-secret,pass=old-alias,password2=old-alt,pass2=old-alt-alias`"}]}' ;; esac`n$findmntCheck`n")
        $primaryExit = if ($PrimaryMountExit) { $PrimaryMountExit } else { $MountExit }
        [IO.File]::WriteAllText((Join-Path $bin 'mount'), "#!/bin/sh`nprintf '%s\n' `"`$*`" >> '$Root/mount.args'`n" +
            "if [ `"`$1`" = '-o' ]; then exit $primaryExit; fi`n" +
            "if [ `"`$#`" -eq 1 ]; then [ $LateMountExit -ne 0 ] || : > '$marker'; exit $LateMountExit; fi`n" +
            "for option in `"`$@`"; do case `"`$option`" in *credentials=*) file=`${option##*credentials=}; cp -p `"`$file`" '$Root/alternate.cred' ;; esac; done`nexit $MountExit`n")
        [IO.File]::WriteAllText((Join-Path $bin 'flock'), "#!/bin/sh`nprintf '%s\n' `"`$*`" >> '$Root/flock.args'`nexit $FlockExit`n")
        # An unmount that records how it was asked, and a lazy detach (-l) that
        # can fail on its own; either one that succeeds leaves the share unmounted.
        [IO.File]::WriteAllText((Join-Path $bin 'umount'), "#!/bin/sh`nprintf '%s\n' `"`$*`" >> '$Root/umount.args'`n" +
            "case `" `$* `" in *' -l '*) rc=$LazyUnmountExit ;; *) rc=$UnmountExit ;; esac`n" +
            "[ `"`$rc`" -ne 0 ] || rm -f '$marker'`nexit `"`$rc`"`n")
        $bringUpScript = Join-Path $Root 'bring-up.sh'
        [IO.File]::WriteAllText($bringUpScript, "[ -e '$marker' ] && printf 'mounted\n' >> '$Root/bring-up.runs' || printf 'unmounted\n' >> '$Root/bring-up.runs'`nexit $BringUpExit`n")
        $fstabPath = Join-Path $Root 'fstab'
        if ($PSBoundParameters.ContainsKey('Fstab')) { [IO.File]::WriteAllText($fstabPath, $Fstab) }
        # A move that refuses only the replacement of the table, as a full or
        # read-only root file system would.
        if ($FstabWriteFails) {
            [IO.File]::WriteAllText((Join-Path $bin 'mv'), "#!/bin/sh`nfor last in `"`$@`"; do :; done`n[ `"`$last`" != '$fstabPath' ] || exit 1`nexec /bin/mv `"`$@`"`n")
            & chmod +x (Join-Path $bin 'mv')
        }
        [IO.File]::WriteAllText((Join-Path $bin 'timeout'), "#!/bin/sh`nshift`nexec `"`$@`"`n")
        $statExit = if ($Unanswering) { 1 } else { 0 }
        [IO.File]::WriteAllText((Join-Path $bin 'stat'), "#!/bin/sh`nexit $statExit`n")
        & chmod +x (Join-Path $bin 'mountpoint') (Join-Path $bin 'findmnt') (Join-Path $bin 'mount') (Join-Path $bin 'timeout') (Join-Path $bin 'stat') (Join-Path $bin 'flock') (Join-Path $bin 'umount')
        $cred = Join-Path $Root 'nas.cifs.cred'
        if ($PSBoundParameters.ContainsKey('Existing')) { [IO.File]::WriteAllText($cred, $Existing) }
        $saved = Save-YurunaTestEnvironment -Name 'PATH', 'YURUNA_HOST_CONFIG_DIR', 'YURUNA_HOST_ENV_FILE', 'YURUNA_NAS_CREDENTIAL_ATTEMPTS', 'YURUNA_NAS_CREDENTIAL_PAUSE_SECONDS',
            'YURUNA_FSTAB_FILE', 'YURUNA_SERVICE_BRINGUP_LOCK'
        try {
            $env:PATH = "${bin}:$($env:PATH)"
            $env:YURUNA_HOST_CONFIG_DIR = $cdir
            $env:YURUNA_HOST_ENV_FILE = Join-Path $Root 'host.env'
            $env:YURUNA_NAS_CREDENTIAL_ATTEMPTS = '2'
            $env:YURUNA_NAS_CREDENTIAL_PAUSE_SECONDS = '0'
            $env:YURUNA_FSTAB_FILE = $fstabPath
            $env:YURUNA_SERVICE_BRINGUP_LOCK = Join-Path $Root 'bring-up.lock'
            $helperArgs = @($Name, $cred)
            if ($Mount) { $helperArgs += $Mount }
            if ($BringUp) { $helperArgs += $bringUpScript }
            $out = & /bin/sh $script:Helper @helperArgs 2>&1
            $code = $LASTEXITCODE
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        return [pscustomobject]@{ Code = $code; Output = ($out -join "`n"); Cred = $cred; Args = (Join-Path $Root 'curl.args'); MountArgs = (Join-Path $Root 'mount.args')
            Fstab = $fstabPath; BringUpRuns = (Join-Path $Root 'bring-up.runs'); FlockArgs = (Join-Path $Root 'flock.args')
            UmountArgs = (Join-Path $Root 'umount.args'); Marker = $marker }
    }
}

Describe 'yuruna-nas-credential.sh' -Skip:$IsWindows {
    It 'writes an owner-only credentials file from the config service answer, over mutual TLS to the seeded host' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $r = Invoke-NasCredentialHelper -Root $root -Json '{"name":"pool","networkPath":"//nas/pool","username":"ypool","password":"p@ss w$rd!","version":"v1"}'
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Cred | Should -Be "username=ypool`npassword=p@ss w`$rd!`n"
        ((Get-Item -LiteralPath $r.Cred).UnixFileMode.value__ -band 0x3F) | Should -Be 0 -Because 'group and other have no access'
        $curlArgs = Get-Content -Raw -LiteralPath $r.Args
        $curlArgs | Should -Match '--cert .*client\.crt --key .*client\.key'
        $curlArgs | Should -Match 'yuruna-host-config:9443:192\.0\.2\.7:9443'
        $curlArgs | Should -Match '/v1/nas/pool'
    }
    It 'fails without writing a file when <Case>' -ForEach @(
        @{ Case = 'the config service does not answer'; Json = ''; CurlExit = 7; NoMaterial = $false }
        @{ Case = 'the answer carries no password'; Json = '{"username":"ypool","password":""}'; CurlExit = 0; NoMaterial = $false }
        @{ Case = 'the mutual-TLS material is absent'; Json = '{"username":"ypool","password":"x"}'; CurlExit = 0; NoMaterial = $true }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $r = Invoke-NasCredentialHelper -Root $root -Json $Json -CurlExit $CurlExit -NoMaterial:$NoMaterial
        $r.Code | Should -Be 1 -Because $r.Output
        Test-Path -LiteralPath $r.Cred | Should -BeFalse
    }
    It 'refuses an unknown storage tier' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        (Invoke-NasCredentialHelper -Root $root -Name 'other' -Json '{}').Code | Should -Be 1
    }
}

Describe 'yuruna-nas-credential.sh as the periodic refresh' -Skip:$IsWindows {
    It 'refreshes the images mount independently, including a share name with spaces' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $fstab = '//nas/image\040share/yuruna.images /mnt/yuruna-images cifs credentials=/c,cache=none,actimeo=0 0 0'
        $json = '{"username":"images","password":"rotated","networkPath":"//nas/image share/yuruna.images"}'
        $result = Invoke-NasCredentialHelper -Root $root -Name 'images' -Mount '/mnt/yuruna-images' -Mounted -Fstab $fstab -Json $json
        $result.Code | Should -Be 0 -Because $result.Output
        (Get-Content -Raw -LiteralPath $result.Args) | Should -Match '/v1/nas/images'
        (Get-Content -Raw -LiteralPath $result.MountArgs).Trim() | Should -BeExactly '-o remount /mnt/yuruna-images'
        (Get-Content -Raw -LiteralPath $result.Cred) | Should -BeExactly "username=images`npassword=rotated`n"
    }
    BeforeAll {
        $script:Rotated = '{"username":"ypool","password":"rotated"}'
    }
    It 'leaves a current credentials file and the share alone' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $current = "username=ypool`npassword=rotated`n"
        [IO.File]::WriteAllText((Join-Path $root 'nas.cifs.cred'), $current)
        $before = (Get-Item -LiteralPath (Join-Path $root 'nas.cifs.cred')).LastWriteTimeUtc
        Start-Sleep -Milliseconds 20
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' -Mounted
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'are current'
        (Get-Item -LiteralPath $r.Cred).LastWriteTimeUtc | Should -Be $before
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
    }
    It 'replaces a stale credential and remounts the mounted share in place' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' -Mounted -Existing "username=ypool`npassword=old`n"
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Cred | Should -Be "username=ypool`npassword=rotated`n"
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '-o remount /mnt/yuruna-pool'
    }
    It 'remounts a mounted share that stops answering even when the credential is current' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        [IO.File]::WriteAllText((Join-Path $root 'nas.cifs.cred'), "username=ypool`npassword=rotated`n")
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' -Mounted -Unanswering
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'does not answer; remounting it'
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '-o remount /mnt/yuruna-pool'
    }
    It 'remounts a disconnected share still in the mount table when <Case>' -ForEach @(
        @{ Case='the credential changed'; Previous='old'; Unanswering=$false },
        @{ Case='the credential is current but the share does not answer'; Previous='rotated'; Unanswering=$true }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' `
            -Mounted -MountpointFails -Unanswering:$Unanswering -Existing "username=ypool`npassword=$Previous`n"
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Cred | Should -Be "username=ypool`npassword=rotated`n"
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '-o remount /mnt/yuruna-pool'
        (Get-Content -Raw -LiteralPath (Join-Path $root 'findmnt.args')).Trim() |
            Should -BeExactly '--nocanonicalize --mountpoint /mnt/yuruna-pool --noheadings --output TARGET'
    }
    It 'keeps the mountpoint fallback when the mount-table lookup is unavailable' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' `
            -Mounted -FindmntUnavailable -Existing "username=ypool`npassword=old`n"
        $r.Code | Should -Be 0 -Because $r.Output
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '-o remount /mnt/yuruna-pool'
    }
    It 'replaces a stale credential but never mounts a share the bring-up did not configure' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' -BringUp `
            -Existing "username=ypool`npassword=old`n" -Fstab "//nas/other /mnt/other cifs credentials=/x 0 0`n# //nas/pool /mnt/yuruna-pool cifs credentials=/x 0 0`n"
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Cred | Should -Be "username=ypool`npassword=rotated`n"
        $r.Output | Should -Match 'has no cifs entry'
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
        Test-Path -LiteralPath $r.BringUpRuns | Should -BeFalse
    }
    It 'reports failure and keeps the new credential when <Case>' -ForEach @(
        @{ Case='both primary and alternate remounts fail'; PrimaryExit=32; AlternateExit=32; FindmntUnavailable=$false },
        @{ Case='the alternate-password lookup is unavailable'; PrimaryExit=22; AlternateExit=0; FindmntUnavailable=$true }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mount '/mnt/yuruna-pool' -Mounted `
            -PrimaryMountExit $PrimaryExit -MountExit $AlternateExit -FindmntUnavailable:$FindmntUnavailable -Existing "username=ypool`npassword=old`n"
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'could not be remounted'
        Get-Content -Raw -LiteralPath $r.Cred | Should -Be "username=ypool`npassword=rotated`n"
        @(Get-ChildItem -LiteralPath $root -Filter '.nas-remount-*').Count | Should -Be 0
    }
    It 'uses only the alternate password for successive active-session rotations' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($password in @('rotated', 'rotated-again')) {
            $json = @{ username='ypool'; password=$password } | ConvertTo-Json -Compress
            $r = Invoke-NasCredentialHelper -Root $root -Json $json -Mount '/mnt/yuruna-pool' -Mounted -PrimaryMountExit 22
            $r.Code | Should -Be 0 -Because $r.Output
            Get-Content -Raw -LiteralPath $r.Cred | Should -Be "username=ypool`npassword=$password`n"
            $alternate = Join-Path $root 'alternate.cred'
            Get-Content -Raw -LiteralPath $alternate | Should -Be "username=ypool`npassword2=$password`n"
            ((Get-Item -LiteralPath $alternate).UnixFileMode.value__ -band 0x3F) | Should -Be 0
            $calls = Get-Content -LiteralPath $r.MountArgs
            $calls[-1] | Should -Match '^-t cifs -o remount,rw,vers=3.1.1,cache=none,credentials=.* //nas/pool /mnt/yuruna-pool$'
            ($calls -join ' ') | Should -Not -Match 'password=|password2=|old-secret|old-alias|old-alt'
            @(Get-ChildItem -LiteralPath $root -Filter '.nas-remount-*').Count | Should -Be 0
        }
        @(Get-Content -LiteralPath $r.MountArgs).Count | Should -Be 4
    }
    It 'keeps the first-boot call writing the file even when it is current' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:Rotated -Mounted -Existing "username=ypool`npassword=rotated`n"
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'credentials written to'
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
    }
    It '<Seed> refreshes its own credential and share, and starts the timer where the NAS is configured' -ForEach @(
        @{ Seed = 'stash-service.base.user-data'; Line = 'yuruna-nas-credential.sh stash /etc/yuruna/ystash-nas.cifs.cred /mnt/ystash-nas /home/stash-admin/yuruna/framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh'
           Locked = 'ExecStart=/usr/bin/flock /run/lock/yuruna-service-bringup.lock /usr/local/lib/yuruna/stash-bringup.sh' }
        @{ Seed = 'pool-control-service.base.user-data'; Line = 'yuruna-nas-credential.sh pool /etc/yuruna/pool-nas.cifs.cred /mnt/yuruna-pool /home/pool-control-service-admin/yuruna/framework/guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh'
           Locked = 'flock /run/lock/yuruna-service-bringup.lock bash "$SCRIPT"' }
        @{ Seed = 'download-agent-service.base.user-data'; Line = 'yuruna-nas-credential.sh pool /etc/yuruna/pool-nas.cifs.cred /mnt/yuruna-pool /home/download-agent-service-admin/yuruna/framework/guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh'
           Locked = 'flock /run/lock/yuruna-service-bringup.lock bash "$SCRIPT"' }
    ) {
        $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot "framework/host/vmconfig/$Seed"))
        $text | Should -Match ([regex]::Escape("ExecStart=/usr/local/bin/$Line") + '\r?\n')
        $text | Should -Match ([regex]::Escape($Locked)) -Because 'the first-boot bring-up holds the lock the late mount waits on'
        $bringUp = ($Line -split ' ')[-1]
        Test-Path -LiteralPath (Join-Path $script:RepoRoot ($bringUp -replace '^/home/[^/]+/yuruna/', '')) | Should -BeTrue -Because 'the refresh runs the bring-up the seed fetched'
        $fetch = $text.IndexOf('/usr/local/bin/yuruna-nas-credential.sh ' + ($Line -split ' ')[1] + ' ', [StringComparison]::Ordinal)
        $enable = $text.IndexOf('systemctl enable --now yuruna-nas-credential-refresh.timer', [StringComparison]::Ordinal)
        $fetch | Should -BeGreaterThan 0
        $enable | Should -BeGreaterThan $fetch
    }
}

Describe 'yuruna-nas-credential.sh mounts a share the first boot could not' -Skip:$IsWindows {
    BeforeAll {
        $script:Configured = "//ypool-nas/work/yuruna.pool /mnt/yuruna-pool cifs credentials=/etc/yuruna/pool-nas.cifs.cred,vers=3.0,nofail,_netdev 0 0`n"
        $script:WithAddress = '{"username":"ypool","password":"rotated","networkIp":"192.0.2.25"}'
    }
    It 'mounts it and runs the bring-up again with the share in place when the credential <Case>' -ForEach @(
        @{ Case = 'is current'; Existing = "username=ypool`npassword=rotated`n" },
        @{ Case = 'was replaced'; Existing = "username=ypool`npassword=old`n" }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:WithAddress -Mount '/mnt/yuruna-pool' -BringUp -Existing $Existing -Fstab $script:Configured
        $r.Code | Should -Be 0 -Because $r.Output
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '/mnt/yuruna-pool'
        (Get-Content -Raw -LiteralPath $r.BringUpRuns).Trim() | Should -BeExactly 'mounted' -Because 'the services decide again only after the share is mounted'
        (Get-Content -Raw -LiteralPath $r.FlockArgs).Trim() | Should -BeExactly '-n 9' -Because 'the first-boot bring-up holds the same lock'
        $r.Output | Should -Match 'ran again with /mnt/yuruna-pool mounted'
    }
    It 'completes an fstab entry without an address with the one the host resolves, and reports it' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $other = "//nas/other /mnt/other cifs credentials=/x 0 0`n"
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:WithAddress -Mount '/mnt/yuruna-pool' -Existing "username=ypool`npassword=rotated`n" -Fstab ($other + $script:Configured)
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -LiteralPath $r.Fstab | Should -Be @(
            '//nas/other /mnt/other cifs credentials=/x 0 0',
            '//ypool-nas/work/yuruna.pool /mnt/yuruna-pool cifs credentials=/etc/yuruna/pool-nas.cifs.cred,vers=3.0,nofail,_netdev,ip=192.0.2.25 0 0')
        $r.Output | Should -Match 'ip=\(none\) -> ip=192\.0\.2\.25'
    }
    It 'reaches a share on the building host at the seeded host address' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json '{"username":"ypool","password":"rotated","networkIp":"127.0.0.1"}' -Mount '/mnt/yuruna-pool' `
            -Existing "username=ypool`npassword=rotated`n" -Fstab $script:Configured
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Fstab | Should -Match ',ip=192\.0\.2\.7 0 0'
    }
    It 'keeps an address the entry already has, and adds none the host did not send' -ForEach @(
        @{ Json = '{"username":"ypool","password":"rotated","networkIp":"192.0.2.25"}'; Entry = "//ypool-nas/work/yuruna.pool /mnt/yuruna-pool cifs credentials=/c,ip=198.51.100.4 0 0`n" },
        @{ Json = '{"username":"ypool","password":"rotated"}'; Entry = "//ypool-nas/work/yuruna.pool /mnt/yuruna-pool cifs credentials=/c 0 0`n" },
        @{ Json = '{"username":"ypool","password":"rotated","networkIp":"192.0.2.25,uid=0"}'; Entry = "//ypool-nas/work/yuruna.pool /mnt/yuruna-pool cifs credentials=/c 0 0`n" }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $Json -Mount '/mnt/yuruna-pool' -Existing "username=ypool`npassword=rotated`n" -Fstab $Entry
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly $Entry
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '/mnt/yuruna-pool'
    }
    It 'waits for the next refresh while a bring-up holds the lock' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:WithAddress -Mount '/mnt/yuruna-pool' -BringUp -FlockExit 1 `
            -Existing "username=ypool`npassword=rotated`n" -Fstab $script:Configured
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'a bring-up is running'
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
        Test-Path -LiteralPath $r.BringUpRuns | Should -BeFalse
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly $script:Configured
    }
    It 'never mounts over a mount point that holds files' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $mount = Join-Path $root 'mnt-pool'
        $null = New-Item -ItemType Directory -Force -Path $mount
        Set-Content -LiteralPath (Join-Path $mount 'written-while-unmounted') -Value 'x'
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:WithAddress -Mount $mount -BringUp `
            -Existing "username=ypool`npassword=rotated`n" -Fstab "//ypool-nas/work/yuruna.pool $mount cifs credentials=/c 0 0`n"
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'is not empty'
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
        Test-Path -LiteralPath $r.BringUpRuns | Should -BeFalse
    }
    It 'reports failure and runs no bring-up when <Case>' -ForEach @(
        @{ Case = 'the share still does not mount'; LateMountExit = 32; BringUpExit = 0; Expected = 'did not mount'; Runs = '' },
        @{ Case = 'the bring-up fails after the mount'; LateMountExit = 0; BringUpExit = 1; Expected = 'failed after /mnt/yuruna-pool was mounted'; Runs = 'mounted' }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json $script:WithAddress -Mount '/mnt/yuruna-pool' -BringUp -LateMountExit $LateMountExit -BringUpExit $BringUpExit `
            -Existing "username=ypool`npassword=rotated`n" -Fstab $script:Configured
        $r.Code | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape($Expected))
        $runs = if (Test-Path -LiteralPath $r.BringUpRuns) { (Get-Content -Raw -LiteralPath $r.BringUpRuns).Trim() } else { '' }
        $runs | Should -BeExactly $Runs
    }
}

Describe 'yuruna-nas-credential.sh releases a share the configuration no longer names' -Skip:$IsWindows {
    BeforeAll {
        $script:OldShare = '//ypool-nas/work/lab-a/yuruna.pool'
        $script:NewShare = '//ypool-nas/work/lab-b/yuruna.pool'
        $script:Other = "//nas/other /mnt/other cifs credentials=/x 0 0`n"
        $script:OldEntry = "$script:OldShare /mnt/yuruna-pool cifs credentials=/c,nofail,_netdev 0 0`n"
        $script:Moved = "$script:OldShare /mnt/yuruna-pool cifs credentials=/c,nofail,_netdev,noauto,x-yuruna-share-moved 0 0`n"
        $script:Current = "username=ypool`npassword=rotated`n"
        function Get-ShareJson([string]$Path) {
            @{ username = 'ypool'; password = 'rotated'; networkPath = $Path; networkIp = '192.0.2.25' } | ConvertTo-Json -Compress
        }
    }
    It 'unmounts the previous share, keeps it from mounting at boot and fails naming both shares' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:NewShare) -Mount '/mnt/yuruna-pool' -Mounted -BringUp `
            -Existing $script:Current -Fstab ($script:Other + $script:OldEntry)
        $r.Code | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape("the configured pool share is $script:NewShare, but /mnt/yuruna-pool is set up for $script:OldShare, which was unmounted; rebuild this VM"))
        (Get-Content -Raw -LiteralPath $r.UmountArgs).Trim() | Should -BeExactly '/mnt/yuruna-pool'
        Test-Path -LiteralPath $r.Marker | Should -BeFalse
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
        Test-Path -LiteralPath $r.BringUpRuns | Should -BeFalse
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly ($script:Other + $script:Moved)
        $r.Output | Should -Match ([regex]::Escape('credentials=/c,nofail,_netdev -> credentials=/c,nofail,_netdev,noauto,x-yuruna-share-moved'))
    }
    It 'reports the previous share as <Case> when it cannot be unmounted' -ForEach @(
        @{ Case = 'detached'; LazyExit = 0; Expected = 'was busy and is detached, so nothing new is written to it'; StillMounted = $false }
        @{ Case = 'still mounted'; LazyExit = 32; Expected = 'is still mounted because it could be neither unmounted nor detached'; StillMounted = $true }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:NewShare) -Mount '/mnt/yuruna-pool' -Mounted `
            -UnmountExit 32 -LazyUnmountExit $LazyExit -Existing $script:Current -Fstab $script:OldEntry
        $r.Code | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape("share is $script:NewShare, but /mnt/yuruna-pool is set up for $script:OldShare, which $Expected"))
        Get-Content -LiteralPath $r.UmountArgs | Should -Be @('/mnt/yuruna-pool', '-l /mnt/yuruna-pool')
        Test-Path -LiteralPath $r.Marker | Should -Be $StillMounted
        Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
    }
    It 'reports the previous options before the table is written and keeps the table when the write fails' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:NewShare) -Mount '/mnt/yuruna-pool' -Mounted `
            -Existing $script:Current -Fstab $script:OldEntry -FstabWriteFails
        $r.Code | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape('credentials=/c,nofail,_netdev -> credentials=/c,nofail,_netdev,noauto,x-yuruna-share-moved'))
        $r.Output | Should -Match ([regex]::Escape('could not change the /mnt/yuruna-pool entry'))
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly $script:OldEntry
        @(Get-ChildItem -LiteralPath $root -Filter 'fstab.yuruna.*') | Should -HaveCount 0
        $r.Output | Should -Match ([regex]::Escape("set up for $script:OldShare, which was unmounted; rebuild this VM"))
    }
    It 'never mounts the previous share an unmounted entry still names' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:NewShare) -Mount '/mnt/yuruna-pool' -BringUp `
            -Existing $script:Current -Fstab $script:OldEntry
        foreach ($run in 1, 2) {
            if ($run -eq 2) {
                $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:NewShare) -Mount '/mnt/yuruna-pool' -BringUp -Existing $script:Current
            }
            $r.Code | Should -Be 1 -Because $r.Output
            $r.Output | Should -Match ([regex]::Escape("set up for $script:OldShare, which is not mounted"))
            Test-Path -LiteralPath $r.MountArgs | Should -BeFalse
            Test-Path -LiteralPath $r.BringUpRuns | Should -BeFalse
            Test-Path -LiteralPath $r.UmountArgs | Should -BeFalse
        }
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly $script:Moved -Because 'the marked entry is not marked again'
    }
    It 'restores boot mounting when the configuration names the entry again' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:OldShare) -Mount '/mnt/yuruna-pool' -BringUp `
            -Existing $script:Current -Fstab $script:Moved
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape('credentials=/c,nofail,_netdev,noauto,x-yuruna-share-moved -> credentials=/c,nofail,_netdev'))
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly "$script:OldShare /mnt/yuruna-pool cifs credentials=/c,nofail,_netdev,ip=192.0.2.25 0 0`n"
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '/mnt/yuruna-pool'
        (Get-Content -Raw -LiteralPath $r.BringUpRuns).Trim() | Should -BeExactly 'mounted'
    }
    It 'keeps an operator noauto when the configuration names the entry again' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $own = "$script:OldShare /mnt/yuruna-pool cifs credentials=/c,noauto,ip=198.51.100.4 0 0`n"
        $null = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:NewShare) -Mount '/mnt/yuruna-pool' -Existing $script:Current -Fstab $own
        Get-Content -Raw -LiteralPath (Join-Path $root 'fstab') | Should -BeExactly "$script:OldShare /mnt/yuruna-pool cifs credentials=/c,noauto,ip=198.51.100.4,noauto,x-yuruna-share-moved 0 0`n"
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $script:OldShare) -Mount '/mnt/yuruna-pool' -Existing $script:Current
        $r.Code | Should -Be 0 -Because $r.Output
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly $own
    }
    It 'treats a share that differs only in <Case> as unchanged' -ForEach @(
        @{ Case = 'a trailing slash'; Path = '//ypool-nas/work/lab-a/yuruna.pool/' }
        @{ Case = 'case'; Path = '//YPOOL-NAS/Work/Lab-A/yuruna.pool' }
    ) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $root
        $r = Invoke-NasCredentialHelper -Root $root -Json (Get-ShareJson $Path) -Mount '/mnt/yuruna-pool' -Mounted `
            -Existing "username=ypool`npassword=old`n" -Fstab $script:OldEntry
        $r.Code | Should -Be 0 -Because $r.Output
        (Get-Content -Raw -LiteralPath $r.MountArgs).Trim() | Should -BeExactly '-o remount /mnt/yuruna-pool'
        Test-Path -LiteralPath $r.UmountArgs | Should -BeFalse
        Get-Content -Raw -LiteralPath $r.Fstab | Should -BeExactly $script:OldEntry
    }
}

Describe 'service seeds carry no NAS password' {
    It '<Seed> fetches the credential at first boot instead of rendering it' -ForEach @(
        @{ Seed = 'stash-service'; Name = 'stash'; Cred = '/etc/yuruna/ystash-nas.cifs.cred' }
        @{ Seed = 'pool-control-service'; Name = 'pool'; Cred = '/etc/yuruna/pool-nas.cifs.cred' }
        @{ Seed = 'download-agent-service'; Name = 'pool'; Cred = '/etc/yuruna/pool-nas.cifs.cred' }
    ) {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "framework/host/vmconfig/$Seed.base.user-data")
        $text | Should -Not -Match 'NAS_PASSWORD_PLACEHOLDER'
        $text | Should -Match ([regex]::Escape("/usr/local/bin/yuruna-nas-credential.sh $Name $Cred"))
        foreach ($placeholder in 'YURUNA_NAS_CREDENTIAL_BASE64_PLACEHOLDER', 'YURUNA_CONFIG_SERVICE_CLIENT_KEY_BASE64_PLACEHOLDER', 'YURUNA_CONFIG_SERVICE_CA_CERT_BASE64_PLACEHOLDER') {
            $text | Should -Match $placeholder
        }
    }
    It 'no service builder passes a NAS password to the renderer: <Builder>' -ForEach @(
        foreach ($h in 'ubuntu.kvm', 'windows.hyper-v', 'macos.utm') { foreach ($s in 'stash', 'pool-control', 'download-agent') { @{ Builder = "framework/host/$h/guest.$s-service/New-GuestVM.ps1" } } }
    ) {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot $Builder)
        $text | Should -Not -Match 'NAS_PASSWORD_PLACEHOLDER'
        $text | Should -Match 'Get-YurunaConfigServiceSeedMaterial'
    }
    It 'the renderer embeds the helper byte for byte' {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
        $b64 = Get-YurunaGuestScriptBase64 -RepoRoot $script:RepoRoot
        [Convert]::FromBase64String($b64.NasCredential) | Should -Be ([IO.File]::ReadAllBytes($script:Helper))
    }
}

Describe 'service guests can reach the config service' {
    It 'serves the host-resolved remote NAS address over the authenticated configuration channel' {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.PoolStorage.psm1') -Force -DisableNameChecking
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot 'operate/service/Start-ConfigurationService.ps1')
        $definition = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Resolve-YurunaNasPayload' }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
        $configPath = Join-Path $TestDrive 'nas-config.yml'
        Set-Content -LiteralPath $configPath -Value 'fixture'
        function Get-EffectiveUser { @{vaultKey='fixture-key'} }
        function Test-VaultEntry { $true }
        function Get-Password { 'fixture-secret' }
        Mock Get-YurunaConfigContent { @{} }
        Mock Get-YurunaPoolStorageConfig { @{NetworkPath='//nas/work/pool';NetworkUser='fixture';LocalPath='/mnt/pool'} }
        Mock Get-PoolStorageServerName { '192.0.2.25' }
        $payload = Resolve-YurunaNasPayload -Name pool -ConfigPath $configPath
        $payload.networkIp | Should -BeExactly '192.0.2.25'
        $payload.networkPath | Should -BeExactly '//nas/work/pool'
        $payload.password | Should -BeExactly 'fixture-secret'
    }
    It 'serves a credential whose vault key was mapped after the service started' {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.PoolStorage.psm1') -Force -DisableNameChecking
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot 'operate/service/Start-ConfigurationService.ps1')
        $definition = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Resolve-YurunaNasPayload' }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
        $configPath = Join-Path $TestDrive 'nas-config-mapped.yml'
        Set-Content -LiteralPath $configPath -Value 'fixture'
        # The process cached users.yml before the account was mapped to the
        # key its password is stored under; the file on disk has the mapping.
        $script:CachedVaultKey = ''
        function Reset-UsersConfigCache { [CmdletBinding(SupportsShouldProcess)] param() if ($PSCmdlet.ShouldProcess('users.yml cache', 'Reset')) { $script:CachedVaultKey = 'smb.fixture' } }
        function Get-EffectiveUser { param([string]$LogicalUser) $null = $LogicalUser; @{ vaultKey = $script:CachedVaultKey } }
        function Test-VaultEntry { param([string]$VaultKey) $VaultKey -ceq 'smb.fixture' }
        function Get-Password { param([string]$Username) if ($script:CachedVaultKey -ceq 'smb.fixture') { 'fixture-secret' } else { "generated for $Username" } }
        Mock Get-YurunaConfigContent { @{} }
        Mock Get-YurunaPoolStorageConfig { @{NetworkPath='//nas/work/pool';NetworkUser='fixture';LocalPath='/mnt/pool'} }
        Mock Get-PoolStorageServerName { '192.0.2.25' }
        $payload = Resolve-YurunaNasPayload -Name pool -ConfigPath $configPath
        $payload | Should -Not -BeNullOrEmpty -Because 'a guest asking for the pool credential is answered from the mapping on disk'
        $payload.password | Should -BeExactly 'fixture-secret'
    }
    It 'opens the config port through the shared host firewall helper, without a prompt, on Linux' -Skip:(-not $IsLinux) {
        $ast = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $script:RepoRoot 'operate/service/Start-ConfigurationService.ps1'), [ref]$null, [ref]$null)
        $block = $ast.Find({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
                $n.Clauses[0].Item1.Extent.Text -eq '$IsLinux' }, $true)
        $block | Should -Not -BeNullOrEmpty
        # $PSScriptRoot is empty in a created script block; the block runs as the script would.
        $serviceDir = (Join-Path $script:RepoRoot 'operate/service').Replace("'", "''")
        $text = $block.Extent.Text.Replace('$PSScriptRoot', "'$serviceDir'")
        $Port = 8443
        $null = $Port # Read by the extracted production block.
        # The launcher imports the message catalog above the block, for the
        # warning a rule it cannot confirm raises.
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostServiceFirewall.psm1') -Force
        Mock Set-YurunaStatusFirewallRule { [pscustomobject]@{ Message = 'fixture' } }
        . ([scriptblock]::Create($text))
        Should -Invoke Set-YurunaStatusFirewallRule -Times 1 -Exactly -ParameterFilter { $Port -eq 8443 -and $NonInteractive }
    }
}
