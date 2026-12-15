<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42c57683-d950-42e5-b4d6-4ab0ea4adc92
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test automation result pester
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
    Structural Pester guard: the failure-reporting tail of the Deploy-Resource /
    Publish-Component / Deploy-Workload entrypoints is centralized in one
    Complete-YurunaRun helper, not copy-pasted.
.DESCRIPTION
    Structural Pester guard: the failure-reporting tail of the Deploy-Resource /
    Publish-Component / Deploy-Workload entrypoints is centralized in one
    Complete-YurunaRun helper, not copy-pasted. These guards assert the helper exists +
    is exported, all three entrypoints delegate to it, none of them still
    open-codes the failure-report JSON, and the tail emits the transcript before the
    result JSON. Source-text only. Runs under Pester 6.x.
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$repoRoot = (Resolve-Path (Join-Path -Path $here -ChildPath '..' -AdditionalChildPath '..')).Path
$autoDir  = Join-Path $repoRoot 'automation'
$script:resultMod = Join-Path $autoDir 'Yuruna.Result.psm1'
$script:entrypoints = 'Publish-Component','Deploy-Resource','Deploy-Workload'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

}

Describe 'complete-yuruna-run -- the entrypoint failure tail is shared by one helper' {
    It 'Yuruna.Result defines and exports Complete-YurunaRun' {
        $src = Get-Content -LiteralPath $script:resultMod -Raw
        Assert-True ($src -match '(?m)^function Complete-YurunaRun\b') 'Complete-YurunaRun must be defined'
        $exportText = ($src -split "`n" | Where-Object { $_ -match 'Export-ModuleMember' }) -join "`n"
        Assert-True ($exportText -match 'Complete-YurunaRun') 'Complete-YurunaRun must be exported'
    }
    It 'each of the three entrypoints delegates to Complete-YurunaRun exactly once' {
        foreach ($e in $script:entrypoints) {
            $src = Get-Content -LiteralPath (Join-Path $autoDir "$e.ps1") -Raw
            $n = ([regex]::Matches($src, [regex]::Escape('Complete-YurunaRun -Result $result -TranscriptFile $transcriptFileName'))).Count
            Assert-True ($n -eq 1) "$e must call Complete-YurunaRun once, found $n"
        }
    }
    It 'no entrypoint still open-codes the failure-report JSON (the tail moved to the helper)' {
        foreach ($e in $script:entrypoints) {
            $src = Get-Content -LiteralPath (Join-Path $autoDir "$e.ps1") -Raw
            $n = ([regex]::Matches($src, [regex]::Escape('ConvertTo-Json -Depth 4 -Compress'))).Count
            Assert-True ($n -eq 0) "$e should no longer inline the failure-report JSON, found $n"
        }
    }
    It 'the failure-report JSON is emitted from exactly one place (the helper)' {
        $src = Get-Content -LiteralPath $script:resultMod -Raw
        $n = ([regex]::Matches($src, [regex]::Escape('ConvertTo-Json -Depth 4 -Compress'))).Count
        Assert-True ($n -eq 1) "the helper must own the single failure-report JSON emit, found $n"
    }
    It 'the failure tail emits the transcript BEFORE the result JSON' {
        # The JSON is the one line that names the failure; the transcript that
        # accompanies it runs to thousands of lines. Not every consumer keeps all of
        # stdout -- a guest driven through its console is read back by OCR of the
        # final screenful -- so whatever is printed last is what survives. Emitting
        # the JSON first buries the reason and leaves an operator holding the tail of
        # a transcript that ends on a successful-looking step.
        $src = Get-Content -LiteralPath $script:resultMod -Raw
        $failBranch = [regex]::Match($src, '(?s)if \(-Not \(Test-YurunaResultManifestOk \$Result\)\).*?exit 1')
        Assert-True $failBranch.Success 'the failure branch must be present in the helper'
        $iTranscript = $failBranch.Value.IndexOf('Get-Content -Path $TranscriptFile')
        $iJson       = $failBranch.Value.IndexOf('ConvertTo-Json -Depth 4 -Compress')
        Assert-True ($iTranscript -ge 0) 'the failure tail must emit the transcript'
        Assert-True ($iJson -ge 0) 'the failure tail must emit the result JSON'
        Assert-True ($iTranscript -lt $iJson) 'the transcript must be emitted before the result JSON, so the reason is the last thing printed'
    }
}

Describe 'The failure tail ends with the record the runner reads' {
    It 'prints YURUNA_RESULT with the manifest and its canonical class as the last line, and exits 1' {
        $transcript = Join-Path $TestDrive 'transcript.txt'
        Set-Content -LiteralPath $transcript -Value 'step one' -NoNewline
        $command = "Import-Module '$($script:resultMod)'; Complete-YurunaRun -Result (New-YurunaResultManifest -Success `$false -FailureClass chart_invalid -ErrorMessage 'lint failed') -TranscriptFile '$transcript'"
        $output = @(& pwsh -NoProfile -NonInteractive -Command $command)
        $LASTEXITCODE | Should -Be 1
        $last = [string]$output[-1]
        $last | Should -Match '^YURUNA_RESULT \{'
        $record = $last.Substring('YURUNA_RESULT '.Length) | ConvertFrom-Json -AsHashtable
        $record['failureClass'] | Should -Be 'chart_invalid'
        $record['canonicalFailureClass'] | Should -Be 'plan_invalid'
        $record['errorMessage'] | Should -Be 'lint failed'
        ($output -join "`n") | Should -Match 'step one' -Because 'the transcript still comes first'
    }
}

Describe 'Invoke-YurunaEntryPoint' {
    BeforeAll {
        Import-Module $script:resultMod -Force -DisableNameChecking
        $script:entryDir = New-YurunaTestTempDir -Prefix 'yuruna-entry'
        $script:entryTranscript = Join-Path $script:entryDir 'transcript.txt'
    }
    AfterAll {
        Remove-Module Yuruna.Result -Force -ErrorAction SilentlyContinue
        Remove-YurunaTestTempDir $script:entryDir
    }
    It 'passes an operation''s own result through' {
        $result = Invoke-YurunaEntryPoint -TranscriptFile $script:entryTranscript -Operation { New-YurunaResultManifest -Success $true }
        $result.success | Should -BeTrue
    }
    It 'turns a throw into a failure manifest that names it, and still stops the transcript' {
        $result = Invoke-YurunaEntryPoint -TranscriptFile $script:entryTranscript -Operation { throw 'Resource output manifest must be a nonempty mapping' }
        $result.success | Should -BeFalse
        $result.failureClass | Should -Be 'unknown'
        $result.exitCode | Should -Be 1
        $result.errorMessage | Should -Match 'nonempty mapping'
        { Stop-Transcript -ErrorAction Stop } | Should -Throw -Because 'the harness already stopped it'
    }
    It 'turns a throw into a false result for a yes-or-no entry point' {
        $result = Invoke-YurunaEntryPoint -TranscriptFile $script:entryTranscript -BooleanResult -Operation { throw 'validation blew up' }
        [bool]$result | Should -BeFalse -Because 'the entry point''s bool tail must take its failure branch'
        $result.Reason | Should -Match 'validation blew up'
    }
    It 'runs every entry point''s operation through it' -TestCases @(
        @{ Entry = 'Deploy-Resource' }, @{ Entry = 'Publish-Component' }, @{ Entry = 'Deploy-Workload' }, @{ Entry = 'Invoke-Yuruna' },
        @{ Entry = 'Remove-DeploymentResource' }, @{ Entry = 'Test-DeploymentConfig' }, @{ Entry = 'Test-Requirement' }) {
        param($Entry)
        $src = Get-Content -Raw -LiteralPath (Join-Path $autoDir "$Entry.ps1")
        $src | Should -Match 'Invoke-YurunaEntryPoint -TranscriptFile \$transcriptFileName'
        $starts = ([regex]::Matches($src, '(?m)^\s*\$null = Start-Transcript')).Count
        $starts | Should -BeLessOrEqual $(if ($Entry -eq 'Invoke-Yuruna') { 1 } else { 0 }) -Because 'only the usage text of Invoke-Yuruna.ps1 keeps its own transcript'
    }
}
