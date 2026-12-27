# A/B: loop-header 16-byte alignment (default) vs --no-align, same compiler, same source.
# Same measurement discipline as zb_gbase_ab.ps1: n runs in one cmd, WMI launch,
# per-variant nop baseline, alternating rounds.
param(
    [int]$Runs = 8,
    [int]$Rounds = 3,
    [switch]$Swap
)
$ErrorActionPreference = 'Continue'
$zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig\zig-out\bin\zsc.exe')).Path
$out = Join-Path $PSScriptRoot 'zbalign'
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

$variants = @(
    @{ name = 'align'; args = @() },
    @{ name = 'noalign'; args = @('--no-align') }
)
if ($Swap) { $variants = @($variants[1], $variants[0]) }
$benches = 'b_loop', 'b_loopv', 'b_fib', 'b_sort'
foreach ($v in $variants) {
    & $zsc @($v.args) (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out "nop-$($v.name).exe") 2>&1 | Out-Null
    foreach ($b in $benches) {
        & $zsc @($v.args) (Join-Path $PSScriptRoot "$b.c") -o (Join-Path $out "$b-$($v.name).exe") 2>&1 | Out-Null
    }
}

$sum = @{}
foreach ($v in $variants) { foreach ($b in $benches) { $sum["$b|$($v.name)"] = 0.0 } }
$baseSum = @{ align = 0.0; noalign = 0.0 }

for ($r = 0; $r -lt $Rounds; $r++) {
    foreach ($v in $variants) {
        $baseSum[$v.name] += Measure-Runs (Join-Path $out "nop-$($v.name).exe") $Runs
    }
    foreach ($b in $benches) {
        foreach ($v in $variants) {
            $sum["$b|$($v.name)"] += Measure-Runs (Join-Path $out "$b-$($v.name).exe") $Runs
        }
    }
}

$rows = foreach ($b in $benches) {
    $a = $sum["$b|align"] / $Rounds - $baseSum['align'] / $Rounds
    $n = $sum["$b|noalign"] / $Rounds - $baseSum['noalign'] / $Rounds
    [pscustomobject]@{
        bench = $b
        align_ms = [math]::Round($a, 1)
        noalign_ms = [math]::Round($n, 1)
        change = ('{0:+0.0;-0.0;0.0}%' -f (($a - $n) / $n * 100))
        kb_align = [math]::Round((Get-Item (Join-Path $out "$b-align.exe")).Length / 1KB, 1)
        kb_noalign = [math]::Round((Get-Item (Join-Path $out "$b-noalign.exe")).Length / 1KB, 1)
    }
}
"runs=$Runs rounds=$Rounds   nop baseline: align {0:N1} ms  noalign {1:N1} ms" -f ($baseSum['align'] / $Rounds), ($baseSum['noalign'] / $Rounds)
$rows | Format-Table -AutoSize | Out-String -Width 200
