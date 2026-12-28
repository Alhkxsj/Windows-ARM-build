. "$PSScriptRoot\common.ps1"

Write-Section "6. Defrag, Zero Free Space, Extend Partition, Compact VHDX & Convert"

$winDrive     = $env:WIN_DRIVE
$vhdxPath     = $env:VHDX_PATH
$outputFormat = $env:OUTPUT_FORMAT
$usedBefore   = Get-DriveUsedGB $winDrive

Write-Host ("Starting Step 6: {0}:\ used = {1:N2} GB | VHDX on C: = {2:N2} GB | C: free = {3:N2} GB" -f $winDrive, $usedBefore, ((Get-Item $vhdxPath).Length / 1GB), (Get-DriveFreeGB 'C'))

# 1) Consolidate free space towards end of volume (/X) so live files pack to the front
Write-Host "Consolidating free space on ${winDrive}: (defrag /X /H)..."
& defrag.exe "${winDrive}:" /X /H
if ($LASTEXITCODE -ne 0) {
  Write-Warning "defrag /X /H returned code $LASTEXITCODE (non-fatal); continuing."
}

# 2) Consolidate thin-provisioned VHDX slabs and Retrim freed 32 MB slabs before shrinking
Write-Host "Running Optimize-Volume -SlabConsolidate -ReTrim on ${winDrive}:..."
Optimize-Volume -DriveLetter $winDrive -SlabConsolidate -ReTrim -Verbose -ErrorAction SilentlyContinue

# 3) Temporarily shrink Windows partition to SizeMin + 128 MB so zero-fill ONLY touches
#    the tiny remaining free space inside allocated slabs (never bloating C: to 32 GB!)
try {
  $part = Get-Partition -DriveLetter $winDrive
  $origPartSize = $part.Size
  $supp = Get-PartitionSupportedSize -DriveLetter $winDrive
  $targetShrinkSize = [int64]($supp.SizeMin + 128MB)

  Write-Host ("Partition {0}: current = {1:N2} GB | SizeMin = {2:N2} GB | SizeMax = {3:N2} GB" -f $winDrive, ($origPartSize / 1GB), ($supp.SizeMin / 1GB), ($supp.SizeMax / 1GB))
  if ($targetShrinkSize -lt ($origPartSize - 256MB)) {
    Write-Host ("Shrinking {0}: temporarily to {1:N2} GB for fast ghost-sector zeroing..." -f $winDrive, ($targetShrinkSize / 1GB))
    Resize-Partition -DriveLetter $winDrive -Size $targetShrinkSize
    Start-Sleep -Seconds 2
  } else {
    Write-Host "Partition already near minimum size; skipping temporary shrink."
  }
} catch {
  Write-Warning "Temporary shrink skipped (non-fatal): $_"
}

# 4) Single-pass zero-fill all remaining free clusters inside the (shrunk) Windows partition
#    This wipes 100% of deleted high-entropy WOF ghost bytes so compact vdisk & qemu-img skip them!
[int64]$winFreeBytes = (Get-PSDrive -Name $winDrive).Free
[int64]$cFreeBytes   = (Get-PSDrive -Name 'C').Free
[int64]$maxSafeZero  = [Math]::Max([int64]0, [int64]($cFreeBytes - 4GB))
[int64]$zeroTarget   = [Math]::Min([Math]::Max([int64]0, [int64]($winFreeBytes - 16MB)), $maxSafeZero)

Write-Host ("Zero-filling remaining free space on {0}: (free = {1:N2} GB, safe budget = {2:N2} GB, writing = {3:N2} GB)..." -f $winDrive, ($winFreeBytes / 1GB), ($maxSafeZero / 1GB), ($zeroTarget / 1GB))

$zeroFile = "${winDrive}:\__zero_fill__.tmp"
if ($zeroTarget -gt 4MB) {
  $bufSize = 4MB
  $buf = New-Object byte[] $bufSize
  $fs = $null
  $written = [int64]0
  try {
    $fs = [System.IO.File]::Open($zeroFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    while ($written -lt $zeroTarget) {
      $chunk = [int][Math]::Min([int64]$bufSize, [int64]($zeroTarget - $written))
      try {
        $fs.Write($buf, 0, $chunk)
        $written += $chunk
      } catch [System.IO.IOException] {
        break
      }
    }
    $fs.Flush($true)
  } finally {
    if ($fs) { $fs.Dispose() }
    Remove-Item -LiteralPath $zeroFile -Force -ErrorAction SilentlyContinue
  }
  Write-Host ("Zero-fill completed: wiped {0:N2} GB of deleted ghost sectors and removed temp file." -f ($written / 1GB))
}

# 5) Extend Windows partition AND NTFS filesystem synchronously via diskpart to full virtual disk capacity
#    (upper region was never written to, so it stays 100% sparse unallocated in VHDX/QCOW2!)
Write-Host "Extending ${winDrive}: partition and NTFS filesystem to full virtual disk capacity..."
$dpExtend = @"
select volume $winDrive
extend
extend filesystem
exit
"@
Set-Content -Path "C:\work\diskpart_extend.txt" -Value $dpExtend -Encoding ASCII
& diskpart.exe /s "C:\work\diskpart_extend.txt"
if ($LASTEXITCODE -ne 0) {
  throw "diskpart extend failed for ${winDrive}: (code $LASTEXITCODE)."
}
Update-HostStorageCache -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

# Strictly verify BOTH GPT partition size and live NTFS filesystem size reached target disk_size_gb!
$finalPartGB = (Get-Partition -DriveLetter $winDrive).Size / 1GB
$psDriveW    = Get-PSDrive -Name $winDrive
$finalNtfsGB = ($psDriveW.Used + $psDriveW.Free) / 1GB
$expectedMinGB = [double]$env:DISK_SIZE_GB - 1.5
Write-Host ("Verified {0}: GPT partition = {1:N2} GB | live NTFS volume = {2:N2} GB (used {3:N2} GB, free {4:N2} GB)" -f $winDrive, $finalPartGB, $finalNtfsGB, ($psDriveW.Used / 1GB), ($psDriveW.Free / 1GB))
& fsutil.exe volume diskfree "${winDrive}:"
if ($finalPartGB -lt $expectedMinGB -or $finalNtfsGB -lt $expectedMinGB) {
  throw ("Volume extend verification failed! Expected >= {0:N2} GB, got partition={1:N2} GB / NTFS={2:N2} GB." -f $expectedMinGB, $finalPartGB, $finalNtfsGB)
}

# 6) Final ReTrim on the full volume
Write-Host "Running final Optimize-Volume -ReTrim on ${winDrive}:..."
Optimize-Volume -DriveLetter $winDrive -ReTrim -Verbose -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

# 7) Detach -> attach readonly -> compact vdisk -> detach
$dpCompact = @"
select vdisk file="$vhdxPath"
detach vdisk
attach vdisk readonly
compact vdisk
detach vdisk
exit
"@
Set-Content -Path "C:\work\diskpart_compact.txt" -Value $dpCompact -Encoding ASCII
& diskpart.exe /s "C:\work\diskpart_compact.txt"
if ($LASTEXITCODE -ne 0) { throw "diskpart compact/detach VHDX failed (code $LASTEXITCODE)." }

$vhdxSizeGB = (Get-Item -LiteralPath $vhdxPath).Length / 1GB
Write-Host ("Compacted VHDX size = {0:N2} GB (vs live NTFS used = {1:N2} GB)" -f $vhdxSizeGB, $usedBefore)
Set-GithubEnv "COMPACTED_VHDX_GB" ("{0:N2}" -f $vhdxSizeGB)

# Sanity check: compacted VHDX should be close to live NTFS used (not 2x bloated with ghost data!)
if ($vhdxSizeGB -gt ($usedBefore + 2.0)) {
  Write-Warning ("Compacted VHDX ({0:N2} GB) is >2 GB larger than live NTFS used ({1:N2} GB); inspect Retrim report above." -f $vhdxSizeGB, $usedBefore)
}

# 8) Convert to requested output format(s)
if ($outputFormat -eq "qcow2" -or $outputFormat -eq "both") {
  $outQcow2 = "C:\work\out\tiny-win11-arm64.qcow2"
  Write-Host "Converting VHDX -> universal compressed QCOW2 (zlib, 64K clusters)..."
  & "$env:QEMU_IMG" convert -p -f vhdx -O qcow2 -c -o cluster_size=65536 "$vhdxPath" "$outQcow2"
  if ($LASTEXITCODE -ne 0) { throw "qemu-img convert to qcow2 failed (code $LASTEXITCODE)." }

  # Verify qcow2 integrity with qemu-img check!
  Write-Host "Running qemu-img check on $outQcow2..."
  & "$env:QEMU_IMG" check "$outQcow2"
  if ($LASTEXITCODE -ne 0) { throw "qemu-img check failed on $outQcow2 (code $LASTEXITCODE)." }
  & "$env:QEMU_IMG" info "$outQcow2"

  $sz = (Get-Item -LiteralPath $outQcow2).Length / 1GB
  $hash = (Get-FileHash -LiteralPath $outQcow2 -Algorithm SHA256).Hash
  Write-Host ("Output QCOW2: {0:N2} GB | SHA256: {1}" -f $sz, $hash)
  "$hash  tiny-win11-arm64.qcow2" | Set-Content "$outQcow2.sha256" -Encoding ASCII
  Set-GithubEnv "OUT_QCOW2_GB" ("{0:N2}" -f $sz)
}

if ($outputFormat -eq "raw.zst" -or $outputFormat -eq "both") {
  $rawTmp    = "C:\work\tiny-win11-arm64.raw"
  $outRawZst = "C:\work\out\tiny-win11-arm64.raw.zst"
  $zstdExe   = $env:ZSTD_EXE
  if (-not $zstdExe -or -not (Test-Path $zstdExe)) { throw "zstd.exe not found." }

  Write-Host "Converting VHDX -> raw -> zstd (-T0 -9)..."
  & "$env:QEMU_IMG" convert -p -f vhdx -O raw "$vhdxPath" "$rawTmp"
  if ($LASTEXITCODE -ne 0) { throw "qemu-img convert to raw failed (code $LASTEXITCODE)." }

  & "$zstdExe" -T0 -9 --rm "$rawTmp" -o "$outRawZst"
  if ($LASTEXITCODE -ne 0) { throw "zstd compression failed (code $LASTEXITCODE)." }

  $sz = (Get-Item -LiteralPath $outRawZst).Length / 1GB
  $hash = (Get-FileHash -LiteralPath $outRawZst -Algorithm SHA256).Hash
  Write-Host ("Output RAW.ZST: {0:N2} GB | SHA256: {1}" -f $sz, $hash)
  "$hash  tiny-win11-arm64.raw.zst" | Set-Content "$outRawZst.sha256" -Encoding ASCII
  Set-GithubEnv "OUT_RAWZST_GB" ("{0:N2}" -f $sz)
}

# Remove intermediate VHDX immediately to keep plenty of free C: space for splitting/upload
Remove-Item -LiteralPath $vhdxPath -Force -ErrorAction SilentlyContinue
Write-Host ("Step 6 done. C: free = {0:N2} GB" -f (Get-DriveFreeGB 'C'))
