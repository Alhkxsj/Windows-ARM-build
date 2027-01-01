# The China-only ARM64 ISO may contain WebView2 without a browser.
function Add-OfflineBrowser([string]$Root, [string]$Locale) {
  $name = 'Microsoft Edge'
  $relative = @('Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
                'Program Files\Microsoft\Edge\Application\msedge.exe') |
    Where-Object { Test-Path -LiteralPath (Join-Path $Root $_) } | Select-Object -First 1
  if (!$relative) {
    $name = 'Firefox'
    $relative = 'Program Files\Mozilla Firefox\firefox.exe'
    $lang = if ($Locale -eq 'zh-CN') { 'zh-CN' } else { 'en-US' }
    $url = "https://download.mozilla.org/?product=firefox-latest-ssl&os=win64-aarch64&lang=$lang"
    $temp = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ([guid]::NewGuid().ToString()))
    try {
      $setup = Join-Path $temp.FullName 'firefox.exe'
      & curl.exe -fsSL --proto '=https' --retry 3 -o $setup $url
      if ($LASTEXITCODE) { throw 'Firefox download failed' }
      $sig = Get-AuthenticodeSignature -FilePath $setup
      if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'CN=Mozilla Corporation,') {
        throw "Invalid Firefox publisher or signature: $($sig.Status)"
      }
      # Extract the native application without executing the ARM64 setup on the x64 runner.
      & 7z.exe x -y "-o$($temp.FullName)" $setup 'core\*' | Out-Host
      if ($LASTEXITCODE) { throw 'Firefox extraction failed' }
      $core = Join-Path $temp.FullName 'core'
      foreach ($file in 'firefox.exe','xul.dll','omni.ja','browser\omni.ja','updater.exe') {
        if (!(Test-Path -LiteralPath (Join-Path $core $file))) { throw "Missing Firefox file: $file" }
      }
      $pe = [IO.File]::ReadAllBytes((Join-Path $core 'firefox.exe'))
      if ([BitConverter]::ToUInt16($pe, [BitConverter]::ToInt32($pe,60) + 4) -ne 0xAA64) {
        throw 'Expected native ARM64 Firefox'
      }
      $dest = Split-Path (Join-Path $Root $relative)
      Copy-Item -LiteralPath $core -Destination $dest -Recurse -ErrorAction Stop
    } finally {
      Remove-Item -LiteralPath $temp.FullName -Recurse -Force
    }
  }
  if (!(Test-Path -LiteralPath (Join-Path $Root $relative))) { throw "Missing $name executable" }
  $link = "Microsoft\Windows\Start Menu\Programs\$name.lnk"
  $path = Join-Path $Root "ProgramData\$link"
  $shell = New-Object -ComObject WScript.Shell
  $shortcut = $shell.CreateShortcut($path)
  $shortcut.TargetPath = "C:\$relative"
  $shortcut.WorkingDirectory = Split-Path "C:\$relative"
  $shortcut.Save()
  if ($shell.CreateShortcut($path).TargetPath -ne "C:\$relative") { throw 'Invalid browser shortcut' }
  Write-Host "Browser: $name ($relative)"
  return "%ALLUSERSPROFILE%\$link"
}
