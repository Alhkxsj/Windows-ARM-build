# Only opt-in desktop features, in dependency order. Preserve language basics,
# IMEs, codecs, the scripting engines and everything used by servicing.
function Get-SlimCapabilities($Capabilities) {
  $names = @(
    'App.StepsRecorder', 'Hello.Face.*', 'MathRecognizer',
    'Microsoft.Wallpapers.Extended', 'Print.Fax.Scan', 'Print.Management.Console',
    'Media.WindowsMediaPlayer', 'Language.Handwriting', 'Language.OCR',
    'Language.Speech', 'Language.TextToSpeech'
  )
  foreach ($name in $names) {
    $Capabilities | Where-Object { $_.State -eq 'Installed' -and $_.Name -like "$name~*" } |
      Select-Object -ExpandProperty Name
  }
}

function Assert-ServicingReady([string]$Root) {
  $pending = @(Get-WindowsPackage -Path $Root -ErrorAction Stop |
    Where-Object { $_.PackageState -in 'InstallPending','UninstallPending' })
  if ($pending.Count -or (Test-Path -LiteralPath (Join-Path $Root 'Windows\WinSxS\pending.xml'))) {
    throw "Unfinished offline servicing. Check pending.xml and CBS logs. Packages: $(($pending | Select-Object -ExpandProperty PackageName) -join ', ')"
  }
}

function Remove-SlimCapabilities([string]$Root) {
  Assert-ServicingReady $Root
  $selected = @(Get-SlimCapabilities (Get-WindowsCapability -Path $Root -ErrorAction Stop))
  foreach ($cap in $selected) {
    Write-Host "DISM removing optional capability: $cap"
    & "$env:DISM_EXE" /English "/Image:$Root" /Remove-Capability "/CapabilityName:$cap" /NoRestart | Out-Host
    if ($LASTEXITCODE) { throw "DISM failed or requires restart for $cap (exit $LASTEXITCODE)" }
  }
  Write-Host "Removed $($selected.Count) optional capabilities."
}

# Edge shares files with EdgeCore and WebView2. A link outside these trees
# could change compression on a protected component. Skip ambiguous results.
function Test-BrowserLinks([string]$Path) {
  $links = @(& fsutil.exe hardlink list $Path 2>$null)
  if ($LASTEXITCODE -or $links.Count -lt 2) { return $false }
  foreach ($link in $links) {
    if ($link -notmatch '^\\Program Files( \(x86\))?\\Microsoft\\(Edge|EdgeCore|EdgeWebView)\\' -or
        $link -match '\\(Installer|Update|Setup)\\') { return $false }
  }
  return $true
}

function Get-LzxCandidates([string]$Root) {
  # Never recurse through Windows, WindowsApps, driver stores or user profiles.
  foreach ($relative in 'Program Files (x86)\Microsoft\Edge\Application',
                        'Program Files\Microsoft\Edge\Application',
                        'Program Files\Mozilla Firefox') {
    $dir = $Root
    foreach ($segment in $relative.Split('\')) {
      $dir = Join-Path $dir $segment
      if (!(Test-Path -LiteralPath $dir -PathType Container) -or
          ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $dir = $null
        break
      }
    }
    if (!$dir) { continue }
    Get-ChildItem -LiteralPath $dir -File -Recurse -Force |
      Where-Object {
        $_.Length -ge 256KB -and $_.Extension -in '.pak','.dll','.dat','.bin','.ja' -and
        $_.FullName -notmatch '[\\/](Installer|Update|Setup)[\\/]' -and
        !($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        (!$_.LinkType -or ($_.LinkType -eq 'HardLink' -and (Test-BrowserLinks $_.FullName)))
      }
  }
}

function Compress-BrowserPayload([string]$Root) {
  Ensure-Win32DiskHelpers
  $files = @(Get-LzxCandidates $Root)
  $saved = 0L
  $count = 0
  foreach ($file in $files) {
    $path = $file.FullName
    $before = [Win32DiskHelper]::GetCompressedSize($path)
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    & compact.exe /C /EXE:LZX /F /A /Q $path | Out-Host
    if ($LASTEXITCODE) { throw "LZX failed for $path (exit $LASTEXITCODE)" }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hash) {
      throw "Content changed after LZX: $path"
    }
    $saved += $before - [Win32DiskHelper]::GetCompressedSize($path)
    $count++
  }
  Write-Host ("LZX: {0} verified files, {1:N1} MiB saved" -f $count, ($saved / 1MB))
  if (!$count) { Write-Warning 'No eligible browser files. Keeping CompactOS only.' }
}
