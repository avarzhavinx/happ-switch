param([string]$OutputFile='Happ Switch.exe')
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$output=if([IO.Path]::IsPathRooted($OutputFile)){$OutputFile}else{Join-Path $root $OutputFile}
$outputDir=Split-Path $output -Parent
if($outputDir -and -not (Test-Path -LiteralPath $outputDir)){New-Item -ItemType Directory -Path $outputDir -Force | Out-Null}
$compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $compiler /nologo /target:winexe /platform:x64 /optimize+ /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll ('/win32manifest:'+(Join-Path $PSScriptRoot 'app.manifest')) ('/out:'+$output) (Join-Path $PSScriptRoot 'HappSwitch.cs') (Join-Path $PSScriptRoot 'OperationState.cs') (Join-Path $PSScriptRoot 'TorrentCleanup.cs') (Join-Path $PSScriptRoot 'TorrentRecent.cs')
if($LASTEXITCODE -ne 0){throw "Compilation failed for '$output'."}
