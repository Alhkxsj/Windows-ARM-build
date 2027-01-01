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
