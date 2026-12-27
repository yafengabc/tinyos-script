$d='C:\Users\SONG\Documents\Projects\C-Script\bench'
$goc='C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'
$csc='C:\Users\SONG\Documents\Projects\C-Script\build\csc.exe'
Set-Location $d
function Run-Out([string]$exe,[string]$arg){
  $psi=New-Object Diagnostics.ProcessStartInfo
  $psi.FileName=$exe; $psi.Arguments=$arg
  $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
  $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $p=[Diagnostics.Process]::Start($psi); $o=$p.StandardOutput.ReadToEnd(); $e=$p.StandardError.ReadToEnd(); $p.WaitForExit(); $sw.Stop()
  return @{ms=[math]::Round($sw.Elapsed.TotalMilliseconds,1); out=($o+$e).Trim()}
}
function Median($v){ $s=$v|Sort-Object; return $s[[int]($s.Count/2)] }
$rows=@()
foreach($b in 'loop','fib','sort'){
  $t=@()
  for($i=0;$i -lt 8;$i++){ $r=Run-Out $goc "-O2 `"$d\g_$b.c`" -o `"$d\ct_$b.exe`""; if($i -gt 0){$t+=$r.ms} }
  $rows += [pscustomobject]@{Bench=$b;Step='goc -O2 compile';Ms=(Median $t)}
  $t=@()
  for($i=0;$i -lt 8;$i++){ $r=Run-Out $csc "`"$d\r_$b.c`" `"$d\ct_$b.ir`""; if($i -gt 0){$t+=$r.ms} }
  $rows += [pscustomobject]@{Bench=$b;Step='csc compile';Ms=(Median $t)}
}
$rows | Format-Table -AutoSize
