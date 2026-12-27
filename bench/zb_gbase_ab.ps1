# A/B: gbase (globals base parked in rdi) vs --no-gbase, same compiler, same source.
# Same measurement discipline as zb_goc_bench.ps1 (n runs in one cmd, WMI launch,
# per-variant nop baseline, alternating rounds so machine drift hits both sides).
param(
    [int]$Runs = 8,
    [int]$Rounds = 3,
    [switch]$Swap
)
$ErrorActionPreference = 'Continue'
$zsc = (Resolve-Path (Join-Path $PSScriptRoot '..\zig\zig-out\bin\zsc.exe')).Path
$out = Join-Path $PSScriptRoot 'zbgbase'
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
    @{ name = 'gbase'; args = @() },
    @{ name = 'nobase'; args = @('--no-gbase') }
)
if ($Swap) { $variants = @($variants[1], $variants[0]) }
foreach ($v in $variants) {
    & $zsc @($v.args) (Join-Path $PSScriptRoot 'nop.c') -o (Join-Path $out "nop-$($v.name).exe") 2>&1 | Out-Null
}

$benches = 'b_loop', 'b_loopv', 'b_fib', 'b_sort'
foreach ($v in $variants) {
    foreach ($b in $benches) {
        & $zsc @($v.args) (Join-Path $PSScriptRoot "$b.c") -o (Join-Path $out "$b-$($v.name).exe") 2>&1 | Out-Null
    }
}

$sum = @{}
foreach ($v in $variants) { foreach ($b in $benches) { $sum["$b|$($v.name)"] = 0.0 } }
$baseSum = @{ gbase = 0.0; nobase = 0.0 }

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
    $g = $sum["$b|gbase"] / $Rounds - $baseSum['gbase'] / $Rounds
    $n = $sum["$b|nobase"] / $Rounds - $baseSum['nobase'] / $Rounds
    [pscustomobject]@{
        bench = $b
        gbase_ms = [math]::Round($g, 1)
        nobase_ms = [math]::Round($n, 1)
        change = ('{0:+0.0;-0.0;0.0}%' -f (($g - $n) / $n * 100))
        kb_gbase = [math]::Round((Get-Item (Join-Path $out "$b-gbase.exe")).Length / 1KB, 1)
        kb_nobase = [math]::Round((Get-Item (Join-Path $out "$b-nobase.exe")).Length / 1KB, 1)
    }
}
"runs=$Runs rounds=$Rounds   nop baseline: gbase {0:N1} ms  nobase {1:N1} ms" -f ($baseSum['gbase'] / $Rounds), ($baseSum['nobase'] / $Rounds)
$rows | Format-Table -AutoSize | Out-String -Width 200
