$ErrorActionPreference='Stop'
$d='C:\Users\SONG\Documents\Projects\C-Script\bench'
$goc='C:\Users\SONG\Documents\Projects\goc\bin\goc.exe'
$csc='C:\Users\SONG\Documents\Projects\C-Script\build\csc.exe'
$rvm='C:\Users\SONG\Documents\Projects\C-Script\build\rvm.exe'
Set-Location $d
$N=7
$benches=@('loop','fib','sort')
$opts=@('-O0','-O1','-O2','-Os')
$rows=@()
function Run-Out([string]$exe,[string[]]$a){
  $psi=New-Object Diagnostics.ProcessStartInfo
  $psi.FileName=$exe
  if($a.Count -gt 0){$psi.Arguments=($a -join ' ')}
  $psi.RedirectStandardOutput=$true;$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
  $p=[Diagnostics.Process]::Start($psi); $o=$p.StandardOutput.ReadToEnd(); $p.WaitForExit(); return $o.Trim()
}
function Median($v){ $s=$v|Sort-Object; return $s[[int]($s.Count/2)] }
foreach($b in $benches){
  foreach($o in $opts){
    $exe="$d\g_$b$o.exe"
    & $goc $o "$d\g_$b.c" -o $exe 2>&1 | Out-Null
    $us=@(); $res=$null
    for($i=0;$i -lt ($N+1);$i++){
      $out=Run-Out $exe @()
      if($i -eq 0){ $res=($out -split "`n")[0] } else {
        $m=[regex]::Match($out,'us=(\d+)'); if($m.Success){ $us += [int]$m.Groups[1].Value }
      }
    }
    $rows += [pscustomobject]@{Bench=$b;Impl="goc $o";Result=$res;Ms=[math]::Round((Median $us)/1000,1);N=$us.Count}
  }
  $ms=@(); $res=$null
  for($i=0;$i -lt ($N+1);$i++){
    $out=Run-Out $rvm @("$d\r_$b.ir")
    if($i -eq 0){ $res=(($out -split "`n")[0]) } else {
      $m=[regex]::Match($out,'ms=(\d+)'); if($m.Success){ $ms += [int]$m.Groups[1].Value }
    }
  }
  $rows += [pscustomobject]@{Bench=$b;Impl='csc+rvm';Result=$res;Ms=[math]::Round((Median $ms),1);N=$ms.Count}
}
$rows | Format-Table -AutoSize
$rows | Export-Csv -NoTypeInformation -Encoding UTF8 "$d\bench_internal.csv"
