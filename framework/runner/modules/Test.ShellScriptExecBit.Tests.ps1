<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42c53656-cbe7-4882-9a43-998f29ec9609
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test git filemode execbit shellscript pester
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
    Guards that every tracked shell script is recorded executable (mode
    100755) in the git index, so Linux checkouts run them without chmod.
.DESCRIPTION
    Windows working trees do not carry the Unix exec bit (core.fileMode is
    false), so a shell script created or copied on Windows silently lands in
    the index as 100644; every Linux clone and git-archive tarball then needs
    a manual chmod, and the miss only surfaces later as a guest-side
    "Permission denied". On Windows the bit exists ONLY in the index, so the
    tests read `git ls-files -s`, never the working tree.

    Remediation for an offender:  git update-index --chmod=+x -- <path>

    Sweeps:
      * every tracked *.sh index entry must be mode 100755;
      * every other tracked regular file whose content opens with a '#!'
        shebang must be mode 100755 (catches extensionless scripts);
      * the same *.sh rule for the selected project checkout: an explicit
        YURUNA_PROJECT_ROOT, the adjacent yuruna-project repository, or the
        disposable data/work/project/ clone. Fix an offender in the project repository.

    The throw-based Assert-* helpers come from Test.Assert.psm1, imported
    globally at script scope so the It blocks reach them under Pester 6.x.
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$testDir  = Split-Path -Parent $here
$repoRoot = Split-Path -Parent (Split-Path -Parent $testDir)
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function Test-GitWorkTree {
    param([string]$Root)
    if (-not (Get-Command -Name git -ErrorAction SilentlyContinue)) { return $false }
    return ((git -C $Root rev-parse --is-inside-work-tree 2>$null) -eq 'true')
}

# Index entries as Mode/Path objects. ls-files -s prints
# "<mode> <blob> <stage><TAB><path>"; splitting on the TAB keeps paths with
# spaces intact, and core.quotepath=false keeps non-ASCII paths literal
# instead of C-escaped (a quoted path would never match Test-Path).
function Get-GitIndexEntry {
    param([string]$Root, [string]$PathSpec = '.')
    $entries = @()
    foreach ($line in @(git -C $Root -c core.quotepath=false ls-files -s -- $PathSpec)) {
        $meta, $path = $line -split "`t", 2
        if (-not $path) { continue }
        $entries += [pscustomobject]@{ Mode = ($meta -split ' ')[0]; Path = $path }
    }
    $entries
}

function Get-NonExecutableShellScript {
    param([string]$Root)
    @(Get-GitIndexEntry -Root $Root -PathSpec '*.sh' |
        Where-Object { $_.Mode -eq '100644' } |
        ForEach-Object { $_.Path })
}

# Byte-level check that a file opens with '#!'. Bytes, not Get-Content: the
# file may be any encoding, and a shebang only works as the first two BYTES
# anyway (a BOM or UTF-16 prefix already breaks it for the kernel).
function Test-LeadingShebang {
    param([string]$FullPath)
    if (-not (Test-Path -LiteralPath $FullPath -PathType Leaf)) { return $false }
    $stream = [System.IO.File]::OpenRead($FullPath)
    try {
        $buffer = [byte[]]::new(2)
        return (($stream.Read($buffer, 0, 2) -eq 2) -and ($buffer[0] -eq 0x23) -and ($buffer[1] -eq 0x21))
    }
    finally { $stream.Dispose() }
}

# Skip (rather than fail) outside a git work tree: guests run these suites
# from a git-archive tarball that has no .git, and there the index -- the only
# thing being asserted -- does not exist to check.
$script:skipRepo = -not (Test-GitWorkTree -Root $repoRoot)

# The project has its own index, so it needs a separate sweep whether it is
# an adjacent checkout or the disposable per-cycle clone.
$adjacentProject = Join-Path (Split-Path -Parent $repoRoot) 'yuruna-project'
$projectClone = if (-not [string]::IsNullOrWhiteSpace($env:YURUNA_PROJECT_ROOT)) {
    [IO.Path]::GetFullPath($env:YURUNA_PROJECT_ROOT)
} elseif (Test-Path -LiteralPath (Join-Path $adjacentProject '.git')) {
    $adjacentProject
} else {
    Join-Path $repoRoot 'data/work/project'
}
$script:skipProjectClone = (-not (Test-Path -LiteralPath (Join-Path $projectClone '.git'))) -or
    (-not (Test-GitWorkTree -Root $projectClone))

}

Describe 'Tracked *.sh files are recorded executable in the git index' {
    It 'has no *.sh index entry at mode 100644' {
        if ($script:skipRepo) { Set-ItResult -Skipped -Because 'framework checkout is not a git work tree'; return }
        $offenders = @(Get-NonExecutableShellScript -Root $repoRoot)
        Assert-True ($offenders.Count -eq 0) "fix with: git update-index --chmod=+x -- $($offenders -join ' ')"
    }

    It 'has no *.sh index entry at mode 100644 in the selected project checkout' {
        if ($script:skipProjectClone) { Set-ItResult -Skipped -Because 'project checkout is not a git work tree'; return }
        $offenders = @(Get-NonExecutableShellScript -Root $projectClone)
        Assert-True ($offenders.Count -eq 0) "fix in the project repository: git update-index --chmod=+x -- $($offenders -join ' ')"
    }
}

Describe 'Tracked shebang scripts outside *.sh are recorded executable' {
    It 'has no non-.sh tracked file that opens with #! at mode 100644' {
        if ($script:skipRepo) { Set-ItResult -Skipped -Because 'framework checkout is not a git work tree'; return }
        $offenders = @()
        foreach ($entry in @(Get-GitIndexEntry -Root $repoRoot)) {
            if ($entry.Mode -ne '100644') { continue }
            if ($entry.Path -like '*.sh') { continue }
            if (Test-LeadingShebang -FullPath (Join-Path $repoRoot $entry.Path)) { $offenders += $entry.Path }
        }
        Assert-True ($offenders.Count -eq 0) "fix with: git update-index --chmod=+x -- $($offenders -join ' ')"
    }
}
