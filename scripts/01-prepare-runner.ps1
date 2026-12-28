. "$PSScriptRoot\common.ps1"

Write-Section "1. Prepare Runner, Toolchains, and Disk Space"

# Disable Windows Defender realtime scanning on this ephemeral CI runner to speed up DISM/IO 2-3x
try {
  Set-MpPreference -DisableRealtimeMonitoring $true -ErrorAction SilentlyContinue
  Add-MpPreference -ExclusionPath "C:\work", "W:\", "S:\" -ErrorAction SilentlyContinue
  Write-Host "Windows Defender realtime scanning disabled for CI work paths."
} catch {
  Write-Warning "Could not adjust Defender preferences (non-fatal): $_"
}

$freeBefore = Get-DriveFreeGB 'C'
Write-Host ("Initial C: free = {0:N2} GB" -f $freeBefore)
New-Item -ItemType Directory -Force -Path "C:\work", "C:\work\cache", "C:\work\out", "C:\work\tools\qemu-img" | Out-Null

# 1) DISM (Windows Server 2025 already ships DISM 26100+)
$sysDism = "C:\Windows\System32\dism.exe"
$sysBuild = (Get-Item $sysDism).VersionInfo.FileBuildPart
Write-Host "System DISM build: $sysBuild"

$adkDism = "C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\DISM\dism.exe"
if ($sysBuild -lt 26100 -and -not (Test-Path $adkDism)) {
  Write-Host "Installing Windows ADK 10.1.26100 Deployment Tools..."
  & curl.exe -L --fail --retry 3 --retry-delay 5 -o C:\work\adksetup.exe "https://go.microsoft.com/fwlink/?linkid=2289980"
  if ($LASTEXITCODE -ne 0) { throw "Failed to download Windows ADK setup." }
  $p = Start-Process -FilePath C:\work\adksetup.exe -ArgumentList "/features", "OptionId.DeploymentTools", "/quiet", "/norestart" -Wait -PassThru
  if ($p.ExitCode -ne 0) { throw "Windows ADK install failed with exit code $($p.ExitCode)." }
  Remove-Item C:\work\adksetup.exe -Force -ErrorAction SilentlyContinue
}
$dismExe = if (Test-Path $adkDism) { $adkDism } else { $sysDism }
Write-Host "Using DISM: $dismExe"
Set-GithubEnv "DISM_EXE" $dismExe

# 2) Standalone qemu-img (~20 MB cached, extracted from MSYS2 ucrt64 package BEFORE deleting C:\msys64)
$qemuImg = "C:\work\tools\qemu-img\qemu-img.exe"
if (Test-Path $qemuImg) {
  Write-Host "Cache hit: reusing standalone qemu-img at $qemuImg"
} else {
  $installed = $false
  $msysBash = "C:\msys64\usr\bin\bash.exe"
  if (Test-Path $msysBash) {
    Write-Host "Installing minimal qemu-img via MSYS2 ucrt64 (~15s instead of 12m full QEMU installer)..."
    & $msysBash -lc "pacman -Sy --noconfirm --needed mingw-w64-ucrt-x86_64-qemu-image-util"
    if ($LASTEXITCODE -eq 0 -and (Test-Path "C:\msys64\ucrt64\bin\qemu-img.exe")) {
      $bundleScript = @'
set -e
mkdir -p /c/work/tools/qemu-img
cp -f /ucrt64/bin/qemu-img.exe /c/work/tools/qemu-img/
ldd /ucrt64/bin/qemu-img.exe | awk '/\/ucrt64\/bin\// {print $3}' | sort -u | while read -r dll; do
  cp -f "$dll" /c/work/tools/qemu-img/
done
'@
      & $msysBash -lc $bundleScript
      if ($LASTEXITCODE -eq 0 -and (Test-Path $qemuImg)) {
        $installed = $true
      }
    } else {
      Write-Warning "MSYS2 qemu-image-util install failed (code $LASTEXITCODE); falling back to Chocolatey..."
    }
  }

  if (-not $installed) {
    Write-Host "Fallback: installing qemu via Chocolatey..."
    & choco.exe install qemu -y --no-progress
    if ($LASTEXITCODE -ne 0) { throw "choco install qemu failed with exit code $LASTEXITCODE" }
    $chocoQemuDir = "C:\Program Files\qemu"
    if (-not (Test-Path "$chocoQemuDir\qemu-img.exe")) {
      throw "qemu-img.exe not found after Chocolatey install."
    }
    Copy-Item "$chocoQemuDir\qemu-img.exe" "C:\work\tools\qemu-img\" -Force
    Get-ChildItem "$chocoQemuDir\*.dll" | Copy-Item -Destination "C:\work\tools\qemu-img\" -Force
  }
}

# Verify standalone qemu-img works without C:\msys64 in PATH
$oldPath = $env:PATH
try {
  $env:PATH = "C:\Windows\System32;C:\Windows"
  $qver = (& $qemuImg --version 2>&1) | Out-String
  if ($LASTEXITCODE -ne 0) { throw "Standalone qemu-img verification failed: $qver" }
  Write-Host ("Standalone qemu-img verified: {0}" -f ($qver.Trim().Split("`n")[0]))
} finally {
  $env:PATH = $oldPath
}
$toolSizeMB = ((Get-ChildItem "C:\work\tools\qemu-img" -File | Measure-Object Length -Sum).Sum) / 1MB
Write-Host ("Standalone qemu-img bundle size: {0:N1} MB" -f $toolSizeMB)
Set-GithubEnv "QEMU_IMG" $qemuImg

# 3) Locate built-in zstd (Git for Windows ships zstd.exe; zero download)
$zstdExe = @(
  "C:\Program Files\Git\usr\bin\zstd.exe",
  (Get-Command zstd.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

if (-not $zstdExe -and ($env:OUTPUT_FORMAT -eq "raw.zst" -or $env:OUTPUT_FORMAT -eq "both")) {
  Write-Host "Preinstalled zstd not found; installing via Chocolatey..."
  & choco.exe install zstandard -y --no-progress
  if ($LASTEXITCODE -ne 0) { throw "Failed to install zstandard." }
  $zstdExe = (Get-Command zstd.exe -ErrorAction Stop).Source
}
if ($zstdExe) {
  Write-Host "Using zstd: $zstdExe"
  Set-GithubEnv "ZSTD_EXE" $zstdExe
}

# 4) Fast parallel cleanup of unused runner SDKs if C: free < 45 GB
if ($freeBefore -lt 45) {
  Write-Host "Freeing unused SDK directories on C: in parallel..."
  $targets = @(
    "C:\Android",
    "C:\Program Files (x86)\Android",
    "C:\Program Files\Microsoft SDKs\Azure",
    "C:\hostedtoolcache\windows\Python",
    "C:\hostedtoolcache\windows\Ruby",
    "C:\hostedtoolcache\windows\PyPy",
    "C:\msys64",
    "C:\Strawberry",
    "C:\Program Files\dotnet\packs"
  ) | Where-Object { Test-Path $_ }

  $targets | ForEach-Object -Parallel {
    Write-Host "Removing $_..."
    & cmd.exe /c rd /s /q "$_" 2>$null
  } -ThrottleLimit 4
}

$freeAfter = Get-DriveFreeGB 'C'
Write-Host ("After cleanup C: free = {0:N2} GB (reclaimed {1:N2} GB)" -f $freeAfter, ($freeAfter - $freeBefore))
if ($freeAfter -lt 28) {
  Write-Warning "Low free space on C: ($freeAfter GB); large ISO builds may be tight."
}
