<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42dc6e9c-5264-4b7f-9cb1-cbc552391717
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config pester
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
    Pester coverage for Test.TemplateReconciliation.psm1 (test.config.yml <-> template
    reconciliation), including the documented template merge, deprecated-
    key drop, stale-key removal, and structure-departure backup.
.DESCRIPTION
    Throw-based assertions so the file runs under Pester 5+. Run: Invoke-Pester -Path framework/runner/modules/Test.TemplateReconciliation.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Prelude.psm1')   -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1') -Force -DisableNameChecking
try { Import-Module powershell-yaml -Force -ErrorAction Stop } catch { Write-Warning "powershell-yaml unavailable; YAML tests will fail." }

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# These fixtures are declared here, at file scope, and read without a $script: qualifier.
# A Describe body is executed during test discovery and its variables are discarded before
# any It runs, and inside an It the $script: scope belongs to the test runner rather than
# to this file -- either way the fixture would reach the assertion as $null, and an empty
# template silently exercises the empty-config path instead of the one under test.
$script:MinimalTemplate = @"
vmStart:
  startTimeoutSeconds: 120
  bootDelaySeconds: 15
vmImage:
  refreshIntervalSeconds: 24
vmCommunication:
  keystrokeMechanism: GUI
cycle:
  stopOnFailure: false
  cycleDelaySeconds: 30
repositories:
  frameworkUrl: https://example/framework
"@

# The shape-guard template needs its own name: the Sync-/Update- Describes bind a $tmpl of
# their own (a template FILE path) inside their It blocks.
$script:ShapeTemplate = [ordered]@{ a = 1; node = [ordered]@{ x = 1 } }

# A template that carries the framework's default project URL, and the kind of
# value an operator puts there to test their own project. An overlay that
# replaces the second with the first while printing only the new value sends
# every later cycle to the wrong project with every check green; these fixtures
# hold the overlay to keeping the operator's value.
$script:DefaultProjectUrl  = 'https://github.com/alissonsol/yuruna-project'
$script:OperatorProjectUrl = 'file:///Users/operator/git/amisad.dev'
$script:OverlayTemplate    = $script:MinimalTemplate + "`n  projectUrl: $($script:DefaultProjectUrl)`n"

function New-TempDir {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: creates a throwaway temp directory the calling It block deletes in its finally.')]
    [CmdletBinding()] [OutputType([string])] param()
    return New-YurunaTestTempDir -Prefix 'yrn-cfgsync'
}

function Invoke-ReconciliationFixture {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$ConfigPath, [string]$TemplatePath, [string]$Writer = 'template-overlay')

    $root = Split-Path -Parent $ConfigPath
    $target = Get-YurunaConfigPath -ID test-config -RepoRoot $root -Template
    if ($PSCmdlet.ShouldProcess($target, 'Install fixture template')) {
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $target))
        [IO.File]::Copy($TemplatePath, $target, $true)
    }
    Update-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $root -Writer $Writer -Confirm:$false
}

}

Describe 'documented empty lists' {
    It 'keeps empty block and inline lists empty after repeated render and parse passes' {
        $template = "guestSequence:`n- old-guest`ninline: []"
        $config = @{ guestSequence = @(); inline = $null }
        foreach ($pass in 1..3) {
            $rendered = ConvertTo-DocumentedConfigYaml -TemplateText $template -Config $config
            $config = ConvertFrom-Yaml -Yaml $rendered -Ordered
            $config.guestSequence.Count | Should -Be 0
            $config.inline.Count | Should -Be 0
        }
    }
}

Describe 'ConvertTo-MergedHashtable' {
    It 'template shape wins, current scalars win, current-only keys dropped, template fills gaps' {
        $tmpl = [ordered]@{ a = 1; b = [ordered]@{ x = 10; y = 20 }; arr = @('t'); z = 'def' }
        $cur  = [ordered]@{ a = 99; b = [ordered]@{ x = 11; orphan = 'drop' }; arr = @('c1','c2'); extra = 'drop' }
        $m = ConvertTo-MergedHashtable -Template $tmpl -Current $cur
        Assert-Equal -Expected 99 -Actual $m.a -Because 'current scalar wins'
        Assert-Equal -Expected 11 -Actual $m.b.x -Because 'current nested scalar wins'
        Assert-Equal -Expected 20 -Actual $m.b.y -Because 'template fills missing nested'
        Assert-Equal -Expected 'def' -Actual $m.z -Because 'template fills missing top-level'
        Assert-Equal -Expected 2 -Actual $m.arr.Count -Because 'current array value wins'
        Assert-True (-not $m.b.Contains('orphan')) 'nested current-only key dropped'
        Assert-True (-not $m.Contains('extra')) 'top-level current-only key dropped'
    }
    It 'returns the template unchanged when current is not a dictionary' {
        $tmpl = [ordered]@{ a = 1 }
        $m = ConvertTo-MergedHashtable -Template $tmpl -Current 'scalar'
        Assert-Equal -Expected 1 -Actual $m.a -Because 'template default used when current is scalar'
    }
}

Describe 'ConvertTo-SortedConfig' {
    It 'sorts map keys at every level and scalar-array elements, preserving values' {
        $in = [ordered]@{ z = 1; a = [ordered]@{ y = 2; x = 3 }; arr = @('c','a','b') }
        $m = ConvertTo-SortedConfig $in
        Assert-Equal -Expected 'a, arr, z' -Actual (($m.Keys) -join ', ') -Because 'top-level keys sorted'
        Assert-Equal -Expected 'x, y' -Actual (($m.a.Keys) -join ', ') -Because 'nested keys sorted'
        Assert-Equal -Expected 'a|b|c' -Actual ($m.arr -join '|') -Because 'scalar array elements sorted'
        Assert-Equal -Expected 1 -Actual $m.z -Because 'scalar value preserved'
        Assert-Equal -Expected 3 -Actual $m.a.x -Because 'nested value preserved'
    }
    It 'keeps array-of-maps element order but sorts each map element keys' {
        $in = [ordered]@{ list = @( [ordered]@{ b = 2; a = 1 }, [ordered]@{ d = 4; c = 3 } ) }
        $m = ConvertTo-SortedConfig $in
        Assert-Equal -Expected 'a, b' -Actual (($m.list[0].Keys) -join ', ') -Because 'first element keys sorted'
        Assert-Equal -Expected 1 -Actual $m.list[0].a -Because 'first element value preserved, order kept'
        Assert-Equal -Expected 3 -Actual $m.list[1].c -Because 'second element order kept (not reordered by value)'
    }
    It 'passes a scalar through unchanged' {
        Assert-Equal -Expected 'scalar' -Actual (ConvertTo-SortedConfig 'scalar') -Because 'non-collection passthrough'
    }
    It 'keeps a single-element scalar array AS AN ARRAY (no list -> scalar unwrap) and an empty array empty' {
        $in = [ordered]@{ one = @('solo'); none = @() }
        $m = ConvertTo-SortedConfig $in
        Assert-True (($m.one -is [System.Collections.IEnumerable]) -and ($m.one -isnot [string])) 'single-element array stays an array, not a bare scalar'
        Assert-Equal -Expected 'solo' -Actual $m.one[0] -Because 'single element preserved'
        Assert-True (($m.none -is [System.Collections.IEnumerable]) -and ($m.none -isnot [string])) 'empty array stays an array (serializes as []), not null'
        # Round-trip through YAML: a one-element list must reparse as a list, not a string.
        $rt = ($m | ConvertTo-Yaml) | ConvertFrom-Yaml -Ordered
        Assert-True (($rt.one -is [System.Collections.IEnumerable]) -and ($rt.one -isnot [string])) 'one-element list round-trips as a YAML block sequence'
    }
}

Describe 'Document-level validation reconciliation' {
    It 'adds missing fields in template order, drops the renamed-section orphan, and retains the previous version' {
        $d = New-TempDir
        try {
            # Keep the authored order of the template as its settings are substituted.
            $tmpl = Join-Path $d 'template.yml'
            Set-Content $tmpl "networkStorage:`n  poolStorageMountPoint: ''`n  poolStorageNetworkPath: ''`nlogLevel: Information`n"
            $cfg = Join-Path $d 'test.config.yml'
            Set-Content $cfg "logLevel: Information`npoolStorage:`n  localPath: 'y:'`n"
            $res = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator
            Assert-True $res.Wrote 'file rewritten'
            Assert-True ($res.Added -contains 'networkStorage.poolStorageMountPoint') 'new schema field reported as added'
            Assert-True ($res.Removed -contains 'poolStorage.localPath') 'renamed-section old key reported as removed'
            Assert-True (Test-Path -LiteralPath $res.PreviousPath) 'the previous version is retained and reported'
            (Split-Path -Parent $res.PreviousPath) | Should -BeExactly "$cfg.previous"

            $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            Assert-True ($onDisk.Contains('networkStorage')) 'new node written'
            Assert-True (-not $onDisk.Contains('poolStorage')) 'orphan node REMOVED from the file'
            Assert-Equal -Expected 'networkStorage, logLevel' -Actual (($onDisk.Keys) -join ', ') -Because 'top-level keys retain documented template order'
            $bak = Get-Content -Raw -LiteralPath $res.PreviousPath | ConvertFrom-Yaml -Ordered
            Assert-Equal -Expected 'y:' -Actual $bak.poolStorage.localPath -Because 'removed value recoverable from the previous version'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'keeps the original bytes when adding a missing field' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'
            Set-Content $tmpl "logLevel: Information`nnetworkStorage:`n  poolStorageMountPoint: ''`n  poolStorageNetworkPath: ''`n"
            $cfg = Join-Path $d 'test.config.yml'
            Set-Content $cfg "logLevel: Information`nnetworkStorage:`n  poolStorageMountPoint: 'y:'`n"
            $res = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator
            Assert-True $res.Wrote 'file rewritten (field added)'
            Assert-True ($res.Added -contains 'networkStorage.poolStorageNetworkPath') 'missing field added'
            Assert-Equal -Expected 0 -Actual $res.Removed.Count -Because 'nothing populated dropped'
            [IO.File]::ReadAllText($res.PreviousPath) | Should -Match "poolStorageMountPoint: 'y:'"
            Test-Path -LiteralPath "$cfg.backup" | Should -BeFalse
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'is a no-op when the file already matches the documented form' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'
            Set-Content $tmpl "logLevel: Information`nnetworkStorage:`n  poolStorageMountPoint: ''`n"
            $cfg = Join-Path $d 'test.config.yml'
            $data = [ordered]@{ logLevel = 'Information'; networkStorage = @{ poolStorageMountPoint = 'y:' } }
            $rendered = ConvertTo-DocumentedConfigYaml -TemplateText ([IO.File]::ReadAllText($tmpl)) -Config $data
            [IO.File]::WriteAllText($cfg, $rendered)
            $before = Get-Item -LiteralPath $cfg
            $res = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator
            Assert-True (-not $res.Wrote) 'no rewrite when already canonical'
            Assert-Equal -Expected 0 -Actual $res.Added.Count -Because 'nothing added'
            Assert-Equal -Expected 0 -Actual $res.Removed.Count -Because 'nothing removed'
            Assert-Equal -Expected $before.LastWriteTimeUtc -Actual (Get-Item -LiteralPath $cfg).LastWriteTimeUtc -Because 'file untouched on disk'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'preserves the out-of-band secrets node, never reporting it as removed' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'
            Set-Content $tmpl "logLevel: Information`n"
            $cfg = Join-Path $d 'test.config.yml'
            Set-Content $cfg "logLevel: Information`nsecrets:`n  apiKey: SHHH`n"
            $res = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator
            Assert-True (-not ($res.Removed -contains 'secrets.apiKey')) 'secrets never reported as removed'
            Assert-True ($res.Content.Contains('secrets')) 'secrets node preserved in the result'
            Assert-Equal -Expected 'SHHH' -Actual $res.Content.secrets.apiKey -Because 'secret value untouched'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Copy-HashtableWithoutSecretNode' {
    It 'drops the secrets node, keeps the rest, passes non-dict through' {
        $c = [ordered]@{ a = 1; secrets = @{ k = 'v' }; b = 2 }
        $copy = Copy-HashtableWithoutSecretNode $c
        Assert-True (-not $copy.Contains('secrets')) 'secrets dropped'
        Assert-Equal -Expected 1 -Actual $copy.a -Because 'a kept'
        Assert-Equal -Expected 2 -Actual $copy.b -Because 'b kept'
        Assert-Equal -Expected 'scalar' -Actual (Copy-HashtableWithoutSecretNode 'scalar') -Because 'non-dict passthrough'
    }
}

Describe 'Test-ConfigMatchesTemplateShape' {
    It 'true when nested node shape matches' {
        Assert-True (Test-ConfigMatchesTemplateShape -Template $script:ShapeTemplate -Current ([ordered]@{ a = 5; node = [ordered]@{ x = 9 } })) 'same shape'
    }
    It 'false when a required nested node is missing or flattened' {
        Assert-True (-not (Test-ConfigMatchesTemplateShape -Template $script:ShapeTemplate -Current ([ordered]@{ a = 5 }))) 'missing node'
        Assert-True (-not (Test-ConfigMatchesTemplateShape -Template $script:ShapeTemplate -Current ([ordered]@{ a = 5; node = 'flat' }))) 'flattened node'
    }
    It 'false on an unexpected top-level key, but secrets is exempt' {
        Assert-True (-not (Test-ConfigMatchesTemplateShape -Template $script:ShapeTemplate -Current ([ordered]@{ a = 5; node = [ordered]@{ x = 9 }; extra = 1 }))) 'extra key rejected'
        Assert-True (Test-ConfigMatchesTemplateShape -Template $script:ShapeTemplate -Current ([ordered]@{ a = 5; node = [ordered]@{ x = 9 }; secrets = @{} })) 'secrets exempt'
    }
}

Describe 'Hide-SecretsInConfig' {
    It 'empties the secrets node in place and no-ops without one' {
        $c = [ordered]@{ a = 1; secrets = [ordered]@{ apiKey = 'XYZ'; pw = 'p' } }
        Hide-SecretsInConfig $c
        Assert-Equal -Expected 0 -Actual $c.secrets.Keys.Count -Because 'secrets emptied'
        Assert-Equal -Expected 1 -Actual $c.a -Because 'non-secret kept'
        $noSec = [ordered]@{ a = 1 }
        Hide-SecretsInConfig $noSec   # must not throw
        Assert-Equal -Expected 1 -Actual $noSec.a -Because 'no-secrets no-op'
    }
}

# An empty or comment-only test.config.yml read as no settings at all: the
# reconcile wrote the template defaults over it, and its backup over the
# backup that still held the operator's values.
Describe 'A test.config.yml that holds no mapping' {
    BeforeAll {
        $script:NoMapTemplate = Join-Path (New-TempDir) 'template.yml'
        Set-Content -LiteralPath $script:NoMapTemplate -Value "repositories:`n  projectUrl: ''`nhostService:`n  port: 8080`n"
    }
    It 'refuses <Case> before writing anything, and keeps the backup' -TestCases @(
        @{ Case = 'an empty file'; Text = '' }
        @{ Case = 'a comment-only file'; Text = "# operator notes`n# nothing else`n" }
        @{ Case = 'a bare list'; Text = "- one`n- two`n" }
    ) {
        param($Case, $Text)
        $null = $Case
        $dir = New-TempDir
        $configPath = Join-Path $dir 'test.config.yml'
        [IO.File]::WriteAllText($configPath, $Text)
        $versions = "$configPath.previous"
        $null = [IO.Directory]::CreateDirectory($versions)
        $backup = Join-Path $versions '20260101T000000000Z-fixture.yml'
        [IO.File]::WriteAllText($backup, "repositories:`n  projectUrl: 'file:///operator/project'`n")
        foreach ($writer in 'template-overlay', 'validator') {
            { Invoke-ReconciliationFixture -ConfigPath $configPath -TemplatePath $script:NoMapTemplate -Writer $writer } |
                Should -Throw '*config-corrupt*'
            [IO.File]::ReadAllText($configPath) | Should -BeExactly $Text
            [IO.File]::ReadAllText($backup) | Should -Match ([regex]::Escape('file:///operator/project'))
            @(Get-ChildItem -LiteralPath $versions -File).Count | Should -Be 1
        }
    }
}

# Knobs the docs name but the template did not define were stripped by every
# reconcile: an operator's value moved to the obsolete block and the run used
# the code default. Two of them have no single default (it depends on the host
# or the mode), so the template states them as null and the rewrite must keep
# that spelling: '""' reads back as a string that casts to 0 or false.
Describe 'Documented knobs survive the reconcile' {
    BeforeAll {
        $script:ShippedTemplate = Get-YurunaConfigPath -ID test-config -Template
        $script:KnobCase = @(
            @{ Path = 'vmCommunication.settleMs'; Operator = 40; Default = 200 }
            @{ Path = 'vmCommunication.batchedTextSend'; Operator = $false; Default = $null }
            @{ Path = 'vmStart.cachingProxyRegistryWaitSeconds'; Operator = 1800; Default = 900 }
            @{ Path = 'downloadAgentService.enabled'; Operator = $false; Default = $null }
        )
        function script:New-KnobSeed {
            param([switch]$WithOperatorValue)
            $seed = Get-Content -Raw -LiteralPath $script:ShippedTemplate | ConvertFrom-Yaml -Ordered
            $seed.repositories.projectUrl = 'file:///operator/project'
            foreach ($case in $script:KnobCase) {
                $node, $leaf = $case.Path -split '\.'
                if ($WithOperatorValue) { $seed[$node][$leaf] = $case.Operator }
                elseif ($seed[$node].Contains($leaf)) { $seed[$node].Remove($leaf) }
            }
            $dir = New-TempDir
            $configPath = Join-Path $dir 'test.config.yml'
            Set-Content -LiteralPath $configPath -Value ($seed | ConvertTo-Yaml) -NoNewline
            return $configPath
        }
        function script:Get-KnobOnDisk {
            param([string]$ConfigPath, [string]$Path)
            $node, $leaf = $Path -split '\.'
            $onDisk = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Yaml -Ordered
            [pscustomobject]@{ Present = $onDisk[$node].Contains($leaf); Value = $onDisk[$node][$leaf]; ProjectUrl = $onDisk.repositories.projectUrl }
        }
    }
    It 'keeps the operator value of every documented knob at cycle start' {
        $configPath = New-KnobSeed -WithOperatorValue
        $null = Invoke-ReconciliationFixture -ConfigPath $configPath -TemplatePath $script:ShippedTemplate -Confirm:$false 6>$null
        foreach ($case in $script:KnobCase) {
            $knob = Get-KnobOnDisk -ConfigPath $configPath -Path $case.Path
            $knob.Present | Should -BeTrue -Because "$($case.Path) is a documented knob"
            $knob.Value | Should -Be $case.Operator -Because "$($case.Path) keeps the operator's value"
            $knob.Value.GetType() | Should -Be $case.Operator.GetType()
        }
        (Get-KnobOnDisk -ConfigPath $configPath -Path 'vmStart.startTimeoutSeconds').ProjectUrl | Should -Be 'file:///operator/project'
    }
    It 'keeps the operator value of every documented knob in Test-RunnerConfig' {
        $configPath = New-KnobSeed -WithOperatorValue
        $null = Invoke-ReconciliationFixture -ConfigPath $configPath -TemplatePath $script:ShippedTemplate -Writer validator
        foreach ($case in $script:KnobCase) {
            $knob = Get-KnobOnDisk -ConfigPath $configPath -Path $case.Path
            $knob.Present | Should -BeTrue -Because "$($case.Path) is a documented knob"
            $knob.Value | Should -Be $case.Operator -Because "$($case.Path) keeps the operator's value"
        }
        (Get-KnobOnDisk -ConfigPath $configPath -Path 'vmStart.startTimeoutSeconds').ProjectUrl | Should -Be 'file:///operator/project'
    }
    It 'fills an absent knob with its default, keeps null as null, and rewrites nothing on the next pass' {
        $configPath = New-KnobSeed
        $null = Invoke-ReconciliationFixture -ConfigPath $configPath -TemplatePath $script:ShippedTemplate -Confirm:$false 6>$null
        foreach ($case in $script:KnobCase) {
            $knob = Get-KnobOnDisk -ConfigPath $configPath -Path $case.Path
            $knob.Present | Should -BeTrue -Because "$($case.Path) is added from the template"
            if ($null -eq $case.Default) {
                $knob.Value | Should -BeNullOrEmpty
                $null -eq $knob.Value | Should -BeTrue -Because "$($case.Path) stays unstated, not an empty string that casts to false"
            } else {
                $knob.Value | Should -Be $case.Default
            }
        }
        $text = [IO.File]::ReadAllText($configPath)
        $text | Should -Match '(?m)^  enabled: null$'
        $text | Should -Match '(?m)^  batchedTextSend: null$'
        $null = Invoke-ReconciliationFixture -ConfigPath $configPath -TemplatePath $script:ShippedTemplate -Confirm:$false 6>$null
        [IO.File]::ReadAllText($configPath) | Should -BeExactly $text
    }
    It 'renders a null template leaf as null and an operator value in its place' {
        $templateText = "block:`n  flag: null`n  other: ''`n"
        $config = [ordered]@{ block = [ordered]@{ flag = $null; other = $null } }
        foreach ($pass in 1..3) {
            $rendered = ConvertTo-DocumentedConfigYaml -TemplateText $templateText -Config $config
            $rendered | Should -Match '(?m)^  flag: null$'
            $config = ConvertFrom-Yaml -Yaml $rendered -Ordered
            $null -eq $config.block.flag | Should -BeTrue
        }
        $rendered | Should -Match ([regex]::Escape("  other: `"`""))
        $config.block.flag = $true
        ConvertTo-DocumentedConfigYaml -TemplateText $templateText -Config $config | Should -Match '(?m)^  flag: true$'
    }
}

Describe 'Document-level cycle-start reconciliation' {
    It 'bootstraps a missing config by copying the template' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:MinimalTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            Assert-True (Test-Path $cfg) 'config created from template'
            $r.Seeded | Should -BeTrue
            $r.Content | Should -BeOfType ([System.Collections.IDictionary])
            Assert-Equal -Expected 120 -Actual $r.Content.vmStart.startTimeoutSeconds -Because 'template value present'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'overlays new template keys onto an existing config and rewrites on diff' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:MinimalTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            # Config matches the nested SHAPE but is missing vmImage.refreshIntervalSeconds and
            # carries an operator override for startTimeoutSeconds.
            Set-Content $cfg "vmStart:`n  startTimeoutSeconds: 300`n  bootDelaySeconds: 15`nvmImage: {}`nvmCommunication:`n  keystrokeMechanism: GUI`ncycle:`n  stopOnFailure: false`n  cycleDelaySeconds: 30`nrepositories:`n  frameworkUrl: https://example/framework`n"
            $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            Assert-Equal -Expected 300 -Actual $r.Content.vmStart.startTimeoutSeconds -Because 'operator override preserved'
            Assert-Equal -Expected 24  -Actual $r.Content.vmImage.refreshIntervalSeconds -Because 'missing template key filled'
            $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            Assert-Equal -Expected 24 -Actual $onDisk.vmImage.refreshIntervalSeconds -Because 'rewrite persisted the merge'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'drops the deprecated hostSshServer top-level key' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:MinimalTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            Set-Content $cfg "hostSshServer: legacy`nvmStart:`n  startTimeoutSeconds: 120`n  bootDelaySeconds: 15`nvmImage:`n  refreshIntervalSeconds: 24`nvmCommunication:`n  keystrokeMechanism: GUI`ncycle:`n  stopOnFailure: false`n  cycleDelaySeconds: 30`nrepositories:`n  frameworkUrl: https://example/framework`n"
            $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            Assert-True (-not $r.Content.Contains('hostSshServer')) 'deprecated key dropped'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'merges out a stale keystrokeMechanism the template no longer declares' {
        $d = New-TempDir
        try {
            # keystrokeMechanism is a per-sequence attribute (sequence.schema.yml
            # requires it on every guest sequence), so the machine-global config
            # carries no copy of it and nothing validates one. An operator file that
            # still holds the key -- whatever its value, including the retired
            # 'hypervisor' -- is a current-only leaf under a node the template does
            # define, so the overlay must drop it without disturbing its siblings.
            $tmplText = $script:MinimalTemplate -replace 'keystrokeMechanism: GUI', 'pollSeconds: 5'
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $tmplText
            $cfg  = Join-Path $d 'stale.yml'
            Set-Content $cfg ($tmplText -replace 'pollSeconds: 5', "pollSeconds: 9`n  keystrokeMechanism: hypervisor")
            $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            Assert-True (-not $r.Content.vmCommunication.Contains('keystrokeMechanism')) 'stale key dropped by the template overlay'
            Assert-Equal -Expected 9 -Actual $r.Content.vmCommunication.pollSeconds -Because 'sibling operator value under the same node preserved'
            $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            Assert-True (-not $onDisk.vmCommunication.Contains('keystrokeMechanism')) 'rewrite persisted the drop'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'returns the dropped keys and retains the previous version when converting an older shape' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:MinimalTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            Set-Content $cfg "vmBootDelaySeconds: 15`nframeworkRepoUrl: https://legacy`n"   # flat (pre-nesting) layout
            $before = [IO.File]::ReadAllText($cfg)
            $result = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            $result.Wrote | Should -BeTrue
            $result.Removed | Should -Be @('frameworkRepoUrl', 'vmBootDelaySeconds')
            [IO.File]::ReadAllText($result.PreviousPath) | Should -BeExactly $before
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'carries every matching value forward and continues when the schema only adds a node' {
        $d = New-TempDir
        try {
            # Template = minimal + a new 'pool' node the existing file predates.
            $tmpl = Join-Path $d 'template.yml'
            Set-Content $tmpl ($script:MinimalTemplate + "`npool:`n  enabled: false`n  configurationRepositoryUrl: ''`n")
            $cfg = Join-Path $d 'test.config.yml'
            # Shape-valid for the OLD schema (no 'pool'), with operator overrides.
            Set-Content $cfg "vmStart:`n  startTimeoutSeconds: 300`n  bootDelaySeconds: 15`nvmImage:`n  refreshIntervalSeconds: 24`nvmCommunication:`n  keystrokeMechanism: GUI`ncycle:`n  stopOnFailure: false`n  cycleDelaySeconds: 30`nrepositories:`n  frameworkUrl: https://operator/fork`n"
            $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -InformationAction SilentlyContinue
            $r.Content | Should -BeOfType ([System.Collections.IDictionary])
            $r.Removed.Count | Should -Be 0
            Assert-Equal -Expected 300 -Actual $r.Content.vmStart.startTimeoutSeconds -Because 'operator override carried forward'
            Assert-Equal -Expected 'https://operator/fork' -Actual $r.Content.repositories.frameworkUrl -Because 'operator url carried forward'
            Assert-True ($r.Content.Contains('pool')) 'new template node added'
            Test-Path -LiteralPath $r.PreviousPath | Should -BeTrue
            $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            Assert-Equal -Expected 300 -Actual $onDisk.vmStart.startTimeoutSeconds -Because 'carried value persisted to disk'
            Assert-True ($onDisk.Contains('pool')) 'new node persisted to disk'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'carries matching values forward and returns unmappable fields for review' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:MinimalTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            # Shape-valid nested fields (carryable) + an orphan top-level key with a value (unmappable).
            Set-Content $cfg "vmStart:`n  startTimeoutSeconds: 300`n  bootDelaySeconds: 15`nvmImage:`n  refreshIntervalSeconds: 24`nvmCommunication:`n  keystrokeMechanism: GUI`ncycle:`n  stopOnFailure: false`n  cycleDelaySeconds: 30`nrepositories:`n  frameworkUrl: https://example/framework`nlegacyOrphan: keepme`n"
            $result = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            $result.Removed | Should -Contain 'legacyOrphan'
            Test-Path -LiteralPath $result.PreviousPath | Should -BeTrue
            $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            Assert-Equal -Expected 300 -Actual $onDisk.vmStart.startTimeoutSeconds -Because 'matching value carried forward into the new file'
            Assert-True (-not $onDisk.Contains('legacyOrphan')) 'unmappable orphan dropped from the new file'
            $bak = Get-Content -Raw -LiteralPath $result.PreviousPath | ConvertFrom-Yaml -Ordered
            Assert-Equal -Expected 'keepme' -Actual $bak.legacyOrphan -Because 'orphan value recoverable from the previous version'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-DroppedConfigField' {
    It 'flags only non-empty current leaves absent from the merge' {
        $current = [ordered]@{ a = 1; node = [ordered]@{ x = 'keep'; gone = 'lost' }; orphan = 'lost2'; blank = ''; emptyArr = @() }
        $merged  = [ordered]@{ a = 1; node = [ordered]@{ x = 'keep' } }
        $dropped = @(Get-DroppedConfigField -Current $current -Merged $merged)
        Assert-True ($dropped -contains 'node.gone') 'nested unmapped value flagged'
        Assert-True ($dropped -contains 'orphan') 'top-level orphan flagged'
        Assert-True (-not ($dropped -contains 'a')) 'carried scalar not flagged'
        Assert-True (-not ($dropped -contains 'node.x')) 'carried nested not flagged'
        Assert-True (-not ($dropped -contains 'blank')) 'empty string not flagged'
        Assert-True (-not ($dropped -contains 'emptyArr')) 'empty array not flagged'
    }
    It 'returns nothing when every leaf was carried' {
        $c = [ordered]@{ a = 1; b = [ordered]@{ x = 2 } }
        Assert-Equal -Expected 0 -Actual (@(Get-DroppedConfigField -Current $c -Merged $c)).Count -Because 'identical -> none dropped'
    }
}

Describe 'Get-ConfigLeafChange' {
    It 'lists a changed leaf with both values and ignores canonical reordering and dropped leaves' {
        $current = [ordered]@{ a = 1; list = @('b', 'a'); maps = @([ordered]@{ y = 1; x = 2 }); gone = 'x'
                               node = [ordered]@{ url = 'file:///p' } }
        $merged  = [ordered]@{ a = 1; list = @('a', 'b'); maps = @([ordered]@{ x = 2; y = 1 })
                               node = [ordered]@{ url = 'https://h' } }
        $changes = @(Get-ConfigLeafChange -Current $current -Merged $merged)
        Assert-Equal -Expected 1 -Actual $changes.Count -Because 'only the leaf whose value changed is listed'
        Assert-Equal -Expected 'node.url'   -Actual $changes[0].Path     -Because 'dotted leaf path'
        Assert-Equal -Expected 'file:///p'  -Actual $changes[0].Previous -Because 'previous value'
        Assert-Equal -Expected 'https://h'  -Actual $changes[0].Current  -Because 'current value'
    }
    It 'returns nothing when every leaf was carried' {
        $c = [ordered]@{ a = 1; b = [ordered]@{ x = 2; list = @(1, 2) } }
        Assert-Equal -Expected 0 -Actual (@(Get-ConfigLeafChange -Current $c -Merged $c)).Count -Because 'identical -> no change'
    }
}

Describe 'operator values survive the template overlay' {
    It 'keeps a file:/// project URL on disk across repeated overlays and reports no replacement' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:OverlayTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            Set-Content $cfg ($script:OverlayTemplate -replace [regex]::Escape($script:DefaultProjectUrl), $script:OperatorProjectUrl)
            foreach ($pass in 1..2) {
                $warnings = $null
                $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -InformationAction SilentlyContinue `
                    -WarningAction SilentlyContinue -WarningVariable warnings
                Assert-Equal -Expected $script:OperatorProjectUrl -Actual $r.Content.repositories.projectUrl -Because "pass ${pass}: merged value is the operator's"
                $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
                Assert-Equal -Expected $script:OperatorProjectUrl -Actual $onDisk.repositories.projectUrl -Because "pass ${pass}: on-disk value is the operator's"
                Assert-Equal -Expected 0 -Actual @($warnings | Where-Object { "$_" -match 'projectUrl' }).Count -Because "pass ${pass}: nothing was replaced, so nothing is reported"
            }
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'reports a replaced value as previous -> current so the previous value is on record' {
        $d = New-TempDir
        try {
            $tmpl = Join-Path $d 'template.yml'; Set-Content $tmpl $script:OverlayTemplate
            $cfg  = Join-Path $d 'test.config.yml'
            Set-Content $cfg ($script:OverlayTemplate -replace [regex]::Escape($script:DefaultProjectUrl), $script:OperatorProjectUrl)
            # A merge that hands back the template is the defect class: the
            # operator's value is lost and only the new value remains on disk.
            Mock ConvertTo-MergedHashtable -ModuleName Test.TemplateReconciliation { param($Template) $Template }
            $warnings = $null
            $r = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -InformationAction SilentlyContinue `
                -WarningAction SilentlyContinue -WarningVariable warnings
            Assert-Equal -Expected $script:DefaultProjectUrl -Actual $r.Content.repositories.projectUrl -Because 'the mocked merge replaced the value'
            $reported = @($warnings | Where-Object { "$_" -match 'repositories\.projectUrl' })
            Assert-Equal -Expected 1 -Actual $reported.Count -Because 'one line per replaced leaf'
            Assert-Match ("repositories\.projectUrl: {0} -> {1}" -f [regex]::Escape($script:OperatorProjectUrl), [regex]::Escape($script:DefaultProjectUrl)) `
                "$($reported[0])" 'names the previous value, not only the new one'
            $onDisk = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            Assert-Equal -Expected $script:DefaultProjectUrl -Actual $onDisk.repositories.projectUrl -Because 'the file no longer holds the previous value; the report is its record'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Format-YamlScalarValue' {
    It 'leaves unambiguous scalars bare' {
        Assert-Equal -Expected 'plain'                -Actual (Format-YamlScalarValue 'plain')
        Assert-Equal -Expected 'https://example.com/x' -Actual (Format-YamlScalarValue 'https://example.com/x') -Because 'a colon not followed by space is legal bare'
        Assert-Equal -Expected 'true'                 -Actual (Format-YamlScalarValue $true)
        Assert-Equal -Expected '42'                   -Actual (Format-YamlScalarValue 42)
    }
    It 'quotes what YAML would otherwise re-read as something else' {
        Assert-Equal -Expected "'y:'"        -Actual (Format-YamlScalarValue 'y:')     -Because 'trailing colon would read as a key'
        Assert-Equal -Expected "'a: b'"      -Actual (Format-YamlScalarValue 'a: b')   -Because 'colon-space would read as a mapping'
        Assert-Equal -Expected "'true'"      -Actual (Format-YamlScalarValue 'true')   -Because 'string must not come back as a bool'
        Assert-Equal -Expected "'123'"       -Actual (Format-YamlScalarValue '123')    -Because 'string must not come back as a number'
        Assert-Equal -Expected '""'          -Actual (Format-YamlScalarValue '')
        Assert-Equal -Expected '""'          -Actual (Format-YamlScalarValue $null)
    }
    It 'leaves an embedded single quote bare but escapes a leading one' {
        # Only a LEADING quote is a YAML indicator; "it's" is a valid plain scalar
        # and round-trips unchanged, so quoting it would be noise.
        Assert-Equal -Expected "it's"      -Actual (Format-YamlScalarValue "it's")
        Assert-Equal -Expected "'''lead'"  -Actual (Format-YamlScalarValue "'lead")
    }
}

Describe 'Get-ObsoleteConfigEntry' {
    It 'reads back the commented obsolete entries a render wrote' {
        $text = "a: 1`n# --- Obsolete keys ---`n#   old.key: true`n#   other.path: 'y:'`n"
        $e = Get-ObsoleteConfigEntry -Text $text
        Assert-Equal -Expected 2      -Actual $e.Count
        Assert-Equal -Expected 'true' -Actual $e['old.key']
        Assert-Equal -Expected "'y:'" -Actual $e['other.path']
    }
    It 'returns an empty map for text with no obsolete block' {
        Assert-Equal -Expected 0 -Actual (Get-ObsoleteConfigEntry -Text "a: 1`nb: 2`n").Count
    }
}

Describe 'ConvertTo-DocumentedConfigYaml' {
    It 'keeps the template comments while substituting operator values' {
        $tpl = "# top note`nsvc:`n  # why this knob exists`n  enabled: true`n  port: 8443`n"
        $cfg = [ordered]@{ svc = [ordered]@{ enabled = $false; port = 9999 } }
        $out = ConvertTo-DocumentedConfigYaml -TemplateText $tpl -Config $cfg
        Assert-True ($out -match '# top note')              'file-level comment kept'
        Assert-True ($out -match '# why this knob exists')  'per-knob comment kept'
        Assert-True ($out -match 'enabled: false')          'operator value substituted'
        Assert-True ($out -match 'port: 9999')              'operator value substituted'
    }
    It 'fills a key the file lacks from the template default' {
        $tpl = "svc:`n  enabled: true`n  port: 8443`n"
        $out = ConvertTo-DocumentedConfigYaml -TemplateText $tpl -Config ([ordered]@{ svc = [ordered]@{ enabled = $true } })
        Assert-True ($out -match 'port: 8443') 'missing key takes the template value'
    }
    It 'renders lists from the config, not the template' {
        $tpl = "guestSequence:`n- template.one`n- template.two`n"
        $out = ConvertTo-DocumentedConfigYaml -TemplateText $tpl -Config ([ordered]@{ guestSequence = @('only.mine') })
        Assert-True ($out -match '- only\.mine')      'operator list rendered'
        Assert-True (-not ($out -match 'template\.one')) 'template list items replaced'
    }
    It 'keeps an out-of-band secrets node as real yaml, never as a comment' {
        $tpl = "logLevel: Information`n"
        $out = ConvertTo-DocumentedConfigYaml -TemplateText $tpl -Config ([ordered]@{ logLevel = 'Information'; secrets = [ordered]@{ cred = 'keepme' } })
        $back = ConvertFrom-Yaml $out -Ordered
        Assert-Equal -Expected 'keepme' -Actual $back.secrets.cred -Because 'credentials must survive the rewrite'
    }
    It 'parks obsolete entries as comments and round-trips them' {
        $tpl = "logLevel: Information`n"
        $ob  = [ordered]@{ 'configurationService.isEnabled' = 'true' }
        $out = ConvertTo-DocumentedConfigYaml -TemplateText $tpl -Config ([ordered]@{ logLevel = 'Information' }) -ObsoleteEntry $ob
        Assert-True ($out -match '#   configurationService\.isEnabled: true') 'obsolete value parked in view'
        $back = ConvertFrom-Yaml $out -Ordered
        Assert-True (-not $back.Contains('configurationService')) 'parked key is a comment, not live config'
        Assert-Equal -Expected 'true' -Actual (Get-ObsoleteConfigEntry -Text $out)['configurationService.isEnabled'] -Because 'a later run can carry it forward'
    }
    It 'is idempotent: rendering its own output reproduces it byte for byte' {
        $tplPath = Get-YurunaConfigPath -ID test-config -Template
        Assert-True (Test-Path -LiteralPath $tplPath) 'the shipped configuration template must exist'
            $tplText = Get-Content -Raw $tplPath
            $tpl     = ConvertFrom-Yaml $tplText -Ordered
            $cfg     = ConvertTo-SortedConfig (ConvertTo-MergedHashtable -Template $tpl -Current ([ordered]@{ logLevel = 'Debug' }))
            $r1 = ConvertTo-DocumentedConfigYaml -TemplateText $tplText -Config $cfg
            $r2 = ConvertTo-DocumentedConfigYaml -TemplateText $tplText -Config (ConvertTo-SortedConfig (ConvertTo-MergedHashtable -Template $tpl -Current (ConvertFrom-Yaml $r1 -Ordered)))
            Assert-Equal -Expected $r1 -Actual $r2 -Because 'the writer runs every cycle; it must converge'
            Assert-True ($r1 -match 'logLevel: Debug') 'operator value survived the round trip'
    }
}

Describe 'config preservation across documented reconciliation' {
    It 'preserves secrets and parked fields when Update adds template fields, then converges' {
        $d = New-TempDir
        try {
            $cfg = Join-Path $d 'test.config.yml'
            $tmpl = Join-Path $d 'template.yml'
            [IO.File]::WriteAllText($tmpl, "# Operator settings`nnode:`n  value: default`n  added: true`n")
            [IO.File]::WriteAllText($cfg, "node:`n  value: chosen`nsecrets:`n  apiKey: preserve-me`n")
            $first = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            Assert-Equal 'preserve-me' $first.Content.secrets.apiKey
            $text = [IO.File]::ReadAllText($cfg)
            Assert-Match '# Operator settings' $text
            $obsolete = [ordered]@{ 'old.setting' = 'keep-value' }
            $parked = ConvertTo-DocumentedConfigYaml -TemplateText ([IO.File]::ReadAllText($tmpl)) -Config $first.Content -ObsoleteEntry $obsolete
            [IO.File]::WriteAllText($cfg, $parked)
            $stamp = (Get-Item $cfg).LastWriteTimeUtc
            $second = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl
            Assert-Equal 'preserve-me' $second.Content.secrets.apiKey
            Assert-Equal $parked ([IO.File]::ReadAllText($cfg))
            Assert-Equal $stamp (Get-Item $cfg).LastWriteTimeUtc 'unchanged documented content is not rewritten'
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }
    It 'compares values independent of mapping order and detects case-sensitive changes' {
        $a = [ordered]@{ first = 'Alpha'; second = 'Beta' }
        $b = [ordered]@{ second = 'Beta'; first = 'Alpha' }
        @(Get-ConfigLeafChange -Current $a -Merged $b).Count | Should -Be 0
        $b.first = 'alpha'
        $changed = @(Get-ConfigLeafChange -Current $a -Merged $b)
        $changed.Count | Should -Be 1
        $changed[0].Previous | Should -BeExactly 'Alpha'
        $changed[0].Current | Should -BeExactly 'alpha'
    }
    It 'redacts credential leaves inside dictionaries and arrays without changing ordinary settings' {
        $cfg = [ordered]@{ repositories = @{ gitHubToken = 'private-token'; frameworkUrl = 'https://example.test/repo' }; nested = @(@{ password = 'private-password'; apiKey = 'private-key' }); secrets = @{ secret = 'private-secret' } }
        Hide-SecretsInConfig $cfg
        $json = $cfg | ConvertTo-Json -Depth 10
        Assert-False ($json -match 'private-(token|password|key|secret)')
        Assert-Equal 'https://example.test/repo' $cfg.repositories.frameworkUrl
        Assert-Equal 0 $cfg.secrets.Count
    }
}

Describe 'registered configuration naming upgrades before local reconciliation' {
    BeforeAll {
        $script:MigrationTemplatePath = Get-YurunaConfigPath -ID test-config -Template
        $script:PoolMigrationUrl = 'https://Example.invalid/Custom/pool-intent.git?branch=KeepCase'

    }

    It '<EntryPoint> upgrades a populated previous template without dropping its pool URL' -TestCases @(
        @{ EntryPoint = 'runner' }, @{ EntryPoint = 'validator' }
    ) {
        param($EntryPoint)
        $d = New-TempDir
        try {
            $cfg = Join-Path $d 'test.config.yml'
            $templateText = Get-Content -Raw $script:MigrationTemplatePath
            $oldTemplateText = $templateText -creplace 'configurationRepositoryUrl:', 'intentGitUrl:'
            $previous = ConvertFrom-Yaml -Yaml $oldTemplateText -Ordered
            $previous.pool.enabled = $true
            $previous.pool.intentGitUrl = $script:PoolMigrationUrl
            $previous.pool.localClonePath = '/mnt/operator/pool-checkout'
            $previous.hostService.port = 8181
            $previous.secrets = [ordered]@{ apiKey = 'keep-this-secret' }
            $inputText = ConvertTo-DocumentedConfigYaml -TemplateText $oldTemplateText -Config $previous
            [IO.File]::WriteAllText($cfg, $inputText)

            $result = Invoke-ReconciliationFixture -Writer $EntryPoint -ConfigPath $cfg -TemplatePath $script:MigrationTemplatePath
            $result.Content.pool.enabled | Should -BeTrue
            $result.Content.pool.configurationRepositoryUrl | Should -BeExactly $script:PoolMigrationUrl
            $result.Content.pool.localClonePath | Should -Be '/mnt/operator/pool-checkout'
            $result.Content.hostService.port | Should -Be 8181
            $result.Content.secrets.apiKey | Should -Be 'keep-this-secret'
            $landed = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            $landed.pool.configurationRepositoryUrl | Should -BeExactly $script:PoolMigrationUrl
            $landed.pool.Contains('intentGitUrl') | Should -BeFalse
            (Get-ObsoleteConfigEntry -Text ([IO.File]::ReadAllText($cfg))).Contains('pool.intentGitUrl') | Should -BeFalse
            [IO.File]::ReadAllText($result.PreviousPath) | Should -BeExactly $inputText

            $firstText = [IO.File]::ReadAllText($cfg)
            $firstStamp = (Get-Item $cfg).LastWriteTimeUtc
            [void](Invoke-ReconciliationFixture -Writer $EntryPoint -ConfigPath $cfg -TemplatePath $script:MigrationTemplatePath)
            [IO.File]::ReadAllText($cfg) | Should -BeExactly $firstText
            (Get-Item $cfg).LastWriteTimeUtc | Should -Be $firstStamp
            @(Get-ChildItem -LiteralPath "$cfg.previous" -File).Count | Should -Be 1
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }

    It '<EntryPoint> recovers a blank canonical URL from the generated obsolete block and preserves other evidence' -TestCases @(
        @{ EntryPoint = 'runner' }, @{ EntryPoint = 'validator' }
    ) {
        param($EntryPoint)
        $d = New-TempDir
        try {
            $cfg = Join-Path $d 'test.config.yml'
            $templateText = Get-Content -Raw $script:MigrationTemplatePath
            $current = ConvertFrom-Yaml -Yaml $templateText -Ordered
            $current.pool.enabled = $true
            $current.pool.configurationRepositoryUrl = ''
            $obsolete = [ordered]@{
                'pool.intentGitUrl' = (Format-YamlScalarValue $script:PoolMigrationUrl)
                'unregistered.savedPath' = "'/mnt/operator/Keep Me'"
            }
            $inputText = ConvertTo-DocumentedConfigYaml -TemplateText $templateText -Config $current -ObsoleteEntry $obsolete
            [IO.File]::WriteAllText($cfg, $inputText)
            [IO.File]::WriteAllText("$cfg.pre-renaming", 'earlier migration evidence')
            [IO.File]::WriteAllText("$cfg.backup", 'earlier reconciliation evidence')

            $result = Invoke-ReconciliationFixture -Writer $EntryPoint -ConfigPath $cfg -TemplatePath $script:MigrationTemplatePath
            (Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered).pool.configurationRepositoryUrl | Should -BeExactly $script:PoolMigrationUrl
            $parked = Get-ObsoleteConfigEntry -Text ([IO.File]::ReadAllText($cfg))
            $parked.Contains('pool.intentGitUrl') | Should -BeFalse
            $parked['unregistered.savedPath'] | Should -Be "'/mnt/operator/Keep Me'"
            [IO.File]::ReadAllText("$cfg.pre-renaming") | Should -Be 'earlier migration evidence'
            [IO.File]::ReadAllText("$cfg.backup") | Should -Be 'earlier reconciliation evidence'
            [IO.File]::ReadAllText($result.PreviousPath) | Should -BeExactly $inputText

            $firstText = [IO.File]::ReadAllText($cfg)
            $firstStamp = (Get-Item $cfg).LastWriteTimeUtc
            [void](Invoke-ReconciliationFixture -Writer $EntryPoint -ConfigPath $cfg -TemplatePath $script:MigrationTemplatePath)
            [IO.File]::ReadAllText($cfg) | Should -BeExactly $firstText
            (Get-Item $cfg).LastWriteTimeUtc | Should -Be $firstStamp
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }

    It '<EntryPoint> rejects conflicting <Source> values before any write or backup' -TestCases @(
        @{ EntryPoint = 'runner'; Source = 'active' }, @{ EntryPoint = 'validator'; Source = 'active' },
        @{ EntryPoint = 'runner'; Source = 'parked' }, @{ EntryPoint = 'validator'; Source = 'parked' }
    ) {
        param($EntryPoint, $Source)
        $d = New-TempDir
        try {
            $cfg = Join-Path $d 'test.config.yml'
            $tmpl = Join-Path $d 'template.yml'
            [IO.File]::WriteAllText($tmpl, "pool:`n  enabled: false`n  configurationRepositoryUrl: ''`n")
            $inputText = "pool:`n  enabled: true`n  configurationRepositoryUrl: https://example.invalid/current.git`n"
            if ($Source -eq 'active') { $inputText += "  intentGitUrl: https://example.invalid/other.git`n" }
            else { $inputText += "# --- Obsolete keys ---`n#   pool.intentGitUrl: https://example.invalid/other.git`n" }
            [IO.File]::WriteAllText($cfg, $inputText)
            $mode = $EntryPoint
            { Invoke-ReconciliationFixture -Writer $mode -ConfigPath $cfg -TemplatePath $tmpl } | Should -Throw '*conflict*'
            [IO.File]::ReadAllText($cfg) | Should -BeExactly $inputText
            Test-Path -LiteralPath "$cfg.previous" | Should -BeFalse
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }

    It 'does not recover ordinary documentation comments outside the obsolete block' {
        $text = "pool:`n  enabled: true`n  configurationRepositoryUrl: ''`n#   pool.intentGitUrl: https://example.invalid/documentation-only.git`n"
        (Get-ObsoleteConfigEntry -Text $text).Count | Should -Be 0
    }

    It 'rejects conflicting duplicate parked entries instead of taking the first' {
        $text = "# --- Obsolete keys ---`n#   pool.intentGitUrl: https://example.invalid/a.git`n#   pool.intentGitUrl: https://example.invalid/b.git`n"
        { Get-ObsoleteConfigEntry -Text $text } | Should -Throw '*Conflicting obsolete*'
    }

    It 'keeps parked recovery evidence and the input object when the atomic save fails' {
        $d = New-TempDir
        try {
            $cfg = Join-Path $d 'test.config.yml'
            $tmpl = Join-Path $d 'template.yml'
            $templateText = "pool:`n  enabled: false`n  configurationRepositoryUrl: ''`n"
            [IO.File]::WriteAllText($tmpl, $templateText)
            $inputText = "pool:`n  enabled: true`n  configurationRepositoryUrl: ''`n# --- Obsolete keys ---`n#   pool.intentGitUrl: https://example.invalid/pool-intent.git`n"
            [IO.File]::WriteAllText($cfg, $inputText)
            $current = ConvertFrom-Yaml -Yaml $inputText -Ordered
            Mock Write-YurunaStateFile -ModuleName Yuruna.Configuration { return $false }
            { Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator } | Should -Throw '*config-write-failed*'
            $current.pool.configurationRepositoryUrl | Should -BeExactly ''
            [IO.File]::ReadAllText($cfg) | Should -BeExactly $inputText
            $history = @(Get-ChildItem -LiteralPath "$cfg.previous" -File)
            $history.Count | Should -Be 1
            [IO.File]::ReadAllText($history[0].FullName) | Should -BeExactly $inputText
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }

    It 'converges after restoring a previously named key from a minimal template' {
        $d = New-TempDir
        try {
            $cfg = Join-Path $d 'test.config.yml'
            [IO.File]::WriteAllText($cfg, "pool:`n  intentGitUrl: https://example.invalid/pool-intent.git`n")
            $tmpl = Join-Path $d 'template.yml'
            [IO.File]::WriteAllText($tmpl, "pool:`n  configurationRepositoryUrl: ''`n")
            $current = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            $result = Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator
            $result.Wrote | Should -BeTrue
            $result.Migrated.Count | Should -Be 1
            $result.Removed.Count | Should -Be 0
            $result.Added.Count | Should -Be 0
            (Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered).pool.configurationRepositoryUrl | Should -Be 'https://example.invalid/pool-intent.git'
            $current.pool.intentGitUrl | Should -Be 'https://example.invalid/pool-intent.git'
            (Invoke-ReconciliationFixture -ConfigPath $cfg -TemplatePath $tmpl -Writer validator).Wrote | Should -BeFalse
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }
}
