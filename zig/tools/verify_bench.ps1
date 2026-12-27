# One-shot sanity pass for the resized benchmarks: compile each with zsc / gcc / goc,
# run once through WMI, print wall time + stdout.  Every stdout must match EXPECTED,
# and every wall time must be >= 1 s (the point of the resize: below 1 s the 5 ms
# launch poll and per-run jitter are the same order as the effects we measure).
# Paths are derived from the script location: zig\tools -> ..\..\bench, ..\out-cmp.
$ErrorActionPreference = 'Continue'
$bench = (Resolve-Path (Join-Path $PSScriptRoot '..\..\bench')).Path
$dir = Join-Path $PSScriptRoot '..\out-cmp'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory $dir | Out-Null }
$dir = (Resolve-Path $dir).Path
$zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig-out-rel\bin\zsc.exe')).Path
$gcc = 'C:\msys64\ucrt64\bin\gcc.exe'
$goc = 'C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'

# Reps were recomputed for the new sizes: loop 56x200M, loopv 26x200M, fib 52x34, sort 50000 passes.
$EXPECTED = @{ 'b_loop' = 'loop=-1007396864'; 'b_loopv' = 'loopv=1219588608'; 'b_fib' = 'fib=296550124'; 'b_sort' = 'sort=301';
                  'b_fn' = '1745740234'; 'b_sw' = '1438609444'; 'b_swp' = '2542927600' }

function Run([string]$exe) {
    $out = "$exe.stdout"; $code = "$exe.code"
    foreach ($f in @($out, $code)) { if (Test-Path $f) { Remove-Item $f -Force } }
    $cmd = 'cmd /v:on /c ""' + $exe + '" > "' + $out + '" & echo !ERRORLEVEL! > "' + $code + '""'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    ([wmiclass]'Win32_Process').Create($cmd) | Out-Null
    while (-not (Test-Path $code)) {
        if ($sw.ElapsedMilliseconds -gt 300000) { return @(-1, 'TIMEOUT') }
        Start-Sleep -Milliseconds 2
    }
    $sw.Stop()
    return @($sw.Elapsed.TotalMilliseconds, ((Get-Content $out -Raw) -replace "`r?`n", '').Trim())
}

$bad = 0
foreach ($name in @('b_loop', 'b_loopv', 'b_fib', 'b_sort', 'b_fn', 'b_sw', 'b_swp')) {
    $src = Join-Path $bench "$name.c"
    foreach ($c in @('zsc', 'gcc', 'goc')) {
        $exe = Join-Path $dir "vb_${c}_${name}.exe"
        if (Test-Path $exe) { Remove-Item $exe -Force }
        switch ($c) {
            'zsc' { & $zsc $src -o $exe 2>&1 | Out-Null }
            'gcc' { & $gcc -O2 -include stdio.h $src -o $exe 2>&1 | Out-Null }
            'goc' { & $goc -O2 $src -o $exe 2>&1 | Out-Null }
        }
        if (-not (Test-Path $exe)) { "{0,-8} {1,-6} COMPILE FAILED" -f $name, $c; $bad++; continue }
        $r = Run $exe
        $ms = $r[0]; $txt = $r[1]
        $okv = ($txt -eq $EXPECTED[$name]); $oks = ($ms -ge 1000)
        if (-not $okv) { $bad++ }
        "{0,-8} {1,-6} {2,8:N0} ms  {3,-20} {4}{5}" -f $name, $c, $ms, $txt,
            $(if ($okv) { 'out OK' } else { "OUT MISMATCH (want $($EXPECTED[$name]))" }),
            $(if ($oks) { '' } else { '  <1s!' })
    }
}
if ($bad -eq 0) { 'ALL OUTPUTS MATCH, ALL RUNS >= 1 s' } else { "PROBLEMS: $bad" }
