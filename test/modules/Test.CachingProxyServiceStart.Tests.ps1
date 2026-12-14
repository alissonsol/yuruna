<#PSScriptInfo
.VERSION 2026.12.13
.GUID 4264d5c7-e082-4c67-a5f9-915f2f84141e
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test cachingproxy deadline lastexitcode pester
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
    Structural (AST) guards on Start-CachingProxyServiceVM.ps1's UTM wait loops and its
    child-script ($GetImageScript / $NewVMScript) exit-code gates.
.DESCRIPTION
    Start-CachingProxyServiceVM.ps1 builds a VM and exits, so it is not invoked in-process
    here; the tests parse it and assert the required SHAPE via AST nodes rather
    than raw source text, so a code comment cannot satisfy a guard.

    Pinned invariants:
      * The UTM register (30 s) and start-transition (15 s) waits loop on a
        [DateTime]::UtcNow deadline rather than an iteration counter (an $i-bounded
        for loop drifts past the stated timeout by the per-call utmctl latency).
        The bounded start-RETRY loop ($attempt -le 3) is a count, not a timer, and
        is intentionally left as a for loop.
      * The exit-code gates after & $GetImageScript / & $NewVMScript reset
        $global:LASTEXITCODE to $null before the call and test
        $null -ne $LASTEXITCODE, so a child .ps1 that ends on a cmdlet (no native
        command) does not false-fail on stale/absent $LASTEXITCODE. The reset must
        be $global:-qualified -- a bare assignment creates a script-scoped shadow
        that freezes every later read (here and in child scopes) at $null while
        the engine writes real exit codes to the global.
      * The New-VM call forwards -MacAddress via HASHTABLE (by-name) splatting.
        Array splatting binds every element positionally -- a literal
        '-MacAddress' string element is never re-parsed as a parameter name, so
        the child rejects it ("A positional parameter cannot be found") and
        never runs. A live-binding test splats the harness's exact hashtable
        shape against each platform New-VM.ps1's REAL param block (extracted by
        AST), so all three hosts' signatures are exercised on any dev machine.
      * Both child invocations capture $? on the immediately-following statement
        and gate on it. $LASTEXITCODE cannot see a child that never RAN
        (parameter-binding or parse failure leaves it $null); without the $?
        gate the run sails on and prints a false "READY" banner.
      * ConvertTo-YurunaMacAddress (Yuruna.Common) normalizes the accepted
        notations to canonical colon form and rejects multicast / all-zero /
        mixed-separator / wrong-length values with $null.

    The throw-based Assert-* helpers and the AST readers live in the file's
    BeforeAll, which is the scope Pester 5 shares with the It blocks; defining
    them at script scope instead makes every It fail on a missing command rather
    than on an assertion, because script scope belongs to the discovery pass only.
#>

BeforeAll {
$here    = Split-Path -Parent $PSCommandPath
$testDir = Split-Path -Parent $here
$script:startCp  = Join-Path $testDir 'service/Start-CachingProxyServiceVM.ps1'
$script:repoRoot = Split-Path -Parent $testDir

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# Readiness and configuration service tests compare the English recovery instructions.
$script:OperatorModule = Import-Module (Join-Path $script:repoRoot 'automation/Yuruna.Globalization.psm1') -Global -PassThru -DisableNameChecking
$script:PreviousOperatorContext = & $script:OperatorModule { $script:OperatorContext }
$null = Get-YurunaOperatorLocale
& $script:OperatorModule { $script:OperatorContext = New-LocaleContext -ConfigLanguage 'en-US' -ProcessCulture 'en-US' }

function Get-Ast {
    param([string]$Path)
    Assert-True (Test-Path -LiteralPath $Path) "script exists: $Path"
    $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errs)
    if ($errs) { throw "Parse errors in $($Path): $($errs[0].Message)" }
    return $ast
}


function Get-WhileConditionText {
    param($Ast)
    @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.WhileStatementAst] }, $true) |
        ForEach-Object { $_.Condition.Extent.Text })
}

function Get-ForConditionText {
    param($Ast)
    @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForStatementAst] }, $true) |
        ForEach-Object { $_.Condition.Extent.Text })
}

# Text of every if-statement condition (AST nodes only -- comments excluded).
function Get-IfConditionText {
    param($Ast)
    $texts = @()
    foreach ($ifs in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true))) {
        foreach ($clause in $ifs.Clauses) { $texts += $clause.Item1.Extent.Text }
    }
    $texts
}

# Count of `$global:LASTEXITCODE = $null` resets (AssignmentStatementAst). The
# $global: qualifier is load-bearing: a bare `$LASTEXITCODE = $null` creates a
# script-scoped copy that shadows the engine's global for the rest of the script
# and inside every child scope, so successful natives read back as failures.
function Get-LastExitResetCount {
    param($Ast)
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left.Extent.Text -eq '$global:LASTEXITCODE' -and
        $n.Right.Extent.Text -eq '$null'
    }, $true)).Count
}

# Count of bare (unqualified) `$LASTEXITCODE = ...` assignments -- the scope-shadow
# trap above. Must stay zero.
function Get-LastExitShadowCount {
    param($Ast)
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left.Extent.Text -eq '$LASTEXITCODE'
    }, $true)).Count
}

# Named parameters declared by a script's param() block.
function Get-ScriptParameterName {
    param($Ast)
    if (-not $Ast.ParamBlock) { return @() }
    @($Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
}

# Every assignment whose right-hand side is exactly `$?`, with the pipeline
# statement that immediately precedes it in the same statement block. The
# pairing matters: any statement between the child call and the capture
# overwrites $?, silently disabling the did-it-even-run gate.
function Get-HookCapture {
    param($Ast)
    $captures = @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Right.Extent.Text -eq '$?'
    }, $true))
    foreach ($cap in $captures) {
        $block = $cap.Parent
        while ($block -and $block -isnot [System.Management.Automation.Language.NamedBlockAst] -and
               $block -isnot [System.Management.Automation.Language.StatementBlockAst]) {
            $block = $block.Parent
        }
        $stmts = @($block.Statements)
        $idx = $stmts.IndexOf($cap)
        [pscustomobject]@{
            Name     = $cap.Left.Extent.Text
            Previous = if ($idx -gt 0) { $stmts[$idx - 1].Extent.Text } else { '' }
        }
    }
}

}

AfterAll { & $script:OperatorModule { param($Previous) $script:OperatorContext = $Previous } $script:PreviousOperatorContext }

Describe 'macOS cache adoption with an explicit UTM network mode' {
    It '<Case> selects <Expected> for a healthy cache' -ForEach @(
        @{ Case = 'Shared to Bridged'; Requested = 'Bridged'; Installed = 'Shared'; MacHost = $true; Expected = 'rebuild' }
        @{ Case = 'Bridged to Shared'; Requested = 'Shared'; Installed = 'Bridged'; MacHost = $true; Expected = 'rebuild' }
        @{ Case = 'matching mode'; Requested = 'Bridged'; Installed = 'Bridged'; MacHost = $true; Expected = 'adopt' }
        @{ Case = 'unknown installed mode'; Requested = 'Bridged'; Installed = ''; MacHost = $true; Expected = 'adopt' }
        @{ Case = 'automatic mode'; Requested = $null; Installed = 'Shared'; MacHost = $true; Expected = 'adopt' }
        @{ Case = 'non-UTM host'; Requested = 'Bridged'; Installed = 'Shared'; MacHost = $false; Expected = 'adopt' }
    ) {
        $ast = Get-Ast $script:startCp
        $adoption = $ast.Find({ param($n)
            $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '-not $ForceRebuild'
        }, $true)
        $adoptBody = $adoption.Find({ param($n)
            $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$cpAdopt.Adoptable'
        }, $true).Clauses[0].Item2.Extent
        $offset = $adoptBody.StartOffset - $adoption.Extent.StartOffset
        # Execute the production decision and replace only the side effects of adoption.
        $decision = $adoption.Extent.Text.Remove($offset, $adoptBody.EndOffset - $adoptBody.StartOffset).Insert($offset, '{ return "adopt" }')
        $fixture = [scriptblock]::Create('param([bool]$FixtureMacOS, [string]$FixtureScriptRoot); $ForceRebuild = $false; $VMName = "fixture-cache"' + "`n" +
            $decision.Replace('$IsMacOS', '$FixtureMacOS').Replace('$PSScriptRoot', '$FixtureScriptRoot') + "`n" + '"rebuild"')
        function Initialize-YurunaHost { param($RepoRoot) $null = $RepoRoot }
        function Test-CachingProxyServiceAdoptable { param($VMName) @{ Adoptable = $VMName -eq 'fixture-cache'; Reason = 'healthy' } }
        function Resolve-UtmNetworkMode { $env:YURUNA_UTM_SERVICE_NETWORK_MODE }
        function Get-UtmNetworkModeFromBundle {
            param($VMName)
            if (-not $MacHost -or -not $Requested -or $VMName -ne 'fixture-cache') { throw 'Unexpected UTM bundle read.' }
            $Installed
        }
        Mock Import-Module { }
        $savedMode = Save-YurunaTestEnvironment -Name 'YURUNA_UTM_SERVICE_NETWORK_MODE'
        try {
            $env:YURUNA_UTM_SERVICE_NETWORK_MODE = $Requested
            & $fixture -FixtureMacOS:$MacHost -FixtureScriptRoot (Split-Path -Parent $script:startCp) | Should -BeExactly $Expected
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedMode
        }
    }
}

Describe 'proxy CA preparation and recovery entry points' {
    BeforeAll {
        # The readiness region as its own block: the proxy answered at
        # 192.0.2.42 and no stop was requested. The dashboard stand-in sets the
        # line and records each page check (a call without -LineOnly) in
        # $landing when the caller defines it; -LandingFunction replaces it,
        # and -After runs statements of the script after the region.
        function Get-ReadinessRegionBlock {
            param([string]$ParamBlock = 'param([switch]$RepairPoolCATrust = $true, [ref]$DashboardLine)',
                [string]$LandingFunction = 'function Write-CachingProxyLandingPageStatus { param([string]$CacheIP, [string]$LanIP, [ref]$DashboardLine, [switch]$LineOnly) $null = $LanIP; if ($DashboardLine) { $DashboardLine.Value = "Lab dashboard (fixture): http://$CacheIP/" }; if (-not $LineOnly -and $null -ne $landing) { $landing.Add($CacheIP) } }',
                [string]$After = '')
            $source = Get-Content -LiteralPath $script:startCp -Raw
            $begin = $source.IndexOf('# --- REGION: Confirm caching proxy readiness')
            $end = $source.IndexOf("`$serviceOpResult = 'confirmed'", $begin)
            [scriptblock]::Create($ParamBlock + "`n" +
                '$cacheIP = "192.0.2.42"; $cacheLanIP = $null; $VMName = "fixture-proxy"; $ModulesDir = "fixture"; $poolRepairArgs = @{}; $serviceOp = $null' + "`n" +
                '$dashboardOutput = @{}; if ($DashboardLine) { $dashboardOutput.DashboardLine = $DashboardLine }' + "`n" +
                'function Test-YurunaServiceOperationCurrent { param($Context) $null = $Context; $true }' + "`n" +
                $LandingFunction + "`n" +
                $source.Substring($begin, $end - $begin) + "`n" + $After)
        }
    }
    It 'enables recovery and selects a rebuild without any recovery argument' {
        $ast = Get-Ast $script:startCp
        $decision = @($ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$RepairPoolCATrust'
        })[0]
        $fixture = [scriptblock]::Create($ast.ParamBlock.Extent.Text + "`n" + $decision.Extent.Text +
            "`n" + '[pscustomobject]@{Repair=[bool]$RepairPoolCATrust;Rebuild=[bool]$ForceRebuild;Forwarded=[bool]$PSBoundParameters["ForceRebuild"]}')
        $result = & $fixture
        $result.Repair | Should -BeTrue
        $result.Rebuild | Should -BeTrue
        $result.Forwarded | Should -BeTrue
    }

    It 'enrolls trust after a rebuild: repair=<Strict>, result=<Case>' -ForEach @(
        @{Strict=$false;Case='success';Success=$true;Count=1;Raises=$false;ExpectedThrow=$false;Warnings=0}
        @{Strict=$true;Case='success';Success=$true;Count=1;Raises=$false;ExpectedThrow=$false;Warnings=0}
        @{Strict=$false;Case='partial';Success=$false;Count=1;Raises=$false;ExpectedThrow=$false;Warnings=1}
        @{Strict=$false;Case='empty inventory';Success=$false;Count=0;Raises=$false;ExpectedThrow=$false;Warnings=0}
        @{Strict=$true;Case='partial';Success=$false;Count=1;Raises=$false;ExpectedThrow=$true;Warnings=0}
        @{Strict=$true;Case='empty inventory';Success=$false;Count=0;Raises=$false;ExpectedThrow=$true;Warnings=0}
        @{Strict=$false;Case='invalid statement';Success=$false;Count=0;Raises=$true;ExpectedThrow=$false;Warnings=1}
        @{Strict=$true;Case='invalid statement';Success=$false;Count=0;Raises=$true;ExpectedThrow=$true;Warnings=0}
    ) {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('# --- REGION: Confirm caching proxy readiness')
        $end = $source.IndexOf("`$serviceOpResult = 'confirmed'", $begin)
        $complete = [scriptblock]::Create('param([bool]$RepairPoolCATrust)' + "`n" +
            '$cacheIP = "192.0.2.42"; $ModulesDir = "fixture"; $poolRepairArgs = @{}; $serviceOp = $null' + "`n" +
            'function Test-YurunaServiceOperationCurrent { param($Context) $null = $Context; $true }' + "`n" + $source.Substring($begin, $end - $begin))
        function Repair-CachingProxyPoolCATrust {
            [CmdletBinding(SupportsShouldProcess)]
            [OutputType([hashtable])]
            param([string]$CacheHost, [object[]]$HostRecord)
            if ($PSCmdlet.ShouldProcess($CacheHost, 'Fixture enrollment')) { @{Success=$true;Hosts=$HostRecord;Proxy=$CacheHost} }
        }
        Mock Repair-CachingProxyPoolCATrust {
            if ($Raises) { throw 'fixture-invalid-statement' }
            @{Success=$Success;Hosts=@(1..$Count | Where-Object { $Count -gt 0 } | ForEach-Object { @{Success=$Success} })}
        }
        Mock Import-Module { }
        Mock Write-Warning { }
        if ($ExpectedThrow) { { & $complete -RepairPoolCATrust $Strict } | Should -Throw }
        else { & $complete -RepairPoolCATrust $Strict }
        Should -Invoke Repair-CachingProxyPoolCATrust -Times 1 -Exactly -ParameterFilter { $CacheHost -eq '192.0.2.42' }
        Should -Invoke Write-Warning -Times $Warnings -Exactly
    }
    It 'keeps a working proxy available during automatic enrollment with <Case>' -ForEach @(
        @{Case='an offline pool host';Count=1;Warnings=1;Raises=$false}
        @{Case='no registered hosts yet';Count=0;Warnings=0;Raises=$false}
        @{Case='an invalid signed CA statement';Count=0;Warnings=0;Raises=$true}
    ) {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('# --- REGION: Confirm caching proxy readiness')
        $end = $source.IndexOf("`$serviceOpResult = 'confirmed'", $begin)
        $complete = [scriptblock]::Create('param([switch]$RepairPoolCATrust = $true)' + "`n" +
            '$cacheIP = "192.0.2.42"; $ModulesDir = "fixture"; $poolRepairArgs = @{}; $serviceOp = $null' + "`n" +
            'function Test-YurunaServiceOperationCurrent { param($Context) $null = $Context; $true }' + "`n" + $source.Substring($begin, $end - $begin))
        function Repair-CachingProxyPoolCATrust {
            [CmdletBinding(SupportsShouldProcess)]
            [OutputType([hashtable])]
            param([string]$CacheHost)
            if ($PSCmdlet.ShouldProcess($CacheHost, 'Fixture enrollment')) { @{Success=$false;Hosts=@()} }
        }
        Mock Repair-CachingProxyPoolCATrust { if ($Raises) { throw 'fixture-invalid-statement' }; @{Success=$false;Hosts=@(1..$Count | Where-Object { $Count -gt 0 } | ForEach-Object { @{HostId=('a'*32);Success=$false;Reason='host-config-read';HttpStatus=0} })} }
        Mock Import-Module { }
        Mock Write-Warning { }
        if ($Raises) { { & $complete } | Should -Throw '*fixture-invalid-statement*' }
        else { { & $complete } | Should -Not -Throw }
        Should -Invoke Repair-CachingProxyPoolCATrust -Times 1 -Exactly
        Should -Invoke Write-Warning -Times $Warnings -Exactly
    }

    It 'rechecks its start intent before it pushes the CA to the pool or confirms' {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('# --- REGION: Confirm caching proxy readiness')
        $region = $source.Substring($begin, $source.IndexOf("`$serviceOpResult = 'confirmed'", $begin) - $begin)
        $recheck = $region.IndexOf('Test-YurunaServiceOperationCurrent -Context $serviceOp')
        $recheck | Should -BeGreaterThan 0
        $recheck | Should -BeLessThan $region.IndexOf('Repair-CachingProxyPoolCATrust')
    }
    It 'checks the builder plan before its own teardown' {
        $ast = Get-Ast $script:startCp
        $plan = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-YurunaServiceVMBuildPlan'}, $true))
        $teardown = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Remove-VM', 'Remove-HostProxy')}, $true))
        $plan.Count | Should -Be 1
        $plan[0].Extent.Text | Should -Match '-BuilderPath \$NewVMScript'
        $teardown.Count | Should -BeGreaterThan 0
        foreach ($call in $teardown) { $plan[0].Extent.EndOffset | Should -BeLessThan $call.Extent.StartOffset }
    }
    It 'persists the existing CA before any entry-point VM deletion' {
        $ast = Get-Ast $script:startCp
        $ca = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-YurunaBumpCA'}, $true))
        $remove = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Remove-VM'}, $true))
        $ca.Count | Should -Be 1
        $remove.Count | Should -BeGreaterThan 0
        foreach ($call in $remove) { $ca[0].Extent.StartOffset | Should -BeLessThan $call.Extent.StartOffset }
        $ca[0].Extent.Text | Should -Match '-ReadExistingCA'
    }
    It 'repairs trust only after building the proxy' {
        $ast = Get-Ast $script:startCp
        (Get-ScriptParameterName $ast) | Should -Contain 'RepairPoolCaTrust'
        $repairs = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Repair-CachingProxyPoolCATrust'}, $true))
        $repairs.Count | Should -Be 1
        $build = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-YurunaServiceVMBuilderRun'}, $true))
        $build.Count | Should -Be 1
        $repairs[0].Extent.StartOffset | Should -BeGreaterThan $build[0].Extent.StartOffset
    }
    It 'restarts the credential service for a rebuild while keeping adoption inexpensive' {
        $ast = Get-Ast $script:startCp
        $calls = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-YurunaConfigServiceIfEnabled'}, $true))
        $calls.Count | Should -Be 2
        $calls[0].Extent.Text | Should -Not -Match '-Restart'
        $calls[1].Extent.Text | Should -Match '-Restart'
    }
    It 'selects rebuild=<Expected> for repair=<Repair> and explicit rebuild=<Force>' -ForEach @(
        @{Repair=$true;Force=$false;Expected=$true}
        @{Repair=$true;Force=$true;Expected=$true}
        @{Repair=$false;Force=$false;Expected=$false}
        @{Repair=$false;Force=$true;Expected=$true}
    ) {
        $ast = Get-Ast $script:startCp
        $decision = @($ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$RepairPoolCATrust'
        })
        $decision.Count | Should -Be 1
        $relaunch = @($ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('Invoke-LibvirtGroupReExecIfNeeded ') })[0]
        $decision[0].Extent.StartOffset | Should -BeLessThan $relaunch.Extent.StartOffset
        $adopt = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Extent.Text.StartsWith('if (-not $ForceRebuild)')}, $true))[0]
        $fixture = [scriptblock]::Create('param([bool]$RepairPoolCATrust, [bool]$ForceRebuild)' + "`n" +
            $decision[0].Extent.Text + "`n" + '[pscustomobject]@{Rebuild=[bool]$ForceRebuild;Forwarded=[bool]$PSBoundParameters["ForceRebuild"];AdoptAllowed=(' + $adopt.Clauses[0].Item1.Extent.Text + ')}')
        $result = & $fixture -RepairPoolCATrust $Repair -ForceRebuild $Force
        $result.Rebuild | Should -Be $Expected
        $result.Forwarded | Should -Be $Expected
        $result.AdoptAllowed | Should -Be (-not $Expected)
    }
    It 'retains the old pool inventory before teardown for hosts whose cycles are stopped' {
        $ast = Get-Ast $script:startCp
        $snapshot = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$poolRepairArgs.HostRecord'}, $true))
        $remove = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Remove-VM'}, $true))
        $snapshot.Count | Should -Be 1
        foreach ($call in $remove) { $snapshot[0].Extent.StartOffset | Should -BeLessThan $call.Extent.StartOffset }
        $repair = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Repair-CachingProxyPoolCATrust'}, $true))[-1]
        $repair.Extent.Text | Should -Match '@poolRepairArgs'
    }
    It 'captures stopped hosts from the existing proxy at <Address>' -ForEach @(
        @{Address='192.0.2.42';Url='http://192.0.2.42:9400/api/v1/pool-status'}
        @{Address='2001:db8::42';Url='http://[2001:db8::42]:9400/api/v1/pool-status'}
    ) {
        Import-Module (Join-Path $script:repoRoot 'automation/Yuruna.Common.psm1') -Global -DisableNameChecking
        $ast = Get-Ast $script:startCp
        $capture = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
            $n.Clauses[0].Item1.Extent.Text -eq "(Get-VMState -VMName `$VMName) -ne 'absent'" -and $n.Extent.Text.Contains('$previousPool')}, $true))[0]
        function Get-VMState { 'running' }
        function Get-VMIP { $Address }
        Mock Invoke-RestMethod {
            $script:SnapshotUrl = [string]$Uri
            @{hosts=@(@{hostId=('a'*32);baseUrl='http://192.0.2.7:8080'})}
        }
        $runCapture = [scriptblock]::Create('param([switch]$RepairPoolCATrust, [string]$VMName)' + "`n" +
            '$poolRepairArgs = @{}' + "`n" + $capture.Extent.Text + "`n" + 'return ,$poolRepairArgs')
        $poolRepairArgs = & $runCapture -RepairPoolCATrust -VMName 'owned-proxy'
        $poolRepairArgs.ContainsKey('HostRecord') | Should -BeTrue
        @($poolRepairArgs.HostRecord).Count | Should -Be 1
        $poolRepairArgs.HostRecord[0].hostId | Should -BeExactly ('a'*32)
        $script:SnapshotUrl | Should -BeExactly $Url

        # A proxy that has never seen a host must leave discovery to the
        # rebuilt proxy, which can have hosts by the time it is ready.
        Mock Invoke-RestMethod { '{"hosts":null}' | ConvertFrom-Json }
        $empty = & $runCapture -RepairPoolCATrust -VMName 'empty-proxy'
        $empty.ContainsKey('HostRecord') | Should -BeFalse
    }
    It 'warns once for pending hosts, naming each once with the facts its result holds' {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { @{Success=$false;Hosts=@(
            @{HostId=('1'*32);Success=$true;Reason='enrolled'}
            @{HostId=('2'*32);Success=$false;Reason='host-config-write';HttpStatus=403;ControlReason='proof-invalid';Cause='key-mismatch'}
            @{HostId=('3'*32);Success=$false;Reason='host-config-write';HttpStatus=403;ControlReason='proof-invalid';Cause='key-mismatch'})} }
        Mock Import-Module { }
        $script:Warned = [Collections.Generic.List[string]]::new()
        Mock Write-Warning { $script:Warned.Add($Message) }
        & $complete
        $script:Warned | Should -HaveCount 1
        $script:Warned[0] | Should -Match 'not confirmed as enrolled on 2 of 3 pool hosts'
        $script:Warned[0] | Should -Match ([regex]::Escape(('2'*32) + ': host-config-write (HTTP 403; proof-invalid; key-mismatch)'))
        ([regex]::Matches($script:Warned[0], '3{32}')).Count | Should -Be 1
        $script:Warned[0] | Should -Not -Match '1{32}'
        $script:Warned[0] | Should -Not -Match 'retry on this builder|restore host control'
    }
    It 'leaves the Syzygy recovery warning as the only warning for pending hosts' {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust {
            Write-Warning 'fixture enrollment refusal'
            @{Success=$false;Hosts=@(@{HostId=('2'*32);Success=$false;Reason='host-config-write';HttpStatus=403;Cause='key-mismatch'})}
        }
        Mock Import-Module { }
        $warnings = @(& $complete -DashboardLine ([ref]'') 3>&1)
        $warnings | Should -HaveCount 1
        "$($warnings[0])" | Should -BeExactly 'fixture enrollment refusal'
        { & $complete -DashboardLine ([ref]'') -RepairPoolCATrust } | Should -Throw '*proxy-ca-pool-repair-incomplete*'
    }
    It 'names a pending host without an HTTP status or reason with no empty parts' {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { @{Success=$false;Hosts=@(@{HostId=('a'*32);Success=$false;Reason='host-config-read';HttpStatus=0;ControlReason=''})} }
        Mock Import-Module { }
        $script:Warned = [Collections.Generic.List[string]]::new()
        Mock Write-Warning { $script:Warned.Add($Message) }
        & $complete
        $script:Warned[0] | Should -Match ([regex]::Escape(('a'*32) + ': host-config-read.'))
        $script:Warned[0] | Should -Not -Match 'HTTP 0|\(\)|; \)'
    }
    It 'names a pending host by its cause when its result holds no HTTP status' {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { @{Success=$false;Hosts=@(@{HostId=('a'*32);Success=$false;Reason='host-config-check';HttpStatus=0;ControlReason='';Cause='config-unreadable'})} }
        Mock Import-Module { }
        $script:Warned = [Collections.Generic.List[string]]::new()
        Mock Write-Warning { $script:Warned.Add($Message) }
        & $complete
        $script:Warned | Should -HaveCount 1
        $script:Warned[0] | Should -Match 'not confirmed as enrolled on 1 of 1 pool hosts'
        $script:Warned[0] | Should -Match ([regex]::Escape(('a'*32) + ': host-config-check (config-unreadable).'))
        $script:Warned[0] | Should -Not -Match 'HTTP 0|; \)|\(;'
    }
    # An inventory row this builder cannot use gets no next step, and a write
    # without a clear answer may have landed, so the summary claims neither
    # that the key is missing nor that each warning names a step.
    It 'claims only what the results hold for an unusable inventory row and an unconfirmed write' {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { @{Success=$false;Hosts=@(
            @{HostId=('1'*32);Success=$true;Reason='enrolled'}
            @{HostId='not-a-host-id';Success=$false;Reason='host-record';HttpStatus=0;ControlReason='';Cause='record-invalid'}
            @{HostId=('3'*32);Success=$false;Reason='host-config-verification';HttpStatus=0;ControlReason='';Cause='unconfirmed'})} }
        Mock Import-Module { }
        $script:Warned = [Collections.Generic.List[string]]::new()
        Mock Write-Warning { $script:Warned.Add($Message) }
        & $complete
        $script:Warned | Should -HaveCount 1
        $script:Warned[0] | Should -Match 'not confirmed as enrolled on 2 of 3 pool hosts'
        $script:Warned[0] | Should -Match ([regex]::Escape('not-a-host-id: host-record (record-invalid)'))
        $script:Warned[0] | Should -Match ([regex]::Escape(('3'*32) + ': host-config-verification (unconfirmed)'))
        $script:Warned[0] | Should -Not -Match 'not enrolled on|what to do next'
    }
    It 'keeps the code of an explicitly requested recovery that stays incomplete' {
        $complete = Get-ReadinessRegionBlock -ParamBlock 'param([bool]$RepairPoolCATrust, [ref]$DashboardLine)'
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { @{Success=$false;Hosts=@(@{HostId=('a'*32);Success=$false;Reason='host-config-read';HttpStatus=0;ControlReason=''})} }
        Mock Import-Module { }
        Mock Write-Warning { }
        { & $complete -RepairPoolCATrust $true } | Should -Throw -ExpectedMessage ('proxy-ca-pool-repair-incomplete: ' + ('a'*32) + ': host-config-read; see per-host results and retry on this builder')
    }
    It 'names the running proxy and keeps the code when recovery stops before any host, bound=<Bound>' -ForEach @(@{ Bound = $false }, @{ Bound = $true }) {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { throw 'proxy-ca-repair-aggregator-unavailable: no hosts changed' }
        Mock Import-Module { }
        Mock Write-Warning { }
        $thrown = ''
        try { if ($Bound) { & $complete -RepairPoolCATrust } else { & $complete } } catch { $thrown = $_.Exception.Message }
        $thrown | Should -Match "'fixture-proxy' is running at 192\.0\.2\.42"
        $thrown | Should -Match ([regex]::Escape('proxy-ca-repair-aggregator-unavailable: no hosts changed'))
        # Each command rebuilds the proxy and repeats recovery; a setup re-run
        # adopts the healthy proxy instead.
        $thrown | Should -Match ([regex]::Escape('pwsh test/lab/Start-Syzygy.ps1'))
        $thrown | Should -Match ([regex]::Escape('pwsh test/service/Start-CachingProxyServiceVM.ps1'))
        Should -Invoke Write-Warning -Times 0 -Exactly
    }
    It 'publishes the dashboard line before a recovery stop' {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { throw 'proxy-ca-repair-statement-invalid: no hosts changed' }
        Mock Import-Module { }
        $line = [ref]''
        { & $complete -DashboardLine $line } | Should -Throw
        $line.Value | Should -BeExactly 'Lab dashboard (fixture): http://192.0.2.42/'
    }
    It 'publishes the line during the readiness check for a caller that asked, and checks the page there for neither (<Case>)' -ForEach @(
        @{ Case = 'asked'; Asked = $true; Expected = 'Lab dashboard (fixture): http://192.0.2.42/' }
        @{ Case = 'not asked'; Asked = $false; Expected = '' }
    ) {
        $complete = Get-ReadinessRegionBlock
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        Mock Repair-CachingProxyPoolCATrust { @{Success=$true;Hosts=@(@{Success=$true;Reason='enrolled'})} }
        Mock Import-Module { }
        $landing = [Collections.Generic.List[string]]::new()
        $line = [ref]''
        if ($Asked) { & $complete -DashboardLine $line } else { & $complete }
        $landing.Count | Should -Be 0
        $line.Value | Should -BeExactly $Expected
    }
    It 'publishes only the line before recovery and checks the page after it for every caller' {
        $ast = Get-Ast $script:startCp
        $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-CachingProxyLandingPageStatus' }, $true) |
            Where-Object { $_.Extent.Text -match '-CacheIP \$cacheIP ' })
        $repair = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Repair-CachingProxyPoolCATrust' }, $true))[0]
        $lineOnly = { param($Call) @($Call.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'LineOnly' }).Count -gt 0 }
        $early = @($calls | Where-Object { & $lineOnly $_ })
        $checks = @($calls | Where-Object { -not (& $lineOnly $_) })
        $early | Should -HaveCount 1
        $checks | Should -HaveCount 1
        $early[0].Extent.EndOffset | Should -BeLessThan $repair.Extent.StartOffset
        $node = $early[0].Parent
        while ($node -and $node -isnot [Management.Automation.Language.IfStatementAst]) { $node = $node.Parent }
        $node.Clauses[0].Item1.Extent.Text | Should -BeExactly '$DashboardLine'
        $checks[0].Extent.StartOffset | Should -BeGreaterThan $repair.Extent.EndOffset
        $guards = for ($node = $checks[0].Parent; $node; $node = $node.Parent) {
            if ($node -is [Management.Automation.Language.IfStatementAst]) { $node.Clauses[0].Item1.Extent.Text }
        }
        @($guards | Where-Object { $_ -match 'DashboardLine' }) | Should -HaveCount 0 -Because 'a caller that asked for the line gets the page check too'
    }
    # On UTM the proxy answers before the guest starts the landing daemon,
    # which comes up beside the aggregator recovery waits for. The script's own
    # dashboard function and summary statement run here against a page that
    # answers 503 until recovery has run.
    It 'checks the page only after recovery, so a page that comes up beside the aggregator is not reported (<Case>)' -ForEach @(
        @{ Case = 'asked for the line'; Asked = $true }
        @{ Case = 'not asked'; Asked = $false }
    ) {
        $ast = Get-Ast $script:startCp
        $landingFunction = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Write-CachingProxyLandingPageStatus' }, $true)
        $summary = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-CachingProxyLandingPageStatus' }, $true))[-1]
        while ($summary.Parent -and -not ($summary.Parent -is [Management.Automation.Language.StatementBlockAst] -and
                $summary.Parent.Parent -is [Management.Automation.Language.IfStatementAst] -and $summary.Parent.Parent.Clauses[0].Item1.Extent.Text -ceq '$cacheIP')) {
            $summary = $summary.Parent
        }
        $summary.Parent | Should -Not -BeNullOrEmpty -Because 'the summary checks the page inside its if ($cacheIP) block'
        $complete = Get-ReadinessRegionBlock -LandingFunction $landingFunction.Extent.Text -After $summary.Extent.Text
        function Repair-CachingProxyPoolCATrust { [CmdletBinding(SupportsShouldProcess)] param([string]$CacheHost) $null = $CacheHost }
        function Get-YurunaSyzygyDashboardLabel { param([string]$Route) "Lab dashboard ($Route)" }
        $script:Steps = [Collections.Generic.List[string]]::new()
        Mock Repair-CachingProxyPoolCATrust { $script:Steps.Add('recovery'); @{Success=$true;Hosts=@(@{Success=$true;Reason='enrolled'})} }
        Mock Invoke-WebRequest {
            $script:Steps.Add('page')
            if ($script:Steps.Contains('recovery')) { [pscustomobject]@{ StatusCode = 200; Content = '<html><head><title>Yuruna</title></head></html>' } }
            else { [pscustomobject]@{ StatusCode = 503; Content = '' } }
        }
        Mock Import-Module { }
        $script:Warned = [Collections.Generic.List[string]]::new()
        Mock Write-Warning { $script:Warned.Add($Message) }
        $line = [ref]''
        $printed = @(if ($Asked) { & $complete -DashboardLine $line } else { & $complete })
        $script:Warned | Should -HaveCount 0
        @($script:Steps) | Should -Be @('recovery', 'page')
        if ($Asked) {
            $line.Value | Should -BeExactly 'Lab dashboard (CacheAddress): http://192.0.2.42/'
            $printed.Count | Should -Be 0
        } else {
            $printed | Should -Be @('  Lab dashboard (CacheAddress): http://192.0.2.42/')
        }
    }
}

# Start-Syzygy runs this script in its own session with ErrorActionPreference
# Stop. A refusal reported with a plain Write-Error would then throw past the
# exit that carries its code.
Describe 'Start-CachingProxyServiceVM.ps1 refuses with its exit code under a caller that stops on errors' {
    It 'refuses an invalid VM name with exit 1 and a non-terminating error' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_LEVEL', 'YURUNA_CHILD_TRANSCRIPT_DIR'
        $savedInformation = $global:InformationPreference
        $savedProgress = $global:ProgressPreference
        try {
            Remove-Item -LiteralPath Env:YURUNA_LOG_LEVEL, Env:YURUNA_CHILD_TRANSCRIPT_DIR -ErrorAction SilentlyContinue
            $outcome = & {
                $ErrorActionPreference = 'Stop'
                $records = & $script:startCp -VMName 'bad name!' 2>&1
                [pscustomobject]@{ Ran = $?; Exit = $LASTEXITCODE; Records = @($records) }
            }
            $outcome.Ran | Should -BeFalse
            $outcome.Exit | Should -Be 1
            $errors = @($outcome.Records | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
            $errors | Should -HaveCount 1
            "$($errors[0])" | Should -Match ([regex]::Escape("Invalid VMName 'bad name!'"))
        } finally {
            $global:InformationPreference = $savedInformation
            $global:ProgressPreference = $savedProgress
            Restore-YurunaTestEnvironment -Saved $savedEnvironment
        }
    }
    It 'reports <Case> with exit 1' -ForEach @(
        @{ Case = 'a base image fetch that failed'; Body = 'exit 3'; Message = 'Get-Image.ps1 failed (exit 3).' }
        @{ Case = 'a base image fetch that left no image'; Body = 'exit 0'; Message = "Get-Image.ps1 exited 0 but '" }
    ) {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('# --- REGION: Acquire the base image')
        $end = $source.IndexOf('# --- REGION: Start the Syzygy service', $begin)
        $region = Join-Path $TestDrive 'acquire-base-image.ps1'
        Set-Content -LiteralPath $region -Value ('param([string]$GetImageScript, [string]$ImageFile)' + "`n" + $source.Substring($begin, $end - $begin))
        $fetch = Join-Path $TestDrive 'Get-Image.ps1'
        Set-Content -LiteralPath $fetch -Value $Body
        $savedExit = $global:LASTEXITCODE
        try {
            $outcome = & {
                $ErrorActionPreference = 'Stop'
                $records = & $region -GetImageScript $fetch -ImageFile (Join-Path $TestDrive 'absent.img') 2>&1
                [pscustomobject]@{ Ran = $?; Exit = $LASTEXITCODE; Records = @($records) }
            }
        } finally { $global:LASTEXITCODE = $savedExit }
        $outcome.Ran | Should -BeFalse
        $outcome.Exit | Should -Be 1
        (@($outcome.Records | Where-Object { $_ -is [Management.Automation.ErrorRecord] }) -join ' ') | Should -Match ([regex]::Escape($Message))
    }
    # Each refusal runs on its own, from the script's own text, with only the
    # values its condition reads.
    It 'refuses <Case> with exit 1 and a non-terminating error' -ForEach @(
        @{ Case = 'a failed preflight'; Condition = '$preflightErrors.Count -gt 0'; Setup = '$preflightErrors = @("fixture blocking issue")'; Message = 'preflight failed (1 blocking issue(s))' }
        @{ Case = 'a start the service census refused'; Condition = '-not $serviceOp.Proceed'; Setup = '$serviceOp = [pscustomobject]@{ Proceed = $false; Message = "refused by fixture" }'; Message = 'refused by fixture' }
        @{ Case = 'a lifecycle lock another bring-up holds'; Condition = '-not $cpLock.Acquired'; Setup = '$cpLock = [pscustomobject]@{ Acquired = $false; HolderPid = 4242 }'; Message = 'holds the lock (PID 4242)' }
        @{ Case = 'an invalid MAC address'; Condition = '-not $MacAddress'; Setup = '$MacAddress = $null'; Message = 'Invalid -MacAddress' }
        @{ Case = 'a UTM bundle without a network mode'; Condition = "`$cacheNetworkMode -notin 'Shared', 'Bridged'"; Setup = '$cacheNetworkMode = ""; $UtmDir = "fixture.utm"'; Message = "network mode in the UTM bundle 'fixture.utm'" }
        @{ Case = 'a UTM registration that never came'; Condition = '-not $registered'; Setup = '$registered = $false; $VMName = "fixture-vm"; function Stop-UtmDialogWatchdog { }'; Message = "UTM did not register 'fixture-vm' within 30 s" }
    ) {
        $wanted = $Condition
        $refusal = @((Get-Ast $script:startCp).FindAll({ param($n)
            $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -ceq $wanted
        }.GetNewClosure(), $true))
        $refusal | Should -HaveCount 1
        $refusalScript = Join-Path $TestDrive 'refusal.ps1'
        Set-Content -LiteralPath $refusalScript -Value ($Setup + "`n" + $refusal[0].Extent.Text)
        $savedExit = $global:LASTEXITCODE
        try {
            $outcome = & {
                $ErrorActionPreference = 'Stop'
                $records = & $refusalScript 2>&1
                [pscustomobject]@{ Ran = $?; Exit = $LASTEXITCODE; Records = @($records) }
            }
        } finally { $global:LASTEXITCODE = $savedExit }
        $outcome.Ran | Should -BeFalse
        $outcome.Exit | Should -Be 1
        $errors = @($outcome.Records | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
        $errors | Should -HaveCount 1
        "$($errors[0])" | Should -Match ([regex]::Escape($Message))
    }
}

Describe 'Start-CachingProxyServiceVM.ps1 reports the lab dashboard endpoint' {
    BeforeAll {
        Import-Module (Join-Path $script:repoRoot 'automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyDiscovery.psm1') -DisableNameChecking
        $script:LandingHasOperationTimeout = (Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')
        $definition = (Get-Ast $script:startCp).Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-CachingProxyLandingPageStatus'
        }, $true)
        if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
    }

    It 'prints the dashboard URL for <Route>' -ForEach @(
        @{ Route = 'a direct cache VM'; LanIp = '192.0.2.170'; Address = '192.0.2.170'; Label = 'LAN-direct cache VM' }
        @{ Route = 'a forwarded cache VM'; LanIp = '192.0.2.159'; Address = '192.0.2.159'; Label = 'via the host port forwarder' }
        @{ Route = 'a cache VM without a LAN address'; LanIp = ''; Address = '192.0.2.170'; Label = 'cache VM address' }
    ) {
        Mock Invoke-WebRequest { @{ StatusCode = 200; Content = '<html><head><title>Yuruna</title></head></html>' } }
        $records = @(Write-CachingProxyLandingPageStatus -CacheIP '192.0.2.170' -LanIp $LanIP 3>&1)
        $url = "http://$Address/"
        ($records -join ' ') | Should -Match "Lab dashboard.*$([regex]::Escape($url))"
        ($records -join ' ') | Should -Match ([regex]::Escape($Label))
        @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] }) | Should -HaveCount 0
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $connectTimeout = if ($script:LandingHasOperationTimeout) { $ConnectionTimeoutSeconds } else { $TimeoutSec }
            [string]$Uri -eq $url -and $NoProxy -and $MaximumRedirection -eq 0 -and $connectTimeout -gt 0 -and $connectTimeout -le 10 -and
                (-not $script:LandingHasOperationTimeout -or ($OperationTimeoutSeconds -gt 0 -and $OperationTimeoutSeconds -le 10))
        }
    }

    It 'uses the shared dashboard label when publishing the final line' {
        function Get-YurunaSyzygyDashboardLabel {
            param([string]$Route)
            return "Fixture dashboard ($Route)"
        }
        Mock Invoke-WebRequest { @{ StatusCode = 200; Content = '<title>Yuruna</title>' } }
        $dashboardLine = ''
        Write-CachingProxyLandingPageStatus -CacheIP '192.0.2.170' -LanIp '192.0.2.170' -DashboardLine ([ref]$dashboardLine)
        $dashboardLine | Should -BeExactly 'Fixture dashboard (LanDirect): http://192.0.2.170/'
    }

    It 'reports <Failure> as a warning without failing VM startup' -ForEach @(
        @{ Failure = 'an unrelated HTTP page'; StatusCode = 200; Content = '<html><head><title>Apache2 Default Page</title></head><body>Yuruna</body></html>'; Reason = '200 served a different page' }
        @{ Failure = 'an HTTP error'; StatusCode = 503; Content = 'Service Unavailable'; Reason = '503' }
    ) {
        Mock Invoke-WebRequest { @{ StatusCode = $StatusCode; Content = $Content } }
        $records = @(Write-CachingProxyLandingPageStatus -CacheIP '192.0.2.170' -LanIp '192.0.2.159' 3>&1)
        $warnings = @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $warnings | Should -HaveCount 1
        [string]$warnings[0] | Should -Match 'http://192\.0\.2\.159/'
        [string]$warnings[0] | Should -Match $Reason
        [string]$warnings[0] | Should -Match 'http://192\.0\.2\.170/'
        @($records | Where-Object { $_ -is [Management.Automation.ErrorRecord] }) | Should -HaveCount 0
    }

    It 'defers the dashboard line without deferring its reachability warning' {
        Mock Invoke-WebRequest { @{ StatusCode = 503; Content = 'Service Unavailable' } }
        $dashboardLine = ''
        $records = @(Write-CachingProxyLandingPageStatus -CacheIP '192.0.2.170' -LanIp '192.0.2.170' -DashboardLine ([ref]$dashboardLine) 3>&1)
        $dashboardLine | Should -BeExactly 'Lab dashboard (LAN-direct cache VM): http://192.0.2.170/'
        $records | Should -HaveCount 1
        $records[0] | Should -BeOfType ([Management.Automation.WarningRecord])
        [string]$records[0] | Should -Match 'HTTP 503'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
    }
}

# A proxy URL can carry a user and password, and the runtime directory is
# read by more than this process.
Describe 'Start-CachingProxyServiceVM.ps1 clears the inherited proxy environment without keeping it' {
    It 'clears the variables, keeps no copy of their values and drops one an older run left' {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('# --- REGION: Clear the inherited proxy environment')
        $end = $source.IndexOf('# --- REGION: Initialize host access', $begin)
        $begin | Should -BeGreaterOrEqual 0
        $end | Should -BeGreaterThan $begin
        $runtime = Join-Path $TestDrive 'proxy-env'
        $null = New-Item -ItemType Directory -Path $runtime -Force
        $leftover = Join-Path $runtime '.caching-proxy-service.env.json'
        Set-Content -LiteralPath $leftover -Value '{"HTTP_PROXY":"http://operator:fixture-secret@192.0.2.9:3128"}'
        $priorEnvironment = Save-YurunaTestEnvironment -Name 'HTTP_PROXY', 'YURUNA_RUNTIME_DIR'
        try {
            $env:HTTP_PROXY = 'http://operator:fixture-secret@192.0.2.9:3128'
            $env:YURUNA_RUNTIME_DIR = $runtime
            # The region resolves module paths from the script's own folder.
            $rootLine = '$PSScriptRoot = ''' + ((Split-Path -Parent $script:startCp) -replace "'", "''") + "'"
            $region = [scriptblock]::Create($rootLine + "`n" + $source.Substring($begin, $end - $begin))
            $verbose = @(& { $VerbosePreference = 'Continue'; & $region } 4>&1 | ForEach-Object { "$_" }) -join "`n"
            Test-Path -LiteralPath Env:HTTP_PROXY | Should -BeFalse
            @(Get-ChildItem -LiteralPath $runtime -Force).Count | Should -Be 0 -Because 'no copy of the values is kept, and the old one is gone'
            $verbose | Should -Match 'HTTP_PROXY'
            $verbose | Should -Not -Match 'fixture-secret'
        } finally {
            Restore-YurunaTestEnvironment -Saved $priorEnvironment
        }
    }
}

Describe 'Start-CachingProxyServiceVM.ps1 explains why it needs sudo' {
    It 'names the Syzygy service port in both the preview and the sudo reasons' {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        # Exercise the Unix preview even on Windows without running preflight or sudo.
        $preview = [regex]::Match($source, '(?ms)^Invoke-LibvirtGroupReExecIfNeeded [^\n]*\n(.*?)^if \(\$IsMacOS\) \{\s+\$HostType =')
        $reasons = [regex]::Match($source, '(?ms)^\$proxyWipeReason = .*?(?=^\[void\]\(Initialize-SudoCache )')
        $preview.Success | Should -BeTrue
        $reasons.Success | Should -BeTrue
        $text = $preview.Groups[1].Value.Replace('$IsMacOS -or $IsLinux', '$true') + $reasons.Value
        $block = [scriptblock]::Create($text + "`n" + '$sudoReasons')
        $records = @(& { $VerbosePreference = 'Continue'; & $block } 4>&1)
        $reason = Format-YurunaOperatorMessage -Key 'runner.caching_proxy_syzygy_port'
        $reason | Should -Match 'Syzygy'
        $records | Should -Contain $reason
        @($records | Where-Object { $_ -is [Management.Automation.VerboseRecord] }).Message -join ' ' |
            Should -Match ([regex]::Escape($reason))
    }
}

# The cache VM's seed is baked from the current CA, so a listener that only
# accepts, such as a service left from a removed runtime tree, must not pass.
Describe 'Start-CachingProxyServiceVM.ps1 builds only against a configuration service a new guest can verify' {
    It '<Case>' -ForEach @(
        @{ Case = 'refuses, with the whole explanation, when no service passes the handshake'; Enabled = $true; Verified = $false }
        @{ Case = 'goes on when the service passes the handshake'; Enabled = $true; Verified = $true }
        @{ Case = 'explains that there is no seeded password when the configuration service is disabled'; Enabled = $false; Verified = $false }
    ) {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('# --- REGION: Start the configuration service')
        $end = $source.IndexOf('# --- REGION: Create the VM', $begin)
        $begin | Should -BeGreaterOrEqual 0
        $end | Should -BeGreaterThan $begin
        # exit would end the test host; the region reports it as a value instead.
        $text = $source.Substring($begin, $end - $begin).Replace('exit 1', "return 'exit 1'")
        # The region resolves the launcher from the script's own folder.
        $text = '$PSScriptRoot = ''' + ((Split-Path -Parent $script:startCp) -replace "'", "''") + "'`n" + $text
        $script:Probed = @()
        $script:Verified = $Verified
        function Start-YurunaConfigServiceIfEnabled {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'The fixture returns the configured port without starting a service.')]
            param($Config, $StartScript, [switch]$Restart)
            $null = $Config, $StartScript, $Restart
            @{ ShouldStart = $Config.enabled; Port = 8443 }
        }
        Mock Import-Module { }
        function Test-YurunaConfigServiceIdentity { param([int]$Port) $script:Probed += $Port; $script:Verified }
        $ModulesDir = $TestDrive
        $cpConfig = @{ enabled = $Enabled }
        $null = $ModulesDir, $cpConfig # Read by the region.
        $region = [scriptblock]::Create($text)
        $record = @(& { $ErrorActionPreference = 'Continue'; $VerbosePreference = 'Continue'; & $region } 2>&1 4>&1 6>&1)
        if (-not $Enabled) {
            $script:Probed | Should -HaveCount 0
            $record | Should -Not -Contain 'exit 1'
            $record -join ' ' | Should -Match 'ypool-nas'
            $record -join ' ' | Should -Not -Match 'baked NAS credential'
            return
        }
        $script:Probed | Should -Be @(8443) -Because 'the gate is the guests'' own handshake, not a TCP accept'
        $errors = @($record | Where-Object { $_ -is [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
        $shown = @($record | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$($_.MessageData)" })
        if ($Verified) {
            $record | Should -Not -Contain 'exit 1'
            $errors | Should -HaveCount 0
        } else {
            $record | Should -Contain 'exit 1'
            $errors | Should -Be @("no configuration service on :8443 passes the guests' mTLS handshake with this machine's CA -- refusing to build the cache VM (configurationService is enabled).")
            $shown -join ' ' | Should -Match 'config-server\.err under the runtime dir' -Because 'the fix is shown, not only the refusal'
            $shown -join ' ' | Should -Match 'ypool-nas'
            $shown -join ' ' | Should -Not -Match 'ystash-nas|stash crawler' -Because 'extension discovery uses registration'
        }
    }
}

Describe 'Start-CachingProxyServiceVM.ps1 bounds the UTM waits by wall-clock' {
    It 'loops the register + start waits on a UtcNow deadline, not an $i iteration counter' {
        $ast = Get-Ast $script:startCp
        $utcWhiles = @(Get-WhileConditionText -Ast $ast | Where-Object { $_ -match 'UtcNow' })
        Assert-True ($utcWhiles.Count -ge 2) "the register + start waits both gate on [DateTime]::UtcNow; found $($utcWhiles.Count)"
        # Scoped to a timeout literal (-lt 30 / -lt 15) so this catches a reverted
        # iteration-counted TIME wait specifically, without false-failing a
        # legitimate fixed-count for loop (e.g. `for ($i -lt 3)`) or the retained
        # `$attempt -le 3` retry.
        $timeWaitFor = @(Get-ForConditionText -Ast $ast | Where-Object { $_ -match '-lt\s+(30|15)\b' })
        Assert-True ($timeWaitFor.Count -eq 0) "no UTM time wait is left as an iteration-counted for loop (a -lt 30/15 bound); found: $($timeWaitFor -join ' | ')"
    }
}

Describe 'Start-CachingProxyServiceVM.ps1 gates child scripts on a reset $LASTEXITCODE' {
    It 'resets $global:LASTEXITCODE to $null before the in-process child call and tests it null-safely' {
        # Get-Image runs in this process; New-VM.ps1 runs as a bounded child whose
        # exit code the shared builder run classifies (covered below).
        $ast = Get-Ast $script:startCp
        Assert-True ((Get-LastExitResetCount -Ast $ast) -ge 1) '& $GetImageScript is preceded by $global:LASTEXITCODE = $null'
        $nullSafe = @(Get-IfConditionText -Ast $ast | Where-Object { $_ -match '\$null -ne \$LASTEXITCODE' })
        Assert-True ($nullSafe.Count -ge 1) "the Get-Image gate uses a null-safe `$null -ne `$LASTEXITCODE test; found $($nullSafe.Count)"
    }
    It 'has no bare $LASTEXITCODE assignment (script-scope shadow of the engine global)' {
        $ast = Get-Ast $script:startCp
        Assert-True ((Get-LastExitShadowCount -Ast $ast) -eq 0) 'a bare $LASTEXITCODE assignment shadows the engine global; qualify with $global:'
    }
}

# --- REGION: Discovery cases
# See https://yuruna.link/42e220c4-0014
$discoveryRepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath))
$newVMScriptCases = @(
    @{ Platform = 'windows.hyper-v'; Path = (Join-Path $discoveryRepoRoot 'host/windows.hyper-v/guest.caching-proxy-service/New-VM.ps1') }
    @{ Platform = 'ubuntu.kvm';      Path = (Join-Path $discoveryRepoRoot 'host/ubuntu.kvm/guest.caching-proxy-service/New-VM.ps1') }
    @{ Platform = 'macos.utm';       Path = (Join-Path $discoveryRepoRoot 'host/macos.utm/guest.caching-proxy-service/New-VM.ps1') }
)
if ($newVMScriptCases.Count -ne 3) {
    throw "Expected the caching proxy New-VM.ps1 case list to cover 3 platforms, found $($newVMScriptCases.Count)."
}

Describe 'Every platform New-VM.ps1 accepts -MacAddress (cross-host param contract)' {
    It '<Platform> New-VM.ps1 declares -MacAddress and -VMName' -TestCases $newVMScriptCases {
        $names = Get-ScriptParameterName -Ast (Get-Ast $Path)
        Assert-True ($names -contains 'MacAddress') "$Path declares -MacAddress; found: $($names -join ', ')"
        Assert-True ($names -contains 'VMName') "$Path declares -VMName; found: $($names -join ', ')"
    }
    It '<Platform> New-VM.ps1 binds the Start''s child command line against its real param block' -TestCases $newVMScriptCases {
        # Extract the script's ACTUAL param block into a stub that echoes what
        # bound, then start it the way Start-CachingProxyServiceVM.ps1 starts the
        # builder: a child pwsh -File with each parameter as a separate argument
        # after its name, the squid size (which holds a space) included. This
        # exercises real parameter binding for every platform on any dev host --
        # no hypervisor needed -- and fails if a platform's param block drifts
        # away from the harness's call shape.
        $ast = Get-Ast $Path
        Assert-True ($null -ne $ast.ParamBlock) "$Path has a param() block"
        $stubPath = Join-Path $TestDrive ($Platform + '.New-VM.stub.ps1')
        Set-Content -LiteralPath $stubPath -Value ($ast.ParamBlock.Extent.Text + "`nWrite-Output `"BOUND:`$VMName|`$MacAddress|`$MemoryMb|`$SquidCacheMem`"")
        $out = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $stubPath -VMName 'stub-vm' -MacAddress '02:42:42:42:42:42' -MemoryMb '4096' -SquidCacheMem '2 GB'
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE -Because "the child for $Path binds without error"
        Assert-True (@($out) -contains 'BOUND:stub-vm|02:42:42:42:42:42|4096|2 GB') "stub for $Path bound every value; got: $out"
    }
}

Describe 'Start-CachingProxyServiceVM.ps1 forwards -MacAddress by name and fails fast when a child never runs' {
    It 'reports which cache VM is being built before starting the child' {
        $ast = Get-Ast $script:startCp
        $reset = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Reset-GuestHostKeyPin'
        }, $true)
        $build = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$cpBuild'
        }, $true)
        $start = $reset.Extent.EndOffset
        $stage = [scriptblock]::Create('param($VMName, $HostType, $NewVMScript, $newVMArgs, [switch]$AllowPseudoLocale)' +
            $ast.Extent.Text.Substring($start, $build.Extent.EndOffset - $start))
        function Invoke-YurunaServiceVMBuilderRun {
            Write-Information 'Builder launched' -InformationAction Continue
            @{ Ok = $true; Degraded = @() }
        }
        function Format-YurunaOperatorMessage {
            param($Key, $Arguments)
            "$Key|$($Arguments.vmName)|$($Arguments.hostType)"
        }

        $InformationPreference = 'SilentlyContinue'
        $records = @(& $stage -VMName 'fixture-cache' -HostType 'ubuntu.kvm' -NewVMScript 'fixture-builder.ps1' `
            -NewVmArgs ([Collections.Generic.List[string]]::new()) 6>&1)

        $records | Should -HaveCount 2
        $records[0] | Should -BeOfType ([Management.Automation.InformationRecord])
        $records[0].MessageData | Should -BeExactly 'runner.caching_proxy_vm_build_started|fixture-cache|ubuntu.kvm'
        $records[1].MessageData | Should -BeExactly 'Builder launched'
    }

    It 'coordinates the builder and enrollment diagnostics only for Syzygy' {
        $source = Get-Content -LiteralPath $script:startCp -Raw
        $begin = $source.IndexOf('$newVMArgs = ')
        $end = $source.IndexOf('# Both or neither', $begin)
        $argsBlock = [scriptblock]::Create('param([ref]$DashboardLine)' + "`n" +
            '$poolRepairArgs = @{}; $MacAddress = $null' + "`n" + $source.Substring($begin, $end - $begin) +
            "`n" + '[pscustomobject]@{Builder=$newVMArgs.ToArray(); Repair=$poolRepairArgs}')
        $syzygy = & $argsBlock -DashboardLine ([ref]'')
        $syzygy.Builder | Should -Contain '-PoolCARecovery'
        $syzygy.Repair.Syzygy | Should -BeTrue
        $direct = & $argsBlock
        $direct.Builder | Should -Not -Contain '-PoolCARecovery'
        $direct.Repair.ContainsKey('Syzygy') | Should -BeFalse
    }

    It 'runs New-VM.ps1 only as the bounded child, each parameter a separate argument after its name' {
        $ast = Get-Ast $script:startCp
        # Run in this process, the builder would hold the service lock for as long
        # as a wedged call lasted; the bounded child is the only way it runs.
        $inProcess = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.CommandElements[0].Extent.Text -eq '$NewVMScript'
        }, $true))
        Assert-True ($inProcess.Count -eq 0) "New-VM.ps1 is not invoked in this process; found $($inProcess.Count)"
        $runs = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -eq 'Invoke-YurunaServiceVMBuilderRun'
        }, $true))
        Assert-True ($runs.Count -eq 1) "one bounded builder run; found $($runs.Count)"
        Assert-True ($runs[0].Extent.Text -match '-BuilderPath \$NewVMScript\b') 'the run starts the resolved New-VM.ps1'
        Assert-True ($runs[0].Extent.Text -match '-BuilderArgument \$newVMArgs\.ToArray\(\)') 'the run passes the collected builder arguments'
        # On the child's command line a parameter binds by name only when its
        # value follows it as the next argument.
        $macPair = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.ArrayLiteralAst] -and
            $n.Elements.Count -eq 2 -and
            $n.Elements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $n.Elements[0].Value -eq '-MacAddress' -and $n.Elements[1].Extent.Text -eq '$MacAddress'
        }, $true))
        Assert-True ($macPair.Count -eq 1) "-MacAddress is followed by its value; found $($macPair.Count)"
    }
    It 'captures $? right after the in-process Get-Image call, and stops on a failed builder run with its exit code' {
        $ast = Get-Ast $script:startCp
        $hooks = @(Get-HookCapture -Ast $ast)
        $childHooks = @($hooks | Where-Object { $_.Previous -match '^&\s+\$GetImageScript\b' })
        Assert-True ($childHooks.Count -ge 1) "& `$GetImageScript is immediately followed by a `$? capture; found $($childHooks.Count) (any statement in between overwrites `$?)"
        $gated = @(Get-IfConditionText -Ast $ast | Where-Object { $_ -match '-not \$getImageInvokeOk\b' })
        Assert-True ($gated.Count -ge 1) "the Get-Image invocation-ok flag is tested with -not; found $($gated.Count)"
        $failed = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.IfStatementAst] -and
            $n.Clauses[0].Item1.Extent.Text -eq '-not $cpBuild.Ok'
        }, $true))
        Assert-True ($failed.Count -eq 1) 'a failed builder run is tested'
        Assert-True ($failed[0].Clauses[0].Item2.Extent.Text -match 'exit \$cpBuild\.ExitCode') 'it exits with the run''s exit code (124 for a build stopped at its bound)'
    }
}

Describe 'ConvertTo-YurunaMacAddress normalizes and validates (Yuruna.Common)' {
    # In BeforeAll, not the Describe body: the body is executed during discovery,
    # where importing a module is a side effect performed long before -- and
    # independently of -- the It blocks that need the commands.
    BeforeAll {
        Import-Module (Join-Path $script:repoRoot 'automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    }

    It 'normalizes dash, bare-hex, and colon notations to canonical colon form' {
        Assert-True ((ConvertTo-YurunaMacAddress '02-11-22-33-44-55') -eq '02:11:22:33:44:55') 'dash notation'
        Assert-True ((ConvertTo-YurunaMacAddress 'aabbccddeeff' -WarningAction SilentlyContinue) -eq 'AA:BB:CC:DD:EE:FF') 'bare hex, uppercased'
        Assert-True ((ConvertTo-YurunaMacAddress '02:11:22:33:44:55') -eq '02:11:22:33:44:55') 'colon passthrough'
    }
    It 'rejects multicast, all-zero, mixed-separator, and wrong-length values' {
        foreach ($bad in @('01:00:5E:00:00:01', '000000000000', '02:11-22:33:44:55', '0211223344', 'zz:11:22:33:44:55')) {
            $out = ConvertTo-YurunaMacAddress $bad -WarningAction SilentlyContinue
            Assert-True ($null -eq $out) "'$bad' is rejected with `$null; got '$out'"
        }
    }
    It 'accepts a globally-unique OUI but warns about hardware collision risk' {
        $out = ConvertTo-YurunaMacAddress '08:00:27:AA:BB:CC' -WarningAction SilentlyContinue -WarningVariable macWarn
        Assert-True ($out -eq '08:00:27:AA:BB:CC') 'value still accepted'
        Assert-True (@($macWarn).Count -ge 1) 'a locally-administered-bit warning is emitted'
    }
}

Describe 'the cache VM RAM and squid cache_mem are chosen as one pair' {
    BeforeAll {
        Import-Module (Join-Path $script:repoRoot 'automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    }

    # The pairing is the whole point of the function: swap is masked in the
    # guest, so a cache_mem raised without the RAM under it is an unrecoverable
    # OOM rather than a slowdown. Pinning both numbers of both pairings is what
    # makes one of them impossible to move alone.
    It 'defaults to the pairing sized for a host that also runs test guests' {
        $p = Get-CachingProxyMemoryProfile
        Assert-Equal 8192  $p.VmMemoryMb    -Because 'a host running its own guests cannot spare a beacon-sized cache'
        Assert-Equal '3 GB' $p.SquidCacheMem
    }
    It 'gives a lab beacon the larger pairing' {
        $p = Get-CachingProxyMemoryProfile -Lab
        Assert-Equal 12288 $p.VmMemoryMb
        Assert-Equal '7 GB' $p.SquidCacheMem
    }
    # squid's resident set runs about a gigabyte above cache_mem, and what is
    # left over has to carry zot (2 GB) and the rest of the stack (~2 GB). That
    # headroom -- not a percentage of the VM -- is what both pairings hold
    # constant, so it is the arithmetic a third pairing has to satisfy.
    It 'leaves the same 4 GB above squid in both pairings' {
        foreach ($pair in @((Get-CachingProxyMemoryProfile), (Get-CachingProxyMemoryProfile -Lab))) {
            $cacheMemGb = [int]($pair.SquidCacheMem -replace '\D', '')
            $headroomGb = ($pair.VmMemoryMb / 1024) - ($cacheMemGb + 1)
            Assert-Equal 4 $headroomGb `
                -Because "cache_mem $cacheMemGb GB in $($pair.VmMemoryMb / 1024) GB leaves $headroomGb GB for zot and the rest of the stack, not 4"
        }
    }
    # The switch names the exception, so the size a host gets is the safe one
    # unless something says otherwise. A run that has to opt IN to the smaller
    # pairing gives a beacon-sized cache to every host whose operator did not
    # know to ask.
    It 'names the exception, so the default needs no argument' {
        $declared = Get-ScriptParameterName -Ast (Get-Ast $script:startCp)
        Assert-True ($declared -contains 'Lab') 'the launcher takes -Lab'
        Assert-True ($declared -notcontains 'Standalone') 'and no longer asks the ordinary host to opt in'
    }
}


Describe 'Syzygy reviews complete settings before asking for credentials' {
    BeforeAll {
        $modules = Join-Path $script:repoRoot 'test/modules'
        Import-Module (Join-Path $script:repoRoot 'automation/Yuruna.Common.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $modules 'Test.Config.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $modules 'Test.CachingProxyService.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $modules 'Test.LabStorageSetup.psm1') -Force -DisableNameChecking
        $script:reviewVault = Join-Path $TestDrive 'vault.yml'
    }
    It 'uses the expected settings path for <Case>' -ForEach @(
        @{ Case = 'keeping settings'; Configured = $true; CanPrompt = $true; ContinueSettings = $true; PatConfigured = $true; Preview = $false; Kept = $true; Prompts = 1; Reconfigure = $false; TokenPrompts = 0 }
        @{ Case = 'explicit redefinition'; Configured = $true; CanPrompt = $true; ContinueSettings = $false; PatConfigured = $true; Preview = $false; Kept = $false; Prompts = 1; Reconfigure = $true; TokenPrompts = 1 }
        @{ Case = 'an unattended restart'; Configured = $true; CanPrompt = $false; ContinueSettings = $false; PatConfigured = $false; Preview = $false; Kept = $true; Prompts = 0; Reconfigure = $false; TokenPrompts = 0 }
        @{ Case = 'initial setup'; Configured = $false; CanPrompt = $true; ContinueSettings = $false; PatConfigured = $false; Preview = $false; Kept = $false; Prompts = 0; Reconfigure = $false; TokenPrompts = 1 }
        @{ Case = 'a preview'; Configured = $true; CanPrompt = $true; ContinueSettings = $false; PatConfigured = $true; Preview = $true; Kept = $false; Prompts = 0; Reconfigure = $false; TokenPrompts = 0 }
    ) {
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Get-LabStorageGap { if (-not $Configured) { 'missing settings' } }
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent {
            @{ networkStorage = @{
                labFolder = 'syzygy/ubuntu'
                poolStorageNetworkPath = '//fixture/work/pool'
                poolStorageSmbAccount = 'custom-pool-account'
                stashStorageNetworkPath = '//fixture/work/stash'
                stashStorageSmbAccount = 'custom-stash-account'
            } }
        }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $CanPrompt }
        Mock -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice { $ContinueSettings }
        Mock -ModuleName Test.LabStorageSetup Get-CachingProxyGitMirrorTokenStatus { @{ Configured = $PatConfigured; Path = $script:reviewVault } }
        Mock -ModuleName Test.LabStorageSetup Initialize-CachingProxyGitMirrorToken { $false }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabStorage { $true }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabImagesStorage { }

        $messages = @(Initialize-SyzygyConfiguration -RepoRoot $script:repoRoot -HostType 'host.ubuntu.kvm' -WhatIf:$Preview -Confirm:$false 6>&1)
        $messages[-1] | Should -Be $Kept
        $information = @($messages | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object MessageData)
        if ($Configured -and -not $Preview) {
            $information | Should -Contain 'LabFolder: syzygy/ubuntu'
            $information | Should -Contain 'Pool share: //fixture/work/pool'
            $information | Should -Contain 'Pool share account: custom-pool-account'
            $information | Should -Contain 'Stash share: //fixture/work/stash'
            $information | Should -Contain 'Stash share account: custom-stash-account'
            $expectedPat = if ($PatConfigured) { "GitHub PAT: configured at $script:reviewVault" } else { 'GitHub PAT: not configured' }
            $information | Should -Contain $expectedPat
        } else { $information | Should -HaveCount 0 }
        Should -Invoke -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice -Times $Prompts -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabStorage -Times 1 -Exactly -ParameterFilter { [bool]$Redefine -eq $Reconfigure }
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabImagesStorage -Times $(if ($Preview) { 0 } else { 1 }) -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-CachingProxyGitMirrorToken -Times $TokenPrompts -Exactly
    }
}

Describe 'Syzygy uses proxy recovery defaults and reports its failures' {
    BeforeAll {
        function New-SyzygyFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Creates only disposable test fixtures under TestDrive.')]
            [CmdletBinding()]
            [OutputType([string])]
            param([string]$HostType = 'host.ubuntu.kvm', [bool]$Administrator = $true, [switch]$PublishDashboard)
            $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $root = Join-Path $repo 'test'
            $automation = Join-Path $repo 'automation'
            $null = New-Item -ItemType Directory -Path (Join-Path $root 'lab'), (Join-Path $root 'service'), (Join-Path $root 'modules'), (Join-Path $root 'pool'), $automation
            $roleResult = if ($Administrator) { '$true' } else { '$false' }
            Set-Content -LiteralPath (Join-Path $automation 'Yuruna.Common.psm1') -Value "function Test-IsAdministrator { $roleResult }"
            Copy-Item (Join-Path $script:repoRoot 'test/lab/Start-Syzygy.ps1') (Join-Path $root 'lab/Start-Syzygy.ps1')
            Copy-Item (Join-Path $script:repoRoot 'test/lab/Stop-Syzygy.ps1') (Join-Path $root 'lab/Stop-Syzygy.ps1')
            Set-Content -LiteralPath (Join-Path $root 'modules/Test.Syzygy.psm1') -Value @'
function Get-SyzygyServiceVMName {
    param([string]$RepoRoot, [string]$HostType)
    @{
        'caching-proxy' = 'yuruna-caching-proxy-42'
        'stash' = 'yuruna-stash-42'
        'pool-control' = 'yuruna-pool-control-42'
        'download-agent' = 'yuruna-download-agent-42'
    }
}
function Get-SyzygyName {
    param([string]$RepoRoot, [string]$HostType)
    'syzygy-ubuntu-42'
}
function Test-YurunaCanPrompt {
    Test-Path -LiteralPath (Join-Path $PSScriptRoot '../can-prompt')
}
function Initialize-SudoCache {
    param([string[]]$Reasons, [switch]$ShowWhenAuthorized)
    $row = @{ Name = 'Initialize-SudoCache'; Reasons = @($Reasons); ShowWhenAuthorized = [bool]$ShowWhenAuthorized }
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
    -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../sudo-refused'))
}
function Get-SyzygyStorageBinding {
    param([string]$RepoRoot, [switch]$Images)
    $role = if ($Images) { 'images-storage' } else { 'storage' }
    $configured = Join-Path $RepoRoot "test/$role-configured"
    if (Test-Path -LiteralPath $configured) {
        $record = Join-Path $RepoRoot "test/$role-applied"
        [pscustomobject]@{
            Fingerprint = [IO.File]::ReadAllText($configured)
            Images = $Images.IsPresent
            Rebuild = -not (Test-Path -LiteralPath $record) -or ([IO.File]::ReadAllText($record) -ne [IO.File]::ReadAllText($configured))
        }
    }
}
function Save-SyzygyStorageBinding {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$RepoRoot, [pscustomobject]$Binding)
    $role = if ($Binding.Images) { 'images-storage' } else { 'storage' }
    [IO.File]::WriteAllText((Join-Path $RepoRoot "test/$role-applied"), $Binding.Fingerprint)
}
function Get-SyzygyServiceVMStopTarget {
    param([string]$RepoRoot)
    foreach ($role in 'DownloadAgent', 'PoolControl', 'Stash', 'CachingProxy') {
        $key = ($role -creplace '(?<=\w)([A-Z])', '-$1').ToLowerInvariant()
        $oldDeployment = Test-Path -LiteralPath (Join-Path $PSScriptRoot '../previous-address')
        [pscustomobject]@{
            Key = $key
            StopScript = "Stop-${role}ServiceVM.ps1"
            VMName = if ($oldDeployment) { "yuruna-$key-159" } else { '' }
        }
    }
}
function Get-SyzygyActiveServiceVM {
    param([string]$RepoRoot, [string]$HostType)
    if (Test-Path -LiteralPath (Join-Path $RepoRoot 'test/live-stash')) {
        [pscustomobject]@{ Key = 'stash'; StopScript = 'Stop-StashServiceVM.ps1'; VMName = 'yuruna-stash-42' }
    }
}
function Invoke-SyzygyServiceVMStop {
    param([string]$RepoRoot, [object[]]$Target, [hashtable]$StopParameters)
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../vm-stop-failed')) { throw 'fixture VM stop failed' }
    foreach ($deployment in $Target) {
        $parameters = @{} + $StopParameters
        if ($deployment.VMName) { $parameters.VMName = $deployment.VMName }
        & (Join-Path $RepoRoot 'test/service' $deployment.StopScript) @parameters
    }
}
function Confirm-SyzygyGitHubToken {
    param([string]$RepoRoot)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = 'Confirm-SyzygyGitHubToken' } | ConvertTo-Json -Compress) + "`n")
    $false
}
function Stop-SyzygyLocalService {
    param([string]$RepoRoot, [hashtable]$StopParameters)
    $row = @{ Name = 'Stop-SyzygyLocalService'; Preview = [bool]$StopParameters['WhatIf']; ConfirmBound = $StopParameters.ContainsKey('Confirm') }
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
}
'@
            # Stand-ins for the storage checks, which record that they ran and
            # refuse when the fixture names missing storage or shares.
            Set-Content -LiteralPath (Join-Path $root 'modules/Test.HostDetection.psm1') -Value @(
                "function Get-HostType { '$HostType' }",
                'function Invoke-LibvirtGroupReExecIfNeeded {}'
            )
            $storage = @'
function Initialize-SyzygyConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$RepoRoot, [string]$HostType, [string]$LabFolder, [ref]$ImagesReady)
    $row = @{Name='Initialize-SyzygyConfiguration';Preview=[bool]$WhatIfPreference;ConfirmBound=$PSBoundParameters.ContainsKey('Confirm');LabFolder=$LabFolder}
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../storage-missing')) { throw 'fixture-storage-missing' }
    if ($ImagesReady) { $ImagesReady.Value = -not (Test-Path -LiteralPath (Join-Path $RepoRoot 'test/images-missing')) }
    $true
}
function Confirm-LabServiceStorage {
    [CmdletBinding()]
    param([string]$RepoRoot, [string]$HostType, [switch]$SkipCredentialPrompt)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{Name='Confirm-LabServiceStorage';HostType=$HostType;SkipCredentialPrompt=[bool]$SkipCredentialPrompt} | ConvertTo-Json -Compress) + "`n")
    -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../shares-missing'))
}
'@
            Set-Content -LiteralPath (Join-Path $root 'modules/Test.LabStorageSetup.psm1') -Value $storage
            # The Syzygy pool step: pool storage with a local path, and a pool
            # that already exists. Test.Syzygy.Tests.ps1 covers that step.
            Set-Content -LiteralPath (Join-Path $automation 'Yuruna.Configuration.psm1') -Value @'
function Get-YurunaConfigPath { param([string]$ID, [string]$RepoRoot) Join-Path $RepoRoot 'test/test.config.yml' }
function Get-YurunaConfigContent { param([string]$ID, [string]$RepoRoot, [string]$Path, [switch]$NoCache) @{} }
'@
            Set-Content -LiteralPath (Join-Path $root 'modules/Test.PoolStorage.psm1') -Value @'
function Get-YurunaPoolStorageConfig {
    [CmdletBinding()]
    param($Config)
    [pscustomobject]@{ LocalPath = (Join-Path $PSScriptRoot '../pool-storage') }
}
function Connect-YurunaPoolStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config)
    $true
}
'@
            Set-Content -LiteralPath (Join-Path $root 'pool/New-Pool.ps1') -Value 'param([string]$PoolID, [switch]$IfMissing, [string]$ConfigurationGitUrl)'
            $status = @'
[CmdletBinding()]
param()
[IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{Name='Start-SyzygyService.ps1'} | ConvertTo-Json -Compress) + "`n")
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../status-failed')) { exit 7 }
'@
            Set-Content -LiteralPath (Join-Path $root 'service/Start-SyzygyService.ps1') -Value $status
            # The caching proxy's address, and the enrollment of its Git mirror key
            # that follows the proxy start.
            Set-Content -LiteralPath (Join-Path $root 'modules/Test.CachingProxyService.psm1') -Value @'
function Get-CachingProxyServiceStateIP { '192.0.2.170' }
function Set-CachingProxyGitMirrorEnrollment {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$ConfigPath, [string]$ProxyIP)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = 'Set-CachingProxyGitMirrorEnrollment'; ProxyIp = $ProxyIP } | ConvertTo-Json -Compress) + "`n")
    $true
}
'@
            # The discovery a joining host runs: it records what the start waited
            # for, and fails when the fixture names a lab hosts cannot discover.
            Set-Content -LiteralPath (Join-Path $root 'modules/Test.SyzygyDiscovery.psm1') -Value @'
function Wait-YurunaSyzygyLabDiscoverable {
    [CmdletBinding()]
    param([string]$Address, [string[]]$RequiredService)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = 'Wait-YurunaSyzygyLabDiscoverable'; Address = $Address; RequiredService = @($RequiredService) } | ConvertTo-Json -Compress) + "`n")
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../lab-undiscoverable')) { throw 'Joining hosts cannot discover this lab after 300 s: fixture-discovery-reason' }
    @{ ProxyBaseUrl = 'http://192.0.2.170' }
}
'@
            $child = @'
[CmdletBinding(SupportsShouldProcess)]
param([string]$VMName, [string]$MacAddress, [switch]$AllowPseudoLocale, [switch]$RepairPoolCATrust = $true, [ref]$DashboardLine, [switch]$SkipGitMirrorTokenPrompt, [switch]$ForceRebuild)
$row = @{Name=[IO.Path]::GetFileName($PSCommandPath);VMName=$VMName;Mac=$MacAddress;MacBound=$PSBoundParameters.ContainsKey('MacAddress');Pseudo=[bool]$AllowPseudoLocale;Repair=[bool]$RepairPoolCATrust;RepairBound=$PSBoundParameters.ContainsKey('RepairPoolCATrust');Preview=[bool]$PSBoundParameters['WhatIf'];ConfirmBound=$PSBoundParameters.ContainsKey('Confirm');SkipGitMirrorTokenPrompt=[bool]$SkipGitMirrorTokenPrompt;ForceRebuild=[bool]$ForceRebuild}
[IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
if ($row.Name -eq 'Start-CachingProxyServiceVM.ps1' -and -not $WhatIfPreference -and
    (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../publish-dashboard'))) {
    $line = 'Lab dashboard (LAN-direct cache VM): http://192.0.2.170/'
    if ($null -ne $DashboardLine) { $DashboardLine.Value = $line }
    else { Write-Output $line }
}
'@
            foreach ($name in 'CachingProxy', 'Stash', 'PoolControl', 'DownloadAgent') {
                Set-Content -LiteralPath (Join-Path $root "service/Start-${name}ServiceVM.ps1") -Value $child
                Set-Content -LiteralPath (Join-Path $root "service/Stop-${name}ServiceVM.ps1") -Value $child
            }
            if ($PublishDashboard) { [IO.File]::WriteAllText((Join-Path $root 'publish-dashboard'), '') }
            return $root
        }
    }
    It 'passes LabFolder only to storage setup' {
        $root = New-SyzygyFixture
        & (Join-Path $root 'lab/Start-Syzygy.ps1') -LabFolder 'syzygy/custom' -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        $rows[0].LabFolder | Should -BeExactly 'syzygy/custom'
        @($rows | Where-Object Name -like 'Start-*ServiceVM.ps1').Count | Should -Be 4
    }
    It 'requests sudo before settings review on <HostType> and continues if authorization is refused' -Skip:$IsWindows -ForEach @(
        @{ HostType = 'host.ubuntu.kvm'; Refused = $false }
        @{ HostType = 'host.ubuntu.kvm'; Refused = $true }
        @{ HostType = 'host.macos.utm'; Refused = $false }
    ) {
        $root = New-SyzygyFixture -HostType $HostType
        Set-Content -LiteralPath (Join-Path $root 'can-prompt') -Value ''
        if ($Refused) { Set-Content -LiteralPath (Join-Path $root 'sudo-refused') -Value '' }
        & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        $rows[0].Name | Should -BeExactly 'Initialize-SudoCache'
        $rows[0].ShowWhenAuthorized | Should -BeTrue
        $rows[0].Reasons | Should -Contain 'mount lab storage and start the Syzygy service VMs'
        $rows[1].Name | Should -BeExactly 'Initialize-SyzygyConfiguration'
        @($rows | Where-Object Name -like 'Start-*ServiceVM.ps1').Count | Should -Be 4
    }
    It 'does not request sudo for a preview or when no operator can answer' -Skip:$IsWindows -ForEach @(
        @{ Preview = $true; Promptable = $true }
        @{ Preview = $false; Promptable = $false }
    ) {
        $root = New-SyzygyFixture
        if ($Promptable) { Set-Content -LiteralPath (Join-Path $root 'can-prompt') -Value '' }
        & (Join-Path $root 'lab/Start-Syzygy.ps1') -WhatIf:$Preview -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        $rows[0].Name | Should -BeExactly 'Initialize-SyzygyConfiguration'
        @($rows | Where-Object Name -eq 'Initialize-SudoCache').Count | Should -Be 0
    }
    It 'forces every guest to use the new storage until a successful start records it' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'storage-configured') -NoNewline -Value 'new-folder'
        Set-Content -LiteralPath (Join-Path $root 'storage-applied') -NoNewline -Value 'old-folder'
        Set-Content -LiteralPath (Join-Path $root 'shares-missing') -Value ''
        $start = Join-Path $root 'lab/Start-Syzygy.ps1'
        { & $start -Confirm:$false } | Should -Throw '*could not verify all service NAS mounts*'
        Get-Content -LiteralPath (Join-Path $root 'storage-applied') | Should -BeExactly 'old-folder'
        Remove-Item -LiteralPath (Join-Path $root 'shares-missing')
        & $start -Confirm:$false
        Get-Content -LiteralPath (Join-Path $root 'storage-applied') | Should -BeExactly 'new-folder'
        & $start -Confirm:$false
        $starts = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -like 'Start-*ServiceVM.ps1')
        @($starts | Where-Object ForceRebuild).Count | Should -Be 8
        @($starts | Where-Object { -not $_.ForceRebuild }).Count | Should -Be 4
    }

    It 'rebuilds only the download agent when its images binding changes' {
        $root = New-SyzygyFixture
        [IO.File]::WriteAllText((Join-Path $root 'images-storage-configured'), 'new-images')
        [IO.File]::WriteAllText((Join-Path $root 'images-storage-applied'), 'old-images')
        $start = Join-Path $root 'lab/Start-Syzygy.ps1'
        & $start -Confirm:$false
        Get-Content -LiteralPath (Join-Path $root 'images-storage-applied') | Should -BeExactly 'new-images'
        & $start -Confirm:$false
        $starts = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -like 'Start-*ServiceVM.ps1')
        @($starts | Where-Object ForceRebuild).Name | Should -Be @('Start-DownloadAgentServiceVM.ps1')
    }

    It 'starts the other lab services when image storage is unready' {
        $root = New-SyzygyFixture
        [IO.File]::WriteAllText((Join-Path $root 'images-missing'), '')
        $warnings = @(& (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false 3>&1)
        ($warnings -join "`n") | Should -Match 'Image storage is unready'
        $starts = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -like 'Start-*ServiceVM.ps1')
        $starts.Name | Should -Be @('Start-CachingProxyServiceVM.ps1', 'Start-StashServiceVM.ps1', 'Start-PoolControlServiceVM.ps1')
    }
    It 'uses recovery defaults with preview=<Preview> and confirmation=<Confirmation>' -ForEach @(
        @{Preview=$false;Confirmation=$false}
        @{Preview=$false;Confirmation=$true}
        @{Preview=$true;Confirmation=$false}
        @{Preview=$true;Confirmation=$true}
    ) {
        $root = New-SyzygyFixture
        & (Join-Path $root 'lab/Start-Syzygy.ps1') -WhatIf:$Preview -Confirm:$Confirmation
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        # A preview checks no token, starts no listener, enrolls no key and builds
        # no VM with a share to check.
        $syzygyStart = if ($Preview) { '' } else { ',Confirm-SyzygyGitHubToken,Start-SyzygyService.ps1' }
        $enroll = if ($Preview) { '' } else { ',Set-CachingProxyGitMirrorEnrollment' }
        $check = if ($Preview) { '' } else { ',Confirm-LabServiceStorage' }
        @($rows.Name) -join ',' | Should -BeExactly "Initialize-SyzygyConfiguration$syzygyStart,Start-CachingProxyServiceVM.ps1$enroll,Start-StashServiceVM.ps1,Start-PoolControlServiceVM.ps1,Start-DownloadAgentServiceVM.ps1$check"
        $rows[0].Preview | Should -Be $Preview
        $rows[0].ConfirmBound | Should -BeTrue
        if (-not $Preview) {
            ($rows | Where-Object Name -eq 'Set-CachingProxyGitMirrorEnrollment').ProxyIp | Should -BeExactly '192.0.2.170'
            $rows[-1].SkipCredentialPrompt | Should -BeTrue
        }
        $services = @($rows | Where-Object Name -Like 'Start-*ServiceVM.ps1')
        $services.VMName -join ',' | Should -BeExactly 'yuruna-caching-proxy-42,yuruna-stash-42,yuruna-pool-control-42,yuruna-download-agent-42'
        $services[0].Mac | Should -BeExactly '42:42:42:42:42:42'
        $services[0].Repair | Should -BeTrue
        $services[0].RepairBound | Should -BeFalse
        $services[0].SkipGitMirrorTokenPrompt | Should -BeTrue
        foreach ($row in $services) {
            $row.Pseudo | Should -BeTrue
            $row.Preview | Should -Be $Preview
            $row.ConfirmBound | Should -BeTrue
        }
        foreach ($row in $services[1..3]) { $row.RepairBound | Should -BeFalse }
    }
    It 'retires a deployment for the previous address before launching the current names' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'previous-address') -Value ''
        & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false
        $services = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -Like '*ServiceVM.ps1')
        $services.VMName -join ',' | Should -BeExactly 'yuruna-download-agent-159,yuruna-pool-control-159,yuruna-stash-159,yuruna-caching-proxy-159,yuruna-caching-proxy-42,yuruna-stash-42,yuruna-pool-control-42,yuruna-download-agent-42'
    }
    It 'does not start the new deployment if the previous VM is still running' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'previous-address') -Value ''
        Add-Content -LiteralPath (Join-Path $root 'service/Stop-DownloadAgentServiceVM.ps1') -Value 'exit 7'
        { & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false } | Should -Throw '*Could not retire*yuruna-download-agent-159*'
        $services = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -Like '*ServiceVM.ps1')
        $services.VMName | Should -BeExactly 'yuruna-download-agent-159'
    }
    It 'previews stopping the deployed names in reverse order after the host address changes' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'previous-address') -Value ''
        & (Join-Path $root 'lab/Stop-Syzygy.ps1') -WhatIf -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        @($rows | Where-Object Name -Like 'Stop-*ServiceVM.ps1').VMName -join ',' | Should -BeExactly 'yuruna-download-agent-159,yuruna-pool-control-159,yuruna-stash-159,yuruna-caching-proxy-159'
        $rows[-1].Name | Should -BeExactly 'Stop-SyzygyLocalService'
        foreach ($row in $rows) { $row.Preview | Should -BeTrue }
    }
    It 'prefers live Syzygy names and retains the recorded fallback for the other roles' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'previous-address') -Value ''
        Set-Content -LiteralPath (Join-Path $root 'live-stash') -Value ''
        & (Join-Path $root 'lab/Stop-Syzygy.ps1') -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        @($rows | Where-Object Name -Like 'Stop-*ServiceVM.ps1').VMName -join ',' | Should -BeExactly 'yuruna-download-agent-159,yuruna-pool-control-159,yuruna-stash-42,yuruna-caching-proxy-159'
        foreach ($row in $rows) { $row.ConfirmBound | Should -BeTrue }
    }
    It 'stops the host config and host services after every service VM' {
        $root = New-SyzygyFixture
        & (Join-Path $root 'lab/Stop-Syzygy.ps1') -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        @($rows.Name) -join ',' | Should -BeExactly 'Stop-DownloadAgentServiceVM.ps1,Stop-PoolControlServiceVM.ps1,Stop-StashServiceVM.ps1,Stop-CachingProxyServiceVM.ps1,Stop-SyzygyLocalService'
        $rows[-1].Preview | Should -BeFalse
        $rows[-1].ConfirmBound | Should -BeTrue
    }
    It 'keeps the host services running when a service VM does not stop' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'vm-stop-failed') -Value ''
        { & (Join-Path $root 'lab/Stop-Syzygy.ps1') -Confirm:$false } | Should -Throw '*fixture VM stop failed*'
        Test-Path -LiteralPath (Join-Path $root 'calls.jsonl') | Should -BeFalse
    }
    It 'requires Windows elevation before storage or service startup with preview=<Preview>' -ForEach @(
        @{ Preview = $false }
        @{ Preview = $true }
    ) {
        $root = New-SyzygyFixture -HostType 'host.windows.hyper-v' -Administrator:$false
        $actualWindows = $IsWindows
        try {
            Set-Variable -Name IsWindows -Value $true -Scope Local -Force
            { & (Join-Path $root 'lab/Start-Syzygy.ps1') -WhatIf:$Preview -Confirm:$false } | Should -Throw '*Run as Administrator*'
        } finally {
            Set-Variable -Name IsWindows -Value $actualWindows -Scope Local -Force
        }
        Test-Path -LiteralPath (Join-Path $root 'calls.jsonl') | Should -BeFalse
    }
    It 'defaults the cache MAC to <ExpectedMac> on <HostType>' -ForEach @(
        @{ HostType = 'host.ubuntu.kvm'; ExpectedMac = '42:42:42:42:42:42' }
        @{ HostType = 'host.windows.hyper-v'; ExpectedMac = '42:42:42:42:42:43' }
        @{ HostType = 'host.macos.utm'; ExpectedMac = '42:42:42:42:42:44' }
    ) {
        $windows = $HostType -eq 'host.windows.hyper-v'
        $root = New-SyzygyFixture -HostType $HostType -Administrator:$windows
        $actualWindows = $IsWindows
        try {
            Set-Variable -Name IsWindows -Value $windows -Scope Local -Force
            & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false
        } finally {
            Set-Variable -Name IsWindows -Value $actualWindows -Scope Local -Force
        }
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        @($rows | Where-Object MacBound).Name | Should -Be @('Start-CachingProxyServiceVM.ps1')
        ($rows | Where-Object MacBound).Mac | Should -BeExactly $ExpectedMac
    }
    It 'passes an explicit MAC only to the caching proxy' {
        $root = New-SyzygyFixture -HostType 'host.macos.utm'
        & (Join-Path $root 'lab/Start-Syzygy.ps1') -MacAddress '02-11-22-33-44-55' -Confirm:$false
        $rows = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json)
        @($rows | Where-Object MacBound).Name | Should -Be @('Start-CachingProxyServiceVM.ps1')
        ($rows | Where-Object MacBound).Mac | Should -BeExactly '02-11-22-33-44-55'
    }
    It 'starts no service when the lab storage check refuses' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'storage-missing') -Value ''
        { & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false } | Should -Throw '*fixture-storage-missing*'
        @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json).Name -join ',' | Should -BeExactly 'Initialize-SyzygyConfiguration'
    }
    It 'starts no VM if the Syzygy service fails' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'status-failed') -Value ''
        { & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false } | Should -Throw '*Syzygy service failed*'
        @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json).Name -join ',' | Should -BeExactly 'Initialize-SyzygyConfiguration,Confirm-SyzygyGitHubToken,Start-SyzygyService.ps1'
    }
    It 'fails after every service start when a service VM has not mounted its share' {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'shares-missing') -Value ''
        { & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false } | Should -Throw '*could not verify all service NAS mounts*'
        @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json).Name -join ',' |
            Should -BeExactly 'Initialize-SyzygyConfiguration,Confirm-SyzygyGitHubToken,Start-SyzygyService.ps1,Start-CachingProxyServiceVM.ps1,Set-CachingProxyGitMirrorEnrollment,Start-StashServiceVM.ps1,Start-PoolControlServiceVM.ps1,Start-DownloadAgentServiceVM.ps1,Confirm-LabServiceStorage'
    }
    It 'prints the dashboard last in <Color> after <Outcome>' -ForEach @(
        @{ Outcome = 'a clean startup'; Color = 'Green'; ServiceDiagnostic = ''; VisibleDiagnostic = ''; Fatal = $false }
        @{ Outcome = 'a warning'; Color = 'Yellow'; ServiceDiagnostic = "Write-Warning 'fixture-start-warning'"; VisibleDiagnostic = 'fixture-start-warning'; Fatal = $false }
        @{ Outcome = 'a nonterminating error'; Color = 'Yellow'; ServiceDiagnostic = "Write-Error 'fixture-start-error' -ErrorAction Continue"; VisibleDiagnostic = 'fixture-start-error'; Fatal = $false }
        @{ Outcome = 'a failed service exit'; Color = 'Yellow'; ServiceDiagnostic = 'exit 7'; VisibleDiagnostic = ''; Fatal = $false }
        @{ Outcome = 'a fatal share check failure'; Color = 'Yellow'; ServiceDiagnostic = ''; VisibleDiagnostic = 'could not verify all service NAS mounts'; Fatal = $true }
    ) {
        $root = New-SyzygyFixture -PublishDashboard
        if ($ServiceDiagnostic) { Add-Content -LiteralPath (Join-Path $root 'service/Start-StashServiceVM.ps1') -Value $ServiceDiagnostic }
        Add-Content -LiteralPath (Join-Path $root 'service/Start-DownloadAgentServiceVM.ps1') -Value "Write-Output 'fixture-final-startup-message'"
        if ($Fatal) { Set-Content -LiteralPath (Join-Path $root 'shares-missing') -Value '' }

        $records = @(& (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false *>&1)
        $exitCode = $LASTEXITCODE
        if ($Fatal) { $exitCode | Should -Not -Be 0 }
        @($records | Where-Object { "$_" -like '*Lab dashboard*' }) | Should -HaveCount 1
        $records[-1] | Should -BeOfType ([Management.Automation.InformationRecord])
        $records[-1].Tags | Should -Contain 'PSHOST'
        $records[-1].MessageData.Message | Should -BeExactly 'Lab dashboard (LAN-direct cache VM): http://192.0.2.170/'
        [string]$records[-1].MessageData.ForegroundColor | Should -BeExactly $Color
        $records[-2] | Should -BeOfType ([Management.Automation.InformationRecord])
        $records[-2].Tags | Should -Contain 'PSHOST'
        $records[-2].MessageData.Message | Should -BeExactly ''
        $priorOutput = $records[0..($records.Count - 3)] -join "`n"
        $priorOutput | Should -Match 'fixture-final-startup-message'
        if ($VisibleDiagnostic) { $priorOutput | Should -Match ([regex]::Escape($VisibleDiagnostic)) }
        $wait = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -eq 'Wait-YurunaSyzygyLabDiscoverable')
        $wait | Should -HaveCount 1 -Because 'the address is shown only after a joining host could discover the lab'
        $wait[0].Address | Should -BeExactly 'Lab dashboard (LAN-direct cache VM): http://192.0.2.170/'
        $priorOutput | Should -Match 'Waiting until joining hosts can discover the lab\.'
    }
    It 'waits for every service that started, <Case>' -ForEach @(
        @{ Case = 'all of them'; Failed = ''; Required = 'stash-service,download-agent-service' }
        @{ Case = 'without a stash that failed'; Failed = 'Stash'; Required = 'download-agent-service' }
        @{ Case = 'without a download agent that failed'; Failed = 'DownloadAgent'; Required = 'stash-service' }
    ) {
        $root = New-SyzygyFixture -PublishDashboard
        if ($Failed) { Add-Content -LiteralPath (Join-Path $root "service/Start-${Failed}ServiceVM.ps1") -Value 'exit 7' }
        $records = @(& (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false *>&1)
        $wait = @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -eq 'Wait-YurunaSyzygyLabDiscoverable')
        $wait | Should -HaveCount 1
        @($wait[0].RequiredService) -join ',' | Should -BeExactly $Required
        $records[-1].MessageData.Message | Should -BeExactly 'Lab dashboard (LAN-direct cache VM): http://192.0.2.170/'
    }
    It 'withholds the dashboard address and fails when joining hosts cannot discover the lab' {
        $root = New-SyzygyFixture -PublishDashboard
        Set-Content -LiteralPath (Join-Path $root 'lab-undiscoverable') -Value ''
        $records = @(& (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false *>&1)
        $LASTEXITCODE | Should -Be 1
        @($records | Where-Object { "$_" -like '*Lab dashboard (LAN-direct*' }) | Should -HaveCount 0
        ($records -join "`n") | Should -Match ([regex]::Escape('The lab dashboard address is not shown because joining hosts cannot discover the lab: Joining hosts cannot discover this lab after 300 s: fixture-discovery-reason'))
    }
    It 'withholds the dashboard address without waiting when the pool-control service did not start' {
        $root = New-SyzygyFixture -PublishDashboard
        Add-Content -LiteralPath (Join-Path $root 'service/Start-PoolControlServiceVM.ps1') -Value 'exit 7'
        $records = @(& (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false *>&1)
        $LASTEXITCODE | Should -Be 1
        @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json | Where-Object Name -eq 'Wait-YurunaSyzygyLabDiscoverable') | Should -HaveCount 0
        @($records | Where-Object { "$_" -like '*Lab dashboard (LAN-direct*' }) | Should -HaveCount 0
        ($records -join "`n") | Should -Match 'the pool-control service did not start, and joining hosts find the lab through it'
    }
    It 'gives -Verbose to the service starts and their builders for its own run only, <Outcome>' -ForEach @(
        @{ Outcome = 'after a start that completes'; Marker = ''; Level = 'Information'; Seen = 'Verbose' }
        @{ Outcome = 'after a start that fails'; Marker = 'shares-missing'; Level = 'Information'; Seen = 'Verbose' }
        @{ Outcome = 'keeping a Debug level it inherited'; Marker = ''; Level = 'Debug'; Seen = 'Debug' }
    ) {
        $root = New-SyzygyFixture
        if ($Marker) { Set-Content -LiteralPath (Join-Path $root $Marker) -Value '' }
        # A module function reads the global preference, and a builder child
        # reads YURUNA_LOG_LEVEL; this start records both as the run left them.
        # It then applies the level to the session's other preferences, as a
        # real start's Use-LogLevelFromEnv does.
        Set-Content -LiteralPath (Join-Path $root 'service/Start-StashServiceVM.ps1') -Value ("[IO.File]::WriteAllText((Join-Path `$PSScriptRoot '../seen.txt'), `"`$env:YURUNA_LOG_LEVEL|`$global:VerbosePreference`")`n" +
            "`$global:WarningPreference = 'Continue'; `$global:InformationPreference = 'Continue'; `$global:DebugPreference = 'SilentlyContinue'; `$global:ProgressPreference = 'SilentlyContinue'; `$global:YurunaSavedProgressPreference = 'Continue'")
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_LEVEL'
        $savedPreference = @{ Verbose = $global:VerbosePreference; Warning = $global:WarningPreference; Information = $global:InformationPreference; Debug = $global:DebugPreference; Progress = $global:ProgressPreference }
        $savedProgress = Get-Variable -Scope Global -Name YurunaSavedProgressPreference -ErrorAction SilentlyContinue
        try {
            $env:YURUNA_LOG_LEVEL = $Level
            $global:VerbosePreference = 'SilentlyContinue'
            $global:WarningPreference = 'SilentlyContinue'
            $global:InformationPreference = 'SilentlyContinue'
            $global:DebugPreference = 'Continue'
            $global:ProgressPreference = 'Continue'
            Remove-Variable -Scope Global -Name YurunaSavedProgressPreference -ErrorAction SilentlyContinue
            try { & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false -Verbose 4>$null 5>$null } catch { Write-Verbose "the fixture run failed as arranged: $_" }
            Get-Content -LiteralPath (Join-Path $root 'seen.txt') -Raw | Should -BeExactly "$Seen|Continue"
            $env:YURUNA_LOG_LEVEL | Should -BeExactly $Level
            "$global:VerbosePreference|$global:WarningPreference|$global:DebugPreference|$global:ProgressPreference" | Should -BeExactly 'SilentlyContinue|SilentlyContinue|Continue|Continue'
            $global:InformationPreference | Should -Be 'SilentlyContinue'
            Get-Variable -Scope Global -Name YurunaSavedProgressPreference -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        } finally {
            $global:VerbosePreference = $savedPreference.Verbose
            $global:WarningPreference = $savedPreference.Warning
            $global:InformationPreference = $savedPreference.Information
            $global:DebugPreference = $savedPreference.Debug
            $global:ProgressPreference = $savedPreference.Progress
            if ($savedProgress) { Set-Variable -Scope Global -Name YurunaSavedProgressPreference -Value $savedProgress.Value }
            else { Remove-Variable -Scope Global -Name YurunaSavedProgressPreference -ErrorAction SilentlyContinue }
            Restore-YurunaTestEnvironment -Saved $savedEnvironment
        }
    }
    It 'stops before other service starts when proxy recovery <Failure>' -ForEach @(
        @{ Failure = 'throws'; Body = "throw 'fixture-recovery-failed'"; Message = '*yuruna-caching-proxy-42*fixture-recovery-failed*' }
        @{ Failure = 'exits unsuccessfully'; Body = 'exit 7'; Message = '*yuruna-caching-proxy-42*other service starts were not attempted*' }
    ) {
        $root = New-SyzygyFixture
        Set-Content -LiteralPath (Join-Path $root 'service/Start-CachingProxyServiceVM.ps1') -Value $Body
        { & (Join-Path $root 'lab/Start-Syzygy.ps1') -Confirm:$false } | Should -Throw $Message
        @(Get-Content -LiteralPath (Join-Path $root 'calls.jsonl') | ConvertFrom-Json).Name -join ',' | Should -BeExactly 'Initialize-SyzygyConfiguration,Confirm-SyzygyGitHubToken,Start-SyzygyService.ps1'
    }
}

Describe 'Update-Syzygy takes the start authorization before it waits' {
    BeforeAll {
        function Publish-FixtureCommit {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Changes only disposable test fixtures under TestDrive.')]
            [CmdletBinding()]
            [OutputType([string])]
            param([Parameter(Mandatory)][string]$Root)
            $peer = Join-Path $Root 'peer'
            Set-Content -LiteralPath (Join-Path $peer 'change.txt') -Value ([guid]::NewGuid().ToString('N'))
            $null = Invoke-YurunaTestGit -Path $peer -Argument 'add', 'change.txt'
            $null = Invoke-YurunaTestGit -Path $peer -Argument 'commit', '--quiet', '-m', 'change'
            $null = Invoke-YurunaTestGit -Path $peer -Argument 'push', '--quiet', 'origin', 'main'
            return [string](Invoke-YurunaTestGit -Path $peer -Argument 'rev-parse', 'HEAD')
        }
        function New-UpdateSyzygyFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Creates only disposable test fixtures under TestDrive.')]
            [CmdletBinding()]
            [OutputType([string])]
            param([string]$SudoGranted = '$true', [int]$StartExitCode = 0)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $origin = Join-Path $root 'origin.git'
            $peer = Join-Path $root 'peer'
            $work = Join-Path $root 'work'
            $null = New-Item -ItemType Directory -Path $origin
            $null = Invoke-YurunaTestGit -Path $origin -Argument 'init', '--quiet', '--bare', '--initial-branch=main'
            $null = New-YurunaTestGitRepository -Path $peer -Remote $origin
            $null = Publish-FixtureCommit -Root $root
            $null = Invoke-YurunaTestGit -Path $root -Argument 'clone', '--quiet', $origin, $work
            Set-YurunaTestGitIdentity -Path $work
            $null = New-Item -ItemType Directory -Path (Join-Path $work 'test/lab'), (Join-Path $work 'test/modules')
            Copy-Item (Join-Path $script:repoRoot 'test/lab/Update-Syzygy.ps1') (Join-Path $work 'test/lab/Update-Syzygy.ps1')
            # Stands in for the prelude and the module set it loads, so each
            # question the script asks is recorded instead of put to a person.
            $prelude = @'
function Add-FixtureCall { param([string]$Name) [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../../../calls.jsonl'), (@{Name=$Name} | ConvertTo-Json -Compress) + "`n") }
function Initialize-YurunaEntryPoint { param([string]$ScriptRoot, [switch]$InsideSubfolder) $testRoot = Split-Path -Parent $ScriptRoot; @{RepoRoot=(Split-Path -Parent $testRoot);ModulesDir=(Join-Path $testRoot 'modules')} }
function Initialize-YurunaEntryPointModuleSet { param([string]$For, [string]$ModulesDir) }
function Get-HostType { 'fixture' }
function Assert-Elevation { param([string]$HostType) Add-FixtureCall 'elevation'; $true }
function Initialize-SudoCache { param([string[]]$Reasons, [switch]$ShowWhenAuthorized) if ($ShowWhenAuthorized) { Add-FixtureCall 'sudo' }; SUDO_GRANTED }
'@
            Set-Content -LiteralPath (Join-Path $work 'test/modules/Test.Prelude.psm1') -Value $prelude.Replace('SUDO_GRANTED', $SudoGranted)
            Set-Content -LiteralPath (Join-Path $work 'test/modules/Test.LabStorageSetup.psm1') -Value @'
function Initialize-SyzygyConfiguration { [CmdletBinding(SupportsShouldProcess)] param([string]$RepoRoot, [string]$HostType) Add-FixtureCall 'settings'; $true }
'@
            $start = @'
$row = @{Name='start';NonInteractive=$env:YURUNA_NONINTERACTIVE;Head=[string](& git -C (Join-Path $PSScriptRoot '../..') rev-parse HEAD)}
[IO.File]::AppendAllText((Join-Path $PSScriptRoot '../../../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
exit START_EXIT_CODE
'@
            Set-Content -LiteralPath (Join-Path $work 'test/lab/Start-Syzygy.ps1') -Value $start.Replace('START_EXIT_CODE', "$StartExitCode")
            return $root
        }
        function Get-FixtureCall {
            [CmdletBinding()]
            [OutputType([object[]])]
            param([Parameter(Mandatory)][string]$Root)
            $path = Join-Path $Root 'calls.jsonl'
            if (-not (Test-Path -LiteralPath $path)) { return @() }
            return @(Get-Content -LiteralPath $path | ConvertFrom-Json)
        }
    }
    BeforeEach {
        $script:savedUpdateEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_NONINTERACTIVE', 'GIT_TERMINAL_PROMPT'
        Remove-Item -LiteralPath Env:YURUNA_NONINTERACTIVE, Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:savedUpdateEnvironment
    }
    It 'asks every question first, then starts the pulled commit unattended' {
        $root = New-UpdateSyzygyFixture
        $published = Publish-FixtureCommit -Root $root
        & (Join-Path $root 'work/test/lab/Update-Syzygy.ps1') -IntervalSeconds 1 6>$null
        $LASTEXITCODE | Should -Be 0
        $rows = @(Get-FixtureCall -Root $root)
        @($rows.Name) -join ',' | Should -BeExactly 'elevation,sudo,settings,start'
        $rows[3].NonInteractive | Should -BeExactly '1'
        $rows[3].Head | Should -BeExactly $published
        Test-Path -LiteralPath Env:YURUNA_NONINTERACTIVE | Should -BeFalse
        Test-Path -LiteralPath Env:GIT_TERMINAL_PROMPT | Should -BeFalse
    }
    It 'keeps waiting until the upstream branch gains a commit' {
        $root = New-UpdateSyzygyFixture
        $before = [string](Invoke-YurunaTestGit -Path (Join-Path $root 'work') -Argument 'rev-parse', 'HEAD')
        $peer = Join-Path $root 'peer'
        $job = Start-ThreadJob -ScriptBlock {
            Start-Sleep -Seconds 3
            Set-Content -LiteralPath (Join-Path $using:peer 'late.txt') -Value 'late'
            & git -C $using:peer add late.txt
            & git -C $using:peer commit --quiet -m late
            & git -C $using:peer push --quiet origin main
        }
        try {
            & (Join-Path $root 'work/test/lab/Update-Syzygy.ps1') -IntervalSeconds 1 6>$null
        } finally {
            $job | Wait-Job | Remove-Job
        }
        $starts = @(Get-FixtureCall -Root $root | Where-Object Name -eq 'start')
        $starts.Count | Should -Be 1
        $starts[0].Head | Should -Not -BeExactly $before
        $starts[0].Head | Should -BeExactly ([string](Invoke-YurunaTestGit -Path $peer -Argument 'rev-parse', 'HEAD'))
    }
    It 'reports the exit code of the service start' {
        $root = New-UpdateSyzygyFixture -StartExitCode 7
        $null = Publish-FixtureCommit -Root $root
        & (Join-Path $root 'work/test/lab/Update-Syzygy.ps1') -IntervalSeconds 1 6>$null
        $LASTEXITCODE | Should -Be 7
    }
    It 'stops before watching when sudo authorization is refused' {
        $root = New-UpdateSyzygyFixture -SudoGranted '$false'
        $null = Publish-FixtureCommit -Root $root
        { & (Join-Path $root 'work/test/lab/Update-Syzygy.ps1') -IntervalSeconds 1 6>$null } | Should -Throw '*sudo authorization was not granted*'
        @(Get-FixtureCall -Root $root).Name -join ',' | Should -BeExactly 'elevation,sudo'
    }
    It 'starts nothing when the upstream cannot be fetched' {
        $root = New-UpdateSyzygyFixture
        Remove-Item -LiteralPath (Join-Path $root 'origin.git') -Recurse -Force
        { & (Join-Path $root 'work/test/lab/Update-Syzygy.ps1') -IntervalSeconds 1 6>$null 2>$null } | Should -Throw '*Failed to fetch*'
        @(Get-FixtureCall -Root $root | Where-Object Name -eq 'start').Count | Should -Be 0
    }
}
