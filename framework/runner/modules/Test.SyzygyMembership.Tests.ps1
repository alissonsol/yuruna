<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42191308-0e6e-424e-80de-c21361984966
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna setup syzygy pool membership pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES Pester
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyMembership.psm1') -Force -DisableNameChecking
    $script:machineID = '42' + ('a' * 30)
    $script:code = 'abc123'
    $script:emptyDefault = New-YurunaTestHttpReply -Body '{"ok":true,"pools":[{"poolID":"default","members":[]}]}' -ContentType 'application/json'
    $script:emptyBoth = New-YurunaTestHttpReply -Body '{"ok":true,"pools":[{"poolID":"default","members":[]},{"poolID":"syzygy-ubuntu-7","members":[]}]}' -ContentType 'application/json'
    $script:syzygyInfo = New-YurunaTestHttpReply -Body '{"ok":true,"defaultPoolId":"syzygy-ubuntu-7"}' -ContentType 'application/json'
    $script:login = New-YurunaTestHttpReply -Body '{"ok":true}' -ContentType 'application/json' `
        -Header @{ 'Set-Cookie' = 'yuruna_board=fixture-session; Path=/; HttpOnly; SameSite=Lax' }
    $script:add = New-YurunaTestHttpReply -Body '{"ok":true,"output":"Host added."}' -ContentType 'application/json'
}

Describe 'Add-YurunaSyzygyDefaultMembership' {
    It 'adds an unregistered host to the reported Syzygy pool using a temporary pool-control session' {
        $responder = Start-YurunaTestHttpResponder -Reply @($script:emptyBoth, $script:syzygyInfo, $script:login, $script:add)
        try {
            $result = Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken ' ABC123 ' -HostID $script:machineID -Confirm:$false
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $result.PoolID | Should -BeExactly 'syzygy-ubuntu-7'
        $result.Added | Should -BeTrue
        $requests | Should -HaveCount 4
        $requests[0] | Should -Match '^GET /api/state HTTP/'
        $requests[1] | Should -Match '^GET /api/hostinfo HTTP/'
        $requests[2] | Should -Match '^POST /api/login HTTP/'
        $login = ($requests[2] -split '\r\n\r\n', 2)[1] | ConvertFrom-Json
        $login.labToken | Should -BeExactly $script:code
        $requests[3] | Should -Match '^POST /api/pool/host HTTP/'
        $requests[3] | Should -Match '(?im)^Cookie: yuruna_board=fixture-session\r?$'
        $requests[3] | Should -Not -Match $script:code
        $posted = ($requests[3] -split '\r\n\r\n', 2)[1] | ConvertFrom-Json
        $posted.poolID | Should -BeExactly 'syzygy-ubuntu-7'
        $posted.hostID | Should -BeExactly $script:machineID
    }

    It 'falls back to the default pool when <Case>' -ForEach @(
        @{ Case = 'the reported Syzygy pool is missing'; Info = '{"ok":true,"defaultPoolId":"syzygy-ubuntu-7"}' }
        @{ Case = 'pool-control reports no default pool'; Info = '{"ok":true,"defaultPoolId":""}' }
        @{ Case = 'pool-control predates the default pool report'; Info = '{"ok":true}' }
    ) {
        $info = New-YurunaTestHttpReply -Body $Info -ContentType 'application/json'
        $responder = Start-YurunaTestHttpResponder -Reply @($script:emptyDefault, $info, $script:login, $script:add)
        try {
            $result = Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $result.PoolID | Should -BeExactly 'default'
        $result.Added | Should -BeTrue
        $posted = ($requests[3] -split '\r\n\r\n', 2)[1] | ConvertFrom-Json
        $posted.poolID | Should -BeExactly 'default'
    }

    It 'keeps existing membership in <CurrentPool> without logging in' -ForEach @(
        @{ CurrentPool = 'default' }
        @{ CurrentPool = 'existing' }
    ) {
        $body = '{"ok":true,"pools":[{"poolID":"' + $CurrentPool + '","members":["' + $script:machineID + '"]}]}'
        $responder = Start-YurunaTestHttpResponder -Reply (New-YurunaTestHttpReply -Body $body -ContentType 'application/json')
        try {
            $result = Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $result.PoolID | Should -BeExactly $CurrentPool
        $result.Added | Should -BeFalse
        $requests | Should -HaveCount 1
        $requests[0] | Should -Match '^GET /api/state HTTP/'
    }

    It 'leaves an unassigned machine unassigned without logging in when the lab has no pool to join' {
        $state = New-YurunaTestHttpReply -Body '{"ok":true,"pools":[{"poolID":"other","members":[]}]}' -ContentType 'application/json'
        $responder = Start-YurunaTestHttpResponder -Reply @($state, $script:syzygyInfo)
        try {
            $result = Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $result.PoolID | Should -BeExactly ''
        $result.Added | Should -BeFalse
        $requests | Should -HaveCount 2
        $requests[1] | Should -Match '^GET /api/hostinfo HTTP/'
    }

    It 'leaves all pools alone on a preview' {
        $responder = Start-YurunaTestHttpResponder -Reply @($script:emptyDefault, $script:syzygyInfo)
        try {
            $result = Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -WhatIf
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $result.PoolID | Should -BeNullOrEmpty
        $result.Added | Should -BeFalse
        $requests | Should -HaveCount 2
    }

    It 'identifies the pool-control diagnostics after HTTP 500 without the server text or the Lab token' {
        $body = '{"ok":false,"error":"merge-base rc=1 https://user:fixture-secret@example.test/ ' + $script:code + '"}'
        $responder = Start-YurunaTestHttpResponder -Reply (New-YurunaTestHttpReply -StatusCode 500 -Body $body -ContentType 'application/json')
        try {
            $failure = $null
            try { Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false } catch { $failure = $_ }
            $failure.Exception.Message | Should -Match 'HTTP status 500'
            $failure.Exception.Message | Should -Match '/api/diagnostics'
            $failure.Exception.Message | Should -Match 'configuration-store.*configuration-read'
            $failure.Exception.Message | Should -Match 'merge-base rc=1.*clone.*commit'
            ($failure | Out-String) | Should -Not -Match 'fixture-secret|example\.test'
            ($failure | Out-String) | Should -Not -Match $script:code
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $requests | Should -HaveCount 1
        $requests[0] | Should -Match '^GET /api/state HTTP/'
        $requests[0] | Should -Not -Match $script:code
    }

    It 'does not forward a Lab token on a login redirect' {
        $other = Start-YurunaTestHttpResponder -Reply $script:login
        try {
            $redirect = New-YurunaTestHttpReply -StatusCode 307 -Header @{ Location = "$($other.BaseUrl)/api/login" }
            $responder = Start-YurunaTestHttpResponder -Reply @($script:emptyDefault, $script:syzygyInfo, $redirect)
            try {
                { Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false } |
                    Should -Throw '*Lab token (HTTP status 307)*'
            } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        } finally { $otherRequests = @(Stop-YurunaTestHttpResponder -Responder $other) }
        $requests | Should -HaveCount 3
        $otherRequests | Should -HaveCount 0
    }

    It 'surfaces a refused login without echoing the token even if the server does' {
        $refused = New-YurunaTestHttpReply -StatusCode 401 -Body ('{"ok":false,"error":"' + $script:code + '"}') -ContentType 'application/json'
        $responder = Start-YurunaTestHttpResponder -Reply @($script:emptyDefault, $script:syzygyInfo, $refused)
        try {
            $failure = $null
            try { Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false } catch { $failure = $_ }
            $failure.Exception.Message | Should -Match 'HTTP status 401'
            ($failure | Out-String) | Should -Not -Match $script:code
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $requests | Should -HaveCount 3
    }

    It 'honors membership in <CurrentPool> after a write that returned an error' -ForEach @(
        @{ CurrentPool = 'default' }
        @{ CurrentPool = 'existing' }
    ) {
        $body = '{"ok":true,"pools":[{"poolID":"' + $CurrentPool + '","members":["' + $script:machineID + '"]}]}'
        $refused = New-YurunaTestHttpReply -StatusCode 500 -Body '{"ok":false}' -ContentType 'application/json'
        $finalState = New-YurunaTestHttpReply -Body $body -ContentType 'application/json'
        $responder = Start-YurunaTestHttpResponder -Reply @($script:emptyDefault, $script:syzygyInfo, $script:login, $refused, $finalState)
        try {
            $result = Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $responder.BaseUrl -LabToken $script:code -HostID $script:machineID -Confirm:$false
        } finally { $requests = @(Stop-YurunaTestHttpResponder -Responder $responder) }
        $result.PoolID | Should -BeExactly $CurrentPool
        $result.Added | Should -BeFalse
        $requests | Should -HaveCount 5
        $requests[4] | Should -Match '^GET /api/state HTTP/'
    }
}
