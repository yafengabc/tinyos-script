# Three-way comparison on the same sources: zsc (own backend) vs gcc -O2 vs clang -O2.
#
# Timing uses the same trick as zb_backend_bench.ps1: the exe is started through
# WMI (Win32_Process.Create), 5 times inside one cmd, and the per-run wall time is
# the elapsed time divided by 5.  The empty program gives the process-start
# baseline, which is subtracted before ratios are formed.
param(
    [string[]]$ZscArgs = @(),
    [int]$Runs = 5
)
$ErrorActionPreference = 'Continue'
$zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig\zig-out\bin\zsc.exe')).Path
$gcc = 'C:\msys64\ucrt64\bin\gcc.exe'
$clang = 'C:\msys64\ucrt64\bin\clang.exe'
$out = Join-Path $PSScriptRoot 'zb'
New-Item -ItemType Directory -Force -Path $out | Out-Null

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
        Start-Sleep -Milliseconds 5
    }
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds / $n
}

function Build([string]$cc, [string]$src, [string]$dst) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $cc -O2 -include stdio.h $src -o $dst 2>&1 | Out-Null
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds
}

# baselines
Build $gcc   (Join-Path $PSScriptRoot 'nop.c') (Join-Path $out 'nop-gcc.exe')   | Out-Null
Build $clang (Join-Path $PSScriptRoot 'nop.c') (Join-Path $out 'nop-clang.exe') | Out-Null
& $zsc @ZscArgs (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out 'nop-zsc.exe') 2>&1 | Out-Null

$zb = Measure-Runs (Join-Path $out 'nop-zsc.exe') $Runs
$gb = Measure-Runs (Join-Path $out 'nop-gcc.exe') $Runs
$cb = Measure-Runs (Join-Path $out 'nop-clang.exe') $Runs

$rows = @()
$rows += [pscustomobject]@{
    bench = 'nop(baseline)'; zsc = [math]::Round($zb,1); gcc = [math]::Round($gb,1); clang = [math]::Round($cb,1)
    zsc_kb = [math]::Round((Get-Item (Join-Path $out 'nop-zsc.exe')).Length/1KB,1)
    gcc_kb = [math]::Round((Get-Item (Join-Path $out 'nop-gcc.exe')).Length/1KB,1)
    clang_kb = [math]::Round((Get-Item (Join-Path $out 'nop-clang.exe')).Length/1KB,1)
}

foreach ($name in @('b_loop', 'b_loopv', 'b_fib', 'b_sort')) {
    $src = Join-Path $PSScriptRoot "$name.c"
    $zx = Join-Path $out "$name-zsc.exe"
    $gx = Join-Path $out "$name-gcc.exe"
    $cx = Join-Path $out "$name-clang.exe"
    $zc = (Measure-Command { & $zsc @ZscArgs $src -o $zx 2>&1 | Out-Null }).TotalMilliseconds
    $gc = Build $gcc $src $gx
    $cc = Build $clang $src $cx
    $z = Measure-Runs $zx $Runs
    $g = Measure-Runs $gx $Runs
    $c = Measure-Runs $cx $Runs
    $rows += [pscustomobject]@{
        bench = $name
        zsc = [math]::Round($z,1); gcc = [math]::Round($g,1); clang = [math]::Round($c,1)
        zsc_kb = [math]::Round((Get-Item $zx).Length/1KB,1)
        gcc_kb = [math]::Round((Get-Item $gx).Length/1KB,1)
        clang_kb = [math]::Round((Get-Item $cx).Length/1KB,1)
        zsc_cc = [math]::Round($zc,0); gcc_cc = [math]::Round($gc,0); clang_cc = [math]::Round($cc,0)
    }
}

$rows | Format-Table -AutoSize | Out-String -Width 160
"baselines: zsc={0:N1} gcc={1:N1} clang={2:N1} ms/run ({3} runs per cmd)" -f $zb, $gb, $cb, $Runs
foreach ($r in $rows | Select-Object -Skip 1) {
    "net {0}: zsc {1:N1} ms | gcc {2:N1} ms ({3:N1}x) | clang {4:N1} ms ({5:N1}x)" -f `
        $r.bench, ($r.zsc - $zb), ($r.gcc - $gb), (($r.zsc - $zb) / [math]::Max($r.gcc - $gb, 0.01)), `
        ($r.clang - $cb), (($r.zsc - $zb) / [math]::Max($r.clang - $cb, 0.01))
}
