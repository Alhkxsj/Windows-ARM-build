$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../scripts/slim.ps1"

$sample = @(
  'Language.Basic~~~zh-CN~0.0.1.0','Language.TextToSpeech~~~zh-CN~0.0.1.0',
  'Language.Speech~~~zh-CN~0.0.1.0','Language.SpeechExtra~~~en-US~0.0.1.0',
  'VBSCRIPT~~~~','Microsoft.Windows.PowerShell.ISE~~~~0.0.1.0','Hello.Face.20134~~~~0.0.1.0'
)
$caps = @($sample | ForEach-Object { [pscustomobject]@{ Name = $_; State = 'Installed' } })
$caps += [pscustomobject]@{ Name = 'MathRecognizer~~~~0.0.1.0'; State = 'NotPresent' }
$expected = $sample[6,2,1] -join ','
if (((Get-SlimCapabilities $caps) -join ',') -ne $expected) { throw 'Wrong DISM selection or dependency order' }

function fsutil.exe { $script:LASTEXITCODE = 0; $script:links }
$links = @('\Program Files (x86)\Microsoft\Edge\Application\1\a.dll','\Program Files (x86)\Microsoft\EdgeCore\1\a.dll')
if (!(Test-BrowserLinks 'example')) { throw 'Expected browser-only links' }
$links += '\Windows\WinSxS\example\a.dll'
if (Test-BrowserLinks 'example') { throw 'Unexpected system link' }

function Get-WindowsPackage { return @() }
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
  $app = 'Program Files (x86)/Microsoft/Edge/Application'
  foreach ($name in "$app/1/resources.pak","$app/1/msedge.exe","$app/Installer/foo.dll",
                    'Windows/System32/foo.dll','Windows/WinSxS/foo.dll','Program Files/Other/foo.dll') {
    $path = Join-Path $root $name
    [void][IO.Directory]::CreateDirectory((Split-Path $path))
    [IO.File]::WriteAllBytes($path, [byte[]]::new(300KB))
  }
  $files = @(Get-LzxCandidates $root)
  if ($files.Count -ne 1 -or $files[0].Name -ne 'resources.pak') { throw 'Unexpected LZX selection' }
  Assert-ServicingReady $root
  Set-Content (Join-Path $root 'Windows/WinSxS/pending.xml') 'pending'
  try { Assert-ServicingReady $root; throw 'Missing pending.xml guard' }
  catch { if ($_.Exception.Message -notlike 'Unfinished offline servicing*') { throw } }
} finally {
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse }
}
Write-Host 'Slim policy checks passed.'
