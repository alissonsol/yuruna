<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a44cb3-b163-4c40-bb54-44dd8119924a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pool administrator pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES powershell-yaml
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Pester coverage for the no-network pieces of Test.PoolAdmin.psm1: schema
    validation of in-memory docs (against the real framework/runner/schemas/*.yml), the
    default-empty pools doc, and pool lookup by id. The git clone/commit/push are
    integration-verified against a real bare repo.
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.PoolSync.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $here 'Test.PoolAdmin.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue
try { Import-Module powershell-yaml -Force -ErrorAction Stop } catch { Write-Warning 'powershell-yaml unavailable.' }

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function New-TempDir {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: throwaway temp dir the It block deletes in its finally.')]
    [CmdletBinding()] [OutputType([string])] param()
    return New-YurunaTestTempDir -Prefix 'yrn-pooladmin'
}

# Fixtures live at file scope, above the first Describe: a Describe body runs during
# the discovery pass and its variables are torn down before any It executes, so a doc
# declared inside the Describe would reach the assertion as $null.
$script:LookupDoc = [ordered]@{ schemaVersion = 1; pools = @(
    [ordered]@{ poolID = 'lab' }, [ordered]@{ poolID = 'prod' }
) }

$script:PoolScriptDir = Join-Path $here '../../../operate/pool'

}

Describe 'Test-YurunaPoolDocValid (schema validation)' {
    It 'accepts a valid pools doc' {
        $doc = [ordered]@{ schemaVersion = 4; pools = @(
            [ordered]@{ poolID = 'lab'; poolGuid = '42a1b2c3-d4e5-4f60-8a1b-2c3d4e5f6071'; members = @('42abcdef0123456789abcdef01234567'); configuredState = 'run' }
        ) }
        $r = Test-YurunaPoolDocValid -Doc $doc -SchemaName 'pools.schema.yml'
        Assert-True $r.Ok "valid doc should pass: $($r.Errors -join '; ')"
    }
    It 'rejects a bad poolID and an unknown configuredState' {
        $bad = [ordered]@{ schemaVersion = 4; pools = @([ordered]@{ poolID = 'NOT VALID'; poolGuid = '42a1b2c3-d4e5-4f60-8a1b-2c3d4e5f6071'; configuredState = 'banana' }) }
        $r = Test-YurunaPoolDocValid -Doc $bad -SchemaName 'pools.schema.yml'
        # Only assert when Test-Json is present (older PS degrades to parse-only Ok).
        if (Get-Command Test-Json -ErrorAction SilentlyContinue) {
            Assert-False $r.Ok 'bad poolID / configuredState must fail'
        }
    }
    It 'rejects a missing required field (schemaVersion)' {
        $bad = [ordered]@{ pools = @() }
        $r = Test-YurunaPoolDocValid -Doc $bad -SchemaName 'pools.schema.yml'
        if (Get-Command Test-Json -ErrorAction SilentlyContinue) {
            Assert-False $r.Ok 'missing schemaVersion must fail'
        }
    }
    It 'names where a violation nested below the first level breaks the schema' {
        if (-not (Get-Command Test-Json -ErrorAction SilentlyContinue)) { return }
        $bad = [ordered]@{ schemaVersion = 4; pools = @([ordered]@{
            poolID = 'lab'; poolGuid = '42a1b2c3-d4e5-4f60-8a1b-2c3d4e5f6071'
            repositories = [ordered]@{ name = 'p'; frameworkUrl = 'https://x/f'; projectUrl = 'https://x/p' }
        }) }
        $r = Test-YurunaPoolDocValid -Doc $bad -SchemaName 'pools.schema.yml'
        Assert-False $r.Ok 'an extra property inside a repositories pair must fail'
        Assert-Match '/pools/0/repositories' ($r.Errors -join '; ') 'the reason names the nested location'
    }
    It 'validates a v4 pool doc with a repositories pair' {
        $good = [ordered]@{ schemaVersion = 4; pools = @([ordered]@{
            poolID = 'lab'; poolGuid = '42a1b2c3-d4e5-4f60-8a1b-2c3d4e5f6071'
            members = @(); repositories = [ordered]@{ frameworkUrl = 'https://x/f'; projectUrl = 'https://x/p' }
        }) }
        $r = Test-YurunaPoolDocValid -Doc $good -SchemaName 'pools.schema.yml'
        Assert-True $r.Ok "valid v4 pool should pass: $($r.Errors -join '; ')"
    }
    It 'rejects a v4 pool doc with a testSet, a half pair, an empty URL or schemaVersion 2' {
        if (-not (Get-Command Test-Json -ErrorAction SilentlyContinue)) { return }
        $guid = '42a1b2c3-d4e5-4f60-8a1b-2c3d4e5f6071'
        $badPools = [ordered]@{
            'testSet'        = [ordered]@{ poolID = 'lab'; poolGuid = $guid; testSet = [ordered]@{ name = 'p'; frameworkUrl = 'https://x/f'; projectUrl = 'https://x/p' } }
            'half pair'      = [ordered]@{ poolID = 'lab'; poolGuid = $guid; repositories = [ordered]@{ frameworkUrl = 'https://x/f' } }
            'empty URL'      = [ordered]@{ poolID = 'lab'; poolGuid = $guid; repositories = [ordered]@{ frameworkUrl = 'https://x/f'; projectUrl = '' } }
            'legacy state'   = [ordered]@{ poolID = 'lab'; poolGuid = $guid; desiredState = 'paused' }
            'dual state'     = [ordered]@{ poolID = 'lab'; poolGuid = $guid; desiredState = 'paused'; configuredState = 'paused' }
            'extra property' = [ordered]@{ poolID = 'lab'; poolGuid = $guid; repositories = [ordered]@{ name = 'p'; frameworkUrl = 'https://x/f'; projectUrl = 'https://x/p' } }
        }
        foreach ($name in @($badPools.Keys)) {
            $bad = [ordered]@{ schemaVersion = 4; pools = @($badPools[$name]) }
            Assert-False (Test-YurunaPoolDocValid -Doc $bad -SchemaName 'pools.schema.yml').Ok "$name must fail"
        }
        foreach ($version in @(2, 3)) {
            Assert-False (Test-YurunaPoolDocValid -Doc ([ordered]@{ schemaVersion = $version; pools = @() }) -SchemaName 'pools.schema.yml').Ok "schemaVersion $version must fail"
        }
    }
}

Describe 'Read-YurunaPoolsDoc (default-empty)' {
    It 'returns a fresh empty doc when pools.yml is absent' {
        $d = New-TempDir
        try {
            $doc = Read-YurunaPoolsDoc -ConfigurationDir $d
            Assert-Equal -Expected 4 -Actual $doc['schemaVersion'] -Because 'default schemaVersion'
            Assert-Equal -Expected 0 -Actual @($doc['pools']).Count -Because 'default empty pools'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'round-trips a written pools.yml' {
        $d = New-TempDir
        try {
            $doc = [ordered]@{ schemaVersion = 1; pools = @([ordered]@{ poolID = 'lab'; members = @(); configuredState = 'run' }) }
            $yaml = ConvertTo-Yaml $doc
            [System.IO.File]::WriteAllText((Join-Path $d 'pools.yml'), $yaml, [System.Text.UTF8Encoding]::new($false))
            $back = Read-YurunaPoolsDoc -ConfigurationDir $d
            Assert-Equal -Expected 'lab' -Actual (Get-YurunaPoolFromDoc -Doc $back -PoolID 'lab').poolID -Because 'lab present after round-trip'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-YurunaPoolFromDoc (lookup by id)' {
    It 'finds an existing pool' { Assert-Equal -Expected 'prod' -Actual (Get-YurunaPoolFromDoc -Doc $script:LookupDoc -PoolID 'prod').poolID -Because 'prod found' }
    It 'returns null for a missing pool' { Assert-Null (Get-YurunaPoolFromDoc -Doc $script:LookupDoc -PoolID 'nope') 'missing -> null' }
}

Describe 'Resolve-YurunaPoolAdminTarget (defaults)' {
    It 'defaults ConfigurationDir under the runtime dir' {
        $t = Resolve-YurunaPoolAdminTarget -ConfigurationGitUrl 'http://p/i.git' -ConfigurationDir ''
        Assert-Equal -Expected 'http://p/i.git' -Actual $t.ConfigurationGitUrl -Because 'url passthrough'
        Assert-True ($t.ConfigurationDir -match 'pool-configuration-admin$') 'default clone dir'
    }
}

Describe 'ConvertTo-YurunaHostID (operator input normalization)' {
    It 'passes a canonical hostID through unchanged' {
        Assert-Equal -Expected '42abcdef0123456789abcdef01234567' `
            -Actual (ConvertTo-YurunaHostID -Value '42abcdef0123456789abcdef01234567') -Because 'canonical is a no-op'
    }
    It 'accepts the dashboard Host ID column rendering (8-4-4-4-12)' {
        Assert-Equal -Expected '425bed3d40a041c2be882ac911279d50' `
            -Actual (ConvertTo-YurunaHostID -Value '425bed3d-40a0-41c2-be88-2ac911279d50') -Because 'dashes stripped'
    }
    It 'tolerates braces, surrounding whitespace, and uppercase hex' {
        Assert-Equal -Expected '42abcdef0123456789abcdef01234567' `
            -Actual (ConvertTo-YurunaHostID -Value "  {42ABCDEF-0123-4567-89AB-CDEF01234567}`t") -Because 'copy-paste noise stripped, lowercased'
    }
    It 'rejects non-hostID input' {
        foreach ($bad in @('', '   ', $null, 'not-a-uuid', '43abcdef0123456789abcdef01234567',
                           '42abcdef0123456789abcdef0123456', '42abcdef0123456789abcdef012345678',
                           '42abcdefg123456789abcdef01234567')) {
            Assert-Null (ConvertTo-YurunaHostID -Value $bad) "rejects [$bad]"
        }
    }
    It 'does not accept dashes as free padding to the right length' {
        # Stripping happens before the length check, so a 32-char string that is only
        # 32 long BECAUSE of its dashes must still fail.
        Assert-Null (ConvertTo-YurunaHostID -Value '42-abcdef0123456789abcdef0123456') 'short after stripping'
    }
}

Describe 'Initialize-YurunaPoolConfigurationStorePath (seed a writable store that was never created)' {
    It 'seeds a bare store at a local path that carries none' {
        $work = New-TempDir
        try {
            $store = Join-Path $work 'pool-configuration.git'
            $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $store -Confirm:$false
            Assert-True $r.Ok 'reports success'
            Assert-True $r.Created 'created the store'
            Assert-True (Test-Path -LiteralPath (Join-Path $store 'refs')) 'a bare repository is on disk'
            # A fresh store starts with the current writable schema.
            $doc = & git -C $store show 'main:pools.yml' 2>$null
            Assert-True ("$doc" -match 'schemaVersion:\s*4') 'seeded at schemaVersion 4'
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'leaves an existing store untouched' {
        $work = New-TempDir
        try {
            $store = Join-Path $work 'pool-configuration.git'
            $null = New-YurunaPoolConfigurationStore -Path $store -Confirm:$false
            $before = (& git -C $store rev-parse main 2>$null)
            $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $store -Confirm:$false
            Assert-True $r.Ok 'reports success'
            Assert-False $r.Created 'did not recreate'
            Assert-Equal -Expected "$before" -Actual "$(& git -C $store rev-parse main 2>$null)" -Because 'history preserved'
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'never tries to create a remote the host does not own' {
        # Ok WITHOUT Created: the caller proceeds to its own clone, whose failure is
        # the honest report for a remote this side cannot reach.
        foreach ($remote in @('http://proxy/pool-configuration.git', 'https://git.example.com/team/configuration.git',
                              'ssh://git@example/pool-configuration.git', 'git@github.com:owner/configuration.git')) {
            $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $remote -Confirm:$false
            Assert-True  $r.Ok      "remote tolerated: $remote"
            Assert-False $r.Created "nothing created for: $remote"
        }
    }
    It 'reports a blank url rather than seeding somewhere unintended' {
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl '   ' -Confirm:$false
        Assert-False $r.Ok 'a blank target is not a store'
        Assert-False $r.Created 'nothing created'
    }
    It 'honors -WhatIf' {
        $work = New-TempDir
        try {
            $store = Join-Path $work 'pool-configuration.git'
            $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $store -WhatIf
            Assert-False $r.Created 'a preview creates nothing'
            Assert-False (Test-Path -LiteralPath $store) 'nothing on disk'
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'New-Pool.ps1 creates the store it writes into' {
    BeforeAll {
        # The child resolves its runtime directory from this variable; pointing
        # it at the test's own folder keeps the operator's runtime untouched.
        $script:NewPoolSavedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        function Invoke-NewPoolCli {
            param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$Store, [string]$PoolID = 'syzygy-a',
                [string[]]$PoolOptions = @('-IfMissing'))
            $env:YURUNA_RUNTIME_DIR = Join-Path $Work 'runtime'
            $output = & pwsh -NoProfile -NonInteractive -File (Join-Path $script:PoolScriptDir 'New-Pool.ps1') -PoolID $PoolID -ConfigurationGitUrl $Store -ConfigurationDir (Join-Path $Work 'clone') @PoolOptions 2>&1
            return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ((@($output) | ForEach-Object { "$_" }) -join "`n") -replace "`e\[[0-9;]*m", '' }
        }
        function Get-StorePoolID {
            param([Parameter(Mandatory)][string]$Store)
            $doc = ((& git -C $Store show 'main:pools.yml' 2>$null) -join "`n") | ConvertFrom-Yaml -Ordered
            return @(@($doc['pools']) | ForEach-Object { [string]$_['poolID'] })
        }
    }
    AfterAll { Restore-YurunaTestEnvironment -Saved $script:NewPoolSavedEnvironment }

    It 'seeds a missing store at exactly the given path and records the pool there' {
        # Start-Syzygy and Invoke-YurunaSetup.ps1 ensure the pool before any service VM has
        # run, so on a new LabFolder the store does not exist yet; New-Pool is
        # the step that creates it, inside the folder the caller named.
        $work = New-TempDir
        try {
            $lab = Join-Path $work 'lab'
            $null = New-Item -ItemType Directory -Path $lab
            $store = Join-Path $lab 'pool-configuration.git'
            $run = Invoke-NewPoolCli -Work $work -Store $store
            Assert-Equal -Expected 0 -Actual $run.Code -Because "New-Pool succeeds on a path with no store: $($run.Text)"
            Assert-True (Test-Path -LiteralPath (Join-Path $store 'refs')) 'the store was created at the given path'
            Assert-Equal -Expected 'pool-configuration.git' -Actual ((Get-ChildItem -LiteralPath $lab -Force).Name -join ',') -Because 'nothing else is written beside the store'
            Assert-Equal -Expected 'syzygy-a' -Actual ((Get-StorePoolID -Store $store) -join ',') -Because 'the pool is in the new store'
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'adds the pool to an existing store and keeps its history' {
        $work = New-TempDir
        try {
            $store = Join-Path $work 'pool-configuration.git'
            $null = New-YurunaPoolConfigurationStore -Path $store -Confirm:$false
            $seeded = "$(& git -C $store rev-parse main 2>$null)"
            $run = Invoke-NewPoolCli -Work $work -Store $store -PoolID 'syzygy-b'
            Assert-Equal -Expected 0 -Actual $run.Code -Because $run.Text
            $null = & git -C $store merge-base --is-ancestor $seeded main 2>$null
            Assert-Equal -Expected 0 -Actual $LASTEXITCODE -Because 'the seeded commit is still in the history'
            Assert-Equal -Expected 'syzygy-b' -Actual ((Get-StorePoolID -Store $store) -join ',') -Because 'the pool was added'
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'preserves omitted pool settings and reports each replaced value' {
        $work = New-TempDir
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_LEVEL'
        try {
            $env:YURUNA_LOG_LEVEL = 'Error'
            $store = Join-Path $work 'pool-configuration.git'
            $run = Invoke-NewPoolCli -Work $work -Store $store -PoolID lab -PoolOptions @('-DisplayName', 'Lab', '-ConfiguredState', 'paused')
            Assert-Equal 0 $run.Code $run.Text

            $run = Invoke-NewPoolCli -Work $work -Store $store -PoolID lab -PoolOptions @('-DisplayName', 'Lab pool')
            Assert-Equal 0 $run.Code $run.Text
            $doc = ((& git -C $store show 'main:pools.yml') -join "`n") | ConvertFrom-Yaml -Ordered
            $pool = Get-YurunaPoolFromDoc -Doc $doc -PoolID lab
            Assert-Equal 'paused' $pool['configuredState'] 'an omitted state keeps the operator''s stored value'
            Assert-Equal 'Lab pool' $pool['displayName'] 'the supplied display name replaces the stored value'
            Assert-Match 'pools\.lab\.displayName: Lab -> Lab pool' $run.Text 'the name change is reported even at Error log level'
            Assert-Match 'configuredState=paused' $run.Text 'the summary shows the stored state'

            $run = Invoke-NewPoolCli -Work $work -Store $store -PoolID lab -PoolOptions @('-ConfiguredState', 'drain')
            Assert-Equal 0 $run.Code $run.Text
            $doc = ((& git -C $store show 'main:pools.yml') -join "`n") | ConvertFrom-Yaml -Ordered
            $pool = Get-YurunaPoolFromDoc -Doc $doc -PoolID lab
            Assert-Equal 'drain' $pool['configuredState'] 'the supplied state replaces the stored value'
            Assert-Equal 'Lab pool' $pool['displayName'] 'an omitted name keeps the operator''s stored value'
            Assert-Match 'pools\.lab\.configuredState: paused -> drain' $run.Text 'the state change is reported even at Error log level'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    It 'names the store and the reason when the store cannot be created' {
        # A path below a regular file can never hold a repository, as on a
        # share the account cannot write. The report names that store at once
        # rather than after the clone's retries.
        $work = New-TempDir
        try {
            $blocker = Join-Path $work 'not-a-folder'
            [IO.File]::WriteAllText($blocker, 'file')
            $store = Join-Path $blocker 'pool-configuration.git'
            $run = Invoke-NewPoolCli -Work $work -Store $store
            Assert-True ($run.Code -ne 0) "New-Pool fails: $($run.Text)"
            Assert-True ($run.Text.Contains($store)) "the report names the store: $($run.Text)"
            Assert-False ($run.Text -match 'git clone failed') "the report is the creation failure, not a clone failure: $($run.Text)"
            Assert-Equal -Expected 'file' -Actual ([IO.File]::ReadAllText($blocker)) -Because 'nothing replaced what was at the path'
        } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'A Syzygy lab can use the same path for a new store' {
    BeforeEach {
        $script:savedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:work = New-TempDir
        $env:YURUNA_RUNTIME_DIR = Join-Path $script:work 'runtime'
        $script:admin = Join-Path $env:YURUNA_RUNTIME_DIR 'pool-configuration-admin'
        $script:store = Join-Path $script:work 'pool-configuration.git'
        $source = New-YurunaTestGitRepository -Path (Join-Path $script:work 'source') -File @{
            'pools.yml' = "schemaVersion: 4`npools:`n- poolID: old-lab`n  members: []`n"
        }
        $null = Invoke-YurunaTestGit -Path $source -Argument @('clone', '--bare', '--quiet', $source, $script:store)
        $null = Invoke-YurunaTestGit -Path $source -Argument @('clone', '--quiet', $script:store, $script:admin)
        Set-YurunaTestGitIdentity -Path $script:admin
        $script:oldHead = Invoke-YurunaTestGit -Path $script:admin -Argument 'rev-parse', 'HEAD'
    }
    AfterEach {
        Unlock-YurunaPoolConfigurationClone -All
        Restore-YurunaTestEnvironment -Saved $script:savedRuntime
        Remove-YurunaTestTempDir $script:work
    }

    It 'keeps the old clone and reads and updates the new lab when <First> opens it first' -ForEach @(
        @{ First = 'Get-PoolConfiguration.ps1' }
        @{ First = 'New-Pool.ps1' }
    ) {
        [IO.Directory]::Move($script:store, "$script:store.old")
        $null = New-YurunaPoolConfigurationStore -Path $script:store -Confirm:$false
        $seed = Invoke-YurunaTestGit -Path $script:store -Argument 'rev-parse', 'main'
        $note = 'local.txt'
        [IO.File]::WriteAllText((Join-Path $script:admin $note), 'keep this file')
        $read = Join-Path $script:PoolScriptDir 'Get-PoolConfiguration.ps1'
        $create = Join-Path $script:PoolScriptDir 'New-Pool.ps1'
        $add = Join-Path $script:PoolScriptDir 'Add-PoolMembership.ps1'
        $hostID = '42' + ('b' * 30)
        if ($First -eq 'Get-PoolConfiguration.ps1') {
            $json = & pwsh -NoProfile -NonInteractive -File $read -ConfigurationGitUrl $script:store
            Assert-Equal 0 $LASTEXITCODE "pool-control must read the store: $json"
            $state = $json | ConvertFrom-Json
            Assert-True $state.ok 'the first read returns a valid document'
            Assert-Equal 0 $state.pools.Count 'the new store has no pools'
            Assert-Equal $seed (Invoke-YurunaTestGit -Path $script:store -Argument 'rev-parse', 'main') 'the read does not change the store'
        }
        $out = & pwsh -NoProfile -NonInteractive -File $create -ConfigurationGitUrl $script:store -PoolID syzygy-mac -IfMissing 2>&1
        Assert-Equal 0 $LASTEXITCODE "setup must create the pool: $out"
        $out = & pwsh -NoProfile -NonInteractive -File $add -ConfigurationGitUrl $script:store -PoolID syzygy-mac -HostID $hostID 2>&1
        Assert-Equal 0 $LASTEXITCODE "pool-control must add the host: $out"
        $state = & pwsh -NoProfile -NonInteractive -File $read -ConfigurationGitUrl $script:store | ConvertFrom-Json
        Assert-Equal 'syzygy-mac' ($state.pools.poolID -join ',') 'only the new lab is present'
        Assert-Equal $hostID ($state.pools[0].members -join ',') 'the new membership survives a fresh read'
        $copies = @(Get-ChildItem -LiteralPath $env:YURUNA_RUNTIME_DIR -Directory -Filter 'pool-configuration-admin.previous-*')
        Assert-Equal 1 $copies.Count 'the old clone stays in one directory'
        Assert-Equal $script:oldHead (Invoke-YurunaTestGit -Path $copies[0].FullName -Argument 'rev-parse', 'HEAD') 'the old commit is intact'
        Assert-Equal 'keep this file' ([IO.File]::ReadAllText((Join-Path $copies[0].FullName $note))) 'the copy includes local files'
    }

    It 'keeps an unpublished commit in the active clone of the same store' {
        $null = Invoke-YurunaTestGit -Path $script:admin -Argument 'commit', '--quiet', '--allow-empty', '-m', 'pending'
        $pending = Invoke-YurunaTestGit -Path $script:admin -Argument 'rev-parse', 'HEAD'
        $open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $script:store -Confirm:$false
        Assert-False $open.Ok 'the current lab has an unpublished commit'
        Assert-Equal $pending (Invoke-YurunaTestGit -Path $script:admin -Argument 'rev-parse', 'HEAD') 'the pending commit is still active'
    }

    It 'does not replace a clone that the operator specifies' {
        [IO.Directory]::Move($script:store, "$script:store.old")
        $null = New-YurunaPoolConfigurationStore -Path $script:store -Confirm:$false
        $open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $script:store -ConfigurationDir $script:admin -Confirm:$false
        Assert-False $open.Ok 'an explicit directory stays under operator control'
        Assert-Equal $script:oldHead (Invoke-YurunaTestGit -Path $script:admin -Argument 'rev-parse', 'HEAD') 'the clone is intact'
    }

    It 'keeps the previous clone if the new store has no pools.yml' {
        [IO.Directory]::Move($script:store, "$script:store.old")
        $other = New-YurunaTestGitRepository -Path (Join-Path $script:work 'other') -CommitMessage 'unrelated'
        $null = Invoke-YurunaTestGit -Path $other -Argument @('clone', '--bare', '--quiet', $other, $script:store)
        $open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $script:store -Confirm:$false
        Assert-False $open.Ok 'the store has no pool configuration'
        Assert-Match 'pools.yml' $open.Error 'the error identifies the missing file'
        Assert-Equal $script:oldHead (Invoke-YurunaTestGit -Path $script:admin -Argument 'rev-parse', 'HEAD') 'the active clone is intact'
        Assert-Equal 1 @(Get-ChildItem -LiteralPath $env:YURUNA_RUNTIME_DIR -Directory -Filter 'pool-configuration-admin*').Count 'no temporary clone remains'
    }

    It 'does not treat a shallow history as proof of a new store' {
        [IO.Directory]::Move($script:store, "$script:store.old")
        $null = New-YurunaPoolConfigurationStore -Path $script:store -Confirm:$false
        [IO.File]::WriteAllText((Join-Path $script:admin '.git/shallow'), "$script:oldHead`n")
        $open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $script:store -Confirm:$false
        Assert-False $open.Ok 'a shallow clone does not show all ancestors'
        Assert-Equal $script:oldHead (Invoke-YurunaTestGit -Path $script:admin -Argument 'rev-parse', 'HEAD') 'the shallow clone is intact'
    }
}

Describe 'Pool-configuration stores that git treats as owned by another account' {
    # Windows mounts an SMB share as the share's account, so git refuses a store there
    # ('detected dubious ownership', exit 128) unless each command names the store as
    # safe; Linux and macOS mounts show the mounting user as the owner. git's
    # GIT_TEST_ASSUME_DIFFERENT_OWNER treats every repository that way on any platform,
    # and a test-scoped global configuration then trusts only the admin clones, the way
    # an administrator's own folders are trusted.
    BeforeAll {
        $script:ForeignSaved = Save-YurunaTestEnvironment -Name 'TMP', 'TEMP', 'TMPDIR', 'GIT_TEST_ASSUME_DIFFERENT_OWNER', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'YURUNA_RUNTIME_DIR'
        $script:ForeignRoot = New-YurunaTestTempDir -Prefix 'yps'
        $script:ForeignCount = 0
        # A refused clone or push is retried for the whole budget; a short budget keeps a
        # failing run quick and changes nothing these tests prove.
        $script:ForeignBudget = & (Get-Module Test.PoolAdmin) { $script:PoolAdminRetryBudgetSeconds }
        & (Get-Module Test.PoolAdmin) { $script:PoolAdminRetryBudgetSeconds = 4 }

        function New-ForeignStoreCase {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test helper: lays out folders under the suite root and sets the environment the suite saved.')]
            [CmdletBinding()] [OutputType([pscustomobject])]
            param([string]$StoreFolder = 'nas')
            $script:ForeignCount++
            $case = Join-Path $script:ForeignRoot "c$($script:ForeignCount)"
            $paths = [pscustomobject]@{
                Root      = $case
                Temp      = Join-Path $case 't'
                Store     = Join-Path (Join-Path $case $StoreFolder) 'pool-configuration.git'
                Clone     = Join-Path $case 'clone'
                Clone2    = Join-Path $case 'clone2'
                GitConfig = Join-Path $case 'gitconfig'
            }
            foreach ($dir in $paths.Temp, (Split-Path -Parent $paths.Store)) { $null = [IO.Directory]::CreateDirectory($dir) }
            $trusted = foreach ($clone in $paths.Clone, $paths.Clone2) { "`tdirectory = $($clone -replace '\\', '/')`n" }
            [IO.File]::WriteAllText($paths.GitConfig, "[safe]`n" + ($trusted -join ''))
            $env:TMP = $paths.Temp
            $env:TEMP = $paths.Temp
            $env:TMPDIR = $paths.Temp
            $env:YURUNA_RUNTIME_DIR = Join-Path $case 'runtime'
            return $paths
        }
        # A drive letter this session does not have, whatever the platform: git reads a
        # one-letter prefix as a drive, so this is a path to git as well.
        function Get-UnusedDriveLetter {
            $used = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name.ToUpperInvariant() })
            if ($IsWindows) { $used += @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() }) }
            foreach ($letter in [char[]]'QRSTUVWJKLMNOP') { if ("$letter" -notin $used) { return "$letter" } }
            throw 'every candidate drive letter is in use'
        }
        function Enable-ForeignOwnership {
            param([Parameter(Mandatory)]$Case)
            $env:GIT_CONFIG_GLOBAL = $Case.GitConfig
            $env:GIT_CONFIG_NOSYSTEM = '1'
            $env:GIT_TEST_ASSUME_DIFFERENT_OWNER = '1'
        }
        # Names the store with --git-dir, which git does not ownership-check, so the
        # assertions read the store the same way with or without the simulation.
        function Get-StoreText {
            param([Parameter(Mandatory)][string]$Store, [Parameter(Mandatory)][string[]]$Argument)
            return ((@(& git "--git-dir=$Store" @Argument 2>$null) | ForEach-Object { "$_" }) -join "`n")
        }
        function Confirm-StoreReady {
            param([Parameter(Mandatory)][string]$Store, [string]$Because = '')
            Assert-Equal 'false' (Get-StoreText -Store $Store -Argument @('config', 'core.fileMode')) "core.fileMode is set in the store $Because"
            Assert-Equal 'true' (Get-StoreText -Store $Store -Argument @('config', 'receive.updateServerInfo')) "receive.updateServerInfo is set in the store $Because"
            Assert-Match 'schemaVersion:\s*4' (Get-StoreText -Store $Store -Argument @('show', 'main:pools.yml')) "main carries a pools.yml $Because"
            $main = Get-StoreText -Store $Store -Argument @('rev-parse', 'main')
            $infoRefs = Join-Path $Store 'info/refs'
            Assert-True (Test-Path -LiteralPath $infoRefs) "dumb-HTTP readers find info/refs $Because"
            Assert-Match ([regex]::Escape("$main`trefs/heads/main")) ([IO.File]::ReadAllText($infoRefs)) "info/refs names the current main $Because"
        }
        function Set-CloneFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test helper: writes one file in a throwaway admin clone.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Clone, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Text)
            [IO.File]::WriteAllText((Join-Path $Clone $Name), $Text, [Text.UTF8Encoding]::new($false))
        }
        function Invoke-ForeignNewPool {
            param([Parameter(Mandatory)]$Case, [string]$PoolID = 'syzygy-windows-159')
            $output = & pwsh -NoProfile -NonInteractive -File (Join-Path $script:PoolScriptDir 'New-Pool.ps1') -PoolID $PoolID -IfMissing -ConfigurationGitUrl $Case.Store -ConfigurationDir $Case.Clone 2>&1
            return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ((@($output) | ForEach-Object { "$_" }) -join "`n") -replace "`e\[[0-9;]*m", '' }
        }
    }
    BeforeEach { Restore-YurunaTestEnvironment -Saved $script:ForeignSaved }
    # Open keeps the clone's lock file open, and Windows will not delete an open file.
    AfterEach { Unlock-YurunaPoolConfigurationClone -All }
    AfterAll {
        & (Get-Module Test.PoolAdmin) { param($Budget) $script:PoolAdminRetryBudgetSeconds = $Budget } $script:ForeignBudget
        Restore-YurunaTestEnvironment -Saved $script:ForeignSaved
        Remove-YurunaTestTempDir $script:ForeignRoot
    }

    It 'creates the store with its settings, its seed and current dumb-HTTP refs' {
        $case = New-ForeignStoreCase
        Enable-ForeignOwnership -Case $case
        $created = New-YurunaPoolConfigurationStore -Path $case.Store -Confirm:$false
        Assert-True $created.Created 'the store was created'
        Confirm-StoreReady -Store $case.Store
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $case.Temp -Force).Count 'no seed folder is left behind'
    }
    It 'completes a store whose creation stopped after git init' {
        # On a share another account owns, git init succeeds and every later step against
        # the store can be refused, leaving refs/ without main. The next run must finish
        # such a store, not call it a repository.
        $case = New-ForeignStoreCase
        Enable-ForeignOwnership -Case $case
        $null = & git init --quiet --bare --initial-branch=main -- $case.Store 2>&1
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -Confirm:$false
        Assert-True $r.Ok "completing the store succeeds: $($r.Reason)"
        Assert-True $r.Created 'a store without main is completed'
        Confirm-StoreReady -Store $case.Store
    }
    It 'previews completing a half-created store without changing it' {
        $case = New-ForeignStoreCase
        Enable-ForeignOwnership -Case $case
        $null = & git init --quiet --bare --initial-branch=main -- $case.Store 2>&1
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -WhatIf
        Assert-True $r.Ok 'a preview is not a failure'
        Assert-False $r.Created 'a preview creates nothing'
        Assert-Equal 'WhatIf' "$($r.Reason)" 'the completion was previewed, not skipped as an existing repository'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Store 'refs')) 'the half-created store is still there'
        Assert-Equal '' (Get-StoreText -Store $case.Store -Argument @('config', 'receive.updateServerInfo')) 'no setting was written'
        Assert-Equal '' (Get-StoreText -Store $case.Store -Argument @('for-each-ref')) 'no branch was written'
    }
    It 'leaves a store that already has main untouched' {
        $case = New-ForeignStoreCase
        $null = New-YurunaPoolConfigurationStore -Path $case.Store -Confirm:$false
        $before = Get-StoreText -Store $case.Store -Argument @('rev-parse', 'main')
        Enable-ForeignOwnership -Case $case
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -Confirm:$false
        Assert-True $r.Ok $r.Reason
        Assert-False $r.Created 'an existing store is not recreated'
        $again = New-YurunaPoolConfigurationStore -Path $case.Store -Confirm:$false
        Assert-False $again.Created 'calling the store function directly leaves it alone too'
        Assert-Equal $before (Get-StoreText -Store $case.Store -Argument @('rev-parse', 'main')) 'history preserved'
    }
    It 'leaves a store whose only branch is not main untouched' {
        $case = New-ForeignStoreCase
        $source = New-YurunaTestGitRepository -Path (Join-Path $case.Root 'source') -Branch 'master' -File @{ 'pools.yml' = "schemaVersion: 4`npools: []`n" }
        $null = & git init --quiet --bare --initial-branch=main -- $case.Store 2>&1
        $null = Invoke-YurunaTestGit -Path $source -Argument @('push', '--quiet', $case.Store, 'master')
        $before = Get-StoreText -Store $case.Store -Argument @('for-each-ref', '--format=%(refname) %(objectname)')
        Enable-ForeignOwnership -Case $case
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -Confirm:$false
        Assert-True $r.Ok $r.Reason
        Assert-False $r.Created 'a store with history on another branch is not seeded'
        Assert-Equal $before (Get-StoreText -Store $case.Store -Argument @('for-each-ref', '--format=%(refname) %(objectname)')) 'no branch was added or moved'
    }
    It 'reports a refs folder git cannot read as a store, and changes nothing' {
        $case = New-ForeignStoreCase
        Enable-ForeignOwnership -Case $case
        $null = [IO.Directory]::CreateDirectory((Join-Path $case.Store 'refs'))
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -Confirm:$false
        Assert-False $r.Ok 'a refs folder alone is not a store'
        Assert-True $r.Exists 'the folder is reported as there, not as missing'
        Assert-True ("$($r.Reason)".Contains($case.Store)) "the reason names the store: $($r.Reason)"
        Assert-Match 'not a git repository' "$($r.Reason)" 'the reason carries git''s own explanation'
        Assert-Equal 'refs' ((Get-ChildItem -LiteralPath $case.Store -Force).Name -join ',') 'nothing was written into the folder'
    }
    It 'opens, edits and publishes through an admin clone' {
        $case = New-ForeignStoreCase
        $null = New-YurunaPoolConfigurationStore -Path $case.Store -Confirm:$false
        Enable-ForeignOwnership -Case $case
        $open = Open-YurunaPoolConfiguration -ConfigurationGitUrl $case.Store -ConfigurationDir $case.Clone -Confirm:$false
        Assert-True $open.Ok "the admin clone opens: $($open.Error)"
        Set-CloneFile -Clone $case.Clone -Name 'pools.yml' -Text "schemaVersion: 4`npools:`n- poolID: lab`n"
        $published = Publish-YurunaPoolConfiguration -ConfigurationDir $case.Clone -Message 'pool: create lab' -Confirm:$false
        Assert-True $published.Pushed "the change reached the store: $($published.Error)"
        Assert-Match 'poolID: lab' (Get-StoreText -Store $case.Store -Argument @('show', 'main:pools.yml')) 'the store holds the published pool'
        Confirm-StoreReady -Store $case.Store -Because 'after a push through the exception'
        $reopen = Open-YurunaPoolConfiguration -ConfigurationGitUrl $case.Store -ConfigurationDir $case.Clone -Confirm:$false
        Assert-True $reopen.Ok "the existing admin clone fetches and resets: $($reopen.Error)"
    }
    It 'publishes after another admin pushed first, through the rebase and the second push' {
        $case = New-ForeignStoreCase
        $null = New-YurunaPoolConfigurationStore -Path $case.Store -Confirm:$false
        Enable-ForeignOwnership -Case $case
        foreach ($clone in $case.Clone, $case.Clone2) {
            $open = Open-YurunaPoolConfiguration -ConfigurationGitUrl $case.Store -ConfigurationDir $clone -Confirm:$false
            Assert-True $open.Ok "admin clone $clone opens: $($open.Error)"
        }
        Set-CloneFile -Clone $case.Clone -Name 'pools.yml' -Text "schemaVersion: 4`npools:`n- poolID: first`n"
        Assert-True (Publish-YurunaPoolConfiguration -ConfigurationDir $case.Clone -Message 'first' -Confirm:$false).Pushed 'the first admin publishes'
        Set-CloneFile -Clone $case.Clone2 -Name 'guests.compatibility.yml' -Text "schemaVersion: 1`n"
        $second = Publish-YurunaPoolConfiguration -ConfigurationDir $case.Clone2 -Message 'second' -Confirm:$false
        Assert-True $second.Pushed "the second admin publishes after rebasing: $($second.Error)"
        Assert-Equal 'second,first,seed pool configuration' ((Get-StoreText -Store $case.Store -Argument @('log', '--format=%s', 'main')) -replace "`n", ',') 'both changes are on main, in order'
    }
    It 'handles a store folder whose name needs shell quoting' {
        # The receive-pack exception runs through sh; a quote, a dollar sign, brackets or an
        # ampersand in a LabFolder must reach git as the literal path.
        $case = New-ForeignStoreCase -StoreFolder "Lab's [x] `$HOME & (y)"
        Enable-ForeignOwnership -Case $case
        $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -Confirm:$false
        Assert-True $r.Created "the store is created: $($r.Reason)"
        Confirm-StoreReady -Store $case.Store
        $open = Open-YurunaPoolConfiguration -ConfigurationGitUrl $case.Store -ConfigurationDir $case.Clone -Confirm:$false
        Assert-True $open.Ok "the admin clone opens: $($open.Error)"
        Set-CloneFile -Clone $case.Clone -Name 'pools.yml' -Text "schemaVersion: 4`npools:`n- poolID: quoted`n"
        $published = Publish-YurunaPoolConfiguration -ConfigurationDir $case.Clone -Message 'pool: create quoted' -Confirm:$false
        Assert-True $published.Pushed "the change reached the store: $($published.Error)"
    }
    It 'resolves a relative store path against the PowerShell location, not the process directory' {
        # git resolves a relative path against the process directory, which PowerShell's
        # location does not move; the store must land where the operator typed it.
        $case = New-ForeignStoreCase
        $location = Join-Path $case.Root 'location'
        $process = Join-Path $case.Root 'process'
        foreach ($dir in $location, $process) { $null = [IO.Directory]::CreateDirectory($dir) }
        $savedProcess = [Environment]::CurrentDirectory
        Push-Location -LiteralPath $location
        try {
            [Environment]::CurrentDirectory = $process
            $r = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl 'relative-store.git' -Confirm:$false
            $open = Open-YurunaPoolConfiguration -ConfigurationGitUrl 'relative-store.git' -ConfigurationDir $case.Clone -Confirm:$false
        } finally {
            [Environment]::CurrentDirectory = $savedProcess
            Pop-Location
        }
        Assert-True $r.Created "the store is created: $($r.Reason)"
        Confirm-StoreReady -Store (Join-Path $location 'relative-store.git')
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $process -Force).Count 'nothing was written in the process directory'
        Assert-True $open.Ok "the admin clone opens: $($open.Error)"
        $origin = Invoke-YurunaTestGit -Path $case.Clone -Argument @('remote', 'get-url', 'origin')
        Assert-True ([IO.Path]::IsPathFullyQualified("$origin")) "the clone records the store by its absolute path: $origin"
    }
    It 'reports a store on a drive this session does not have, without an error record or a created folder' {
        # A mapped drive belongs to the session that mapped it, so an elevated run's y:
        # is not there in the administrator's other sessions.
        $case = New-ForeignStoreCase
        $letter = Get-UnusedDriveLetter
        $listing = (Get-ChildItem -LiteralPath $case.Root -Force -Recurse).FullName -join ','
        Push-Location -LiteralPath $case.Root
        $savedProcess = [Environment]::CurrentDirectory
        try {
            [Environment]::CurrentDirectory = $case.Root
            $records = @(Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl "${letter}:\pool-configuration.git" -Confirm:$false 2>&1)
        } finally {
            [Environment]::CurrentDirectory = $savedProcess
            Pop-Location
        }
        $errors = @($records | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
        $results = @($records | Where-Object { $_ -is [System.Collections.IDictionary] })
        Assert-Equal 0 $errors.Count "no stray error record: $($errors -join '; ')"
        Assert-Equal 1 $results.Count 'one result'
        Assert-False $results[0].Ok 'the store cannot be reached'
        Assert-False $results[0].Exists 'a store on a missing drive is not reported as existing'
        Assert-Match "'$letter'" "$($results[0].Reason)" 'the reason names the missing drive'
        Assert-Equal $listing ((Get-ChildItem -LiteralPath $case.Root -Force -Recurse).FullName -join ',') 'nothing was created'
    }
    It 'tells a failure on a store that is already there from one on a store that is not' {
        $case = New-ForeignStoreCase
        $null = & git init --quiet --bare --initial-branch=main -- $case.Store 2>&1
        Mock -ModuleName Test.PoolAdmin New-YurunaPoolConfigurationStore { throw 'fixture: completion refused' }
        $existing = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $case.Store -Confirm:$false
        Assert-False $existing.Ok 'the completion failed'
        Assert-True $existing.Exists 'a half-created store is reported as existing'
        $absent = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl (Join-Path $case.Root 'other/pool-configuration.git') -Confirm:$false
        Assert-False $absent.Ok 'the creation failed'
        Assert-False $absent.Exists 'a store that was never there is not reported as existing'
    }
    It 'reapplies the settings with -Force and never rewrites history' {
        $case = New-ForeignStoreCase
        $null = New-YurunaPoolConfigurationStore -Path $case.Store -Confirm:$false
        $before = Get-StoreText -Store $case.Store -Argument @('rev-parse', 'main')
        $null = & git "--git-dir=$($case.Store)" config --unset receive.updateServerInfo 2>&1
        $forced = New-YurunaPoolConfigurationStore -Path $case.Store -Force -Confirm:$false
        Assert-False $forced.Created 'an existing store is not recreated'
        Confirm-StoreReady -Store $case.Store -Because 'after -Force'
        Assert-Equal $before (Get-StoreText -Store $case.Store -Argument @('rev-parse', 'main')) 'history preserved'
    }
    It 'New-Pool.ps1 creates the store and records the pool' {
        $case = New-ForeignStoreCase
        Enable-ForeignOwnership -Case $case
        $run = Invoke-ForeignNewPool -Case $case
        Assert-Equal 0 $run.Code "New-Pool succeeds: $($run.Text)"
        Confirm-StoreReady -Store $case.Store
        Assert-Match 'poolID: syzygy-windows-159' (Get-StoreText -Store $case.Store -Argument @('show', 'main:pools.yml')) 'the pool is in the store'
    }
    It 'New-Pool.ps1 completes the half-created store a refused run left behind' {
        # A refused creation leaves git init's result in the store, and the next
        # Start-Syzygy runs New-Pool -IfMissing against that same store.
        $case = New-ForeignStoreCase
        Enable-ForeignOwnership -Case $case
        $null = & git init --quiet --bare --initial-branch=main -- $case.Store 2>&1
        $run = Invoke-ForeignNewPool -Case $case
        Assert-Equal 0 $run.Code "New-Pool succeeds: $($run.Text)"
        Confirm-StoreReady -Store $case.Store
        Assert-Match 'poolID: syzygy-windows-159' (Get-StoreText -Store $case.Store -Argument @('show', 'main:pools.yml')) 'the pool is in the store'
    }
    It 'New-Pool.ps1 applies the store settings when it completes a half-created store' {
        # Without the ownership simulation the clone of the empty store works, so only the
        # settings show whether the store was completed or merely written into.
        $case = New-ForeignStoreCase
        $null = & git init --quiet --bare --initial-branch=main -- $case.Store 2>&1
        $run = Invoke-ForeignNewPool -Case $case -PoolID 'syzygy-b'
        Assert-Equal 0 $run.Code "New-Pool succeeds: $($run.Text)"
        Confirm-StoreReady -Store $case.Store
    }
}

Describe 'New-YurunaPoolConfigurationStore checks every git step' {
    BeforeAll {
        $script:StepRoot = New-YurunaTestTempDir -Prefix 'yps-step'
        $script:StepCount = 0
    }
    AfterAll { Remove-YurunaTestTempDir $script:StepRoot }

    It 'stops at a failing <Name> step and reports it with git''s reason' -ForEach @(
        @{ Name = 'store init'; Pattern = '^init --quiet --bare'; Expect = @('git init --bare'); Later = 'update-server-info' }
        @{ Name = 'core.fileMode'; Pattern = 'config core\.fileMode false$'; Expect = @('config core.fileMode false'); Later = 'update-server-info' }
        @{ Name = 'receive.updateServerInfo'; Pattern = 'config receive\.updateServerInfo true$'; Expect = @('config receive.updateServerInfo true'); Later = 'update-server-info' }
        @{ Name = 'seed init'; Pattern = '^init --quiet --initial-branch'; Expect = @('init'); Later = ' push ' }
        @{ Name = 'seed add'; Pattern = ' add -A$'; Expect = @('add -A'); Later = ' push ' }
        @{ Name = 'seed commit'; Pattern = ' commit '; Expect = @('commit'); Later = ' push ' }
        @{ Name = 'seed push'; Pattern = ' push '; Expect = @(); Later = 'update-server-info' }
        @{ Name = 'update-server-info'; Pattern = 'update-server-info$'; Expect = @('update-server-info'); Later = '' }
    ) {
        $script:StepCount++
        $store = Join-Path (Join-Path $script:StepRoot "s$($script:StepCount)") 'pool-configuration.git'
        $failing = [scriptblock]::Create("(`$ArgumentList -join ' ') -match '$Pattern'")
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGitCapture { @{ ExitCode = 0; StdOut = ''; StdErr = ''; Started = $true } }
        # The store has no main until the seed arrives, whatever the mock answers elsewhere.
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGitCapture -ParameterFilter { $ArgumentList -contains 'show-ref' } { @{ ExitCode = 1; StdOut = ''; StdErr = ''; Started = $true } }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGitCapture -ParameterFilter $failing {
            # git's refusal of a repository another account owns: the fatal line, then
            # untagged lines advising a global exception.
            @{ ExitCode = 1; StdOut = ''; StdErr = "hint: more advice`nfatal: simulated failure`nTo add an exception for this directory, call:`n`n`tgit config --global --add safe.directory 'x'`n"; Started = $true }
        }
        $message = ''
        try { $null = New-YurunaPoolConfigurationStore -Path $store -Confirm:$false } catch { $message = $_.Exception.Message }
        Assert-True ($message.Contains($store)) "the failure names the store: $message"
        Assert-True ($message.Contains('fatal: simulated failure')) "the failure carries git's own reason: $message"
        Assert-False ($message.Contains('hint:')) "git's hint lines are not repeated: $message"
        Assert-False ($message.Contains('safe.directory') -or $message.Contains('--global')) "git's untagged advice to add a global exception is not repeated: $message"
        foreach ($fragment in $Expect) { Assert-True ($message.Contains($fragment)) "the failure names the step '$fragment': $message" }
        if ($Later) {
            $later = [scriptblock]::Create("(`$ArgumentList -join ' ') -match '$Later'")
            Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGitCapture -ParameterFilter $later -Times 0 -Exactly -Scope It
        }
    }
    It 'says that a step was stopped at the time limit instead of quoting its partial output' {
        # A git stopped at the limit has no exit code or complete output of its own; an
        # unresponsive share is the usual cause.
        Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
        $script:StepCount++
        $store = Join-Path (Join-Path $script:StepRoot "s$($script:StepCount)") 'pool-configuration.git'
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGitCapture { @{ ExitCode = 0; StdOut = ''; StdErr = ''; Started = $true } }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGitCapture -ParameterFilter { ($ArgumentList -join ' ') -match 'config core\.fileMode false$' } {
            @{ ExitCode = 124; StdOut = ''; StdErr = 'fatal: partial output'; Started = $true; TimedOut = $true }
        }
        $message = ''
        try { $null = New-YurunaPoolConfigurationStore -Path $store -Confirm:$false } catch { $message = $_.Exception.Message }
        $timedOut = Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_git_timed_out' -Arguments @{ seconds = 60 }
        Assert-True ($message.Contains($timedOut)) "the failure says git was stopped at the limit: $message"
        Assert-False ($message.Contains('partial output')) "partial output is not quoted as the reason: $message"
        Assert-True ($message.Contains($store)) "the failure names the store: $message"
    }
}

Describe 'Pool admin scripts honor the inherited log level' {
    It 'applies YURUNA_LOG_LEVEL before loading the pool modules in every operate/pool script' {
        # A script that assigns its own $InformationPreference must re-read the
        # global afterwards, or its script-scoped value hides the level the
        # cascade wrote; a script that assigns none carries only the call.
        $call = @'
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv
'@ -replace "`r`n", "`n"
        $fullBlock = (@'
# --- REGION: Log level from environment
# See https://yuruna.link/42162449-0004
# After the preference assignments above on purpose: an explicit level is the
# operator's choice and replaces this script's own default. $InformationPreference
# is re-read afterwards because the script-scoped assignment above shadows the
# global the cascade writes.
'@ -replace "`r`n", "`n") + "`n" + $call + "`n`$InformationPreference = `$global:InformationPreference`n"
        $minimalBlock = "# --- REGION: Log level from environment`n# See https://yuruna.link/42162449-0004`n" + $call + "`n"
        $regionLine = '# --- REGION: Log level from environment'
        $scripts = @(Get-ChildItem -LiteralPath $script:PoolScriptDir -Filter '*.ps1' -File)
        Assert-True ($scripts.Count -ge 15) "expected the pool admin scripts under $($script:PoolScriptDir); found $($scripts.Count)"
        $failures = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $scripts) {
            $text = (Get-Content -LiteralPath $file.FullName -Raw) -replace "`r`n", "`n"
            $region = $text.IndexOf($regionLine, [StringComparison]::Ordinal)
            if ($region -lt 0 -or $text.IndexOf($regionLine, $region + 1, [StringComparison]::Ordinal) -ge 0) {
                $failures.Add("$($file.Name): needs exactly one '$regionLine' region"); continue
            }
            $ownInformation = [regex]::Match($text, "(?m)^\`$InformationPreference = 'Continue'$")
            $expected = if ($ownInformation.Success -and $ownInformation.Index -lt $region) { $fullBlock } else { $minimalBlock }
            if ($text.IndexOf($expected, $region, [StringComparison]::Ordinal) -ne $region) {
                $failures.Add("$($file.Name): the region does not match the canonical block")
            }
            $prelude = $text.IndexOf('Test.Prelude.psm1', [StringComparison]::Ordinal)
            if ($prelude -ge 0 -and $prelude -lt $region) {
                $failures.Add("$($file.Name): the level is applied after the pool modules load")
            }
        }
        Assert-True ($failures.Count -eq 0) "pool admin scripts that ignore the inherited log level: $($failures -join '; ')"
    }
}
