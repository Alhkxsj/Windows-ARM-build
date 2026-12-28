. "$PSScriptRoot\common.ps1"

Write-Section "5. Generate ARM64 UEFI Boot Files & Configure GZVM BCD"

$efiDrive       = $env:EFI_DRIVE
$winDrive       = $env:WIN_DRIVE
$locale         = if ($env:WIN_LOCALE) { $env:WIN_LOCALE } else { "en-US" }
$enableDebugBcd = ($env:ENABLE_DEBUG_BCD -eq "true")
$stripMode      = $env:STRIP_MODE

# FIX for Windows Server 2025 bcdboot 26100 bug:
# Pre-create S:\EFI\Boot and S:\EFI\Microsoft\Boot so BFSVC's EFI_EX copy
# never fails 60 times with ERROR_PATH_NOT_FOUND (0x3)!
New-Item -ItemType Directory -Force -Path "${efiDrive}:\EFI\Boot", "${efiDrive}:\EFI\Microsoft\Boot" | Out-Null

Write-Host "Running bcdboot ${winDrive}:\Windows /s ${efiDrive}: /f UEFI /l $locale /d /v ..."
$bcdOut = (& bcdboot.exe "${winDrive}:\Windows" /s "${efiDrive}:" /f UEFI /l "$locale" /d /v 2>&1) | Out-String
Write-Host $bcdOut.Trim()
if ($LASTEXITCODE -ne 0) {
  Write-Warning "bcdboot /d /l $locale returned $LASTEXITCODE; retrying without /d..."
  $bcdOut = (& bcdboot.exe "${winDrive}:\Windows" /s "${efiDrive}:" /f UEFI /l "$locale" /v 2>&1) | Out-String
  Write-Host $bcdOut.Trim()
  if ($LASTEXITCODE -ne 0) {
    throw "bcdboot failed with exit code $LASTEXITCODE"
  }
}
if ($bcdOut -match 'BFSVC Error:') {
  throw "bcdboot reported BFSVC Error(s) despite exit code 0! Inspect log above."
}

$efiBoot = "${efiDrive}:\EFI\Boot\bootaa64.efi"
$msBoot  = "${efiDrive}:\EFI\Microsoft\Boot\bootmgfw.efi"
$bcdPath = "${efiDrive}:\EFI\Microsoft\Boot\BCD"

foreach ($reqFile in @($efiBoot, $msBoot, $bcdPath)) {
  if (-not (Test-Path -LiteralPath $reqFile)) {
    throw "Missing required UEFI boot file: $reqFile"
  }
}

$h1 = (Get-FileHash -LiteralPath $efiBoot -Algorithm SHA256).Hash
$h2 = (Get-FileHash -LiteralPath $msBoot  -Algorithm SHA256).Hash
Write-Host ("Verified bootaa64.efi ({0}) and bootmgfw.efi ({1}) [match={2}]" -f $h1.Substring(0,12), $h2.Substring(0,12), ($h1 -eq $h2))

# Configure BCD for GZVM & headless recovery safety
& bcdedit.exe /store "$bcdPath" /set "{default}" bootstatuspolicy IgnoreAllFailures
if ($LASTEXITCODE -ne 0) { throw "Failed to set bootstatuspolicy IgnoreAllFailures." }

if ($stripMode -ne "standard") {
  Write-Host "Disabling WinRE recovery boot entry in BCD (Winre.wim removed in $stripMode mode)..."
  & bcdedit.exe /store "$bcdPath" /set "{default}" recoveryenabled No
  if ($LASTEXITCODE -ne 0) { throw "Failed to set recoveryenabled No." }
}

if ($enableDebugBcd) {
  Write-Host "Enabling /debug on in target disk BCD (required for GZVM Plan 1 dynamic SGI trampoline)..."
  & bcdedit.exe /store "$bcdPath" /set "{default}" debug on
  if ($LASTEXITCODE -ne 0) { throw "Failed to set debug on in target BCD." }
}

Write-Host "`nFinal Target BCD Configuration:"
& bcdedit.exe /store "$bcdPath" /enum "{default}"
if ($LASTEXITCODE -ne 0) { throw "Failed to enumerate target BCD." }
