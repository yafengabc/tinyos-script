# Interleaved zsc-vs-reference timing: the two binaries are measured *alternately*
# inside every round, like out-cmp/ab_flag.ps1, so a slow drift of the machine
# (thermals, SMT neighbour, cache pressure) hits both sides equally instead of
# whoever happened to run first.  zb_backend_bench.ps1 measures 5 zsc runs and
# then 5 gcc runs, which is how a 19% jump in gcc's b_loopv slipped in
# (results.md 8.31).
#
#   powershell -File bench\zb_pair.ps1 -Src ...\b_loopv.c -Ref gcc
#   powershell -File bench\zb_pair.ps1 -Src ...\b_sort.c  -Ref goc
param(
    [string]$Src = 'C:\Users\SONG\Documents\Projects\C-Script\bench\b_loopv.c',
    [ValidateSet('gcc', 'goc')]
    [string]$Ref = 'gcc',
    [string]$Zsc = '',
    [string[]]$ZscArgs = @(),
    [int]$Runs = 2,
    [int]$Rounds = 6
)
$ErrorActionPreference = 'Continue'
if ($Zsc -ne '') { $zsc = (Resolve-Path $Zsc).Path }
else { $zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig\zig-out-rel\bin\zsc.exe')).Path }
$gcc = 'C:\msys64\ucrt64\bin\gcc.exe'
$goc = 'C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'
$nopc = Join-Path $PSScriptRoot 'nop.c'
$out = Join-Path $PSScriptRoot 'zbpair'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$tag = [IO.Path]::GetFileNameWithoutExtension($Src)

function Runs([string]$exe, [int]$n) {
    $code = "$exe.code"
    if (Test-Path $code) { Remove-Item $code -Force }
    $inner = ''
    for ($k = 0; $k -lt $n; $k++) { $inner += '"' + $exe + '" > nul & ' }
    $cmd = 'cmd /v:on /c "' + $inner + 'echo !ERRORLEVEL! > "' + $code + '""'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    ([wmiclass]'Win32_Process').Create($cmd) | Out-Null
    while (-not (Test-Path $code)) {
        if ($sw.ElapsedMilliseconds -gt 300000) { return -1 }
        Start-Sleep -Milliseconds 1
    }
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds / $n
}

$zx = Join-Path $out "$tag-zsc.exe"
$rx = Join-Path $out "$tag-$Ref.exe"
$zn = Join-Path $out "nop-zsc.exe"
$rn = Join-Path $out "nop-$Ref.exe"
& $zsc @ZscArgs $Src -o $zx 2>&1 | Out-Null
& $zsc @ZscArgs $nopc -o $zn 2>&1 | Out-Null
if ($Ref -eq 'gcc') {
    & $gcc -O2 -include stdio.h $Src -o $rx 2>&1 | Out-Null
    & $gcc -O2 -include stdio.h $nopc -o $rn 2>&1 | Out-Null
} else {
    & $goc -O2 $Src -o $rx 2>&1 | Out-Null
    & $goc -O2 $nopc -o $rn 2>&1 | Out-Null
}
if (-not (Test-Path $zx) -or -not (Test-Path $rx)) { "COMPILE FAILED"; exit 1 }

$zb = Runs $zn 8
$rb = Runs $rn 8
"src=$tag  zsc=$([math]::Round($zb,1))ms  $Ref=$([math]::Round($rb,1))ms  (nop baseline, subtracted)"
$tz = New-Object System.Collections.ArrayList
$tr = New-Object System.Collections.ArrayList
foreach ($i in 1..$Rounds) {
    $z = (Runs $zx $Runs) - $zb
    $v = (Runs $rx $Runs) - $rb
    [void]$tz.Add($z)
    [void]$tr.Add($v)
    "r{0,2}: zsc={1,8:N1}  {2}={3,8:N1}  ratio={4,5:N3}" -f $i, $z, $Ref, $v, ($z / [math]::Max($v, 0.01))
}
function Med($a) {
    $s = $a | Sort-Object
    $n = $s.Count
    if ($n % 2) { return $s[[int](($n - 1) / 2)] }
    return ($s[$n / 2 - 1] + $s[$n / 2]) / 2
}
$mz = Med $tz
$mr = Med $tr
$rs = @()
foreach ($i in 0..($Rounds - 1)) { $rs += ($tz[$i] / [math]::Max($tr[$i], 0.01)) }
$mr2 = Med $rs
$sd = 0.0
foreach ($x in $rs) { $sd += ($x - $mr2) * ($x - $mr2) }
$sd = [math]::Sqrt($sd / [math]::Max($Rounds - 1, 1))
$se = $sd / [math]::Sqrt($Rounds)
"MEDIAN zsc={0:N1}  {1}={2:N1}  ratio={3:N3}  (per-round ratio median {4:N3}, 95% half ±{5:N3})" -f `
    $mz, $Ref, $mr, ($mz / [math]::Max($mr, 0.01)), $mr2, (1.96 * $se)
# Under interference the minimum is the closest estimate of the unloaded time,
# so report it too: MIN-ratio is the number to quote when the box is busy.
$nz = ($tz | Measure-Object -Minimum).Minimum
$nr = ($tr | Measure-Object -Minimum).Minimum
"MIN    zsc={0:N1}  {1}={2:N1}  ratio={3:N3}" -f $nz, $Ref, $nr, ($nz / [math]::Max($nr, 0.01))
"size zsc={0:N1}KB  {1}={2:N1}KB" -f ((Get-Item $zx).Length / 1KB), $Ref, ((Get-Item $rx).Length / 1KB)
