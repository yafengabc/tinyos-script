# zsc 体积量尺（rv32）：逐用例的 .text 字节数，zsc vs clang -Oz（+ 可选 rv32c）。
# 用法与口径见同目录 size_rv32.md。PS 5.1 兼容（不用三元与 &&）。

param(
    [string]$Corpus = '',
    [string]$Zsc = '',
    [string]$Work = '',
    [string]$Baseline = '',
    [switch]$WriteBaseline,
    [switch]$FailOnRegress,
    [double]$Tolerance = 0.02,
    [string]$Rv32c = ''
)

$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$zig = Split-Path -Parent $here
if ($Corpus -eq '') { $Corpus = Join-Path $zig 'tests\size' }
if ($Zsc -eq '') { $Zsc = Join-Path $zig 'zig-out\bin\zsc.exe' }
if ($Work -eq '') { $Work = Join-Path $env:TEMP 'zsc_size_rv32' }

$ToolBin = 'C:\msys64\ucrt64\bin'
$od = Join-Path $ToolBin 'riscv32-unknown-elf-objdump.exe'
$as = Join-Path $ToolBin 'riscv32-unknown-elf-as.exe'
$clang = Join-Path $ToolBin 'clang.exe'

foreach ($t in @($Zsc, $od, $as, $clang)) {
    if (-not (Test-Path $t)) { Write-Host "missing tool: $t"; exit 3 }
}
if (-not (Test-Path $Corpus)) { Write-Host "missing corpus: $Corpus"; exit 3 }
New-Item -ItemType Directory -Force -Path $Work | Out-Null

function TextBytes([string]$obj) {
    if (-not (Test-Path $obj)) { return -1 }
    $sum = 0
    foreach ($l in (& $od -h $obj)) {
        if ($l -match '^\s*\d+\s+\.text[^\s]*\s+([0-9a-fA-F]+)\s') { $sum += [Convert]::ToInt32($Matches[1], 16) }
    }
    return $sum
}

# 可选的 rv32c 对照：从源码目录现场构建一次
$rv32cExe = ''
if ($Rv32c -ne '') {
    $rv32cExe = Join-Path $Work 'rv32c.exe'
    Push-Location $Rv32c
    & go build -o $rv32cExe ./cmd/rv32c 2>&1 | Out-Null
    Pop-Location
    if (-not (Test-Path $rv32cExe)) { $rv32cExe = ''; Write-Host 'note: rv32c build failed, skipping that column' }
}

$base = @{}
if ($Baseline -ne '' -and (Test-Path $Baseline)) {
    $j = Get-Content $Baseline -Raw | ConvertFrom-Json
    foreach ($p in $j.PSObject.Properties) { $base[$p.Name] = [int]$p.Value }
}

$files = @(Get-ChildItem -Path $Corpus -Filter '*.c' -File | Where-Object { $_.BaseName -notlike '*_aux*' } | Sort-Object Name)
if ($files.Count -eq 0) { Write-Host "no .c cases in $Corpus"; exit 3 }

$rows = New-Object System.Collections.ArrayList
foreach ($f in $files) {
    $name = $f.BaseName
    $src = $f.FullName

    & $Zsc --target=rv32 -O2 -c $src -o (Join-Path $Work "$name.zsc.o") 2>&1 | Out-Null
    & $Zsc --target=rv32 -Oz -c $src -o (Join-Path $Work "$name.zscoz.o") 2>&1 | Out-Null
    $t2 = TextBytes (Join-Path $Work "$name.zsc.o")
    $tz = TextBytes (Join-Path $Work "$name.zscoz.o")

    & $clang --target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -Oz -ffreestanding -fno-builtin `
        -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-stack-protector -fno-ident -fno-common `
        -c $src -o (Join-Path $Work "$name.clang.o") 2>&1 | Out-Null
    $tc = TextBytes (Join-Path $Work "$name.clang.o")

    $tr = -1
    if ($rv32cExe -ne '') {
        $s = Join-Path $Work "$name.rv32c.s"
        & $rv32cExe -target rv32 -o $s $src 2>&1 | Out-Null
        if (Test-Path $s) {
            & $as -march=rv32imc -mabi=ilp32 $s -o (Join-Path $Work "$name.rv32c.o") 2>&1 | Out-Null
            $tr = TextBytes (Join-Path $Work "$name.rv32c.o")
        }
    }

    $ratio = '-'
    if ($t2 -gt 0 -and $tc -gt 0) { $ratio = [math]::Round($t2 / $tc, 2) }
    $delta = '-'
    $flag = ''
    if ($base.ContainsKey($name)) {
        $d = $t2 - [int]$base[$name]
        if ($d -ge 0) { $delta = "+$d" } else { $delta = "$d" }
        if ([int]$base[$name] -gt 0 -and (([double]$t2 - [double]$base[$name]) / [double]$base[$name]) -gt $Tolerance) { $flag = 'REG' }
    }
    if ($t2 -ne $tz) { $delta = $delta }   # -Oz 与 -O2 可以不同（内联门槛不同），不算问题
    if ($tz -gt $t2) { $flag = ($flag + ' OZGT').Trim() }
    if ($t2 -lt 0 -or $tc -lt 0) { $flag = ($flag + ' FAIL').Trim() }

    $null = $rows.Add([pscustomobject]@{ Case = $name; ZscO2 = $t2; ZscOz = $tz; ClangOz = $tc; Rv32c = $tr; Ratio = $ratio; Delta = $delta; Flag = $flag })
}

$fmt = "{0,-12} {1,7} {2,7} {3,8} {4,7} {5,7} {6,7} {7}"
$fmt -f 'case', 'zsc-O2', 'zsc-Oz', 'clang-Oz', 'ratio', 'delta', 'rv32c', 'flag'
foreach ($r in $rows) {
    $rv = if ($r.Rv32c -lt 0) { '-' } else { $r.Rv32c }
    $fmt -f $r.Case, $r.ZscO2, $r.ZscOz, $r.ClangOz, $r.Ratio, $r.Delta, $rv, $r.Flag
}
$sz = ($rows | Measure-Object -Property ZscO2 -Sum).Sum
$so = ($rows | Measure-Object -Property ZscOz -Sum).Sum
$sc = ($rows | Measure-Object -Property ClangOz -Sum).Sum
$sr = ($rows | Measure-Object -Property Rv32c -Sum).Sum
$ratioAll = '-'
if ($sc -gt 0) { $ratioAll = [math]::Round($sz / $sc, 2) }
$srTxt = '-'
if ($sr -ge 0) { $srTxt = $sr }
$fmt -f 'TOTAL', $sz, $so, $sc, $ratioAll, '', $srTxt, ''
Write-Host ("cases={0}  zsc/clang={1}x" -f $rows.Count, $ratioAll)

if ($WriteBaseline -and $Baseline -ne '') {
    $h = @{}
    foreach ($r in $rows) { $h[$r.Case] = $r.ZscO2 }
    $h | ConvertTo-Json | Set-Content -Path $Baseline -Encoding UTF8
    Write-Host "baseline written: $Baseline"
}

$bad = @($rows | Where-Object { $_.Flag -ne '' })
if ($bad.Count -gt 0) {
    $desc = ($bad | ForEach-Object { $_.Case + '(' + $_.Flag + ')' }) -join ', '
    Write-Host ("flagged: " + $desc)
    if ($FailOnRegress) { exit 2 }
}
exit 0
