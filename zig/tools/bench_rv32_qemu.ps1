# rv32 速度量尺：在 qemu-system-riscv32 上跑 tests\size 语料，比较各编译器生成的
# main() 单次调用代价（retired cycles）。
#
#   pwsh tools\bench_rv32_qemu.ps1
#   pwsh tools\bench_rv32_qemu.ps1 -Zsc %TEMP%\zscrv\bin\zsc.exe -Rv32c %TEMP%\rv32speed\rv32c.exe -Verify
#
# 口径：
#   * qemu -icount shift=0 ⇒ mcycle 变成"每指令 1 计数"的确定性虚拟时钟，
#     probe 实测 200,002 条指令 → 199,493 计数（≈0.3% 量化），两次运行逐位相同。
#   * 用 harness 自带的 nop 循环减去循环开销，得到 main() 单次调用净代价。
#   * 默认 REPS=1：gerade 因为 mcycle 是精确计数，单次调用就够；累计调用会让
#     sort/sieve/crc32 这类改全局状态的用例"热"起来（数组已排好），反而失真。
#   * RVC 的 2 字节指令同样算 1 条指令，所以本口径偏袒压缩指令；它衡量的是
#     动态指令数，不是真实周期（qemu 的 TCG 不建模取指带宽）。
#
# 退出码：0 正常；2 某用例所有编译器都编不出。

param(
    [string]$Corpus = '',
    [string]$Zsc = '',
    [string]$Rv32c = '',
    [string]$Work = (Join-Path $env:TEMP 'rv32speed'),
    [int]$Repeats = 1,
    [switch]$Verify,
    [switch]$OzOnly,
    [string]$OutJson = ''
)

$ErrorActionPreference = 'Continue'
$HERE = Split-Path -Parent $MyInvocation.MyCommand.Path
$ZIGDIR = Split-Path -Parent $HERE
if (-not $Corpus) { $Corpus = Join-Path $ZIGDIR 'tests\size' }

$TOOLBIN = 'C:\msys64\ucrt64\bin'
$CLANG = Join-Path $TOOLBIN 'clang.exe'
$AS = Join-Path $TOOLBIN 'riscv32-unknown-elf-as.exe'
$LD = Join-Path $TOOLBIN 'riscv32-unknown-elf-ld.exe'
$QEMU = Join-Path $TOOLBIN 'qemu-system-riscv32.exe'
foreach ($t in @($CLANG, $AS, $LD, $QEMU)) {
    if (-not (Test-Path $t)) { Write-Host "missing tool: $t"; exit 3 }
}

# zsc 必须支持 --target=rv32（旧 zig-out-rel 不支持）
$ZscDefault = Join-Path $ZIGDIR 'zig-out\bin\zsc.exe'
if (-not $Zsc) { $Zsc = $ZscDefault }
if (-not (Test-Path $Zsc)) { Write-Host "missing zsc: $Zsc"; exit 3 }

New-Item -ItemType Directory -Force -Path $Work | Out-Null
$SENT = Join-Path $Work 'sentinel.txt'

function New-Harness([int]$reps, [string]$work) {
    $h = Join-Path $work "harness$reps.o"
    if (Test-Path $h) { return $h }
    $src = Join-Path $HERE 'rv32_bench_harness.c'
    if (-not (Test-Path $src)) { Write-Host "missing harness source: $src"; exit 3 }
    # 注意：PowerShell 会把 `-DREPS=$reps` 原样传给原生程序（不展开变量），
    # 必须先拼成字符串再传。
    $def = "-DREPS=" + $reps
    & $CLANG --target=riscv32-unknown-elf -march=rv32imc_zicsr -mabi=ilp32 -O2 `
        -ffreestanding -fno-builtin -fno-asynchronous-unwind-tables -fno-unwind-tables `
        -fno-stack-protector -fno-ident -fno-common $def -c $src -o $h 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Host "harness build failed"; exit 3 }
    return $h
}

function New-Start([string]$work) {
    $o = Join-Path $work 'crt.o'
    if (Test-Path $o) { return $o }
    $s = Join-Path $work 'crt.s'
    # tp 必须指向 .data 里的 __rv_globals：rv32c 的全局变量用 tp 相对寻址，
    # 不设 tp 的话所有带全局数组的用例会解引用 0 地址直接挂死。
    # 对 clang/zsc 而言该符号是弱未定义、解析为 0，它们不用 tp，无影响。
    @'
    .weak __rv_globals
    .section .text._start,"ax",@progbits
    .globl _start
_start:
    lui  sp, 0x80800
    lui  tp, %hi(__rv_globals)
    addi tp, tp, %lo(__rv_globals)
    call bench_entry
    li   t0, 0x100000
    li   t1, 0x5555
    sw   t1, 0(t0)
1:  j    1b
'@ | Set-Content -Encoding ascii $s
    & $AS -march=rv32imc_zicsr -o $o $s 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Host "crt build failed"; exit 3 }
    return $o
}

# 链接脚本：__rv_globals 必须落在 .data 起点（rv32c 的 tp 相对偏移假设
# .rvdata 在最前），否则 tp+offset 会指到别的变量上。
function New-LinkerScript([string]$work) {
    $lds = Join-Path $work 'rv32_bench.ld'
    if (Test-Path $lds) { return $lds }
    @'
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text._start) *(.text*) }
  . = ALIGN(4);
  .data : {
    __rv_globals = .;
    *(.rvdata*) *(.data*) *(.sdata*)
  }
  . = ALIGN(4);
  .bss : { *(.sbss*) *(.bss*) *(COMMON) }
}
'@ | Set-Content -Encoding ascii $lds
    return $lds
}

# 编译一个用例 -> 对象文件；返回 $null 表示该编译器不支持
function New-CaseObject([string]$cc, [string]$src, [string]$work) {
    $name = [System.IO.Path]::GetFileNameWithoutExtension($src)
    $obj = Join-Path $work ("$name.$cc.o")
    if (Test-Path $obj) { return $obj }
    $s = Join-Path $work ("$name.$cc.s")
    switch ($cc) {
        'zsc' {
            & $Zsc -c --target=rv32 -o $obj $src 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $obj)) { return $null }
        }
        'zscOz' {
            & $Zsc -Oz -c --target=rv32 -o $obj $src 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $obj)) { return $null }
        }
        'rv32c' {
            if (-not $Rv32c -or -not (Test-Path $Rv32c)) { return $null }
            & $Rv32c -target rv32 -o $s $src 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $s)) { return $null }
            & $AS -march=rv32imc -o $obj $s 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { return $null }
        }
        'clangO2' {
            & $CLANG --target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -O2 `
                -ffreestanding -fno-builtin -fno-asynchronous-unwind-tables -fno-unwind-tables `
                -fno-stack-protector -fno-ident -fno-common -c $src -o $obj 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { return $null }
        }
        'clangOz' {
            & $CLANG --target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -Oz `
                -ffreestanding -fno-builtin -fno-asynchronous-unwind-tables -fno-unwind-tables `
                -fno-stack-protector -fno-ident -fno-common -c $src -o $obj 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { return $null }
        }
    }
    return $obj
}

# 链接 + 跑 qemu，返回 @(nop, main)；-1 表示失败
function Invoke-Run([string]$obj, [string]$tag, [string]$work, [int]$reps) {
    $crt = New-Start $work
    $lds = New-LinkerScript $work
    $harn = New-Harness $reps $work
    $elf = Join-Path $work "run.$tag.$reps.elf"
    $out = Join-Path $work "run.$tag.$reps.out"
    if (Test-Path $elf) { Remove-Item $elf -Force }
    & $LD -m elf32lriscv -T $lds -e _start -o $elf $crt $harn $obj 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return @(-1, -1) }
    if (Test-Path $out) { Remove-Item $out -Force }
    $p = Start-Process -FilePath $QEMU -ArgumentList @(
        '-M', 'virt', '-m', '128M', '-bios', 'none', '-kernel', $elf,
        '-nographic', '-monitor', 'none', '-icount', 'shift=0'
    ) -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError ($out + '.err')
    if (-not $p.WaitForExit(120000)) { $p.Kill(); return @(-1, -1) }
    if ($p.ExitCode -ne 0) { return @(-1, -1) }
    $lines = @(Get-Content $out -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' })
    if ($lines.Count -lt 3) { return @(-1, -1) }
    $vals = @()
    foreach ($l in $lines) { $vals += [Convert]::ToInt64($l.Trim(), 16) }
    return @($vals[1], $vals[2])
}

$cases = @(Get-ChildItem -Path $Corpus -Filter *.c | Sort-Object Name)
if ($cases.Count -eq 0) { Write-Host "no cases in $Corpus"; exit 3 }

$variants = @('zsc', 'clangO2', 'clangOz')
if ($OzOnly) { $variants = @('zscOz') }
if ($Rv32c -and (Test-Path $Rv32c)) { $variants += 'rv32c' }
if ($OzOnly) { $variants += 'clangOz' }

$rows = @()
foreach ($c in $cases) {
    $name = $c.Name
    $row = [ordered]@{ case = $name }
    foreach ($v in $variants) {
        $obj = New-CaseObject $v $c.FullName $Work
        if (-not $obj) { $row[$v] = $null; continue }
        $r = Invoke-Run $obj "$name.$v" $Work $Repeats
        if ($r[0] -lt 0) { $row[$v] = $null; continue }
        $row[$v] = [double]($r[1] - $r[0]) / $Repeats
        if ($Verify) {
            $r2 = Invoke-Run $obj "$name.$v.v" $Work $Repeats
            if ($r2[0] -lt 0 -or $r2[1] -ne $r[1] -or $r2[0] -ne $r[0]) {
                Write-Host ("NONDET {0} {1}: {2} vs {3}" -f $name, $v, ($r -join ','), ($r2 -join ','))
            }
        }
    }
    $rows += ,$row
    Write-Host ("{0,-12} {1}" -f $name, (($variants | ForEach-Object {
        $val = $row[$_]
        if ($null -eq $val) { "$_=SKIP" } else { "$_={0:N1}" -f $val }
    }) -join '  '))
}

# 汇总（几何平均只对全部成功的用例计算）
Write-Host ''
$hdr = '{0,-12}' -f 'case'
foreach ($v in $variants) { $hdr += ('{0,10}' -f $v) }
if ($variants -contains 'clangOz') { $hdr += ('{0,10}' -f 'zsc/Oz') }
if ($variants -contains 'rv32c') { $hdr += ('{0,10}' -f 'rv32c/Oz') }
Write-Host $hdr
foreach ($row in $rows) {
    $line = '{0,-12}' -f $row.case
    foreach ($v in $variants) {
        $val = $row[$v]
        $line += if ($null -eq $val) { '{0,10}' -f '-' } else { '{0,10:N1}' -f $val }
    }
    if ($variants -contains 'clangOz' -and $row['clangOz']) {
        $zt = $row['zscOz']
        if (-not $zt) { $zt = $row['zsc'] }
        if ($zt) { $line += '{0,10:N2}' -f ($zt / $row['clangOz']) }
    }
    if ($variants -contains 'rv32c' -and $row['clangOz'] -and $row['rv32c']) { $line += '{0,10:N2}' -f ($row['rv32c'] / $row['clangOz']) }
    Write-Host $line
}

if ($OutJson) {
    $rows | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 $OutJson
    Write-Host "json: $OutJson"
}
