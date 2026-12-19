<#PSScriptInfo
.VERSION 2026.12.18
.GUID 422c5625-91a1-43b2-91dd-a1303b05e3a4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test portowner hostservice pester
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
    Pester coverage for Test.PortOwner.psm1's status-port preflight: the
    HttpListener bind-probe (Test-PortListenerFree) and the classifier
    (Resolve-PortOrphan) that decides Free / Recovered / Conflict.
.DESCRIPTION
    Throw-based assertions for Pester 5+.
    The "held port" cases bind a real HttpListener in-process so the detection
    is exercised without spawning another user's server; -WhatIf keeps the
    orphan-reclaim path from stopping the (self-owned) holder during the test.
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.PortOwner.psm1') -Force -DisableNameChecking

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
# Banners render through the message catalog; the cases compare with the
# same rendering, so they hold in any operator language.
Import-Module (Join-Path (Get-YurunaTestRepoRoot -SuiteDirectory $here) 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking

}

# --- REGION: Port reservation fixture
# See https://yuruna.link/42e220c4-0014
# Capability and skip state must exist during discovery; retain the port at script scope.
$script:FreePort = 54219

# See https://yuruna.link/42e220c4-0014
# Skip only when localhost binds but the required wildcard reservation is denied.
function Test-CanBindPrefix {
    [CmdletBinding()] [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Prefix)
    $listener = [System.Net.HttpListener]::new()
    try {
        $listener.Prefixes.Add($Prefix)
        $listener.Start()
        $listener.Stop()
        return $true
    } catch {
        return $false
    } finally {
        $listener.Close()
    }
}

$PortIsActuallyFree  = Test-CanBindPrefix -Prefix "http://localhost:$FreePort/"
$CanReserveWildcard  = $PortIsActuallyFree -and (Test-CanBindPrefix -Prefix "http://*:$FreePort/")
$PrivilegeBlocked    = $PortIsActuallyFree -and -not $CanReserveWildcard
if ($PrivilegeBlocked) {
    Write-Warning "Test.PortOwner: port $FreePort is free, but this shell may not reserve http://*:$FreePort/ (needs elevation, or 'netsh http add urlacl'). The tests that need the reservation are SKIPPED, not passed -- run the suite elevated to exercise them. The PrivilegeRequired path IS exercised here, since this is exactly the state it describes."
}

Describe 'Test-PortListenerFree' {
    It 'reports a known-unused high port as bindable' -Skip:(-not $CanReserveWildcard) {
        Assert-True (Test-PortListenerFree -Port $FreePort) "port $FreePort should be free"
    }

    It 'reports a port we are actively holding as NOT bindable' -Skip:(-not $CanReserveWildcard) {
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://*:$FreePort/")
        $listener.Start()
        try {
            Assert-True (-not (Test-PortListenerFree -Port $FreePort)) "held port $FreePort should be unbindable"
        } finally {
            $listener.Stop(); $listener.Close()
        }
    }
}

Describe 'Resolve-PortOrphan' {
    It 'classifies a free port as Free' -Skip:(-not $CanReserveWildcard) {
        $r = Resolve-PortOrphan -Port $FreePort -Confirm:$false
        Assert-Equal -Expected 'Free' -Actual $r.Status -Because 'free port -> Free'
        Assert-Equal -Expected '' -Actual $r.Message -Because 'free port has no banner'
    }

    It 'classifies a still-held port as Conflict with an actionable banner' -Skip:(-not $CanReserveWildcard) {
        # Hold the port ourselves and pass -WhatIf so the orphan-reclaim path
        # never actually stops the (self-owned) holder. The port stays held
        # across the probe, so the classifier must return Conflict rather than
        # silently letting a blind cycle proceed.
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://*:$FreePort/")
        $listener.Start()
        try {
            $r = Resolve-PortOrphan -Port $FreePort -WhatIf
            Assert-Equal -Expected 'Conflict' -Actual $r.Status -Because 'held port -> Conflict'
            Assert-True ([bool]$r.Message) 'conflict carries an operator banner'
            Assert-True ([bool]($r.Message -match 'Refusing')) 'banner states the refusal'
            Assert-True ([bool]($r.Message -match [string]$FreePort)) 'banner names the port'
        } finally {
            $listener.Stop(); $listener.Close()
        }
    }
}

# A failed wildcard bind has two causes that call for opposite responses from the
# operator: something is holding the port, or this process may not reserve the URL
# at all. Conflating them tells someone whose port is empty to go and stop a
# holder that does not exist. These pin the two apart.
Describe 'Test-PortPrivilegeBlocked' {
    It 'reports a free port that this shell may not reserve' -Skip:(-not $PrivilegeBlocked) {
        Assert-True (Test-PortPrivilegeBlocked -Port $FreePort) `
            'the port is empty and the wildcard was refused for privilege -- that is the whole point of this classification'
    }

    It 'stays quiet when the wildcard reservation actually succeeds' -Skip:(-not $CanReserveWildcard) {
        Assert-True (-not (Test-PortPrivilegeBlocked -Port $FreePort)) `
            'nothing to explain when the bind works'
    }

    # Runs whatever the privilege level: elevated, the wildcard binds and the
    # answer is $false immediately; unelevated, the wildcard is denied but the
    # localhost bind then fails against our own listener, which proves the port is
    # NOT empty -- so the privilege story must not be told either way. This is the
    # assertion that stops the new status from swallowing a real conflict.
    It 'never claims privilege for a port that is genuinely occupied' {
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://localhost:$FreePort/")
        $listener.Start()
        try {
            Assert-True (-not (Test-PortPrivilegeBlocked -Port $FreePort)) `
                'something holds the port, so this is a conflict -- not a privilege problem'
        } finally {
            $listener.Stop(); $listener.Close()
        }
    }
}

Describe 'Resolve-PortOrphan: PrivilegeRequired' {
    It 'classifies a free-but-unreservable port apart from a conflict, and names the real remedy' -Skip:(-not $PrivilegeBlocked) {
        $r = Resolve-PortOrphan -Port $FreePort -Confirm:$false

        Assert-Equal -Expected 'PrivilegeRequired' -Actual $r.Status `
            -Because 'the port is empty; calling this a Conflict sends the operator hunting a holder that does not exist'
        Assert-Equal -Expected 0 -Actual @($r.Pids).Count -Because 'nothing holds the port, so there is no PID to report'

        # The banner has to say the two things the operator needs and must not say
        # the thing that is false.
        Assert-True ([bool]($r.Message -match 'Refusing'))              'it still refuses -- the server binds the same prefix'
        Assert-True ([bool]($r.Message -match 'privilege problem'))     'it names the real cause'
        Assert-True ([bool]($r.Message -match 'netsh http add urlacl')) 'it gives the one-time remedy'
        Assert-True ([bool]($r.Message -match [string]$FreePort))       'it names the port'
        Assert-True (-not ($r.Message -match 'owned by another user'))  'it must NOT invent a holder'
    }
}

Describe 'Resolve-PortOrphan names a program that holds the port with a socket of its own' {
    # netsh lists only HTTP.sys request queues, so a program listening with an
    # ordinary socket (a development server, a container port forward) holds
    # the port without a PID there, at any privilege. The TCP table that names
    # it is read through one module seam, which these cases mock like the bind
    # probes so every platform runs them, except the last, which reads the
    # real table where one exists. Nothing is stopped.
    BeforeAll {
        $script:SocketPort = 54231
        $script:HiddenOwnerText = (Format-YurunaOperatorMessage -Key 'remediation.operator_17b1fce158581db3').Trim()
        $script:NoWindowsTakeoverText = Format-YurunaOperatorMessage -Key 'remediation.operator_fa9d85ead9be0ad7'
        $script:NotOursText = (Format-YurunaOperatorMessage -Key 'remediation.operator_88121b1e52c84006').Trim()
        $script:SelfName = (Get-Process -ID $PID).ProcessName
        $script:NoVisiblePidLine = Format-YurunaOperatorMessage -Key 'remediation.operator_e12111b50564c2b8' -Arguments @{ port = "$($script:SocketPort)" }
    }
    BeforeEach {
        Mock -ModuleName Test.PortOwner Test-PortListenerFree { $false }
        Mock -ModuleName Test.PortOwner Get-PortListenerPid { @() }
        Mock -ModuleName Test.PortOwner Test-PortPrivilegeBlocked { $false }
        Mock -ModuleName Test.PortOwner Get-PortHolderServiceInfo { @{ IsYuruna = $false; Hostname = ''; Host = ''; HostID = '' } }
        Mock -ModuleName Test.PortOwner Get-ProcessOwnerName { '' }
        Mock -ModuleName Test.PortOwner Invoke-PortTakeover { @{ Attempted = [bool]$Enabled; Freed = $false; Stopped = @(); Detail = 'fixture takeover detail' } }
        Mock -ModuleName Test.PortOwner Stop-Process { }
    }

    It 'names the program, offers it to no takeover and stops nothing, with -Elevate:<Elevate>' -ForEach @(
        @{ Elevate = $false }
        @{ Elevate = $true }
    ) {
        # PID 4, the System process, owns every HTTP.sys socket.
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { 4, $PID }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Elevate:$Elevate -Confirm:$false
        $holder = Format-YurunaOperatorMessage -Key 'remediation.port_holder' -Arguments @{ port = $script:SocketPort; pid = $PID; process = $script:SelfName }
        Assert-Equal 'Conflict' $r.Status 'a held port refuses the start'
        Assert-Equal 0 @($r.Pids).Count 'a program this harness did not start is never handed to a takeover'
        Assert-Equal 1 @($r.Message -split "`r?`n" | Where-Object { $_ -ceq $holder }).Count "the banner names the program once: $($r.Message)"
        Assert-False ($r.Message.Contains($script:HiddenOwnerText)) "the holder is visible, so no hidden owner is invented: $($r.Message)"
        Assert-False ($r.Message.Contains($script:NoWindowsTakeoverText)) "elevation cannot free a port another program holds: $($r.Message)"
        Assert-False ($r.Message -match '\bPID 4\b') "the System process names no program: $($r.Message)"
        Should -Invoke -CommandName Get-PortSocketOwnerPid -ModuleName Test.PortOwner -Times 1 -Exactly -Scope It -ParameterFilter { $Port -eq $script:SocketPort }
        Should -Invoke -CommandName Invoke-PortTakeover -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Stop-Process -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It
    }

    It 'names every program that listens on the port, each once' {
        Mock -ModuleName Test.PortOwner Get-Process { [pscustomobject]@{ Id = $ID[0]; ProcessName = "fixture-$($ID[0])" } }
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { 4242, 4, 4343 }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Confirm:$false
        foreach ($holderPid in 4242, 4343) {
            $expected = Format-YurunaOperatorMessage -Key 'remediation.port_holder' -Arguments @{ port = $script:SocketPort; pid = $holderPid; process = "fixture-$holderPid" }
            Assert-Equal 1 @($r.Message -split "`r?`n" | Where-Object { $_ -ceq $expected }).Count "the banner names PID $($holderPid): $($r.Message)"
        }
        Should -Invoke -CommandName Get-Process -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It -ParameterFilter { $ID -contains 4 }
    }

    It 'names the account that runs the program when it is known' {
        Mock -ModuleName Test.PortOwner Get-ProcessOwnerName { 'FIXTURE\operator' }
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { $PID }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Elevate -Confirm:$false
        $holder = Format-YurunaOperatorMessage -Key 'remediation.port_holder_owned' -Arguments @{ port = $script:SocketPort; pid = $PID; process = $script:SelfName; owner = 'FIXTURE\operator' }
        Assert-True ($r.Message.Contains($holder)) "the banner names the account: $($r.Message)"
        Assert-True ($r.Message.Contains($script:NotOursText)) "the banner says why it is left running: $($r.Message)"
        Assert-StringEqual '' $r.Owner 'the account is named in the banner only, so no caller acts on it'
    }

    It 'says a Yuruna host service answers there when one does' {
        Mock -ModuleName Test.PortOwner Get-PortHolderServiceInfo { @{ IsYuruna = $true; Hostname = 'fixture-host'; Host = ''; HostID = '' } }
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { $PID }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Confirm:$false
        $holder = Format-YurunaOperatorMessage -Key 'remediation.port_holder' -Arguments @{ port = $script:SocketPort; pid = $PID; process = $script:SelfName }
        $clause = Format-YurunaOperatorMessage -Key 'remediation.operator_5c64242438df86ec' -Arguments @{ port = "$($script:SocketPort)"; suffix = " (hostname 'fixture-host')" }
        Assert-StringEqual $holder ($r.Message -split "`r?`n")[0] 'the holder leads the banner'
        Assert-True ($r.Message.Contains("  $clause")) "the banner names the service: $($r.Message)"
        Assert-False ($r.Message.Contains($script:NotOursText)) "the named service replaces the generic line: $($r.Message)"
    }

    It 'keeps the HTTP.sys banner when <Case>' -ForEach @(
        @{ Case = 'the only socket owner is the System process'; Owners = @(4) }
        @{ Case = 'the program exited before it could be named'; Owners = @(424242) }
        @{ Case = 'no TCP table names an owner'; Owners = @() }
    ) {
        # A program that exited is no longer in the process table.
        Mock -ModuleName Test.PortOwner Get-Process { }
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { $Owners }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Elevate -Confirm:$false
        Assert-Equal 'Conflict' $r.Status
        Assert-StringEqual $script:NoVisiblePidLine ($r.Message -split "`r?`n")[0] 'no program to name, so the banner it had'
        Assert-True ($r.Message.Contains('fixture takeover detail')) "the takeover outcome is reported: $($r.Message)"
        Should -Invoke -CommandName Invoke-PortTakeover -ModuleName Test.PortOwner -Times 1 -Exactly -Scope It -ParameterFilter { $null -eq $KnownPid -or @($KnownPid).Count -eq 0 }
    }

    It 'carries the netsh diagnostic into the banner when no PID is tied to the port' {
        # Not named $diagnostic: variable names ignore case, so the mock's own
        # -Diagnostic parameter would stand in for it. A listing that does not
        # name the port, as for a url-group HTTP.sys hides from this user,
        # still leaves the hidden owner to the takeover.
        $unregistered = InModuleScope Test.PortOwner -Parameters @{ Port = $script:SocketPort } { param($Port) (ConvertFrom-HttpServiceState -Listing @() -Port $Port).Diagnostic }
        Mock -ModuleName Test.PortOwner Get-PortListenerPid { $Diagnostic.Value = $unregistered; @() }
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { 4 }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Elevate -Confirm:$false
        $line = Format-YurunaOperatorMessage -Key 'remediation.port_diagnostic' -Arguments @{ detail = $unregistered }
        Assert-True ($r.Message.Contains($line)) "the banner says why no PID was named: $($r.Message)"
        Assert-Equal 0 @($r.Pids).Count
        Should -Invoke -CommandName Invoke-PortTakeover -ModuleName Test.PortOwner -Times 1 -Exactly -Scope It -ParameterFilter { $null -eq $KnownPid -or @($KnownPid).Count -eq 0 }
    }

    It 'names a netsh queue label it cannot read as the cause, tries no takeover and stops nothing, when <Case>' -ForEach @(
        @{ Case = 'no Yuruna host service answers'; IsYuruna = $false }
        @{ Case = 'a Yuruna host service answers'; IsYuruna = $true }
    ) {
        # An elevated administrator on Windows in another display language:
        # netsh names the port under a translated queue label, so no PID is
        # tied to it at any privilege. Not named $diagnostic or
        # $queueLabelUnreadable: the mock's own parameters would stand in.
        $unreadQueue = Format-YurunaOperatorMessage -Key 'runner.port_netsh_queue_unrecognized' -Arguments @{ command = 'netsh http show servicestate'; port = "$($script:SocketPort)" }
        Mock -ModuleName Test.PortOwner Get-PortListenerPid { $Diagnostic.Value = $unreadQueue; if ($QueueLabelUnreadable) { $QueueLabelUnreadable.Value = $true }; @() }
        Mock -ModuleName Test.PortOwner Get-PortSocketOwnerPid { 4 }
        Mock -ModuleName Test.PortOwner Get-PortHolderServiceInfo { @{ IsYuruna = $IsYuruna; Hostname = 'fixture-host'; Host = ''; HostID = '' } }
        # What the Windows takeover answers when it can stop nothing.
        Mock -ModuleName Test.PortOwner Invoke-PortTakeover { @{ Attempted = [bool]$Enabled; Freed = $false; Stopped = @(); Detail = $script:NoWindowsTakeoverText } }
        $r = Resolve-PortOrphan -Port $script:SocketPort -Elevate -Confirm:$false
        $cause = '  ' + (Format-YurunaOperatorMessage -Key 'runner.port_netsh_label_unreadable' -Arguments @{ command = 'netsh http show servicestate' })
        Assert-Equal 'Conflict' $r.Status 'a held port refuses the start'
        Assert-Equal 0 @($r.Pids).Count
        Assert-Equal 1 @($r.Message -split "`r?`n" | Where-Object { $_ -ceq $cause }).Count "the banner names the unreadable label once: $($r.Message)"
        Assert-True ($r.Message.Contains((Format-YurunaOperatorMessage -Key 'remediation.port_diagnostic' -Arguments @{ detail = $unreadQueue }))) "the netsh diagnostic follows: $($r.Message)"
        Assert-False ($r.Message.Contains($script:HiddenOwnerText)) "no other user is blamed: $($r.Message)"
        Assert-False ($r.Message.Contains($script:NoWindowsTakeoverText)) "an administrator is not told to elevate: $($r.Message)"
        if ($IsYuruna) {
            $clause = Format-YurunaOperatorMessage -Key 'remediation.operator_5c64242438df86ec' -Arguments @{ port = "$($script:SocketPort)"; suffix = " (hostname 'fixture-host')" }
            Assert-True ($r.Message.Contains("  $clause")) "the banner still names the service that answers: $($r.Message)"
        }
        Should -Invoke -CommandName Invoke-PortTakeover -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Stop-Process -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It
    }

    It 'names this process as the holder of a real socket on the port wherever the TCP table exists, and stops nothing' {
        # The bind probes and the request-queue read keep their stand-ins; the
        # TCP table, the process lookup and the banner are real. A loopback
        # listener raises no Windows Defender Firewall prompt.
        $tableExists = [bool](Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)
        $listener = New-YurunaTestTcpListener
        try {
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            $r = Resolve-PortOrphan -Port $port -Elevate -Confirm:$false
            $first = ($r.Message -split "`r?`n")[0]
            Assert-Equal 'Conflict' $r.Status "a held port refuses the start: $($r.Message)"
            Assert-Equal 0 @($r.Pids).Count 'the holder is never handed to a takeover'
            if ($tableExists) {
                $holder = Format-YurunaOperatorMessage -Key 'remediation.port_holder' -Arguments @{ port = $port; pid = $PID; process = $script:SelfName }
                Assert-StringEqual $holder $first "the banner names the program that holds the socket: $($r.Message)"
                Should -Invoke -CommandName Invoke-PortTakeover -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It
            } else {
                # macOS and Linux name socket holders through lsof, which is
                # stood in here, so the banner stays the one for a hidden owner.
                $hidden = Format-YurunaOperatorMessage -Key 'remediation.operator_e12111b50564c2b8' -Arguments @{ port = "$port" }
                Assert-StringEqual $hidden $first "no TCP table, so no program is named here: $($r.Message)"
                Should -Invoke -CommandName Invoke-PortTakeover -ModuleName Test.PortOwner -Times 1 -Exactly -Scope It
            }
            Should -Invoke -CommandName Stop-Process -ModuleName Test.PortOwner -Times 0 -Exactly -Scope It
        } finally { $listener.Stop() }
    }
}

Describe 'Resolve-PortOrphan documents the holders it refuses without a takeover' {
    # Both refusals are pinned as behavior above, -Elevate included. The help
    # a caller reads must not promise them an elevated attempt.
    It 'names them in the help of -Elevate, of a Conflict and of the takeover' {
        $file = Join-Path $here 'Test.PortOwner.psm1'
        $orphan = (Get-YurunaTestFunctionAst -Path $file -FunctionName 'Resolve-PortOrphan').GetHelpContent()
        foreach ($help in @($orphan.Parameters['ELEVATE'], ($orphan.Outputs -join ' '))) {
            $text = $help -replace '\s+', ' '
            Assert-Match 'TCP table' $text "a program named from the TCP table is reported without a takeover: $text"
            Assert-Match 'label this module cannot read' $text "a listing whose queue label cannot be read is reported without a takeover: $text"
        }
        $takeover = (Get-YurunaTestFunctionAst -Path $file -FunctionName 'Invoke-PortTakeover').GetHelpContent().Description -replace '\s+', ' '
        Assert-Match 'TCP table' $takeover "a program named only by the TCP table is never handed to the takeover: $takeover"
    }
}

Describe 'Get-PortSocketOwnerPid reads the TCP table where one exists' {
    It 'names this process as the owner of a socket it listens on, wherever the TCP table cmdlet exists' {
        # The cmdlet exists only on Windows; elsewhere the seam answers nothing
        # and lsof is the source. A loopback listener raises no firewall prompt.
        $tableExists = [bool](Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)
        $listener = New-YurunaTestTcpListener
        try {
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            $owners = InModuleScope Test.PortOwner -Parameters @{ Port = $port } { param($Port) @(Get-PortSocketOwnerPid -Port $Port) }
            $expected = if ($tableExists) { "$PID" } else { '' }
            Assert-StringEqual $expected (@($owners) -join ',') "the owners of :$port"
        } finally { $listener.Stop() }
    }
    It 'answers nothing for a port no socket listens on' {
        $owners = InModuleScope Test.PortOwner -Parameters @{ Port = (Get-YurunaTestFreePort) } { param($Port) @(Get-PortSocketOwnerPid -Port $Port) }
        Assert-Equal 0 @($owners).Count
    }
}

Describe 'ConvertFrom-HttpServiceState ties process IDs to a port only through a queue it can read' {
    BeforeAll {
        # 'netsh http show servicestate' as Windows prints it: the server
        # session view lists each URL group under its queue line, then every
        # request queue lists its processes and its URLs. -Label is that queue
        # line, which netsh prints in the display language of Windows.
        function Get-ServiceStateListing {
            param([string]$Label = 'Request queue name', [hashtable[]]$Queue)
            $lines = [Collections.Generic.List[string]]::new()
            foreach ($text in @('Snapshot of HTTP service state (Server Session View): ', '----------------------------------------------------- ', '',
                    'Server session ID: FF00000B10000085', '    Version: 2.0', '    URL groups:')) { $lines.Add($text) }
            $group = 0
            foreach ($q in $Queue) {
                $group++
                $lines.Add("    URL group ID: FE00000B2000000$group")
                $lines.Add('        State: Active')
                $lines.Add("        ${Label}: Request queue is unnamed.")
                $lines.Add('            Registered URLs:')
                foreach ($url in $q.Urls) { $lines.Add("                $url") }
            }
            $lines.Add('')
            $lines.Add('Request queues:')
            foreach ($q in $Queue) {
                $lines.Add("    ${Label}: Request queue is unnamed.")
                $lines.Add('        Number of active processes attached: 1')
                $lines.Add('        Processes:')
                foreach ($id in $q.Pids) { $lines.Add("            ID: $id, image: C:\fixture\p$id.exe") }
                $lines.Add('        Registered URLs:')
                foreach ($url in $q.Urls) { $lines.Add("            $url") }
            }
            return , $lines.ToArray()
        }
        function ConvertFrom-Listing {
            param([string[]]$Listing, [int]$Port)
            InModuleScope Test.PortOwner -Parameters @{ Listing = $Listing; Port = $Port } { param($Listing, $Port) ConvertFrom-HttpServiceState -Listing $Listing -Port $Port }
        }
        $script:ThreeQueues = @(
            @{ Pids = @(1111); Urls = @('HTTP://*:8080/') }
            @{ Pids = @(2222); Urls = @('HTTP://+:5985/WSMAN/') }
            @{ Pids = @(3333, 4444); Urls = @('HTTP://+:9999/X/') }
        )
        $script:Translated = 'Name der Anforderungswarteschlange'
    }

    It 'gives port <Port> the process IDs of the queue that registers it' -ForEach @(
        @{ Port = 8080; Expected = '1111' }
        @{ Port = 5985; Expected = '2222' }
        @{ Port = 9999; Expected = '3333,4444' }
    ) {
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Queue $script:ThreeQueues) -Port $Port
        Assert-StringEqual $Expected ((@($r.Pids) | Sort-Object) -join ',') 'only the queue that registers the port holds it'
        Assert-StringEqual '' $r.Diagnostic
        Assert-StringEqual 'False' $r.QueueLabelUnreadable 'a label it reads raises no flag'
    }

    It 'gives the port the process IDs of every queue that registers it' {
        $queues = @(
            @{ Pids = @(1111); Urls = @('HTTP://+:8080/first/') }
            @{ Pids = @(2222); Urls = @('HTTP://+:5985/WSMAN/') }
            @{ Pids = @(3333); Urls = @('HTTP://+:8080/second/') }
        )
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Queue $queues) -Port 8080
        Assert-StringEqual '1111,3333' ((@($r.Pids) | Sort-Object) -join ',')
    }

    It 'reads no process ID from a server session or URL group ID line' {
        # Both IDs are numbers here; only a queue's process lines name a PID.
        $listing = @(
            'Server session ID: 1234567890'
            '    URL groups:'
            '    URL group ID: 9876543210'
            '        Request queue name: Request queue is unnamed.'
            '            Registered URLs:'
            '                HTTP://*:8080/'
            ''
            'Request queues:'
            '    Request queue name: Request queue is unnamed.'
            '        Processes:'
            '            ID: 1111, image: C:\fixture\p1111.exe'
            '        Registered URLs:'
            '            HTTP://*:8080/'
        )
        $r = ConvertFrom-Listing -Listing $listing -Port 8080
        Assert-StringEqual '1111' (@($r.Pids) -join ',')
    }

    It 'gives no PID to a port that no queue registers, and says so' {
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Queue $script:ThreeQueues) -Port 7777
        Assert-Equal 0 @($r.Pids).Count
        Assert-StringEqual 'netsh http show servicestate: no url-group block registered :7777' $r.Diagnostic
    }

    It 'matches port <Port> in <Url> only as the whole number' -ForEach @(
        @{ Url = 'HTTP://*:8080/'; Port = 8080; Expected = '5555' }
        @{ Url = 'HTTP://*:8080/'; Port = 80; Expected = '' }
        @{ Url = 'HTTP://*:8080/'; Port = 808; Expected = '' }
        @{ Url = 'HTTPS://+:8443/status/'; Port = 8443; Expected = '5555' }
        @{ Url = 'HTTP://127.0.0.1:8080:127.0.0.1/'; Port = 8080; Expected = '5555' }
        @{ Url = 'HTTP://[::1]:8080/'; Port = 8080; Expected = '5555' }
        @{ Url = 'HTTP://[::1]:8080/'; Port = 1; Expected = '' }
    ) {
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Queue @(@{ Pids = @(5555); Urls = @($Url) })) -Port $Port
        Assert-StringEqual $Expected (@($r.Pids) -join ',')
    }

    It 'ties no process ID to port <Port> of a listing whose queue lines it cannot read' -ForEach @(
        @{ Port = 8080 }
        @{ Port = 5985 }
        @{ Port = 9999 }
    ) {
        # Without the queue line every ID in the listing would be read as a
        # holder of the port, and a takeover stops every holder it is given.
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Label $script:Translated -Queue $script:ThreeQueues) -Port $Port
        Assert-Equal 0 @($r.Pids).Count "no PID of another queue is attributed: $(@($r.Pids) -join ',')"
        $expected = Format-YurunaOperatorMessage -Key 'runner.port_netsh_queue_unrecognized' -Arguments @{ command = 'netsh http show servicestate'; port = "$Port" }
        Assert-StringEqual $expected $r.Diagnostic 'the diagnostic says why no PID was tied to the port'
        Assert-StringEqual 'True' $r.QueueLabelUnreadable 'the caller learns why without reading the rendered diagnostic'
    }

    It 'ties no process ID even to the only queue of a listing it cannot read' {
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Label $script:Translated -Queue @(@{ Pids = @(1111); Urls = @('HTTP://*:8080/') })) -Port 8080
        Assert-Equal 0 @($r.Pids).Count
        $expected = Format-YurunaOperatorMessage -Key 'runner.port_netsh_queue_unrecognized' -Arguments @{ command = 'netsh http show servicestate'; port = '8080' }
        Assert-StringEqual $expected $r.Diagnostic
        Assert-StringEqual 'True' $r.QueueLabelUnreadable
    }

    It 'reports a port such a listing does not name as unregistered' {
        $r = ConvertFrom-Listing -Listing (Get-ServiceStateListing -Label $script:Translated -Queue $script:ThreeQueues) -Port 7777
        Assert-Equal 0 @($r.Pids).Count
        Assert-StringEqual 'netsh http show servicestate: no url-group block registered :7777' $r.Diagnostic
        Assert-StringEqual 'False' $r.QueueLabelUnreadable 'the label matters only where the listing names the port'
    }

    It 'reads an empty listing as no registration' {
        $r = ConvertFrom-Listing -Listing @() -Port 8080
        Assert-Equal 0 @($r.Pids).Count
        Assert-StringEqual 'netsh http show servicestate: no url-group block registered :8080' $r.Diagnostic
        Assert-StringEqual 'False' $r.QueueLabelUnreadable
    }

    It 'tells a caller of Get-PortListenerPid that it could not read the queue label, wherever netsh is the source' {
        # Resolve-PortOrphan tells this case apart by the flag, never by the
        # rendered diagnostic. macOS and Linux read lsof, which prints no
        # request queue label, so there the flag stays as the caller set it.
        $unreadable = $false
        $said = ''
        if ($PSVersionTable.Platform -eq 'Unix') {
            $pids = @(Get-PortListenerPid -Port (Get-YurunaTestFreePort) -Diagnostic ([ref]$said) -QueueLabelUnreadable ([ref]$unreadable))
            Assert-Equal 0 $pids.Count
            Assert-StringEqual 'False' $unreadable 'lsof prints no request queue label'
        } else {
            $listing = Get-ServiceStateListing -Label $script:Translated -Queue @(@{ Pids = @(1111); Urls = @('HTTP://*:8080/') })
            Mock -ModuleName Test.PortOwner netsh { $listing }
            $pids = @(Get-PortListenerPid -Port 8080 -Diagnostic ([ref]$said) -QueueLabelUnreadable ([ref]$unreadable))
            Assert-Equal 0 $pids.Count 'no PID is tied to the port'
            Assert-StringEqual 'True' $unreadable 'the caller is told the label could not be read'
            $expected = Format-YurunaOperatorMessage -Key 'runner.port_netsh_queue_unrecognized' -Arguments @{ command = 'netsh http show servicestate'; port = '8080' }
            Assert-StringEqual $expected $said 'the diagnostic still says why'
            # The same listing under the label netsh prints in English.
            $listing = Get-ServiceStateListing -Queue @(@{ Pids = @(1111); Urls = @('HTTP://*:8080/') })
            $unreadable = $false
            $pids = @(Get-PortListenerPid -Port 8080 -QueueLabelUnreadable ([ref]$unreadable))
            Assert-StringEqual '1111' ($pids -join ',') 'a label it reads ties the queue to the port'
            Assert-StringEqual 'False' $unreadable 'a label it reads raises no flag'
            Should -Invoke -CommandName netsh -ModuleName Test.PortOwner -Times 2 -Exactly -Scope It
        }
    }
}

Describe 'Resolve-YurunaConfigPortHolder' {
    # A configuration service whose PID file is gone keeps its port with the CA of a
    # removed runtime tree. The holders here are real pwsh children, because
    # the classification reads the process name, owner and command line.
    BeforeAll {
        $script:HolderScript = @'
param([switch]$Serve, [int]$Port, [string]$Tag)
$null = $Serve, $Tag
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
Start-Sleep -Seconds 120
'@
        function Start-PortHolder {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: starts a disposable listener on a free loopback port, stopped in each test.')]
            param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$Port, [string]$Tag, [switch]$WithoutServe)
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path)
            [IO.File]::WriteAllText($Path, $script:HolderScript)
            $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            $psi.UseShellExecute = $false
            $arguments = @('-NoProfile', '-NonInteractive', '-File', $Path)
            if (-not $WithoutServe) { $arguments += '-Serve' }
            $arguments += @('-Port', [string]$Port)
            if ($Tag) { $arguments += @('-Tag', $Tag) }
            foreach ($argument in $arguments) { $psi.ArgumentList.Add($argument) }
            $holder = [Diagnostics.Process]::Start($psi)
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while ([DateTime]::UtcNow -lt $deadline -and -not $holder.HasExited) {
                $client = [Net.Sockets.TcpClient]::new()
                try { if ($client.ConnectAsync('127.0.0.1', $Port).Wait(250) -and $client.Connected) { return $holder } }
                catch { Start-Sleep -Milliseconds 100 }
                finally { $client.Dispose() }
            }
            throw "the fixture holder did not listen on $Port"
        }
        function Stop-PortHolder {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: stops the listener its own test started.')]
            param($Holder)
            if ($Holder -and -not $Holder.HasExited) { $Holder.Kill(); $null = $Holder.WaitForExit(10000) }
            if ($Holder) { $Holder.Dispose() }
        }
    }

    It 'reports a port nothing listens on as Free' {
        (Resolve-YurunaConfigPortHolder -Port (Get-YurunaTestFreePort) -ScriptPath (Join-Path $TestDrive 'tree/operate/service/Start-ConfigurationService.ps1') -Confirm:$false).Status | Should -Be 'Free'
    }

    It 'stops a configuration service this user left running from this tree, and frees its port' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) {
        $port = Get-YurunaTestFreePort
        $path = Join-Path $TestDrive 'old tree/operate/service/Start-ConfigurationService.ps1'
        $holder = Start-PortHolder -Path $path -Port $port
        try {
            $result = Resolve-YurunaConfigPortHolder -Port $port -ScriptPath $path -Confirm:$false
            $result.Status | Should -Be 'Recovered'
            $result.Detail | Should -BeExactly "PID $($holder.Id)" -Because 'the launcher names what it stopped'
            $holder.WaitForExit(10000) | Should -BeTrue -Because 'the unrecorded service is stopped'
            (Resolve-YurunaConfigPortHolder -Port $port -ScriptPath $path -Confirm:$false).Status | Should -Be 'Free'
        } finally { Stop-PortHolder $holder }
    }

    It 'leaves the configuration service of another tree running and names its path' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) {
        $port = Get-YurunaTestFreePort
        $holder = Start-PortHolder -Path (Join-Path $TestDrive 'worktree/operate/service/Start-ConfigurationService.ps1') -Port $port
        try {
            $result = Resolve-YurunaConfigPortHolder -Port $port -ScriptPath (Join-Path $TestDrive 'main/operate/service/Start-ConfigurationService.ps1') -Confirm:$false
            $result.Status | Should -Be 'Conflict'
            $result.Detail | Should -Match "^PID $($holder.Id), Start-ConfigurationService\.ps1 -Serve from another checkout or worktree: .*worktree"
            Start-Sleep -Milliseconds 500
            $holder.HasExited | Should -BeFalse -Because 'another tree''s service serves that tree''s guests'
        } finally { Stop-PortHolder $holder }
    }

    It 'leaves any other holder running and names it by its program, not its arguments' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) {
        $port = Get-YurunaTestFreePort
        $holder = Start-PortHolder -Path (Join-Path $TestDrive 'Other-Listener.ps1') -Port $port
        try {
            $result = Resolve-YurunaConfigPortHolder -Port $port -ScriptPath (Join-Path $TestDrive 'tree/operate/service/Start-ConfigurationService.ps1') -Confirm:$false
            $result.Status | Should -Be 'Conflict'
            $result.Detail | Should -Match "^PID $($holder.Id) \("
            $result.Detail | Should -Not -Match 'Other-Listener' -Because 'another program''s arguments can hold a secret'
            $holder.HasExited | Should -BeFalse -Because 'a process that is not a configuration service is never stopped'
        } finally { Stop-PortHolder $holder }
    }

    It 'keeps a listener with the service name only in <Case>, even with verbose logging' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) -ForEach @(
        @{ Case = 'the arguments to another script'; Script = 'Other-Listener.ps1'; Tag = 'service'; WithoutServe = $false }
        @{ Case = 'a longer script path'; Script = 'Start-ConfigurationService.ps1.copy.ps1'; Tag = 'secret'; WithoutServe = $false }
        @{ Case = 'a string containing the Serve switch'; Script = 'Start-ConfigurationService.ps1'; Tag = 'switch'; WithoutServe = $true }
    ) {
        $port = Get-YurunaTestFreePort
        $path = Join-Path $TestDrive 'Start-ConfigurationService.ps1'
        $privateTag = 'unrelated-fixture-argument'
        $tagValue = switch ($Tag) {
            'service' { "$path $privateTag" }
            'switch' { "text -Serve $privateTag" }
            default { $privateTag }
        }
        $holder = Start-PortHolder -Path (Join-Path $TestDrive $Script) -Port $port -Tag $tagValue -WithoutServe:$WithoutServe
        try {
            $output = @(Resolve-YurunaConfigPortHolder -Port $port -ScriptPath $path -Confirm:$false -Verbose 4>&1)
            $result = $output | Where-Object { $_ -is [hashtable] }
            $result.Status | Should -Be 'Conflict'
            $holder.HasExited | Should -BeFalse
            "$($result.Detail)`n$($output -join "`n")" | Should -Not -Match $privateTag
        } finally { Stop-PortHolder $holder }
    }
}
