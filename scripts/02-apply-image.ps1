. "$PSScriptRoot\common.ps1"

Write-Section "2. Acquire Source Image, Partition VHDX, and CompactOS Apply"

$cachedWim   = "C:\work\cache\source-single.wim"
$isoPath     = "C:\work\source.iso"
$isoTmpPath  = "C:\work\source.iso.tmp"
$cacheSource = ($env:CACHE_SOURCE_IMAGE -eq "true")
$cacheHit    = ($env:SOURCE_CACHE_HIT -eq "true")

$srcImage    = ""
$targetIndex = 1
$isoMounted  = $false

try {
  if (Test-Path -LiteralPath $cachedWim) {
    $wimSizeGB = (Get-Item -LiteralPath $cachedWim).Length / 1GB
    if ($wimSizeGB -lt 1.0) {
      throw "Cached WIM at $cachedWim is suspiciously small ($wimSizeGB GB)."
    }
    Write-Host ("Source cache hit: using cached single-edition WIM ({0:N2} GB) at {1}" -f $wimSizeGB, $cachedWim)
    $srcImage = $cachedWim
    $targetIndex = 1
    $imgInfo = Get-WindowsImage -ImagePath $srcImage -Index 1
    Write-Host ("Cached edition: {0} (Version {1}, {2:N2} GB uncompressed)" -f $imgInfo.ImageName, $imgInfo.Version, ($imgInfo.ImageSize / 1GB))
    Set-GithubEnv "WIN_EDITION_NAME" $imgInfo.ImageName
    Set-GithubEnv "WIN_OS_VERSION" "$($imgInfo.Version)"
  } else {
    $url = if ($env:ISO_URL) { $env:ISO_URL.Trim() } else { "" }
    if ([string]::IsNullOrWhiteSpace($url) -or $url -notmatch '^https?://') {
      throw "Source cache missed and iso_url is empty or invalid ('$url'). Provide a valid Windows 11 ARM64 ISO URL."
    }

    Write-Host "Downloading official Windows 11 ARM64 ISO..."
    & curl.exe -L --fail --retry 3 --retry-delay 5 --connect-timeout 30 --no-progress-meter -o "$isoTmpPath" "$url"
    if ($LASTEXITCODE -ne 0) {
      throw "curl.exe failed to download ISO (exit code $LASTEXITCODE). Check if the Microsoft download link has expired."
    }

    $isoBytes = (Get-Item -LiteralPath $isoTmpPath).Length
    $isoSizeGB = $isoBytes / 1GB
    Write-Host ("Downloaded ISO size: {0:N2} GB ({1} bytes)" -f $isoSizeGB, $isoBytes)
    if ($isoBytes -lt 1GB) {
      $preview = Get-Content -LiteralPath $isoTmpPath -TotalCount 5 -ErrorAction SilentlyContinue | Out-String
      throw "Downloaded file is smaller than 1 GB ($isoSizeGB GB) — likely an HTML error page or expired link. Preview: $preview"
    }
    Move-Item -LiteralPath $isoTmpPath -Destination $isoPath -Force

    $mountResult = Mount-DiskImage -ImagePath $isoPath -PassThru
    $isoMounted = $true
    Start-Sleep -Seconds 2
    $driveLetter = ($mountResult | Get-Volume | Select-Object -First 1).DriveLetter
    if (-not $driveLetter) { throw "Failed to get drive letter for mounted source ISO." }
    Write-Host "Mounted source ISO at ${driveLetter}:\"

    $wimPath = "${driveLetter}:\sources\install.wim"
    $esdPath = "${driveLetter}:\sources\install.esd"
    $srcImage = if (Test-Path $wimPath) { $wimPath } elseif (Test-Path $esdPath) { $esdPath } else { throw "No install.wim or install.esd found in ISO." }

    $images = @(Get-WindowsImage -ImagePath $srcImage)
    Write-Host "Available editions in ${srcImage}:"
    foreach ($img in $images) {
      Write-Host ("  Index {0}: {1} ({2:N2} GB)" -f $img.ImageIndex, $img.ImageName, ($img.ImageSize / 1GB))
    }

    $req = if ($env:IMAGE_INDEX) { $env:IMAGE_INDEX.Trim() } else { "auto" }
    if ($req -eq "" -or $req -ieq "auto" -or $req -ieq "pro") {
      if ($images.Count -eq 1) {
        $targetIndex = $images[0].ImageIndex
      } else {
        $pro = $images | Where-Object { $_.ImageName -match "(Pro$|专业版$|專業版$)" } | Select-Object -First 1
        if (-not $pro) {
          $pro = $images | Where-Object { $_.ImageName -match "(Pro|专业|專業)" -and $_.ImageName -notmatch "(Education|Workstation|教育|工作站)" } | Select-Object -First 1
        }
        $targetIndex = if ($pro) { $pro.ImageIndex } else { ($images | Select-Object -Last 1).ImageIndex }
      }
    } elseif ($req -match "^\d+$") {
      $parsed = [int]$req
      $matched = $images | Where-Object { $_.ImageIndex -eq $parsed } | Select-Object -First 1
      if ($matched) {
        $targetIndex = $parsed
      } else {
        throw "Requested image_index $parsed does not exist in ISO (valid: 1..$($images.Count))."
      }
    } else {
      throw "Invalid image_index '$req'. Use 'auto' or a positive integer."
    }

    $chosen = Get-WindowsImage -ImagePath $srcImage -Index $targetIndex
    Write-Host ("Selected Index {0}: {1} (Version {2})" -f $targetIndex, $chosen.ImageName, $chosen.Version)
    Set-GithubEnv "WIN_EDITION_NAME" $chosen.ImageName
    Set-GithubEnv "WIN_OS_VERSION" "$($chosen.Version)"
  }

  # Allocate free drive letters (prefer S for EFI, W for Windows)
  $efiDrive = Get-FreeDriveLetter -Preferred @('S')
  $winDrive = Get-FreeDriveLetter -Preferred @('W')
  if ($efiDrive -eq $winDrive) { throw "Failed to assign distinct drive letters." }
  Write-Host "Assigned drive letters: EFI=${efiDrive}: Windows=${winDrive}:"
  Set-GithubEnv "EFI_DRIVE" $efiDrive
  Set-GithubEnv "WIN_DRIVE" $winDrive

  # Validate disk_size_gb
  $diskSizeGB = [int]$env:DISK_SIZE_GB
  if ($diskSizeGB -lt 16 -or $diskSizeGB -gt 512) {
    throw "disk_size_gb must be between 16 and 512 (got $diskSizeGB)."
  }
  $diskSizeMB = $diskSizeGB * 1024
  $vhdxPath = "C:\work\win11-arm64.vhdx"
  Set-GithubEnv "VHDX_PATH" $vhdxPath

  # Strategy: create NTFS partition at 18 GB initially when disk_size_gb >= 22,
  # so all NTFS metadata ($MFTMirr/$Bitmap) stays below 18 GB during apply+trim+zero,
  # then extend to full disk_size_gb at the end (upper half stays 100% sparse zeros!).
  $partLine = if ($diskSizeGB -ge 22) {
    Write-Host "Using two-phase partition sizing: 18 GB initial working partition -> extend to ${diskSizeGB} GB after trim/zero."
    "create partition primary size=18432"
  } else {
    "create partition primary"
  }

  $dpScript = @"
create vdisk file="$vhdxPath" maximum=$diskSizeMB type=expandable
select vdisk file="$vhdxPath"
attach vdisk
convert gpt
create partition efi size=200
format quick fs=fat32 label="EFI"
assign letter=$efiDrive
create partition msr size=16
$partLine
format quick fs=ntfs label="Windows"
assign letter=$winDrive
exit
"@
  Set-Content -Path "C:\work\diskpart_create.txt" -Value $dpScript -Encoding ASCII
  & diskpart.exe /s "C:\work\diskpart_create.txt"
  if ($LASTEXITCODE -ne 0) { throw "diskpart failed to create/partition VHDX (code $LASTEXITCODE)." }

  # Safely load and attach WOF minifilter (handle "already attached" without failing!)
  Write-Host "Ensuring Wof minifilter is attached to ${winDrive}:..."
  & fltmc.exe load Wof 2>$null | Out-Null
  $wofInstances = (& fltmc.exe instances -v "${winDrive}:" 2>&1) | Out-String
  if ($wofInstances -notmatch '(?m)^Wof\b') {
    $attachOut = (& fltmc.exe attach Wof "${winDrive}:" 2>&1) | Out-String
    Write-Host $attachOut.Trim()
    if ($LASTEXITCODE -ne 0 -and $attachOut -notmatch '0x801f0012') {
      throw "Failed to attach Wof minifilter to ${winDrive}: (code $LASTEXITCODE): $attachOut"
    }
  } else {
    Write-Host "Wof minifilter already attached to ${winDrive}:"
  }

  Write-Host "Applying image index $targetIndex to ${winDrive}:\ with /Compact (CompactOS WOF)..."
  & "$env:DISM_EXE" /Apply-Image /ImageFile:"$srcImage" /Index:$targetIndex /ApplyDir:"${winDrive}:\" /Compact
  if ($LASTEXITCODE -ne 0) {
    throw "DISM /Apply-Image /Compact failed with exit code $LASTEXITCODE"
  }

  # Optional: export ONLY the chosen single edition to cache (much smaller than 8.24 GB multi-edition ISO)
  if ($cacheSource -and -not $cacheHit -and $isoMounted) {
    $freeNow = Get-DriveFreeGB 'C'
    Write-Host ("cache_source_image=true: exporting single edition (Index $targetIndex) to $cachedWim (C: free = {0:N2} GB)..." -f $freeNow)
    if ($freeNow -lt 8) {
      Write-Warning "Skipping single-edition WIM cache export: insufficient C: free space ($freeNow GB < 8 GB)."
    } else {
      $wimTmp = "$cachedWim.tmp"
      & "$env:DISM_EXE" /Export-Image /SourceImageFile:"$srcImage" /SourceIndex:$targetIndex /DestinationImageFile:"$wimTmp" /Compress:max
      if ($LASTEXITCODE -ne 0) {
        Remove-Item -LiteralPath $wimTmp -Force -ErrorAction SilentlyContinue
        Write-Warning "DISM /Export-Image failed (code $LASTEXITCODE); continuing without caching source WIM."
      } else {
        Move-Item -LiteralPath $wimTmp -Destination $cachedWim -Force
        Write-Host ("Exported single-edition WIM for cache: {0:N2} GB" -f ((Get-Item $cachedWim).Length / 1GB))
      }
    }
  }
} finally {
  if ($isoMounted) {
    Dismount-DiskImage -ImagePath $isoPath -ErrorAction SilentlyContinue | Out-Null
  }
  # Always remove the multi-edition source ISO immediately to free ~8.2 GB on C:
  Remove-Item -LiteralPath $isoPath, $isoTmpPath -Force -ErrorAction SilentlyContinue
  # On an exact cache hit, actions/cache will NOT re-upload in Post, so we can safely free ~5 GB now
  if ($cacheHit -and (Test-Path -LiteralPath $cachedWim)) {
    Write-Host "Releasing cached source WIM copy from C: (already persisted in GitHub Cache)..."
    Remove-Item -LiteralPath $cachedWim -Force -ErrorAction SilentlyContinue
  }
}

$usedAfterApply = Get-DriveUsedGB $env:WIN_DRIVE
Write-Host ("Post-Apply {0}:\ used = {1:N2} GB | C: free = {2:N2} GB" -f $env:WIN_DRIVE, $usedAfterApply, (Get-DriveFreeGB 'C'))
Set-GithubEnv "USED_GB_AFTER_APPLY" ("{0:N2}" -f $usedAfterApply)
Show-TopDirs -RootPath "$($env:WIN_DRIVE):\" -Depth 2 -Top 15
