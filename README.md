## mpv script for watching Blu-rays and DVDs straight from an optical drive on Windows.

### Vibeslopped, but thoroughly tested on the Verbatim 43888 (BU40N) drive.

Some drives, slim USB ones especially, every now and then take a few seconds to answer a
read. With disc menus on, mpv barely buffers ahead, so the picture freezes. Pausing for
longer than half a minute is another problem: the drive spins down and resuming has to
wait for it to spin back up.

The script does two things:

- While a Blu-ray is playing, it reads the video about 30 seconds ahead into the Windows
  file cache. mpv reads the disc through that cache, so when the drive is slow, playback
  carries on from RAM.
- While paused, it reads a small block near the pause point every few seconds, so the
  drive keeps spinning and resuming is instant.

Disc folders, ISOs and normal video files are ignored.

## Requirements

- Windows 10 or 11 (Windows PowerShell 5.1 or PowerShell 7).
- mpv 0.42 or newer for disc menus (`--disc-menu`).
- The disc has to be played from the drive itself, with `--bluray-device` or
  `--dvd-device` set to the drive letter, e.g. `G:`.

The read-ahead only works with Blu-rays. The keepalive works with any disc mpv can play
(`bluray://`, `bd://`, `dvd://`, `dvdnav://`).

## Installation

Extract the zip into the mpv config folder (the one with `mpv.conf`). It should look
like this:

```
scripts\disc_keepalive\main.lua
scripts\disc_keepalive\keepalive.ps1
scripts\disc_keepalive\prefetch.ps1
script-opts\disc_keepalive.conf
```

Nothing else to set up.

## Settings

In `script-opts\disc_keepalive.conf`:

| Setting | Default | What it does |
|---|---|---|
| `prefetch` | `yes` | Read ahead while playing a Blu-ray |
| `prefetch_ahead` | `30` | How many seconds to read ahead |
| `enabled` | `yes` | Keepalive on or off |
| `interval` | `5` | Seconds between reads while paused (must be shorter than the drive's spin-down time) |
| `read_kb` | `64` | KB per read |
| `delay` | `0` | Seconds to wait after pausing before the keepalive starts |
| `osd` | `no` | Show OSD messages |

To toggle the keepalive with a key, add this to `input.conf`:

```
K script-binding disc_keepalive/toggle
```

## Is it working?

Run mpv with `--msg-level=disc_keepalive=v` and look for these lines in the log:

```
read 14 playlists and 17 clip entry-point maps (0.6s)
prefetch: 30s read ahead
prefetch: a disc read took 3.3s; 28s were read ahead, so playback was not affected
keeping G: spinning while paused (every 5s, 64 KB)
```

## How it works

The script finds the current playlist and clip, and turns the playback time into a byte
position in the clip's `.m2ts` file using the disc's own seek index (the `.clpi` files).
All of that is read once when the disc opens, so the disc isn't touched again on seeks or
title changes.

`prefetch.ps1` reads ahead from that position in 1 MB pieces. On a seek or title change it
starts again from the new spot.

`keepalive.ps1` reads 64 KB blocks a bit behind the pause point. Those reads skip the
Windows cache, so they always reach the drive.

Both helpers quit on their own if mpv closes, even after a crash.

## Limitations

- Windows only.
- If the drive hangs completely, playback still stops once the 30 seconds run out.
- No read-ahead into the next title, because with menus on the disc decides what plays
  next. The first few seconds of each episode come straight from the drive.
- Some menus jump to another playlist on pause and back on resume. That short hiccup comes
  from the disc itself.
