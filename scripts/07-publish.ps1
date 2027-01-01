. "$PSScriptRoot\common.ps1"

Write-Section "7. Publish Build Artifacts"

$uploadTarget = $env:UPLOAD_TARGET
$outDir       = "C:\work\out"

if (-not (Test-Path $outDir)) { throw "Output directory $outDir does not exist." }
$outFiles = @(Get-ChildItem -Path $outDir -File)
if ($outFiles.Count -eq 0) { throw "No output files found in $outDir." }

# 1) Optional Google Drive upload via rclone (single unsplit file) — runs BEFORE splitting/deleting originals
if ($uploadTarget -eq "gdrive" -or $uploadTarget -eq "both") {
  Write-Host "Uploading unsplit artifacts to Google Drive ($($env:GDRIVE_DEST))..."
  if ([string]::IsNullOrWhiteSpace($env:RCLONE_CONFIG_CONTENT)) {
    throw "Missing repository secret: RCLONE_CONFIG"
  }
  $rcloneDir = "C:\work\tools\rclone"
  $rcloneExe = "$rcloneDir\rclone.exe"
  if (-not (Test-Path $rcloneExe)) {
    New-Item -ItemType Directory -Force -Path $rcloneDir | Out-Null
    $rcloneZip = "C:\work\rclone.zip"
    & curl.exe -L --fail --retry 3 -o "$rcloneZip" "https://downloads.rclone.org/rclone-current-windows-amd64.zip"
    if ($LASTEXITCODE -ne 0) { throw "Failed to download rclone zip." }
    Expand-Archive -Path "$rcloneZip" -DestinationPath "C:\work\rclone_extract" -Force
    $found = Get-ChildItem -Path "C:\work\rclone_extract" -Filter "rclone.exe" -Recurse | Select-Object -First 1
    if (-not $found) { throw "rclone.exe not found in downloaded zip." }
    Copy-Item -LiteralPath $found.FullName -Destination $rcloneExe -Force
    Remove-Item -LiteralPath $rcloneZip, "C:\work\rclone_extract" -Recurse -Force -ErrorAction SilentlyContinue
  }
  $cfgDir = "$env:APPDATA\rclone"
  New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
  Set-Content -Path "$cfgDir\rclone.conf" -Value $env:RCLONE_CONFIG_CONTENT -Encoding UTF8

  & "$rcloneExe" copy "$outDir" "$env:GDRIVE_DEST" --stats-one-line --stats 15s
  if ($LASTEXITCODE -ne 0) { throw "rclone copy failed (code $LASTEXITCODE)." }
}

# 2) GitHub Release upload (auto-split > 1.9 GiB into 1800 MiB lossless volumes, deleting unsplit file right after split to save C: space)
if ($uploadTarget -eq "release" -or $uploadTarget -eq "both") {
  $tag = "tiny-win11-arm64-disk-" + (Get-Date -Format "yyyyMMdd-HHmm")
  $uploadList = @()

  foreach ($file in (Get-ChildItem -Path $outDir -File)) {
    if ($file.Length -gt 1900MB) {
      Write-Host ("{0} ({1:N2} GB) exceeds 1.9 GB; splitting into 1800 MB lossless volumes..." -f $file.Name, ($file.Length / 1GB))
      & 7z.exe a -mx0 -v1800m "$($file.FullName).7z" "$($file.FullName)"
      if ($LASTEXITCODE -ne 0) { throw "7z split failed for $($file.Name) (code $LASTEXITCODE)." }
      # Delete unsplit original immediately so C: doesn't hold 2x copies
      Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
      $parts = @(Get-ChildItem -Path "$($file.FullName).7z.*" | Sort-Object Name | Select-Object -ExpandProperty FullName)
      $uploadList += $parts
    } else {
      $uploadList += $file.FullName
    }
  }

  $notesLines = @(
    "Pre-applied slim Windows 11 ARM64 VM disk (GZVM, CompactOS).",
    "",
    "| Metric | Value |",
    "| :--- | :--- |",
    "| Edition | $($env:WIN_EDITION_NAME) ($($env:WIN_OS_VERSION), $($env:WIN_LOCALE)) |",
    "| Browser | $($env:WIN_BROWSER) |",
    "| Strip Mode | ``$($env:STRIP_MODE)`` |",
    "| Output Format | ``$($env:OUTPUT_FORMAT)`` |",
    "| Virtual Disk Capacity | $($env:DISK_SIZE_GB) GB (GPT UEFI) |",
    "| Post-Apply NTFS Used | $($env:USED_GB_AFTER_APPLY) GB |",
    "| Final NTFS Used | $($env:USED_GB_FINAL) GB |",
    "| Compacted VHDX | $($env:COMPACTED_VHDX_GB) GB |"
  )
  if ($env:OUT_QCOW2_GB)  { $notesLines += "| Output QCOW2 | **$($env:OUT_QCOW2_GB) GB** |" }
  if ($env:OUT_RAWZST_GB) { $notesLines += "| Output RAW.ZST | **$($env:OUT_RAWZST_GB) GB** |" }
  $notesLines += @(
    "| VirtIO ARM64 | $($env:VIRTIO_VERSION) (injected=$($env:INJECT_VIRTIO)) |",
    "| GZVM BCD `/debug on` | $($env:ENABLE_DEBUG_BCD) |",
    "| Unattended OOBE | $($env:SKIP_OOBE) (User / empty password) |"
  )
  $notes = $notesLines -join "`n"

  Write-Host "Creating GitHub Release '$tag' with $($uploadList.Count) asset(s)..."
  & gh.exe release create "$tag" @uploadList --repo "$env:GH_REPO" --title "$tag" --notes "$notes"
  if ($LASTEXITCODE -ne 0) { throw "gh release create failed (code $LASTEXITCODE)." }
}
