<#PSScriptInfo
.VERSION 2026.12.18
.GUID 427bf883-f57a-449e-98af-a9cec3b9704c
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna setup answer-file round-trip pester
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
# Pester supplies Describe/It/Should here. Without it every one of those calls
# raises CommandNotFoundException, the engine keeps going, and the file reaches
# its end and exits 0 -- so a harness that shells this out records a PASS for a
# suite that executed no assertion at all. A test that cannot run must say so in
# its exit code; silence that reads as success is worse than no test.
BeforeAll {
if (-not (Get-Command -Name Describe -ErrorAction SilentlyContinue)) {
    Write-Error ("Pester is not available, so this suite cannot run. Install it with " +
                 "'Install-Module Pester -Scope CurrentUser', then re-run with " +
                 "Invoke-Pester -Path '$PSCommandPath'.")
    exit 1
}

<#
.SYNOPSIS
    Pester coverage for install/Invoke-YurunaSetup.ps1's answer-file round trip: the document
    the writer emits has to be a document the reader accepts, and the key set the
    writer emits has to be the key set the reader reads.
.DESCRIPTION
    An answer file is the only artifact Invoke-YurunaSetup.ps1 produces for another machine,
    and it advertises itself as such in the closing output. Nothing held the
    writer and the reader to one schema, and the file the writer emitted for a
    local-storage run carried the exact value the reader refuses.

    The two functions are lifted out of the script by AST rather than by running
    it: Invoke-YurunaSetup.ps1 is an orchestrator that changes the machine, and none of that
    is needed to check a schema.

    Throw-based assertions for Pester 5+.
    Run with:  Invoke-Pester -Path framework/runner/modules/Test.SetupAnswerFile.Tests.ps1
#>

$here     = Split-Path -Parent $PSCommandPath
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
$setupPs1 = Join-Path $repoRoot 'install/Invoke-YurunaSetup.ps1'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
# The lifted writer takes the same configuration lock and records the same
# previous version as the setup entry point.
Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1') -Global -DisableNameChecking

# The script's own definitions, dot-sourced into this session. Anything that
# drifts in Invoke-YurunaSetup.ps1 drifts here on the next run, which is the point.
$parseErrors = $null
$setupAst = [System.Management.Automation.Language.Parser]::ParseFile($setupPs1, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw "Parse errors in ${setupPs1}: $($parseErrors[0].Message)" }
foreach ($wanted in @('New-SetupAnswerDocument', 'Get-SetupAnswerError', 'Set-SetupProjectUrl')) {
    $definition = @($setupAst.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $wanted
    }, $true)) | Select-Object -First 1
    if (-not $definition) { throw "$wanted is not defined in $setupPs1" }
    . ([scriptblock]::Create($definition.Extent.Text))
}

# Invoke-YurunaSetup.ps1's console and log writers, replaced so the lifted function's report
# can be read back from the information stream: the console line is what the
# operator sees during the run, the log line is what a failure is diagnosed from.
function Write-SetupMessage { param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '') Write-Information "console: $Message" }
function Write-SetupDetail  { param([Parameter(Position = 0)][AllowEmptyString()][string]$Message = '') Write-Information "log: $Message" }

# A test.config.yml with the comments a line-level edit has to keep.
function New-SetupConfigFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: writes one file into a throwaway directory the calling It block deletes.')]
    [CmdletBinding()] [OutputType([string])]
    param([string]$Directory, [string]$ProjectUrl)
    $path = Join-Path $Directory 'test.config.yml'
    Set-Content -LiteralPath $path -Value @(
        '# Repositories under test; comments are most of this file''s documentation.'
        'repositories:'
        '  frameworkUrl: https://github.com/alissonsol/yuruna'
        "  projectUrl: $ProjectUrl"
        'hostService:'
        '  port: 8080'
    )
    return $path
}

# 'setup.type' etc. -- the flattened paths, so a document and a set of
# Get-Answer calls can be compared as the same kind of thing.
function Get-DocumentKeyPath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Document, [string]$Prefix = '')
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $Document.Keys) {
        $path = if ($Prefix) { "$Prefix.$key" } else { "$key" }
        if ($Document[$key] -is [System.Collections.IDictionary]) {
            foreach ($child in (Get-DocumentKeyPath -Document $Document[$key] -Prefix $path)) { $paths.Add($child) }
        } else {
            $paths.Add($path)
        }
    }
    return $paths.ToArray()
}

# Every literal path Invoke-YurunaSetup.ps1 asks the answer file for.
function Get-ReaderKeyPath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Ast)
    $calls = @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-Answer'
    }, $true))
    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($call in $calls) {
        foreach ($element in $call.CommandElements) {
            if ($element -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $element.Value -ne 'Get-Answer') {
                if (-not $paths.Contains($element.Value)) { $paths.Add($element.Value) }
            }
        }
    }
    return $paths.ToArray()
}

# Read and warned about rather than honored: an older file may still carry it,
# and the run says so instead of silently ignoring a key the operator wrote.
$script:obsoleteReaderKey = @('lab.createDefaultPool')

# Another process holds the config's write lock, keeps the bytes it read, and
# writes them back with one edit before releasing. A writer that does not wait
# for the lock loses its own change to that write.
$script:LockModule = Join-Path $here 'Test.SingleFlightLock.psm1'
function Start-ConfigLockHolderJob {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '',
        Justification = 'The arguments arrive through -ArgumentList into the job param() block; the analyzer does not follow that path.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: starts a disposable lock holder against a throwaway temp config.')]
    param([string]$ConfigPath, [string]$ReadyPath, [string]$Find, [string]$Replace, [int]$HoldSeconds)
    return Start-Job -ScriptBlock {
        param([string]$LockModule, [string]$ConfigPath, [string]$ReadyPath, [string]$Find, [string]$Replace, [int]$HoldSeconds)
        Import-Module $LockModule -DisableNameChecking
        $lock = Enter-YurunaSingleFlightLock -Path ([IO.Path]::GetFullPath($ConfigPath) + '.lock') -WaitMilliseconds 0
        if (-not $lock.Held) { return "lock not held: $($lock.Reason)" }
        try {
            $edited = [IO.File]::ReadAllText($ConfigPath).Replace($Find, $Replace)
            [IO.File]::WriteAllText($ReadyPath, 'held')
            Start-Sleep -Seconds $HoldSeconds
            [IO.File]::WriteAllText($ConfigPath, $edited)
            return $edited
        } finally { Exit-YurunaSingleFlightLock -Lock $lock }
    } -ArgumentList $script:LockModule, $ConfigPath, $ReadyPath, $Find, $Replace, $HoldSeconds
}
function Wait-ConfigLockHolderReady {
    param($Job, [string]$ReadyPath)
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $ReadyPath)) {
        if ($Job.State -notin @('NotStarted', 'Running')) { throw "the lock holder ended before taking the lock: $(($Job | Receive-Job) -join "`n")" }
        if ([DateTime]::UtcNow -gt $deadline) { throw 'the lock holder did not take the lock within 60 s' }
        Start-Sleep -Milliseconds 100
    }
}

}

Describe 'the answer document the writer emits' {
    It 'carries exactly the keys the reader asks the file for' {
        $doc = New-SetupAnswerDocument -SetupType 'lab' -RunTests $true -ProjectUrl 'https://example.invalid/p' `
            -StorageKind 'nas' -LocalRoot '/srv/yuruna' -NetworkPath '//ypool-nas/work/yuruna.pool' `
            -NetworkUser 'yuruna-pool' -StashNetworkPath '//ystash-nas/work/yuruna.stash' `
            -StashNetworkUser 'yuruna-stash' -OnFailure 'local' -LabName 'workshop'
        $worker = New-SetupAnswerDocument -SetupType 'worker' -RunTests $true -SyzygyAddress 'http://192.0.2.42/'
        $written = @((Get-DocumentKeyPath -Document $doc) + (Get-DocumentKeyPath -Document $worker)) | Sort-Object -Unique
        $read    = @(Get-ReaderKeyPath -Ast $setupAst | Where-Object { $_ -notin $script:obsoleteReaderKey }) | Sort-Object
        Assert-Equal -Expected ($read -join ', ') -Actual ($written -join ', ') -Because 'the writer and the reader must agree on the key set'
    }
    It 'writes a reusable worker answer with no local-storage answers or retirement consent' {
        $doc = New-SetupAnswerDocument -SetupType 'worker' -RunTests $true -SyzygyAddress 'http://192.0.2.42/'
        Assert-StringEqual 'http://192.0.2.42/' $doc.syzygy.address
        Assert-Equal $false $doc.syzygy.retireLocalServices
        Assert-True (-not $doc.Contains('storage'))
        Assert-Equal 0 @(Get-SetupAnswerError -SetupType 'worker' -SyzygyAddress $doc.syzygy.address -RetireLocalServices $doc.syzygy.retireLocalServices).Count
    }
    It 'requires the worker address and a real boolean for unattended retirement' {
        Assert-Match 'syzygy.address' ((Get-SetupAnswerError -SetupType 'worker') -join '; ')
        Assert-Match 'syzygy.retireLocalServices' ((Get-SetupAnswerError -SetupType 'worker' -SyzygyAddress 'http://192.0.2.42/' -RetireLocalServices 'false') -join '; ')
    }
    It 'omits the lab section for a standalone setup' {
        $doc = New-SetupAnswerDocument -SetupType 'standalone' -RunTests $false -StorageKind 'local' `
            -LocalRoot '/srv/yuruna' -OnFailure 'stop'
        Assert-True (-not $doc.Contains('lab')) 'a standalone answer file has no lab section'
    }
    It 'round-trips distinct pool and stash NAS coordinates without carrying credentials' {
        $doc = New-SetupAnswerDocument -SetupType 'standalone' -RunTests $false -StorageKind 'nas' `
            -NetworkPath '//pool.example/custom-pool' -NetworkUser 'operator-pool' `
            -StashNetworkPath '//stash.example/archive' -StashNetworkUser 'operator-stash' -OnFailure 'stop'
        Assert-StringEqual '//pool.example/custom-pool' $doc.storage.networkPath 'pool coordinates survive'
        Assert-StringEqual 'operator-pool' $doc.storage.networkUser 'pool account survives'
        Assert-StringEqual '//stash.example/archive' $doc.storage.stashStorageNetworkPath 'stash coordinates survive independently'
        Assert-StringEqual 'operator-stash' $doc.storage.stashStorageSmbAccount 'stash account survives independently'
        Assert-Equal 0 @((Get-DocumentKeyPath -Document $doc) | Where-Object { $_ -match '(?i)password|credential|secret' }).Count 'answer files contain no credentials'
    }
}


Describe 'a document the writer emits is one the validator accepts' {
    It 'round-trips every (setup.type, storage.kind, storage.onFailure) combination' {
        $roundTripCase = @(
            @{ Type = 'standalone'; Kind = 'local'; OnFailure = 'stop';  Root = '/srv/yuruna'; Path = '';  User = '';  Lab = '' }
            @{ Type = 'standalone'; Kind = 'local'; OnFailure = 'local'; Root = '/srv/yuruna'; Path = '';  User = '';  Lab = '' }
            @{ Type = 'standalone'; Kind = 'none';  OnFailure = 'stop';  Root = '';            Path = '';  User = '';  Lab = '' }
            @{ Type = 'standalone'; Kind = 'nas';   OnFailure = 'stop';  Root = '';            Path = '//ypool-nas/work/yuruna.pool'; User = 'yuruna-pool'; Lab = '' }
            @{ Type = 'standalone'; Kind = 'nas';   OnFailure = 'local'; Root = '/srv/yuruna'; Path = '//ypool-nas/work/yuruna.pool'; User = 'yuruna-pool'; Lab = '' }
            @{ Type = 'lab';        Kind = 'local'; OnFailure = 'stop';  Root = '/srv/yuruna'; Path = '';  User = '';  Lab = 'workshop' }
            @{ Type = 'lab';        Kind = 'nas';   OnFailure = 'local'; Root = '/srv/yuruna'; Path = '//ypool-nas/work/yuruna.pool'; User = 'yuruna-pool'; Lab = 'workshop' }
        )
        Assert-Equal 7 $roundTripCase.Count 'all supported combinations are exercised'
        foreach ($case in $roundTripCase) {
            $doc = New-SetupAnswerDocument -SetupType $case.Type -RunTests $true -ProjectUrl '' `
                -StorageKind $case.Kind -LocalRoot $case.Root -NetworkPath $case.Path `
                -NetworkUser $case.User -StashNetworkPath $(if ($case.Kind -eq 'nas') { '//ystash-nas/work/yuruna.stash' } else { '' }) `
                -StashNetworkUser $(if ($case.Kind -eq 'nas') { 'yuruna-stash' } else { '' }) -OnFailure $case.OnFailure -LabName $case.Lab
            $problems = @(Get-SetupAnswerError -SetupType $doc.setup.type -StorageKind $doc.storage.kind `
                -LocalRoot $doc.storage.localRoot -NetworkPath $doc.storage.networkPath `
                -NetworkUser $doc.storage.networkUser -OnFailure $doc.storage.onFailure `
                -StashNetworkPath $doc.storage.stashStorageNetworkPath -StashNetworkUser $doc.storage.stashStorageSmbAccount `
                -LabName $(if ($doc.Contains('lab')) { $doc.lab.name } else { '' }))
            Assert-Equal -Expected 0 -Actual $problems.Count -Because ("the writer emitted a document its own reader rejects for " +
                "$($case.Type)/$($case.Kind)/onFailure $($case.OnFailure): $($problems -join '; ')")
        }
    }
}

Describe 'the validator refuses what an unattended run cannot finish' {
    It 'rejects kind local with an empty localRoot' {
        # The one pairing where an emitted file is worse than no file at all: a
        # blank root is what a run that never resolved one has to serialize, and
        # it is also the value the reader refuses. Caught here, the writer is
        # forced to warn; missed, the file is advertised for the next machine and
        # that machine stops at the storage step.
        $doc = New-SetupAnswerDocument -SetupType 'standalone' -RunTests $true -StorageKind 'local' `
            -LocalRoot '' -OnFailure 'stop'
        $problems = @(Get-SetupAnswerError -SetupType $doc.setup.type -StorageKind $doc.storage.kind `
            -LocalRoot $doc.storage.localRoot -OnFailure $doc.storage.onFailure)
        Assert-Equal -Expected 1 -Actual $problems.Count -Because 'exactly one problem, naming storage.localRoot'
        Assert-True ($problems[0] -like '*storage.localRoot*') "the message must name the key: $($problems[0])"
    }
    It 'rejects a lab with no storage' {
        $problems = @(Get-SetupAnswerError -SetupType 'lab' -StorageKind 'none' -OnFailure 'stop' -LabName 'workshop')
        Assert-True (@($problems | Where-Object { $_ -like "*'none' is not valid for a lab*" }).Count -eq 1) 'a lab needs shared storage'
    }
    It 'rejects a lab with no name' {
        $problems = @(Get-SetupAnswerError -SetupType 'lab' -StorageKind 'local' -LocalRoot '/srv/yuruna' -OnFailure 'stop')
        Assert-True (@($problems | Where-Object { $_ -like '*lab.name*' }).Count -eq 1) 'a lab needs a name'
    }
    It 'rejects nas with a missing account' {
        $problems = @(Get-SetupAnswerError -SetupType 'standalone' -StorageKind 'nas' `
            -NetworkPath '//ypool-nas/work/yuruna.pool' -NetworkUser '' `
            -StashNetworkPath '//ystash-nas/work/yuruna.stash' -StashNetworkUser 'yuruna-stash' -OnFailure 'stop')
        Assert-True (@($problems | Where-Object { $_ -like '*networkUser*' }).Count -eq 1) 'a NAS needs both keys'
    }
    It 'rejects unknown kind and onFailure values, naming each key' {
        $problems = @(Get-SetupAnswerError -SetupType 'standalone' -StorageKind 'cloud' -OnFailure 'maybe')
        Assert-Equal -Expected 2 -Actual $problems.Count -Because 'one problem per bad key'
        Assert-True (@($problems | Where-Object { $_ -like '*storage.kind*' }).Count -eq 1) 'names storage.kind'
        Assert-True (@($problems | Where-Object { $_ -like '*storage.onFailure*' }).Count -eq 1) 'names storage.onFailure'
    }
    It 'accepts a NAS run with no localRoot' {
        # A NAS that mounts never needs the key, so requiring it up front would
        # refuse a run that was going to be fine.
        $problems = @(Get-SetupAnswerError -SetupType 'standalone' -StorageKind 'nas' `
            -NetworkPath '//ypool-nas/work/yuruna.pool' -NetworkUser 'yuruna-pool' `
            -StashNetworkPath '//ystash-nas/work/yuruna.stash' -StashNetworkUser 'yuruna-stash' -OnFailure 'local')
        Assert-Equal -Expected 0 -Actual $problems.Count -Because 'the fallback carries its own check at the point it is reached'
    }
    It 'rejects incomplete resolved stash coordinates before a NAS run changes the machine' {
        $problems = @(Get-SetupAnswerError -SetupType 'standalone' -StorageKind 'nas' `
            -NetworkPath '//ypool-nas/work/yuruna.pool' -NetworkUser 'yuruna-pool' `
            -StashNetworkPath '//ystash-nas/work/yuruna.stash' -StashNetworkUser '' -OnFailure 'stop')
        Assert-Equal 1 $problems.Count 'the unresolved stash account is the only problem'
        Assert-True ($problems[0] -match 'storage.stashStorageSmbAccount') 'the error names the missing stash answer'
    }
}

Describe 'projectUrl in test.config.yml across setup runs' {
    # An operator who points projectUrl at their own project repository and
    # re-runs setup without an answer file must find it untouched. A setup that
    # replaces it with the built-in default while printing only the new value
    # sends the cycles that follow to the wrong project with every check green,
    # so the console line for a real replacement names both values.
    It 'keeps a project URL the operator set when setup runs again with its built-in default' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $cfg = New-SetupConfigFile -Directory $d -ProjectUrl 'file:///Users/operator/git/amisad.dev'
            $before = Get-Content -Raw -LiteralPath $cfg
            $report = $null
            $r = Set-SetupProjectUrl -ConfigPath $cfg -ProjectUrl 'https://github.com/alissonsol/yuruna-project' -InformationVariable report
            Assert-Equal -Expected 'kept' -Actual $r.Outcome -Because 'the default never replaces a value already there'
            Assert-Equal -Expected 'file:///Users/operator/git/amisad.dev' -Actual $r.Current -Because 'the operator value stands'
            Assert-StringEqual -Expected $before -Actual (Get-Content -Raw -LiteralPath $cfg) -Because 'the file was not rewritten'
            $lines = @($report | ForEach-Object { "$($_.MessageData)" })
            Assert-Equal -Expected 1 -Actual @($lines | Where-Object { $_ -match '^log: projectUrl kept as file:///Users/operator/git/amisad\.dev ' }).Count -Because 'the log says what was kept and how to change it'
            Assert-Equal -Expected 0 -Actual @($lines | Where-Object { $_ -match '->' }).Count -Because 'nothing was replaced, so no replacement is reported'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'reports previous -> new on the console when an answer file replaces the operator value' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $cfg = New-SetupConfigFile -Directory $d -ProjectUrl 'file:///Users/operator/git/amisad.dev'
            $report = $null
            $r = Set-SetupProjectUrl -ConfigPath $cfg -ProjectUrl 'https://example/other-project' -FromAnswerFile -WarningVariable report -WarningAction SilentlyContinue
            Assert-Equal -Expected 'replaced' -Actual $r.Outcome -Because 'a value the operator supplied for this run wins'
            Assert-Equal -Expected 'file:///Users/operator/git/amisad.dev' -Actual $r.Previous -Because 'previous value returned'
            $after = @(Get-Content -LiteralPath $cfg)
            Assert-Equal -Expected '  projectUrl: https://example/other-project' -Actual $after[3] -Because 'the line was replaced in place'
            Assert-Equal -Expected '# Repositories under test; comments are most of this file''s documentation.' -Actual $after[0] -Because 'comments survive the edit'
            $console = @($report | ForEach-Object Message)
            Assert-Equal -Expected 1 -Actual $console.Count -Because 'a replacement reaches the operator console'
            Assert-Match 'repositories\.projectUrl: file:///Users/operator/git/amisad\.dev -> https://example/other-project' $console[0] 'the line names both values'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'reports an answer-file replacement while the previous configuration is still on disk' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $script:projectUrlReportPath = New-SetupConfigFile -Directory $d -ProjectUrl 'file:///Users/operator/git/amisad.dev'
            $before = [IO.File]::ReadAllText($script:projectUrlReportPath)
            $script:projectUrlContentsAtReport = $null
            $script:projectUrlReplacementReport = $null
            Mock Write-Warning -ModuleName Yuruna.Configuration {
                param([string]$Message)
                $script:projectUrlContentsAtReport = [IO.File]::ReadAllText($script:projectUrlReportPath)
                $script:projectUrlReplacementReport = $Message
            }
            $r = Set-SetupProjectUrl -ConfigPath $script:projectUrlReportPath -ProjectUrl 'https://example/other-project' -FromAnswerFile
            Assert-Equal 'replaced' $r.Outcome 'the explicit answer replaces the operator value'
            Assert-StringEqual $before $script:projectUrlContentsAtReport 'the operator sees the replacement before the file changes'
            Assert-Match 'repositories\.projectUrl: file:///Users/operator/git/amisad\.dev -> https://example/other-project ' $script:projectUrlReplacementReport 'the report names both values'
            Assert-True (([IO.File]::ReadAllText($script:projectUrlReportPath)) -match 'projectUrl: https://example/other-project') 'the replacement lands after the report'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'fills a blank key with the default and says it was blank' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $cfg = New-SetupConfigFile -Directory $d -ProjectUrl '""'
            $report = $null
            $r = Set-SetupProjectUrl -ConfigPath $cfg -ProjectUrl 'https://github.com/alissonsol/yuruna-project' -InformationVariable report
            Assert-Equal -Expected 'filled' -Actual $r.Outcome -Because 'the default fills a blank'
            Assert-Equal -Expected '  projectUrl: https://github.com/alissonsol/yuruna-project' -Actual @(Get-Content -LiteralPath $cfg)[3] -Because 'blank replaced on disk'
            $lines = @($report | ForEach-Object { "$($_.MessageData)" })
            Assert-Equal -Expected 1 -Actual @($lines | Where-Object { $_ -eq 'log: projectUrl: (blank) -> https://github.com/alissonsol/yuruna-project' }).Count -Because 'the log records that nothing was lost'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'leaves the file alone when the answer file names the value already there' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $cfg = New-SetupConfigFile -Directory $d -ProjectUrl 'https://example/other-project'
            $before = Get-Content -Raw -LiteralPath $cfg
            $r = Set-SetupProjectUrl -ConfigPath $cfg -ProjectUrl 'https://example/other-project' -FromAnswerFile -InformationAction SilentlyContinue
            Assert-Equal -Expected 'kept' -Actual $r.Outcome -Because 'same value, nothing to replace'
            Assert-StringEqual -Expected $before -Actual (Get-Content -Raw -LiteralPath $cfg) -Because 'the file was not rewritten'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'refuses a file with no projectUrl key instead of guessing where to add one' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $cfg = Join-Path $d 'test.config.yml'
            Set-Content -LiteralPath $cfg -Value @('repositories:', '  frameworkUrl: https://github.com/alissonsol/yuruna')
            Assert-Throw { Set-SetupProjectUrl -ConfigPath $cfg -ProjectUrl 'https://example/p' -InformationAction SilentlyContinue } 'no projectUrl key found' 'a missing key is an error, not a silent no-op'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'replaces the URL in the file as another process left it while waiting for the config lock, and versions what it replaces' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-url'
        try {
            $cfg = New-SetupConfigFile -Directory $d -ProjectUrl 'file:///Users/operator/git/amisad.dev'
            $ready = Join-Path $d 'holder.ready'
            $job = Start-ConfigLockHolderJob -ConfigPath $cfg -ReadyPath $ready -Find 'port: 8080' -Replace 'port: 8081' -HoldSeconds 4
            try {
                Wait-ConfigLockHolderReady -Job $job -ReadyPath $ready
                $watch = [Diagnostics.Stopwatch]::StartNew()
                $r = Set-SetupProjectUrl -ConfigPath $cfg -ProjectUrl 'https://example/other-project' -FromAnswerFile -InformationAction SilentlyContinue
                $watch.Stop()
                $edited = [string]($job | Wait-Job -Timeout 60 | Receive-Job)
            } finally { $job | Remove-Job -Force -ErrorAction SilentlyContinue }
            Assert-Equal -Expected 'replaced' -Actual $r.Outcome -Because 'a value the operator supplied for this run wins'
            Assert-True ($watch.Elapsed.TotalSeconds -ge 3) "the writer waited for the lock holder (took $($watch.Elapsed.TotalSeconds) s)"
            $after = @(Get-Content -LiteralPath $cfg)
            Assert-Equal -Expected '  projectUrl: https://example/other-project' -Actual $after[3] -Because 'this writer''s change landed'
            Assert-Equal -Expected '  port: 8081' -Actual $after[5] -Because 'the other process''s edit survives'
            $entries = @(Get-YurunaConfigHistory -ID test-config -Path $cfg -RepoRoot $repoRoot |
                    Where-Object Writer -CEQ 'setup-project-url')
            Assert-Equal -Expected 1 -Actual $entries.Count -Because 'one previous version under the writer''s name'
            Assert-StringEqual -Expected $edited -Actual ([IO.File]::ReadAllText($entries[0].Path)) -Because 'the entry holds the bytes read after the holder released the lock'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# The worker step of Invoke-YurunaSetup.ps1, run from its region with its helpers as
# stand-ins: the join is answered, and the console, the warnings and the exit
# code are collected instead of reaching the host.
Describe 'the answer file a Syzygy worker run writes' {
    BeforeAll {
        $source = [IO.File]::ReadAllText($setupPs1)
        $start = $source.IndexOf("# --- REGION: 4b. Join an existing Syzygy lab -- worker`n", [StringComparison]::Ordinal)
        $end = if ($start -ge 0) { $source.IndexOf('# --- REGION: 5. Storage', $start, [StringComparison]::Ordinal) } else { -1 }
        if ($start -lt 0 -or $end -le $start) { throw 'Invoke-YurunaSetup.ps1 no longer frames the worker step between two region markers' }
        $script:WorkerRegion = $source.Substring($start, $end - $start)

        function Invoke-WorkerRegion {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables are the inputs read by the dot-sourced worker region.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'RepoRoot is read by the dot-sourced worker region.')]
            param([Parameter(Mandatory)][string]$RepoRoot, [string[]]$Failed = @(), [bool]$EnableAutomation = $true)
            $out = [System.Collections.Generic.List[string]]::new()
            $WhatIfPreference = $false
            $isWorker = $true; $AnswerFile = ''; $setupType = 'worker'; $runTests = $true
            $syzygyAddress = 'http://192.0.2.42/'; $syzygyLab = 'workshop'; $retireLocalServices = $false
            $Script:Failed = $Failed
            $Script:Warned = @()
            function Invoke-SetupStep { param([string]$Name, [switch]$Critical, [scriptblock]$Action) $null = $Name, $Critical; & $Action }
            function Join-YurunaSyzygy {
                $out.Add('join')
                [pscustomobject]@{ PoolID = 'default'; Added = $false }
            }
            function Invoke-SetupFinalCheck {
                param([bool]$RunTests, [bool]$ExpectStorageConfigured)
                if ($Script:Failed.Count -eq 0) { $out.Add("final-checks|${RunTests}|${ExpectStorageConfigured}") }
                return ($RunTests -and $EnableAutomation)
            }
            function Write-SetupRunnerHandoff {
                param([bool]$AutomationEnabled)
                $out.Add("handoff|${AutomationEnabled}")
            }
            function Format-YurunaOperatorMessage {
                param([string]$Key, [hashtable]$Arguments = @{})
                return ((@('MSG', $Key) + @($Arguments.Keys | Sort-Object | ForEach-Object { "$_=$($Arguments[$_])" })) -join '|')
            }
            function Import-YamlModule { Import-Module powershell-yaml -ErrorAction Stop }
            function Write-SetupMessage { param([AllowEmptyString()][string]$Message) $out.Add("console|$Message") }
            function Write-SetupWarning { param([string]$Message) $out.Add("warning|$Message") }
            function Write-SetupReport { $out.Add('report') }
            function Exit-Setup { param([int]$Code) $out.Add("exit|$Code"); throw 'exit-setup' }
            try { . ([scriptblock]::Create($script:WorkerRegion)) } catch { if ("$_" -ne 'exit-setup') { throw } }
            return $out.ToArray()
        }
    }

    It 'replaces the answer file an earlier run left with the answers this run used' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-worker'
        try {
            $answerOut = Get-YurunaConfigPath -ID 'setup-answers:worker' -RepoRoot $d
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $answerOut) -Force
            Set-Content -LiteralPath $answerOut -Value @('setup:', '  type: worker', 'syzygy:', '  address: http://192.0.2.1/')
            $out = Invoke-WorkerRegion -RepoRoot $d
            $written = Get-Content -Raw -LiteralPath $answerOut | ConvertFrom-Yaml
            Assert-StringEqual -Expected 'http://192.0.2.42/' -Actual $written.syzygy.address -Because 'the file holds this run''s address, not the earlier one'
            Assert-True ($out -contains "console|MSG|automation.operator_a0ec8f6ea6d810ce|answerOut=$answerOut") ($out -join "`n")
            Assert-Equal `
                -Expected "join,final-checks|True|True,console|MSG|automation.operator_a0ec8f6ea6d810ce|answerOut=$answerOut,report,console|MSG|automation.setup_worker_complete|poolID=default,handoff|True,exit|0" `
                -Actual ($out -join ',')
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'records a declined automation choice for the next worker setup' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-worker'
        try {
            $out = Invoke-WorkerRegion -RepoRoot $d -EnableAutomation:$false
            $answerOut = Get-YurunaConfigPath -ID 'setup-answers:worker' -RepoRoot $d
            $written = Get-Content -Raw -LiteralPath $answerOut | ConvertFrom-Yaml
            Assert-Equal -Expected $false -Actual $written.setup.runTests
            Assert-True ($out -contains 'handoff|False') ($out -join "`n")
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'says the worker setup is unfinished and exits 1 when a step failed' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-setup-worker'
        try {
            $out = Invoke-WorkerRegion -RepoRoot $d -Failed @('Join the Syzygy lab at http://192.0.2.42/')
            $answerOut = Get-YurunaConfigPath -ID 'setup-answers:worker' -RepoRoot $d
            Assert-Equal `
                -Expected "join,console|MSG|automation.operator_a0ec8f6ea6d810ce|answerOut=$answerOut,report,warning|MSG|automation.setup_worker_unfinished,exit|1" `
                -Actual ($out -join ',')
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'setup reports Syzygy discovery to the operator' {
    It 'shows progress before looking up the lab the operator entered' {
        $lookup = $setupAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Get-YurunaSyzygyLab'
        }, $true)
        $discovery = $lookup.Parent
        while ($discovery -and $discovery -isnot [System.Management.Automation.Language.TryStatementAst]) {
            $discovery = $discovery.Parent
        }
        if (-not $discovery) { throw 'Could not locate the Syzygy discovery step.' }

        $events = [System.Collections.Generic.List[string]]::new()
        function Write-SetupMessage { param([string]$Message) $events.Add($Message) }
        function Import-SetupModule { param([string]$Path) $null = $Path }
        function Get-YurunaSyzygyLab { param([string]$Address) $events.Add("discover|$Address") }
        function Initialize-SetupElevation { param([string[]]$Reason, [switch]$QuestionsFollow) $null = $Reason, $QuestionsFollow; $false }
        function Get-YurunaSyzygyConversionState { param([string]$RepoRoot, [string]$HostPlatform) $null = $RepoRoot, $HostPlatform }

        $probe = [scriptblock]::Create('param($TestRoot, $syzygyAddress)' + "`n" + $discovery.Extent.Text)
        & $probe (Join-Path $repoRoot 'framework/runner') 'http://192.0.2.42/'
        Assert-Equal -Expected 'Retrieving configuration from the Syzygy lab...,discover|http://192.0.2.42/' `
            -Actual ($events -join ',')
    }
}

Describe 'the Syzygy worker completion flow' {
    BeforeAll {
        foreach ($name in @('Invoke-SetupHostConfiguration', 'Invoke-SetupConfigValidation',
                'Invoke-SetupFinalCheck', 'Write-SetupRunnerHandoff')) {
            $definition = Get-YurunaTestFunctionAst -Ast $setupAst -FunctionName $name
            if (-not $definition) { throw "$name is not defined in $setupPs1" }
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        function Invoke-SetupCompletionFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
                Justification = 'The lifted setup functions read their inputs through the fixture scope.')]
            param(
                [bool]$Approve = $true,
                [switch]$Unattended,
                [switch]$Preview,
                [switch]$FailedValidation,
                [switch]$UnmetHostCondition,
                [switch]$ElevatedChild,
                [switch]$MissingTransports
            )

            $events = [System.Collections.Generic.List[string]]::new()
            $fixtureApproval = $Approve
            $fixtureValidationPassed = -not $FailedValidation
            $fixtureHostSettingsExit = if ($UnmetHostCondition) { 2 } else { 0 }
            $fixtureWarnings = @(if ($MissingTransports) { 'transports.yml missing -- this host sends no notifications.' })
            $previousLocation = (Get-Location).Path
            $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_NONINTERACTIVE'
            $setupEnvironment = @{ NonInteractive = '0' }
            $TestRoot = Join-Path $repoRoot 'framework/runner'
            $ConfigPath = Join-Path $TestDrive 'test.config.yml'
            $AnswerFile = if ($Unattended) { 'fixture-answers.yml' } else { '' }
            $ReportRunnerReady = [bool]$ElevatedChild
            $WhatIfPreference = [bool]$Preview
            $Script:Unattended = [bool]$Unattended
            $Script:Failed = [System.Collections.Generic.List[string]]::new()
            $Script:Warned = [System.Collections.Generic.List[string]]::new()
            $Script:LogFile = Join-Path $TestDrive 'setup.log'
            $Script:RunnerReadyExitCode = 3

            function Format-YurunaOperatorMessage { param([string]$Key) $Key }
            function Read-Choice {
                param([string]$Question, [hashtable[]]$Option, [bool]$Default, [string]$ConfigKey)
                $null = $ConfigKey
                $events.Add('prompt')
                Assert-True ($Question -ne '') 'the prompt names the operation'
                Assert-Equal -Expected '0' -Actual $env:YURUNA_NONINTERACTIVE
                Assert-Equal -Expected $false -Actual $Default
                Assert-Equal -Expected 'automation.prompt_yes,automation.prompt_no' -Actual ($Option.Label -join ',')
                return $fixtureApproval
            }
            function Invoke-SetupStep {
                param([string]$Name, [scriptblock]$Action)
                if ($WhatIfPreference) {
                    $events.Add("planned|$Name")
                    return $false
                }
                try { & $Action; return $true } catch { $Script:Failed.Add($_.Exception.Message); return $false }
            }
            function Import-SetupModule { param([string]$Path) $null = $Path }
            function ConvertTo-PlainLogText { param([string]$Text) $Text }
            function Add-SkippedStep { param([string]$Description) $events.Add("skipped|$Description") }
            function Get-SetupHostAutomationCondition { param([string[]]$OutputLine) $null = $OutputLine; 'Host controller is not ready' }
            function Add-UnmetCondition { param([string]$Reason) $Script:Warned.Add($Reason) }
            function Write-SetupLogLine { param([string]$Level, [string]$Message) $null = $Level, $Message }
            function Write-SetupWarning { param([string]$Message) $events.Add("warning|$Message") }
            function Write-SetupMessage { param([AllowEmptyString()][string]$Message) $events.Add("console|$Message") }
            function Exit-Setup {
                param([int]$Code)
                $events.Add("exit|$Code")
                throw 'fixture-exit-setup'
            }
            function Invoke-RepoScript {
                param([string]$Path, [string[]]$Arguments, [switch]$TolerateFailure, [ref]$CapturedOutput)
                $null = $TolerateFailure, $CapturedOutput
                $events.Add("child|$([IO.Path]::GetFileName($Path))|$($Arguments -contains '-SkipPoolStorage')|$env:YURUNA_NONINTERACTIVE")
                return $fixtureHostSettingsExit
            }
            function Invoke-PreCycleConfigCheck {
                param([string]$TestRoot, [string]$ConfigPath, [string]$CallerName, [switch]$ExpectStorageConfigured)
                $null = $TestRoot, $ConfigPath, $CallerName
                $events.Add("validate|$([bool]$ExpectStorageConfigured)|$env:YURUNA_NONINTERACTIVE")
                return @{
                    passed = $fixtureValidationPassed; skipped = $false; exitCode = [int](-not $fixtureValidationPassed)
                    lines = @(); failureLines = @(); warningLines = $fixtureWarnings
                }
            }

            try {
                $env:YURUNA_NONINTERACTIVE = '1'
                $enabled = Invoke-SetupFinalCheck -RunTests $true -ExpectStorageConfigured $true
                try { Write-SetupRunnerHandoff -AutomationEnabled $enabled }
                catch { if ("$_" -ne 'fixture-exit-setup') { throw } }
                return [pscustomobject]@{
                    Events = $events.ToArray(); Failures = $Script:Failed.ToArray(); Warnings = $Script:Warned.ToArray(); Enabled = $enabled
                    Location = (Get-Location).Path; InitialLocation = $previousLocation; OperateRoot = (Join-Path $repoRoot 'operate')
                }
            } finally {
                Restore-YurunaTestEnvironment -Saved $savedEnvironment
                Set-Location -LiteralPath $previousLocation
            }
        }
    }

    It 'asks the operator, applies host settings, validates, and starts the runner from the operate directory' {
        $run = Invoke-SetupCompletionFixture
        Assert-Equal -Expected $true -Actual $run.Enabled
        Assert-Equal -Expected 'prompt,console|Enabling test automation...,child|Enable-TestAutomation.ps1|True|1,validate|True|1' `
            -Actual (($run.Events | Select-Object -First 4) -join ',')
        Assert-Equal -Expected $run.OperateRoot -Actual $run.Location
        Assert-True (($run.Events -join "`n") -match '(?m)^console\|.*pwsh -NoProfile -File \./Start-RunnerConsole\.ps1$') ($run.Events -join "`n")
    }

    It 'validates even when the operator declines and omits the runner handoff' {
        $run = Invoke-SetupCompletionFixture -Approve:$false
        Assert-Equal -Expected $false -Actual $run.Enabled
        Assert-Equal -Expected 'prompt,skipped|Configure host settings (automation declined or disabled),validate|True|1' -Actual (($run.Events | Where-Object { $_ -notlike 'console|*' }) -join ',')
        Assert-Equal -Expected $run.InitialLocation -Actual $run.Location
        Assert-True (($run.Events -join "`n") -notmatch 'Start-RunnerConsole\.ps1') 'the run must not advertise the runner'
    }

    It 'shows the missing transports warning once even when validation passes' {
        $run = Invoke-SetupCompletionFixture -MissingTransports
        Assert-Equal -Expected 1 -Actual @($run.Events | Where-Object { $_ -eq 'warning|transports.yml missing -- this host sends no notifications.' }).Count
        Assert-Equal -Expected 0 -Actual $run.Failures.Count
        Assert-Equal -Expected $run.OperateRoot -Actual $run.Location
    }

    It 'leaves the operator in the original folder if validation fails' {
        $run = Invoke-SetupCompletionFixture -FailedValidation
        Assert-Equal -Expected 1 -Actual $run.Failures.Count
        Assert-True ($run.Failures[0] -match 'Test-RunnerConfig.*exit 1') $run.Failures[0]
        Assert-Equal -Expected $run.InitialLocation -Actual $run.Location
        Assert-True (($run.Events -join "`n") -notmatch 'Start-RunnerConsole\.ps1') 'the run must not advertise the runner'
    }

    It 'withholds the handoff when automation reports an unmet host condition' {
        $run = Invoke-SetupCompletionFixture -UnmetHostCondition
        Assert-Equal -Expected 1 -Actual $run.Warnings.Count
        Assert-Equal -Expected 'prompt,console|Enabling test automation...,child|Enable-TestAutomation.ps1|True|1,validate|True|1' -Actual ($run.Events -join ',')
        Assert-Equal -Expected $run.InitialLocation -Actual $run.Location
    }

    It 'honors unattended automation without a prompt or shell handoff' {
        $run = Invoke-SetupCompletionFixture -Unattended
        Assert-Equal -Expected 'child|Enable-TestAutomation.ps1|True|1,validate|True|1' -Actual (($run.Events | Where-Object { $_ -notlike 'console|*' }) -join ',')
        Assert-Equal -Expected $run.InitialLocation -Actual $run.Location
    }

    It 'signals the parent shell to make the runner handoff after elevated setup' {
        $run = Invoke-SetupCompletionFixture -ElevatedChild
        Assert-Equal -Expected 'prompt,console|Enabling test automation...,child|Enable-TestAutomation.ps1|True|1,validate|True|1,exit|3' -Actual ($run.Events -join ',')
        Assert-Equal -Expected $run.InitialLocation -Actual $run.Location
    }

    It 'plans both checks without running them or changing location in a preview' {
        $run = Invoke-SetupCompletionFixture -Preview
        Assert-Equal -Expected 2 -Actual @($run.Events | Where-Object { $_ -like 'planned|*' }).Count
        Assert-Equal -Expected 0 -Actual @($run.Events | Where-Object { $_ -match '^(prompt|console\||child\||validate\|)' }).Count
        Assert-Equal -Expected $run.InitialLocation -Actual $run.Location
    }
}
