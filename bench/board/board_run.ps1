# board_run.ps1 - drive a TinyOS board shell over a USB-serial port and time each command.
# Usage: powershell -File board_run.ps1 -Port COM4 -CmdsFile cmds.txt [-IdleMs 20000] [-Baud 115200]
param(
  [string]$Port = 'COM4',
  [string]$CmdsFile,
  [int]$IdleMs = 20000,
  [int]$Baud = 115200,
  [int]$HardMs = 300000
)
$ErrorActionPreference = 'Stop'
$sp = New-Object System.IO.Ports.SerialPort $Port,$Baud,'None',8,'One'
$sp.DtrEnable = $false
$sp.RtsEnable = $false
$sp.ReadTimeout = 500
$sp.Open()
Start-Sleep -Milliseconds 250
$sp.DiscardInBuffer()

function Read-Until([string]$needle, [int]$ms) {
  $sb = New-Object Text.StringBuilder
  $deadline = (Get-Date).AddMilliseconds($ms)
  while ((Get-Date) -lt $deadline) {
    try { $chunk = $sp.ReadExisting() } catch { $chunk = '' }
    if ($chunk) { [void]$sb.Append($chunk); if ($sb.ToString().EndsWith($needle)) { break } }
    else { Start-Sleep -Milliseconds 15 }
  }
  return $sb.ToString()
}

function Send-Cmd([string]$line, [int]$idleMs) {
  $sp.Write($line + "`r`n")
  $sb = New-Object Text.StringBuilder
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $last = Get-Date
  while ($sw.Elapsed.TotalMilliseconds -lt $HardMs) {
    $chunk = ''
    try { $chunk = $sp.ReadExisting() } catch { }
    if ($chunk) {
      [void]$sb.Append($chunk); $last = Get-Date
      if ($sb.ToString().EndsWith('tos> ')) { break }
    } else {
      if (((Get-Date) - $last).TotalMilliseconds -gt $idleMs) { break }
      Start-Sleep -Milliseconds 15
    }
  }
  $sw.Stop()
  return @{ ms = $sw.Elapsed.TotalMilliseconds; text = $sb.ToString() }
}

try {
  # Make sure the shell is at a prompt before the first command.
  $sp.Write("`r`n")
  Read-Until 'tos> ' 5000 | Out-Null
  foreach ($line in (Get-Content $CmdsFile -Encoding UTF8)) {
    if ($line.Trim() -eq '' -or $line.TrimStart().StartsWith('#')) { continue }
    $r = Send-Cmd $line.Trim() $IdleMs
    Write-Output ("[{0,9:N0} ms] {1}" -f $r.ms, $line.Trim())
    Write-Output $r.text
  }
} finally {
  if ($sp.IsOpen) { $sp.Close() }
}
