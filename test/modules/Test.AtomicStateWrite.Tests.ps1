<#PSScriptInfo
.VERSION 2026.12.14
.GUID 4241d9f0-ad34-48bf-acbd-de2cff3f7bf7
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config sync state hostid pester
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
    Get-YurunaHostID persists the host UUID with create-exclusive atomicity (one id
    per host under concurrent first use, $null on a genuine persist failure), and
    Configuration reconciliation rewrites test.config.yml through the atomic
    Write-YurunaStateFile primitive.
.DESCRIPTION
    Behavioral tests for Get-YurunaHostID (Test.YurunaDirectory); AST guards for the
    create-exclusive Move and for the atomic config-rewrite routing in
    Test.TemplateReconciliation and its configuration provider. The throw-free Should assertions run under Pester 6.x.
#>

BeforeAll {
Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Global -DisableNameChecking
$here        = Split-Path -Parent $PSCommandPath
$yurunaDir   = Join-Path $here 'Test.YurunaDirectory.psm1'
$script:configSync  = Join-Path $here 'Test.TemplateReconciliation.psm1'
$script:configuration = Join-Path $here '../../automation/Yuruna.Configuration.psm1'
Import-Module $yurunaDir -Force -ErrorAction SilentlyContinue

# --- REGION: https://yuruna.link/42d69dfa-0015
function Get-FileAst {
    param([string]$Path)
    return Get-YurunaTestFileAst -Path $Path
}
# Count [<TypePattern>]::<Member>(...) static invocations with exactly $ArgCount args
# (-1 = any).
function Get-StaticInvokeCount {
    param($Ast, [string]$TypePattern, [string]$Member, [int]$ArgCount = -1)
    $tp = $TypePattern; $m = $Member; $ac = $ArgCount
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $n.Member.Extent.Text -eq $m -and $n.Expression.Extent.Text -match $tp -and
        ($ac -lt 0 -or (@($n.Arguments).Count -eq $ac))
    }, $true)).Count
}
# Count [IO.File]::Open(...) calls that pass FileMode::CreateNew -- the claim that
# host.uuid depends on. Only the create can serve as the lock: it is O_CREAT|O_EXCL
# on POSIX and CREATE_NEW on Windows, so exactly one caller can bring the path into
# existence. A rename cannot stand in for it on POSIX, where [IO.File]::Move tests
# for the destination and then renames -- racers that pass the test together all
# rename successfully, the last one lands on disk, and every earlier one walks away
# with an id that was never persisted.
function Get-CreateExclusiveOpenCount {
    param($Ast)
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $n.Member.Extent.Text -eq 'Open' -and
        $n.Expression.Extent.Text -match 'System\.IO\.File' -and
        $n.Extent.Text -match 'FileMode\]::CreateNew'
    }, $true)).Count
}
function Get-CommandWithTextCount {
    param($Ast, [string]$Name, [string]$Text)
    $n = $Name; $t = $Text
    @($Ast.FindAll({ param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq $n -and $node.Extent.Text.Contains($t)
    }, $true)).Count
}
# Count WriteAllText(...) invocations whose FIRST argument is the given variable text.
# The create-exclusive write targets a per-process temp, never $uuidFile directly; an
# overwrite would write $uuidFile and re-key the host under a concurrent generator.
function Get-WriteAllTextTargetCount {
    param($Ast, [string]$TargetVar)
    $tv = $TargetVar
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $n.Member.Extent.Text -eq 'WriteAllText' -and (@($n.Arguments).Count -ge 1) -and
        (@($n.Arguments)[0].Extent.Text -eq $tv)
    }, $true)).Count
}
# `return $id` reachable from a catch would hand back a non-persisted id after a
# failed write; the write-failure path must return $null so the caller does not
# key the host to an id that never reached disk.
function Get-ReturnIDInCatchCount {
    param($Ast)
    $count = 0
    foreach ($catch in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))) {
        $count += @($catch.Body.FindAll({ param($m)
            $m -is [System.Management.Automation.Language.ReturnStatementAst] -and
            $m.Pipeline -and $m.Pipeline.Extent.Text -eq '$id'
        }, $true)).Count
    }
    $count
}

}

Describe 'Get-YurunaHostID persists a stable host UUID atomically' {
    BeforeEach {
        $script:root  = New-YurunaTestTempDir -Prefix 'hostid'
        $script:saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:root
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:saved
        Remove-YurunaTestTempDir $script:root
    }
    It 'generates a 42-prefixed id, persists it, and is idempotent' {
        $first = Get-YurunaHostID
        $first | Should -Match '^42[0-9a-f]{30}$'
        (Test-Path -LiteralPath (Join-Path $script:root 'host.uuid')) | Should -Be $true
        Get-YurunaHostID | Should -Be $first
    }
    It 'adopts an existing host.uuid instead of regenerating' {
        $existing = '42deadbeefdeadbeefdeadbeefdeadb'
        [System.IO.File]::WriteAllText((Join-Path $script:root 'host.uuid'), $existing)
        Get-YurunaHostID | Should -Be $existing
    }
    It 'concurrent callers agree on one id (cross-process smoke)' {
        # Start-Job processes usually stagger, so the first persists host.uuid and the
        # rest adopt it via the read fast-path. They do not always stagger, though:
        # when they land together this reaches the real first-write race, which is why
        # the claim has to be create-exclusive rather than a rename. The primitive
        # itself is pinned by the create-exclusive-open / no-WriteAllText-of-$uuidFile
        # AST guards below, which hold whether or not a given run hits the race.
        $r = $script:root; $mp = $yurunaDir
        $jobs = 1..5 | ForEach-Object {
            Start-Job -ScriptBlock {
                $env:YURUNA_RUNTIME_DIR = $using:r
                Import-Module $using:mp -Force
                Get-YurunaHostID
            }
        }
        $results = @($jobs | Wait-Job -Timeout 90 | Receive-Job)
        $jobs | Remove-Job -Force
        $results.Count                            | Should -Be 5
        (@($results | Sort-Object -Unique)).Count | Should -Be 1
    }
    It 'returns $null when the runtime dir cannot be resolved' {
        Mock -ModuleName Test.YurunaDirectory Initialize-YurunaRuntimeDir { $null }
        Get-YurunaHostID | Should -BeNullOrEmpty
    }
    It 'returns $null (never a non-persisted id) from a write-failure catch' {
        (Get-ReturnIDInCatchCount -Ast (Get-FileAst $yurunaDir)) | Should -Be 0
    }
    It 'claims host.uuid with a create-exclusive open, never a rename' {
        $hostIDAst = Get-FileAst $yurunaDir
        (Get-CreateExclusiveOpenCount -Ast $hostIDAst) | Should -BeGreaterOrEqual 1
        # A rename would silently re-admit the double-winner: on POSIX it tests for
        # the destination and then renames, so simultaneous racers all succeed.
        (Get-StaticInvokeCount -Ast $hostIDAst -TypePattern 'System\.IO\.File' -Member 'Move') | Should -Be 0
    }
    It 'never writes the destination host.uuid directly (the claim carries the write)' {
        (Get-WriteAllTextTargetCount -Ast (Get-FileAst $yurunaDir) -TargetVar '$uuidFile') | Should -Be 0
    }
}

Describe 'Configuration reconciliation rewrites test.config.yml atomically (AST)' {
    It 'never writes the config path with a non-atomic Set-Content' {
        (Get-CommandWithTextCount -Ast (Get-FileAst $script:configSync) -Name 'Set-Content' -Text '$ConfigPath') | Should -Be 0
    }
    It 'routes reconcile, seed, set and restore through the atomic document provider' {
        $syncAst = Get-FileAst $script:configSync
        foreach ($command in 'Set-YurunaConfigDocument', 'Restore-YurunaConfigDocument') {
            (Get-CommandWithTextCount -Ast $syncAst -Name $command -Text '$ConfigPath') | Should -BeGreaterOrEqual 1
        }
        $runner = Get-FileAst (Join-Path $PSScriptRoot 'Invoke-InnerRunner.ps1')
        (Get-CommandWithTextCount -Ast $runner -Name 'Update-YurunaConfigDocument' -Text '$ConfigPath') | Should -Be 1
        $validator = Get-FileAst (Join-Path (Split-Path -Parent $PSScriptRoot) 'Test-RunnerConfig.ps1')
        (Get-CommandWithTextCount -Ast $validator -Name 'New-YurunaConfigDocument' -Text '$ConfigPath') | Should -Be 1
        (Get-CommandWithTextCount -Ast (Get-FileAst $script:configuration) -Name 'Write-YurunaStateFile' -Text '$Location.Path') |
            Should -Be 1
    }
    It 'writes a documented configuration with only Test.TemplateReconciliation imported' {
        Get-Module Test.StateFile, Test.TemplateReconciliation | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module powershell-yaml -ErrorAction Stop
        Import-Module $script:configSync -Force -DisableNameChecking
        $path = Join-Path $TestDrive documented.yml
        $config = @{ repositories = @{ projectUrl = 'file:///operator/project' } }
        Write-DocumentedTestConfig -ConfigPath $path -Config $config -Confirm:$false | Should -BeTrue
        (Get-Content -LiteralPath $path -Raw | ConvertFrom-Yaml -Ordered).repositories.projectUrl |
            Should -BeExactly 'file:///operator/project'
    }
}

# A failure record that could not be written was reported only at Verbose, so a
# cycle filed nothing a router or a remediator could read and said nothing.
Describe 'Write-YurunaStateFile reports a write that did not happen' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -Force -DisableNameChecking
    }

    It 'warns, naming the path, when the caller asks for it' {
        $path = Join-Path $TestDrive 'no-such-folder/last_failure.json'
        $warnings = $null
        $written = Write-YurunaStateFile -Path $path -Content '{}' -WarnOnFailure -Confirm:$false -WarningVariable warnings -WarningAction SilentlyContinue
        $written | Should -BeFalse
        @($warnings).Count | Should -Be 1
        [string]@($warnings)[0] | Should -Match ([regex]::Escape($path))
    }

    It 'warns through the JSON writer too' {
        $path = Join-Path $TestDrive 'no-such-folder/last_remediation.json'
        $warnings = $null
        $written = Write-YurunaStateFileJson -Path $path -InputObject @{ recommendation = 'retry' } -WarnOnFailure -Confirm:$false -WarningVariable warnings -WarningAction SilentlyContinue
        $written | Should -BeFalse
        @($warnings).Count | Should -Be 1
    }

    It 'stays quiet for a best-effort write' {
        $warnings = $null
        $written = Write-YurunaStateFile -Path (Join-Path $TestDrive 'no-such-folder/runner.pid') -Content '1' -Confirm:$false -WarningVariable warnings -WarningAction SilentlyContinue
        $written | Should -BeFalse
        @($warnings).Count | Should -Be 0
    }

    It 'is asked for at every write of a failure record, its history or a remediation decision' {
        $checked = 0
        foreach ($module in 'Test.SequenceEngine', 'Test.InnerRunner', 'Test.OuterRunner', 'Test.RecoveryContract', 'Test.Remediation') {
            $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "$module.psm1"), [ref]$null, [ref]$null)
            $writes = @($ast.FindAll({ param($node)
                $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Write-YurunaStateFile', 'Write-YurunaStateFileJson') }, $true))
            foreach ($write in $writes) {
                $elements = @($write.CommandElements)
                $pathIndex = -1
                for ($i = 0; $i -lt $elements.Count; $i++) {
                    if ($elements[$i] -is [Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'Path') { $pathIndex = $i }
                }
                if ($pathIndex -lt 0) { continue }
                $pathText = $elements[$pathIndex + 1].Extent.Text
                if ($pathText -notmatch '(?i)fail|remediation|\.History') { continue }
                $checked++
                $asked = @($elements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'WarnOnFailure' })
                $asked.Count | Should -Be 1 -Because "$module writes $pathText"
            }
        }
        $checked | Should -BeGreaterOrEqual 8
    }
}
