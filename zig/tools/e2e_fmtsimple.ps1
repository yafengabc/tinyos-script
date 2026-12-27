# Differential check for the reduced printf core (--no-fmtsimple).
#
# When every format literal in a program is a bare `%d %i %u %x %X %s %c %%`,
# zsc calls `zsc_printf_simple` instead of `printf` and the 6.2 KB full parser
# never enters the image.  A mistake in that judgement (a format accepted as
# bare that the reduced core formats differently) would show up only for the
# accepted programs, so this script compiles every test twice - reduced core and
# --no-fmtsimple - runs both images, and requires identical stdout and exit code.
# It also prints the per-test size saving.
#
# Launching through Win32_Process.Create is required for the same reason as in
# e2e.ps1: DoubaoWork's sandbox DLL deadlocks on our images when a child process
# is started straight from this shell.
param(
    [string[]]$Only,
    [int]$Timeout = 20
)

$ErrorActionPreference = 'Continue'
$zigDir = Split-Path -Parent $PSScriptRoot
$bin = Join-Path $zigDir 'zig-out\bin\zsc.exe'
$testsDir = Join-Path $zigDir 'tests'
$outDir = Join-Path $zigDir 'out-fmtsimple'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$cases = Get-ChildItem $testsDir -Filter *.c |
    Where-Object { $_.BaseName -notlike '*_aux*' } |
    Sort-Object BaseName
if ($Only) { $cases = $cases | Where-Object { $Only -contains $_.BaseName } }

function Invoke-Exe([string]$Exe, [string]$Tag, [int]$TimeoutSec) {
    $so = Join-Path $outDir "$Tag.out"
    $se = Join-Path $outDir "$Tag.err"
    $code = Join-Path $outDir "$Tag.code"
    Remove-Item $so, $se, $code -ErrorAction SilentlyContinue
    $cmd = 'cmd /v:on /c ""' + $Exe + '" > "' + $so + '" 2> "' + $se + '" & echo !ERRORLEVEL! > "' + $code + '""'
    $r = ([wmiclass]'Win32_Process').Create($cmd)
    if ($r.ReturnValue -ne 0) { return @{ Code = -999; Out = ''; Err = "spawn $($r.ReturnValue)" } }
    $deadline = [DateTime]::Now.AddSeconds($TimeoutSec)
    while ([DateTime]::Now -lt $deadline) {
        if (Test-Path $code) {
            Start-Sleep -Milliseconds 60
            $text = if (Test-Path $so) { [IO.File]::ReadAllText($so) } else { '' }
            $err = if (Test-Path $se) { [IO.File]::ReadAllText($se) } else { '' }
            $c = (Get-Content $code -Raw).Trim()
            return @{ Code = [int]$c; Out = $text; Err = $err }
        }
        Start-Sleep -Milliseconds 25
    }
    try { Stop-Process -Id $r.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
    return @{ Code = -1; Out = ''; Err = 'timeout' }
}

$same = 0
$diff = 0
$saved = 0
foreach ($case in $cases) {
    $name = $case.BaseName
    $srcs = @($case.FullName)
    $srcs += (Get-ChildItem $testsDir -Filter "${name}_aux*.c" | Sort-Object Name | ForEach-Object FullName)

    $on = Join-Path $outDir "$name.simp.exe"
    $off = Join-Path $outDir "$name.wide.exe"
    Remove-Item $on, $off -ErrorAction SilentlyContinue
    & $bin @srcs -o $on 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $on)) { Write-Output "FAIL $name : compile (simple)"; $diff++; continue }
    & $bin --no-fmtsimple @srcs -o $off 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $off)) { Write-Output "FAIL $name : compile (--no-fmtsimple)"; $diff++; continue }

    $rOn = Invoke-Exe $on "$name.simp" $Timeout
    $rOff = Invoke-Exe $off "$name.wide" $Timeout
    $delta = (Get-Item $off).Length - (Get-Item $on).Length
    $saved += $delta

    if ($rOn.Code -ne $rOff.Code) {
        Write-Output "DIFF $name : exit $($rOn.Code) simple vs $($rOff.Code) wide"
        $diff++
    } elseif ($rOn.Out -ne $rOff.Out) {
        $a = $rOn.Out.Substring(0, [Math]::Min(60, $rOn.Out.Length)) -replace "`n", '\n'
        $b = $rOff.Out.Substring(0, [Math]::Min(60, $rOff.Out.Length)) -replace "`n", '\n'
        Write-Output "DIFF $name : stdout simple='$a' wide='$b'"
        $diff++
    } else {
        if ($delta -ne 0) {
            Write-Output ("SAME {0} ({1} B saved)" -f $name, $delta)
        }
        $same++
    }
}
Write-Output ("{0} identical, {1} different, {2} B saved by the reduced core" -f $same, $diff, $saved)
if ($diff -gt 0) { exit 1 }


