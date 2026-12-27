# tos_serial.ps1 - boot the TinyOS rv32 kernel in QEMU and drive its shell over a TCP serial line.
# Usage:  powershell -File tos_serial.ps1 -CmdsFile cmds.txt [-Port 4556] [-IdleMs 12000]
# Each non-empty line of cmds.txt is sent as one shell command; the transcript is printed to stdout.
param(
  [string]$Kernel = 'C:\Users\SONG\Documents\Projects\TinyOS\build\kernel-rv32.elf',
  [string]$CmdsFile,
  [int]$Port = 4556,
  [int]$IdleMs = 12000,
  [int]$PromptMs = 60000
)
$ErrorActionPreference = 'Stop'
$qemu = 'C:\msys64\ucrt64\bin\qemu-system-riscv32.exe'
$args = @('-machine','virt','-m','256M','-bios','none','-kernel',$Kernel,
          '-display','none','-monitor','none','-serial',"tcp:127.0.0.1:$Port,server=on,nowait")
$p = Start-Process -FilePath $qemu -ArgumentList $args -PassThru
Start-Sleep -Seconds 2

$c = New-Object Net.Sockets.TcpClient
$retry = 0
while ($true) {
  try { $c.Connect('127.0.0.1', $Port); break } catch {
    $retry++; if ($retry -gt 40) { throw "cannot connect to QEMU serial on $Port" }
    Start-Sleep -Milliseconds 250
  }
}
$s = $c.GetStream()

function Read-Until([string]$needle, [int]$ms) {
  $sb = New-Object Text.StringBuilder
  $buf = New-Object byte[] 8192
  $deadline = (Get-Date).AddMilliseconds($ms)
  while ((Get-Date) -lt $deadline) {
    if (-not $s.DataAvailable) { Start-Sleep -Milliseconds 20; continue }
    $n = $s.Read($buf, 0, $buf.Length)
    if ($n -le 0) { break }
    [void]$sb.Append([Text.Encoding]::ASCII.GetString($buf, 0, $n))
    if ($sb.ToString().Contains($needle)) { break }
  }
  return $sb.ToString()
}
function Send-Line([string]$line, [int]$idleMs) {
  $b = [Text.Encoding]::ASCII.GetBytes($line + "`r`n")
  $s.Write($b, 0, $b.Length); $s.Flush()
  # A prompt may never come back if the command prints a lot or hangs on input;
  # idle timeout keeps the run bounded while still collecting the output.
  $sb = New-Object Text.StringBuilder
  $buf = New-Object byte[] 8192
  $last = Get-Date
  $deadline = (Get-Date).AddMilliseconds($idleMs)
  $hard = (Get-Date).AddMilliseconds($PromptMs)
  while ((Get-Date) -lt $hard) {
    if ($s.DataAvailable) {
      $n = $s.Read($buf, 0, $buf.Length)
      if ($n -le 0) { break }
      [void]$sb.Append([Text.Encoding]::ASCII.GetString($buf, 0, $n))
      $last = Get-Date
      $text = $sb.ToString()
      if ($text.EndsWith('tos> ')) { break }
    } else {
      if (((Get-Date) - $last).TotalMilliseconds -gt $idleMs) { break }
      Start-Sleep -Milliseconds 20
    }
  }
  return $sb.ToString()
}

try {
  $boot = Read-Until 'tos> ' 30000
  Write-Output $boot
  if ($CmdsFile -and (Test-Path $CmdsFile)) {
    foreach ($line in (Get-Content $CmdsFile -Encoding UTF8)) {
      if ($line.Trim() -eq '' -or $line.TrimStart().StartsWith('#')) { continue }
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $out = Send-Line $line.Trim() $IdleMs
      $sw.Stop()
      Write-Output ("[{0,8:N0} ms] {1}" -f $sw.Elapsed.TotalMilliseconds, $line.Trim())
      Write-Output $out
    }
  }
} finally {
  try { $c.Close() } catch {}
  if (-not $p.HasExited) { $p.Kill() }
}
