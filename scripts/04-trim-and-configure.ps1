. "$PSScriptRoot\common.ps1"

Write-Section "4. Offline Slimming, Registry Tuning, LZX Recompression & Unattend"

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
  "Microsoft.MicrosoftStickyNotes*",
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
  "Microsoft.WindowsAlarms*",
  "Microsoft.WindowsCommunicationsApps*",
  "Microsoft.WindowsFeedbackHub*",
  "Microsoft.WindowsMaps*",
  "Microsoft.WindowsSoundRecorder*",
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
if ($stripMode -eq "ultra-core") {
  $bloatPatterns += @(
    "Microsoft.WindowsStore*",
    "Microsoft.StorePurchaseApp*",
    "Microsoft.WindowsCamera*",
    "Microsoft.Windows.Photos*",
    "Microsoft.Paint*",
    "Microsoft.ScreenSketch*",
    "Microsoft.SecHealthUI*"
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

# 2) Remove VM-useless Windows Capabilities (Features on Demand: Speech/TTS/Handwriting/OCR/HelloFace/etc.)
Write-Host "`n--- 4.2 Removing Unused Windows Capabilities (FoD) ---"
$capPatterns = @(
  "App.StepsRecorder*",
  "App.Support.QuickAssist*",
  "Browser.InternetExplorer*",
  "Hello.Face*",
  "Language.Handwriting*",
  "Language.OCR*",
  "Language.Speech*",
  "Language.TextToSpeech*",
  "MathRecognizer*",
  "Microsoft.Wallpapers.Extended*",
  "OneCoreUAP.OneSync*",
  "Print.Fax.Scan*",
  "Print.Management.Console*",
  "VBSCRIPT*"
)
if ($stripMode -ne "standard") {
  $capPatterns += @(
    "Media.WindowsMediaPlayer*",
    "WMIC*"
  )
}
$removedCaps = 0
try {
  $installedCaps = @(Get-WindowsCapability -Path "$winRoot" -ErrorAction Stop | Where-Object { $_.State -eq 'Installed' })
  foreach ($cap in $installedCaps) {
    foreach ($pat in $capPatterns) {
      if ($cap.Name -like $pat) {
        Write-Host "  Removing Capability: $($cap.Name)"
        $capOut = (& "$env:DISM_EXE" /Image:"$winRoot" /Remove-Capability /CapabilityName:"$($cap.Name)" 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0) {
          $removedCaps++
        } else {
          Write-Warning "  Remove-Capability $($cap.Name) returned code $LASTEXITCODE`: $($capOut.Trim())"
        }
        break
      }
    }
  }
} catch {
  Write-Warning "Capability enumeration/removal failed (non-fatal): $_"
}
Write-Host ("Capabilities removed: {0} | {1} used = {2:N2} GB" -f $removedCaps, $winRoot, (Get-DriveUsedGB $winDrive))

# 3) Disable & remove only actually-enabled Optional Features
Write-Host "`n--- 4.3 Disabling Unused Optional Features ---"
$wantedDisable = @(
  "Printing-Foundation-Features",
  "Printing-PrintToPDFServices-Features",
  "Printing-XPSServices-Features",
  "WorkFolders-Client",
  "MSRDC-Infrastructure",
  "Recall"
)
if ($stripMode -ne "standard") {
  $wantedDisable += @("MediaPlayback", "WindowsMediaPlayer")
}
$disabledFeats = 0
try {
  $enabledFeats = @(Get-WindowsOptionalFeature -Path "$winRoot" -ErrorAction Stop | Where-Object { $_.State -eq 'Enabled' } | Select-Object -ExpandProperty FeatureName)
  foreach ($feat in $wantedDisable) {
    if ($enabledFeats -contains $feat) {
      Write-Host "  Disabling & removing feature: $feat"
      $featOut = (& "$env:DISM_EXE" /Image:"$winRoot" /Disable-Feature /FeatureName:"$feat" /Remove 2>&1) | Out-String
      if ($LASTEXITCODE -eq 0) {
        $disabledFeats++
      } else {
        Write-Warning "  Disable-Feature $feat returned code $LASTEXITCODE`: $($featOut.Trim())"
      }
    }
  }
} catch {
  Write-Warning "Optional feature cleanup failed (non-fatal): $_"
}
Write-Host ("Optional features disabled: {0} | {1} used = {2:N2} GB" -f $disabledFeats, $winRoot, (Get-DriveUsedGB $winDrive))

# 4) Official DISM Component Store Cleanup (/StartComponentCleanup /ResetBase)
Write-Host "`n--- 4.4 Running DISM Component Store Cleanup ---"
$cleanupOut = (& "$env:DISM_EXE" /Image:"$winRoot" /Cleanup-Image /StartComponentCleanup /ResetBase 2>&1) | Out-String
if ($LASTEXITCODE -eq 0) {
  Write-Host "DISM StartComponentCleanup /ResetBase succeeded."
} else {
  Write-Warning "DISM StartComponentCleanup /ResetBase returned code $LASTEXITCODE (common on some cross-arch builds); output:`n$($cleanupOut.Trim())"
}
Write-Host ("After DISM cleanup {0} used = {1:N2} GB" -f $winRoot, (Get-DriveUsedGB $winDrive))

# 5) Offline Registry Optimizations (with guaranteed finally unload)
Write-Host "`n--- 4.5 Applying Offline Registry Optimizations ---"
function Disable-OfflineService {
  param([string]$ServiceName)
  $key = "HKLM\OFFLINE_SYS\ControlSet001\Services\$ServiceName"
  & reg.exe query "$key" 2>$null | Out-Null
  if ($LASTEXITCODE -eq 0) {
    & reg.exe add "$key" /v Start /t REG_DWORD /d 4 /f 2>$null | Out-Null
  }
}

$sysLoaded = $false
$softLoaded = $false
try {
  & reg.exe load HKLM\OFFLINE_SYS "${winRoot}Windows\System32\config\SYSTEM" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to load OFFLINE_SYS hive." }
  $sysLoaded = $true

  & reg.exe load HKLM\OFFLINE_SOFT "${winRoot}Windows\System32\config\SOFTWARE" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to load OFFLINE_SOFT hive." }
  $softLoaded = $true

  # Power, memory, OOBE, telemetry, BitLocker, reserved storage, anti-bloat reinstall
  & reg.exe add "HKLM\OFFLINE_SYS\ControlSet001\Control\Power" /v HibernateEnabled /t REG_DWORD /d 0 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SYS\ControlSet001\Control\Session Manager\Memory Management" /v PagingFiles /t REG_MULTI_SZ /d "C:\pagefile.sys 1024 2048" /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SYS\ControlSet001\Control\BitLocker" /v PreventDeviceEncryption /t REG_DWORD /d 1 /f | Out-Null

  & reg.exe add "HKLM\OFFLINE_SOFT\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Microsoft\Windows\CurrentVersion\OOBE" /v DisableOnlineAccountScreens /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows\OOBE" /v DisablePrivacyExperience /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows\DataCollection" /v AllowTelemetry /t REG_DWORD /d 0 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows\CloudContent" /v DisableWindowsConsumerFeatures /t REG_DWORD /d 1 /f | Out-Null
  & reg.exe add "HKLM\OFFLINE_SOFT\Microsoft\Windows\CurrentVersion\ReserveManager" /v ShippedWithReserves /t REG_DWORD /d 0 /f | Out-Null

  foreach ($svc in @("SysMain", "WSearch", "DiagTrack", "Spooler", "MapsBroker", "WerSvc", "DoSvc")) {
    Disable-OfflineService $svc
  }

  if ($stripMode -eq "core" -or $stripMode -eq "ultra-core") {
    Write-Host "Disabling Windows Update & Defender services (mode: $stripMode)..."
    foreach ($svc in @(
      "wuauserv", "UsoSvc", "WaaSMedicSvc",
      "WinDefend", "WdFilter", "WdNisSvc", "WdBoot",
      "MDCoreSvc", "Sense", "SecurityHealthService"
    )) {
      Disable-OfflineService $svc
    }
    & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows Defender" /v DisableAntiSpyware /t REG_DWORD /d 1 /f | Out-Null
    & reg.exe add "HKLM\OFFLINE_SOFT\Policies\Microsoft\Windows Defender\Real-Time Protection" /v DisableRealtimeMonitoring /t REG_DWORD /d 1 /f | Out-Null
  }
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

# 6) Safe File, DriverStore, and Hardlink-Aware WinSxS Trimming
Write-Host "`n--- 4.6 File & Component Trimming (mode: $stripMode) ---"

# Always clean temp/log contents WITHOUT deleting the root directories themselves
Clear-DirectoryContents "${winRoot}Windows\Temp"
Clear-DirectoryContents "${winRoot}Windows\Logs"
Clear-DirectoryContents "${winRoot}Windows\SoftwareDistribution\Download"

# Always remove OneDrive offline installers (both System32 and SysWOW64)
Force-RemoveTree "${winRoot}Windows\System32\OneDriveSetup.exe"
Force-RemoveTree "${winRoot}Windows\SysWOW64\OneDriveSetup.exe"

if ($stripMode -eq "core" -or $stripMode -eq "ultra-core") {
  $coreTargets = @(
    "${winRoot}Windows\System32\Recovery\Winre.wim",
    "${winRoot}Program Files (x86)\Microsoft\Edge",
    "${winRoot}Program Files (x86)\Microsoft\EdgeCore",
    "${winRoot}Program Files (x86)\Microsoft\EdgeUpdate",
    "${winRoot}ProgramData\Microsoft\Windows Defender",
    "${winRoot}Windows\Speech",
    "${winRoot}Windows\Speech_OneCore",
    "${winRoot}Windows\Help",
    "${winRoot}Windows\Web\4K",
    "${winRoot}Windows\Web\Screen",
    "${winRoot}Windows\Web\Wallpaper\Theme1",
    "${winRoot}Windows\Web\Wallpaper\Theme2",
    "${winRoot}Windows\Web\Wallpaper\ThemeA",
    "${winRoot}Windows\Web\Wallpaper\ThemeB",
    "${winRoot}Windows\Web\Wallpaper\ThemeC",
    "${winRoot}Windows\Web\Wallpaper\ThemeD",
    "${winRoot}Windows\System32\migwiz",
    "${winRoot}Windows\System32\Migration"
  )
  # Remove unused East Asian IME dictionaries while keeping the OS locale's IME
  if ($locale -notlike "zh-CN*") { $coreTargets += "${winRoot}Windows\IME\IMESC" }
  if ($locale -notlike "zh-TW*" -and $locale -notlike "zh-HK*") { $coreTargets += "${winRoot}Windows\IME\IMETC" }
  if ($locale -notlike "ja-*") { $coreTargets += "${winRoot}Windows\IME\IMEJP" }
  if ($locale -notlike "ko-*") { $coreTargets += "${winRoot}Windows\IME\IMEKR" }

  foreach ($p in $coreTargets) { Force-RemoveTree $p }
  # Clear contents of WinSxS\Backup without deleting the folder itself (WinSxS root is TrustedInstaller-owned)
  Clear-DirectoryContents "${winRoot}Windows\WinSxS\Backup"
}

if ($stripMode -eq "ultra-core") {
  Write-Host "Applying ultra-core trim (EdgeWebView, Defender bin, unused hardware drivers, hardlink-safe WinSxS)..."
  foreach ($p in @(
    "${winRoot}Program Files (x86)\Microsoft\EdgeWebView",
    "${winRoot}Program Files\Windows Defender",
    "${winRoot}Program Files\Windows Defender Advanced Threat Protection",
    "${winRoot}Windows\System32\F12"
  )) {
    Force-RemoveTree $p
  }

  # Remove non-essential SystemApps (strictly keep Client.CBS / ShellExperienceHost / StartMenu / Search)
  $sysAppsDir = "${winRoot}Windows\SystemApps"
  if (Test-Path $sysAppsDir) {
    foreach ($pat in @("Microsoft.Windows.PeopleExperienceHost*", "Microsoft.Windows.ParentalControls*", "Microsoft.ECApp*", "Microsoft.Windows.AppRep.ChxApp*")) {
      Get-ChildItem -Path $sysAppsDir -Directory -Filter $pat -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "  Removing SystemApp: $($_.Name)"
        Force-RemoveTree $_.FullName
      }
    }
  }

  # Safe DriverStore trim: remove ONLY unused physical peripheral/SoC/GPU drivers,
  # NEVER touching nvme/stornvme/virtio/vio/netkvm/storage/PCI/ACPI/USB/HID/display!
  $drvRepo = "${winRoot}Windows\System32\DriverStore\FileRepository"
  if (Test-Path $drvRepo) {
    $protectRegex = '^(nvme|stornvme|nvdimm|vio|virtio|netkvm|balloon|pvpanic|disk|vol|pci|acpi|usb|hid|kbd|mou|basic|display|vmbus|ehstor|spaceport|hal|cpu|arm)'
    $removePatterns = @("prn*", "scan*", "wia*", "fax*", "mdm*", "qcom*", "qc*", "adreno*", "wcn*", "nv_disp*", "nvlddmkm*", "ati*", "amdkmd*", "iigd*", "igdlh*")
    $removedDrvDirs = 0
    foreach ($pat in $removePatterns) {
      Get-ChildItem -Path $drvRepo -Directory -Filter $pat -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Name -notmatch $protectRegex) {
          Force-RemoveTree $_.FullName
          $removedDrvDirs++
        }
      }
    }
    Write-Host "  Removed $removedDrvDirs unused physical peripheral/SoC driver packages from DriverStore."
  }

  # Hardlink-aware WinSxS cleanup:
  # - Preserves ALL SxS runtime/policy/servicing/control/CRT/CLR directories intact
  # - Preserves ALL files with HardLinkCount > 1 (deleting hardlinks frees 0 bytes!)
  # - Deletes ONLY unreferenced (HardLinkCount == 1) dead backup payloads outside the keep list
  $winsxsDir = "${winRoot}Windows\WinSxS"
  if (Test-Path $winsxsDir) {
    # Non-recursive ownership on WinSxS root (~0.01s) so emptied child directories can be removed cleanly
    & takeown.exe /f "$winsxsDir" 2>$null | Out-Null
    & icacls.exe "$winsxsDir" /grant "*S-1-5-32-544:(F)" /q 2>$null | Out-Null

    Ensure-Win32DiskHelpers
    $keepDirRegex = '^(Catalogs|FileMaps|Fusion|Manifests|Temp|Backup)$|servicingstack|common-controls|c\.\.-controls|gdiplus|isolationautomation|systemcompatible|microsoft\.vc|microsoft\.crt|policy\.|netfx|mscorlib|clr|windows\.storage'

    $deletedFiles = 0
    $keptHardlinks = 0
    $freedBytes = [int64]0

    $subDirs = @(Get-ChildItem -LiteralPath $winsxsDir -Directory -ErrorAction SilentlyContinue)
    foreach ($sd in $subDirs) {
      if ($sd.Name -match $keepDirRegex) { continue }
      $files = @(Get-ChildItem -LiteralPath $sd.FullName -File -Recurse -Force -ErrorAction SilentlyContinue)
      $candidates = New-Object System.Collections.Generic.List[object]
      foreach ($f in $files) {
        $links = [Win32DiskHelper]::GetHardLinkCount($f.FullName)
        if ($links -eq 1) {
          $candidates.Add($f)
        } else {
          $keptHardlinks++
        }
      }
      if ($candidates.Count -eq 0) { continue }

      # Take ownership ONLY on subdirectories that actually have unreferenced files to delete
      & takeown.exe /f "$($sd.FullName)" /r /d y 2>$null | Out-Null
      & icacls.exe "$($sd.FullName)" /grant "*S-1-5-32-544:(F)" /t /c /q 2>$null | Out-Null

      foreach ($f in $candidates) {
        $sz = [Win32DiskHelper]::GetCompressedSize($f.FullName)
        try {
          Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
          $deletedFiles++
          $freedBytes += $sz
        } catch { }
      }
      $left = @(Get-ChildItem -LiteralPath $sd.FullName -Force -Recurse -ErrorAction SilentlyContinue)
      if ($left.Count -eq 0) {
        Remove-Item -LiteralPath $sd.FullName -Recurse -Force -ErrorAction SilentlyContinue
      }
    }
    Write-Host ("  WinSxS hardlink-safe trim: deleted {0} unreferenced files ({1:N1} MB on-disk), preserved {2} active hardlinks." -f $deletedFiles, ($freedBytes / 1MB), $keptHardlinks)
  }
}

$usedAfterTrim = Get-DriveUsedGB $winDrive
Write-Host ("After file/component trim {0} used = {1:N2} GB (saved {2:N2} GB vs post-apply)" -f $winRoot, $usedAfterTrim, ($usedStart - $usedAfterTrim))

# 7) Upgrade WOF CompactOS compression from XPRESS4K -> LZX on non-boot-critical trees (~0.9 GB extra savings!)
Write-Host "`n--- 4.7 Upgrading WOF CompactOS to LZX (Boot-Safe) ---"
# Compress WinSxS first (covers hardlinked System32/SysWOW64 payloads without racing)
if (Test-Path -LiteralPath "${winRoot}Windows\WinSxS") {
  $sum = (& compact.exe /c /s:"${winRoot}Windows\WinSxS" /a /i /f /exe:lzx /q 2>&1) | Select-Object -Last 3 | Out-String
  Write-Host ("  LZX {0} -> {1}" -f "${winRoot}Windows\WinSxS", ($sum.Trim() -replace '\s+', ' '))
}

# Compress disjoint subtrees in parallel across runner vCPUs
$parallelLzxDirs = @(
  "${winRoot}Windows\SystemApps",
  "${winRoot}Windows\Microsoft.NET",
  "${winRoot}Windows\Fonts",
  "${winRoot}Windows\SystemResources",
  "${winRoot}Windows\InputMethod",
  "${winRoot}Windows\IME",
  "${winRoot}Windows\assembly",
  "${winRoot}Windows\System32\DriverStore",
  "${winRoot}Windows\System32\wbem",
  "${winRoot}Windows\System32\WindowsPowerShell",
  "${winRoot}Windows\System32\downlevel",
  "${winRoot}Windows\System32\oobe",
  "${winRoot}Windows\System32\catroot",
  "${winRoot}Program Files",
  "${winRoot}Program Files (x86)",
  "${winRoot}ProgramData"
) | Where-Object { Test-Path -LiteralPath $_ }

$parallelLzxDirs | ForEach-Object -Parallel {
  $d = $_
  $summary = (& compact.exe /c /s:"$d" /a /i /f /exe:lzx /q 2>&1) | Select-Object -Last 3 | Out-String
  Write-Host ("  LZX {0} -> {1}" -f $d, ($summary.Trim() -replace '\s+', ' '))
} -ThrottleLimit 4

# Compress remaining SysWOW64 / System32 files not already LZX-compressed via WinSxS hardlinks
if (Test-Path -LiteralPath "${winRoot}Windows\SysWOW64") {
  $swSum = (& compact.exe /c /s:"${winRoot}Windows\SysWOW64" /a /i /f /exe:lzx /q 2>&1) | Select-Object -Last 3 | Out-String
  Write-Host ("  LZX {0} -> {1}" -f "${winRoot}Windows\SysWOW64", ($swSum.Trim() -replace '\s+', ' '))
}
$s32Sum = (& compact.exe /c /a /i /f /exe:lzx /q "${winRoot}Windows\System32\*.dll" "${winRoot}Windows\System32\*.exe" 2>&1) | Select-Object -Last 3 | Out-String
Write-Host ("  LZX System32 top-level -> {0}" -f ($s32Sum.Trim() -replace '\s+', ' '))

# Guarantee early-boot files & registry hives & VirtIO storage drivers are UNCOMPRESSED (100% boot-safe before wof.sys)
Write-Host "  Ensuring early-boot binaries, hives, and storage drivers are uncompressed..."
$bootUncompressDirs = @(
  "${winRoot}Windows\Boot",
  "${winRoot}Windows\System32\config"
)
foreach ($bd in $bootUncompressDirs) {
  if (Test-Path $bd) {
    & compact.exe /u /s:"$bd" /a /i /f /q | Out-Null
  }
}
$bootCriticalFiles = @(
  "${winRoot}Windows\System32\winload.efi",
  "${winRoot}Windows\System32\winresume.efi",
  "${winRoot}Windows\System32\ntoskrnl.exe",
  "${winRoot}Windows\System32\hal.dll",
  "${winRoot}Windows\System32\ci.dll",
  "${winRoot}Windows\System32\kd*.dll",
  "${winRoot}Windows\System32\bootvid.dll",
  "${winRoot}Windows\System32\pshed.dll",
  "${winRoot}Windows\System32\mcupdate*.dll",
  "${winRoot}Windows\System32\drivers\Wof.sys",
  "${winRoot}Windows\System32\drivers\ntfs.sys",
  "${winRoot}Windows\System32\drivers\clfs.sys",
  "${winRoot}Windows\System32\drivers\cng.sys",
  "${winRoot}Windows\System32\drivers\ksecdd.sys",
  "${winRoot}Windows\System32\drivers\tm.sys",
  "${winRoot}Windows\System32\drivers\pci.sys",
  "${winRoot}Windows\System32\drivers\acpi.sys",
  "${winRoot}Windows\System32\drivers\acpiex.sys",
  "${winRoot}Windows\System32\drivers\storport.sys",
  "${winRoot}Windows\System32\drivers\Wdf01000.sys",
  "${winRoot}Windows\System32\drivers\WdfLdr.sys",
  "${winRoot}Windows\System32\drivers\viostor.sys",
  "${winRoot}Windows\System32\drivers\vioscsi.sys"
)
foreach ($bf in $bootCriticalFiles) {
  if (Test-Path $bf) {
    & compact.exe /u /a /i /f /q "$bf" | Out-Null
  }
}

$usedAfterLzx = Get-DriveUsedGB $winDrive
Write-Host ("After WOF LZX recompression {0} used = {1:N2} GB (LZX saved {2:N2} GB)" -f $winRoot, $usedAfterLzx, ($usedAfterTrim - $usedAfterLzx))

# 8) Write complete ARM64 Unattend.xml (specialize + oobeSystem with auto-detected locale)
if ($skipOobe) {
  Write-Host "`n--- 4.8 Writing ARM64 Unattend.xml (locale: $locale) ---"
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

# 9) Write SetupComplete.cmd
$scriptsDir = "${winRoot}Windows\Setup\Scripts"
New-Item -ItemType Directory -Force -Path $scriptsDir | Out-Null
$setupComplete = @"
@echo off
powercfg /h off
"@
Set-Content -Path "$scriptsDir\SetupComplete.cmd" -Value $setupComplete -Encoding ASCII

$usedFinal = Get-DriveUsedGB $winDrive
Write-Host ("`nFinal {0} used after slimming + LZX = {1:N2} GB" -f $winRoot, $usedFinal)
Set-GithubEnv "USED_GB_FINAL" ("{0:N2}" -f $usedFinal)
Show-TopDirs -RootPath "$winRoot" -Depth 2 -Top 25
