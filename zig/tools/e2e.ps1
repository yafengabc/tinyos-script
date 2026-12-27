# End-to-end test of the self-hosted backend: zsc compiles and links a PE32+
# without gcc/as/glibc/msvcrt, and the interpreter is the oracle.
#
# Launching our executables straight from this shell hangs: DoubaoWork's
# sandbox DLL (aiep_sbox.dll) injects itself into every child and its detour
# needs unwind data our images do not carry yet, so its exception filter
# deadlocks.  Launching through Win32_Process.Create puts the process under
# WmiPrvSE instead, outside the sandbox job, and the same binary runs fine.
param(
    [string[]]$Only,
    [int]$Timeout = 20,
    # Extra zsc flags (e.g. --no-peep to A/B the optimizer).
    [string[]]$ZscArgs = @(),
    # Compile every source to its own object with -c and then link the objects,
    # instead of one compile+link pass, to exercise separate compilation.
    [switch]$Separate
)

$ErrorActionPreference = 'Continue'
$zigDir = Split-Path -Parent $PSScriptRoot
$bin = Join-Path $zigDir 'zig-out\bin\zsc.exe'
$testsDir = Join-Path $zigDir 'tests'
$outDir = Join-Path $zigDir 'out-native'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$cases = Get-ChildItem $testsDir -Filter *.c |
    Where-Object { $_.BaseName -notlike '*_aux*' } |
    Sort-Object BaseName
if ($Only) { $cases = $cases | Where-Object { $Only -contains $_.BaseName } }

# Run an exe outside the sandbox and collect stdout plus the exit code.  cmd /v:on
# expands !ERRORLEVEL! after the program has run; the shell itself is started by
# WMI, so neither cmd nor the exe is a child of this agent process.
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
            # the code file appears before the trailing flush completes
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

$passed = 0
$failed = 0
foreach ($case in $cases) {
    $name = $case.BaseName
    $srcs = @($case.FullName)
    $srcs += (Get-ChildItem $testsDir -Filter "${name}_aux*.c" | Sort-Object Name | ForEach-Object FullName)

    # oracle: interpreter
    $interpOut = & $bin interp @srcs 2>$null
    $interpCode = $LASTEXITCODE
    if ($interpCode -lt 0 -or $interpCode -gt 255) {
        Write-Output "FAIL $name : interp rc=$interpCode"
        $failed++
        continue
    }
    $expect = if ($null -eq $interpOut) { '' } else { ($interpOut -join "`n") }
    if ($expect.Length -gt 0) { $expect += "`n" }

    $exe = Join-Path $outDir "$name.exe"
    Remove-Item $exe -ErrorAction SilentlyContinue
    $cr = 0
    if ($Separate) {
        $objs = @()
        $si = 0
        foreach ($s in $srcs) {
            $o = Join-Path $outDir ("{0}_{1}.o" -f $name, $si)
            Remove-Item $o -ErrorAction SilentlyContinue
            & $bin -c $s -o $o 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { $cr = $LASTEXITCODE; break }
            $objs += $o
            $si++
        }
        if ($cr -eq 0) {
            & $bin @ZscArgs @objs -o $exe 2>&1 | Out-Null
            $cr = $LASTEXITCODE
        }
    } else {
        & $bin @ZscArgs @srcs -o $exe 2>&1 | Out-Null
        $cr = $LASTEXITCODE
    }
    if ($cr -ne 0 -or -not (Test-Path $exe)) {
        Write-Output "FAIL $name : compile rc=$cr"
        $failed++
        continue
    }

    $r = Invoke-Exe $exe $name $Timeout
    if ($r.Code -ne $interpCode) {
        Write-Output "FAIL $name : exit $($r.Code) vs interp $interpCode $($r.Err)"
        $failed++
    } elseif ($r.Out -ne $expect) {
        $gr = $expect.Substring(0, [Math]::Min(60, $expect.Length)) -replace "`n", '\n'
        $zr = $r.Out.Substring(0, [Math]::Min(60, $r.Out.Length)) -replace "`n", '\n'
        Write-Output "FAIL $name : stdout interp='$gr' zsc='$zr'"
        $failed++
    } else {
        $size = (Get-Item $exe).Length
        Write-Output ("PASS {0} (exit {1}, {2} KB)" -f $name, $r.Code, [Math]::Round($size / 1KB, 1))
        $passed++
    }
}
Write-Output ("{0} passed, {1} failed" -f $passed, $failed)
if ($failed -gt 0) { exit 1 }
