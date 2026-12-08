[CmdletBinding()]
param(
 [Parameter(Mandatory)][string]$Fixture,
 [Parameter(Mandatory)][string]$OutputRoot,
 [Parameter(Mandatory)][string]$Java,
 [Parameter(Mandatory)][string]$RendererJar,
 [Parameter(Mandatory)][string]$WitnessJar,
 [Parameter(Mandatory)][string]$Cases,
 [switch]$Execute,[int]$TimeoutSeconds=180
)
$ErrorActionPreference='Stop'
$Fixture=(Resolve-Path -LiteralPath $Fixture).Path
$OutputRoot=(Resolve-Path -LiteralPath $OutputRoot).Path
$Java=(Resolve-Path -LiteralPath $Java).Path
$RendererJar=(Resolve-Path -LiteralPath $RendererJar).Path
$WitnessJar=(Resolve-Path -LiteralPath $WitnessJar).Path
$config=Get-Content -LiteralPath $Cases -Raw|ConvertFrom-Json
$rendererHash=(Get-FileHash -LiteralPath $RendererJar).Hash
$witnessHash=(Get-FileHash -LiteralPath $WitnessJar).Hash
$fixtureFiles=@('config','mods','natives','resourcepacks','saves','scene','options.txt')
if($Fixture.Equals($OutputRoot,[System.StringComparison]::OrdinalIgnoreCase)){throw 'Fixture and output must be separate'}
foreach($entry in $fixtureFiles){
 $path=Join-Path $Fixture $entry
 if(!(Test-Path -LiteralPath $path)){throw "Not a prepared fixture: $entry"}
 if((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Reparse point: $entry"}
}
if(Get-ChildItem -LiteralPath (Join-Path $Fixture 'saves') -Recurse -Attributes ReparsePoint -ErrorAction SilentlyContinue){
 throw 'Reparse point inside fixture saves'
}
foreach($case in $config){
 if($case.name -cnotmatch '^[a-z][a-z0-9-]{0,62}$'){throw 'Invalid case name'}
 if($case.metrics -cnotmatch '^(cpu|gpu)$' -or $case.bloom -cnotmatch '^(off|standard|convolution)$'){throw 'Invalid case flags'}
 if($case.frames -lt 3 -or $case.warmup -gt $case.frames-2 -or $case.width -lt 1 -or $case.height -lt 1){throw 'Invalid count or extent'}
 $dst=Join-Path $OutputRoot $case.name
 if(Test-Path -LiteralPath $dst){throw "Existing scratch untouched: $dst"}
 New-Item -ItemType Directory -Path $dst|Out-Null
 foreach($entry in $fixtureFiles){Copy-Item -LiteralPath (Join-Path $Fixture $entry) -Destination $dst -Recurse}
 Copy-Item -LiteralPath $RendererJar -Destination "$dst\mods\prism-primary-qa.jar" -Force
 Copy-Item -LiteralPath $WitnessJar -Destination "$dst\mods\prism-bloom-witness.jar" -Force
 "mode=$($case.bloom)"|Set-Content -LiteralPath "$dst\config\prismbounce-bloom.properties" -Encoding utf8NoBOM
 foreach($extra in @($case.sidecars)){
  if($null -eq $extra){continue}
  if($extra.name -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*\.(bin|pbm|mtl|pbe)$'){throw 'Invalid sidecar filename'}
  $target=Join-Path "$dst\scene" $extra.name
  if(Test-Path -LiteralPath $target){throw "Conflicting sidecar: $($extra.name)"}
  Copy-Item -LiteralPath $extra.source -Destination $target
  if($extra.hashBound){
   $ledger=Join-Path "$dst\scene" 'ray-layout.properties'
   if(Select-String -LiteralPath $ledger -SimpleMatch "sha256.$($extra.name)=" -Quiet){throw 'Repeated hash key'}
   $digest=(Get-FileHash -LiteralPath $target).Hash.ToLowerInvariant()
   "sha256.$($extra.name)=$digest"|Add-Content -LiteralPath $ledger -Encoding utf8NoBOM
  }
 }
 $oldF=$Fixture.Replace('\','/')
 $newF=$dst.Replace('\','/')
 $a=@((Get-Content -LiteralPath (Join-Path $Fixture 'java.args'))|ForEach-Object{$_.Replace($oldF,$newF)})
 for($i=0;$i -lt $a.Count;$i++){
  if($a[$i] -eq '"--width"'){$a[$i+1]='"'+$case.width+'"'}
  if($a[$i] -eq '"--height"'){$a[$i+1]='"'+$case.height+'"'}
 }
 $j=@("-Dprism.native.benchmark=$($case.metrics)","-Dprism.qa.frames=$($case.frames)")
 foreach($flag in @($case.jvm)){
  if($null -eq $flag){continue}
  if($flag -cnotmatch '^-Dprism\.[A-Za-z0-9_.-]+=[^"\r\n]+$'){throw 'Invalid PrismBounce JVM case arg'}
  if($flag -match '^-Dprism\.(native\.benchmark|qa\.frames|native\.scene)='){throw 'Launcher-owned property repeated'}
  $j+=('"'+$flag.Replace('\','\\')+'"')
 }
 ($j+$a)|Set-Content -LiteralPath "$dst\java.args" -Encoding utf8NoBOM
 $hashes=Get-ChildItem -LiteralPath "$dst\scene" -File|Sort-Object Name|ForEach-Object{@{name=$_.Name;sha256=(Get-FileHash -LiteralPath $_.FullName).Hash}}
 @{case=$case; renderer=$rendererHash; witness=$witnessHash; scene=$hashes}|ConvertTo-Json -Depth 7|
  Set-Content -LiteralPath "$dst\case-receipt.json" -Encoding utf8NoBOM
 if(!$Execute){Write-Output "Prepared $($case.name)";continue}
 $active=@(Get-CimInstance Win32_Process -Filter "Name='java.exe' OR Name='javaw.exe'"|
  Where-Object{!$_.CommandLine -or $_.CommandLine -notmatch 'org\.gradle\.'})
 if($active.Count){throw 'Another Java process active; left undisturbed'}
 $launchParams=@{FilePath=$Java;ArgumentList='@java.args';WorkingDirectory=$dst;WindowStyle='Hidden';RedirectStandardOutput="$dst\stdout.log";RedirectStandardError="$dst\stderr.log";PassThru=$true}
 $q=Start-Process @launchParams
 if(!$q.WaitForExit(1000*$TimeoutSeconds)){throw 'Test timed out; leave active process alone'}
 if($q.ExitCode){throw "Failed case $($case.name): $($q.ExitCode)"}
 if($case.mustLog -and !(Select-String -LiteralPath "$dst\stdout.log" -SimpleMatch $case.mustLog -Quiet)){throw "Missing effective mode for $($case.name): $($case.mustLog)"}
 $opts=@('--warmup',$case.warmup,'--min-samples',($case.frames-$case.warmup))
 foreach($stage in @($case.requiredGpuStages)){if($null -ne $stage){$opts+=@('--require-gpu',$stage)}}
 if($case.requireAsyncPublication){$opts+='--require-async-publication'}
 python -B (Join-Path $PSScriptRoot 'pbench.py') "$dst\stdout.log" @opts|Set-Content -LiteralPath "$dst\bench-summary.json" -Encoding utf8NoBOM
 if($LASTEXITCODE){throw "Invalid benchmark $($case.name)"}
}
