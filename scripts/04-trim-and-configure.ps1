. "$PSScriptRoot\common.ps1"

Write-Section "4. Provisioned apps, registry and unattended setup"

$winDrive  = $env:WIN_DRIVE
$winRoot   = "${winDrive}:\"
$stripMode = $env:STRIP_MODE
$skipOobe  = ($env:SKIP_OOBE -eq "true")

$usedStart = Get-DriveUsedGB $winDrive
Write-Host ("Starting {0} used = {1:N2} GB | mode = {2}" -f $winRoot, $usedStart, $stripMode)

# 0) Detect installed OS locale (e.g. zh-CN / en-US)
$locale = "en-US"
try {
  $intlOut = (& "$env:DISM_EXE" /Image:"$winRoot" /Get-Intl 2>&1) | Out-String
  if ($intlOut -match 'Default system UI language\s*:\s*([A-Za-z0-9-]+)') {
    $locale = $Matches[1].Trim()
  }
} catch {
  Write-Warning "Failed to query OS locale via DISM; defaulting to en-US."
}
Write-Host "Detected offline OS UI locale: $locale"
Set-GithubEnv "WIN_LOCALE" $locale

# 1) Remove consumer bloat Appx provisioned packages
Write-Host "`n--- 4.1 Removing Bloat Appx Provisioned Packages ---"
$bloatPatterns = @(
  "Clipchamp.Clipchamp*",
  "Microsoft.549981C3F5F10*",
  "Microsoft.Bing*",
  "Microsoft.Clipchamp*",
  "Microsoft.Copilot*",
  "Microsoft.GamingApp*",
  "Microsoft.GetHelp*",
  "Microsoft.Getstarted*",
  "Microsoft.MicrosoftOfficeHub*",
  "Microsoft.MicrosoftSolitaireCollection*",
  "Microsoft.MixedReality*",
  "Microsoft.Office*",
  "Microsoft.OneDriveSync*",
  "Microsoft.OutlookForWindows*",
  "Microsoft.People*",
  "Microsoft.PowerAutomateDesktop*",
  "Microsoft.StartExperiencesApp*",
  "Microsoft.Todos*",
  "Microsoft.WidgetsPlatformRuntime*",
  "Microsoft.Windows.Ai*",
  "Microsoft.Windows.DevHome*",
  "Microsoft.Windows.Recall*",
  "Microsoft.WindowsCommunicationsApps*",
  "Microsoft.WindowsFeedbackHub*",
  "Microsoft.WindowsMaps*",
  "Microsoft.Xbox*",
  "Microsoft.YourPhone*",
  "Microsoft.ZuneMusic*",
  "Microsoft.ZuneVideo*",
  "MicrosoftCorporationII.MicrosoftFamily*",
  "MicrosoftCorporationII.QuickAssist*",
  "MicrosoftTeams*",
  "MSTeams*",
  "MicrosoftWindows.Client.WebExperience*",
  "MicrosoftWindows.CrossDevice*"
)
if ($stripMode -in @("core", "ultra-core")) {
  $bloatPatterns += @(
    "Microsoft.MicrosoftStickyNotes*",
    "Microsoft.WindowsAlarms*",
    "Microsoft.WindowsSoundRecorder*"
  )
}
if ($stripMode -eq "ultra-core") {
  $bloatPatterns += @(
    "Microsoft.WindowsCamera*",
    "Microsoft.Windows.Photos*",
    "Microsoft.Paint*",
    "Microsoft.ScreenSketch*"
  )
}

$removedAppx = 0
$remainingAppx = @()
try {
  $pkgs = @(Get-AppxProvisionedPackage -Path "$winRoot" -ErrorAction Stop)
  foreach ($pkg in $pkgs) {
    $matched = $false
    foreach ($pat in $bloatPatterns) {
      if ($pkg.DisplayName -like $pat) {
        Write-Host "  Removing Appx: $($pkg.PackageName)"
        try {
          Remove-AppxProvisionedPackage -Path "$winRoot" -PackageName $pkg.PackageName -ErrorAction Stop | Out-Null
          $removedAppx++
        } catch {
          $remainingAppx += $pkg.DisplayName
          Write-Warning "  Failed to remove Appx $($pkg.PackageName): $_"
        }
        $matched = $true
        break
      }
    }
    if (-not $matched) { $remainingAppx += $pkg.DisplayName }
  }
} catch {
  Write-Warning "Appx enumeration failed: $_"
}
Write-Host ("Appx removed: {0} | Remaining ({1}): {2}" -f $removedAppx, $remainingAppx.Count, ($remainingAppx -join ", "))
Write-Host ("After Appx cleanup {0} used = {1:N2} GB" -f $winRoot, (Get-DriveUsedGB $winDrive))

. "$PSScriptRoot\slim.ps1"
if ($stripMode -eq 'ultra-core') {
  Remove-SlimCapabilities $winRoot
  Write-Host ("After DISM: {0:N2} GiB used" -f (Get-DriveUsedGB $winDrive))
}

. "$PSScriptRoot\browser.ps1"
$browserLink = Add-OfflineBrowser -Root $winRoot -Locale $locale
Set-GithubEnv "WIN_BROWSER" ([IO.Path]::GetFileNameWithoutExtension($browserLink))
if ($stripMode -eq 'ultra-core') {
  Compress-BrowserPayload $winRoot
  Write-Host ("After browser LZX: {0:N2} GiB used" -f (Get-DriveUsedGB $winDrive))
}

Assert-ServicingReady $winRoot
Write-Host "Checking the offline component store..."
$health = Repair-WindowsImage -Path $winRoot -ScanHealth -ErrorAction Stop
if ($health.ImageHealthState -ne 'Healthy') {
  throw "Component store state: $($health.ImageHealthState). Check DISM and CBS logs."
}
# CBS loads the MOF advanced installer during pending transactions at boot.
# The component-specific directory is abbreviated in WinSxS on ARM64.
$store = Join-Path $winRoot 'Windows\WinSxS'
$mof = @(Get-ChildItem -LiteralPath $store -Directory -Filter 'arm64_microsoft-windows-*' |
  Where-Object { $_.Name -match 'servicingstack_|mof-onecoreadmin_' } |
  ForEach-Object { Get-Item -LiteralPath (Join-Path $_.FullName 'mofinstall.dll') -ErrorAction SilentlyContinue } |
  Where-Object { $_.Length -gt 0 })
if (!$mof.Count) { throw 'Missing ARM64 mofinstall.dll in WinSxS (CBS 0x8007007e)' }
foreach ($dll in $mof) { Write-Host "CBS MOF installer: $($dll.FullName)" }

$pins = @(
  @{ desktopAppLink = $browserLink }
  @{ desktopAppId = 'Microsoft.Windows.Explorer' }
  @{ packagedAppId = 'windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel' }
)
foreach ($app in 'Microsoft.WindowsCalculator','Microsoft.WindowsNotepad') {
  if ($app -in $remainingAppx) { $pins += @{ packagedAppId = "$($app)_8wekyb3d8bbwe!App" } }
}
$layout = @{ applyOnce = $true; pinnedList = $pins } | ConvertTo-Json -Compress -Depth 4
Write-Host "Initial Start layout: $layout"

Write-Host "Applying offline registry settings..."
$sysLoaded = $false
$softLoaded = $false
try {
  & reg.exe load HKLM\OFFLINE_SYS "${winRoot}Windows\System32\config\SYSTEM" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to load OFFLINE_SYS hive." }
  $sysLoaded = $true

  & reg.exe load HKLM\OFFLINE_SOFT "${winRoot}Windows\System32\config\SOFTWARE" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to load OFFLINE_SOFT hive." }
  $softLoaded = $true

  # The Windows 11 StartMenu.admx uses a DWORD switch and a separate JSON string.
  $base = 'HKEY_LOCAL_MACHINE\OFFLINE_SOFT\Policies\Microsoft'
  $start = "$base\Windows\Explorer"
  [Microsoft.Win32.Registry]::SetValue($start, 'ConfigureStartPinsJSON', $layout, 'ExpandString')
  [Microsoft.Win32.Registry]::SetValue($start, 'ConfigureStartPins', 1, 'DWord')
  [Microsoft.Win32.Registry]::SetValue("$base\Dsh", 'AllowNewsAndInterests', 0, 'DWord')
  if ($stripMode -eq 'ultra-core') {
    [Microsoft.Win32.Registry]::SetValue("$base\Windows\AppPrivacy", 'LetAppsRunInBackground', 2, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\OneDrive", 'PreventNetworkTrafficPreUserSignIn', 1, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\Windows\Windows Search", 'EnableDynamicContentInWSB', 0, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\Edge", 'StartupBoostEnabled', 0, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\Edge", 'BackgroundModeEnabled', 0, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\Edge", 'SleepingTabsEnabled', 1, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\Edge", 'SleepingTabsTimeout', 300, 'DWord')
    [Microsoft.Win32.Registry]::SetValue("$base\Edge", 'NewTabPageContentEnabled', 0, 'DWord')
  }

  # Power, memory, OOBE, telemetry and BitLocker
  & reg.exe add "HKLM\OFFLINE_SYS\ControlSet001\Control\Power" /v HibernateEnabled /t REG_DWORD /d 0 /f | Out-Null
  $initialMB = if ($stripMode -eq 'ultra-core') { 512 } else { 1024 }
  & reg.exe add "HKLM\OFFLINE_SYS\ControlSet001\Control\Session Manager\Memory Management" /v PagingFiles /t REG_MULTI_SZ /d "C:\pagefile.sys $initialMB 2048" /f | Out-Null
  if ($LASTEXITCODE) { throw 'Failed to configure the page file' }
  & reg.exe add "HKLM\OFFLINE_SYS\ControlSet001\Control\BitLocker" /v PreventDeviceEncryption /t REG_DWORD /d 1 /f | Out-Null

  & reg.exe add "HKLM\OFFLINE_SOFT\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Microsoft\Windows\CurrentVersion\OOBE" /v DisableOnlineAccountScreens /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows\OOBE" /v DisablePrivacyExperience /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows\DataCollection" /v AllowTelemetry /t REG_DWORD /d 0 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows\CloudContent" /v DisableWindowsConsumerFeatures /t REG_DWORD /d 1 /f | Out-Null
} finally {
  [gc]::Collect()
  [gc]::WaitForPendingFinalizers()
  Start-Sleep -Seconds 2
  if ($softLoaded) {
    & reg.exe unload HKLM\OFFLINE_SOFT | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to unload OFFLINE_SOFT hive." }
  }
  if ($sysLoaded) {
    & reg.exe unload HKLM\OFFLINE_SYS | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to unload OFFLINE_SYS hive." }
  }
}

if ($skipOobe) {
  Write-Host "`n--- Writing ARM64 Unattend.xml (locale: $locale) ---"
  $pantherDir = "${winRoot}Windows\Panther"
  New-Item -ItemType Directory -Force -Path $pantherDir | Out-Null
  $unattendXml = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <ComputerName>WIN11-ARM64</ComputerName>
      <RegisteredOwner>User</RegisteredOwner>
    </component>
    <component name="Microsoft-Windows-Deployment" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path>
        </RunSynchronousCommand>
      </RunSynchronous>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <InputLocale>$locale</InputLocale>
      <SystemLocale>$locale</SystemLocale>
      <UILanguage>$locale</UILanguage>
      <UserLocale>$locale</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <Name>User</Name>
            <DisplayName>User</DisplayName>
            <Group>Administrators</Group>
            <Password>
              <Value></Value>
              <PlainText>true</PlainText>
            </Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
      <AutoLogon>
        <Enabled>true</Enabled>
        <Username>User</Username>
        <LogonCount>9999</LogonCount>
        <Password>
          <Value></Value>
          <PlainText>true</PlainText>
        </Password>
      </AutoLogon>
    </component>
  </settings>
</unattend>
"@
  Set-Content -Path "$pantherDir\Unattend.xml" -Value $unattendXml -Encoding UTF8
  # Validate XML syntax immediately so malformed XML can never ship!
  [void][xml](Get-Content -LiteralPath "$pantherDir\Unattend.xml" -Raw)
  Write-Host "Validated $pantherDir\Unattend.xml."
}

# Write SetupComplete.cmd
$scriptsDir = "${winRoot}Windows\Setup\Scripts"
New-Item -ItemType Directory -Force -Path $scriptsDir | Out-Null
$setupComplete = @"
@echo off
powercfg /h off
"@
Set-Content -Path "$scriptsDir\SetupComplete.cmd" -Value $setupComplete -Encoding ASCII

$usedFinal = Get-DriveUsedGB $winDrive
Write-Host ("`nFinal {0} used after configuration = {1:N2} GB" -f $winRoot, $usedFinal)
Set-GithubEnv "USED_GB_FINAL" ("{0:N2}" -f $usedFinal)
Show-TopDirs -RootPath "$winRoot" -Depth 2 -Top 25
