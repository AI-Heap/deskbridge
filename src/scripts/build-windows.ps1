$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$source = Join-Path $root 'client-windows'
$output = Join-Path $root 'dist-windows'
New-Item -ItemType Directory -Force $output | Out-Null
$framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$compiler = Join-Path $framework 'csc.exe'
if (!(Test-Path $compiler)) { throw 'A Windows x64 .NET Framework C# compiler is required.' }
$references = @('System.dll','System.Core.dll','System.Drawing.dll','System.Windows.Forms.dll','System.Security.dll','System.Web.Extensions.dll','System.IO.Compression.dll','Microsoft.CSharp.dll')
$buildArgs = @('/nologo','/target:winexe','/platform:x64','/optimize+','/warn:4','/codepage:65001','/utf8output',('/out:' + (Join-Path $output '@@stem@@Agent.exe')),('/win32manifest:' + (Join-Path $source 'app.manifest')),('/win32icon:' + (Join-Path $source '@@stem@@.ico')),('/resource:' + (Join-Path $root 'client\SigningCertificate.pem') + ',@@stem@@.UpdateCertificate'))
foreach ($reference in $references) { $buildArgs += '/reference:' + $reference }
foreach ($reference in @('WindowsBase.dll','UIAutomationClient.dll','UIAutomationTypes.dll')) { $buildArgs += '/reference:' + (Join-Path $framework ('WPF\' + $reference)) }
$buildArgs += @(Get-ChildItem $source -Filter '*.cs' | Sort-Object Name | ForEach-Object { $_.FullName })
& $compiler @buildArgs
if ($LASTEXITCODE -ne 0) { throw 'Windows compilation failed.' }
$files = @(Get-ChildItem $source -File) + @(Get-Item $PSCommandPath) + @(Get-Item (Join-Path $output '@@stem@@Agent.exe'))
$files | Get-FileHash -Algorithm SHA256 | Select-Object Path,Hash | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $output 'build-hashes.json')
Write-Output 'Windows development build compiled. NOT a signed/public installer.'
