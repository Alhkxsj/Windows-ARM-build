Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Section {
  param([string]$Title)
  Write-Host ""
  Write-Host ("=" * 72)
  Write-Host "  $Title"
  Write-Host ("=" * 72)
}

function Set-GithubEnv {
  param([string]$Name, [string]$Value)
  if ($env:GITHUB_ENV) {
    "$Name=$Value" | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8
  }
  Set-Item -Path "Env:$Name" -Value $Value
}

function Set-GithubOutput {
  param([string]$Name, [string]$Value)
  if ($env:GITHUB_OUTPUT) {
    "$Name=$Value" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
  }
}

function Get-DriveFreeGB {
  param([string]$DriveLetter = 'C')
  $d = Get-PSDrive -Name $DriveLetter -ErrorAction SilentlyContinue
  if (-not $d) { return 0.0 }
  return [Math]::Round($d.Free / 1GB, 2)
}

function Get-DriveUsedGB {
  param([string]$DriveLetter)
  $d = Get-PSDrive -Name $DriveLetter -ErrorAction Stop
  return [Math]::Round($d.Used / 1GB, 2)
}

function Force-RemoveTree {
  param([string]$TargetPath)
  if (-not (Test-Path -LiteralPath $TargetPath)) { return }
  $item = Get-Item -LiteralPath $TargetPath -Force -ErrorAction SilentlyContinue
  if (-not $item) { return }
  if ($item.PSIsContainer) {
    & takeown.exe /f "$TargetPath" /r /d y 2>$null | Out-Null
    & icacls.exe "$TargetPath" /grant "*S-1-5-32-544:(F)" /t /c /q 2>$null | Out-Null
    & cmd.exe /c rd /s /q "$TargetPath" 2>$null
    if (Test-Path -LiteralPath $TargetPath) {
      Remove-Item -LiteralPath $TargetPath -Recurse -Force -ErrorAction SilentlyContinue
    }
  } else {
    & takeown.exe /f "$TargetPath" 2>$null | Out-Null
    & icacls.exe "$TargetPath" /grant "*S-1-5-32-544:(F)" /q 2>$null | Out-Null
    Remove-Item -LiteralPath $TargetPath -Force -ErrorAction SilentlyContinue
  }
}

function Clear-DirectoryContents {
  param([string]$DirPath)
  if (-not (Test-Path -LiteralPath $DirPath -PathType Container)) { return }
  & takeown.exe /f "$DirPath" 2>$null | Out-Null
  & icacls.exe "$DirPath" /grant "*S-1-5-32-544:(F)" /q 2>$null | Out-Null
  Get-ChildItem -LiteralPath $DirPath -Force -ErrorAction SilentlyContinue | ForEach-Object {
    Force-RemoveTree $_.FullName
  }
}

function Ensure-Win32DiskHelpers {
  if ('Win32DiskHelper' -as [type]) { return }
  Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

public static class Win32DiskHelper
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern uint GetCompressedFileSizeW(string lpFileName, out uint lpFileSizeHigh);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(
        IntPtr hFile, out BY_HANDLE_FILE_INFORMATION lpFileInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [StructLayout(LayoutKind.Sequential)]
    private struct FILETIME { public uint dwLowDateTime; public uint dwHighDateTime; }

    [StructLayout(LayoutKind.Sequential)]
    private struct BY_HANDLE_FILE_INFORMATION
    {
        public uint FileAttributes;
        public FILETIME CreationTime;
        public FILETIME LastAccessTime;
        public FILETIME LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    private const uint FILE_SHARE_READ = 1;
    private const uint FILE_SHARE_WRITE = 2;
    private const uint FILE_SHARE_DELETE = 4;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;

    public static long GetCompressedSize(string path)
    {
        string extPath = path.StartsWith(@"\\?\") ? path : @"\\?\" + path;
        uint high;
        uint low = GetCompressedFileSizeW(extPath, out high);
        if (low == 0xFFFFFFFF && Marshal.GetLastWin32Error() != 0)
        {
            try { return new FileInfo(extPath).Length; } catch { return 0; }
        }
        return ((long)high << 32) | low;
    }

    public static uint GetHardLinkCount(string path)
    {
        string extPath = path.StartsWith(@"\\?\") ? path : @"\\?\" + path;
        IntPtr h = CreateFileW(extPath, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
        if (h == IntPtr.Zero || h == new IntPtr(-1)) return 0;
        try
        {
            BY_HANDLE_FILE_INFORMATION info;
            if (GetFileInformationByHandle(h, out info))
                return info.NumberOfLinks;
            return 0;
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public sealed class DirStat
    {
        public string Path;
        public long OnDiskBytes;
        public long LogicalBytes;
        public long FileCount;
    }

    public static List<DirStat> SummarizeTopDirs(string rootPath, int depth)
    {
        var map = new Dictionary<string, DirStat>(StringComparer.OrdinalIgnoreCase);
        var stack = new Stack<string>();
        string normRoot = rootPath.TrimEnd('\\');
        stack.Push(normRoot + "\\");

        while (stack.Count > 0)
        {
            string dir = stack.Pop();
            string[] subDirs;
            try { subDirs = Directory.GetDirectories(dir); } catch { continue; }
            foreach (var sd in subDirs)
            {
                try
                {
                    if ((File.GetAttributes(sd) & FileAttributes.ReparsePoint) != 0) continue;
                    stack.Push(sd);
                }
                catch { }
            }

            string[] files;
            try { files = Directory.GetFiles(dir); } catch { continue; }

            string rel = dir.Length > normRoot.Length + 1 ? dir.Substring(normRoot.Length + 1).TrimEnd('\\') : "";
            string bucket;
            if (string.IsNullOrEmpty(rel))
            {
                bucket = normRoot + "\\";
            }
            else
            {
                string[] parts = rel.Split('\\');
                int take = Math.Min(depth, parts.Length);
                bucket = normRoot + "\\" + string.Join("\\", parts, 0, take);
            }

            DirStat st;
            if (!map.TryGetValue(bucket, out st))
            {
                st = new DirStat { Path = bucket };
                map[bucket] = st;
            }

            foreach (var f in files)
            {
                try
                {
                    long comp = GetCompressedSize(f);
                    long logi = new FileInfo(f.StartsWith(@"\\?\") ? f : @"\\?\" + f).Length;
                    st.OnDiskBytes += comp;
                    st.LogicalBytes += logi;
                    st.FileCount++;
                }
                catch { }
            }
        }

        var list = new List<DirStat>(map.Values);
        list.Sort((a, b) => b.OnDiskBytes.CompareTo(a.OnDiskBytes));
        return list;
    }
}
"@
}

function Show-TopDirs {
  param(
    [string]$RootPath,
    [int]$Depth = 2,
    [int]$Top = 25
  )
  Ensure-Win32DiskHelpers
  $stats = [Win32DiskHelper]::SummarizeTopDirs($RootPath, $Depth)
  Write-Host ("Top {0} directories under {1} (on-disk compressed vs logical):" -f $Top, $RootPath)
  $shown = 0
  foreach ($s in $stats) {
    if ($shown -ge $Top) { break }
    $onDiskMB = $s.OnDiskBytes / 1MB
    if ($onDiskMB -lt 5) { break }
    $logicalMB = $s.LogicalBytes / 1MB
    Write-Host ("  {0,8:N1} MB disk | {1,8:N1} MB logical | {2,6} files | {3}" -f $onDiskMB, $logicalMB, $s.FileCount, $s.Path)
    $shown++
  }
}

function Get-FreeDriveLetter {
  param([string[]]$Preferred = @())
  $used = @((Get-PSDrive -PSProvider FileSystem).Name)
  foreach ($p in $Preferred) {
    if ($used -notcontains $p) { return $p }
  }
  foreach ($code in 90..69) {
    $c = [char]$code
    if ($used -notcontains "$c") { return "$c" }
  }
  throw "No free drive letters available."
}
