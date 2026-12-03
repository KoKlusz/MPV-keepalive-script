<#
    Helper for disc_keepalive (mpv script). While a Blu-ray plays from an
    optical drive, reads the clip file being played ahead of playback through
    the Windows file cache. mpv's own disc reads then come from RAM, so a read
    the drive takes several seconds to answer doesn't stall playback.

    The mpv script writes the playback position once a second to -State:
        sequence number
        clip file (G:\BDMV\STREAM\00011.m2ts), empty when unknown
        byte offset of the playback position in that file
        average bytes per second of the clip
        next clip file of the playlist, or empty
        end
    The helper writes its own status to -Status:
        number of slow reads, seconds the last one took,
        seconds read ahead when it started, seconds read ahead now, end

    It exits by itself if -State isn't updated for 15 seconds (mpv closed),
    and, with -ParentPid (mpv's process ID), as soon as mpv is gone.
    Exit code 1 = reads keep failing.
    Works in Windows PowerShell 5.1 and PowerShell 7.
#>
param(
    [Parameter(Mandatory = $true)][string]$State,
    [Parameter(Mandatory = $true)][string]$Status,
    [int]$Ahead = 30,
    [int]$ChunkKB = 1024,
    [double]$SlowSeconds = 1.0,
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

$chunk = [int]([Math]::Max(64, $ChunkKB) * 1KB)
$buf = New-Object byte[] $chunk
$clock = [Diagnostics.Stopwatch]::StartNew()
$share = [IO.FileShare]'ReadWrite, Delete'

function Open-Clip([string]$path) {
    if (-not $path) { return $null }
    try {
        # Cached reads (no unbuffered or sequential-scan flags), so the data
        # stays in the file cache that mpv reads from.
        return New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share,
                                        4096, [IO.FileOptions]::None)
    } catch { return $null }
}

function Read-State {
    try {
        $fs = New-Object IO.FileStream($State, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $reader = New-Object IO.StreamReader($fs)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch { return $null }
}

$lastText = $null
$lastChange = 0.0
$curPath = $null; $cur = $null       # clip being played
$from = [int64]0; $ptr = [int64]0    # [from, ptr) of it has been read
$nextPath = $null; $next = $null; $nextPtr = [int64]0
$pos = [int64]-1; $bps = 0.0
$slowCount = 0; $lastSlow = 0.0; $leadAtSlow = 0.0
$failures = 0
$lastStatus = -10.0

function Get-Lead {
    if ($pos -lt 0 -or $bps -le 0) { return 0.0 }
    $bytes = [double]($ptr - $pos)
    if ($cur -and $ptr -ge $cur.Length) { $bytes += [double]$nextPtr }
    return $bytes / $bps
}

while ($true) {
    $now = $clock.Elapsed.TotalSeconds

    # ---- Where is playback?
    $text = Read-State
    if ($text -and $text -ne $lastText) {
        $l = $text -split "`r?`n"
        if ($l.Count -ge 6 -and $l[5] -eq 'end') {
            $lastText = $text
            $lastChange = $now
            $newPath = $l[1]
            $newPos = [int64]$l[2]
            $bps = [double]$l[3]
            $newNext = $l[4]

            if ($newPath -ne $curPath) {
                if ($cur) { $cur.Dispose() }
                if ($newPath -and $newPath -eq $nextPath -and $next) {
                    # Moved on to the next clip, part of which is already read
                    $cur = $next; $from = [int64]0; $ptr = $nextPtr
                    $next = $null; $nextPath = $null
                } else {
                    $cur = Open-Clip $newPath
                    $from = $newPos; $ptr = $newPos
                }
                $curPath = $newPath
            }
            if ($newNext -ne $nextPath) {
                if ($next) { $next.Dispose() }
                $next = Open-Clip $newNext; $nextPath = $newNext; $nextPtr = [int64]0
            }
            # Seeked outside the part read so far: start again from there.
            # (Seeking back into it costs nothing; it's still in the cache.)
            if ($newPos -lt $from -or $newPos -gt $ptr) { $from = $newPos; $ptr = $newPos }
            $pos = $newPos
        }
    }
    if ($now - $lastChange -gt 15) { exit 0 }

    # ---- Status for the mpv script
    if ($now - $lastStatus -ge 1) {
        $lastStatus = $now
        Exit-IfParentGone
        # Invariant culture: a decimal point, never a comma
        $s = [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0}`n{1:0.00}`n{2:0.0}`n{3:0.0}`nend`n",
                              $slowCount, $lastSlow, $leadAtSlow, (Get-Lead))
        try { [IO.File]::WriteAllText($Status, $s, [Text.Encoding]::ASCII) } catch { }
    }

    # ---- Read the next chunk ahead, if needed
    $stream = $null; $at = [int64]0
    if ($cur -and $pos -ge 0 -and $bps -gt 0) {
        $want = $pos + [int64]($Ahead * $bps)
        if ($ptr -lt $cur.Length) {
            if ($ptr -lt $want) { $stream = $cur; $at = $ptr }
        } elseif ($next -and $nextPtr -lt $next.Length -and $nextPtr -lt ($want - $cur.Length)) {
            $stream = $next; $at = $nextPtr
        }
    }
    if (-not $stream) {
        Start-Sleep -Milliseconds 200
        continue
    }

    $lead = Get-Lead
    $t0 = $clock.Elapsed.TotalSeconds
    try {
        $stream.Position = $at
        $n = $stream.Read($buf, 0, $chunk)
        $failures = 0
    } catch {
        # Disc ejected, drive busy... keep trying for a while, then give up.
        $failures++
        if ($failures -ge 10) {
            Write-Output ("read failed: " + $_.Exception.GetBaseException().Message)
            exit 1
        }
        Start-Sleep -Seconds 1
        continue
    }
    $took = $clock.Elapsed.TotalSeconds - $t0
    if ($took -ge $SlowSeconds) {
        $slowCount++; $lastSlow = $took; $leadAtSlow = $lead
        $lastStatus = -10.0          # report it right away
    }
    if ($n -le 0) { $n = [int64]$stream.Length - $at }   # end of file
    if ([object]::ReferenceEquals($stream, $cur)) { $ptr = $at + $n } else { $nextPtr = $at + $n }
}
