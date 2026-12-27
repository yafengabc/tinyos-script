param([string]$Exe, [int]$TimeoutMs = 5000)
$dir = Split-Path -Parent $Exe
$base = Join-Path $dir ([IO.Path]::GetFileNameWithoutExtension($Exe))
$out = "$base.out"
$err = "$base.err"
$code = "$base.code"
foreach ($f in @($out, $err, $code)) { if (Test-Path $f) { Remove-Item $f -Force } }
$cmd = 'cmd /v:on /c ""' + $Exe + '" > "' + $out + '" 2> "' + $err + '" & echo !ERRORLEVEL! > "' + $code + '""'
$mc = [wmiclass]'Win32_Process'
$r = $mc.Create($cmd)
$sw = [Diagnostics.Stopwatch]::StartNew()
# `>` 会先建出 0 字节文件、再写入内容，因此只等“文件存在”会读到空串；
# 必须等到里面有非空白内容，否则 Get-Content -Raw 返回 $null。
$txt = $null
while ($null -eq $txt) {
    if ($sw.ElapsedMilliseconds -gt $TimeoutMs) { "TIMEOUT"; break }
    if (Test-Path $code) {
        try { $raw = [IO.File]::ReadAllText($code) } catch { $raw = '' }
        if ($raw -and $raw.Trim().Length -gt 0) { $txt = $raw.Trim() }
    }
    if ($null -eq $txt) { Start-Sleep -Milliseconds 50 }
}
if ($txt) {
    "exit=$txt"
    "--- stdout ---"
    if (Test-Path $out) { Get-Content $out -Raw }
    if ((Test-Path $err) -and (Get-Item $err).Length -gt 0) { "--- stderr ---"; Get-Content $err -Raw }
}
