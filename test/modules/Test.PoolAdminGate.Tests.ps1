<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42074735-e5df-4b56-b216-96e6299e53f9
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pool administrator gate retry pester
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
    Test-YurunaPoolConfigurationFile fails a REQUIRED but absent file (pools.yml) while
    SKIPping optional ones, and the idempotent network git ops (fetch/clone/push)
    retry within one wall-clock budget.
.DESCRIPTION
    Behavioral tests exercise the exported Test-YurunaPoolConfigurationFile and the
    module-private Invoke-PoolAdminGitWithRetry (in module scope), with the git
    primitive + schema validator mocked. AST guards pin that the CI gate marks
    pools.yml -Required and that fetch/clone/push route through the retry wrapper.
    The throw-free Should assertions run under Pester 6.x.
#>

BeforeAll {
$here          = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
$adminPath     = Join-Path $here 'Test.PoolAdmin.psm1'
$syncPath      = Join-Path $here 'Test.PoolSync.psm1'
$script:poolConfigurationPs1 = Join-Path (Split-Path -Parent $here) 'pool/Test-PoolConfiguration.ps1'
Import-Module $syncPath  -Force   # exports Invoke-PoolSyncGit (mocked below)
Import-Module $adminPath -Force

# powershell-yaml may be absent in the test session; shim ConvertFrom-Yaml so the
# present-file cases can mock it in module scope.
$script:yamlShimmed = $false
if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
    function global:ConvertFrom-Yaml {
        param([Parameter(ValueFromPipeline)]$InputObject, [switch]$Ordered)
        process { $null = $InputObject; $null = $Ordered }
    }
    $script:yamlShimmed = $true
}

# --- REGION: https://yuruna.link/42d69dfa-0015
function Get-FileAst {
    param([string]$Path)
    return Get-YurunaTestFileAst -Path $Path
}
function Get-CommandInvocation {
    param($Ast, [string]$Name)
    $wanted = $Name
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $wanted
    }, $true))
}
function Get-FunctionDefCount {
    param($Ast, [string]$Name)
    $wanted = $Name
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $wanted
    }, $true)).Count
}
function Test-CallHasSwitch {
    param($Call, [string]$SwitchName)
    $sw = $SwitchName
    @($Call.CommandElements | Where-Object {
        $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq $sw
    }).Count -gt 0
}
function Test-AnyExtentMatch {
    param($Nodes, [string]$Pattern)
    $p = $Pattern
    @($Nodes | Where-Object { $_.Extent.Text -match $p }).Count -gt 0
}

}

Describe 'Test-YurunaPoolConfigurationFile enforces required vs optional configuration files' {
    BeforeAll { $script:GateFileDir = New-YurunaTestTempDir -Prefix 'pool-gate-file' }
    AfterAll { Remove-YurunaTestTempDir $script:GateFileDir }
    It 'FAILS a required file that is absent (pools.yml must not read as success)' {
        $missing = Join-Path $script:GateFileDir 'nope-required.yml'
        Test-YurunaPoolConfigurationFile -Path $missing -SchemaName 'pools.schema.yml' -Label 'pools.yml' -Required -WarningAction SilentlyContinue | Should -Be $false
    }
    It 'SKIPs (passes) an optional file that is absent' {
        $missing = Join-Path $script:GateFileDir 'nope-optional.yml'
        Test-YurunaPoolConfigurationFile -Path $missing -SchemaName 'guests.compatibility.schema.yml' -Label 'guests.compatibility.yml' | Should -Be $true
    }
    It 'PASSes a present, schema-valid file' {
        $tmp = Join-Path $script:GateFileDir 'yes.yml'
        Set-Content -LiteralPath $tmp -Value 'schemaVersion: 1'
        try {
            Mock -ModuleName Test.PoolAdmin ConvertFrom-Yaml { @{ schemaVersion = 1 } }
            Mock -ModuleName Test.PoolAdmin Test-YurunaPoolDocValid { @{ Ok = $true; Errors = @() } }
            Test-YurunaPoolConfigurationFile -Path $tmp -SchemaName 'pools.schema.yml' -Label 'pools.yml' -Required | Should -Be $true
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    It 'FAILs a present file that is schema-invalid' {
        $tmp = Join-Path $script:GateFileDir 'bad.yml'
        Set-Content -LiteralPath $tmp -Value 'schemaVersion: 1'
        try {
            Mock -ModuleName Test.PoolAdmin ConvertFrom-Yaml { @{ schemaVersion = 1 } }
            Mock -ModuleName Test.PoolAdmin Test-YurunaPoolDocValid { @{ Ok = $false; Errors = @('pools[0].poolId required') } }
            Test-YurunaPoolConfigurationFile -Path $tmp -SchemaName 'pools.schema.yml' -Label 'pools.yml' -Required -WarningAction SilentlyContinue | Should -Be $false
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    It 'FAILs a present file that will not parse as YAML' {
        $tmp = Join-Path $script:GateFileDir 'unparse.yml'
        Set-Content -LiteralPath $tmp -Value ': not yaml'
        try {
            Mock -ModuleName Test.PoolAdmin ConvertFrom-Yaml { throw 'bad yaml' }
            Test-YurunaPoolConfigurationFile -Path $tmp -SchemaName 'pools.schema.yml' -Label 'pools.yml' -Required -WarningAction SilentlyContinue | Should -Be $false
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Invoke-PoolAdminGitWithRetry survives a transient failure within a bounded budget' {
    It 'returns 0 and calls git once when the first attempt succeeds (no retry, no sleep)' {
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGit { 0 }
        Mock -ModuleName Test.PoolAdmin Start-Sleep { }
        $rc = & (Get-Module Test.PoolAdmin) {
            param($Budget, $Delay)
            Invoke-PoolAdminGitWithRetry -ArgumentList @('-C', 'x', 'fetch', '--quiet', 'origin') -Label 'git fetch' -BudgetSeconds $Budget -DelaySeconds $Delay
        } 30 1
        $rc | Should -Be 0
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGit -Times 1 -Exactly -Scope It
        Should -Invoke -ModuleName Test.PoolAdmin Start-Sleep -Times 0 -Exactly -Scope It
    }
    It 'retries a transient failure and returns 0 once the next attempt succeeds' {
        $saved = Save-YurunaTestEnvironment -Name 'POOLADMIN_GIT_ATTEMPTS'
        $env:POOLADMIN_GIT_ATTEMPTS = '0'
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGit {
            $n = [int]$env:POOLADMIN_GIT_ATTEMPTS + 1
            $env:POOLADMIN_GIT_ATTEMPTS = "$n"
            if ($n -lt 2) { 128 } else { 0 }
        }
        Mock -ModuleName Test.PoolAdmin Start-Sleep { }
        try {
            $rc = & (Get-Module Test.PoolAdmin) {
                param($Budget, $Delay)
                Invoke-PoolAdminGitWithRetry -ArgumentList @('-C', 'x', 'push', '--quiet', 'origin', 'HEAD:main') -Label 'git push' -BudgetSeconds $Budget -DelaySeconds $Delay
            } 30 1
            $rc | Should -Be 0
            Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGit -Times 2 -Exactly -Scope It
            Should -Invoke -ModuleName Test.PoolAdmin Start-Sleep -Times 1 -Exactly -Scope It
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
    It 'gives up with the failing exit code once the wall-clock budget is spent (bounded, real backoff)' {
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGit { 128 }
        $rc = & (Get-Module Test.PoolAdmin) {
            param($Budget, $Delay)
            Invoke-PoolAdminGitWithRetry -ArgumentList @('clone', '--quiet', 'url', 'dir') -Label 'git clone' -BudgetSeconds $Budget -DelaySeconds $Delay
        } 2 1
        $rc | Should -Be 128
        # >=2 attempts proves it retried; the test returning at all proves the
        # deadline bounds the loop (a budget-blind retry would spin forever).
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGit -Times 2 -Scope It
    }
}

Describe 'CI gate marks pools.yml required and admin git ops route through retry (AST)' {
    It 'Test-PoolConfiguration.ps1 defines no local configuration-file validator (delegates to the module)' {
        (Get-FunctionDefCount -Ast (Get-FileAst $script:poolConfigurationPs1) -Name 'Test-OneConfigurationFile') | Should -Be 0
    }
    It 'Test-PoolConfiguration.ps1 marks exactly the pools.yml check -Required' {
        $calls = Get-CommandInvocation -Ast (Get-FileAst $script:poolConfigurationPs1) -Name 'Test-YurunaPoolConfigurationFile'
        $calls.Count | Should -BeGreaterOrEqual 2
        $required = @($calls | Where-Object { Test-CallHasSwitch -Call $_ -SwitchName 'Required' })
        $required.Count | Should -Be 1
        $required[0].Extent.Text | Should -Match 'pools\.yml'
    }
    It 'Test.PoolAdmin.psm1 routes ONLY the network ops (fetch/clone/push) through the retry wrapper' {
        $ast = Get-FileAst $adminPath
        (Get-FunctionDefCount -Ast $ast -Name 'Invoke-PoolAdminGitWithRetry') | Should -BeGreaterOrEqual 1
        $wrapped = Get-CommandInvocation -Ast $ast -Name 'Invoke-PoolAdminGitWithRetry'
        $direct  = Get-CommandInvocation -Ast $ast -Name 'Invoke-PoolSyncGit'
        $wrapped.Count | Should -BeGreaterOrEqual 3
        # Idempotent network ops retry; local ops must NOT (a retry there cannot clear
        # a real repo-state error and would only mask it). Assert op identities, not a
        # bare count, so wrapping a local op or unwrapping a network op is caught.
        foreach ($op in 'fetch', 'clone', 'push') {
            (Test-AnyExtentMatch -Nodes $wrapped -Pattern "'$op'") | Should -Be $true
            (Test-AnyExtentMatch -Nodes $direct  -Pattern "'$op'") | Should -Be $false
        }
        # merge-base + rebase are LOCAL ops: retrying a rebase could re-enter a
        # half-applied rebase, so they must stay direct like add/commit/reset/diff.
        foreach ($op in 'add', 'commit', 'reset', 'diff', 'merge-base', 'rebase') {
            (Test-AnyExtentMatch -Nodes $direct  -Pattern "'$op'") | Should -Be $true
            (Test-AnyExtentMatch -Nodes $wrapped -Pattern "'$op'") | Should -Be $false
        }
    }
    It 'Test.PoolAdmin.psm1 runs git only through the bounded, prompt-proof wrappers' {
        # A raw git call has no time bound, can stop at a credential prompt, and its exit
        # code is easy to drop, which reports a store as created after git refused its
        # settings or its seed.
        @(Get-CommandInvocation -Ast (Get-FileAst $adminPath) -Name 'git').Count | Should -Be 0
    }
    It 'no pool module writes a safe.directory exception into a git configuration' {
        # A store owned by another account is named as safe on each command line only. A
        # configuration entry would outlive the command and trust that path for every
        # later git call on the machine; a wildcard would trust every repository.
        foreach ($path in $adminPath, $syncPath) {
            $text = Get-Content -Raw -LiteralPath $path
            $text | Should -Not -Match '--global|--system' -Because "$path never writes git's global or system configuration"
            $text | Should -Not -Match 'safe\.directory\s*=\s*\*' -Because "$path never trusts every repository"
        }
    }
    It 'every push and clone of the admin clone carries the store''s ownership exception' {
        # A path store owned by another account refuses a clone or a push that does not
        # name it as safe, so each call site must pass the per-store arguments.
        $ast = Get-FileAst $adminPath
        $wrapped = Get-CommandInvocation -Ast $ast -Name 'Invoke-PoolAdminGitWithRetry'
        $pushes = @($wrapped | Where-Object { $_.Extent.Text -match "'push'" })
        $clones = @($wrapped | Where-Object { $_.Extent.Text -match "'clone'" })
        $pushes.Count | Should -BeGreaterOrEqual 2
        $clones.Count | Should -BeGreaterOrEqual 1
        foreach ($call in $pushes) { $call.Extent.Text | Should -Match '\$pushArguments' }
        foreach ($call in $clones) { $call.Extent.Text | Should -Match '\$storeArguments\.Clone' }
    }
}

Describe 'Open-YurunaPoolConfiguration reads a store url the way git does' {
    AfterAll { Unlock-YurunaPoolConfigurationClone -All }
    It 'clones an ssh host alias written as <Url> unchanged, with no store exception' -ForEach @(
        @{ Url = 'nas:pool-configuration.git' }
        @{ Url = 'nas:/srv/pool-configuration.git' }
    ) {
        # git reads host:path as an ssh remote whenever the colon comes before any slash, so
        # a Host alias from ~/.ssh/config is a store on another machine, not a drive.
        Mock -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry { 0 }
        $r = Open-YurunaPoolConfiguration -ConfigurationGitUrl $Url -ConfigurationDir (Join-Path $TestDrive 'alias-clone') -Confirm:$false
        $r.Ok | Should -Be $true -Because $r.Error
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry -Times 1 -Exactly -Scope It -ParameterFilter {
            ($ArgumentList -join '|') -ceq "clone|--quiet|$Url|$(Join-Path $TestDrive 'alias-clone')"
        }
    }
    It 'refuses a store on a drive this session does not have at once, before any clone' {
        # A mapped drive belongs to the session that mapped it; naming the drive at once
        # beats a clone that is retried for its whole budget.
        $used = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name.ToUpperInvariant() })
        if ($IsWindows) { $used += @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() }) }
        $letter = @([char[]]'QRSTUVWJKLMNOP' | Where-Object { "$_" -notin $used })[0]
        Mock -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry { 0 }
        $r = Open-YurunaPoolConfiguration -ConfigurationGitUrl "${letter}:\pool-configuration.git" -ConfigurationDir (Join-Path $TestDrive 'drive-clone') -Confirm:$false
        $r.Ok | Should -Be $false
        $r.Error | Should -Match "'$letter'"
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry -Times 0 -Exactly -Scope It
    }
}

Describe 'Open-YurunaPoolConfiguration refuses to reset --hard over unpushed local commits' {
    # Open takes a lock file beside the clone; Windows will not delete the drive while it is open.
    AfterAll { Unlock-YurunaPoolConfigurationClone -All }
    It 'returns Ok=$false and does NOT reset when the clone is local-ahead (merge-base --is-ancestor = 1)' {
        Mock -ModuleName Test.PoolAdmin Test-Path { param($LiteralPath) $LiteralPath -notlike '*rebase-*' }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry { 0 }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGit { if ($ArgumentList -contains 'merge-base') { 1 } else { 0 } }
        $r = Open-YurunaPoolConfiguration -ConfigurationGitUrl 'https://example/configuration' -ConfigurationDir 'TestDrive:\configuration' -Confirm:$false
        $r.Ok | Should -Be $false
        $r.Error | Should -Match 'refusing to reset'
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGit -Scope It -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains 'reset' }
    }
    It 'proceeds with the reset when HEAD is contained in FETCH_HEAD (merge-base = 0)' {
        Mock -ModuleName Test.PoolAdmin Test-Path { param($LiteralPath) $LiteralPath -notlike '*rebase-*' }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry { 0 }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGit { 0 }
        $r = Open-YurunaPoolConfiguration -ConfigurationGitUrl 'https://example/configuration' -ConfigurationDir 'TestDrive:\configuration' -Confirm:$false
        $r.Ok | Should -Be $true
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGit -Scope It -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains 'reset' }
    }
    It 'returns Ok=$false and does NOT reset when a rebase is in progress (mid-rebase clone)' {
        Mock -ModuleName Test.PoolAdmin Test-Path { $true }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry { 0 }
        Mock -ModuleName Test.PoolAdmin Invoke-PoolSyncGit { 0 }
        $r = Open-YurunaPoolConfiguration -ConfigurationGitUrl 'https://example/configuration' -ConfigurationDir 'TestDrive:\configuration' -Confirm:$false
        $r.Ok | Should -Be $false
        $r.Error | Should -Match 'unfinished rebase'
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolSyncGit -Scope It -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains 'reset' }
    }
}

Describe 'An existing configuration clone must match the requested configurationRepositoryUrl' {
    BeforeAll {
        $script:originRoot = New-YurunaTestTempDir -Prefix 'poolorigin'
        $script:originClone = Join-Path $script:originRoot 'clone'
        New-Item -ItemType Directory -Path $script:originClone -Force | Out-Null
        & git -C $script:originClone init --quiet 2>&1 | Out-Null
        & git -C $script:originClone remote add origin 'https://example.test/org/configuration-one.git' 2>&1 | Out-Null
    }
    AfterAll {
        Unlock-YurunaPoolConfigurationClone -All
        Remove-YurunaTestTempDir $script:originRoot
    }
    It 'accepts the same URL despite case, a .git suffix or a trailing slash' {
        (Test-PoolConfigurationCloneOrigin -Path $script:originClone -Url 'HTTPS://example.test/org/configuration-one/') | Should -BeTrue
    }
    It 'reports a different URL as a mismatch' {
        (Test-PoolConfigurationCloneOrigin -Path $script:originClone -Url 'https://example.test/org/configuration-two.git') | Should -BeFalse
    }
    It 'does not judge a path that is not a repository' {
        (Test-PoolConfigurationCloneOrigin -Path (Join-Path $script:originRoot 'absent') -Url 'https://example.test/x.git') | Should -BeTrue
    }
    It 'makes Open-YurunaPoolConfiguration refuse a clone whose origin is another URL, before any fetch' {
        Mock -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry { 0 }
        $r = Open-YurunaPoolConfiguration -ConfigurationGitUrl 'https://example.test/org/configuration-two.git' -ConfigurationDir $script:originClone -Confirm:$false
        $r.Ok | Should -BeFalse
        $r.Error | Should -Match 'different origin'
        Should -Invoke -ModuleName Test.PoolAdmin Invoke-PoolAdminGitWithRetry -Scope It -Times 0 -Exactly
    }
    It 'repoints the runner cache clone at the configured URL before it fetches' {
        Mock -ModuleName Test.PoolSync Invoke-PoolSyncGit { 0 }
        Mock -ModuleName Test.PoolSync Write-YurunaPoolState { $true }
        Mock -ModuleName Test.PoolSync Write-YurunaPoolManifest { $true }
        $shimmed = $false
        if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) { function global:ConvertFrom-Yaml { }; $shimmed = $true }
        try {
            $cfg = @{ pool = @{ enabled = $true; configurationRepositoryUrl = 'https://example.test/org/configuration-two.git'; localClonePath = $script:originClone; pullTimeoutSeconds = 5 } }
            $null = Sync-YurunaPoolConfiguration -Config $cfg -HostID '42none000000000000000000000000'
            Should -Invoke -ModuleName Test.PoolSync Invoke-PoolSyncGit -Scope It -Times 1 -Exactly -ParameterFilter { ($ArgumentList -contains 'set-url') -and ($ArgumentList -contains 'https://example.test/org/configuration-two.git') }
        } finally { if ($shimmed) { Remove-Item function:\ConvertFrom-Yaml -Force -ErrorAction SilentlyContinue } }
    }
}
Describe 'Open-YurunaPoolConfiguration keeps concurrent admin commands out of one admin clone' {
    BeforeAll {
        $modules = Split-Path -Parent $PSCommandPath
        $script:lockAdmin = Join-Path $modules 'Test.PoolAdmin.psm1'
        $script:lockSync = Join-Path $modules 'Test.PoolSync.psm1'
        $script:lockRoot = New-YurunaTestTempDir -Prefix 'poollock'
        # A real bare store with one commit, so a clone has something to fetch.
        $script:lockStore = Join-Path $script:lockRoot 'store.git'
        $seed = Join-Path $script:lockRoot 'seed'
        & git init --quiet --bare --initial-branch=main $script:lockStore 2>&1 | Out-Null
        & git clone --quiet $script:lockStore $seed 2>&1 | Out-Null
        Set-Content -LiteralPath (Join-Path $seed 'pools.yml') -Value 'schemaVersion: 4' -Encoding ascii
        Set-YurunaTestGitIdentity -Path $seed
        & git -C $seed add -A 2>&1 | Out-Null
        & git -C $seed commit --quiet -m seed 2>&1 | Out-Null
        & git -C $seed push --quiet origin HEAD:main 2>&1 | Out-Null

        function Start-LockChild {
            # One admin command is one process, so the tests use real ones.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test helper: starts short-lived child processes that touch only the suite temp directory.')]
            [CmdletBinding()]
            [OutputType([hashtable])]
            param([Parameter(Mandatory)][string]$Body, [string[]]$ArgumentList = @())
            $file = Join-Path $script:lockRoot ('child-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
            $header = "param(`$Dir, `$Signal)`nImport-Module '$($script:lockSync)' -Force`nImport-Module '$($script:lockAdmin)' -Force`n"
            Set-Content -LiteralPath $file -Value ($header + $Body) -Encoding utf8NoBOM
            $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -ID $PID).Path)
            foreach ($a in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $file) + $ArgumentList) { $psi.ArgumentList.Add($a) }
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $process = [System.Diagnostics.Process]::Start($psi)
            return @{ Process = $process; Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync() }
        }
    }
    AfterAll {
        Unlock-YurunaPoolConfigurationClone -All
        Remove-YurunaTestTempDir $script:lockRoot
    }

    It 'lets six processes open one clone that does not exist yet, and every one succeeds' {
        $dir = Join-Path $script:lockRoot 'first-use'
        $open = "`$r = Open-YurunaPoolConfiguration -ConfigurationGitUrl '$($script:lockStore)' -ConfigurationDir `$Dir -Confirm:`$false`n" +
            "'{0}|{1}' -f `$r.Ok, `$r.Error`nStart-Sleep -Milliseconds 300"
        $children = 1..6 | ForEach-Object { Start-LockChild -Body $open -ArgumentList @('-Dir', $dir) }
        $results = foreach ($c in $children) {
            if (-not $c.Process.WaitForExit(120000)) { $c.Process.Kill($true); 'timed out' } else { $c.Out.GetAwaiter().GetResult().Trim() }
        }
        $results | Should -HaveCount 6
        @($results | Where-Object { $_ -ne 'True|' }) | Should -HaveCount 0 -Because ("every opener must succeed; got: " + ($results -join ' ; '))
        (& git -C $dir log --format=%s) | Should -Be 'seed'
    }

    It 'makes a second process wait while one holds the clone, then let it in' {
        $dir = Join-Path $script:lockRoot 'held'
        $held = Join-Path $script:lockRoot 'held.signal'
        $release = Join-Path $script:lockRoot 'held.release'
        $holder = Start-LockChild -ArgumentList @('-Dir', $dir, '-Signal', $held) -Body (
            "`$null = Lock-YurunaPoolConfigurationClone -ConfigurationDir `$Dir`nSet-Content -LiteralPath `$Signal -Value held`n" +
            "`$end = [DateTime]::UtcNow.AddSeconds(60)`nwhile (-not (Test-Path -LiteralPath '$release') -and [DateTime]::UtcNow -lt `$end) { Start-Sleep -Milliseconds 100 }")
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(60)
            while (-not (Test-Path -LiteralPath $held) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
            Test-Path -LiteralPath $held | Should -BeTrue -Because 'the holder must take the lock first'

            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $refused = Lock-YurunaPoolConfigurationClone -ConfigurationDir $dir -WaitSeconds 1
            $clock.Stop()
            $refused.Ok | Should -BeFalse
            $refused.Error | Should -Match 'another pool admin command'
            $clock.Elapsed.TotalSeconds | Should -BeGreaterOrEqual 0.9 -Because 'it waits for the holder before it gives up'

            Set-Content -LiteralPath $release -Value go
            $holder.Process.WaitForExit(60000) | Should -BeTrue
            (Lock-YurunaPoolConfigurationClone -ConfigurationDir $dir -WaitSeconds 30).Ok | Should -BeTrue
        } finally {
            if (-not $holder.Process.HasExited) { $holder.Process.Kill($true) }
            Unlock-YurunaPoolConfigurationClone -ConfigurationDir $dir
        }
    }

    It 'is re-entrant within one process and frees the clone when it is unlocked' {
        $dir = Join-Path $script:lockRoot 'reentrant'
        (Lock-YurunaPoolConfigurationClone -ConfigurationDir $dir -WaitSeconds 1).Ok | Should -BeTrue
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        (Lock-YurunaPoolConfigurationClone -ConfigurationDir $dir -WaitSeconds 30).Ok | Should -BeTrue
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 5 -Because 'a second lock by the holder itself must not wait'
        Unlock-YurunaPoolConfigurationClone -ConfigurationDir $dir
        # Released: an exclusive open of the lock file now succeeds.
        $probe = [System.IO.FileStream]::new("$dir.lock", [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $probe.Dispose()
    }

    It 'does not put the lock inside the clone, where git add -A would stage it' {
        $dir = Join-Path $script:lockRoot 'beside'
        (Lock-YurunaPoolConfigurationClone -ConfigurationDir $dir -WaitSeconds 1).Ok | Should -BeTrue
        Test-Path -LiteralPath "$dir.lock" | Should -BeTrue
        Test-Path -LiteralPath $dir | Should -BeFalse -Because 'locking must not create the clone directory itself'
        Unlock-YurunaPoolConfigurationClone -ConfigurationDir $dir
    }

    It 'skips a lock it cannot create instead of failing the command' -Skip:($IsWindows) {
        $readOnly = Join-Path $script:lockRoot 'read-only'
        New-Item -ItemType Directory -Path $readOnly -Force | Out-Null
        & chmod 555 $readOnly
        try {
            (Lock-YurunaPoolConfigurationClone -ConfigurationDir (Join-Path $readOnly 'clone') -WaitSeconds 1).Ok | Should -BeTrue
        } finally { & chmod 755 $readOnly }
    }
}

# Drop the portability shim so it does not leak into a later suite sharing this session.
AfterAll { if ($script:yamlShimmed) { Remove-Item -LiteralPath Function:global:ConvertFrom-Yaml -Force -ErrorAction SilentlyContinue } }
