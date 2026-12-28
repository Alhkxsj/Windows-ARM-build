. "$PSScriptRoot\common.ps1"

Write-Section "3. Inject VirtIO ARM64 Drivers (Extract ARM64-Only Cache)"

$winDrive      = $env:WIN_DRIVE
$virtioArmDir  = "C:\work\cache\virtio-arm64"
$virtioIso     = "C:\work\virtio-win.iso"
$virtioIsoTmp  = "C:\work\virtio-win.iso.tmp"
$virtioUrl     = if ($env:VIRTIO_ISO_URL) { $env:VIRTIO_ISO_URL } else { "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso" }

$cachedInfs = @(Get-ChildItem -Path $virtioArmDir -Filter "*.inf" -Recurse -ErrorAction SilentlyContinue)
if ($cachedInfs.Count -gt 0) {
  Write-Host ("Cache hit: reusing {0} extracted ARM64 VirtIO INF packages from {1}" -f $cachedInfs.Count, $virtioArmDir)
} else {
  Write-Host "Cache miss: downloading virtio-win.iso to extract ONLY w11\ARM64 drivers (~10 MB)..."
  New-Item -ItemType Directory -Force -Path $virtioArmDir | Out-Null
  $vMounted = $false
  try {
    & curl.exe -L --fail --retry 3 --retry-delay 5 --connect-timeout 30 --no-progress-meter -o "$virtioIsoTmp" "$virtioUrl"
    if ($LASTEXITCODE -ne 0) { throw "Failed to download virtio-win.iso (code $LASTEXITCODE)." }
    Move-Item -LiteralPath $virtioIsoTmp -Destination $virtioIso -Force

    $vMount = Mount-DiskImage -ImagePath $virtioIso -PassThru
    $vMounted = $true
    Start-Sleep -Seconds 2
    $vDrive = ($vMount | Get-Volume | Select-Object -First 1).DriveLetter
    if (-not $vDrive) { throw "Failed to mount virtio-win.iso." }
    Write-Host "Mounted virtio-win.iso at ${vDrive}:\"

    $extracted = 0
    Get-ChildItem -Path "${vDrive}:\" -Directory | ForEach-Object {
      $src = Join-Path $_.FullName "w11\ARM64"
      if (Test-Path -LiteralPath $src) {
        $dst = Join-Path $virtioArmDir $_.Name
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        # Copy driver runtime files only (exclude huge *.pdb debug symbols)
        Get-ChildItem -Path $src -Force | Where-Object { $_.Extension -ine ".pdb" } | Copy-Item -Destination $dst -Recurse -Force
        $extracted++
      }
    }
    if ($extracted -eq 0) { throw "No w11\ARM64 driver folders found in virtio-win.iso!" }
    $sizeMB = ((Get-ChildItem -Path $virtioArmDir -File -Recurse | Measure-Object Length -Sum).Sum) / 1MB
    Write-Host ("Extracted {0} ARM64 driver packages without PDBs ({1:N2} MB total, vs 837 MB full ISO)" -f $extracted, $sizeMB)
  } finally {
    if ($vMounted) {
      Dismount-DiskImage -ImagePath $virtioIso -ErrorAction SilentlyContinue | Out-Null
    }
    # Immediately delete the 837 MB full ISO — never cache it!
    Remove-Item -LiteralPath $virtioIso, $virtioIsoTmp -Force -ErrorAction SilentlyContinue
  }
}

# Inject all ARM64 VirtIO drivers in a single recursive DISM pass (fast & clean)
Write-Host "Injecting ARM64 VirtIO drivers into ${winDrive}:\..."
& "$env:DISM_EXE" /Image:"${winDrive}:\" /Add-Driver /Driver:"$virtioArmDir" /Recurse
if ($LASTEXITCODE -ne 0) {
  throw "DISM /Add-Driver failed with exit code $LASTEXITCODE"
}

# Verify critical drivers are registered in the offline image
$installedDrivers = & "$env:DISM_EXE" /Image:"${winDrive}:\" /Get-Drivers | Out-String
$critical = @("viostor.inf", "vioscsi.inf", "netkvm.inf", "viogpudo.inf", "vioinput.inf")
foreach ($drv in $critical) {
  if ($installedDrivers -notmatch [regex]::Escape($drv)) {
    throw "Critical VirtIO driver '$drv' not found in offline image after injection!"
  }
}
Write-Host ("Verified critical VirtIO ARM64 drivers present: {0}" -f ($critical -join ", "))
