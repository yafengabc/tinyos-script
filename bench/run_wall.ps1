$d='C:\Users\SONG\Documents\Projects\C-Script\bench'
$rvm='C:\Users\SONG\Documents\Projects\C-Script\build\rvm.exe'
function Wall([string]$exe,[string]$arg){
  $psi=New-Object Diagnostics.ProcessStartInfo
  $psi.FileName=$exe; $psi.Arguments=$arg
  $psi.RedirectStandardOutput=$true; $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $p=[Diagnostics.Process]::Start($psi); $null=$p.StandardOutput.ReadToEnd(); $p.WaitForExit(); $sw.Stop()
  return $sw.Elapsed.TotalMilliseconds
}
function Med($v){ $s=$v|Sort-Object; return [math]::Round($s[[int]($s.Count/2)],1) }
foreach($b in 'loop','fib','sort'){
  $a=@(); for($i=0;$i -lt 8;$i++){ $x=Wall "$d\ct_$b.exe" ''; if($i -gt 0){$a+=$x} }
  $c=@(); for($i=0;$i -lt 8;$i++){ $x=Wall $rvm "`"$d\r_$b.ir`""; if($i -gt 0){$c+=$x} }
  "$b  goc-O2 wall=" + (Med $a) + "  rvm wall=" + (Med $c)
}
