#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the shared Start-Process quoting helper (T1005/#973).

.DESCRIPTION
    Covers:
      A  quoting unit pins (ConvertTo-QuotedProcessArgument /
         Join-QuotedProcessArgumentList: spaces, empty, quotes, backslashes)
      B  Start-QuotedProcess round-trips spaced/quoted arguments through a real
         child process (fixture script under a path containing spaces)
      C  duplicate-dispatch-guard + task-complete-guard succeed with spaced
         fixture state paths (acquire, status, release)
      D  start-llama-swap launches a fake llama-swap.exe from a runtime dir
         containing spaces and passes the spaced config path intact
      E  syntax-guard S13 rejects a raw Start-Process -ArgumentList call

    Everything runs under a fresh TEMP directory (deleted afterwards); the
    fake llama-swap process spawned in D is killed in cleanup.
    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'process-quoting.ps1')

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Write-Fixture {
    param([string]$Path, [string]$Content)
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Invoke-HostFile {
    param([string[]]$Arguments, [string]$OutF, [string]$ErrF)
    $hostExe = (Get-Process -Id $PID).Path
    return (Start-QuotedProcess -FilePath $hostExe -ArgumentList $Arguments -Wait -PassThru -NoNewWindow -RedirectStandardOutput $OutF -RedirectStandardError $ErrF)
}

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}

$work = Join-Path $env:TEMP ('process-quoting-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$fakePid = $null

try {
    # ------------------------------------------------------------------------
    Write-Host 'A. quoting unit pins'
    Assert 'A1 plain token unchanged' ((ConvertTo-QuotedProcessArgument -Value 'plain') -eq 'plain')
    Assert 'A2 spaced token quoted' ((ConvertTo-QuotedProcessArgument -Value 'C:\A B\x.ps1') -eq '"C:\A B\x.ps1"')
    Assert 'A3 empty token is empty quotes' ((ConvertTo-QuotedProcessArgument -Value '') -eq '""')
    Assert 'A4 embedded quote escaped' ((ConvertTo-QuotedProcessArgument -Value 'a"b') -eq '"a\"b"')
    Assert 'A5 trailing backslash doubled before closing quote' ((ConvertTo-QuotedProcessArgument -Value 'C:\A B\') -eq '"C:\A B\\"')
    $joined = Join-QuotedProcessArgumentList -ArgumentList @('-File', 'C:\A B\x.ps1', '-Name', 'has "quote"')
    Assert 'A6 join composes one pre-quoted string' ($joined -eq '-File "C:\A B\x.ps1" -Name "has \"quote\""') "got=$joined"

    # ------------------------------------------------------------------------
    Write-Host 'B. child-process argument round-trip from a spaced fixture path'
    $spaceDir = Join-Path $work 'space fixture dir'
    New-Item -ItemType Directory -Force -Path $spaceDir | Out-Null
    $child = Join-Path $spaceDir 'echo-args.ps1'
    Write-Fixture $child @'
$items = @($args | ForEach-Object { [string]$_ })
[pscustomobject]@{ Count = $items.Count; Items = $items } | ConvertTo-Json -Depth 4 -Compress
'@
    $outB = Join-Path $spaceDir 'out-b.txt'
    $errB = Join-Path $spaceDir 'err-b.txt'
    $spacedPath = Join-Path $spaceDir 'payload with spaces.txt'
    $note = 'hello "quoted" world'
    $trailing = 'C:\A B\'
    $pB = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $child, '-Path', $spacedPath, '-Note', $note, '-Trailing', $trailing) -OutF $outB -ErrF $errB
    $jsonB = $null
    try { $jsonB = (Get-Content -LiteralPath $outB -Raw) | ConvertFrom-Json } catch { }
    Assert 'B1 child exits 0' ($pB.ExitCode -eq 0) "exit=$($pB.ExitCode) err=$(Get-Content -LiteralPath $errB -Raw -ErrorAction SilentlyContinue)"
    Assert 'B2 spaced path arrives as one argument' ($jsonB -and (@($jsonB.Items) -contains $spacedPath)) "out=$(Get-Content -LiteralPath $outB -Raw -ErrorAction SilentlyContinue)"
    Assert 'B3 quoted argument survives intact' ($jsonB -and (@($jsonB.Items) -contains $note)) "out=$(Get-Content -LiteralPath $outB -Raw -ErrorAction SilentlyContinue)"
    Assert 'B4 trailing-backslash path survives intact' ($jsonB -and (@($jsonB.Items) -contains $trailing)) "out=$(Get-Content -LiteralPath $outB -Raw -ErrorAction SilentlyContinue)"

    # ------------------------------------------------------------------------
    Write-Host 'C. guard scripts succeed with spaced fixture state paths'
    $guardDir = Join-Path $work 'guard state dir'
    New-Item -ItemType Directory -Force -Path $guardDir | Out-Null
    $guardScript = Join-Path $PSScriptRoot 'duplicate-dispatch-guard.ps1'
    $completeGuard = Join-Path $PSScriptRoot 'task-complete-guard.ps1'
    $statePath = Join-Path $guardDir 'dispatch-inflight.json'
    $budgetPath = Join-Path $guardDir 'agent-budget.json'
    $gateFixture = Join-Path $guardDir 'gate-go.json'
    [System.IO.File]::WriteAllText($gateFixture, '{"verdict":"GO","reason":"hermetic","reservationId":"res-spaced"}')
    $outC1 = Join-Path $guardDir 'acq.out'; $errC1 = Join-Path $guardDir 'acq.err'
    $pC1 = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guardScript, '-TaskId', 'T-spaced', '-Owner', 'worker-dispatch-retry', '-SessionId', 's1', '-StatePath', $statePath, '-BudgetStatePath', $budgetPath, '-GateVerdictFixture', $gateFixture) -OutF $outC1 -ErrF $errC1
    $acqOut = Get-Content -LiteralPath $outC1 -Raw -ErrorAction SilentlyContinue
    $acqErr = Get-Content -LiteralPath $errC1 -Raw -ErrorAction SilentlyContinue
    Assert 'C1 guard acquire succeeds with spaced state paths' ($pC1.ExitCode -eq 0 -and $acqOut -match 'allowed:T-spaced') "exit=$($pC1.ExitCode) out=$acqOut err=$acqErr"

    $outC2 = Join-Path $guardDir 'status1.out'; $errC2 = Join-Path $guardDir 'status1.err'
    $pC2 = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guardScript, '-TaskId', 'T-spaced', '-Owner', 'worker-dispatch-retry', '-Status', '-StatePath', $statePath, '-BudgetStatePath', $budgetPath, '-GateVerdictFixture', $gateFixture) -OutF $outC2 -ErrF $errC2
    $status1 = $null
    try { $status1 = (Get-Content -LiteralPath $outC2 -Raw) | ConvertFrom-Json } catch { }
    Assert 'C2 guard status shows one in-flight entry' ($pC2.ExitCode -eq 0 -and $status1 -and ([int]$status1.in_flight -eq 1)) "exit=$($pC2.ExitCode) out=$(Get-Content -LiteralPath $outC2 -Raw -ErrorAction SilentlyContinue)"

    $outC3 = Join-Path $guardDir 'rel.out'; $errC3 = Join-Path $guardDir 'rel.err'
    $pC3 = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $completeGuard, '-TaskId', 'T-spaced', '-StatePath', $statePath, '-BudgetStatePath', $budgetPath, '-GateVerdictFixture', $gateFixture) -OutF $outC3 -ErrF $errC3
    $relErr = Get-Content -LiteralPath $errC3 -Raw -ErrorAction SilentlyContinue
    Assert 'C3 task-complete-guard release succeeds with spaced paths' ($pC3.ExitCode -eq 0) "exit=$($pC3.ExitCode) err=$relErr"

    $outC4 = Join-Path $guardDir 'status2.out'; $errC4 = Join-Path $guardDir 'status2.err'
    $pC4 = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guardScript, '-TaskId', 'T-spaced', '-Owner', 'worker-dispatch-retry', '-Status', '-StatePath', $statePath, '-BudgetStatePath', $budgetPath, '-GateVerdictFixture', $gateFixture) -OutF $outC4 -ErrF $errC4
    $status2 = $null
    try { $status2 = (Get-Content -LiteralPath $outC4 -Raw) | ConvertFrom-Json } catch { }
    Assert 'C4 guard status shows zero in-flight entries after release' ($pC4.ExitCode -eq 0 -and $status2 -and ([int]$status2.in_flight -eq 0)) "exit=$($pC4.ExitCode) out=$(Get-Content -LiteralPath $outC4 -Raw -ErrorAction SilentlyContinue)"

    # ------------------------------------------------------------------------
    Write-Host 'D. start-llama-swap launches from a runtime dir containing spaces'
    $llamaDir = Join-Path $repoRoot 'modules\factory-adapters\adapters\llama-swap'
    if (-not (Test-Path -LiteralPath (Join-Path $llamaDir 'start-llama-swap.ps1'))) {
        $llamaDir = Join-Path $repoRoot 'factory\adapters\llama-swap'
    }
    $startLlama = Join-Path $llamaDir 'start-llama-swap.ps1'
    Assert 'D0 llama-swap start script located' (Test-Path -LiteralPath $startLlama) "path=$startLlama"

    $runtimeDir = Join-Path $work 'llama swap runtime'
    New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
    $fakeExe = Join-Path $runtimeDir 'llama-swap.exe'
    $fakeSrc = Join-Path $work 'fake-llama-swap.cs'
    Write-Fixture $fakeSrc @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
public class FakeLlamaSwap {
    public static int Main(string[] args) {
        string config = null;
        string listen = null;
        for (int i = 0; i < args.Length; i++) {
            if (args[i] == "-config" && i + 1 < args.Length) { config = args[++i]; }
            else if (args[i] == "-listen" && i + 1 < args.Length) { listen = args[++i]; }
        }
        if (config == null || !File.Exists(config)) {
            Console.Error.WriteLine("bad config argument");
            return 3;
        }
        if (Array.IndexOf(args, "-validate") >= 0) {
            Console.Out.WriteLine("ok");
            return 0;
        }
        if (listen == null) { return 4; }
        string host = "127.0.0.1";
        int port = 8090;
        int c = listen.LastIndexOf(':');
        if (c > 0) {
            host = listen.Substring(0, c);
            int.TryParse(listen.Substring(c + 1), out port);
        }
        TcpListener tcp = new TcpListener(IPAddress.Parse(host), port);
        tcp.Start();
        while (true) {
            try {
                using (TcpClient client = tcp.AcceptTcpClient()) {
                    NetworkStream stream = client.GetStream();
                    byte[] buf = new byte[1024];
                    stream.Read(buf, 0, buf.Length);
                    string resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
                    byte[] bytes = Encoding.ASCII.GetBytes(resp);
                    stream.Write(bytes, 0, bytes.Length);
                }
            } catch { }
        }
    }
}
'@
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
    Assert 'D1 csc.exe available for fake llama-swap fixture' (Test-Path -LiteralPath $csc) "csc=$csc"
    if (Test-Path -LiteralPath $csc) {
        $cscOut = Join-Path $work 'csc.out'; $cscErr = Join-Path $work 'csc.err'
        $pCsc = Start-QuotedProcess -FilePath $csc -ArgumentList @('/nologo', "/out:$fakeExe", $fakeSrc) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $cscOut -RedirectStandardError $cscErr
        Assert 'D2 fake llama-swap.exe compiles' ($pCsc.ExitCode -eq 0 -and (Test-Path -LiteralPath $fakeExe)) "exit=$($pCsc.ExitCode) err=$(Get-Content -LiteralPath $cscErr -Raw -ErrorAction SilentlyContinue)"
    }
    # Ephemeral free loopback port for the fake router.
    $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = $probe.LocalEndpoint.Port
    $probe.Stop()
    $outD = Join-Path $work 'llama.out'
    $hostExe = (Get-Process -Id $PID).Path
    # Invoke directly (not via Start-Process -Wait): Start-Process -Wait also
    # waits for descendants, and the detached fake llama-swap server runs until
    # cleanup, so it would block forever.
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $startLlama -RuntimeDir $runtimeDir -Listen "127.0.0.1:$port" -HealthTimeoutSec 15 *> $outD
    $dExit = $LASTEXITCODE
    $dOut = Get-Content -LiteralPath $outD -Raw -ErrorAction SilentlyContinue
    Assert 'D3 start-llama-swap succeeds with spaced runtime dir' ($dExit -eq 0 -and $dOut -match 'SUCCESS') "exit=$dExit out=$dOut"
    $pidFile = Join-Path $runtimeDir 'llama-swap.pid'
    if (Test-Path -LiteralPath $pidFile) {
        try { $fakePid = [int](Get-Content -LiteralPath $pidFile -Raw).Trim() } catch { }
    }
    Assert 'D4 fake llama-swap PID recorded' ($fakePid -and $fakePid -gt 0) "pid=$fakePid"

    # ------------------------------------------------------------------------
    Write-Host 'E. syntax-guard S13 rejects raw Start-Process -ArgumentList'
    $guardTool = Join-Path $repoRoot 'tools\syntax-guard.ps1'
    if (Test-Path -LiteralPath $guardTool) {
        $rawFixture = Join-Path $work 'raw-start-process.ps1'
        Write-Fixture $rawFixture "Start-Process -FilePath 'pwsh' -ArgumentList @('-File', 'C:\A B\x.ps1')`n"
        $okFixture = Join-Path $work 'quoted-start-process.ps1'
        Write-Fixture $okFixture "`$p = Start-QuotedProcess -FilePath 'pwsh' -ArgumentList @('-File', 'C:\A B\x.ps1')`n"
        $outE1 = Join-Path $work 's13-raw.out'; $errE1 = Join-Path $work 's13-raw.err'
        $pE1 = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guardTool, '-File', $rawFixture) -OutF $outE1 -ErrF $errE1
        $e1Out = Get-Content -LiteralPath $outE1 -Raw -ErrorAction SilentlyContinue
        Assert 'E1 raw Start-Process -ArgumentList fails S13' ($pE1.ExitCode -eq 1 -and $e1Out -match 'S13:') "exit=$($pE1.ExitCode) out=$e1Out"
        $outE2 = Join-Path $work 's13-ok.out'; $errE2 = Join-Path $work 's13-ok.err'
        $pE2 = Invoke-HostFile -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guardTool, '-File', $okFixture) -OutF $outE2 -ErrF $errE2
        Assert 'E2 Start-QuotedProcess passes S13' ($pE2.ExitCode -eq 0) "exit=$($pE2.ExitCode) out=$(Get-Content -LiteralPath $outE2 -Raw -ErrorAction SilentlyContinue)"
    }
    else {
        Assert 'E0 syntax-guard tool located' $false "path=$guardTool"
    }
}
finally {
    if ($fakePid -and $fakePid -gt 0) {
        try { Stop-Process -Id $fakePid -Force -ErrorAction SilentlyContinue } catch { }
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("process-quoting-tests: {0} pass, {1} fail" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("FAILURES: " + ($script:Failures -join '; ')) -ForegroundColor Red
    exit 1
}
exit 0
