# zsc own-backend vs goc: wall time (n runs in one cmd), size, compile time.
# Same measurement discipline as zb_backend_bench.ps1: per-compiler nop baseline,
# exes launched through WMI (direct launch dies in the host sandbox detour).
param(
    [string[]]$ZscArgs = @(),
    [string]$GocLevel = '-O2',
    [int]$Runs = 5,
    [string]$Zsc = ''
)
$ErrorActionPreference = 'Continue'
if ($Zsc -ne '') { $zsc = (Resolve-Path $Zsc).Path }
else { $zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig\zig-out-rel\bin\zsc.exe')).Path }
$goc = 'C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'
$out = Join-Path $PSScriptRoot 'zbgoc'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$RUNS = $Runs

function Measure-Runs([string]$exe, [int]$n) {
    $code = "$exe.code"
    if (Test-Path $code) { Remove-Item $code -Force }
    $inner = ''
    for ($i = 0; $i -lt $n; $i++) { $inner += '"' + $exe + '" > nul & ' }
    $cmd = 'cmd /v:on /c "' + $inner + 'echo !ERRORLEVEL! > "' + $code + '""'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    ([wmiclass]'Win32_Process').Create($cmd) | Out-Null
    while (-not (Test-Path $code)) {
        if ($sw.ElapsedMilliseconds -gt 180000) { return -1 }
        Start-Sleep -Milliseconds 1
    }
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds / $n
}

& $goc $GocLevel (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out 'nop-goc.exe') 2>&1 | Out-Null
& $zsc @ZscArgs (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out 'nop-zsc.exe') 2>&1 | Out-Null
$zb = Measure-Runs (Join-Path $out 'nop-zsc.exe') $RUNS
$gb = Measure-Runs (Join-Path $out 'nop-goc.exe') $RUNS

$rows = @()
$rows += [pscustomobject]@{ bench = 'nop(baseline)'; zsc = [math]::Round($zb,1); goc = [math]::Round($gb,1); ratio = [math]::Round($zb/$gb,2); zsc_kb = [math]::Round((Get-Item (Join-Path $out 'nop-zsc.exe')).Length/1KB,1); goc_kb = [math]::Round((Get-Item (Join-Path $out 'nop-goc.exe')).Length/1KB,1) }
foreach ($name in @('b_loop', 'b_loopv', 'b_fib', 'b_sort')) {
    $src = Join-Path $PSScriptRoot "$name.c"
    $zexe = Join-Path $out "$name-zsc.exe"
    $gexe = Join-Path $out "$name-goc.exe"
    $zc = (Measure-Command { & $zsc @ZscArgs $src -o $zexe 2>&1 | Out-Null }).TotalMilliseconds
    $gc = (Measure-Command { & $goc $GocLevel $src -o $gexe 2>&1 | Out-Null }).TotalMilliseconds
    $z = Measure-Runs $zexe $RUNS
    $g = Measure-Runs $gexe $RUNS
    $rows += [pscustomobject]@{
        bench = $name; zsc = [math]::Round($z,1); goc = [math]::Round($g,1); ratio = [math]::Round($z/$g,2)
        zsc_kb = [math]::Round((Get-Item $zexe).Length/1KB,1); goc_kb = [math]::Round((Get-Item $gexe).Length/1KB,1)
        zsc_cc = [math]::Round($zc,1); goc_cc = [math]::Round($gc,1)
    }
}
$rows | Format-Table -AutoSize | Out-String -Width 150
"goc level={0}  baseline zsc={1:N1}ms goc={2:N1}ms per run ({3} runs in one cmd)" -f $GocLevel, $zb, $gb, $RUNS
foreach ($r in $rows | Select-Object -Skip 1) {
    "net {0}: zsc {1:N1}ms  goc {2:N1}ms  ratio {3:N2}x" -f $r.bench, ($r.zsc - $zb), ($r.goc - $gb), (($r.zsc - $zb) / [math]::Max($r.goc - $gb, 0.01))
}
