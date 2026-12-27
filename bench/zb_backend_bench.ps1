# zsc own-backend vs gcc: wall time (n runs in one cmd), size, compile time.
# Timing runs go through WMI: exes launched directly from this process die in the
# host sandbox detour, so they are started detached and polled for an exit-code file.
param(
    # Extra flags handed to every zsc invocation, e.g. -ZscArgs '--no-peep'.
    [string[]]$ZscArgs = @(),
    # Which zsc binary to measure; default keeps the old Debug path.
    [string]$Zsc = ''
)
$ErrorActionPreference = 'Continue'
if ($Zsc -ne '') { $zsc = (Resolve-Path $Zsc).Path }
else { $zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig\zig-out-rel\bin\zsc.exe')).Path }
$gcc = 'C:\msys64\ucrt64\bin\gcc.exe'
$out = Join-Path $PSScriptRoot 'zb'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$RUNS = 5

function Measure-Runs([string]$exe, [int]$n) {
    $code = "$exe.code"
    if (Test-Path $code) { Remove-Item $code -Force }
    $inner = ''
    for ($i = 0; $i -lt $n; $i++) { $inner += '"' + $exe + '" > nul & ' }
    $cmd = 'cmd /v:on /c "' + $inner + 'echo !ERRORLEVEL! > "' + $code + '""'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    ([wmiclass]'Win32_Process').Create($cmd) | Out-Null
    while (-not (Test-Path $code)) {
        if ($sw.ElapsedMilliseconds -gt 120000) { return -1 }
        Start-Sleep -Milliseconds 5
    }
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds / $n
}

& $gcc -O2 -include stdio.h (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out 'nop-gcc.exe') 2>&1 | Out-Null
& $zsc @ZscArgs (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out 'nop-zsc.exe') 2>&1 | Out-Null
$zb = Measure-Runs (Join-Path $out 'nop-zsc.exe') $RUNS
$gb = Measure-Runs (Join-Path $out 'nop-gcc.exe') $RUNS

$rows = @()
$rows += [pscustomobject]@{ bench = 'nop(baseline)'; zsc = [math]::Round($zb,1); gcc = [math]::Round($gb,1); ratio = [math]::Round($zb/$gb,2); zsc_kb = (Get-Item (Join-Path $out 'nop-zsc.exe')).Length/1KB; gcc_kb = (Get-Item (Join-Path $out 'nop-gcc.exe')).Length/1KB }
foreach ($name in @('b_loop', 'b_loopv', 'b_fib', 'b_sort')) {
    $src = Join-Path $PSScriptRoot "$name.c"
    $zexe = Join-Path $out "$name-zsc.exe"
    $gexe = Join-Path $out "$name-gcc.exe"
    $zc = (Measure-Command { & $zsc @ZscArgs $src -o $zexe 2>&1 | Out-Null }).TotalMilliseconds
    $gc = (Measure-Command { & $gcc -O2 -include stdio.h $src -o $gexe 2>&1 | Out-Null }).TotalMilliseconds
    $z = Measure-Runs $zexe $RUNS
    $g = Measure-Runs $gexe $RUNS
    $rows += [pscustomobject]@{
        bench = $name; zsc = [math]::Round($z,1); gcc = [math]::Round($g,1); ratio = [math]::Round($z/$g,2)
        zsc_kb = [math]::Round((Get-Item $zexe).Length/1KB,1); gcc_kb = [math]::Round((Get-Item $gexe).Length/1KB,1)
        zsc_cc = [math]::Round($zc,1); gcc_cc = [math]::Round($gc,1)
    }
}
$rows | Format-Table -AutoSize | Out-String -Width 140
"baseline zsc={0:N1}ms gcc={1:N1}ms per run ({2} runs in one cmd)" -f $zb, $gb, $RUNS
foreach ($r in $rows | Select-Object -Skip 1) {
    "net {0}: zsc {1:N1}ms gcc {2:N1}ms ratio {3:N1}x" -f $r.bench, ($r.zsc - $zb), ($r.gcc - $gb), (($r.zsc - $zb) / [math]::Max($r.gcc - $gb, 0.01))
}
