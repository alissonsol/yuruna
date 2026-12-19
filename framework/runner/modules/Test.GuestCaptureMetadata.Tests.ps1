<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42fceff5-e96e-4072-9219-6ca416d6489c
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test diagnostic pester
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
    Exercises live worker enumeration, clock evidence, and guest materialization identity.
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -DisableNameChecking
    $script:repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:wrapper = Get-Content (Join-Path $script:repo 'framework/automation/fetch-and-execute.sh') -Raw
    $script:snapshot = Join-Path $script:repo 'framework/automation/guest-performance-snapshot.sh'
    $script:snapshotText = Get-Content $script:snapshot -Raw
    $script:clockModule = Import-Module (Join-Path $PSScriptRoot 'Test.Diagnostic.psm1') -Force -PassThru
    $begin = $script:wrapper.IndexOf('fae_recorder_redact()')
    $end = $script:wrapper.IndexOf("fae_recorder_folder=''")
    $script:recorderFunctions = $script:wrapper.Substring($begin, $end-$begin)
    $script:metadataFunctions = foreach ($text in @($script:wrapper,$script:snapshotText)) {
        $begin = $text.IndexOf('# --- REGION: guest_evidence_clock')
        $end = if ($text -eq $script:wrapper) { $text.IndexOf('# shellcheck disable=SC2317 # Invoked in the exported collector child shell.', $begin) }
            else { $text.IndexOf('# --- REGION: Clock correlation', $begin) }
        $text.Substring($begin,$end-$begin)
    }
    function Invoke-GuestMetadataFixture {
        param([string]$Functions,[string]$Fixture,[string]$FixtureHome)
        $path = Join-Path $TestDrive ('metadata-'+[guid]::NewGuid().ToString('N')+'.sh')
        $preamble = "export HOME='$FixtureHome'`nunset SUDO_USER`n"
        [IO.File]::WriteAllText($path,$preamble+$Functions+"`n"+$Fixture)
        $output = (& bash $path 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0 -Because $output
        return $output
    }
    function Get-GuestFixtureHome {
        $fixtureHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory((Join-Path $fixtureHome 'yuruna/data/work/project/tools'))
        return $fixtureHome
    }
}

Describe 'Guest archive and clone provenance' {
    It 'reports independent archive revisions and exact helper digests without source text' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $framework = 'a'*40
        $project = 'b'*40
        [IO.File]::WriteAllText((Join-Path $fixtureHome 'yuruna/.yuruna-revision'),"$framework`n")
        [IO.File]::WriteAllText((Join-Path $fixtureHome 'yuruna/data/work/project/.yuruna-revision'),"$project`n")
        $helper = Join-Path $fixtureHome 'yuruna/data/work/project/tools/example-workload.sh'
        [IO.File]::WriteAllText($helper,"# helper`nprintf 'private-source-content'`n")
        $digest = (Get-FileHash $helper -Algorithm SHA256).Hash.ToLowerInvariant()
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match "guestProvenance.framework.revision=$framework"
            $output | Should -Match "guestProvenance.project.revision=$project"
            $output | Should -Match 'guestProvenance.project.revisionSource=archive'
            $output | Should -Match "guestProvenance.project.tools/example-workload.sh.sha256=$digest"
            $output | Should -Not -Match 'private-source-content'
        }
    }

    It 'hashes each installed helper at the path the seed installs it' -Skip:(-not $IsLinux) {
        $seed = Get-Content (Join-Path $script:repo 'framework/host/vmconfig/ubuntu.server.base.user-data') -Raw
        $installed = @([regex]::Matches($seed, '> /target(/usr/local/[^\s]+)') | ForEach-Object { $_.Groups[1].Value })
        $expected = [ordered]@{
            'fetch-and-execute.sh'    = '/usr/local/lib/yuruna/fetch-and-execute.sh'
            'yuruna-retry.sh'         = '/usr/local/lib/yuruna/yuruna-retry.sh'
            'yuruna-fetch-context.sh' = '/usr/local/bin/yfe'
        }
        foreach ($path in $expected.Values) { $installed | Should -Contain $path -Because 'the seed installs every hashed helper' }
        $fixture = "guest_evidence_hash() { printf 'HASH %s %s\n' `"`$1`" `"`$2`"; }`nguest_evidence_provenance"
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture $fixture -FixtureHome (Get-GuestFixtureHome)
            foreach ($name in $expected.Keys) {
                $output | Should -Match ('(?m)^HASH installed\.{0} {1}$' -f [regex]::Escape($name), [regex]::Escape($expected[$name]))
            }
        }
    }

    It 'records clone HEAD without mistaking a parent checkout for a project checkout' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $frameworkRoot = Join-Path $fixtureHome 'yuruna'
        $null = New-YurunaTestGitRepository -Path $frameworkRoot -CommitMessage 'fixture'
        $LASTEXITCODE | Should -Be 0
        $revision = (& git -C $frameworkRoot rev-parse HEAD).Trim()
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match "guestProvenance.framework.revision=$revision"
            $output | Should -Match 'guestProvenance.framework.revisionSource=git'
            $output | Should -Match 'guestProvenance.project.revision=unavailable'
            $output | Should -Not -Match "guestProvenance.project.revision=$revision"
        }
        $projectRoot = Join-Path $frameworkRoot 'data/work/project'
        $null = New-YurunaTestGitRepository -Path $projectRoot -CommitMessage 'project-fixture'
        $projectRevision = (& git -C $projectRoot rev-parse HEAD).Trim()
        foreach ($functions in $script:metadataFunctions) {
            (Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome) | Should -Match "guestProvenance.project.revision=$projectRevision"
        }
    }

    It 'prefers owned Git HEAD over a stale archive marker and supports an owned worktree' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $frameworkRoot = Join-Path $fixtureHome 'yuruna'
        $null = New-YurunaTestGitRepository -Path $frameworkRoot -CommitMessage 'fixture'
        $revision = (& git -C $frameworkRoot rev-parse HEAD).Trim()
        [IO.File]::WriteAllText((Join-Path $frameworkRoot '.yuruna-revision'),('c'*40))
        $projectRoot = Join-Path $frameworkRoot 'data/work/project'
        Remove-Item $projectRoot -Recurse -Force
        & git -C $frameworkRoot -c core.hooksPath=/dev/null worktree add --quiet --detach $projectRoot HEAD
        $LASTEXITCODE | Should -Be 0
        (Get-Item (Join-Path $projectRoot '.git') -Force).PSIsContainer | Should -BeFalse
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match "guestProvenance.framework.revision=$revision"
            $output | Should -Match 'guestProvenance.framework.revisionSource=git'
            $output | Should -Match "guestProvenance.project.revision=$revision"
            $output | Should -Match 'guestProvenance.project.revisionSource=git'
            $output | Should -Not -Match ('guestProvenance.framework.revision='+('c'*40))
        }
    }

    It 'rejects malformed revision text and symlinked metadata or helpers' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $revision = Join-Path $fixtureHome 'yuruna/data/work/project/.yuruna-revision'
        [IO.File]::WriteAllText($revision,'password=private-invalid-revision')
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match 'guestProvenance.project.revisionSource=invalid-archive'
            $output | Should -Not -Match 'private-invalid-revision'
        }
        [IO.File]::WriteAllText($revision,('d'*40)+("`n"*216)+'private-trailing-revision-content')
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match 'guestProvenance.project.revisionSource=invalid-archive'
            $output | Should -Match 'guestProvenance.project.revision=unavailable'
            $output | Should -Not -Match ('guestProvenance.project.revision='+('d'*40))
            $output | Should -Not -Match 'private-trailing-revision-content'
        }
        Remove-Item $revision -Force
        $privateFile = Join-Path $fixtureHome 'private.txt'
        [IO.File]::WriteAllText($privateFile,'private-file-content')
        & ln -s $privateFile $revision
        & ln -s $privateFile (Join-Path $fixtureHome 'yuruna/data/work/project/tools/example-workload.sh')
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match 'guestProvenance.project.revisionSource=unsafe-path'
            $output | Should -Match 'guestProvenance.project.tools/example-workload.sh.sha256=unsafe-path'
            $output | Should -Not -Match 'private-file-content'
        }
    }

    It 'does not hash helpers reached through a symbolic-link directory' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $outside = Join-Path $fixtureHome 'outside'
        [void][IO.Directory]::CreateDirectory($outside)
        [IO.File]::WriteAllText((Join-Path $outside 'example-workload.sh'),'private-outside-content')
        Remove-Item (Join-Path $fixtureHome 'yuruna/data/work/project/tools')
        & ln -s $outside (Join-Path $fixtureHome 'yuruna/data/work/project/tools')
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match 'guestProvenance.project.tools/example-workload.sh.sha256=unsafe-path'
            $output | Should -Not -Match 'private-outside-content'
        }
    }

    It 'records the installed pwsh release from its dependency manifest, without starting pwsh: <Version>' -Skip:(-not $IsLinux) -TestCases @(
        @{ Version = '7.7.0' }
        @{ Version = '7.7.0-preview.5' }
    ) {
        param($Version)
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $install = Join-Path $root 'opt/powershell'
        $bin = Join-Path $root 'bin'
        $null = New-Item -ItemType Directory -Path $install, $bin
        # A stand-in pwsh that leaves a mark if anything runs it, reached
        # through a link the way the installers place it on PATH.
        $started = Join-Path $root 'pwsh-started'
        [IO.File]::WriteAllText((Join-Path $install 'pwsh'), "#!/bin/sh`ntouch '$started'`n")
        & chmod +x (Join-Path $install 'pwsh')
        $deps = '{"targets":{".NETCoreApp,Version=v10.0/linux-x64":{"pwsh/7.7.0.500":{"dependencies":{"Microsoft.PowerShell.SDK":"__V__"}},"Microsoft.PowerShell.SDK/__V__":{}}}}'
        [IO.File]::WriteAllText((Join-Path $install 'pwsh.deps.json'), $deps.Replace('__V__', $Version))
        & ln -s (Join-Path $install 'pwsh') (Join-Path $bin 'pwsh')
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture "PATH='$bin':`$PATH; guest_evidence_provenance" -FixtureHome (Get-GuestFixtureHome)
            $output | Should -Match ('(?m)^guestProvenance\.installed\.pwsh\.version=' + [regex]::Escape($Version) + '$')
        }
        Test-Path -LiteralPath $started | Should -BeFalse -Because 'the release is read from the installed tree, never by running pwsh'
    }

    It 'records unknown when the pwsh it resolves has no readable dependency manifest' -Skip:(-not $IsLinux) {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $bin
        [IO.File]::WriteAllText((Join-Path $bin 'pwsh'), "#!/bin/sh`nexit 0`n")
        & chmod +x (Join-Path $bin 'pwsh')
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture "PATH='$bin':`$PATH; guest_evidence_provenance" -FixtureHome (Get-GuestFixtureHome)
            $output | Should -Match '(?m)^guestProvenance\.installed\.pwsh\.version=unknown$'
        }
    }

    It 'bounds source hashing and rejects payload traversal outside the materialization' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        [IO.File]::WriteAllText((Join-Path $fixtureHome 'yuruna/data/work/project/tools/example-workload.sh'),('x'*4194305))
        foreach ($functions in $script:metadataFunctions) {
            $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture 'FILE_PATH=../private; guest_evidence_provenance' -FixtureHome $fixtureHome
            $output | Should -Match 'guestProvenance.project.tools/example-workload.sh.sha256=size-unavailable-or-over-4194304'
            $output | Should -Not -Match 'guestProvenance.localPayload.sha256='
        }
    }
}

Describe 'Fetched and executed payload provenance' {
    It 'records exact downloaded and effective shell digests before successful payload execution' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $payload = Join-Path $TestDrive 'payload.sh'
        [IO.File]::WriteAllText($payload,"printf 'ordinary-output\\n'`n`n")
        $downloaded = (Get-FileHash $payload -Algorithm SHA256).Hash.ToLowerInvariant()
        $effective = Join-Path $TestDrive 'effective-payload.sh'
        [IO.File]::WriteAllText($effective,(Get-Content $payload -Raw).TrimEnd("`n"))
        $executed = (Get-FileHash $effective -Algorithm SHA256).Hash.ToLowerInvariant()
        $downloaded | Should -Not -Be $executed
        $log = Join-Path $TestDrive 'payload-execution.log'
        $copy = Join-Path $TestDrive 'fetch-and-execute-copy.sh'
        [IO.File]::WriteAllText($copy,$script:wrapper.Replace("fae_log='/tmp/yuruna-last-fetch-and-execute.log'","fae_log='$log'"))
        $driver = Join-Path $TestDrive 'payload-driver.sh'
        $fixture = @'
export HOME='__HOME__'
unset SUDO_USER
export EXEC_BASE_URL=http://fixture/ E_SHA=__HASH__ EXEC_PROFILE=0 EXEC_RECORDER=0 E_SI=payload-provenance
wget() {
    local output='' argument
    for argument in "$@"; do
        case "$argument" in -qO) ;; /tmp/yuruna-fae-payload.*) output=$argument;; *framework/automation/yuruna-retry.sh*) return 4;; esac
    done
    [ -n "$output" ] || return 4
    cp '__PAYLOAD__' "$output"
}
clear() { :; }
export -f wget clear
bash '__WRAPPER__' guest/test.sh
'@
        [IO.File]::WriteAllText($driver,$fixture.Replace('__HOME__',$fixtureHome).Replace('__HASH__',$downloaded).Replace('__PAYLOAD__',$payload).Replace('__WRAPPER__',$copy))
        $output = (& bash $driver 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0 -Because $output
        $output | Should -Match 'ordinary-output'
        $header = Get-Content $log -Raw
        $header | Should -Match "fetchedPayloadSha256=$downloaded"
        $header | Should -Match "executedPayloadSha256=$executed"
        $header.IndexOf('fetchedPayloadSha256=') | Should -BeLessThan $header.IndexOf('ordinary-output') -Because 'The provenance header must precede payload output.'
    }
}

Describe 'Clock and memory sample capture' {
    It 'retains parseable CPU and interrupt evidence when <Blocker> cannot complete' -Skip:(-not $IsLinux) -ForEach @(
        @{ Blocker = 'sudo' }
        @{ Blocker = 'python' }
    ) {
        $probe = Join-Path $TestDrive "clock-before-$Blocker.sh"
        $stub = @'
export E_CLOCK_ONLY=1
id() { printf '1002\n'; }
sudo() { __SUDO__; }
python3() { sleep 20; }
'@.Replace('__SUDO__', $(if ($Blocker -eq 'sudo') { 'sleep 20' } else { 'return 1' }))
        $source = $script:snapshotText.Replace('export LC_ALL=C', "export LC_ALL=C`n$stub")
        foreach ($name in 'interrupts','softirqs') {
            $path = Join-Path $TestDrive "$Blocker-$name"
            $content = if ($name -eq 'interrupts') { "10: 100 200 arch_timer`n" } else { "TIMER: 10 20`n" }
            [IO.File]::WriteAllText($path,$content)
            $source = $source.Replace("/proc/$name",$path)
        }
        [IO.File]::WriteAllText($probe,$source)
        $output = (& timeout --signal=TERM --kill-after=1 2 bash $probe 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 124
        $output | Should -Match '(?m)^cpu0\s+\d+'
        $output | Should -Match '(?m)^10: 100 200 arch_timer$'
        $output | Should -Match '(?m)^TIMER: 10 20$'
        $output | Should -Match 'guestClockSampleStartedUtc=\d{4}-\d{2}-\d{2}T'
        $output | Should -Not -Match 'snapshotCompleteUtc='
        $samples = & $script:clockModule { param($text) ConvertFrom-GuestClockEvidence -Text $text } $output
        $samples.Count | Should -Be 1
        $samples[0].valid | Should -BeTrue -Because ($samples[0].problems -join ', ')
    }

    It 'reads a bounded readable prefix without privilege and retains fallback after a read error' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        [IO.File]::WriteAllText((Join-Path $fixtureHome 'readable.txt'),'123456789')
        $functions = $script:snapshotText.Substring(0,$script:snapshotText.IndexOf('# --- REGION: guest_evidence_clock'))
        $fixture = @'
snapshot_priv=(sudo -n)
snapshot_priv_initialized=1
sudo() { printf 'privilege-fallback\n'; shift; "$@"; }
snapshot_read "$HOME/readable.txt" 4
'@
        $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture $fixture -FixtureHome $fixtureHome
        $output | Should -Match '(?m)^1234$'
        $output | Should -Not -Match '12345|privilege-fallback'
        $output = Invoke-GuestMetadataFixture -Functions $functions -Fixture ("head() { return 1; }`n"+$fixture) -FixtureHome $fixtureHome
        $output | Should -Match '(?m)^privilege-fallback$'
        $output | Should -Match '(?m)^1234$'
        $output | Should -Not -Match '12345'
    }

    It 'keeps both clock samples when optional boot metadata cannot complete' -Skip:(-not $IsLinux) {
        $probe = Join-Path $TestDrive 'clock-before-metadata.sh'
        $source = $script:snapshotText.Replace('# --- REGION: Clock correlation', @'
guest_evidence_boot_metadata() { printf 'metadata unavailable\n'; exit 124; }
export E_CLOCK_ONLY=1
# --- REGION: Clock correlation
'@)
        [IO.File]::WriteAllText($probe,$source)
        $output = (& bash $probe 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 124
        @([regex]::Matches($output,'(?m)^guestEvidenceSchema=2$')).Count | Should -Be 2
        $output | Should -Match '(?m)^cpu0\s+\d+'
        $output | Should -Not -Match 'snapshotCompleteUtc='
    }

    It 'retains timestamped interrupt counters before a later read interrupts each sample' -Skip:(-not $IsLinux) {
        foreach ($mode in 'recorder','snapshot') {
            $probe = Join-Path $TestDrive "early-interrupts-$mode.sh"
            $readName = if ($mode -eq 'recorder') { 'fae_recorder_read' } else { 'snapshot_read' }
            $stub = @'
__READ__() {
    if [ "$1" = /proc/meminfo ]; then exit 124; fi
    printf '\n--- %s ---\n' "$1"
    case "$1" in /proc/interrupts) printf '10: 100 200 arch_timer\n';; /proc/softirqs) printf 'TIMER: 10 20\n';; esac
}
'@.Replace('__READ__',$readName)
            $source = if ($mode -eq 'recorder') { $script:recorderFunctions+"`n"+$stub+"`nfae_recorder_collect" }
                else { $script:snapshotText.Replace('# --- REGION: Clock correlation',$stub+"`n# --- REGION: Clock correlation") }
            [IO.File]::WriteAllText($probe,$source)
            foreach ($sample in 1..2) {
                $output = (& bash $probe 2>&1) -join "`n"
                $LASTEXITCODE | Should -Be 124
                $output | Should -Match 'guestClockUtc=\d{4}-\d{2}-\d{2}T'
                $output | Should -Match '(?m)^10: 100 200 arch_timer$' -Because "$mode sample $sample must retain IRQ data before slower reads"
                $output | Should -Match '(?m)^TIMER: 10 20$'
            }
        }
    }

    It 'captures two independent CPU-accounting samples within the restart observation budget' -Skip:(-not $IsLinux) {
        $oldMode = Save-YurunaTestEnvironment -Name 'E_CLOCK_ONLY'
        try {
            $env:E_CLOCK_ONLY = '1'
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $output = (& bash $script:snapshot 2>&1) -join "`n"
            $LASTEXITCODE | Should -Be 0
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 3
            $samples = @([regex]::Split($output,'--- YURUNA CLOCK SAMPLE ---') | Select-Object -Skip 1)
            $samples.Count | Should -Be 2
            foreach ($sample in $samples) {
                $sample | Should -Match 'guestEvidenceSchema=2'
                $sample | Should -Match 'guestClockUtc=\d{4}-\d{2}-\d{2}T'
                $sample | Should -Match 'guestClockEpochSeconds=\d+\.\d+'
                $sample | Should -Match 'guestClockUptimeSeconds=\d+\.\d+'
                $sample | Should -Match 'guestClockUptimeClock=boottime'
                $sample | Should -Match 'guestClockTicksPerSecond=\d+'
                $sample | Should -Match 'guestBootId=[0-9a-f-]{36}'
                $sample | Should -Match 'guestOnlineCpus=[0-9,-]+'
                $sample | Should -Match '(?m)^cpu0\s+\d+\s+'
                $sample | Should -Not -Match 'per-thread CPU/state|kernel journal|guestProvenance'
            }
            $before = [double]([regex]::Match($samples[0],'guestClockUptimeSeconds=([0-9.]+)').Groups[1].Value)
            $after = [double]([regex]::Match($samples[1],'guestClockUptimeSeconds=([0-9.]+)').Groups[1].Value)
            ($after-$before) | Should -BeGreaterThan 0.8
            $output | Should -Match 'guestKernel=Linux'
            $output | Should -Match 'current_clocksource'
            $output | Should -Match 'topology/core_id'
            $output | Should -Match 'snapshotCompleteUtc='
        } finally { Restore-YurunaTestEnvironment -Saved $oldMode }
    }

    It 'keeps sampling unprivileged and says so when sudo hangs' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $fixture = @'
bin="$HOME/bin"; mkdir -p "$bin"
cat > "$bin/sudo" <<'STUB'
#!/bin/bash
printf 'ran %s\n' "$*" >> "$HOME/sudo.calls"
exec sleep 30
STUB
cat > "$bin/journalctl" <<'STUB'
#!/bin/bash
printf 'journal read directly\n'
STUB
chmod +x "$bin/sudo" "$bin/journalctl"
export PATH="$bin:$PATH"
id() { if [ "$1" = -u ]; then printf '1000\n'; else command id "$@"; fi; }
ps() {
    case "$*" in
        *etimes*) printf '7 300 S unix_wait_for_peer sudo\n8 299 S unix_wait_for_peer sshd-session\n9 12 S wait_woken systemd-journal\n10 400 S ep_poll unrelated\n' ;;
    esac
}
ss() { printf 'u_dgr ESTAB 103 0 /run/systemd/journal/dev-log 4237 * 0\n'; }
# Ends this fixture if the collector waits out the hung stub, so the failure is a
# failed assertion rather than a suite that never returns.
( sleep 40; kill -9 "$$" ) > /dev/null 2>&1 &
SECONDS=0
fae_recorder_collect
printf 'collectSeconds=%s\n' "$SECONDS"
printf 'SEPARATOR\n'
fae_kernel_collect
'@
        $output = Invoke-GuestMetadataFixture -Functions $script:recorderFunctions -Fixture $fixture -FixtureHome $fixtureHome
        $collect, $kernel = $output -split 'SEPARATOR'
        $collect | Should -Match '\AsampleUtc=' -Because 'a sample that stalls later must still identify itself'
        $collect | Should -Match '(?m)^recorderPrivilege=sudo-unresponsive$'
        $collect | Should -Match '(?m)^MemTotal:' -Because 'unprivileged reads still run after the probe times out'
        $collect | Should -Match '(?m)^sampleCompleteUtc='
        [int]([regex]::Match($collect, 'collectSeconds=(\d+)').Groups[1].Value) | Should -BeLessThan 20 -Because 'the probe is bounded, so the hang does not consume the sample'
        $collect | Should -Not -Match 'Killed' -Because 'the probe''s own death is not evidence and must not enter the sample'
        (Get-Content -LiteralPath (Join-Path $fixtureHome 'sudo.calls') | Sort-Object -Unique) | Should -BeExactly 'ran -n true' -Because 'a hung probe drops privilege for the rest of the sample'
        $collect | Should -Match '(?m)^7 300 S unix_wait_for_peer sudo$'
        $collect | Should -Match '(?m)^9 12 S wait_woken systemd-journal$'
        $collect | Should -Not -Match 'unrelated'
        $collect | Should -Match 'dev-log' -Because 'the queue on the socket proves the clients wait on journald'
        $kernel | Should -Match '(?m)^recorderPrivilege=sudo-unresponsive$'
        $kernel | Should -Match 'journal read directly'
    }

    It 'uses sudo for the sample when the probe answers' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $fixture = @'
bin="$HOME/bin"; mkdir -p "$bin"
cat > "$bin/sudo" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/sudo.calls"
shift; exec "$@"
STUB
chmod +x "$bin/sudo"
export PATH="$bin:$PATH"
id() { if [ "$1" = -u ]; then printf '1000\n'; else command id "$@"; fi; }
journalctl() { :; }
fae_recorder_collect
'@
        $output = Invoke-GuestMetadataFixture -Functions $script:recorderFunctions -Fixture $fixture -FixtureHome $fixtureHome
        $output | Should -Not -Match 'recorderPrivilege='
        (Get-Content -LiteralPath (Join-Path $fixtureHome 'sudo.calls') -Raw) | Should -Match '(?m)^-n ps -eo pid=,etimes=,stat=,wchan:24=,comm=$'
    }

    It 'captures raw memory pressure and cgroup counters before stacks can exhaust a sample' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $output = Invoke-GuestMetadataFixture -Functions $script:recorderFunctions -Fixture 'fae_recorder_collect' -FixtureHome $fixtureHome
        $output | Should -Match '/proc/meminfo'
        $output | Should -Match '/proc/vmstat'
        $output | Should -Match 'guestClockTicksPerSecond='
        $output | Should -Match 'MemTotal:'
        $output | Should -Match 'pgfault '
        if (Test-Path '/sys/fs/cgroup/memory.events') { $output | Should -Match '/sys/fs/cgroup/memory.events' }
        $output | Should -Match 'sampleCompleteUtc='
    }

    It 'retains bounded passive TCP state and retransmit counters in the recorder' -Skip:(-not $IsLinux) {
        $fixtureHome = Get-GuestFixtureHome
        $net = Join-Path $fixtureHome 'proc/net'
        [void][IO.Directory]::CreateDirectory($net)
        $tables = @{
            tcp = '0: 0100007F:C000 2A07A8C0:0C38 02 00000000:00000000 01:00000064 00000003'
            tcp6 = '0: 00000000000000000000000001000000:C001 00000000000000000000000001000000:0C38 02 00000000:00000000 01:00000064 00000002'
            sockstat = 'TCP: inuse 2 orphan 0 tw 0 alloc 3 mem 1'
            snmp = "Tcp: ActiveOpens AttemptFails RetransSegs`nTcp: 14 2 7"
        }
        foreach ($name in $tables.Keys) {
            [IO.File]::WriteAllText((Join-Path $net $name),$tables[$name]+"`n"+('x'*8192)+"`nNETWORK-OVER-CAP`n")
        }
        $fixture = @'
id() { printf '0\n'; }
head() {
    case "${!#}" in
        /proc/net/tcp|/proc/net/tcp6|/proc/net/sockstat|/proc/net/snmp)
            command head -c "$2" -- "$HOME${!#}";;
        *) command head "$@";;
    esac
}
ps() { :; }
journalctl() { :; }
fae_recorder_collect
'@
        $output = Invoke-GuestMetadataFixture -Functions $script:recorderFunctions -Fixture $fixture -FixtureHome $fixtureHome
        foreach ($name in $tables.Keys) {
            $output | Should -Match ([regex]::Escape("--- /proc/net/$name ---"))
            $output | Should -Match ([regex]::Escape($tables[$name]))
        }
        $output | Should -Not -Match 'NETWORK-OVER-CAP'
        $output | Should -Match 'sampleCompleteUtc='
    }
}

Describe 'Live Linux worker-thread enumeration' {
    It 'retains every worker TID of a real five-thread process in recorder and snapshot inventories' -Skip:(-not $IsLinux) {
        if (-not (Get-Command python3 -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because 'Python 3 is required for the owned-thread fixture'; return }
        $functions = Join-Path $TestDrive 'recorder-functions.sh'
        [IO.File]::WriteAllText($functions,$script:recorderFunctions)
        $probe = Join-Path $TestDrive 'live-workers.py'
        [IO.File]::WriteAllText($probe,@'
import os, re, subprocess, sys, threading, time
stop = threading.Event()
tids = []
def worker():
    tids.append(threading.get_native_id())
    while not stop.wait(.01): pass
threads = [threading.Thread(target=worker, daemon=True) for _ in range(4)]
for thread in threads: thread.start()
while len(tids) < 4: time.sleep(.01)
owner = os.getpid()
env = dict(os.environ, DIAG_THREAD_PID=str(owner))
# Filtering preserves real procps flags and behavior while excluding unrelated
# host processes from the inventory's 64-row retention bound.
prefix = '''ps() { command ps "$@" | awk -v owner="$DIAG_THREAD_PID" '$1==owner'; }; export -f ps; '''
try:
    for target in ('recorder', 'snapshot'):
        command = prefix + ('source "$1"; fae_recorder_collect' if target == 'recorder' else 'bash "$1"')
        path = sys.argv[1] if target == 'recorder' else sys.argv[2]
        result = subprocess.run(['bash', '-c', command, 'fixture', path], env=env, text=True, capture_output=True, timeout=15)
        if result.returncode: raise AssertionError((target, result.returncode, result.stderr))
        found = set(int(x) for x in re.findall(r'^\s*%d\s+(\d+)\s+\d+\s+\d+(?:\.\d+)?\s+\S+\s+.+$' % owner, result.stdout, re.M))
        expected = {owner, *tids}
        if not expected <= found: raise AssertionError((target, expected, found, result.stdout))
        print('%s: %s real TIDs retained' % (target, len(expected)))
finally:
    stop.set()
    for thread in threads: thread.join(1)
'@)
        $output = (& python3 $probe $functions $script:snapshot 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0 -Because $output
        $output | Should -Match 'recorder: 5 real TIDs retained'
        $output | Should -Match 'snapshot: 5 real TIDs retained'
    }
}
