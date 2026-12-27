# Paired A/B for one boolean codegen flag: -ArgsA vs -ArgsB, alternating inside
# every round so drift cancels.  Prints per-round times and the paired delta.
# Artifacts land in -Work (default ..\out-cmp, which is git-ignored).
param(
    [string[]]$ArgsA = @(),
    [string[]]$ArgsB = @('--no-acc-reuse'),
    [string]$Src = 'C:\Users\SONG\Documents\Projects\C-Script\bench\b_sort.c',
    [int]$Runs = 3,
    [int]$Rounds = 8,
    [string]$Work = '',
    # `--pad-fn=N` cannot survive a -File command line (PowerShell reads the
    # `=` form as a parameter name), so padding is passed as a number instead.
    [int]$PadA = -1,
    [int]$PadB = -1
)
$ErrorActionPreference = 'Continue'
# -ArgsB @() cannot survive a -File command line, so callers pass '' and we drop empties.
$ArgsA = @($ArgsA | Where-Object { $_ -ne '' })
$ArgsB = @($ArgsB | Where-Object { $_ -ne '' })
if ($PadA -ge 0) { $ArgsA += "--pad-fn=$PadA" }
if ($PadB -ge 0) { $ArgsB += "--pad-fn=$PadB" }
$zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig-out-rel\bin\zsc.exe')).Path
$nopc = 'C:\Users\SONG\Documents\Projects\C-Script\bench\nop.c'
if (-not $Work) { $Work = Join-Path $PSScriptRoot '..\out-cmp' }
if (-not (Test-Path $Work)) { New-Item -ItemType Directory $Work | Out-Null }
$Work = (Resolve-Path $Work).Path
$tag = [IO.Path]::GetFileNameWithoutExtension($Src) + '_' +
    (($ArgsA + $ArgsB | ForEach-Object { $_ -replace '^-+', '' -replace '[^\w]', '_' }) -join '-')

function Runs([string]$exe, [int]$n) {
    $c = "$exe.code"
    if (Test-Path $c) { Remove-Item $c -Force }
    $inner = ''
    for ($k = 0; $k -lt $n; $k++) { $inner += '"' + $exe + '" > nul & ' }
    $cmd = 'cmd /v:on /c "' + $inner + 'echo !ERRORLEVEL! > "' + $c + '""'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    ([wmiclass]'Win32_Process').Create($cmd) | Out-Null
    while (-not (Test-Path $c)) {
        if ($sw.ElapsedMilliseconds -gt 300000) { return -1 }
        Start-Sleep -Milliseconds 1
    }
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds / $n
}

$exeA = Join-Path $Work "abA_$tag.exe"
$exeB = Join-Path $Work "abB_$tag.exe"
$exeN = Join-Path $Work "abN_$tag.exe"
foreach ($f in @($exeA, $exeB)) { if (Test-Path $f) { Remove-Item $f -Force } }
& $zsc @ArgsA $Src -o $exeA 2>&1 | Out-Null
& $zsc @ArgsB $Src -o $exeB 2>&1 | Out-Null
& $zsc $nopc -o $exeN 2>&1 | Out-Null
if (-not (Test-Path $exeA) -or -not (Test-Path $exeB)) { "COMPILE FAILED"; exit 1 }
$nop = Runs $exeN 8
"A: zsc $($ArgsA -join ' ')   B: zsc $($ArgsB -join ' ')   nop=$([math]::Round($nop,1))ms"
$ta = New-Object System.Collections.ArrayList
$tb = New-Object System.Collections.ArrayList
foreach ($r in 1..$Rounds) {
    # Alternate which side runs first.  Under a monotonic drift (thermals, a
    # background task ramping up) always running A first biases A low by ~4%,
    # which is exactly the size of the effects being chased here
    # (results.md 8.31).
    if ($r % 2 -eq 1) {
        $a = (Runs $exeA $Runs) - $nop
        $b = (Runs $exeB $Runs) - $nop
    } else {
        $b = (Runs $exeB $Runs) - $nop
        $a = (Runs $exeA $Runs) - $nop
    }
    [void]$ta.Add($a)
    [void]$tb.Add($b)
    "r{0,2}: A={1,7:N1}  B={2,7:N1}  d={3,6:N1}{4}" -f $r, $a, $b, ($a - $b), $(if ($r % 2 -eq 1) { "" } else { " (B first)" })
}
$ds = @()
for ($i = 0; $i -lt $Rounds; $i++) { $ds += ($ta[$i] - $tb[$i]) }
$dm = ($ds | Measure-Object -Average).Average
$var = 0.0
foreach ($x in $ds) { $var += ($x - $dm) * ($x - $dm) }
$sd = [math]::Sqrt($var / [math]::Max($Rounds - 1, 1))
$se = $sd / [math]::Sqrt($Rounds)
$bm = ($tb | Measure-Object -Average).Average
"A mean={0,7:N1}  B mean={1,7:N1}  delta(A-B)={2,6:N1} ms ({3,5:N1}%)  se={4:N2}  95%half={5:N2}" -f `
    ($ta | Measure-Object -Average).Average, $bm, $dm, (100 * $dm / $bm), $se, (1.96 * $se)
