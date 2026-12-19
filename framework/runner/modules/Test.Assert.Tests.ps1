<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42236bc2-fc6c-4607-abaa-81fea9bc8e86
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pester assert scaffold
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
    Test.Assert.psm1 -- every assertion's PASS path and, more importantly, its
    FAIL path.
.DESCRIPTION
    An assertion helper that cannot fail is the one defect that would invalidate
    every other suite in the repo at once: ~2,800 call sites would report green
    while asserting nothing, and no other test could detect it. So each helper
    is checked both ways here, and the fail path is checked by asserting that a
    throw actually happens -- using PowerShell's own try/catch rather than the
    module under test, so the check does not depend on the thing it is checking.

    Check exact names as well as positional calls. PowerShell accepts
    unambiguous prefixes, so a shortened name can bind by accident.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking

    # Deliberately NOT written with the module under test: a helper that never
    # throws would otherwise make its own fail-path tests pass.
    function Test-Throw {
        param([scriptblock]$Script)
        try { & $Script; return $false } catch { return $true }
    }
}

Describe 'Assertion and AST helper parameters' {
    It 'exposes the exact parameter name without a second spelling' {
        $bindings = @{
            'Assert-Null' = 'ActualValue'
            'Assert-NotNull' = 'ActualValue'
            'Assert-NotEqual' = 'ExcludedValue'
            'Assert-Throw' = 'ScriptBlock'
            'Assert-NoFinding' = 'Findings'
            'Get-YurunaTestCommandCallCount' = 'CommandName'
            'Get-YurunaTestFunctionAst' = 'FunctionName'
        }
        foreach ($command in $bindings.Keys) {
            $name = $bindings[$command]
            $parameter = (Get-Command $command -Module Test.Assert).Parameters[$name]
            $parameter.Name | Should -BeExactly $name -Because $command
            $parameter.Aliases | Should -BeNullOrEmpty -Because "$command -$name"
        }
    }
}

Describe 'Assert-True / Assert-False' {
    It 'passes on the condition it names' {
        Assert-True $true
        Assert-False $false
    }
    It 'throws on the condition it denies' {
        (Test-Throw { Assert-True $false })  | Should -BeTrue
        (Test-Throw { Assert-False $true })  | Should -BeTrue
    }
    It 'carries the reason into the failure message' {
        try { Assert-True $false 'the reason'; throw 'unreachable' }
        catch { $_.Exception.Message | Should -Match 'the reason' }
    }
}

Describe 'Assert-Equal compares by VALUE' {
    It 'passes on equal values' {
        Assert-Equal -Expected 1 -Actual 1
        Assert-Equal -Expected 'a' -Actual 'a'
    }
    It 'throws on unequal values' {
        (Test-Throw { Assert-Equal -Expected 1 -Actual 2 }) | Should -BeTrue
    }
    It 'agrees with string comparison on the easy coercions' {
        # `1 -ne '1'` is FALSE: PowerShell coerces the right operand to the left
        # operand's type, so the two semantics agree here. Pinned because the
        # obvious intuition -- that value comparison is stricter about types --
        # is wrong, and a future "simplification" to one helper would lean on it.
        Assert-Equal -Expected 1 -Actual '1'
        Assert-Equal -Expected $true -Actual 'True'
    }

    It 'diverges from string comparison exactly where it matters' {
        # The real gap between the two semantics, and why the coercing suites
        # move to Assert-StringEqual rather than being folded in:
        #   leading zeros / whitespace / float rendering -- value says equal
        Assert-Equal -Expected 1 -Actual '01'
        Assert-Equal -Expected 1.0 -Actual '1.0'
        (Test-Throw { Assert-StringEqual -Expected 1 -Actual '01' }) | Should -BeTrue
        #   null against empty string -- value says DIFFERENT, string says same
        (Test-Throw { Assert-Equal -Expected $null -Actual '' }) | Should -BeTrue
        Assert-StringEqual -Expected $null -Actual ''
    }

    It 'throws on two identical arrays, which string comparison accepts' {
        # The sharpest edge in the whole migration. `-ne` on arrays filters
        # rather than compares, so a value-comparing Assert-Equal REJECTS two
        # equal arrays. Any coercing suite passing arrays would have started
        # failing had it been folded into value semantics instead of moved to
        # Assert-StringEqual.
        (Test-Throw { Assert-Equal -Expected @(1, 2) -Actual @(1, 2) }) | Should -BeTrue
        Assert-StringEqual -Expected @(1, 2) -Actual @(1, 2)
    }
    It 'names both sides in the failure message' {
        try { Assert-Equal -Expected 'want' -Actual 'got'; throw 'unreachable' }
        catch {
            $_.Exception.Message | Should -Match 'want'
            $_.Exception.Message | Should -Match 'got'
        }
    }
}

Describe 'Assert-StringEqual compares renderings' {
    It 'accepts an int against its string rendering' {
        Assert-StringEqual -Expected 1 -Actual '1'
    }
    It 'still throws when the renderings differ' {
        (Test-Throw { Assert-StringEqual -Expected 'a' -Actual 'b' }) | Should -BeTrue
    }
}

Describe 'Assert-NotEqual' {
    It 'passes when the values differ and throws when they match' {
        Assert-NotEqual -ExcludedValue 1 -Actual 2
        (Test-Throw { Assert-NotEqual -ExcludedValue 1 -Actual 1 }) | Should -BeTrue
    }
    It 'takes the excluded value first in positional calls' {
        Assert-NotEqual 1 2
        (Test-Throw { Assert-NotEqual 1 1 }) | Should -BeTrue
    }
}

Describe 'Assert-Null / Assert-NotNull' {
    It 'passes and throws on each side' {
        Assert-Null -ActualValue $null
        Assert-NotNull -ActualValue 'x'
        (Test-Throw { Assert-Null -ActualValue 'x' })    | Should -BeTrue
        (Test-Throw { Assert-NotNull -ActualValue $null }) | Should -BeTrue
    }
    It 'checks the first positional value for null' {
        Assert-Null $null
        Assert-NotNull 'x'
        (Test-Throw { Assert-Null 'x' }) | Should -BeTrue
        (Test-Throw { Assert-NotNull $null }) | Should -BeTrue
    }
}

Describe 'Assert-Match' {
    It 'passes on a match and throws on a miss' {
        Assert-Match -Pattern '^ab' -Actual 'abc'
        (Test-Throw { Assert-Match -Pattern '^zz' -Actual 'abc' }) | Should -BeTrue
    }
}

Describe 'Assert-Throw' {
    It 'passes when the scriptblock throws' {
        Assert-Throw -ScriptBlock { throw 'boom' }
    }
    It 'throws when the scriptblock does NOT throw' {
        (Test-Throw { Assert-Throw -ScriptBlock { 'quiet' } }) | Should -BeTrue
    }
    It 'enforces the message pattern when one is given' {
        Assert-Throw -ScriptBlock { throw 'boom' } -Match 'boom'
        (Test-Throw { Assert-Throw -ScriptBlock { throw 'boom' } -Match 'nope' }) | Should -BeTrue
    }
    It 'runs the first positional script block' {
        Assert-Throw { throw 'boom' }
    }
}

Describe 'Assert-NoFinding' {
    It 'passes on an empty or null list' {
        Assert-NoFinding -Findings @()
        Assert-NoFinding -Findings $null
    }
    It 'throws listing every finding' {
        try { Assert-NoFinding -Findings @('first', 'second') 'header'; throw 'unreachable' }
        catch {
            $_.Exception.Message | Should -Match 'first'
            $_.Exception.Message | Should -Match 'second'
            $_.Exception.Message | Should -Match 'header'
        }
    }
    It 'checks the positional collection of findings' {
        Assert-NoFinding @()
        (Test-Throw { Assert-NoFinding @('x') }) | Should -BeTrue
    }
}

Describe 'the scaffolds' {
    It 'resolves the repo root from a suite directory' {
        $root = Get-YurunaTestRepoRoot -SuiteDirectory (Split-Path -Parent $PSCommandPath)
        (Test-Path -LiteralPath (Join-Path $root 'framework/runner/modules')) | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $root 'framework/tools'))        | Should -BeTrue
    }

    It 'matches the two spellings the suites already use' {
        # Both forms appear ~30 times each across the suites; they must agree,
        # or migrating one to the other would silently repoint every path.
        $hereDir = Split-Path -Parent $PSCommandPath
        $a = (Resolve-Path (Join-Path -Path $hereDir -ChildPath '../../..')).Path
        $b = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $hereDir))
        Get-YurunaTestRepoRoot -SuiteDirectory $hereDir | Should -Be $a
        Get-YurunaTestRepoRoot -SuiteDirectory $hereDir | Should -Be $b
    }

    It 'hands out a fresh empty directory each call, and removes it' {
        $a = New-YurunaTestTempDir
        $b = New-YurunaTestTempDir
        try {
            $a | Should -Not -Be $b
            (Test-Path -LiteralPath $a) | Should -BeTrue
            @(Get-ChildItem -LiteralPath $a).Count | Should -Be 0
        } finally {
            Remove-YurunaTestTempDir $a
            Remove-YurunaTestTempDir $b
        }
        (Test-Path -LiteralPath $a) | Should -BeFalse
    }

    It 'never throws while cleaning up a path that is already gone' {
        # Cleanup runs in finally blocks, where a throw would mask the real
        # failure the test was reporting.
        Remove-YurunaTestTempDir (Join-Path ([IO.Path]::GetTempPath()) 'yuruna-absent-xyz')
        Remove-YurunaTestTempDir $null
    }

    It 'parses a file to an AST and names a file that will not parse' {
        $dir = New-YurunaTestTempDir
        try {
            $good = Join-Path $dir 'good.ps1'
            Set-Content -LiteralPath $good -Value 'function Alpha { 1 }' -Encoding utf8NoBOM
            (Get-YurunaTestFileAst -Path $good) | Should -Not -BeNullOrEmpty

            $bad = Join-Path $dir 'bad.ps1'
            Set-Content -LiteralPath $bad -Value 'function Alpha { ' -Encoding utf8NoBOM
            try { $null = Get-YurunaTestFileAst -Path $bad; throw 'unreachable' }
            catch { $_.Exception.Message | Should -Match 'does not parse' }
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'finds a named function and returns null for an absent one' {
        $dir = New-YurunaTestTempDir
        try {
            $f = Join-Path $dir 'mod.ps1'
            Set-Content -LiteralPath $f -Value "function Alpha { 1 }`nfunction Beta { 2 }" -Encoding utf8NoBOM
            (Get-YurunaTestFunctionAst -Path $f -FunctionName 'Beta').Name | Should -Be 'Beta'
            (Get-YurunaTestFunctionAst -Path $f -FunctionName 'Missing')   | Should -BeNullOrEmpty
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'names a temp directory after the caller prefix, directly under the temp root' {
        # A suite that wraps this helper passes its own prefix, so a directory left
        # behind by a failed run still names the suite it came from.
        $dir = New-YurunaTestTempDir -Prefix 'yrn-sample'
        try {
            $dir | Should -BeOfType ([string])
            $leaf = [IO.Path]::GetFileName($dir)
            $leaf | Should -Match '^yrn-sample-[0-9a-f]{32}$'
            $dir | Should -Be (Join-Path ([IO.Path]::GetTempPath()) $leaf)
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'returns the same AST for an unchanged file and parses again once it changes' {
        # A suite asks for the same file in test after test. The cache has to be
        # invisible to it: one parse per file, never a stale tree.
        $dir = New-YurunaTestTempDir
        try {
            $f = Join-Path $dir 'mod.ps1'
            Set-Content -LiteralPath $f -Value 'function Alpha { 1 }' -Encoding utf8NoBOM
            $first = Get-YurunaTestFileAst -Path $f
            [object]::ReferenceEquals($first, (Get-YurunaTestFileAst -Path $f)) | Should -BeTrue

            # The new text is longer, so the change is seen whatever the file
            # system's timestamp resolution is.
            Set-Content -LiteralPath $f -Value "function Alpha { 1 }`nfunction Beta { 2 }" -Encoding utf8NoBOM
            $second = Get-YurunaTestFileAst -Path $f
            [object]::ReferenceEquals($first, $second) | Should -BeFalse
            (Get-YurunaTestFunctionAst -Ast $second -FunctionName 'Beta').Name | Should -Be 'Beta'
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'throws naming the file when it is missing' {
        # A loader that tolerates a missing file hands back an empty tree, and a
        # guard asserting that something is absent then passes against nothing.
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-absent'
        try {
            $name = 'absent.ps1'
            $missing = Join-Path $dir $name
            try { $null = Get-YurunaTestFileAst -Path $missing; throw 'unreachable' }
            catch { $_.Exception.Message | Should -Match ([regex]::Escape($name)) }
            try { $null = Get-YurunaTestFunctionAst -Path $missing -FunctionName 'Alpha'; throw 'unreachable' }
            catch { $_.Exception.Message | Should -Match ([regex]::Escape($name)) }
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'looks a function up in an AST it is handed, first match in document order' {
        $text = "function Outer {`n    function Inner { 'nested' }`n}`nfunction Inner { 'top' }`nfunction Beta { 2 }"
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
        (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Beta').Name | Should -Be 'Beta'
        (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Inner').Extent.Text | Should -Match 'nested'
        (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Missing') | Should -BeNullOrEmpty
        # -FunctionName is the spelling most suites use, and names match without regard to case.
        (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'beta').Name | Should -Be 'Beta'
        $outer = Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Outer'
        (Get-YurunaTestFunctionAst -Ast $outer -FunctionName 'Inner').Extent.Text | Should -Match 'nested'
    }
}

Describe 'Get-YurunaTestCommandCallCount' {
    BeforeAll {
        # Every line is one way a name can appear in source. The structural guards
        # across the suites assert exact counts, so which of these is an
        # invocation is the contract.
        $script:CallText = @'
Foo
foo -x 1
& Foo
& 'Foo'
. Foo
Yuruna.Common\Foo
& $command
function Foo { Foo }
$block = { Foo }
"text $(Foo)"
Foo.exe
@(1) | ForEach-Object { Foo }
Export-ModuleMember -Function Foo
$sorted = Foo | Sort-Object
& (Get-Module M) { Foo }
# Foo in a comment
'Foo in a string'
'@
        $script:CallAst = [System.Management.Automation.Language.Parser]::ParseInput($script:CallText, [ref]$null, [ref]$null)
    }

    It 'counts every invocation by its static name, at any depth, ignoring case' {
        # Lines 1-5 and 14, plus the calls nested in the function body, the
        # script blocks and the subexpression.
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Foo' | Should -Be 11
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'FOO' | Should -Be 11
    }

    It 'does not count a definition, an export, another command, a comment or a string' {
        # Were any of these counted, the total above would be higher: the
        # definition on line 8, the Export-ModuleMember bareword, Foo.exe, the
        # call through a variable, the comment and the string.
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Foo.exe' | Should -Be 1
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Export-ModuleMember' | Should -Be 1
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName '$command' | Should -Be 0
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Foo in a string' | Should -Be 0
    }

    It 'counts a module-qualified call only under its qualified name' {
        # The qualifier is part of the static name. Folding it away would change
        # every exact count a suite asserts on a file that uses both spellings.
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Yuruna.Common\Foo' | Should -Be 1
    }

    It 'returns zero, as an int, when the command is never called' {
        $count = Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Never-Called'
        $count | Should -Be 0
        $count | Should -BeOfType ([int])
    }

    It 'counts inside the node it is handed, not the whole file' {
        $function = Get-YurunaTestFunctionAst -Ast $script:CallAst -FunctionName 'Foo'
        Get-YurunaTestCommandCallCount -Ast $function -CommandName 'Foo' | Should -Be 1
    }

    It 'accepts both named and positional arguments' {
        Get-YurunaTestCommandCallCount -Ast $script:CallAst -CommandName 'Foo' | Should -Be 11
        Get-YurunaTestCommandCallCount $script:CallAst 'Foo' | Should -Be 11
    }

    It 'rejects a missing AST instead of reporting zero' {
        # A lookup that found no function hands on nothing. Zero calls in nothing
        # would let a "never calls X" guard pass against a function that is gone.
        $failure = $null
        try { $null = Get-YurunaTestCommandCallCount -Ast $null -CommandName 'Foo' } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
    }

    It 'agrees with a direct search of the command nodes, for every command in a real module' {
        # The expression below is the search spelled out. The suites assert exact
        # counts that it defines, so the helper is held to it over a whole module.
        $ast = Get-YurunaTestFileAst -Path (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1')
        $names = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
                ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
        $names.Count | Should -BeGreaterThan 20
        foreach ($name in $names) {
            $expected = @($ast.FindAll({
                        param($n)
                        $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $name
                    }, $true)).Count
            Get-YurunaTestCommandCallCount -Ast $ast -CommandName $name | Should -Be $expected
        }
    }
}

Describe 'Invoke-YurunaTestShell failure diagnostics' {
    It 'reports completion fields when the interpreter cannot be found' {
        $interpreter = 'yuruna-absent-shell-' + [Guid]::NewGuid().ToString('N')
        $failure = $null
        try { $null = Invoke-YurunaTestShell -Body 'exit 0' -Interpreter $interpreter }
        catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.Message | Should -Match ([regex]::Escape($interpreter))
        $failure.Exception.Message | Should -Match 'Started=False'
        $failure.Exception.Message | Should -Match 'StartError='
        $failure.Exception.Message | Should -Not -Match "The property 'Error' cannot be found"
    }
}

Describe 'the browser port-file sharing retry' -Skip:(-not $IsWindows) {
    BeforeAll {
        if (-not ('BrowserPortFileLockFixture' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
public sealed class BrowserPortFileLockFixture : IDisposable {
    private FileStream stream;
    public BrowserPortFileLockFixture(string path) {
        stream = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
    }
    public void ReleaseAfter(int milliseconds) {
        Task.Delay(milliseconds).ContinueWith(_ => Dispose());
    }
    public void Dispose() {
        Interlocked.Exchange(ref stream, null)?.Dispose();
    }
}
'@
        }
    }

    It 'reads the endpoint after a sharing lock clears inside the deadline' {
        $path = Join-Path $TestDrive 'clearing-port'
        [IO.File]::WriteAllText($path, "9222`n/devtools/browser/fixture`n", [Text.UTF8Encoding]::new($false))
        $lock = [BrowserPortFileLockFixture]::new($path)
        try {
            $lock.ReleaseAfter(250)
            $endpoint = & (Get-Module Test.Assert) {
                param($PortFile, $Deadline)
                Wait-YurunaTestBrowserEndpoint -PortFile $PortFile -Deadline $Deadline
            } $path ([DateTime]::UtcNow.AddSeconds(3))
            $endpoint | Should -Be 'ws://127.0.0.1:9222/devtools/browser/fixture'
        } finally { $lock.Dispose() }
    }

    It 'fails by the existing deadline when the sharing lock stays held' {
        $path = Join-Path $TestDrive 'held-port'
        [IO.File]::WriteAllText($path, "9222`n/devtools/browser/fixture`n", [Text.UTF8Encoding]::new($false))
        $lock = [BrowserPortFileLockFixture]::new($path)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $failure = $null
        try {
            try {
                & (Get-Module Test.Assert) {
                    param($PortFile, $Deadline)
                    Wait-YurunaTestBrowserEndpoint -PortFile $PortFile -Deadline $Deadline
                } $path ([DateTime]::UtcNow.AddMilliseconds(300))
            } catch { $failure = $_ }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Be 'the browser did not open a DevTools endpoint'
            $watch.ElapsedMilliseconds | Should -BeLessThan 1500
        } finally { $lock.Dispose() }
    }
}

Describe 'a browser port-file error that is not a sharing lock' {
    # Only the retry is Windows behavior. An error of any other kind leaves the
    # wait at once on every platform, so this case runs on all of them.
    It 'propagates an unrelated port-file access error immediately' {
        $path = Join-Path $TestDrive 'port-is-directory'
        $null = New-Item -ItemType Directory -Path $path
        $failure = $null
        try {
            & (Get-Module Test.Assert) {
                param($PortFile, $Deadline)
                Wait-YurunaTestBrowserEndpoint -PortFile $PortFile -Deadline $Deadline
            } $path ([DateTime]::UtcNow.AddSeconds(3))
        } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        # Reading a directory is refused with the same exception everywhere,
        # but it is the base exception only on Windows: elsewhere .NET hangs
        # the errno beneath it as an inner IOException. Walking down to the
        # refusal reaches the same object on Windows and finds it on the rest.
        $denial = $failure.Exception
        while ($denial -and $denial -isnot [UnauthorizedAccessException]) { $denial = $denial.InnerException }
        $denial | Should -BeOfType ([UnauthorizedAccessException])
    }
}

Describe 'the browser profile stop' -Skip:(-not $IsWindows) {
    BeforeAll {
        # A stand-in for a browser: this shell, idle, carrying a profile
        # directory on its command line the way Chrome carries one.
        $script:HolderScript = Join-Path $TestDrive 'profile-holder.ps1'
        [IO.File]::WriteAllText($script:HolderScript,
            'param([Parameter(ValueFromRemainingArguments)]$Rest) Start-Sleep -Seconds 120',
            [Text.UTF8Encoding]::new($false))
        $script:Shell = (Get-Process -ID $PID).Path

        function Start-ProfileHolder {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Starts only an idle copy of this shell that the test stops again.')]
            param([Parameter(Mandatory)][string]$ProfileDir)
            $start = [Diagnostics.ProcessStartInfo]::new($script:Shell)
            foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $script:HolderScript, "--user-data-dir=$ProfileDir")) {
                $start.ArgumentList.Add($argument)
            }
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            return [Diagnostics.Process]::Start($start)
        }
    }

    It 'stops the process on that profile directory and leaves its neighbor running' {
        # The neighbor's directory starts with the same characters, so a match
        # on the bare prefix would stop it too.
        $owned = Join-Path $TestDrive 'profile'
        $ownedHolder = Start-ProfileHolder -ProfileDir $owned
        $neighbor = Start-ProfileHolder -ProfileDir "$owned-neighbor"
        try {
            $stopped = & (Get-Module Test.Assert) {
                param($Browser, $ProfileDir)
                Stop-YurunaTestBrowserProfile -Browser $Browser -ProfileDir $ProfileDir
            } $script:Shell $owned
            $stopped | Should -Be 1
            $ownedHolder.WaitForExit(5000) | Should -BeTrue
            $neighbor.HasExited | Should -BeFalse
        } finally {
            foreach ($holder in $ownedHolder, $neighbor) {
                if (-not $holder.HasExited) { $holder.Kill() }
                $holder.Dispose()
            }
        }
    }

    It 'stops nothing for a profile directory no process runs on' {
        $bystander = Start-ProfileHolder -ProfileDir (Join-Path $TestDrive 'in-use')
        try {
            $stopped = & (Get-Module Test.Assert) {
                param($Browser, $ProfileDir)
                Stop-YurunaTestBrowserProfile -Browser $Browser -ProfileDir $ProfileDir
            } $script:Shell (Join-Path $TestDrive 'unused')
            $stopped | Should -Be 0
            $bystander.HasExited | Should -BeFalse
        } finally {
            if (-not $bystander.HasExited) { $bystander.Kill() }
            $bystander.Dispose()
        }
    }
}

Describe 'the process environment snapshot' {
    It 'takes an empty name list and restores nothing from it' {
        $saved = Save-YurunaTestEnvironment -Name @()
        Assert-Equal 0 $saved.Count
        Restore-YurunaTestEnvironment -Saved $saved
    }

    It 'puts back every entry and removes what was added, with -All and -RemoveOthers' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_ASSERT_ADDED', 'YURUNA_ASSERT_CHANGED'
        try {
            $env:YURUNA_ASSERT_CHANGED = 'before'
            Remove-Item -LiteralPath Env:YURUNA_ASSERT_ADDED -ErrorAction SilentlyContinue
            $all = Save-YurunaTestEnvironment -All
            $env:YURUNA_ASSERT_ADDED = 'added by the subject'
            $env:YURUNA_ASSERT_CHANGED = 'after'
            Restore-YurunaTestEnvironment -Saved $all -RemoveOthers
            Assert-Null ([Environment]::GetEnvironmentVariable('YURUNA_ASSERT_ADDED')) 'an entry the snapshot does not name is removed'
            Assert-StringEqual 'before' $env:YURUNA_ASSERT_CHANGED 'a changed entry gets its value back'
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
}

Describe 'the scratch home' {
    It 'points $HOME, ~, a module, HOME, USERPROFILE and a child process at a fresh home, and puts them all back' {
        $before = @{ Variable = $HOME; Tilde = (Convert-Path -Path '~'); HOME = [Environment]::GetEnvironmentVariable('HOME'); USERPROFILE = [Environment]::GetEnvironmentVariable('USERPROFILE') }
        $reader = New-Module -Name 'Test.AssertHomeReader' -ScriptBlock { function Get-AssertHomeReaderValue { $HOME } } | Import-Module -PassThru
        $testHome = Enter-YurunaTestHome
        try {
            Assert-True (Test-Path -LiteralPath $testHome.Path -PathType Container) 'the scratch home exists'
            Assert-Equal 0 @(Get-ChildItem -LiteralPath $testHome.Path -Force).Count 'the scratch home starts empty'
            Assert-NotEqual $before.Variable $testHome.Path 'the scratch home is not the previous one'
            Assert-StringEqual $testHome.Path $HOME '$HOME names the scratch home'
            Assert-StringEqual (Convert-Path -LiteralPath $testHome.Path) (Convert-Path -Path '~') '~ resolves to the scratch home'
            Assert-StringEqual $testHome.Path (Get-AssertHomeReaderValue) 'a module reads the scratch home through $HOME'
            Assert-StringEqual $testHome.Path $env:HOME 'HOME names the scratch home'
            Assert-StringEqual $testHome.Path $env:USERPROFILE 'USERPROFILE names the scratch home'
            $childHome = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -Command '$HOME'
            Assert-StringEqual $testHome.Path ([string]$childHome).Trim() 'a child process derives the scratch home'
        } finally {
            Exit-YurunaTestHome $testHome
            Remove-Module -ModuleInfo $reader -Force
        }
        Assert-StringEqual $before.Variable $HOME '$HOME gets its previous value back'
        Assert-StringEqual $before.Tilde (Convert-Path -Path '~') '~ resolves to the previous home again'
        Assert-StringEqual $before.Variable $testHome.Home 'the handle carries the previous $HOME'
        Assert-Equal $before.HOME ([Environment]::GetEnvironmentVariable('HOME')) 'HOME gets its previous value back'
        Assert-Equal $before.USERPROFILE ([Environment]::GetEnvironmentVariable('USERPROFILE')) 'USERPROFILE gets its previous value back, absent included'
        Assert-False (Test-Path -LiteralPath $testHome.Path) 'the scratch home is removed'
    }

    It 'undoes nothing, without throwing, for a home that was never entered' {
        $before = $HOME
        Exit-YurunaTestHome $null
        Assert-StringEqual $before $HOME
    }
}

Describe 'the loopback listeners' {
    It 'starts a listener on a port the system picked, or leaves it unstarted with -NoStart' {
        $listener = New-YurunaTestTcpListener
        try {
            Assert-True $listener.Server.IsBound 'a listener is started unless asked not to be'
            Assert-True (([System.Net.IPEndPoint]$listener.LocalEndpoint).Port -gt 0) 'the system picked a port'
            Assert-StringEqual '127.0.0.1' ([System.Net.IPEndPoint]$listener.LocalEndpoint).Address
        } finally { $listener.Stop() }
        $idle = New-YurunaTestTcpListener -AnyAddress -NoStart
        Assert-False $idle.Server.IsBound 'an unstarted listener holds no port yet'
        Assert-StringEqual '0.0.0.0' ([System.Net.IPEndPoint]$idle.LocalEndpoint).Address
    }

    It 'hands out a port that refuses a connection and that a test can bind at once' {
        $port = Get-YurunaTestFreePort
        $client = [System.Net.Sockets.TcpClient]::new()
        try { Assert-Throw { $client.Connect([System.Net.IPAddress]::Loopback, $port) } }
        finally { $client.Dispose() }
        $listener = New-YurunaTestTcpListener -Port $port
        try { Assert-Equal $port ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port }
        finally { $listener.Stop() }
    }

    It 'joins two ends that carry bytes both ways' {
        $pair = New-YurunaTestSocketPair
        try {
            $pair.Client.GetStream().WriteByte(7)
            Assert-Equal 7 $pair.Server.GetStream().ReadByte()
            $pair.Server.GetStream().WriteByte(9)
            Assert-Equal 9 $pair.Client.GetStream().ReadByte()
        } finally { $pair.Client.Dispose(); $pair.Server.Dispose() }
    }
}

Describe 'the scripted HTTP responder' {
    It 'writes a reply whose length counts UTF-8 bytes and that names a type only when asked' {
        $plain = New-YurunaTestHttpReply -StatusCode 404 -Body "caf$([char]0xE9)"
        Assert-Match '^HTTP/1\.1 404 Not Found\r\n' $plain
        Assert-Match 'Content-Length: 5\r\n' $plain 'four characters, five UTF-8 bytes'
        Assert-False ($plain -match 'Content-Type') 'no type unless one is named'
        $typed = New-YurunaTestHttpReply -Body '{}' -ContentType 'application/json' -Header ([ordered]@{ 'Retry-After' = '0' })
        Assert-Match 'Content-Type: application/json\r\n' $typed
        Assert-Match 'Retry-After: 0\r\n' $typed
    }

    It 'serves its replies in order and hands back each request whole, body included' {
        $responder = Start-YurunaTestHttpResponder -Reply @((New-YurunaTestHttpReply -Body 'first' -ContentType 'text/plain'), (New-YurunaTestHttpReply -StatusCode 500 -Body 'second'))
        try {
            $one = Invoke-WebRequest -Uri "$($responder.BaseUrl)/one" -Method Post -Body 'payload' -SkipHttpErrorCheck
            $two = Invoke-WebRequest -Uri "$($responder.BaseUrl)/two" -SkipHttpErrorCheck
        } finally { $requests = @(Stop-YurunaTestHttpResponder $responder) }
        Assert-Equal 200 $one.StatusCode
        Assert-StringEqual 'first' ([string]$one.Content)
        Assert-Equal 500 $two.StatusCode
        Assert-Equal 2 $requests.Count
        Assert-Match '^POST /one HTTP/1\.1' $requests[0]
        Assert-Match '\r\n\r\npayload$' $requests[0] 'the body arrives behind the head'
        Assert-Match '^GET /two HTTP/1\.1' $requests[1]
        Assert-Equal 'Completed' $responder.Job.State
    }

    It 'routes each request by its text and answers 404 when no route matches' {
        $responder = Start-YurunaTestHttpResponder -RequestCount 2 -Route ([ordered]@{ 'SHA256SUMS' = (New-YurunaTestHttpReply -Body 'sums') })
        try {
            $miss = Invoke-WebRequest -Uri "$($responder.BaseUrl)/image.img" -SkipHttpErrorCheck
            $hit = Invoke-WebRequest -Uri "$($responder.BaseUrl)/SHA256SUMS" -SkipHttpErrorCheck
        } finally { $null = Stop-YurunaTestHttpResponder $responder }
        Assert-Equal 404 $miss.StatusCode
        Assert-Equal 200 $hit.StatusCode
    }

    It 'holds a connection open past a client deadline and lets go when stopped' {
        $responder = Start-YurunaTestHttpResponder -Reply '' -HoldOpen
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        try { Assert-Throw { Invoke-WebRequest -Uri $responder.BaseUrl -TimeoutSec 1 } }
        finally { $null = Stop-YurunaTestHttpResponder $responder }
        Assert-True ($clock.Elapsed.TotalSeconds -lt 10) "the hold ends with the stop, not at its own limit ($($clock.Elapsed.TotalSeconds) s)"
        Assert-Equal 'Completed' $responder.Job.State
    }

    It 'stops a responder nothing called, and a missing one, without throwing' {
        $responder = Start-YurunaTestHttpResponder -Reply (New-YurunaTestHttpReply -Body 'never asked')
        Assert-Equal 0 @(Stop-YurunaTestHttpResponder $responder).Count
        Assert-Equal 0 @(Stop-YurunaTestHttpResponder $null).Count
        Assert-Null (Get-Job -ID $responder.Job.Id -ErrorAction SilentlyContinue) 'the job is removed'
    }
}
