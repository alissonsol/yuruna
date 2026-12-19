<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42bac1db-129d-4eb2-b959-5f0109738abb
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test windows installer winget powershell upgrade version pester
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
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Test-local Get-Module stands in for the module list the installer reads.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Extracted installer functions read fixture variables through dynamic scope.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stubs keep the signatures the installer calls.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Fixture builders write only under TestDrive.')]
[CmdletBinding()]
param()
<#
.SYNOPSIS
    The Windows installer moves what it manages to the newest version its
    source offers and says what is still behind.
.DESCRIPTION
    A run under pwsh cannot upgrade the pwsh it runs in, so it leaves the
    upgrade to a Windows PowerShell script that waits for it to exit. The
    functions are taken from install/Install-YurunaHyperVHost.ps1 by name. The helper
    script runs for real on Linux, against a fake winget and a fake pwsh on
    PATH; those shell fakes cannot run on Windows, so those cases skip there.
#>
BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
    $script:Installer = Join-Path $script:RepoRoot 'install/Install-YurunaHyperVHost.ps1'
    foreach ($name in 'ConvertFrom-WingetListRow', 'Get-PwshMachineRecovery', 'Get-PwshUpgradePlan', 'New-PwshUpgradeHelperScript', 'Get-LastPwshUpgradeResult',
        'Format-NewerVersionReport', 'Get-YurunaModulePinVersion', 'Install-YurunaYamlModule') {
        $ast = Get-YurunaTestFunctionAst -Path $script:Installer -FunctionName $name
        if (-not $ast) { throw "install/Install-YurunaHyperVHost.ps1 no longer defines $name." }
        . ([scriptblock]::Create($ast.Extent.Text))
    }
    $script:InstallerAst = Get-YurunaTestFileAst -Path $script:Installer
    $script:Pwsh = (Get-Process -ID $PID).Path

    function New-UpgradeFake {
        # A fake winget that records its arguments, whether the waited-on
        # process was still alive when it ran, and exits with the given code;
        # a fake pwsh that reports a version, or records a handoff window.
        param([string]$Root, [int]$WingetExit = 0, [int]$WatchPid = 0, [string]$PwshVersion = '7.6.9')
        $bin = Join-Path $Root 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        $winget = Join-Path $bin 'winget'
        Set-Content -LiteralPath $winget -Value @"
#!/bin/sh
printf '%s\n' "`$*" >> '$Root/winget.args'
if [ $WatchPid -gt 0 ] && kill -0 $WatchPid 2>/dev/null; then echo alive >> '$Root/winget.args'; fi
echo 'Successfully installed'
exit $WingetExit
"@
        $pwsh = Join-Path $bin 'pwsh'
        Set-Content -LiteralPath $pwsh -Value @"
#!/bin/sh
case "`$*" in
  *-EncodedCommand*) printf '%s\n' "`$*" >> '$Root/handoff.args' ;;
  *) echo '$PwshVersion' ;;
esac
"@
        & chmod +x $winget $pwsh
        return $bin
    }

    function Invoke-UpgradeHelper {
        param([string]$Root, [string]$Text, [string]$Bin)
        $file = Join-Path $Root 'upgrade-powershell.ps1'
        [IO.File]::WriteAllText($file, $Text)
        $prior = Save-YurunaTestEnvironment -Name 'PATH'
        try {
            $env:PATH = $Bin + [IO.Path]::PathSeparator + $prior['PATH']
            $null = & $script:Pwsh -NoLogo -NoProfile -File $file 2>&1
            return $LASTEXITCODE
        } finally {
            Restore-YurunaTestEnvironment -Saved $prior
        }
    }
}

Describe 'winget list rows (Windows installer)' {
    It 'reads the installed and the available version from a row whose headers are in another language' {
        $row = ConvertFrom-WingetListRow -ID 'Microsoft.PowerShell' -Line @(
            '   - ', '   \ ',
            'Nome                Id                    Versao   Disponivel Origem',
            '-----------------------------------------------------------------------',
            'PowerShell 7-x64    Microsoft.PowerShell  7.6.6.0  7.6.9.0    winget')
        Assert-Equal '7.6.6.0' $row.Installed
        Assert-Equal '7.6.9.0' $row.Available
    }

    It 'reads a row with nothing newer as current' {
        $row = ConvertFrom-WingetListRow -ID 'Git.Git' -Line @('Git  Git.Git  2.56.0.4  winget')
        Assert-Equal '2.56.0.4' $row.Installed
        Assert-Null $row.Available 'no Available column value means winget has nothing newer'
    }

    It 'keeps a version winget can only bound as one value' {
        $row = ConvertFrom-WingetListRow -ID 'Vendor.App' -Line @('Some App  Vendor.App  < 1.2.3  1.3.0  winget')
        Assert-Equal '< 1.2.3' $row.Installed
        Assert-Equal '1.3.0' $row.Available
    }

    It 'answers nothing when <Case>' -TestCases @(
        @{ Case = 'the package is not listed'; Line = @('No installed package found matching input criteria.') }
        @{ Case = 'only a longer id starts with the one asked for'; Line = @('PowerShell Preview  Microsoft.PowerShell.Preview  7.7.0.1  winget') }
        @{ Case = 'winget printed nothing'; Line = @() }
    ) {
        param($Case, $Line)
        Assert-Null (ConvertFrom-WingetListRow -ID 'Microsoft.PowerShell' -Line $Line) $Case
    }
}

Describe 'PowerShell upgrade after a run under pwsh' {
    It 'plans the upgrade when winget offers a newer PowerShell to a run under pwsh' {
        $plan = Get-PwshUpgradePlan -Edition 'Core' -Listed ([pscustomobject]@{ Installed = '7.6.6.0'; Available = '7.6.9.0' })
        Assert-Equal '7.6.6.0' $plan.From
        Assert-Equal '7.6.9.0' $plan.To
    }

    It 'plans nothing when <Case>' -TestCases @(
        @{ Case = 'the run is under Windows PowerShell, whose bootstrap upgrades pwsh'; Edition = 'Desktop'; Listed = [pscustomobject]@{ Installed = '7.6.6.0'; Available = '7.6.9.0' } }
        @{ Case = 'winget has nothing newer'; Edition = 'Core'; Listed = [pscustomobject]@{ Installed = '7.6.9.0'; Available = $null } }
        @{ Case = 'winget did not list PowerShell'; Edition = 'Core'; Listed = $null }
    ) {
        param($Case, $Edition, $Listed)
        Assert-Null (Get-PwshUpgradePlan -Edition $Edition -Listed $Listed) $Case
    }

    It 'uses the running interpreter version when winget describes a different copy' {
        $listed = [pscustomobject]@{ Installed = '7.6.11.0'; Available = '7.7.1.0' }
        Assert-Null (Get-PwshUpgradePlan -Edition 'Core' -Listed $listed -RunningVersion '7.7.1') 'an active 7.7.1 already meets 7.7.1.0'
        $plan = Get-PwshUpgradePlan -Edition 'Core' -Listed $listed -RunningVersion '7.7.0'
        Assert-Equal '7.7.0' $plan.From
        Assert-Equal '7.7.1.0' $plan.To
    }

    It 'reports a newer installed package as an activation gap when winget has nothing newer' {
        $listed = [pscustomobject]@{ Installed = '7.7.1.0'; Available = $null }
        $plan = Get-PwshUpgradePlan -Edition 'Core' -Listed $listed -RunningVersion '7.7.0'
        Assert-NotNull $plan 'the installed package is newer than the active interpreter'
        Assert-True $plan.ActivationPending 'the PATH or registration needs recovery, not another upgrade'
        Assert-Equal '7.7.0' $plan.From
        Assert-Equal '7.7.1.0' $plan.To
    }

    It 'writes a helper script that Windows PowerShell 5.1 can parse and that keeps quoted paths whole' {
        $text = New-PwshUpgradeHelperScript -InstallerProcessID 4242 -UpgradeLogPath "C:\ProgramData\Yuruna\logs\it's.pwsh-upgrade.log" `
            -From '7.6.6.0' -To '7.6.9.0' -HandoffCommand 'QQBCAEMA' -HelperDirectory 'C:\ProgramData\yuruna\pwsh-upgrade-x'
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        Assert-Equal 0 @($errors).Count 'the helper parses'
        $newer = @($tokens | Where-Object { $_.Kind -in 'QuestionDot', 'QuestionLBracket', 'QuestionQuestion', 'QuestionQuestionEquals', 'AndAnd', 'OrOr', 'QuestionMark' })
        Assert-Equal 0 $newer.Count 'nothing PowerShell 5.1 lacks'
        $log = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$log' }, $true)
        Assert-Equal "C:\ProgramData\Yuruna\logs\it's.pwsh-upgrade.log" $log.Right.Expression.Value
        Assert-Match "upgrade --id 'Microsoft.PowerShell' --exact --silent --source winget" $text 'it upgrades the one package, from the winget source'
    }

    It 'waits for the installer to exit, then upgrades and records the result' -Skip:$IsWindows {
        $root = Join-Path $TestDrive 'waits'
        $installer = Start-Process -FilePath 'sleep' -ArgumentList '2' -PassThru
        $bin = New-UpgradeFake -Root $root -WatchPid $installer.Id
        $log = Join-Path $root 'install.pwsh-upgrade.log'
        $text = New-PwshUpgradeHelperScript -InstallerProcessID $installer.Id -UpgradeLogPath $log -From '7.6.6.0' -To '7.6.9.0' -WaitSeconds 60 -PwshName (Join-Path $bin 'pwsh')
        $code = Invoke-UpgradeHelper -Root $root -Text $text -Bin $bin
        Assert-Equal 0 $code
        $calls = @(Get-Content -LiteralPath (Join-Path $root 'winget.args'))
        Assert-Equal 'upgrade --id Microsoft.PowerShell --exact --silent --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity' $calls[0]
        Assert-False ($calls -contains 'alive') 'winget ran only after the installer had exited'
        $lines = @(Get-Content -LiteralPath $log)
        Assert-Match 'PowerShell 7\.6\.6\.0 -> 7\.6\.9\.0: waiting for the installer \(process \d+\) to exit$' $lines[0]
        Assert-Match '\sRESULT: upgraded \(winget exit 0\); pwsh is now 7\.6\.9$' $lines[-1]
        Assert-False (Test-Path -LiteralPath (Join-Path $root 'handoff.args')) 'no window was asked for'
    }

    It 'checks the active version after winget exits successfully' -Skip:$IsWindows -ForEach @(
        @{ Case = 'stale'; Observed = '7.7.0' }
        @{ Case = 'unknown'; Observed = '' }
    ) {
        $root = Join-Path $TestDrive "upgrade-$Case"
        $bin = New-UpgradeFake -Root $root -PwshVersion $Observed
        $log = Join-Path $root 'install.pwsh-upgrade.log'
        $gone = Start-Process -FilePath 'true' -PassThru
        $gone.WaitForExit()
        $text = New-PwshUpgradeHelperScript -InstallerProcessID $gone.Id -UpgradeLogPath $log -From '7.7.0' -To '7.7.1.0' -PwshName (Join-Path $bin 'pwsh')
        $code = Invoke-UpgradeHelper -Root $root -Text $text -Bin $bin
        Assert-Equal 1 $code 'a native success exit cannot confirm that the active interpreter changed'
        $lines = @(Get-Content -LiteralPath $log)
        Assert-Match 'RESULT: target version not active' $lines[-1]
        Assert-Match 'Add-AppxProvisionedPackage' ($lines -join "`n") 'the log gives machine-wide MSIX recovery guidance'
    }

    It 'does not upgrade while the installer is still running past its bound' -Skip:$IsWindows {
        $root = Join-Path $TestDrive 'bound'
        $installer = Start-Process -FilePath 'sleep' -ArgumentList '60' -PassThru
        try {
            $bin = New-UpgradeFake -Root $root
            $log = Join-Path $root 'install.pwsh-upgrade.log'
            $text = New-PwshUpgradeHelperScript -InstallerProcessID $installer.Id -UpgradeLogPath $log -From '7.6.6.0' -To '7.6.9.0' -WaitSeconds 1 -PwshName (Join-Path $bin 'pwsh')
            $code = Invoke-UpgradeHelper -Root $root -Text $text -Bin $bin
            Assert-Equal 1 $code
            Assert-False (Test-Path -LiteralPath (Join-Path $root 'winget.args')) 'winget never ran'
            Assert-Match '\sRESULT: not run -- the installer was still running after' (@(Get-Content -LiteralPath $log)[-1])
        } finally {
            Stop-Process -ID $installer.Id -Force -ErrorAction SilentlyContinue
        }
    }

    It 'names a failed upgrade, then opens the next-steps window and removes its folder' -Skip:$IsWindows {
        $root = Join-Path $TestDrive 'failed'
        $bin = New-UpgradeFake -Root $root -WingetExit 1
        $helperDir = Join-Path $root 'helper'
        $null = New-Item -ItemType Directory -Path $helperDir -Force
        $log = Join-Path $root 'install.pwsh-upgrade.log'
        # A process id that has already exited: the helper does not wait.
        $gone = Start-Process -FilePath 'true' -PassThru
        $gone.WaitForExit()
        $text = New-PwshUpgradeHelperScript -InstallerProcessID $gone.Id -UpgradeLogPath $log -From '7.6.6.0' -To '7.6.9.0' `
            -HandoffCommand 'SABJAA==' -HelperDirectory $helperDir -PwshName (Join-Path $bin 'pwsh')
        $null = Invoke-UpgradeHelper -Root $root -Text $text -Bin $bin
        Assert-Match '\sRESULT: failed \(winget exit 1\); pwsh is now 7\.6\.9$' (@(Get-Content -LiteralPath $log)[-1])
        # The window is started, not waited on: give the fake a moment to record it.
        $handoff = Join-Path $root 'handoff.args'
        $deadline = [datetime]::UtcNow.AddSeconds(10)
        while (-not (Test-Path -LiteralPath $handoff) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
        Assert-Equal '-NoExit -NoLogo -EncodedCommand SABJAA==' (@(Get-Content -LiteralPath $handoff)[0])
        Assert-False (Test-Path -LiteralPath $helperDir) 'the helper removes its folder'
    }

    It 'the next run reads the result the newest upgrade log ends with' {
        $dir = Join-Path $TestDrive 'logs'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $older = Join-Path $dir 'windows.hyper-v.install.20261101-000000.pwsh-upgrade.log'
        $newer = Join-Path $dir 'windows.hyper-v.install.20261108-000000.pwsh-upgrade.log'
        Set-Content -LiteralPath $older -Value @('2026-11-01T00:00:00Z waiting', '2026-11-01T00:01:00Z RESULT: failed (winget exit 1); pwsh is now 7.6.6')
        Set-Content -LiteralPath $newer -Value @('2026-11-08T00:00:00Z waiting', '2026-11-08T00:01:00Z RESULT: upgraded (winget exit 0); pwsh is now 7.6.9')
        (Get-Item -LiteralPath $older).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-7)
        $last = Get-LastPwshUpgradeResult -LogDirectory $dir
        Assert-Equal $newer $last.Path
        Assert-Equal 'RESULT: upgraded (winget exit 0); pwsh is now 7.6.9' $last.Result
        Set-Content -LiteralPath $newer -Value @('2026-11-08T00:00:00Z waiting')
        Assert-Match '^no RESULT line' (Get-LastPwshUpgradeResult -LogDirectory $dir).Result 'an unfinished upgrade says so'
        Assert-Null (Get-LastPwshUpgradeResult -LogDirectory (Join-Path $TestDrive 'none')) 'no folder, nothing to read'
    }

    It 'with an upgrade scheduled, the next-steps window opens after the upgrade, not before it' {
        $branch = $script:InstallerAst.Find({
                param($n)
                $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses.Count -ge 2 -and
                $n.Clauses[0].Item1.Extent.Text -eq '$script:PwshUpgrade' -and $n.Clauses[0].Item2.Extent.Text -match 'HandoffCommand = \$encoded'
            }, $true)
        Assert-NotNull $branch 'the handoff decides on the scheduled upgrade first'
        $opens = { param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Process' -and $n.Extent.Text -match "'-NoExit'" }
        Assert-Null ($branch.Clauses[0].Item2.Find($opens, $true)) 'no window opens while the upgrade is pending'
        Assert-NotNull ($branch.Clauses[1].Item2.Find($opens, $true)) 'without an upgrade the window opens as before'
    }
}

Describe 'Windows ADK servicing families (Windows installer)' {
    It 'chooses only the newest patch in the <Case> deployment family' -ForEach @(
        @{ Case = 'fresh'; Installed = ''; Expected = '10.1.26100.9999' }
        @{ Case = 'existing 26100'; Installed = '10.1.26100.2454'; Expected = '10.1.26100.9999' }
        @{ Case = 'existing 28000'; Installed = '10.1.28000.1'; Expected = '10.1.28000.4000' }
        @{ Case = 'newer than the source'; Installed = '10.1.26100.10000'; Expected = '10.1.26100.10000' }
    ) {
        $ast = Get-YurunaTestFunctionAst -Path $script:Installer -FunctionName 'Get-WindowsAdkTargetVersion'
        Assert-NotNull $ast 'ADK selection must filter versions within the deployment compatibility family'
        . ([scriptblock]::Create($ast.Extent.Text))
        function winget {
            $global:LASTEXITCODE = 0
            'Version', '-----------------', '10.1.28000.4000', '10.1.28000.3481', '10.1.26100.9999', '10.1.26100.9457', '10.1.26100.2454'
        }
        Assert-Equal ([version]$Expected) (Get-WindowsAdkTargetVersion -Installed $Installed)
    }

    It 'uses the verified patched release when the listing is unavailable' {
        $ast = Get-YurunaTestFunctionAst -Path $script:Installer -FunctionName 'Get-WindowsAdkTargetVersion'
        . ([scriptblock]::Create($ast.Extent.Text))
        function winget { $global:LASTEXITCODE = 1 }
        Assert-Equal ([version]'10.1.26100.9457') (Get-WindowsAdkTargetVersion -Installed '')
        Assert-Equal ([version]'10.1.28000.3481') (Get-WindowsAdkTargetVersion -Installed '10.1.28000.1')
    }
}

Describe 'Tesseract package selection (Windows installer)' {
    It 'uses the current WinGet ID only for the safe <Case> path' -ForEach @(
        @{ Case = 'fresh install'; Registered = ''; Legacy = $false; ActivePath = ''; ActiveVersion = ''; Action = 'install' }
        @{ Case = 'managed update'; Registered = '5.5.3'; Legacy = $false; ActivePath = 'machine'; ActiveVersion = '5.5.3'; Action = 'install' }
        @{ Case = 'unmatched legacy'; Registered = ''; Legacy = $true; ActivePath = 'machine'; ActiveVersion = '5.4.0'; Action = 'legacy' }
        @{ Case = 'newer binary'; Registered = '5.5.3'; Legacy = $false; ActivePath = 'machine'; ActiveVersion = '5.6.0'; Action = 'keep' }
        @{ Case = 'unverified binary'; Registered = '5.5.3'; Legacy = $false; ActivePath = 'machine'; ActiveVersion = ''; Action = 'keep' }
        @{ Case = 'operator path'; Registered = '5.5.3'; Legacy = $false; ActivePath = 'user'; ActiveVersion = '5.6.0'; Action = 'keep' }
    ) {
        $source = [IO.File]::ReadAllText($script:Installer)
        $start = $source.IndexOf('# --- REGION: Tesseract package selection', [StringComparison]::Ordinal)
        $end = $source.IndexOf('# --- REGION: Host metrics exporter', $start, [StringComparison]::Ordinal)
        $selection = [scriptblock]::Create($source.Substring($start, $end - $start))
        function Get-WingetPackageVersion {
            param([string]$ID)
            if ($ID -eq 'tesseract-ocr.tesseract' -and $Registered) { [pscustomobject]@{ Installed = $Registered } }
            if ($ID -eq 'UB-Mannheim.TesseractOCR' -and $Legacy) { [pscustomobject]@{ Installed = '5.4.0.20240606' } }
        }
        function Find-YurunaTesseract {
            param([switch]$MachineOnly)
            if ($MachineOnly) { 'machine' } else { $ActivePath }
        }
        function Get-YurunaTesseractVersion {
            param([string]$Path, [switch]$ManagedMachine)
            if ($Path -eq 'user' -and $ManagedMachine) { throw 'A user executable must never be probed as a managed machine binary.' }
            if ($ActiveVersion) { [version]$ActiveVersion }
        }
        function Install-WingetPackage {
            param([string]$ID, [string]$FriendlyName)
            Assert-Equal 'tesseract-ocr.tesseract' $ID
            Assert-Equal 'Tesseract OCR' $FriendlyName
            'install'
        }
        function Write-InstallerWarning { param([string]$Message) if ($Message -match 'legacy installation was kept') { 'legacy' } }
        function Write-Step { param([string]$Message) if ($Message -match 'keeping Tesseract') { 'keep' } }
        Assert-Equal $Action (& $selection)
    }

    It 'warns about missing upstream fixes for <Case> without stopping the install' -ForEach @(
        @{ Case = '5.5.3'; Version = '5.5.3'; Warn = $true }
        @{ Case = 'an unknown active version'; Version = ''; Warn = $true }
        @{ Case = '5.5.5'; Version = '5.5.5'; Warn = $false }
    ) {
        $source = [IO.File]::ReadAllText($script:Installer)
        $start = $source.IndexOf("Write-Step 'Refreshing PATH in current session'", [StringComparison]::Ordinal)
        $start = $source.IndexOf('$tesseractPath = Find-YurunaTesseract', $start, [StringComparison]::Ordinal)
        $end = $source.IndexOf('# An executable in another user', $start, [StringComparison]::Ordinal)
        $advisory = [scriptblock]::Create($source.Substring($start, $end - $start))
        function Find-YurunaTesseract { param([switch]$MachineOnly) if (-not $MachineOnly) { 'operator' } }
        function Get-WingetPackageVersion { param([string]$ID) if ($ID -ne 'tesseract-ocr.tesseract') { throw 'Unexpected package.' } }
        function Get-YurunaTesseractVersion {
            param([string]$Path, [switch]$ManagedMachine)
            Assert-Equal 'operator' $Path
            Assert-False $ManagedMachine.IsPresent
            if ($Version) { [version]$Version }
        }
        function Write-InstallerWarning { param([string]$Message) $Message }
        $out = & $advisory
        if ($Warn) { Assert-Match 'releases below 5\.5\.5 lack upstream security fixes' $out } else { Assert-Null $out }
    }
}

Describe 'Newer versions available (Windows installer)' {
    It 'lists each tool with a newer version and why, and a lookup that could not answer as unknown' {
        $lines = Format-NewerVersionReport -Entry @(
            [pscustomobject]@{ Name = 'PowerShell 7'; Installed = '7.6.6.0'; Available = '7.6.9.0'; Note = 'upgrade runs once this installer exits' }
            [pscustomobject]@{ Name = 'Git'; Installed = '2.56.0.4'; Available = $null; Note = $null }
            [pscustomobject]@{ Name = 'QEMU'; Unknown = $true; Note = 'winget list did not report it' }
        )
        Assert-Equal 3 @($lines).Count
        Assert-Equal 'Newer versions available' $lines[0]
        Assert-Equal '  PowerShell 7: 7.6.6.0 -> 7.6.9.0 (upgrade runs once this installer exits)' $lines[1]
        Assert-Equal '  QEMU: unknown (winget list did not report it)' $lines[2]
    }

    It 'says so in one line when every tool is at the newest version' {
        $lines = @(Format-NewerVersionReport -Entry @([pscustomobject]@{ Name = 'Git'; Installed = '2.56.0.4'; Available = $null }))
        Assert-Equal 2 $lines.Count
        Assert-Match '^  none: ' $lines[1]
    }

    It 'covers every package the installer keeps current, and PowerShell' {
        $installed = @($script:InstallerAst.FindAll({
                    param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Install-WingetPackage'
                }, $true) | ForEach-Object {
                $elements = $_.CommandElements
                for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                    if ($elements[$i] -is [Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'Id') { $elements[$i + 1].Value }
                }
            } | Sort-Object -Unique)
        $listAst = $script:InstallerAst.Find({
                param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:YurunaWingetReportPackage'
            }, $true)
        $reported = @($listAst.Right.FindAll({ param($n) $n -is [Management.Automation.Language.HashtableAst] }, $true) |
                ForEach-Object { $_.SafeGetValue()['Id'] } | Sort-Object -Unique)
        Assert-True ($installed -contains 'Microsoft.PowerShell') 'the 5.x stage still installs PowerShell through the same function'
        Assert-Equal ($installed -join ',') ($reported -join ',')
    }

    It 'reads a pinned version from another script''s pin table without running it' {
        $fixture = Join-Path $TestDrive 'Install-TestModule.ps1'
        Set-Content -LiteralPath $fixture -Value @'
throw 'this file must not run'
$script:YurunaGalleryModulePin = @{
    'PSScriptAnalyzer' = @{ Version = '1.25.0'; Sha512 = 'x' }
}
'@
        Assert-Equal '1.25.0' (Get-YurunaModulePinVersion -Path $fixture -Name 'PSScriptAnalyzer')
        Assert-Null (Get-YurunaModulePinVersion -Path $fixture -Name 'Pester') 'a module with no pin'
        Assert-Null (Get-YurunaModulePinVersion -Path (Join-Path $TestDrive 'absent.ps1') -Name 'PSScriptAnalyzer') 'no file'
        Assert-Match '^\d+\.\d+\.\d+$' (Get-YurunaModulePinVersion -Path (Join-Path $script:RepoRoot 'framework/tools/Install-TestModule.ps1') -Name 'PSScriptAnalyzer') `
            'the real pin table reads too'
    }
}

Describe 'the -AllUsers switch (Windows installer)' {
    It 'is a switch of the installer, and every relaunch carries it' {
        $param = $script:InstallerAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'AllUsers' }
        Assert-NotNull $param 'the installer takes -AllUsers'
        Assert-Equal 'switch' ($param.StaticType.Name.ToLowerInvariant() -replace 'switchparameter', 'switch')
        $text = $script:InstallerAst.Extent.Text
        # The single-fetch materialization, the UAC relaunch and the PowerShell 7
        # re-execution each start a new process; the switch reaches the run only
        # when all three pass it on.
        Assert-Match ([regex]::Escape("if (`$AllUsers) { `$matArgs += '-AllUsers' }")) $text 'the materialized copy'
        Assert-Match ([regex]::Escape("if (`$AllUsers) { `$elevatedParameter['AllUsers'] = `$true }")) $text 'the elevated copy'
        Assert-Match ([regex]::Escape("if (`$AllUsers) { `$argList += '-AllUsers' }")) $text 'the PowerShell 7 re-execution'
    }

    It 'leaves the unattended protocol to every relaunch (<Name>, <Case>)' -ForEach @(
        foreach ($builder in @(
                @{ Name = 'the materialized copy'; Var = 'matArgs'; Empty = '@()' }
                @{ Name = 'the elevated copy'; Var = 'elevatedParameter'; Empty = '[ordered]@{}' }
                @{ Name = 'the PowerShell 7 re-execution'; Var = 'argList'; Empty = '@()' })) {
            @{ Name = $builder.Name; Var = $builder.Var; Empty = $builder.Empty; Case = 'unattended'; Unattended = $true; RequestID = '0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e'; Attempt = 3 }
            @{ Name = $builder.Name; Var = $builder.Var; Empty = $builder.Empty; Case = 'attended'; Unattended = $false; RequestID = ''; Attempt = 0 }
        }
    ) {
        # A relaunched stage that lost -Unattended would continue as an attended
        # run, and one that lost the request id would record another request.
        $forward = @($script:InstallerAst.FindAll({ param($n)
                    $n -is [Management.Automation.Language.IfStatementAst] -and
                    $n.Clauses[0].Item1.Extent.Text -in @('$Unattended', '$RequestID', '$Attempt') -and
                    $n.Clauses[0].Item2.Extent.Text -match ('^\{\s*\$' + $Var + '[\[ ]') }, $true))
        $script = @(
            "`$$Var = $Empty; `$Unattended = `$$Unattended; `$RequestID = '$RequestID'; `$Attempt = $Attempt"
            $forward | ForEach-Object { $_.Extent.Text }
            "`$$Var"
        ) -join "`n"
        $out = & ([scriptblock]::Create($script))
        if ($Var -eq 'elevatedParameter') {
            if ($Unattended) {
                Assert-Equal $true $out['Unattended'] "$Name is unattended"
                Assert-Equal $RequestID $out['RequestID'] "$Name records the same request"
                Assert-Equal $Attempt $out['Attempt'] "$Name records the same attempt"
            } else {
                Assert-Equal 0 $out.Count "$Name of an attended run gains nothing"
            }
        } else {
            $args1 = @($out | ForEach-Object { "$_" })
            if ($Unattended) {
                Assert-True ($args1 -contains '-Unattended') "$Name is unattended"
                Assert-Equal $RequestID $args1[[array]::IndexOf($args1, '-RequestID') + 1] "$Name records the same request"
                Assert-Equal "$Attempt" $args1[[array]::IndexOf($args1, '-Attempt') + 1] "$Name records the same attempt"
            } else {
                Assert-Equal 0 $args1.Count "$Name of an attended run gains nothing"
            }
        }
    }

    It 'is ignored by an unattended run before any relaunch or step reads it (<Case>)' -ForEach @(
        @{ Case = 'unattended'; Unattended = $true; WantAllUsers = $false; WantScope = '' }
        @{ Case = 'attended'; Unattended = $false; WantAllUsers = $true; WantScope = 'machine' }
    ) {
        # The macOS and Ubuntu installers clear their all-users switch under an
        # unattended run; install/README.md says all three do.
        $end = $script:InstallerAst.EndBlock
        $clear = @($end.Statements | Where-Object {
                $_ -is [Management.Automation.Language.IfStatementAst] -and
                $_.Clauses[0].Item2.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$AllUsers' }, $true) })
        Assert-Equal 1 $clear.Count 'one top-level statement clears -AllUsers'
        $clear = $clear[0]
        $reads = @($end.FindAll({ param($n)
                    $n -is [Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq 'AllUsers' }, $true) |
                Where-Object { $_.Extent.StartOffset -lt $clear.Extent.StartOffset -or $_.Extent.StartOffset -ge $clear.Extent.EndOffset })
        Assert-True ($reads.Count -gt 0) 'the installer reads -AllUsers'
        foreach ($read in $reads) {
            Assert-True ($read.Extent.StartOffset -ge $clear.Extent.EndOffset) "line $($read.Extent.StartLineNumber) reads -AllUsers before it is cleared"
        }
        $assignment = $script:InstallerAst.Find({ param($n)
                $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$machineScopeForAllUsers' }, $true)
        $script = @(
            "`$Unattended = `$$Unattended; `$AllUsers = `$true"
            $clear.Extent.Text
            $assignment.Extent.Text
            '[pscustomobject]@{ AllUsers = [bool]$AllUsers; Scope = $machineScopeForAllUsers }'
        ) -join "`n"
        $out = & ([scriptblock]::Create($script))
        Assert-Equal $WantAllUsers $out.AllUsers "$Case run with -AllUsers keeps the switch"
        Assert-Equal $WantScope "$($out.Scope)" "$Case run with -AllUsers installs Git and the GitHub CLI with that scope"
    }

    It 'leaves an absent windows_exporter to the runner only in an attended run without -AllUsers' -ForEach @(
        @{ Case = 'attended, absent'; Unattended = $false; AllUsers = $false; Listed = $false; Want = 'LEFT' }
        @{ Case = 'attended, installed'; Unattended = $false; AllUsers = $false; Listed = $true; Want = 'INSTALL' }
        @{ Case = 'all users, absent'; Unattended = $false; AllUsers = $true; Listed = $false; Want = 'INSTALL' }
        @{ Case = 'unattended, absent'; Unattended = $true; AllUsers = $false; Listed = $false; Want = 'INSTALL' }
    ) {
        # Both statements sit inside the installer's main try block; each is
        # found by its condition.
        $ifs = @($script:InstallerAst.FindAll({ param($n) $n -is [Management.Automation.Language.IfStatementAst] }, $true))
        $guard = $ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$Unattended -or $AllUsers -or $exporterListed' } | Select-Object -First 1
        $probe = $ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '-not ($Unattended -or $AllUsers)' -and $_.Extent.Text -match 'Prometheus\.WindowsExporter' } | Select-Object -First 1
        Assert-NotNull $guard 'the exporter install is guarded'
        Assert-NotNull $probe 'the guard reads whether winget lists the exporter'
        $listed = if ($Listed) { "[pscustomobject]@{ Installed = '0.32.1'; Available = `$null }" } else { '$null' }
        $script = @(
            "`$Unattended = `$$Unattended; `$AllUsers = `$$AllUsers; `$exporterListed = `$null"
            "function Get-WingetPackageVersion { param(`$ID) $listed }"
            'function Install-WingetPackage { param($ID, $FriendlyName, $Scope) "INSTALL $ID $Scope" }'
            'function Write-Step { param($m) "LEFT $m" }'
            $probe.Extent.Text
            $guard.Extent.Text
        ) -join "`n"
        $out = @(& ([scriptblock]::Create($script))) -join "`n"
        Assert-Match "^$Want" $out "$Case -> $out"
        if ($Want -eq 'INSTALL') { Assert-Match 'INSTALL Prometheus\.WindowsExporter machine' $out 'a service is installed for the machine' }
    }

    It 'installs Git and the GitHub CLI for the machine by name only with -AllUsers' -ForEach @(
        @{ AllUsers = $true; Want = 'machine' }
        @{ AllUsers = $false; Want = '' }
    ) {
        $assignment = $script:InstallerAst.Find({ param($n)
                $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$machineScopeForAllUsers' }, $true)
        Assert-NotNull $assignment 'the installer derives the Git and GitHub CLI scope'
        $scope = & ([scriptblock]::Create("`$AllUsers = `$$AllUsers`n$($assignment.Extent.Text)`n`$machineScopeForAllUsers"))
        Assert-Equal $Want "$scope"
        $text = $script:InstallerAst.Extent.Text
        foreach ($id in 'Git\.Git', 'GitHub\.cli') {
            Assert-Match "Install-WingetPackage -ID '$id'[^\r\n]*-Scope \`$machineScopeForAllUsers" $text "$id takes that scope"
        }
    }
}

Describe 'Git and the GitHub CLI for the current user (Windows installer)' {
    BeforeAll {
        $ifs = @($script:InstallerAst.FindAll({ param($n) $n -is [Management.Automation.Language.IfStatementAst] }, $true))
        $script:FirstStage = $ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -match 'Test-YurunaCanElevate' } | Select-Object -First 1
        $script:NoteReader = $ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$FirstStageNote' } | Select-Object -First 1
        $script:SidCheck = $ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '^\$FirstStageSid -and' } | Select-Object -First 1
        $script:CanElevate = Get-YurunaTestFunctionAst -Path $script:Installer -FunctionName 'Test-YurunaCanElevate'

        # Runs the first-stage block against a winget that lists the given ids
        # and answers each install with the given exit code; returns the winget
        # calls and the notes the block hands to the elevated stage.
        function Invoke-FirstStage {
            param([bool]$IsAdmin, [bool]$Unattended, [bool]$AllUsers, [bool]$CanElevate, [string[]]$Listed = @(), [int]$InstallExit = 0, [bool]$RunUnelevated = $false)
            $script:WingetCalls = [System.Collections.Generic.List[string]]::new()
            $fixture = @(
                "`$isAdmin = `$$IsAdmin; `$Unattended = `$$Unattended; `$AllUsers = `$$AllUsers; `$script:RunUnelevated = `$$RunUnelevated; `$script:FirstStageNotes = @(); `$script:FirstStageInstalled = @()"
                "function Test-YurunaCanElevate { `$$CanElevate }"
                'function Write-Step { param($m) }'
                "function winget { `$call = `"`$args`"; `$script:WingetCalls.Add(`$call); if (`$args[0] -eq 'list') { @('$($Listed -join "','")') | Where-Object { `$_ -and `$call -match [regex]::Escape(`$_) } } else { `$global:LASTEXITCODE = $InstallExit } }"
                $script:FirstStage.Extent.Text
                '[pscustomobject]@{ Notes = @($script:FirstStageNotes); Installed = @($script:FirstStageInstalled) }'
            ) -join "`n"
            $state = & ([scriptblock]::Create($fixture))
            return [pscustomobject]@{ Calls = @($script:WingetCalls); Notes = $state.Notes; Installed = $state.Installed }
        }
    }

    It 'installs for this account alone only what winget does not list' {
        $run = Invoke-FirstStage -IsAdmin $false -Unattended $false -AllUsers $false -CanElevate $true -Listed 'Git.Git'
        $installs = @($run.Calls | Where-Object { $_ -like 'install *' })
        Assert-Equal 1 $installs.Count ($run.Calls -join ' | ')
        Assert-Match '--id GitHub\.cli --exact' $installs[0]
        Assert-Match '--scope user' $installs[0]
        Assert-Equal 0 $run.Notes.Count 'a clean install leaves no note'
        Assert-Equal 'GitHub CLI' ($run.Installed -join ',') 'a dismissed prompt names what stays'
    }

    It 'names a package winget could not install for the account' {
        $run = Invoke-FirstStage -IsAdmin $false -Unattended $false -AllUsers $false -CanElevate $true -InstallExit 5
        Assert-Equal 2 $run.Notes.Count ($run.Notes -join ' | ')
        Assert-Match 'could not install Git .*exit 5' $run.Notes[0]
        Assert-Match 'could not install GitHub CLI' $run.Notes[1]
        Assert-Equal 0 $run.Installed.Count
    }

    It 'changes nothing before the relaunch when <Case>' -ForEach @(
        @{ Case = 'already elevated'; IsAdmin = $true; Unattended = $false; AllUsers = $false; CanElevate = $true }
        @{ Case = 'unattended'; IsAdmin = $false; Unattended = $true; AllUsers = $false; CanElevate = $true }
        @{ Case = 'run with -AllUsers'; IsAdmin = $false; Unattended = $false; AllUsers = $true; CanElevate = $true }
        @{ Case = 'the account cannot elevate'; IsAdmin = $false; Unattended = $false; AllUsers = $false; CanElevate = $false }
    ) {
        Assert-NotNull $script:FirstStage 'the installer has the first-stage block'
        $run = Invoke-FirstStage -IsAdmin $IsAdmin -Unattended $Unattended -AllUsers $AllUsers -CanElevate $CanElevate
        Assert-Equal 0 $run.Calls.Count "$Case -> $($run.Calls -join ' | ')"
    }

    It 'installs nothing before the relaunch in a run that stays unelevated' {
        $run = Invoke-FirstStage -IsAdmin $false -Unattended $false -AllUsers $false -CanElevate $true -RunUnelevated $true
        Assert-Equal 0 $run.Calls.Count ($run.Calls -join ' | ')
    }

    It 'reads membership of the Administrators group from whoami' -ForEach @(
        @{ Line = '"BUILTIN\Administrators","Alias","S-1-5-32-544","Group used for deny only"'; Want = $true }
        @{ Line = '"BUILTIN\Users","Alias","S-1-5-32-545","Mandatory group"'; Want = $false }
    ) {
        Assert-NotNull $script:CanElevate 'the installer defines Test-YurunaCanElevate'
        $answer = & ([scriptblock]::Create("function whoami { '$Line' }`n$($script:CanElevate.Extent.Text)`nTest-YurunaCanElevate"))
        Assert-Equal $Want $answer
    }

    It 'hands its notes and its account to every relaunch' {
        foreach ($name in 'FirstStageNote', 'FirstStageSid') {
            Assert-NotNull ($script:InstallerAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $name }) "the installer takes -$name"
        }
        $text = $script:InstallerAst.Extent.Text
        Assert-Match ([regex]::Escape("`$elevatedParameter['FirstStageSid'] =")) $text 'the elevated copy learns the account'
        Assert-Match ([regex]::Escape("`$elevatedParameter['FirstStageNote'] =")) $text 'the elevated copy learns the notes'
        Assert-Match ([regex]::Escape("if (`$FirstStageSid) { `$argList += @('-FirstStageSid', `$FirstStageSid) }")) $text 'the PowerShell 7 re-execution keeps the account'
        Assert-Match ([regex]::Escape("if (`$FirstStageNote) { `$argList += @('-FirstStageNote', `$FirstStageNote) }")) $text 'the PowerShell 7 re-execution keeps the notes'
    }

    It 'reports the first stage''s notes in the elevated stage, line by line' {
        Assert-NotNull $script:NoteReader 'the elevated stage reads the notes'
        $issues = 'winget could not install Git for one (exit 5).', 'winget could not install GitHub CLI for one (exit 7).'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($issues -join "`n")))
        $out = @(& ([scriptblock]::Create("`$FirstStageNote = '$encoded'`nfunction Add-InstallIssue { param(`$m) `$m }`n$($script:NoteReader.Extent.Text)")))
        Assert-Equal 2 $out.Count
        Assert-Equal $issues[0] $out[0]
        Assert-Equal $issues[1] $out[1]
    }

    It 'names a UAC prompt answered by another account, and only then' -ForEach @(
        @{ Other = $true }
        @{ Other = $false }
    ) {
        Assert-NotNull $script:SidCheck 'the elevated stage compares accounts'
        $sid = if ($Other) { 'S-1-5-21-1-2-3-1001' } else { '' }
        $fixture = @(
            "`$FirstStageSid = '$sid'"
            'function Add-InstallIssue { param($m) $m }'
            ($script:SidCheck.Extent.Text -replace '\[Security\.Principal\.WindowsIdentity\]::GetCurrent\(\)\.User\.Value', "'S-1-5-21-1-2-3-1002'")
        ) -join "`n"
        $out = @(& ([scriptblock]::Create($fixture)))
        if ($Other) { Assert-Match 'another account .*S-1-5-21-1-2-3-1001' $out[0] } else { Assert-Equal 0 $out.Count }
    }
}

Describe 'powershell-yaml is raised to its pin (Windows installer)' {
    BeforeEach {
        $script:YurunaGalleryModulePin = @{ 'powershell-yaml' = @{ Version = '0.4.12'; Sha512 = 'x' } }
        $script:Installed = @()
        $script:Pinned = 0
        $script:Issue = [System.Collections.Generic.List[string]]::new()
        $script:Warned = [System.Collections.Generic.List[string]]::new()
        $script:InstallThrows = $false
        function Get-Module { param([switch]$ListAvailable, [string]$Name, $ErrorAction) $script:Installed }
        function Install-YurunaPinnedGalleryModule { param([string]$Name) $script:Pinned++; if ($script:InstallThrows) { throw 'gallery unreachable' } }
        function Write-Step { param([string]$m) }
        function Write-InstallerWarning { param([string]$m) $script:Warned.Add($m) }
        function Add-InstallIssue { param([string]$m) $script:Issue.Add($m) }
    }

    It 'installs the pin when <Case>' -TestCases @(
        @{ Case = 'an older copy is installed'; Have = @('0.4.7'); Expected = 1 }
        @{ Case = 'none is installed'; Have = @(); Expected = 1 }
        @{ Case = 'the pin is installed already'; Have = @('0.4.12'); Expected = 0 }
        @{ Case = 'a newer copy is installed'; Have = @('0.4.7', '0.5.0'); Expected = 0 }
    ) {
        param($Case, $Have, $Expected)
        $script:Installed = @($Have | ForEach-Object { [pscustomobject]@{ Name = 'powershell-yaml'; Version = [version]$_ } })
        Install-YurunaYamlModule
        Assert-Equal $Expected $script:Pinned $Case
    }

    It 'names the older copy that stays in use when the pin cannot be installed' {
        $script:Installed = @([pscustomobject]@{ Name = 'powershell-yaml'; Version = [version]'0.4.7' })
        $script:InstallThrows = $true
        Install-YurunaYamlModule
        Assert-Match 'the older 0\.4\.7 stays in use' $script:Issue[0]
        Assert-False (($script:Warned -join "`n") -match 'refuse to run') 'the runner still has a powershell-yaml to load'
    }
}

Describe 'tools under a Git installed for one account (Windows readers)' {
    BeforeAll {
        $common = Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1'
        $ast = Get-YurunaTestFunctionAst -Path $common -FunctionName 'Get-YurunaGitInstallRoot'
        if (-not $ast) { throw 'framework/automation/Yuruna.Common.psm1 no longer defines Get-YurunaGitInstallRoot.' }
        . ([scriptblock]::Create($ast.Extent.Text))
        $script:GitRootPattern = [regex]::Match($ast.Extent.Text, "-match '(?<p>[^']+)'").Groups['p'].Value
    }

    It 'finds the install root from <Case>' -ForEach @(
        @{ Case = 'a per-user cmd\git.exe'; Path = 'C:\Users\one\AppData\Local\Programs\Git\cmd\git.exe'; Want = 'C:\Users\one\AppData\Local\Programs\Git' }
        @{ Case = 'a machine bin\git.exe'; Path = 'C:\Program Files\Git\bin\git.exe'; Want = 'C:\Program Files\Git' }
        @{ Case = 'mingw64\bin\git.exe'; Path = 'C:\Program Files\Git\mingw64\bin\git.exe'; Want = 'C:\Program Files\Git' }
        @{ Case = 'forward slashes'; Path = 'C:/Users/one/AppData/Local/Programs/Git/cmd/git.exe'; Want = 'C:/Users/one/AppData/Local/Programs/Git' }
    ) {
        Assert-Equal $Want (Get-YurunaGitInstallRoot -GitPath $Path)
    }

    It 'answers nothing for <Case>' -ForEach @(
        @{ Case = 'no git'; Path = '' }
        @{ Case = 'a git outside a Git for Windows layout'; Path = 'C:\tools\git.exe' }
        @{ Case = 'another program in cmd'; Path = 'C:\Program Files\Git\cmd\gitk.exe' }
    ) {
        Assert-Null (Get-YurunaGitInstallRoot -GitPath $Path)
    }

    It 'is the same reading in <File>, which runs without the module' -ForEach @(
        @{ File = 'framework/tools/Update-YurunaReleaseManifest.ps1' }
        @{ File = 'framework/runner/modules/Test.Transport.Tests.ps1' }
    ) {
        Assert-NotNull $script:GitRootPattern 'the module carries the pattern'
        $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot $File))
        Assert-True ($text.Contains("-match '$($script:GitRootPattern)'")) "$File reads the root with the module's pattern"
    }
}

Describe 'an unelevated run where every machine-wide step is in place (Windows installer)' {
    BeforeAll {
        $ast = Get-YurunaTestFunctionAst -Path $script:Installer -FunctionName 'Get-YurunaMachineStepNeed'
        if (-not $ast) { throw 'install/Install-YurunaHyperVHost.ps1 no longer defines Get-YurunaMachineStepNeed.' }
        $script:MachineStepNeedText = $ast.Extent.Text
        $wingetAst = Get-YurunaTestFunctionAst -Path $script:Installer -FunctionName 'Install-WingetPackage'
        if (-not $wingetAst) { throw 'install/Install-YurunaHyperVHost.ps1 no longer defines Install-WingetPackage.' }
        $script:InstallWingetText = $wingetAst.Extent.Text
        $script:Ifs = @($script:InstallerAst.FindAll({ param($n) $n -is [Management.Automation.Language.IfStatementAst] }, $true))

        # A host: the winget ids it lists, whether vmms and Hyper-V Manager are
        # there, and the folders a runner left.
        function New-MachineFixture {
            param([string[]]$Listed, [bool]$Vmms = $true, [bool]$Console = $true, [string[]]$Left = @(), [string]$Owner = 'S-1-5-21-7-7-7-1001')
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $windows = Join-Path $root 'Windows'
            $null = New-Item -ItemType Directory -Path (Join-Path $windows 'System32') -Force
            if ($Console) { $null = New-Item -ItemType File -Path (Join-Path $windows 'System32\virtmgmt.msc') -Force }
            $checkout = Join-Path $root 'yuruna'
            # Tracked pages live in test\status on every checkout.
            $null = New-Item -ItemType File -Path (Join-Path $checkout 'test\status\index.html') -Force
            $homeDir = Join-Path $root 'home'
            $null = New-Item -ItemType Directory -Path $homeDir -Force
            foreach ($path in $Left) { $null = New-Item -ItemType Directory -Path (Join-Path $root $path) -Force }
            $null = New-Item -ItemType Directory -Path (Join-Path $checkout '.git') -Force
            $script:FixtureListed = $Listed
            $script:FixtureVmms = $Vmms
            $script:FixtureOwner = $Owner
            return [pscustomobject]@{ Windows = $windows; Checkout = $checkout; Home = $homeDir }
        }

        function Invoke-MachineStepNeed {
            param($Fixture)
            $fixture = @(
                'function winget { $call = "$args"; @($script:FixtureListed) | Where-Object { $_ -and $call -match [regex]::Escape($_) } }'
                'function Find-YurunaTesseract { }'
                'function Get-Service { param($Name, $ErrorAction) if ($script:FixtureVmms) { [pscustomobject]@{ Name = $Name } } }'
                $script:MachineStepNeedText
                "@(Get-YurunaMachineStepNeed -YurunaDir '$($Fixture.Checkout)' -WindowsDir '$($Fixture.Windows)' -HomeDir '$($Fixture.Home)' -AccountSid 'S-1-5-21-7-7-7-1001' -OwnerOf { param(`$Path) `$script:FixtureOwner })"
            ) -join "`n"
            return @(& ([scriptblock]::Create($fixture)))
        }

        $script:AllMachine = 'Microsoft.PowerShell', 'Microsoft.WindowsADK', 'SoftwareFreedomConservancy.QEMU', 'tesseract-ocr.tesseract'
    }

    It 'needs nothing on a prepared host whose checkout never hosted a runner' {
        $need = Invoke-MachineStepNeed (New-MachineFixture -Listed $script:AllMachine)
        Assert-Equal 0 $need.Count ($need -join ', ')
    }

    It 'does not require elevation just to replace an existing legacy Tesseract installation' {
        $legacy = @($script:AllMachine | Where-Object { $_ -ne 'tesseract-ocr.tesseract' }) + 'UB-Mannheim.TesseractOCR'
        $need = Invoke-MachineStepNeed (New-MachineFixture -Listed $legacy)
        Assert-Equal 0 $need.Count ($need -join ', ')
    }

    It 'names <Want> when <Case>' -ForEach @(
        @{ Case = 'the ADK is absent'; Listed = @('Microsoft.PowerShell', 'SoftwareFreedomConservancy.QEMU', 'UB-Mannheim.TesseractOCR'); Vmms = $true; Console = $true; Left = @(); Want = 'Windows ADK' }
        @{ Case = 'the vmms service is absent'; Listed = $null; Vmms = $false; Console = $true; Left = @(); Want = 'the Hyper-V feature' }
        @{ Case = 'Hyper-V Manager is absent'; Listed = $null; Vmms = $true; Console = $false; Left = @(); Want = 'the Hyper-V feature' }
        @{ Case = 'a runner left its runtime folder'; Listed = $null; Vmms = $true; Console = $true; Left = @('yuruna\data\runtime'); Want = 'the state a test runner left' }
        @{ Case = 'host-repair state exists'; Listed = $null; Vmms = $true; Console = $true; Left = @('home\.yuruna\host-repair'); Want = 'the state a test runner left' }
        @{ Case = 'host-refresh state exists'; Listed = $null; Vmms = $true; Console = $true; Left = @('home\.yuruna\host-refresh'); Want = 'the state a test runner left' }
        @{ Case = 'an elevated run cloned the checkout'; Listed = $null; Vmms = $true; Console = $true; Left = @(); Owner = 'S-1-5-32-544'; Want = 'a checkout an elevated run created' }
        @{ Case = 'the owner of the checkout cannot be read'; Listed = $null; Vmms = $true; Console = $true; Left = @(); Owner = ''; Want = 'a checkout an elevated run created' }
    ) {
        $packages = if ($null -eq $Listed) { $script:AllMachine } else { $Listed }
        $ownerArg = if ($null -ne $Owner) { @{ Owner = $Owner } } else { @{} }
        $need = Invoke-MachineStepNeed (New-MachineFixture -Listed $packages -Vmms $Vmms -Console $Console -Left $Left @ownerArg)
        Assert-Equal $Want ($need -join ', ')
    }

    It 'stays unelevated only for an attended run without -AllUsers that needs nothing' -ForEach @(
        @{ Case = 'attended, prepared'; IsAdmin = $false; Unattended = $false; AllUsers = $false; Need = @(); Want = $true }
        @{ Case = 'attended, a step needed'; IsAdmin = $false; Unattended = $false; AllUsers = $false; Need = @('QEMU'); Want = $false }
        @{ Case = 'run with -AllUsers'; IsAdmin = $false; Unattended = $false; AllUsers = $true; Need = @(); Want = $false }
        @{ Case = 'unattended'; IsAdmin = $false; Unattended = $true; AllUsers = $false; Need = @(); Want = $false }
        @{ Case = 'already elevated'; IsAdmin = $true; Unattended = $false; AllUsers = $false; Need = @(); Want = $false }
    ) {
        $gate = $script:Ifs | Where-Object { $_.Extent.Text -match 'RunUnelevated = \(\$script:MachineStepNeed\.Count -eq 0\)' } | Select-Object -First 1
        Assert-NotNull $gate 'the installer decides whether the run stays unelevated'
        $fixture = @(
            "`$isAdmin = `$$IsAdmin; `$Unattended = `$$Unattended; `$AllUsers = `$$AllUsers; `$YurunaDir = 'C:\yuruna'"
            '$script:RunUnelevated = $false; $script:MachineStepNeed = @()'
            'function winget { }'
            "function Get-YurunaMachineStepNeed { param(`$YurunaDir) @('$($Need -join "','")') | Where-Object { `$_ } }"
            $gate.Extent.Text
            '$script:RunUnelevated'
        ) -join "`n"
        Assert-Equal $Want (& ([scriptblock]::Create($fixture))) $Case
        $text = $script:InstallerAst.Extent.Text
        Assert-Match ([regex]::Escape('if (-not $isAdmin -and -not $script:RunUnelevated) {')) $text 'an unelevated run skips the UAC relaunch'
    }

    It 'treats a package <Case>' -ForEach @(
        @{ Case = 'installed for the machine, unelevated, as left at its version'; Unelevated = $true; Listed = $true; UserCopy = $false; Scope = ''; Want = 'LEFT' }
        @{ Case = 'installed for this account, unelevated, as upgraded there'; Unelevated = $true; Listed = $true; UserCopy = $true; Scope = ''; Want = 'upgrade .*--scope user' }
        @{ Case = 'that is absent, unelevated, as installed for this account'; Unelevated = $true; Listed = $false; UserCopy = $false; Scope = ''; Want = 'install .*--scope user' }
        @{ Case = 'that is absent with a machine scope, unelevated, as installed for the machine'; Unelevated = $true; Listed = $false; UserCopy = $false; Scope = 'machine'; Want = 'install .*--scope machine' }
        @{ Case = 'installed, elevated, as upgraded in the scope it has'; Unelevated = $false; Listed = $true; UserCopy = $false; Scope = ''; Want = 'upgrade (?!.*--scope)' }
        @{ Case = 'that is absent with a selected version, as installed at that version'; Unelevated = $false; Listed = $false; UserCopy = $false; Scope = ''; Version = '10.1.26100.9999'; Want = 'install .*--version 10\.1\.26100\.9999' }
        @{ Case = 'that is installed with a selected version, as upgraded to that version'; Unelevated = $false; Listed = $true; UserCopy = $false; Scope = ''; Version = '10.1.28000.4000'; Want = 'upgrade .*--version 10\.1\.28000\.4000' }
    ) {
        $script:WingetCalls = [System.Collections.Generic.List[string]]::new()
        $fixture = @(
            "`$script:RunUnelevated = `$$Unelevated; `$script:LeftForElevation = @{}"
            "function winget { `$call = `"`$args`"; `$script:WingetCalls.Add(`$call); `$global:LASTEXITCODE = 0; if (`$args[0] -eq 'list') { if (`$call -match '--scope user') { if (`$$UserCopy) { 'Git Git.Git 2.50.0 winget' } } elseif (`$$Listed) { 'Git Git.Git 2.50.0 winget' } } }"
            'function Write-Step { param($m) "STEP $m" }'
            'function Add-InstallIssue { param($m) "ISSUE $m" }'
            $script:InstallWingetText
            "Install-WingetPackage -ID 'Git.Git' -FriendlyName 'Git' -Scope '$Scope' -Version '$Version'"
        ) -join "`n"
        $out = @(& ([scriptblock]::Create($fixture))) -join "`n"
        $changes = @($script:WingetCalls | Where-Object { $_ -notlike 'list *' })
        if ($Want -eq 'LEFT') {
            Assert-Equal 0 $changes.Count ($changes -join ' | ')
            Assert-Match 'left at its version' $out
        } else {
            Assert-Equal 1 $changes.Count ($script:WingetCalls -join ' | ')
            Assert-Match "^$Want" $changes[0]
        }
    }

    It 'schedules no PowerShell upgrade, which needs an elevated helper' {
        $branch = $script:Ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$script:PwshUpgrade -and $script:RunUnelevated' } | Select-Object -First 1
        Assert-NotNull $branch 'the PowerShell upgrade plan reads whether the run is elevated'
        $fixture = @(
            '$script:RunUnelevated = $true; $Unattended = $false; $pwshListed = $true; $script:LeftForElevation = @{}'
            "`$script:PwshUpgrade = [pscustomobject]@{ From = '7.6.0'; To = '7.7.0' }"
            'function Write-Step { param($m) "STEP $m" }'
            $branch.Extent.Text
            '"PLAN $([bool]$script:PwshUpgrade)"'
        ) -join "`n"
        $out = @(& ([scriptblock]::Create($fixture))) -join "`n"
        Assert-Match 'left for an elevated run' $out
        Assert-Match 'PLAN False' $out
    }

    It 'runs no DISM, no test-VM removal and no Hyper-V Manager' {
        $feature = $script:Ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$script:RunUnelevated' -and $_.Extent.Text -match 'Get-FeatureInfo' } | Select-Object -First 1
        Assert-NotNull $feature 'the Hyper-V feature step reads whether the run is elevated'
        $out = @(& ([scriptblock]::Create("`$script:RunUnelevated = `$true`nfunction Write-Step { param(`$m) `"STEP `$m`" }`nfunction Write-InstallerError { param(`$m) throw `$m }`n$($feature.Extent.Text)"))) -join "`n"
        Assert-Match 'already enabled and deployed' $out
        $cleanup = $script:Ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$Unattended' -and $_.Extent.Text -match 'Remove-TestVM\.ps1' } | Select-Object -First 1
        Assert-NotNull $cleanup 'the test-VM cleanup is found'
        $fixture = @(
            "`$Unattended = `$false; `$script:RestartNeeded = `$false; `$script:RunUnelevated = `$true; `$removeTestVMs = '$TestDrive\Remove-TestVM.ps1'"
            'function Write-Step { param($m) "STEP $m" }'
            'function Write-InstallerWarning { param($m) "WARN $m" }'
            $cleanup.Extent.Text
        ) -join "`n"
        $out = @(& ([scriptblock]::Create($fixture))) -join "`n"
        Assert-Match '^STEP Leaving test-\* VMs: removing them needs an elevated shell' $out
        $manager = $script:Ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$script:RunUnelevated' -and $_.Extent.Text -match "Start-Process -FilePath 'virtmgmt\.msc'" } | Select-Object -First 1
        Assert-NotNull $manager 'the Hyper-V Manager launch reads whether the run is elevated'
        foreach ($unelevated in $true, $false) {
            $script:Launched = [System.Collections.Generic.List[string]]::new()
            $fixture = @(
                "`$script:RunUnelevated = `$$unelevated; `$hypervOpened = `$false"
                'function Start-Process { param($FilePath) $script:Launched.Add([string]$FilePath) }'
                'function Write-Step { param($m) "STEP $m" }'
                'function Write-InstallerWarning { param($m) "WARN $m" }'
                $manager.Extent.Text
                '"OPENED $hypervOpened"'
            ) -join "`n"
            $out = @(& ([scriptblock]::Create($fixture))) -join "`n"
            if ($unelevated) {
                Assert-Equal 0 $script:Launched.Count ($script:Launched -join ' | ')
                Assert-Match 'OPENED False' $out
            } else {
                Assert-Equal 'virtmgmt.msc' ($script:Launched -join ' | ') 'an elevated run still opens it'
            }
        }
        $text = $script:InstallerAst.Extent.Text
        Assert-Match ([regex]::Escape("Run the test harness from an elevated pwsh window")) $text 'the next steps name the elevated shell the runner needs'
        Assert-Match ([regex]::Escape("from an elevated pwsh window (Run as administrator), in this folder:")) $text 'and the one Enable-TestAutomation.ps1 needs'
    }

    It 'gives the not-elevated reason in the closing list for what it left' {
        $text = $script:InstallerAst.Extent.Text
        Assert-Match ([regex]::Escape("elseif (`$script:LeftForElevation[`$package.Id]) { `$note = 'this run is not elevated; an elevated run or -AllUsers upgrades it' }")) $text
        $script:WingetCalls = [System.Collections.Generic.List[string]]::new()
        $fixture = @(
            '$script:RunUnelevated = $true; $script:LeftForElevation = @{}'
            "function winget { `$call = `"`$args`"; `$script:WingetCalls.Add(`$call); `$global:LASTEXITCODE = 0; if (`$args[0] -eq 'list' -and `$call -notmatch '--scope user') { 'QEMU SoftwareFreedomConservancy.QEMU 10.0 winget' } }"
            'function Write-Step { param($m) }'
            'function Add-InstallIssue { param($m) }'
            $script:InstallWingetText
            "Install-WingetPackage -ID 'SoftwareFreedomConservancy.QEMU' -FriendlyName 'QEMU'"
            '$script:LeftForElevation.Keys'
        ) -join "`n"
        Assert-Equal 'SoftwareFreedomConservancy.QEMU' (@(& ([scriptblock]::Create($fixture))) -join ',') 'a machine-wide package left by an unelevated run is recorded'
    }
}
