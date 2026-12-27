# zsc (Zig rewrite) five-way bench: gcc / goc / zsc asm->gcc / rvm / zsc interp
# Usage: powershell -NoProfile -File bench\zig_bench.ps1 [-Reps 7] [-SkipInterp]
param(
    [int]$Reps = 7,
    [switch]$SkipInterp
)

$here   = Split-Path -Parent $MyInvocation.MyCommand.Path
$root   = Split-Path -Parent $here
$zigDir = Join-Path $root 'zig'
$zig    = 'C:\msys64\opt\zig-0.17.1\zig.exe'
$gcc    = 'C:\msys64\ucrt64\bin\gcc.exe'
$objdump= 'C:\msys64\ucrt64\bin\objdump.exe'
$goc    = 'C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'
$csc    = Join-Path $root 'build\csc.exe'
$rvm    = Join-Path $root 'build\rvm.exe'
$out    = Join-Path $env:TEMP 'zsc_bench'
$zsc    = Join-Path $zigDir 'zig-out-rel\bin\zsc.exe'

New-Item -ItemType Directory -Force -Path $out | Out-Null

function Median([double[]]$xs) { ($xs | Sort-Object)[[int]($xs.Count / 2)] }

# Run through Process to keep child stderr away from PowerShell error handling.
function Invoke-Tool([string]$exe, [string]$argsLine, [string]$workDir) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $argsLine
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($workDir) { $psi.WorkingDirectory = $workDir }
    $p = [Diagnostics.Process]::Start($psi)
    $null = $p.StandardOutput.ReadToEnd()
    $null = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return $p.ExitCode
}

function Time-Runs([string]$exe, [string[]]$argv, [int]$n) {
    $ts = @()
    for ($i = 0; $i -lt $n; $i++) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        if ($argv) { $null = & $exe @argv } else { $null = & $exe }
        $sw.Stop()
        $ts += $sw.Elapsed.TotalMilliseconds
    }
    return [math]::Round((Median $ts), 1)
}

function Text-Size([string]$exe) {
    $line = & cmd /c "`"$objdump`" -h `"$exe`" 2>nul" | Select-String '^\s*\d+\s+\.text'
    if (-not $line) { return 0 }
    return [Convert]::ToInt32(($line.Line -split '\s+')[3], 16)
}

Write-Host "== build zsc (ReleaseSafe) =="
$null = Invoke-Tool $zig "build -Doptimize=ReleaseSafe --prefix zig-out-rel" $zigDir

$rows = @()
foreach ($b in 'b_loop', 'b_fib', 'b_sort') {
    $src = Join-Path $here "$b.c"

    # b_*.c call printf without a declaration; gnu89 lets that through.
    $null = Invoke-Tool $gcc "-std=gnu89 -O2 `"$src`" -o `"$out\${b}_gcc.exe`"" $null
    $null = Invoke-Tool $goc "-O2 `"$src`" -o `"$out\${b}_goc.exe`"" $null
    $null = Invoke-Tool $zsc "asm `"$src`" `"$out\$b.s`"" $null
    $null = Invoke-Tool $gcc "`"$out\$b.s`" -o `"$out\${b}_zsc.exe`"" $null
    $null = Invoke-Tool $csc "`"$src`" `"$out\$b.ir`"" $null

    $gccMs = Time-Runs "$out\${b}_gcc.exe" @() $Reps
    $gocMs = Time-Runs "$out\${b}_goc.exe" @() $Reps
    $zscMs = Time-Runs "$out\${b}_zsc.exe" @() $Reps
    $rvmMs = Time-Runs $rvm @("$out\$b.ir") $Reps

    $interp = ''
    if (-not $SkipInterp) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $null = Invoke-Tool $zsc "interp `"$src`"" $null
        $sw.Stop()
        $interp = [math]::Round($sw.Elapsed.TotalMilliseconds, 0)
    }

    $rows += [pscustomobject]@{
        bench      = $b
        gcc_O2     = $gccMs
        goc_O2     = $gocMs
        zsc_native = $zscMs
        rvm        = $rvmMs
        zsc_interp = $interp
        text_gcc   = Text-Size "$out\${b}_gcc.exe"
        text_goc   = Text-Size "$out\${b}_goc.exe"
        text_zsc   = Text-Size "$out\${b}_zsc.exe"
        exe_zsc    = (Get-Item "$out\${b}_zsc.exe").Length
        exe_goc    = (Get-Item "$out\${b}_goc.exe").Length
    }
}

$rows | Format-Table -AutoSize

Write-Host "`n== compile time (median of 5) =="
foreach ($b in 'b_loop', 'b_fib', 'b_sort') {
    $src = Join-Path $here "$b.c"
    $tz = @(); $tl = @(); $tg = @()
    for ($i = 0; $i -lt 5; $i++) {
        $sw = [Diagnostics.Stopwatch]::StartNew(); $null = & $zsc asm $src "$out\t.s"; $sw.Stop(); $tz += $sw.Elapsed.TotalMilliseconds
        $sw = [Diagnostics.Stopwatch]::StartNew(); $null = & $gcc "$out\t.s" -o "$out\t.exe";     $sw.Stop(); $tl += $sw.Elapsed.TotalMilliseconds
        $sw = [Diagnostics.Stopwatch]::StartNew(); $null = & $goc -O2 $src -o "$out\t2.exe";    $sw.Stop(); $tg += $sw.Elapsed.TotalMilliseconds
    }
    "{0,-8} zsc={1,6:N1} ms   gcc-link={2,6:N1} ms   goc -O2={3,6:N1} ms" -f $b, (Median $tz), (Median $tl), (Median $tg)
}







