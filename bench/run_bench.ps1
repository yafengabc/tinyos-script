$ErrorActionPreference = 'Stop'
$d   = 'C:\Users\SONG\Documents\Projects\C-Script\bench'
$goc = 'C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'
$csc = 'C:\Users\SONG\Documents\Projects\C-Script\build\csc.exe'
$rvm = 'C:\Users\SONG\Documents\Projects\C-Script\build\rvm.exe'
$rcc = 'C:\Users\SONG\Documents\Projects\C-Script\build\rcc.exe'
$od  = 'C:\msys64\ucrt64\bin\objdump.exe'
Set-Location $d

$benches = @('b_loop','b_fib','b_sort','hello','nop')
$opts    = @('-O0','-O1','-O2','-Os')
$RUNS    = 7
$CRUNS   = 5

function Run-Once([string]$exe, [string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    if ($a.Count -gt 0) { $psi.Arguments = ($a -join ' ') }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    return $out.Trim()
}

function Time-Run([string]$exe, [string[]]$a, [int]$n) {
    $null = Run-Once $exe $a          # warm-up: absorbs AV first-scan
    $ts = @()
    for ($i = 0; $i -lt $n; $i++) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $null = Run-Once $exe $a
        $sw.Stop()
        $ts += $sw.Elapsed.TotalMilliseconds
    }
    $s = $ts | Sort-Object
    return [math]::Round($s[[int]($s.Count / 2)], 1)
}

function Text-Size([string]$exe) {
    $line = & $od -h $exe 2>$null | Select-String -Pattern '^\s*0\s+\.text'
    if (-not $line) { return 0 }
    $hex = ($line.Line -split '\s+')[3]
    return [Convert]::ToInt64($hex, 16)
}

$rows = @()
foreach ($b in $benches) {
    $src = "$b.c"
    $ref = $null
    foreach ($o in $opts) {
        $exe = "$b-goc$o.exe"
        $ct = @()
        for ($i = 0; $i -lt $CRUNS; $i++) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            & $goc $o $src -o $exe 2>&1 | Out-Null
            $sw.Stop(); $ct += $sw.Elapsed.TotalMilliseconds
        }
        $ct = $ct | Sort-Object
        $full = Join-Path $d $exe
        $out = Run-Once $full @()
        if ($null -eq $ref) { $ref = $out }
        $rows += [pscustomobject]@{
            Bench=$b; Impl="goc $o"; Out=$out; Match=($out -eq $ref)
            ExeBytes=(Get-Item $full).Length; TextBytes=(Text-Size $full)
            IRBytes=0; CompileMs=[math]::Round($ct[[int]($ct.Count/2)],1)
            RunMs=(Time-Run $full @() $RUNS)
        }
    }
    $ir = "$b.ir"
    $ct = @()
    for ($i = 0; $i -lt $CRUNS; $i++) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        & $csc $src $ir 2>&1 | Out-Null
        $sw.Stop(); $ct += $sw.Elapsed.TotalMilliseconds
    }
    $ct = $ct | Sort-Object
    $out = Run-Once $rvm @($ir)
    if ($null -eq $ref) { $ref = $out }
    & $rcc $ir "$b.tos" 2>&1 | Out-Null
    $rows += [pscustomobject]@{
        Bench=$b; Impl='csc+rvm'; Out=$out; Match=($out -eq $ref)
        ExeBytes=(Get-Item "$b.tos").Length; TextBytes=(Get-Item "$b.tos").Length
        IRBytes=(Get-Item $ir).Length; CompileMs=[math]::Round($ct[[int]($ct.Count/2)],1)
        RunMs=(Time-Run $rvm @($ir) $RUNS)
    }
}

$rows | Format-Table -AutoSize
$rows | Export-Csv -NoTypeInformation -Encoding UTF8 "$d\bench_raw.csv"

"toolchain: goc={0}  csc={1}  rvm={2}  rcc={3}" -f `
  (Get-Item $goc).Length, (Get-Item $csc).Length, (Get-Item $rvm).Length, (Get-Item $rcc).Length
