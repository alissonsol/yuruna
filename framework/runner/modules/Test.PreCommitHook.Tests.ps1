<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42cf4f7f-3c33-488c-8cc6-1cb70b8f8836
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test git hook pre-commit pester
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
    Run the real commit hook in synthetic repositories whose tools are stubs,
    and hold it to the order of its passes and to what each one may block.
.DESCRIPTION
    The hook is the one gate every commit meets, and it runs from the working
    tree, so a broken edit to it aborts the very commit that carries it. Each
    case builds a repository under TestDrive with a byte copy of the hook and
    stub tools that record how they were called; the stubs answer the way the
    real tools do on the paths the hook reads.

    Run: Invoke-Pester -Path framework/runner/modules/Test.PreCommitHook.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
$script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
$script:Hook = Join-Path $script:RepoRoot 'framework/tools/githooks/pre-commit'
$script:SavedEnvironment = Save-YurunaTestEnvironment -Name 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'YURUNA_TRANSLATE', 'YURUNA_HOOK_TEST_LOG'
# The user's global git configuration (signing, hooks, autocrlf) must not
# reach the fixture repositories.
$script:EmptyGitConfig = Join-Path $TestDrive 'empty-gitconfig'
[IO.File]::WriteAllText($script:EmptyGitConfig, '')
$env:GIT_CONFIG_GLOBAL = $script:EmptyGitConfig
$env:GIT_CONFIG_NOSYSTEM = '1'
$env:YURUNA_TRANSLATE = $null
# Reuse the shared helper's initial settings without repeating its Git process
# starts. Every case receives ordinary independent files, never shared objects.
$script:FixtureTemplate = Join-Path $TestDrive 'unborn-git-template'
$null = New-YurunaTestGitRepository -Path $script:FixtureTemplate
# The drafter is private; its path is assembled so this public file never
# names it as one string.
$script:DrafterRelative = 'dev-only' + '/' + 'New-Translation.ps1'

function Write-FixtureFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only inside TestDrive.')]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text, [switch]$Executable)
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
    if ($Executable -and -not $IsWindows) { [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode]493) }
}

function Invoke-FixtureGit {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string[]]$Argument)
    return @(Invoke-YurunaTestGit -Path $Repository -Argument $Argument)
}

function Initialize-FixtureRepository {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Copies only a pristine fixture repository into TestDrive.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [switch]$AddExisting)
    [void][IO.Directory]::CreateDirectory($Path)
    Copy-Item -LiteralPath (Join-Path $script:FixtureTemplate '.git') -Destination (Join-Path $Path '.git') -Recurse
    $null = Invoke-FixtureGit -Repository $Path -Argument @('config', 'core.hooksPath', (Join-Path $Path '.git/yuruna-no-hooks'))
    if ($AddExisting) {
        $null = Invoke-FixtureGit -Repository $Path -Argument @('add', '-A')
        $null = Invoke-FixtureGit -Repository $Path -Argument @('commit', '--quiet', '--allow-empty', '-m', 'seed')
    }
}

# A stub records its name and arguments, then does what its behavior says. The
# hook starts its read-only gates together, so each record is appended under an
# exclusive open, which another stub's append waits out instead of interleaving.
function Get-StubText {
    param([Parameter(Mandatory)][string]$Name, [string]$Behavior = 'exit 0')
    return @"
`$record = [ordered]@{ tool = '$Name'; args = @(`$args | ForEach-Object { [string]`$_ }) }
`$line = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject `$record -Compress) + "``n")
for (`$try = 0; `$try -lt 250; `$try++) {
    try {
        `$log = [IO.File]::Open(`$env:YURUNA_HOOK_TEST_LOG, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { `$log.Write(`$line, 0, `$line.Length) } finally { `$log.Dispose() }
        break
    } catch [IO.IOException] { Start-Sleep -Milliseconds 20 }
}
`$root = Split-Path -Parent `$PSScriptRoot
if ('$Name' -ne 'New-Translation') { `$root = Split-Path -Parent `$root }
`$base = Split-Path -Parent `$root
$Behavior
"@
}

function New-HookRepository {
    <#
    .SYNOPSIS
        A committed repository with the real hook, stub tools and a clean
        project checkout beside it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates disposable repositories under TestDrive.')]
    param([Parameter(Mandatory)][string]$Name, [string]$Drafter, [switch]$PrivateRunner)
    $base = Join-Path $TestDrive $Name
    $root = Join-Path $base 'yuruna'
    $project = Join-Path $base 'yuruna-project'
    [void][IO.Directory]::CreateDirectory($root)
    $hook = Join-Path $root 'framework/tools/githooks/pre-commit'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $hook))
    [IO.File]::Copy($script:Hook, $hook)
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($hook, [IO.UnixFileMode]493) }
    # SBOM generator tests cover content; these stubs isolate the other hook passes.
    Write-FixtureFile -Path (Join-Path $root 'framework/tools/Sync-Sbom.py') -Text "raise SystemExit(0)`n"
    foreach ($tool in 'Test-AsciiNoBom', 'Test-SourceMetadata', 'Update-EmbeddedCatalog', 'Test-SuiteBaseline') {
        Write-FixtureFile -Path (Join-Path $root "framework/tools/$tool.ps1") -Text (Get-StubText -Name $tool)
    }
    # The Pester 6.x answer comes from a flag file. A child pwsh cannot be shown a
    # machine without Pester 6.x: it adds the default module paths back whatever
    # PSModulePath says.
    Write-FixtureFile -Path (Join-Path $root 'framework/tools/Install-TestModule.ps1') -Text (Get-StubText -Name 'Install-TestModule' -Behavior @'
if ([IO.File]::Exists((Join-Path $base 'pester6-missing'))) { exit 1 }
exit 0
'@)
    # The compiler exits 0 when it is done, whether or not it wrote; a file
    # beside the repository replaces what it prints and stands for a refused
    # source, which exits 1.
    Write-FixtureFile -Path (Join-Path $root 'framework/tools/Build-MessageCatalog.ps1') -Text (Get-StubText -Name 'Build-MessageCatalog' -Behavior @'
$scripted = Join-Path $base 'compile-output.txt'
if ([IO.File]::Exists($scripted)) { [IO.File]::ReadAllText($scripted).TrimEnd("`n") -split "`n" | ForEach-Object { Write-Output $_ }; exit 1 }
$writes = Join-Path $base 'compile-writes.txt'
$count = 0
if ([IO.File]::Exists($writes)) {
    foreach ($relative in [IO.File]::ReadAllLines($writes)) {
        $path = Join-Path $root $relative
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
        [IO.File]::WriteAllText($path, "generated`n")
        Write-Output "WROTE  $relative"
        $count++
    }
}
Write-Output "PASS; wrote $count artifact(s)."
exit 0
'@)
    Write-FixtureFile -Path (Join-Path $root 'framework/tools/Get-TranslationInventory.ps1') -Text (Get-StubText -Name 'Get-TranslationInventory' -Behavior @'
$stale = Join-Path $base 'inventory-stale'
if ($args -contains '-Update') {
    $path = Join-Path $root 'framework/localization/manifests/domain-inventory.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
    [IO.File]::WriteAllText($path, "{ `"regenerated`": true }`n")
    if ([IO.File]::Exists($stale)) { [IO.File]::Delete($stale) }
    exit 0
}
if ([IO.File]::Exists($stale)) { Write-Output 'census: STALE'; exit 1 }
exit 0
'@)
    if ($Drafter) { Write-FixtureFile -Path (Join-Path $root $script:DrafterRelative) -Text (Get-StubText -Name 'New-Translation' -Behavior $Drafter) }
    if ($PrivateRunner) { Write-FixtureFile -Path (Join-Path $root 'dev-only/tools/Invoke-PrivateTestSuite.ps1') -Text (Get-StubText -Name 'Invoke-PrivateTestSuite') }
    Write-FixtureFile -Path (Join-Path $root 'framework/localization/catalogs/en-US/demo.json') -Text "{ `"schema`": `"yuruna.catalog/v1`", `"domain`": `"demo`", `"locale`": `"en-US`", `"messages`": {} }`n"
    Write-FixtureFile -Path (Join-Path $root 'README.md') -Text "# Fixture`n"
    Write-FixtureFile -Path (Join-Path $project 'README.md') -Text "# Project fixture`n"
    # The seed commits run with hooks pointed at the helper's empty directory;
    # only then does the root get the commit hook under test.
    foreach ($repository in $root, $project) {
        Initialize-FixtureRepository -Path $repository -AddExisting
    }
    $null = Invoke-FixtureGit -Repository $root -Argument @('config', 'core.hooksPath', 'framework/tools/githooks')
    return @{ Base = $base; Root = $root; Project = $project; Log = (Join-Path $base 'tool-calls.jsonl') }
}

function Set-EnglishCatalog {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Edits only a fixture repository under TestDrive.')]
    param([Parameter(Mandatory)][hashtable]$Fixture, [string]$Key = 'demo.fresh')
    Write-FixtureFile -Path (Join-Path $Fixture.Root 'framework/localization/catalogs/en-US/demo.json') -Text ("{ `"schema`": `"yuruna.catalog/v1`", `"domain`": `"demo`", `"locale`": `"en-US`", `"messages`": { `"$Key`": { `"message`": `"Fresh text`", `"description`": `"A fixture message.`", `"lifecycle`": `"active`" } } }`n")
    $null = Invoke-FixtureGit -Repository $Fixture.Root -Argument @('add', '--', 'framework/localization/catalogs/en-US/demo.json')
}

function Invoke-HookCommit {
    <#
    .SYNOPSIS
        Commit in the fixture as a person would, and read what the stubs recorded.
    #>
    param([Parameter(Mandatory)][hashtable]$Fixture, [string[]]$Path = @(), [hashtable]$Environment = @{}, [string[]]$Option = @())
    if ([IO.File]::Exists($Fixture.Log)) { [IO.File]::Delete($Fixture.Log) }
    $env:YURUNA_HOOK_TEST_LOG = $Fixture.Log
    $saved = Save-YurunaTestEnvironment -Name @($Environment.Keys)
    foreach ($name in $Environment.Keys) { if ($null -eq $Environment[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:$name" -Value $Environment[$name] } }
    try {
        $arguments = @('-C', $Fixture.Root, '-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'fixture change') + $Option
        if ($Path.Count) { $arguments += @('--') + $Path }
        $output = & git @arguments 2>&1 | ForEach-Object { [string]$_ }
        $code = $LASTEXITCODE
    } finally {
        Restore-YurunaTestEnvironment -Saved $saved
    }
    $calls = if ([IO.File]::Exists($Fixture.Log)) { @([IO.File]::ReadAllLines($Fixture.Log) | Where-Object { $_ } | ForEach-Object { ConvertFrom-Json -InputObject $_ }) } else { @() }
    return @{ Code = $code; Text = (@($output) -join "`n"); Calls = $calls; Tools = @($calls | ForEach-Object { $_.tool }) }
}

function Get-HeadName {
    param([Parameter(Mandatory)][hashtable]$Fixture)
    return @(Invoke-FixtureGit -Repository $Fixture.Root -Argument @('ls-tree', '-r', '--name-only', 'HEAD'))
}
}

AfterAll {
    Restore-YurunaTestEnvironment -Saved $script:SavedEnvironment
}

Describe 'the commit hook' {

    It 'disables shared startup JIT profiles in every parallel hook gate' {
        $fixture = New-HookRepository -Name 'startup-profile'
        Set-EnglishCatalog -Fixture $fixture
        foreach ($name in 'Test-AsciiNoBom','Test-SourceMetadata','Build-MessageCatalog','Update-EmbeddedCatalog','Get-TranslationInventory') {
            $path = Join-Path $fixture.Root "framework/tools/$name.ps1"
            $body = [IO.File]::ReadAllText($path)
            [IO.File]::WriteAllText($path, "if (`$env:DOTNET_MultiCoreJitProfile -cne '(D)') { exit 79 }`n" + $body)
        }
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add','-A')
        $run = Invoke-HookCommit -Fixture $fixture -Environment @{ DOTNET_MultiCoreJitProfile = 'unsafe-fixture-profile' }
        $run.Code | Should -Be 0 -Because $run.Text
    }

    It 'still runs every later pass when dev-only is absent' {
        $fixture = New-HookRepository -Name 'public-mirror'
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $order = @($run.Tools | Where-Object { $_ -in 'Build-MessageCatalog', 'Update-EmbeddedCatalog', 'Get-TranslationInventory' })
        $order | Should -Be @('Build-MessageCatalog', 'Update-EmbeddedCatalog', 'Get-TranslationInventory')
        $run.Text | Should -Not -Match 'New-Translation'
        $run.Tools | Should -Not -Contain 'New-Translation'
    }

    It 'checks the staged files for source metadata, quietly, before any generator runs' {
        $fixture = New-HookRepository -Name 'metadata-order'
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $call = @($run.Calls | Where-Object { $_.tool -eq 'Test-SourceMetadata' })
        $call.Count | Should -Be 1
        @($call[0].args) | Should -Be @('-Staged', '-Quiet')
        [Array]::IndexOf($run.Tools, 'Test-SourceMetadata') | Should -BeLessThan ([Array]::IndexOf($run.Tools, 'Build-MessageCatalog'))
    }

    It 'refuses the commit when the source-metadata gate fails, before the generators spend their time' {
        $fixture = New-HookRepository -Name 'metadata-fails'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'framework/tools/Test-SourceMetadata.ps1') -Text (Get-StubText -Name 'Test-SourceMetadata' -Behavior "Write-Output 'FAIL  new.sh  [copyright]'`nexit 1")
        Set-EnglishCatalog -Fixture $fixture
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'FAIL  new\.sh  \[copyright\]'
        $run.Text | Should -Match 'source-metadata gate failed'
        $run.Text | Should -Match 'framework/tools/source-metadata\.exemptions\.json'
        $run.Tools | Should -Not -Contain 'Build-MessageCatalog'
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Be $head
    }

    It 'commits normally on a clone that has no source-metadata gate' {
        $fixture = New-HookRepository -Name 'metadata-absent'
        [IO.File]::Delete((Join-Path $fixture.Root 'framework/tools/Test-SourceMetadata.ps1'))
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Tools | Should -Not -Contain 'Test-SourceMetadata'
        $run.Tools | Should -Contain 'Build-MessageCatalog'
    }

    It 'does not start the drafter when no English catalog is staged' {
        $fixture = New-HookRepository -Name 'no-english' -Drafter 'exit 0'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Tools | Should -Not -Contain 'New-Translation'
        $run.Tools | Should -Not -Contain 'Build-MessageCatalog'
        $run.Tools | Should -Not -Contain 'Update-EmbeddedCatalog'
        $run.Tools | Should -Contain 'Get-TranslationInventory'
    }

    It 'runs both catalog generators for staged sources, generators, and generated destinations' {
        $cases = @(
            @{ Name = 'kernel'; Path = 'framework/localization/kernel/yuruna.i18n.js' }
            @{ Name = 'generator'; Path = 'framework/tools/Update-EmbeddedCatalog.ps1' }
            @{ Name = 'compiled'; Path = 'framework/localization/generated/browser/en-US.demo.js' }
            @{ Name = 'runtime'; Path = 'framework/runner/status/pt-BR.status.js' }
            @{ Name = 'go-runtime'; Path = 'framework/runner/extension/pool-control-service/server/internal/catalog/registry.go' }
        )
        foreach ($case in $cases) {
            $fixture = New-HookRepository -Name "catalog-$($case.Name)"
            $path = Join-Path $fixture.Root $case.Path
            $existing = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) } else { '' }
            $comment = if ($case.Path.EndsWith('.ps1', [StringComparison]::OrdinalIgnoreCase)) { '#' } else { '//' }
            Write-FixtureFile -Path $path -Text ($existing + "$comment fixture edit`n")
            $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', $case.Path)
            $run = Invoke-HookCommit -Fixture $fixture
            $run.Code | Should -Be 0 -Because "$($case.Path): $($run.Text)"
            $order = @($run.Tools | Where-Object { $_ -in 'Build-MessageCatalog', 'Update-EmbeddedCatalog' })
            $order | Should -Be @('Build-MessageCatalog', 'Update-EmbeddedCatalog')
        }
    }

    It 'stages a generated copy the embed removed as a deletion' {
        $fixture = New-HookRepository -Name 'embed-removes'
        $leftover = 'framework/runner/extension/pool-control-service/server/internal/catalog/ptBR_status.go'
        Write-FixtureFile -Path (Join-Path $fixture.Root $leftover) -Text "// generated`n"
        Write-FixtureFile -Path (Join-Path $fixture.Root 'framework/tools/Update-EmbeddedCatalog.ps1') -Text (Get-StubText -Name 'Update-EmbeddedCatalog' -Behavior @"
[IO.File]::Delete((Join-Path `$root '$leftover'))
Write-Output '${leftover}: removed'
exit 0
"@)
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '-A')
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('-c', 'core.hooksPath=', 'commit', '-q', '-m', 'seed a generated copy')
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Tools | Should -Contain 'Update-EmbeddedCatalog'
        Get-HeadName -Fixture $fixture | Should -Not -Contain $leftover
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('status', '--porcelain', '--', $leftover) | Should -BeNullOrEmpty
    }

    It 'runs the drafter over the supported locales, copying the English where nothing drafted, before the catalog pass' {
        $fixture = New-HookRepository -Name 'drafter-order' -Drafter 'exit 0'
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $drafter = @($run.Calls | Where-Object { $_.tool -eq 'New-Translation' })
        $drafter.Count | Should -Be 1
        @($drafter[0].args) | Should -Be @('-Staged', '-SupportedOnly', '-CopyEnglish', '-MaxRows', '0')
        [Array]::IndexOf($run.Tools, 'New-Translation') | Should -BeLessThan ([Array]::IndexOf($run.Tools, 'Build-MessageCatalog'))
    }

    It 'commits what the drafter staged' {
        $fixture = New-HookRepository -Name 'drafter-stages' -Drafter @'
$path = Join-Path $root 'framework/localization/catalogs/xx-XX/demo.json'
[void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
[IO.File]::WriteAllText($path, "{ `"schema`": `"yuruna.catalog/v1`", `"domain`": `"demo`", `"locale`": `"xx-XX`", `"messages`": {} }`n")
& git -C $root add -- framework/localization/catalogs/xx-XX/demo.json
Write-Output 'pre-commit: WARNING: machine translation drafted 1 new or changed message(s) into xx-XX and staged them; 0 flagged, 0 not written.'
exit 0
'@
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Text | Should -Match 'machine translation drafted 1'
        Get-HeadName -Fixture $fixture | Should -Contain 'framework/localization/catalogs/xx-XX/demo.json'
    }

    It 'skips the drafter when YURUNA_TRANSLATE=0' {
        $fixture = New-HookRepository -Name 'drafter-off' -Drafter 'exit 0'
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture -Environment @{ YURUNA_TRANSLATE = '0' }
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Tools | Should -Not -Contain 'New-Translation'
        $run.Tools | Should -Contain 'Build-MessageCatalog'
    }

    It 'never fails the commit when the drafter fails' {
        $fixture = New-HookRepository -Name 'drafter-fails' -Drafter "Write-Output 'boom'`nexit 1"
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Text | Should -Match 'boom'
        Get-HeadName -Fixture $fixture | Should -Contain 'framework/localization/catalogs/en-US/demo.json'
    }

    It 'keeps exactly one retired_names line and the retired-name search key unique' {
        @(Select-String -LiteralPath $script:Hook -Pattern "^retired_names='").Count | Should -Be 1
        # Assembled, so this file is not itself a hit for the hook's retired-name pass.
        @(Select-String -LiteralPath $script:Hook -SimpleMatch ('status ' + 'server|host service')).Count | Should -Be 1
    }

    It 'warns for literal retired names while ignoring shell expansion and dotted lookalikes' {
        $fixture = New-HookRepository -Name 'retired-scan'
        $configKey = 'GH_TOKEN' + ':'
        $retiredPath = 'test/New-Pool' + '.ps1'
        $lookalike = 'test/New-Poolxps1'
        $content = '${GH_TOKEN:-} ' + $configKey + "`n" + $retiredPath + "`n" + $lookalike + "`n"
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text $content
        Write-FixtureFile -Path (Join-Path $fixture.Root 'expansion.txt') -Text '${GH_TOKEN:-}'
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md', 'expansion.txt')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        @([regex]::Matches($run.Text, "retired name '$configKey'")).Count | Should -Be 1
        @([regex]::Matches($run.Text, "retired name '$([regex]::Escape($retiredPath))'")).Count | Should -Be 1
        $run.Text | Should -Not -Match 'expansion.txt'
        $run.Text | Should -Not -Match [regex]::Escape($lookalike)
    }

    It 'commits <Change> under dev-only/review.history, warning only for a rewritten line' -ForEach @(
        @{ Key = 'prose'; Change = 'a rewritten prose line'; Path = 'dev-only/review.history/2026-01.closed/report.md'
           Text = "# Closed report`n`nMeasured at version 2026.11.20.`n`nLast review: 2026.11.20`n"; Warns = $true }
        @{ Key = 'stamp'; Change = 'a new Last review stamp alone'; Path = 'dev-only/review.history/2026-01.closed/report.md'
           Text = "# Closed report`n`nMeasured at version 2026.11.18.`n`nLast review: 2026.11.20`n"; Warns = $false }
        @{ Key = 'added'; Change = 'a new record'; Path = 'dev-only/review.history/2026-02.closed/report.md'
           Text = "# New report`n`nMeasured at version 2026.11.20.`n`nLast review: 2026.11.20`n"; Warns = $false }
    ) {
        $fixture = New-HookRepository -Name "closed-record-$Key"
        $closed = 'dev-only/review.history/2026-01.closed/report.md'
        Write-FixtureFile -Path (Join-Path $fixture.Root $closed) -Text "# Closed report`n`nMeasured at version 2026.11.18.`n`nLast review: 2026.11.18`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', $closed)
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('-c', 'core.hooksPath=', 'commit', '-q', '-m', 'closed record')
        Write-FixtureFile -Path (Join-Path $fixture.Root $Path) -Text $Text
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', $Path)
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Not -Be $head
        if ($Warns) {
            $run.Text | Should -Match "WARNING: closed record\(s\) changed beyond the 'Last review:' line"
            $run.Text | Should -Match ('(?m)^  ' + [regex]::Escape($Path) + '$')
        } else {
            $run.Text | Should -Not -Match 'closed record'
        }
    }

    It 'points a stale sourceHash at retranslation without private paths' {
        $fixture = New-HookRepository -Name 'stale-hint'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'compile-output.txt') -Text ("catalogs/xx-XX/demo.json: 'demo.k' sourceHash is stale; expected " + ('0' * 64) + "`n")
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'retranslate'
        $run.Text | Should -Not -Match 'dev-only|localization-pro|Export-Localization'
    }

    # The hook read success from the summary line, so a failed run that still
    # printed one was taken for a compile that wrote.
    It 'refuses a compile that exits 1 even when its output carries a summary line' {
        $fixture = New-HookRepository -Name 'summary-not-success'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'compile-output.txt') -Text "Compiled 1 domain(s) in 1 locale(s); wrote 1 artifact(s).`n"
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'the catalog compiler failed \(exit 1\)'
    }

    It 'gives no retranslation hint for a planned locale''s warning' {
        $fixture = New-HookRepository -Name 'planned-warning'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'compile-output.txt') -Text ("WARN  catalogs/xx-XX/demo.json: 'demo.k' sourceHash is stale (planned locale; the entry is kept but not shipped)`nCatalog validation failed`n")
        Set-EnglishCatalog -Fixture $fixture
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Not -Match 'retranslate'
    }

    It 'refuses to stage in a partial commit' {
        $fixture = New-HookRepository -Name 'partial'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'compile-writes.txt') -Text "framework/localization/generated/browser/demo.js`n"
        Write-FixtureFile -Path (Join-Path $fixture.Root 'framework/localization/catalogs/en-US/demo.json') -Text "{ `"schema`": `"yuruna.catalog/v1`", `"domain`": `"demo`", `"locale`": `"en-US`", `"messages`": { `"demo.x`": { `"message`": `"X`", `"description`": `"X.`", `"lifecycle`": `"active`" } } }`n"
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture -Path @('framework/localization/catalogs/en-US/demo.json')
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'partial commit'
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Be $head
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('diff', '--cached', '--name-only') | Should -BeNullOrEmpty
    }

    It 'regenerates the census on a clean tree and stages it' {
        $fixture = New-HookRepository -Name 'census-clean'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'inventory-stale') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Text | Should -Match 'pre-commit: WARNING: automation regenerated framework/localization/manifests/domain-inventory\.json and staged it\.'
        Get-HeadName -Fixture $fixture | Should -Contain 'framework/localization/manifests/domain-inventory.json'
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('status', '--porcelain') | Should -BeNullOrEmpty
    }

    It 'still blocks the census on a dirty tree' {
        $fixture = New-HookRepository -Name 'census-dirty'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'inventory-stale') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited twice`n"
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'the translation-surface census no longer reproduces from this tree'
        $run.Text | Should -Match ([regex]::Escape('(automatic regeneration needs this checkout clean apart from the index and the project checkout clean; stage or stash the rest.)'))
        @($run.Calls | Where-Object { $_.tool -eq 'Get-TranslationInventory' -and $_.args -contains '-Update' }).Count | Should -Be 0
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Be $head
    }

    It 'still blocks the census when the project checkout is dirty' {
        $fixture = New-HookRepository -Name 'census-project-dirty'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'inventory-stale') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Project 'notes.txt') -Text "untracked`n"
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'automatic regeneration needs this checkout clean'
    }

    It 'regenerates the census in a commit -a, which exports its own index' {
        $fixture = New-HookRepository -Name 'census-commit-all'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'inventory-stale') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $run = Invoke-HookCommit -Fixture $fixture -Option @('-a')
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Text | Should -Match 'automation regenerated framework/localization/manifests/domain-inventory\.json and staged it'
        Get-HeadName -Fixture $fixture | Should -Contain 'framework/localization/manifests/domain-inventory.json'
    }

    It 'blocks the census in a commit -a when the project checkout is dirty' {
        $fixture = New-HookRepository -Name 'census-commit-all-dirty'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'inventory-stale') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Project 'README.md') -Text "# Project fixture, edited`n"
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $run = Invoke-HookCommit -Fixture $fixture -Option @('-a')
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'automatic regeneration needs this checkout clean'
    }

    It 'blocks the census in a partial commit' {
        $fixture = New-HookRepository -Name 'census-partial'
        Write-FixtureFile -Path (Join-Path $fixture.Base 'inventory-stale') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $run = Invoke-HookCommit -Fixture $fixture -Path @('README.md')
        $run.Code | Should -Be 1 -Because $run.Text
        @($run.Calls | Where-Object { $_.tool -eq 'Get-TranslationInventory' -and $_.args -contains '-Update' }).Count | Should -Be 0
    }

    It 'warns when a private test changes without its baseline' {
        $fixture = New-HookRepository -Name 'private-baseline' -PrivateRunner
        Write-FixtureFile -Path (Join-Path $fixture.Root 'dev-only/test/Test-Probe.Tests.ps1') -Text "Describe 'probe' { It 'runs' { 1 | Should -Be 1 } }`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'dev-only/test/Test-Probe.Tests.ps1')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Text | Should -Match 'WARNING: a private test file changed without re-recording'
    }

    It 'warns, without blocking, when a staged file would publish the private repository name' {
        $fixture = New-HookRepository -Name 'private-name-leak'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'dev-only/tools/Test-PrivateNameLeak.ps1') `
            -Text (Get-StubText -Name 'Test-PrivateNameLeak' -Behavior "Write-Output 'LEAK  framework/runner/modules/Test.Leaky.psm1'`nexit 1")
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Not -Be $head
        $run.Text | Should -Match 'LEAK  framework/runner/modules/Test\.Leaky\.psm1'
        $run.Text | Should -Match 'WARNING: the next release would refuse the file\(s\) above'
        $call = @($run.Calls | Where-Object { $_.tool -eq 'Test-PrivateNameLeak' })
        $call.Count | Should -Be 1
        @($call[0].args) | Should -Be @('-Quiet')
        # It runs with the read-only gates, ahead of the passes that write.
        [Array]::IndexOf($run.Tools, 'Test-PrivateNameLeak') | Should -BeLessThan ([Array]::IndexOf($run.Tools, 'Get-TranslationInventory'))
    }

    It 'says nothing about the private repository name when no staged file would publish it' {
        $fixture = New-HookRepository -Name 'private-name-clean'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'dev-only/tools/Test-PrivateNameLeak.ps1') -Text (Get-StubText -Name 'Test-PrivateNameLeak')
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Tools | Should -Contain 'Test-PrivateNameLeak'
        $run.Text | Should -Not -Match 'next release would refuse'
    }

    It 'refuses a test commit from a host without Pester 6.x, and names the install command' {
        $fixture = New-HookRepository -Name 'pester6-missing'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'framework/runner/modules/Test.Probe.Tests.ps1') -Text "Describe 'probe' { It 'runs' { 1 | Should -Be 1 } }`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'framework/runner/modules/Test.Probe.Tests.ps1')
        Write-FixtureFile -Path (Join-Path (Split-Path -Parent $fixture.Root) 'pester6-missing') -Text ''
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Not -Be 0 -Because $run.Text
        $run.Text | Should -Match 'pre-commit: Pester 6\.x is not installed, and a commit that stages a test file requires it'
        $run.Text | Should -Match 'Install-TestModule\.ps1'
        @($run.Calls | Where-Object { $_.tool -eq 'Install-TestModule' -and $_.args -contains '-Check' }).Count | Should -Be 1
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Be $head
    }

    It 'refuses a move that takes a test file out of framework/runner/modules without Pester 6.x' {
        $fixture = New-HookRepository -Name 'pester6-moved'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'framework/runner/modules/Test.Probe.Tests.ps1') -Text "Describe 'probe' { It 'runs' { 1 | Should -Be 1 } }`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'framework/runner/modules/Test.Probe.Tests.ps1')
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('-c', 'core.hooksPath=', 'commit', '-q', '-m', 'probe suite')
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('mv', 'framework/runner/modules/Test.Probe.Tests.ps1', 'probe-archive.txt')
        Write-FixtureFile -Path (Join-Path (Split-Path -Parent $fixture.Root) 'pester6-missing') -Text ''
        $head = Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Not -Be 0 -Because $run.Text
        $run.Text | Should -Match 'Pester 6\.x is not installed'
        Invoke-FixtureGit -Repository $fixture.Root -Argument @('rev-parse', 'HEAD') | Should -Be $head
    }

    It 'commits a test file when Pester 6.x is installed' {
        $fixture = New-HookRepository -Name 'pester6-installed'
        Write-FixtureFile -Path (Join-Path $fixture.Root 'framework/runner/modules/Test.Probe.Tests.ps1') -Text "Describe 'probe' { It 'runs' { 1 | Should -Be 1 } }`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'framework/runner/modules/Test.Probe.Tests.ps1')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        @($run.Calls | Where-Object { $_.tool -eq 'Install-TestModule' -and $_.args -contains '-Check' }).Count | Should -Be 1
        # The baseline gate judges the commit's index, not the working tree.
        @($run.Calls | Where-Object { $_.tool -eq 'Test-SuiteBaseline' -and $_.args -contains '-Staged' }).Count | Should -Be 1
    }

    It 'asks for Pester 6.x only when a test file is staged' {
        $fixture = New-HookRepository -Name 'pester6-not-asked'
        Write-FixtureFile -Path (Join-Path (Split-Path -Parent $fixture.Root) 'pester6-missing') -Text ''
        Write-FixtureFile -Path (Join-Path $fixture.Root 'README.md') -Text "# Fixture, edited`n"
        $null = Invoke-FixtureGit -Repository $fixture.Root -Argument @('add', '--', 'README.md')
        $run = Invoke-HookCommit -Fixture $fixture
        $run.Code | Should -Be 0 -Because $run.Text
        $run.Tools | Should -Not -Contain 'Install-TestModule'
    }

    It 'passes shellcheck' -Skip:(-not (Get-Command shellcheck -ErrorAction SilentlyContinue)) {
        $output = & shellcheck -s sh --severity=warning -- $script:Hook 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $output
    }
}

Describe 'encoding gate file discovery and bounded BOM reads' {
    BeforeAll {
        $script:EncodingSource = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/tools/Test-AsciiNoBom.ps1'
        function New-EncodingFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Creates only disposable encoding fixtures under TestDrive.')]
            param()
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Write-FixtureFile -Path (Join-Path $root 'framework/tools/Test-AsciiNoBom.ps1') -Text ([IO.File]::ReadAllText($script:EncodingSource))
            Write-FixtureFile -Path (Join-Path $root 'framework/runner/modules/Test.Prelude.psm1') -Text @'
function Get-EntryPointExitCode { param($Outcome) if ($Outcome -eq 'Ok') { 0 } else { 1 } }
Export-ModuleMember -Function Get-EntryPointExitCode
'@
            Initialize-FixtureRepository -Path $root
            return $root
        }
        function Invoke-EncodingFixture {
            param([string]$Root, [string[]]$Argument = @())
            $text = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'framework/tools/Test-AsciiNoBom.ps1') @Argument 2>&1 | Out-String
            return @{ Code = $LASTEXITCODE; Text = $text }
        }
    }

    It 'checks new and tracked <Extension> files without changing the ASCII scope' -ForEach @(
        @{ Extension = 'ps1' }, @{ Extension = 'PSM1' }, @{ Extension = 'psd1' },
        @{ Extension = 'sh' }, @{ Extension = 'bash' }, @{ Extension = 'css' },
        @{ Extension = 'json' }, @{ Extension = 'yml' }, @{ Extension = 'yaml' }
    ) {
        $root = New-EncodingFixture
        $file = Join-Path $root "nested/probe.$Extension"
        Write-FixtureFile -Path $file -Text ('ascii' + [char]0x00E9)
        $run = Invoke-EncodingFixture -Root $root -Argument @('-Quiet')
        $run.Code | Should -Be 1 -Because $run.Text
        $run.Text | Should -Match 'non-ASCII byte at offset 5'
        $null = Invoke-FixtureGit -Repository $root -Argument @('add', '-A')
        (Invoke-EncodingFixture -Root $root -Argument @('-Quiet')).Code | Should -Be 1
    }

    It 'excludes localized catalogs, unrelated types, ignored files, and absent tracked files' {
        $root = New-EncodingFixture
        $unicode = 'text' + [char]0x00E9
        Write-FixtureFile -Path (Join-Path $root 'framework/localization/catalogs/pt-BR/demo.json') -Text $unicode
        Write-FixtureFile -Path (Join-Path $root 'README.md') -Text $unicode
        Write-FixtureFile -Path (Join-Path $root '.gitignore') -Text "ignored.sh`n"
        Write-FixtureFile -Path (Join-Path $root 'ignored.sh') -Text $unicode
        Write-FixtureFile -Path (Join-Path $root 'deleted.sh') -Text $unicode
        $null = Invoke-FixtureGit -Repository $root -Argument @('add', '-A')
        Remove-Item -LiteralPath (Join-Path $root 'deleted.sh')
        $run = Invoke-EncodingFixture -Root $root -Argument @('-Quiet')
        $run.Code | Should -Be 0 -Because $run.Text
    }

    It 'checks brackets in an existing literal path' {
        $root = New-EncodingFixture
        $file = Join-Path $root 'probe[one].sh'
        Write-FixtureFile -Path $file -Text ([string][char]0x00E9)
        (Invoke-EncodingFixture -Root $root -Argument @('-Path', $file, '-Quiet')).Code | Should -Be 1
        (Invoke-EncodingFixture -Root $root -Argument @('-Quiet')).Code | Should -Be 1
    }

    It 'still resolves explicit wildcard inputs' {
        $root = New-EncodingFixture
        Write-FixtureFile -Path (Join-Path $root 'scripts/probe.sh') -Text ([string][char]0x00E9)
        (Invoke-EncodingFixture -Root $root -Argument @('-Path', (Join-Path $root 'scripts/*.sh'), '-Quiet')).Code | Should -Be 1
    }

    It 'fails when an explicit path matches nothing' {
        $root = New-EncodingFixture
        (Invoke-EncodingFixture -Root $root -Argument @('-Path', (Join-Path $root 'missing.sh'), '-Quiet')).Code | Should -Be 1
    }

    It 'detects <Label> using only the prefix' -ForEach @(
        @{ Label = 'UTF-8 BOM'; Bytes = @(239,187,191,65); Code = 1 },
        @{ Label = 'UTF-16 LE BOM'; Bytes = @(255,254); Code = 1 },
        @{ Label = 'UTF-16 BE BOM'; Bytes = @(254,255,65); Code = 1 },
        @{ Label = 'empty file'; Bytes = @(); Code = 0 },
        @{ Label = 'one-byte prefix'; Bytes = @(239); Code = 0 },
        @{ Label = 'two-byte prefix'; Bytes = @(239,187); Code = 0 },
        @{ Label = 'non-BOM Unicode'; Bytes = @(195,169,65); Code = 0 }
    ) {
        $root = New-EncodingFixture
        $file = Join-Path $root 'payload.bin'
        [IO.File]::WriteAllBytes($file, [byte[]]$Bytes)
        $run = Invoke-EncodingFixture -Root $root -Argument @('-Path', $file, '-BomOnly', '-Quiet')
        $run.Code | Should -Be $Code -Because $run.Text
    }

    It 'checks staged files in BOM-only mode without checking untracked BOMs' {
        $root = New-EncodingFixture
        $staged = Join-Path $root 'staged.txt'
        [IO.File]::WriteAllBytes($staged, [byte[]]@(195,169))
        [IO.File]::WriteAllBytes((Join-Path $root 'untracked.txt'), [byte[]]@(239,187,191))
        $null = Invoke-FixtureGit -Repository $root -Argument @('add', '--', 'staged.txt')
        (Invoke-EncodingFixture -Root $root -Argument @('-Staged', '-BomOnly', '-Quiet')).Code | Should -Be 0
        [IO.File]::WriteAllBytes($staged, [byte[]]@(239,187,191))
        $null = Invoke-FixtureGit -Repository $root -Argument @('add', '--', 'staged.txt')
        (Invoke-EncodingFixture -Root $root -Argument @('-Staged', '-BomOnly', '-Quiet')).Code | Should -Be 1
    }

    It 'allows a BOM sequence later in a large binary and closes the input stream' {
        $root = New-EncodingFixture
        $file = Join-Path $root 'payload.bin'
        $stream = [IO.File]::Create($file)
        try {
            $stream.SetLength(64MB)
            $stream.Position = 32MB
            $stream.Write([byte[]]@(239,187,191), 0, 3)
        } finally { $stream.Dispose() }
        $run = Invoke-EncodingFixture -Root $root -Argument @('-Path', $file, '-BomOnly', '-Quiet')
        $run.Code | Should -Be 0 -Because $run.Text
        $exclusive = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $exclusive.Dispose()
    }
}

Describe 'independent copied repository fixtures' {
    It 'isolates configuration, index, objects and history from another copy and the template' {
        $templateConfig = [IO.File]::ReadAllText((Join-Path $script:FixtureTemplate '.git/config'))
        $first = Join-Path $TestDrive 'isolated-first'
        $second = Join-Path $TestDrive 'isolated-second'
        foreach ($repository in $first, $second) {
            Write-FixtureFile -Path (Join-Path $repository 'README.md') -Text "seed`n"
            Initialize-FixtureRepository -Path $repository -AddExisting
            (Invoke-FixtureGit -Repository $repository -Argument @('config', 'core.hooksPath')) | Should -Be (Join-Path $repository '.git/yuruna-no-hooks')
            (Invoke-FixtureGit -Repository $repository -Argument @('var', 'GIT_AUTHOR_IDENT')) | Should -Match '^fixture <fixture@example\.invalid>'
        }
        $head = Invoke-FixtureGit -Repository $second -Argument @('rev-parse', 'HEAD')
        $index = (Get-FileHash -LiteralPath (Join-Path $second '.git/index')).Hash
        $secondConfig = [IO.File]::ReadAllText((Join-Path $second '.git/config'))
        $null = Invoke-FixtureGit -Repository $first -Argument @('config', 'fixture.ownership', 'first')
        Write-FixtureFile -Path (Join-Path $first 'README.md') -Text "only in the first fixture`n"
        $null = Invoke-FixtureGit -Repository $first -Argument @('add', '-A')
        (Invoke-FixtureGit -Repository $first -Argument @('diff', '--cached', '--name-only')) | Should -Be 'README.md'
        (Invoke-FixtureGit -Repository $second -Argument @('diff', '--cached', '--name-only')) | Should -BeNullOrEmpty
        (Get-FileHash -LiteralPath (Join-Path $second '.git/index')).Hash | Should -Be $index
        $null = Invoke-FixtureGit -Repository $first -Argument @('commit', '--quiet', '-m', 'first only')
        $changedHead = [string](Invoke-FixtureGit -Repository $first -Argument @('rev-parse', 'HEAD'))
        $changedHead | Should -Not -Be $head
        (Invoke-FixtureGit -Repository $second -Argument @('rev-parse', 'HEAD')) | Should -Be $head
        (Join-Path $second ('.git/objects/' + $changedHead.Substring(0, 2) + '/' + $changedHead.Substring(2))) | Should -Not -Exist
        [IO.File]::ReadAllText((Join-Path $second '.git/config')) | Should -BeExactly $secondConfig
        [IO.File]::ReadAllText((Join-Path $script:FixtureTemplate '.git/config')) | Should -BeExactly $templateConfig
        (Join-Path $script:FixtureTemplate '.git/index') | Should -Not -Exist
        (Join-Path $script:FixtureTemplate '.git/refs/heads/main') | Should -Not -Exist
        @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureTemplate '.git/objects') -File -Recurse).Count | Should -Be 0
    }
}
