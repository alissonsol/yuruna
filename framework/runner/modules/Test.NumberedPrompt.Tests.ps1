<#PSScriptInfo
.VERSION 2026.12.18
.GUID 429a0138-4da8-433d-a255-a9a00736c55a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test prompt choice confirmation globalization pester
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
    Numbered questions: every answer is 1, 2, ... on every locale, Enter takes
    the default, and a destructive Yes also needs the locale's confirmation word.
#>

BeforeAll {
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Globalization.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Locale.psm1') -Force -DisableNameChecking

    function Use-PromptLocale {
        param([string]$Tag)
        # The first resolution also loads the catalog renderer; only the
        # resolved locale is replaced, so the test does not depend on the
        # checkout's test.config.yml or the runner's UI culture.
        $null = Get-YurunaOperatorLocale
        $context = New-LocaleContext -ConfigLanguage $Tag -ProcessCulture $Tag
        & (Get-Module Yuruna.Globalization) { param($c) $script:OperatorContext = $c } $context
    }

    # Answers are served in order; running out means the code asked more often
    # than the case expects, which is a failure, not a hang.
    function Use-PromptAnswer {
        param([AllowEmptyString()][AllowNull()][object[]]$Answer)
        $script:Answers = [Collections.Generic.Queue[object]]::new()
        foreach ($a in $Answer) { $script:Answers.Enqueue($a) }
        $script:Asked = [Collections.Generic.List[string]]::new()
        $script:Shown = [Collections.Generic.List[string]]::new()
    }
}

Describe 'Password input' {
    It 'shows only the password label on the last line in <Tag>' -ForEach @(
        @{ Tag = 'en-US'; Label = 'Password' }
        @{ Tag = 'pt-BR'; Label = 'Senha' }
        @{ Tag = 'zh-CN'; Label = "`u{5bc6}`u{7801}" }
        @{ Tag = 'he-IL'; Label = "`u{05e1}`u{05d9}`u{05e1}`u{05de}`u{05d4}" }
    ) {
        Use-PromptLocale -Tag $Tag
        $context = Format-YurunaOperatorMessage -Key 'runner.operator_e0b33e122bc96ca1' -Arguments @{ name = 'lab-user' }
        $context | Should -Match 'lab-user'
        Format-YurunaPasswordPrompt -Context $context | Should -BeExactly "$context`n$Label"
        foreach ($key in 'configsync.operator_fd00a4e339d2a5c1', 'runner.operator_13113525af0647bd', 'runner.operator_2d5291a7b88f3857') {
            $field = if ($key -eq 'runner.operator_13113525af0647bd') { 'n' } else { 'name' }
            $prompt = Format-YurunaOperatorMessage -Key $key -Arguments @{ $field = 'lab-host' }
            $prompt | Should -Match 'lab-host'
            $prompt | Should -Match '%u'
            ($prompt -split "`n")[-1] | Should -BeExactly "${Label}: "
        }
    }

    It 'shows the cache account above each masked password field' {
        $path = Join-Path $repoRoot 'operate/service/Move-SquidCache.ps1'
        $scriptText = Get-Content -LiteralPath $path -Raw
        $start = $scriptText.IndexOf('if (-not $OldPassword)')
        $end = $scriptText.IndexOf('if (-not $OldPassword -or -not $NewPassword)')
        $read = [scriptblock]::Create($scriptText.Substring($start, $end - $start))
        $OldUser = 'first'; $NewUser = 'second'
        $OldAddress = 'old.example'; $NewAddress = 'new.example'
        $OldPassword = $NewPassword = ''
        $null = $OldUser, $NewUser, $OldAddress, $NewAddress, $OldPassword, $NewPassword
        Use-PromptAnswer -Answer @()
        Mock Read-Host { $script:Asked.Add($Prompt); 'fixture' }
        . $read
        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $MaskInput }
        $script:Asked[0] | Should -Match "first@old[.]example.*`nPassword$"
        $script:Asked[1] | Should -Match "second@new[.]example.*`nPassword$"
        . $read
        $script:Asked | Should -HaveCount 2
    }

    It 'shows two password fields for the new account and masks the input' {
        Use-PromptLocale -Tag 'en-US'
        $path = Join-Path $repoRoot 'operate/New-LocalTestUser.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $read = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Read-NewPassword' }, $true)
        . ([scriptblock]::Create($read.Extent.Text))
        Use-PromptAnswer -Answer @()
        Mock Read-Host {
            $script:Asked.Add($Prompt)
            [Net.NetworkCredential]::new('', 'fixture').SecurePassword
        }
        Read-NewPassword -Name 'lab-user' | Should -BeExactly 'fixture'
        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $AsSecureString }
        $script:Asked | Should -HaveCount 2
        $script:Asked[0] | Should -Match "lab-user.*`nPassword$"
        $script:Asked[1] | Should -Match "password again[.]`nPassword$"
    }
}

Describe 'Read-YurunaChoice' {
    BeforeEach {
        Use-PromptLocale -Tag 'en-US'
        Mock -ModuleName Yuruna.Globalization Read-Host {
            $script:Asked.Add([string]$Prompt)
            if ($script:Answers.Count -eq 0) { throw 'Asked more often than expected.' }
            $script:Answers.Dequeue()
        }
        Mock -ModuleName Yuruna.Globalization Write-YurunaPromptLine { $script:Shown.Add($Text) }
    }

    It 'numbers the options, marks the default and takes it on Enter' {
        Use-PromptAnswer -Answer @('')
        Read-YurunaChoice -Question 'Where?' -Option @('Here', 'There') -Default 2 | Should -Be 2
        $script:Shown | Should -Be @('Where?', '  [1] Here', '  [2] There (default)')
        $script:Asked | Should -Be @('Choice')
    }

    It 'returns the number typed, with surrounding spaces ignored' {
        Use-PromptAnswer -Answer @(' 1 ')
        Read-YurunaChoice -Question 'Where?' -Option @('Here', 'There') -Default 2 | Should -Be 1
    }

    It 'reads a full-width digit as the same number' {
        Use-PromptAnswer -Answer @([string][char]0xFF12)
        Read-YurunaChoice -Question 'Where?' -Option @('Here', 'There') | Should -Be 2
    }

    It 'asks again with the valid range after <Answer>' -ForEach @(
        @{ Answer = 'y' }, @{ Answer = '3' }, @{ Answer = '0' }, @{ Answer = '-1' }, @{ Answer = '+1' }, @{ Answer = '1.0' }
    ) {
        Use-PromptAnswer -Answer @($Answer, '1')
        Read-YurunaChoice -Question 'Where?' -Option @('Here', 'There') -Default 2 | Should -Be 1
        $script:Asked.Count | Should -Be 2
        $script:Shown[-1] | Should -Be '  Enter a number between 1 and 2.'
    }

    It 'refuses a default that names no option, before asking' {
        Use-PromptAnswer -Answer @()
        { Read-YurunaChoice -Question 'Where?' -Option @('Here', 'There') -Default 3 } | Should -Throw '*Default 3 names no option*'
        $script:Asked.Count | Should -Be 0
    }

    It 'fails instead of looping when the input is closed' {
        Use-PromptAnswer -Answer @(, $null)
        { Read-YurunaChoice -Question 'Where?' -Option @('Here', 'There') } | Should -Throw '*Input closed while asking: Where?*'
    }
}

Describe 'Read-YurunaYesNo' {
    BeforeEach {
        Use-PromptLocale -Tag 'en-US'
        Mock -ModuleName Yuruna.Globalization Read-Host {
            $script:Asked.Add([string]$Prompt)
            if ($script:Answers.Count -eq 0) { throw 'Asked more often than expected.' }
            $script:Answers.Dequeue()
        }
        Mock -ModuleName Yuruna.Globalization Write-YurunaPromptLine { $script:Shown.Add($Text) }
    }

    It 'offers [1] Yes and [2] No, defaulting to No' {
        Use-PromptAnswer -Answer @('')
        Read-YurunaYesNo -Question 'Proceed?' | Should -BeFalse
        $script:Shown | Should -Be @('Proceed?', '  [1] Yes', '  [2] No (default)')
    }

    It 'returns <Expected> for <Answer>' -ForEach @(
        @{ Answer = '1'; Expected = $true }, @{ Answer = '2'; Expected = $false }
    ) {
        Use-PromptAnswer -Answer @($Answer)
        Read-YurunaYesNo -Question 'Proceed?' | Should -Be $Expected
    }

    It 'takes Yes on Enter with -DefaultYes' {
        Use-PromptAnswer -Answer @('')
        Read-YurunaYesNo -Question 'Proceed?' -DefaultYes | Should -BeTrue
        $script:Shown | Should -Be @('Proceed?', '  [1] Yes (default)', '  [2] No')
    }

    It 'does not accept a letter as an answer' {
        Use-PromptAnswer -Answer @('y', '2')
        Read-YurunaYesNo -Question 'Proceed?' | Should -BeFalse
        $script:Asked.Count | Should -Be 2
    }

    It 'shows the labels in the operator locale with the same numbers' {
        Use-PromptLocale -Tag 'pt-BR'
        Use-PromptAnswer -Answer @('1')
        Read-YurunaYesNo -Question 'Continuar?' | Should -BeTrue
        $script:Shown | Should -Be @('Continuar?', '  [1] Sim', "  [2] N`u{E3}o (padr`u{E3}o)")
        $script:Asked | Should -Be @("Op`u{E7}`u{E3}o")
    }

    Context '-Destructive' {
        It 'cancels a pool worker conversion when the operator types Yes without CONFIRM' {
            $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
            $source = [IO.File]::ReadAllText((Join-Path $repoRoot 'operate/pool/ConvertTo-PoolWorker.ps1'))
            $start = $source.IndexOf('# --- REGION: 1b. Consent', [StringComparison]::Ordinal)
            $start | Should -BeGreaterThan -1
            $end = $source.IndexOf('# --- REGION: 2. Sync configuration from the reference host', $start, [StringComparison]::Ordinal)
            $end | Should -BeGreaterThan $start

            # Exercise the entry point's consent without touching the vault or VMs.
            $prelude = @'
param($Answers, $Asked, $Shown)
function Test-YurunaCanPrompt { return $true }
$ReferenceHost = '192.0.2.41'
$toRetire = @(@{ DisplayName = 'fixture VM' })
$toClear = @()
$servedShare = @()
'@
            $probe = Join-Path $TestDrive 'convert-worker-consent.ps1'
            [IO.File]::WriteAllText($probe, $prelude + "`n" + $source.Substring($start, $end - $start) + "`nexit 97`n")
            Use-PromptAnswer -Answer @('1', 'no')

            $out = & $probe -Answers $script:Answers -Asked $script:Asked -Shown $script:Shown 6>&1
            $LASTEXITCODE | Should -Be 0 -Because 'cancellation exits before configuration sync'
            $script:Asked | Should -Be @('Choice', 'Please confirm this destructive action typing CONFIRM')
            $cancel = Format-YurunaOperatorMessage -Key 'runner.operator_2b91fa5b6a130260'
            @($out | ForEach-Object { "$_" }) | Should -Contain $cancel
        }

        It 'keeps the default at No even with -DefaultYes' {
            Use-PromptAnswer -Answer @('')
            Read-YurunaYesNo -Question 'Delete?' -DefaultYes -Destructive | Should -BeFalse
            $script:Shown | Should -Be @('Delete?', '  [1] Yes', '  [2] No (default)')
            $script:Asked.Count | Should -Be 1
        }

        It 'asks for no confirmation word after No' {
            Use-PromptAnswer -Answer @('2')
            Read-YurunaYesNo -Question 'Delete?' -Destructive | Should -BeFalse
            $script:Asked.Count | Should -Be 1
        }

        It 'counts Yes only after the confirmation word is typed' {
            Use-PromptAnswer -Answer @('1', ' CONFIRM ')
            Read-YurunaYesNo -Question 'Delete?' -Destructive | Should -BeTrue
            $script:Asked | Should -Be @('Choice', 'Please confirm this destructive action typing CONFIRM')
            $script:Shown[-1] | Should -Be 'Confirmed. Proceeding; this can take a while.' -Because 'the operator must see that the action started'
        }

        It 'declines when the confirmation is <Typed>' -ForEach @(
            @{ Typed = 'confirm' }, @{ Typed = '' }, @{ Typed = 'YES' }, @{ Typed = '1' }, @{ Typed = $null }
        ) {
            Use-PromptAnswer -Answer @('1', $Typed)
            Read-YurunaYesNo -Question 'Delete?' -Destructive | Should -BeFalse
            $script:Shown | Should -Not -Contain 'Confirmed. Proceeding; this can take a while.'
        }

        It 'asks for the word of the operator locale' {
            Use-PromptLocale -Tag 'pt-BR'
            Use-PromptAnswer -Answer @('1', 'CONFIRMAR')
            Read-YurunaYesNo -Question 'Excluir?' -Destructive | Should -BeTrue
            $script:Asked[-1] | Should -Be "Confirme esta a`u{E7}`u{E3}o destrutiva digitando CONFIRMAR"
            $script:Shown[-1] | Should -Be 'Confirmado. Prosseguindo; isso pode levar algum tempo.'
        }
    }
}

Describe 'Callers of the numbered questions' {
    # The helpers are reached only through an import, and an import made inside
    # another module is invisible to its caller: a script that relies on one
    # fails at its first question, on the console where an operator waits.
    It 'imports Yuruna.Globalization in every file that asks one' {
        $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        $missing = foreach ($root in 'install', 'operate', 'framework/runner', 'framework/host', 'framework/automation') {
            foreach ($file in Get-ChildItem -LiteralPath (Join-Path $repoRoot $root) -Recurse -File -Include '*.ps1', '*.psm1') {
                if ($file.Name -like '*.Tests.ps1' -or $file.Name -eq 'Yuruna.Globalization.psm1') { continue }
                $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
                $commands = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true))
                $asks = @($commands | Where-Object { $_.GetCommandName() -in 'Read-YurunaChoice', 'Read-YurunaYesNo' })
                if ($asks.Count -eq 0) { continue }
                $imports = @($commands | Where-Object { $_.GetCommandName() -eq 'Import-Module' -and $_.Extent.Text -like '*Yuruna.Globalization.psm1*' })
                if ($imports.Count -eq 0) { [IO.Path]::GetRelativePath($repoRoot, $file.FullName) }
            }
        }
        @($missing) | Should -BeNullOrEmpty
    }
}
