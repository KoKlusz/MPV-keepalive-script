<#
    Helper for disc_keepalive (mpv script). Keeps an optical drive spinning by
    reading a small block from the disc every few seconds, until mpv stops it.

    Reads bypass the Windows file cache (unbuffered), so every read reaches the
    drive. Recently played video is still in that cache, and reads it answers
    from RAM would let the drive go idle and spin down.

    With -File/-Offset (Blu-ray, pause point found), it reads blocks starting
    32 MB before that offset (past what the drive's own buffer may still hold)
    and steps backwards through the part already played, so the drive stays on
    the same area of the disc. Without them, it reads random spots of the
    largest video file.

    With -ParentPid (mpv's process ID), it exits when mpv is gone, even if mpv
    crashed or was killed and couldn't stop it.

    Exit codes: 0 = mpv is gone, 1 = reads keep failing, 2 = not an optical
    drive / no disc, 3 = no video files found.
    Works in Windows PowerShell 5.1 and PowerShell 7.
#>
param(
    [Parameter(Mandatory = $true)][string]$Drive,
    [int]$Interval = 5,
    [int]$ReadKB = 64,
    [string]$File,
    [int64]$Offset = -1,
    [int]$ParentPid = 0
)

$ErrorActionPreference = 'Stop'

# Exits when mpv's process is gone. mpv stops this helper when it closes
# normally, but not when it crashes or is killed.
function Exit-IfParentGone {
    if ($ParentPid -le 0) { return }
    try { [void][Diagnostics.Process]::GetProcessById($ParentPid) } catch { exit 0 }
}
Exit-IfParentGone

$letter = $Drive.Substring(0, 1).ToUpper()
$root = $letter + ':\'

try {
    $info = New-Object IO.DriveInfo($letter)
    if ($info.DriveType -ne [IO.DriveType]::CDRom -or -not $info.IsReady) { exit 2 }
} catch { exit 2 }

if (-not ('DiscKeepalive.Unbuffered' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace DiscKeepalive {
    public static class Unbuffered {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec,
            uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetFilePointerEx(SafeFileHandle h, long distance, out long newPos, uint method);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadFile(SafeFileHandle h, IntPtr buffer, int toRead, out int read, IntPtr overlapped);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint protect);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint type);

        // Reads 'length' bytes at 'pos' (both multiples of 2048) without the file cache.
        public static void Read(string path, long pos, int length) {
            using (SafeFileHandle h = CreateFileW(path, 0x80000000 /* GENERIC_READ */, 3 /* share read|write */,
                       IntPtr.Zero, 3 /* OPEN_EXISTING */, 0x20000000 /* FILE_FLAG_NO_BUFFERING */, IntPtr.Zero)) {
                if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "open " + path);
                IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)(uint)length, 0x3000, 0x04);   // page-aligned
                if (buf == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "VirtualAlloc");
                try {
                    long np;
                    int read;
                    if (!SetFilePointerEx(h, pos, out np, 0) || !ReadFile(h, buf, length, out read, IntPtr.Zero))
                        throw new Win32Exception(Marshal.GetLastWin32Error(), "read");
                } finally {
                    VirtualFree(buf, UIntPtr.Zero, 0x8000);
                }
            }
        }
    }
}
'@
}

$nearPausePoint = $false
if ($File -and $Offset -ge 0 -and (Test-Path -LiteralPath $File -PathType Leaf)) {
    $target = Get-Item -LiteralPath $File
    $nearPausePoint = $true
} else {
    $target = Get-ChildItem -LiteralPath (Join-Path $root 'BDMV\STREAM'), (Join-Path $root 'VIDEO_TS') `
                  -File -ErrorAction SilentlyContinue |
              Sort-Object Length -Descending | Select-Object -First 1
    if (-not $target) { exit 3 }
}

$size = [int64]$target.Length
$block = [int64]([Math]::Max(4, $ReadKB) * 1KB)
$block -= $block % 2048
$rng = New-Object Random
$failures = 0

# Near the pause point: start 32 MB before it (the drive's own buffer holds the
# last few MB it read) and walk backwards through up to 256 MB, then start over.
# A long pause reads about 1 MB a minute.
$windowEnd = [Math]::Max([int64]0, [Math]::Min($Offset, $size) - 32MB)
$windowStart = [Math]::Max([int64]0, $windowEnd - 256MB)
if ($windowEnd - $windowStart -lt 16MB) {
    # Pause point near the start of the file: use the area after it instead
    $windowStart = [Math]::Min($Offset + 32MB, [Math]::Max([int64]0, $size - 16MB))
    $windowEnd = [Math]::Min($size, $windowStart + 256MB)
}
$next = $windowEnd - $block

while ($true) {
    Exit-IfParentGone
    if ($nearPausePoint) {
        if ($next -lt $windowStart) { $next = $windowEnd - $block }
        $pos = [Math]::Max([int64]0, $next)
        $next -= $block
    } else {
        $max = [Math]::Max([int64]0, $size - $block)
        $pos = [int64]($rng.NextDouble() * $max)
    }
    $pos -= $pos % 2048                          # sector-aligned

    try {
        [DiscKeepalive.Unbuffered]::Read($target.FullName, $pos, [int]$block)
        $failures = 0
    } catch {
        # Disc ejected, drive busy... keep trying for a while, then give up.
        $failures++
        if ($failures -ge 5) {
            Write-Output ("read failed: " + $_.Exception.GetBaseException().Message)
            exit 1
        }
    }
    Start-Sleep -Seconds $Interval
}
