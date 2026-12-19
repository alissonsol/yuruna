<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f1b39c-5884-49aa-8979-f180da646601
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna download timeout pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -version 7
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '', Justification = 'Responder jobs receive listeners through explicit ArgumentList parameters and own their loop variables.')]
[CmdletBinding()]
param()
if (-not (Get-Command Describe -ErrorAction SilentlyContinue)) { throw 'Run this suite with Pester.' }
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../runner/modules/Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
    $script:AgentModule = Import-Module (Join-Path $PSScriptRoot 'Yuruna.DownloadAgent.psm1') -Force -PassThru -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Yuruna.HostDownload.psm1') -Force -DisableNameChecking
    # Answers one request and then holds the connection open until it is
    # closed: with no reply at all, or with ten bytes of a 100,000-byte body.
    function Get-StalledResponder {
        param([switch]$NoHeaders)
        $reply = if ($NoHeaders) { '' } else { "HTTP/1.1 200 OK`r`nContent-Length: 100000`r`nConnection: close`r`n`r`n1234567890" }
        $responder = Start-YurunaTestHttpResponder -Reply $reply -HoldOpen
        $responder | Add-Member -NotePropertyName Url -NotePropertyValue "$($responder.BaseUrl)/bytes"
        return $responder
    }
    function Close-StalledResponder {
        param($Responder)
        $null = Stop-YurunaTestHttpResponder $Responder
    }
}
Describe 'Save-YurunaVMImage reports measured work to the active runner' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Yuruna.HostProvision.psm1') -DisableNameChecking
        function Invoke-ImageChild {
            param([string]$Body)
            $folder = Join-Path $TestDrive 'fixture/guest.fixture'
            $null = New-Item -ItemType Directory -Path $folder -Force
            $module = Join-Path $PSScriptRoot 'Yuruna.HostDownload.psm1'
            Set-Content -LiteralPath (Join-Path $folder 'Initialize-GuestImage.ps1') -Value @(
                "Import-Module '$($module.Replace("'", "''"))' -DisableNameChecking"
                $Body
            )
            $script:Lines = [Collections.Generic.List[string]]::new()
            $result = Invoke-GuestImageScript -HostSubdir fixture -GuestKey guest.fixture -RepoRoot $TestDrive -Force -Confirm:$false `
                -ResolveImagePath { $null } -WriteLine { param($Line) $script:Lines.Add([string]$Line) }
            $result.success | Should -BeTrue -Because ($script:Lines -join ' ')
            foreach ($line in $script:Lines) {
                if ($line.StartsWith('[image] ')) { $line.Substring(8) | ConvertFrom-Json }
            }
        }
    }
    BeforeEach {
        $script:SavedImageEnv = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR', 'YURUNA_CYCLE_GENERATION'
        $env:YURUNA_RUNTIME_DIR = $TestDrive
        $env:YURUNA_LOG_DIR = $TestDrive
        $env:YURUNA_CYCLE_GENERATION = [guid]::NewGuid().ToString('N')
        $script:Heartbeat = Join-Path $TestDrive 'runner.stepHeartbeat'
        [IO.File]::WriteAllText($script:Heartbeat, 'seed')
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedImageEnv }

    It 'renews the heartbeat on slow progress, never on repeated polls or a retry replaying old bytes' {
        $rows = @(Invoke-ImageChild -Body @'
foreach ($bytes in 0, 3, 3, 1, 6) {
    Write-YurunaImageProgress -Phase agent -ImageKey guest.windows.11 -Bytes $bytes -TotalBytes 12
    Start-Sleep -Milliseconds 150
}
'@)
        $progress = @($rows | Where-Object phase -EQ 'agent')
        $progress.Count | Should -BeGreaterOrEqual 3
        $progress[0].lastProgressUtc | Should -BeNullOrEmpty
        $first = $progress | Where-Object bytes -EQ 3 | Select-Object -First 1
        $first.lastProgressUtc | Should -Not -BeNullOrEmpty
        foreach ($row in @($progress | Where-Object { $_.bytes -in 1, 3 })) {
            $row.lastProgressUtc | Should -Be $first.lastProgressUtc
        }
        $progress[-1].bytes | Should -Be 6
        $progress[-1].lastProgressUtc | Should -BeGreaterThan $first.lastProgressUtc
        $progress[-1].bytesPerSecond | Should -BeGreaterThan 0
        $progress[-1].elapsedSeconds | Should -BeGreaterThan 0
        [IO.File]::ReadAllText($script:Heartbeat) | Should -Not -Be 'seed'
        Test-Path (Join-Path $TestDrive 'runner.image-progress.json') | Should -BeFalse
    }
    It 'measures the replacement body from zero after a rejected range (<Response>)' -ForEach @(
        @{ Response = 200; Retries = 0 }
        @{ Response = 416; Retries = 1 }
    ) {
        $replies = @(
            if ($Response -eq 416) { "HTTP/1.1 416 Range Not Satisfiable`r`nContent-Range: bytes */8`r`nContent-Length: 0`r`nConnection: close`r`n`r`n" }
            "HTTP/1.1 200 OK`r`nContent-Length: 8`r`nConnection: close`r`n`r`nnew-body"
        )
        $server = Start-YurunaTestHttpResponder -Reply $replies
        $uri = "$($server.BaseUrl)/image"
        $path = Join-Path $TestDrive "asset-$Response"
        [IO.File]::WriteAllText("$path.partial", 'old-bytes')
        @{uri=$uri; etag='"old"'; length=16} | ConvertTo-Json | Set-Content "$path.partial.json"
        try {
            $rows = @(Invoke-ImageChild -Body "Invoke-YurunaResumableDownload -Uri '$uri' -OutFile '$path' -IdleTimeoutSeconds 5")
        } finally { $requests = @(Stop-YurunaTestHttpResponder $server) }
        $requests[0] | Should -Match 'Range: bytes=9-'
        [IO.File]::ReadAllText($path) | Should -Be 'new-body'
        $final = $rows[-1]
        $final.retryCount | Should -Be $Retries
        $final.resumeOffset | Should -Be 0
        $final.transferBytesPerSecond | Should -BeGreaterThan 0
        $final.lastProgressUtc | Should -BeNullOrEmpty -Because 'replaying fewer bytes cannot advance the watchdog high-water mark'
    }
    It 'reports preparation, resumed transfer and verification separately without replaying staged bytes' {
        $rows = @(Invoke-ImageChild -Body @'
$limit = [datetime]::UtcNow.AddMinutes(5)
Write-YurunaImageProgress -Phase agent -ImageKey guest.windows.11 -Deadline $limit -AgentImage @{
    phase='verifying'; queueDurationMs=231; phaseElapsedMs=100; sourceUrl='https://invalid/?sig=private-value'
}
Write-YurunaImageProgress -Phase agent -ImageKey guest.windows.11 -Deadline $limit -AgentImage @{
    phase='ready'; hashDurationMs=1000; hashBytes=500; hashCompletedAt='2026-12-15T01:02:03Z'
}
Write-YurunaImageProgress -Phase transfer -Bytes 600 -TotalBytes 1000 -Deadline $limit
# The parent measures the time between the samples that it reads.
# Wait for the first sample in the parent before the transfer delay starts.
$progressPath = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.image-progress.json'
$wait = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
    # On Windows, let the parent replace the file while the child reads it.
    $stream = [IO.File]::Open($progressPath, 'Open', 'Read', 'ReadWrite, Delete')
    $reader = [IO.StreamReader]::new($stream)
    try { $sample = $reader.ReadToEnd() | ConvertFrom-Json }
    finally { $reader.Dispose() }
    if ($sample.phase -eq 'transfer' -and $sample.bytes -eq 600) { break }
    if ($wait.Elapsed.TotalSeconds -ge 10) { throw 'The parent did not record the first transfer sample.' }
    Start-Sleep -Milliseconds 10
}
Start-Sleep -Milliseconds 200
Write-YurunaImageProgress -Phase transfer -Bytes 1000 -TotalBytes 1000 -Deadline $limit
Write-YurunaImageProgress -Phase verify -ImageKey guest.windows.11 -Bytes 1000 -TotalBytes 1000 -VerifyDurationMs 200
'@)
        $rows[1].agentPhase | Should -Be 'verifying'
        $rows[1].queueDurationMs | Should -Be 231
        $rows[1].phaseElapsedMs | Should -Be 100
        $rows[2].hashDurationMs | Should -Be 1000
        $rows[2].hashBytes | Should -Be 500
        $rows[2].lastProgressUtc | Should -BeNullOrEmpty
        $rows[3].transferBytesPerSecond | Should -BeNullOrEmpty
        $rows[4].resumeOffset | Should -Be 600
        $rows[4].remainingSeconds | Should -BeGreaterThan 200
        $rows[4].transferBytesPerSecond | Should -BeGreaterThan 0
        $rows[4].transferBytesPerSecond | Should -BeLessThan 3000
        $rows[5].verifyBytesPerSecond | Should -Be 5000
        ($script:Lines -join ' ') | Should -Not -Match 'private-value'
    }
    It 'publishes bounded image events without copying private child fields or manufacturing throughput' {
        $module = Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.RunnerHeartbeat.psm1') -PassThru -DisableNameChecking
        $events = & $module {
            param($Folder)
            $sent = [Collections.Generic.List[hashtable]]::new()
            function Send-CycleEventSafely { param($EventRecord) $sent.Add($EventRecord) }
            $state = @{ Guest='guest.fixture'; Image='guest.fixture'; Watch=[Diagnostics.Stopwatch]::StartNew()
                Streams=@{}; Path=(Join-Path $Folder 'progress.json') }
            foreach ($line in @('agent guest.fixture 0 0 0 {"agentPhase":"verifying","private":"secret"}',
                'agent guest.fixture 0 0 0 {"agentPhase":"verifying","phaseElapsedMs":25}',
                'transfer - 500 500 0','verify guest.fixture 500 500 0')) {
                $null = Write-RunnerImageProgress -State $state -Line "YURUNA_IMAGE_PROGRESS $line"
            }
            return $sent
        } $TestDrive
        @($events).Count | Should -Be 3
        $events[0].event | Should -BeExactly 'image_progress'
        $events[0].agentPhase | Should -BeExactly 'verifying'
        ($events | ConvertTo-Json) | Should -Not -Match 'private|secret|transferBytesPerSecond|verifyBytesPerSecond|innerPid|attemptGeneration'
    }
    It 'leaves the heartbeat stale through a silent response and records no invented progress' {
        $server = Get-StalledResponder -NoHeaders
        try {
            $rows = @(Invoke-ImageChild -Body @"
try { Invoke-YurunaResumableDownload -Uri '$($server.Url)?token=private-value' -OutFile '$TestDrive/unused' -IdleTimeoutSeconds 1 -MaxAttempt 1 }
catch { Write-Output `$_.Exception.Message }
"@)
            $rows[-1].phase | Should -Be 'transfer'
            $rows[-1].lastProgressUtc | Should -BeNullOrEmpty
            [IO.File]::ReadAllText($script:Heartbeat) | Should -Be 'seed'
            ($script:Lines -join ' ') | Should -Not -Match 'private-value'
        } finally { Close-StalledResponder $server }
    }
    It 'delivers progress while the child is still waiting for more bytes and honors the total deadline' {
        $server = Get-StalledResponder
        try {
            $rows = @(Invoke-ImageChild -Body @"
try {
    Invoke-YurunaResumableDownload -Uri '$($server.Url)' -OutFile '$TestDrive/slow' -IdleTimeoutSeconds 15 -Deadline ([datetime]::UtcNow.AddSeconds(3))
    exit 2
} catch {
    # Read the parent record before this child exits. Buffered progress
    # flushed at exit cannot keep an active download alive.
    `$active = Get-Content -Raw -LiteralPath (Join-Path `$env:YURUNA_RUNTIME_DIR 'runner.image-progress.json') | ConvertFrom-Json
    if (`$active.bytes -ne 10 -or -not `$active.lastProgressUtc) { exit 3 }
    if ([IO.File]::ReadAllText('$script:Heartbeat') -eq 'seed') { exit 4 }
}
"@)
            $rows[-1].bytes | Should -Be 10
            $rows[-1].totalBytes | Should -Be 100000
            $rows[-1].bytesPerSecond | Should -BeGreaterThan 0
            Test-Path "$TestDrive/slow" | Should -BeFalse
        } finally { Close-StalledResponder $server }
    }
    It 'records resumed bytes, total and retries without a signed address' {
        $server = Start-YurunaTestHttpResponder -Reply @(
            "HTTP/1.1 200 OK`r`nContent-Length: 10`r`nConnection: close`r`n`r`n12345",
            "HTTP/1.1 206 Partial Content`r`nContent-Length: 5`r`nContent-Range: bytes 5-9/10`r`nConnection: close`r`n`r`n67890")
        try {
            $rows = @(Invoke-ImageChild -Body "Invoke-YurunaResumableDownload -Uri '$($server.BaseUrl)/disk?sig=private-value' -OutFile '$TestDrive/resume.iso' -AssumeImmutable")
            $rows[-1].phase | Should -Be 'transfer'
            $rows[-1].retryCount | Should -Be 1
            $rows[-1].resumeOffset | Should -Be 5
            $rows[-1].remainingSeconds | Should -BeGreaterThan 0
            $rows[-1].bytes | Should -Be 10
            $rows[-1].totalBytes | Should -Be 10
            $rows[-1].guestKey | Should -Be 'guest.fixture'
            ($script:Lines -join ' ') | Should -Not -Match 'private-value'
            [IO.File]::ReadAllText($script:Heartbeat) | Should -Not -Be 'seed'
        } finally { $null = Stop-YurunaTestHttpResponder $server }
    }
}
Describe 'Download bodies obey total and idle deadlines' {
    It 'cancels a silent <Phase> peer using the idle timeout' -ForEach @(
        @{ Phase = 'headers'; NoHeaders = $true }, @{ Phase = 'body'; NoHeaders = $false }
    ) {
        $server = Get-StalledResponder -NoHeaders:$NoHeaders
        $client = [Net.Http.HttpClient]::new()
        $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try {
            { Invoke-YurunaResumableDownload -Uri $server.Url -OutFile (Join-Path $TestDrive 'partial') -IdleTimeoutSeconds 1 -MaxAttempt 1 } | Should -Throw
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 8
        } finally { $client.Dispose(); Close-StalledResponder $server }
    }
    It 'reports a partial unknown-size artifact as failed when its total deadline expires' {
        $server = Get-StalledResponder
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try {
            $result = & $script:AgentModule { param($Url, $Path)
                Save-DownloadAgentArtifact -Uri $Url -OutFile $Path -Deadline ([datetime]::UtcNow.AddSeconds(1))
            } $server.Url (Join-Path $TestDrive 'partial-unknown')
            $result.Ok | Should -BeFalse
            $result.ByteCount | Should -Be 10
            $result.Error | Should -Not -BeNullOrEmpty
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 8
        } finally { Close-StalledResponder $server }
    }
    It 'cancels a stalled cache body independently of HttpClient header completion' {
        $server = Get-StalledResponder
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=fixture', $rsa,
            [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-1), [DateTimeOffset]::UtcNow.AddHours(1))
        $pemPath = Join-Path $TestDrive 'ca.pem'
        [IO.File]::WriteAllText($pemPath, $certificate.ExportCertificatePem())
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try {
            { Invoke-HttpsViaSquidBump -Uri $server.Url -OutFile (Join-Path $TestDrive 'cache-partial') `
                -ProxyUrl 'http://127.0.0.1:1' -CAPemPath $pemPath -IdleTimeoutSeconds 1 } | Should -Throw
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 8
            (Get-Item (Join-Path $TestDrive 'cache-partial.partial')).Length | Should -Be 10 -Because 'the bytes that arrived stay staged for the next attempt'
            Test-Path -LiteralPath (Join-Path $TestDrive 'cache-partial') | Should -BeFalse -Because 'only a complete transfer takes the destination name'
        } finally { $certificate.Dispose(); $rsa.Dispose(); Close-StalledResponder $server }
    }
}
Describe 'Interrupted agent responses resume from the bytes already staged' {
    It 'finishes a truncated body through a Range request' {
        $server = Start-YurunaTestHttpResponder -Reply @(
            "HTTP/1.1 200 OK`r`nContent-Length: 10`r`nConnection: close`r`n`r`n12345",
            "HTTP/1.1 206 Partial Content`r`nContent-Length: 5`r`nContent-Range: bytes 5-9/10`r`nConnection: close`r`n`r`n67890")
        $url = "$($server.BaseUrl)/bytes"
        $path = Join-Path $TestDrive 'resumed'
        try {
            $result = & $script:AgentModule { param($Url, $Path)
                Save-DownloadAgentArtifact -Uri $Url -OutFile $Path -ExpectedByteCount 10 -Deadline ([datetime]::UtcNow.AddSeconds(10))
            } $url $path
            $result.Ok | Should -BeTrue
            [IO.File]::ReadAllText($path) | Should -Be '1234567890'
        } finally { $requests = @(Stop-YurunaTestHttpResponder $server) }
        $requests[1] | Should -Match 'Range: bytes=5-'
    }
}

Describe 'A download cut short resumes at its next attempt, and only on the same bytes' {
    BeforeAll {
        # Answers one scripted reply per connection and hands back each
        # request's text, so a case can read the headers the engine sent.
        function Get-ScriptedResponder {
            param([string[]]$Reply)
            $responder = Start-YurunaTestHttpResponder -Reply $Reply
            $responder | Add-Member -NotePropertyName Url -NotePropertyValue "$($responder.BaseUrl)/disk.img"
            $script:OpenResponders.Add($responder)
            return $responder
        }
        function Close-ScriptedResponder {
            param($Responder)
            [void]$script:OpenResponders.Remove($Responder)
            return @(Stop-YurunaTestHttpResponder $Responder)
        }
        $script:Cut = "HTTP/1.1 200 OK`r`nContent-Length: 10`r`nETag: `"v1`"`r`nConnection: close`r`n`r`n12345"
    }
    BeforeEach {
        $script:Out = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).img"
        $script:OpenResponders = [System.Collections.Generic.List[object]]::new()
    }
    # A case that fails before closing its responder must not leave a listener
    # thread holding the suite's process open.
    AfterEach { foreach ($responder in @($script:OpenResponders)) { $null = Close-ScriptedResponder $responder } }

    It 'asks a later call for only the remainder, under the validator it recorded' {
        $first = Get-ScriptedResponder -Reply @($script:Cut)
        { Invoke-YurunaResumableDownload -Uri $first.Url -OutFile $script:Out -MaxAttempt 1 -IdleTimeoutSeconds 5 } | Should -Throw
        $null = Close-ScriptedResponder $first
        Test-Path -LiteralPath $script:Out | Should -BeFalse -Because 'a cut transfer never takes the destination name'
        (Get-Item -LiteralPath "$($script:Out).partial").Length | Should -Be 5
        $second = Get-ScriptedResponder -Reply @("HTTP/1.1 206 Partial Content`r`nContent-Length: 5`r`nContent-Range: bytes 5-9/10`r`nETag: `"v1`"`r`nConnection: close`r`n`r`n67890")
        # The second call reaches the same bytes at a new address only in this
        # fixture; the record names the URI, so the case keeps it.
        $sidecar = Get-Content -Raw -LiteralPath "$($script:Out).partial.json" | ConvertFrom-Json -AsHashtable
        $sidecar.uri = $second.Url
        Set-Content -LiteralPath "$($script:Out).partial.json" -Value ($sidecar | ConvertTo-Json -Compress)
        Invoke-YurunaResumableDownload -Uri $second.Url -OutFile $script:Out -IdleTimeoutSeconds 5 | Should -Be 10
        $requests = Close-ScriptedResponder $second
        [IO.File]::ReadAllText($script:Out) | Should -Be '1234567890'
        ($requests -join "`n") | Should -Match 'Range: bytes=5-'
        ($requests -join "`n") | Should -Match 'If-Range: "v1"'
        Test-Path -LiteralPath "$($script:Out).partial" | Should -BeFalse
        Test-Path -LiteralPath "$($script:Out).partial.json" | Should -BeFalse
    }
    It 'resumes under Last-Modified when the server sent no entity tag' {
        $stamp = 'Sat, 14 Nov 2026 16:20:17 GMT'
        $first = Get-ScriptedResponder -Reply @("HTTP/1.1 200 OK`r`nContent-Length: 10`r`nLast-Modified: $stamp`r`nConnection: close`r`n`r`n12345")
        { Invoke-YurunaResumableDownload -Uri $first.Url -OutFile $script:Out -MaxAttempt 1 -IdleTimeoutSeconds 5 } | Should -Throw -ExpectedMessage '*(5 bytes are staged*'
        $null = Close-ScriptedResponder $first
        (Get-Item -LiteralPath "$($script:Out).partial").Length | Should -Be 5 -Because 'a response that carries Last-Modified still stages its bytes'
        $sidecar = Get-Content -Raw -LiteralPath "$($script:Out).partial.json" | ConvertFrom-Json -AsHashtable
        $sidecar.lastModified | Should -BeExactly $stamp
        $second = Get-ScriptedResponder -Reply @("HTTP/1.1 206 Partial Content`r`nContent-Length: 5`r`nContent-Range: bytes 5-9/10`r`nLast-Modified: $stamp`r`nConnection: close`r`n`r`n67890")
        $sidecar.uri = $second.Url
        Set-Content -LiteralPath "$($script:Out).partial.json" -Value ($sidecar | ConvertTo-Json -Compress)
        Invoke-YurunaResumableDownload -Uri $second.Url -OutFile $script:Out -IdleTimeoutSeconds 5 | Should -Be 10
        $requests = Close-ScriptedResponder $second
        [IO.File]::ReadAllText($script:Out) | Should -Be '1234567890'
        ($requests -join "`n") | Should -Match 'Range: bytes=5-'
        ($requests -join "`n") | Should -Match ([regex]::Escape("If-Range: $stamp"))
    }
    It 'starts again from zero when the bytes changed under their validator' {
        $server = Get-ScriptedResponder -Reply @($script:Cut, "HTTP/1.1 200 OK`r`nContent-Length: 10`r`nETag: `"v2`"`r`nConnection: close`r`n`r`nabcdefghij")
        Invoke-YurunaResumableDownload -Uri $server.Url -OutFile $script:Out -MaxAttempt 2 -IdleTimeoutSeconds 5 | Should -Be 10
        $requests = Close-ScriptedResponder $server
        [IO.File]::ReadAllText($script:Out) | Should -Be 'abcdefghij' -Because 'the server answered the If-Range request in full, so nothing old is spliced in'
        $requests[1] | Should -Match 'If-Range: "v1"'
    }
    It 'never resumes a transfer whose server sent no validator' {
        $server = Get-ScriptedResponder -Reply @("HTTP/1.1 200 OK`r`nContent-Length: 10`r`nConnection: close`r`n`r`n12345")
        { Invoke-YurunaResumableDownload -Uri $server.Url -OutFile $script:Out -MaxAttempt 1 -IdleTimeoutSeconds 5 } | Should -Throw
        $null = Close-ScriptedResponder $server
        $again = Get-ScriptedResponder -Reply @("HTTP/1.1 200 OK`r`nContent-Length: 10`r`nConnection: close`r`n`r`n1234567890")
        $sidecar = Get-Content -Raw -LiteralPath "$($script:Out).partial.json" | ConvertFrom-Json -AsHashtable
        $sidecar.uri = $again.Url
        Set-Content -LiteralPath "$($script:Out).partial.json" -Value ($sidecar | ConvertTo-Json -Compress)
        Invoke-YurunaResumableDownload -Uri $again.Url -OutFile $script:Out -IdleTimeoutSeconds 5 | Should -Be 10
        $requests = Close-ScriptedResponder $again
        $requests[0] | Should -Not -Match 'Range:'
        [IO.File]::ReadAllText($script:Out) | Should -Be '1234567890'
    }
    It 'reports a refusal no retry changes at once, with its status for the caller' {
        $server = Get-ScriptedResponder -Reply @("HTTP/1.1 404 Not Found`r`nContent-Length: 0`r`nConnection: close`r`n`r`n", "HTTP/1.1 404 Not Found`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
        { Invoke-YurunaResumableDownload -Uri $server.Url -OutFile $script:Out -MaxAttempt 3 -IdleTimeoutSeconds 5 } | Should -Throw -ExpectedMessage '*404*'
        $server.Listener.Stop()
        @(Close-ScriptedResponder $server).Count | Should -Be 1 -Because 'a 404 is not retried'
    }
    It 'finishes, with no transfer, a partial its server says is already whole' {
        $server = Get-ScriptedResponder -Reply @("HTTP/1.1 416 Range Not Satisfiable`r`nContent-Range: bytes */10`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
        [IO.File]::WriteAllText("$($script:Out).partial", '1234567890')
        Set-Content -LiteralPath "$($script:Out).partial.json" -Value (ConvertTo-Json -Compress -InputObject @{ uri = $server.Url; etag = '"v1"'; lastModified = ''; length = 0 })
        Invoke-YurunaResumableDownload -Uri $server.Url -OutFile $script:Out -IdleTimeoutSeconds 5 | Should -Be 10
        $null = Close-ScriptedResponder $server
        [IO.File]::ReadAllText($script:Out) | Should -Be '1234567890'
    }
    It 'resumes on the direct path a driver with no cache takes' {
        $server = Get-ScriptedResponder -Reply @($script:Cut)
        { Save-CachedHttpUri -Uri $server.Url -OutFile $script:Out } | Should -Throw
        $null = Close-ScriptedResponder $server
        Test-Path -LiteralPath "$($script:Out).partial.json" | Should -BeTrue -Because 'Save-CachedHttpUri runs on the resumable engine'
    }
}
