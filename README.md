# MPV-no-spinning-down-disc-drives-scipt
An mpv script for playing Blu-ray and DVD discs straight from an optical drive
on Windows. It works around the drive-side causes of stalls and slow resumes.

Vibeslopped, but thoroughly tested on the Verbatim 43888 (BU40N) drive.

Features:

- **Read ahead while playing (Blu-ray).** Some drives occasionally take a few
  seconds to answer a read. With disc menus on, mpv barely reads ahead, so that
  shows up as a stall. The script reads the video ahead of playback (30 seconds
  by default) into the Windows file cache, which mpv reads the disc through,
  so playback continues from RAM while the drive catches up.
- **Keep the drive spinning while paused.** Many drives spin down after
  half a minute or so of not being read, and resuming then waits several seconds
  for the disc to spin back up. While mpv is paused, the script reads a small
  block from the disc every few seconds, close to where you paused, so resuming
  is immediate.

Disc folders and image files on an HDD/SSD, and normal video files, are left
alone.

## Requirements

- Windows 10 or 11, with Windows PowerShell 5.1 (built in) or PowerShell 7.
- mpv 0.42 or newer is recommended (disc menu support, `--disc-menu`). The
  keepalive works with any disc playback mpv supports (`bluray://`, `bd://`,
  `dvd://`, `dvdnav://`); the prefetch with Blu-rays.
- The disc must be played from the drive itself, i.e. `--bluray-device` /
  `--dvd-device` set to a drive letter.

## Installation

Extract the zip into your mpv config folder, the one with `mpv.conf`
(usually `%APPDATA%\mpv`, or `portable_config` next to `mpv.exe`). You
should end up with:

```
scripts\disc_keepalive\main.lua
scripts\disc_keepalive\keepalive.ps1
scripts\disc_keepalive\prefetch.ps1
script-opts\disc_keepalive.conf
```

Nothing else needs setting up.

## Settings

All settings are in `script-opts\disc_keepalive.conf`, which explains each of
them.

| Setting | Default | What it does |
|---|---|---|
| `prefetch` | `yes` | Read the video ahead of playback while playing a Blu-ray |
| `prefetch_ahead` | `30` | Seconds of video to keep read ahead |
| `enabled` | `yes` | Turns the pause keepalive on or off |
| `interval` | `5` | Seconds between reads while paused. Must be shorter than the drive's spin-down time |
| `read_kb` | `64` | KB read each time |
| `delay` | `0` | Seconds to wait after pausing before starting |
| `osd` | `no` | Show OSD messages |

To toggle the keepalive with a key, add a line like this to `input.conf`:

```
K script-binding disc_keepalive/toggle
```

## Checking that it works

Start mpv with `--msg-level=disc_keepalive=v` (or set `msg-level` in
`mpv.conf`) and look for:

- When a disc loads: `read 14 playlists and 17 clip entry-point maps (1.2s)`
- When playing a Blu-ray: `prefetch: 00006.mpls item 1/1, 00011.m2ts (...)`,
  then `prefetch: 30s read ahead` once it has caught up
- When the drive was slow and the prefetch covered it:
  `prefetch: a disc read took 3.3s; 28s were read ahead, so playback was not affected`
- When pausing: `keeping G: spinning while paused`, followed by
  `pause point: 00006.mpls item 1/1, 00011.m2ts at 70.4% ... (..., EP map)`
  (on DVDs, or when the pause point can't be found:
  `reading from random spots of the largest video file`)

## How it works

- **Finding the position on the disc:** the script takes the current playlist
  from mpv's edition title (`... (00006.mpls)`), or the playlist matching the
  title's length, finds the clip being played in that `.mpls`, and converts the
  time to a byte position in the clip's `.m2ts` file using the clip's entry-point
  map (`BDMV\CLIPINF\<clip>.clpi`), the same index players use for seeking.
  If that can't be read, it estimates the position in proportion to the clip's
  length.
- **Prefetch:** while playing, the script writes that position to a small file
  in `%TEMP%` once a second. A PowerShell helper (`prefetch.ps1`) reads it and
  keeps reading the clip file in 1 MB pieces until it is 30 seconds ahead,
  then tops it up as playback moves on. Its reads go through the Windows file
  cache, the same one mpv's reads go through, so mpv finds the data already in
  RAM. Near the end of a clip it continues into the next clip of the playlist.
  On a seek or title change it stops reading at once and starts again from
  the new position, so it never keeps the drive busy on the old spot while mpv
  needs the new one. The disc's playlists and entry-point maps are read once
  when the disc is opened, before playback starts, so this needs no disc reads
  at that moment. It stops on pause (the keepalive takes over) and exits by
  itself if mpv goes away.
- **Keepalive:** on pause, a small PowerShell helper (`keepalive.ps1`) reads
  64 KB blocks, starting 32 MB before the pause position and stepping
  backwards through video already played. The reads bypass the Windows file cache (which still holds
  recently played video and would otherwise answer them from RAM), and skip
  the last few MB the drive may still have in its own buffer, so every read
  reaches the disc. The helper stops as soon as playback resumes.

## Limitations

- **Windows only.** The helpers use Windows APIs.
- **Positions are accurate to about a second** with the entry-point map, and
  only an estimate without it (off by a few percent of the clip).
- **The prefetch can't help with a read that never finishes.** If the drive
  hangs completely, playback stops once the read-ahead runs out.
- **The prefetch is Blu-ray only.** DVDs have no entry-point map the script
  reads, and their bitrate is low enough that drives rarely stall on them.
- **The prefetch can't read ahead into the next title.** With disc menus on,
  the disc decides what plays next, so the first seconds of each new title
  come straight from the drive.
- **The keepalive can't hide a disc's own pause-screen jump.** Some Blu-ray menus
  switch to another playlist on pause and jump back on resume. That costs a
  fraction of a second, which the script can't avoid.
