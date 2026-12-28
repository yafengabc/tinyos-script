# 比两个对象文件的代码段字节（kill switch 等价性检查）：
# 关掉新 pass 后，产物必须与改前**逐字节相同**。
#
#   pwsh tools\cmp_text_obj.ps1 -A before.o -B after.o
#   exit 0 = 代码段逐字节相同；1 = 有差异（打印首个差异偏移）；3 = 输入/工具缺失
#
# PE/COFF 与 ELF32 都支持（objcopy -O binary --only-section=.text，再比字节）。

param(
    [Parameter(Mandatory = $true)][string]$A,
    [Parameter(Mandatory = $true)][string]$B,
    [string]$Section = '.text'
)

$ErrorActionPreference = 'Continue'
$ToolBin = 'C:\msys64\ucrt64\bin'
# PE/COFF 用 x86 的 objcopy；ELF32-littleriscv 只有 riscv 那个认。先试，失败再换。
$objcopyCandidates = @(
    (Join-Path $ToolBin 'objcopy.exe'),
    (Join-Path $ToolBin 'riscv32-unknown-elf-objcopy.exe')
)
foreach ($p in @($A, $B)) { if (-not (Test-Path $p)) { Write-Host "missing: $p"; exit 3 } }

$tmp = Join-Path $env:TEMP ('ctext_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$fa = Join-Path $tmp 'a.bin'
$fb = Join-Path $tmp 'b.bin'
$okCopy = $false
foreach ($oc in $objcopyCandidates) {
    if (-not (Test-Path $oc)) { continue }
    if (Test-Path $fa) { Remove-Item $fa -Force }
    if (Test-Path $fb) { Remove-Item $fb -Force }
    & $oc -O binary --only-section=$Section $A $fa 2>&1 | Out-Null
    & $oc -O binary --only-section=$Section $B $fb 2>&1 | Out-Null
    if ((Test-Path $fa) -and (Test-Path $fb) -and (Get-Item $fa).Length -gt 0) { $okCopy = $true; break }
}
if (-not $okCopy) { Write-Host "no $Section section in one of the inputs"; exit 3 }

$ba = [System.IO.File]::ReadAllBytes($fa)
$bb = [System.IO.File]::ReadAllBytes($fb)
"size: A=$($ba.Length)  B=$($bb.Length)"
if ($ba.Length -eq $bb.Length) {
    $ha = (Get-FileHash $fa -Algorithm SHA256).Hash
    $hb = (Get-FileHash $fb -Algorithm SHA256).Hash
    if ($ha -eq $hb) { "IDENTICAL  sha256=$ha"; Remove-Item $tmp -Recurse -Force; exit 0 }
}
$n = [math]::Min($ba.Length, $bb.Length)
$off = -1
for ($i = 0; $i -lt $n; $i++) { if ($ba[$i] -ne $bb[$i]) { $off = $i; break } }
if ($off -lt 0) { $off = $n }
"DIFFERS first at byte $off (0x{0:x})" -f $off
$lo = [math]::Max(0, $off - 8)
$hi = [math]::Min($n - 1, $off + 8)
if ($hi -ge $lo) {
    $sa = ($ba[$lo..$hi] | ForEach-Object { $_.ToString('x2') }) -join ' '
    $sb = ($bb[$lo..$hi] | ForEach-Object { $_.ToString('x2') }) -join ' '
    "A[$lo..$hi]: $sa"
    "B[$lo..$hi]: $sb"
}
Remove-Item $tmp -Recurse -Force
exit 1
