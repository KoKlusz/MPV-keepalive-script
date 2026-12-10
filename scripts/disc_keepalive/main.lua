-- disc_keepalive: keeps an optical drive spinning while mpv is paused, so
-- resuming disc playback doesn't wait several seconds for the drive to spin
-- back up.
--
-- While paused on a disc played from an optical drive (bluray:// / bd:// /
-- dvd:// / dvdnav://), a small helper reads a few KB from the disc every few
-- seconds. On Blu-ray it reads just behind the pause point, so the drive stays
-- on the same part of the disc (and the same layer) and has no long seek to
-- make on resume. The pause point is found from the disc's playlist files
-- (BDMV/PLAYLIST/*.mpls): the playlist of the current edition (mpv names it in
-- the edition title, or else the one matching the title's duration), the clip
-- playing at the paused time, and the matching position in that clip's file
-- (from the clip's EP map in BDMV/CLIPINF, or in proportion to its length).
-- If that fails (and on DVD), it reads from random spots of the largest video
-- file instead. Reads bypass the Windows file cache, so they always reach the
-- drive.
--
-- Prefetch: while a Blu-ray plays, another helper reads the clip file ahead of
-- playback (30 s by default) through the Windows file cache, which is where
-- mpv's disc reads come from. When the drive takes several seconds to answer a
-- read, mpv keeps playing from the cache. This works with disc menus on, where
-- mpv itself reads only a little ahead.
--
-- Nothing happens for disc folders on an HDD/SSD or for normal files.
--
-- Settings: script-opts/disc_keepalive.conf

local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'

local o = {
    enabled = true,
    interval = 5,
    read_kb = 64,
    delay = 0,
    osd = false,
    prefetch = true,
    prefetch_ahead = 30,
}
options.read_options(o, 'disc_keepalive')

local helper = utils.join_path(mp.get_script_directory(), 'keepalive.ps1')
local job = nil        -- running helper (async command handle)
local job_drive = nil

local function osd(text)
    if o.osd then mp.osd_message('disc_keepalive: ' .. text, 2) end
end

-- Drive letter of the disc being played, or nil when not a disc from a drive.
local function disc_drive_letter()
    local path = mp.get_property('path', '') or ''
    local device
    if path:match('^bluray://') or path:match('^bd://') then
        device = mp.get_property('bluray-device', '')
    elseif path:match('^dvd://') or path:match('^dvdnav://') then
        device = mp.get_property('dvd-device', '')
    else
        return nil
    end
    -- Only a bare drive root ("G:", "G:\", "G:/") can be an optical drive;
    -- folders (disc backups) are skipped here, and the helper checks that the
    -- letter really is an optical drive.
    return device and device:match('^(%a):[\\/]?$')
end

-- ---- Locating the pause point on a Blu-ray ----------------------------------

local function u16(d, i) local a, b = d:byte(i, i + 1); return a * 256 + b end
local function u32(d, i)
    local a, b, c, e = d:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + e
end

local function read_all(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local d = f:read('*a')
    f:close()
    return d
end

local size_cache = {}
-- Size from the directory entry. The file is never opened: opening a video file
-- before mpv has the disc decrypted lets an on-access virus scanner read its
-- start while the drive still sends encrypted data, and Windows then keeps
-- those bytes in its cache, so the first 64 KB of each clip can't be decrypted.
local function file_size(path)
    if size_cache[path] then return size_cache[path] end
    local info = utils.file_info(path)
    if not info or not info.is_file then return nil end
    size_cache[path] = info.size
    return info.size
end

-- Play items of an .mpls playlist:
-- { clip = '00012', start = s in title, dur = s, t_in = 45 kHz clip time }
local mpls_cache = {}
local function parse_mpls(path)
    if mpls_cache[path] then return mpls_cache[path].items, mpls_cache[path].total end
    local d = read_all(path)
    if not d or #d < 20 or d:sub(1, 4) ~= 'MPLS' then return nil end
    local pl = u32(d, 9) + 1                -- PlayList() section, 1-based
    if pl + 10 > #d then return nil end
    local count = u16(d, pl + 6)
    local items, total, p = {}, 0, pl + 10
    for _ = 1, count do
        if p + 21 > #d then return nil end
        local len = u16(d, p)
        local t_in, t_out = u32(d, p + 14), u32(d, p + 18)   -- 45 kHz
        local dur = (t_out - t_in) / 45000
        if dur < 0 then return nil end
        items[#items + 1] = { clip = d:sub(p + 2, p + 6), start = total, dur = dur, t_in = t_in }
        total = total + dur
        p = p + 2 + len
    end
    mpls_cache[path] = { items = items, total = total }
    return items, total
end

-- EP map of a clip (BDMV/CLIPINF/<clip>.clpi): sorted list of { pts (45 kHz),
-- byte offset } entry points of its first stream (the video), or nil.
local clpi_cache = {}
local function parse_clpi(path)
    if clpi_cache[path] ~= nil then return clpi_cache[path] or nil end
    clpi_cache[path] = false
    local d = read_all(path)
    if not d or #d < 40 or d:sub(1, 4) ~= 'HDMV' then return nil end
    local cpi = u32(d, 17) + 1                          -- CPI(), 1-based
    if cpi + 8 > #d or u32(d, cpi) == 0 then return nil end
    local ep = cpi + 6                                  -- EP_map()
    if d:byte(ep + 1) < 1 then return nil end           -- number of stream PIDs
    local e = ep + 2                                    -- first stream's entry
    if e + 12 > #d then return nil end
    local b0, b1, b2, b3, b4, b5 = d:byte(e + 2, e + 7)
    local v = ((((b0 * 256 + b1) * 256 + b2) * 256 + b3) * 256 + b4) * 256 + b5
    local n_fine = v % 262144                           -- 18 bits
    local n_coarse = math.floor(v / 262144) % 65536     -- 16 bits
    local s = ep + u32(d, e + 8)                        -- EP_map_for_one_stream_PID
    local fine_at = s + u32(d, s)
    local coarse_at = s + 4
    if n_coarse == 0 or n_fine == 0 or coarse_at + 8 * n_coarse - 1 > #d or fine_at + 4 * n_fine - 1 > #d then
        return nil
    end
    local coarse = {}
    for c = 1, n_coarse do
        local q = coarse_at + 8 * (c - 1)
        local w = u32(d, q)
        coarse[c] = { ref = math.floor(w / 16384), pts = w % 16384, spn = u32(d, q + 4) }
    end
    local points = {}
    for c = 1, n_coarse do
        local first = coarse[c].ref
        local last = (c < n_coarse) and coarse[c + 1].ref - 1 or n_fine - 1
        local pts_hi = (coarse[c].pts - coarse[c].pts % 2) * 262144     -- (& ~1) << 18
        local spn_hi = coarse[c].spn - coarse[c].spn % 131072           -- & ~0x1FFFF
        for f = first, last do
            local q = fine_at + 4 * f
            if q + 3 > #d then break end
            local w = u32(d, q)
            local pts = pts_hi + (math.floor(w / 131072) % 2048) * 256
            local spn = spn_hi + w % 131072
            points[#points + 1] = { pts = pts, off = spn * 192 }
        end
    end
    if #points < 2 then return nil end
    table.sort(points, function(a, b) return a.pts < b.pts end)
    clpi_cache[path] = points
    return points
end

-- Where a title time is in the disc's files: { path, offset (bytes), size,
-- bps (average bytes per second of the clip), how ('EP map' or 'estimate'),
-- playlist, item, items } or nil.
local function map_position(letter, time_pos, duration, playlist)
    if not time_pos then return nil end
    local root = letter .. ':/BDMV/'
    local best, best_name

    -- The playlist mpv says it is playing.
    if playlist then
        best_name = playlist .. '.mpls'
        best = parse_mpls(root .. 'PLAYLIST/' .. best_name)
    end

    -- Otherwise the playlist whose duration matches the title (within 2 s).
    local names = (not best and duration and duration >= 60)
                  and utils.readdir(root .. 'PLAYLIST', 'files') or {}
    table.sort(names)
    local best_err = 2
    for _, name in ipairs(names) do
        if name:lower():match('%.mpls$') then
            local items, total = parse_mpls(root .. 'PLAYLIST/' .. name)
            if items and math.abs(total - duration) < best_err then
                best, best_err, best_name = items, math.abs(total - duration), name
            end
        end
    end
    if not best then return nil end

    for i, item in ipairs(best) do
        if time_pos < item.start + item.dur or i == #best then
            local path = root .. 'STREAM/' .. item.clip .. '.m2ts'
            local size = file_size(path)
            if not size or size == 0 or item.dur <= 0 then return nil end
            local r = { path = path, size = size, bps = size / item.dur, playlist = best_name,
                        item = i, items = #best, clip = item.clip }
            if best[i + 1] then r.next = root .. 'STREAM/' .. best[i + 1].clip .. '.m2ts' end
            local into = math.min(math.max(time_pos - item.start, 0), item.dur)
            local points = parse_clpi(root .. 'CLIPINF/' .. item.clip .. '.clpi')
            if points then
                -- Last entry point at or before the clip time
                local target = item.t_in + into * 45000
                local lo, hi = 1, #points
                if points[1].pts > target then hi = 1 end
                while lo < hi do
                    local mid = math.floor((lo + hi + 1) / 2)
                    if points[mid].pts <= target then lo = mid else hi = mid - 1 end
                end
                if points[lo].off < size then
                    r.offset, r.how = points[lo].off, 'EP map'
                end
            end
            if not r.offset then
                r.offset, r.how = math.floor(into / item.dur * size), 'estimate'
            end
            r.offset = r.offset - r.offset % 6144
            return r
        end
    end
    return nil
end

-- What the caches above were filled from, per drive letter: the names and
-- sizes of the disc's playlist, clip-info and clip files (their directory
-- entries, which the preload looks up anyway; no video is read). Another disc
-- in the same drive during the same mpv session has other entries, and the
-- caches are emptied for it; otherwise its positions would be looked up in the
-- first disc's playlists and maps.
local disc_seen = {}
local function forget_other_disc(letter)
    local root = letter .. ':/BDMV/'
    local parts = {}
    for _, sub in ipairs({ 'PLAYLIST', 'CLIPINF', 'STREAM' }) do
        local names = utils.readdir(root .. sub, 'files') or {}
        table.sort(names)
        for _, name in ipairs(names) do
            local info = utils.file_info(root .. sub .. '/' .. name)
            parts[#parts + 1] = sub .. '/' .. name .. ':' .. tostring(info and info.size)
        end
    end
    local sig = table.concat(parts, '\n')
    if disc_seen[letter] and disc_seen[letter] ~= sig then
        mpls_cache, clpi_cache, size_cache = {}, {}, {}
        msg.verbose(('another disc in %s: reading its playlists'):format(letter))
    end
    disc_seen[letter] = sig
end

-- Reads all playlists, EP maps and clip sizes of the disc into the caches
-- above, so that later lookups don't have to read the disc (which, while the
-- drive is busy, can take seconds).
local function preload_disc_info(letter)
    local root = letter .. ':/BDMV/'
    forget_other_disc(letter)
    local n_pl, n_ep, t0 = 0, 0, mp.get_time()
    for _, name in ipairs(utils.readdir(root .. 'PLAYLIST', 'files') or {}) do
        if name:lower():match('%.mpls$') and parse_mpls(root .. 'PLAYLIST/' .. name) then n_pl = n_pl + 1 end
    end
    -- Every clip, with the same paths map_position() looks up later, so a
    -- clip without an EP map (or with an upper-case file name) is cached too.
    for _, name in ipairs(utils.readdir(root .. 'STREAM', 'files') or {}) do
        local clip = name:match('^(%d%d%d%d%d)%.[mM]2[tT][sS]$')
        if clip then
            if parse_clpi(root .. 'CLIPINF/' .. clip .. '.clpi') then n_ep = n_ep + 1 end
            file_size(root .. 'STREAM/' .. clip .. '.m2ts')
        end
    end
    msg.verbose(('read %d playlists and %d clip entry-point maps (%.1fs)'):format(n_pl, n_ep, mp.get_time() - t0))
end

-- Byte offset in the clip file being played at time_pos (for the pause
-- keepalive), logged, or nil if it can't be worked out.
local function locate_pause_point(letter, time_pos, duration, playlist)
    local r = map_position(letter, time_pos, duration, playlist)
    if not r then
        msg.verbose(('no playlist found for the title (duration %s s)'):format(tostring(duration)))
        return nil
    end
    msg.verbose(('pause point: %s item %d/%d, %s.m2ts at %.1f%% (byte %.0f of %.0f, %s)')
                :format(r.playlist, r.item, r.items, r.clip, r.offset / r.size * 100, r.offset, r.size, r.how))
    return r.path, r.offset
end

-- ---- Helper process ---------------------------------------------------------

local function stop(reason)
    if not job then return end
    mp.abort_async_command(job)
    job = nil
    msg.verbose('stopped (' .. reason .. ')')
end

-- Playlist number of the current edition ("title: 4 (40:17) (00003.mpls)").
local function current_playlist()
    local edition = mp.get_property_number('current-edition')
    if not edition then return nil end
    local title = mp.get_property(('edition-list/%d/title'):format(edition), '') or ''
    return title:match('(%d%d%d%d%d)%.mpls')
end

local function start(time_pos, duration, playlist)
    if job or not o.enabled then return end
    local letter = disc_drive_letter()
    if not letter then return end

    local args_extra = {}
    local path = mp.get_property('path', '') or ''
    if path:match('^bluray://') or path:match('^bd://') then
        local ok, file, offset = pcall(locate_pause_point, letter:upper(), time_pos, duration, playlist)
        if not ok then
            msg.verbose('could not locate the pause point: ' .. tostring(file))
        elseif file then
            args_extra = { '-File', (file:gsub('/', '\\')), '-Offset', string.format('%.0f', offset) }
        end
    end
    if #args_extra == 0 then
        msg.verbose('reading from random spots of the largest video file')
    end

    local interval = math.max(1, tonumber(o.interval) or 5)
    local read_kb = math.max(4, tonumber(o.read_kb) or 64)

    job_drive = letter:upper()
    msg.verbose(('keeping %s: spinning while paused (every %ds, %d KB)')
                :format(job_drive, interval, read_kb))
    local this_job
    this_job = mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = (function()
            local a = {
                'powershell', '-NoProfile', '-NonInteractive',
                '-ExecutionPolicy', 'Bypass', '-File', helper,
                '-Drive', job_drive,
                '-ParentPid', mp.get_property('pid', '0'),
                '-Interval', tostring(interval),
                '-ReadKB', tostring(read_kb),
            }
            for _, v in ipairs(args_extra) do a[#a + 1] = v end
            return a
        end)(),
    }, function(success, result, err)
        if job == this_job then job = nil end
        if result and result.killed_by_us then return end
        local out = ((result and result.stdout) or '') .. ((result and result.stderr) or '')
        out = out:gsub('%s+$', '')
        local status = result and result.status
        if status == 2 then
            msg.verbose(job_drive .. ': is not an optical drive, nothing to do')
        elseif status == 3 then
            msg.warn(job_drive .. ': no video files found on the disc')
        else
            msg.warn(('helper exited (status %s): %s')
                     :format(tostring(status), out ~= '' and out or (err or '?')))
            osd('helper failed, see the log')
        end
    end)
    job = this_job
    osd('keeping ' .. job_drive .. ': spinning')
end

local delay_timer = nil

local start_prefetch, stop_prefetch   -- defined below

local function on_pause(_, paused)
    if delay_timer then delay_timer:kill(); delay_timer = nil end
    if paused then
        stop_prefetch('paused')
        -- Taken now: some discs switch to a pause-screen playlist right after
        -- pausing, which changes time-pos and duration.
        local time_pos = mp.get_property_number('time-pos')
        local duration = mp.get_property_number('duration')
        local playlist = current_playlist()
        if (tonumber(o.delay) or 0) > 0 then
            delay_timer = mp.add_timeout(o.delay, function()
                delay_timer = nil
                if mp.get_property_bool('pause') then start(time_pos, duration, playlist) end
            end)
        else
            start(time_pos, duration, playlist)
        end
    else
        stop('resumed')
        start_prefetch()
    end
end

-- ---- Prefetch while playing (Blu-ray) ---------------------------------------
-- A helper (prefetch.ps1) reads the clip file being played ahead of playback
-- through the Windows file cache, which is where mpv's own disc reads come
-- from. When the drive takes several seconds to answer a read, mpv keeps
-- playing from the cache meanwhile. The script tells the helper where playback
-- is once a second through a small file in %TEMP%; the helper reports back
-- through another one.

local prefetch_helper = utils.join_path(mp.get_script_directory(), 'prefetch.ps1')
local tmp_dir = os.getenv('TEMP') or os.getenv('TMP') or '.'
local pf = nil   -- { job, timer, seq, path, slow_seen, ahead, reached, state, status }

local function win_path(p) return (p:gsub('/', '\\')) end

local function write_text(path, text)
    local f = io.open(path, 'w')
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

local function pf_check_status()
    local d = read_all(pf.status)
    if not d then return end
    -- Ignore a status file caught half-written: it must end with 'end'.
    local count, slow, lead_at, lead =
        d:match('^(%d+)\r?\n([%d.]+)\r?\n(-?[%d.]+)\r?\n(-?[%d.]+)\r?\nend\r?\n')
    count, slow, lead_at, lead = tonumber(count), tonumber(slow), tonumber(lead_at), tonumber(lead)
    if not count then return end
    if count > pf.slow_seen then
        pf.slow_seen = count
        -- The position mpv reports lags by up to a second, so only call it
        -- covered with some margin to spare.
        if lead_at >= slow + 2 then
            msg.info(('prefetch: a disc read took %.1fs; %.0fs were read ahead, so playback was not affected')
                     :format(slow, lead_at))
        else
            msg.info(('prefetch: a disc read took %.1fs, with only %.1fs read ahead (playback may have stalled)')
                     :format(slow, math.max(0, lead_at)))
        end
    end
    if not pf.reached and lead >= pf.ahead * 0.9 then
        pf.reached = true
        msg.verbose(('prefetch: %.0fs read ahead'):format(lead))
    end
end

-- Tells the helper to stop reading (until the next position update). Used
-- when the title changes or playback seeks, so it doesn't keep the drive busy
-- on the old spot while mpv needs the new one. Doesn't touch the disc.
local function pf_hold()
    if not pf then return end
    pf.settle_until = mp.get_time() + 10
    pf.seq = pf.seq + 1
    write_text(pf.state, table.concat({ tostring(pf.seq), '', '0', '0', '', 'end', '' }, '\n'))
end

local function pf_update()
    if not pf then return end
    -- For the first seconds after playback starts, seeks or changes title,
    -- mpv is opening the new spot on the disc itself and needs all the drive
    -- can give; reading ahead there at the same time makes the drive serve
    -- two readers and stalls those first seconds. So wait them out.
    if mp.get_time() < (pf.settle_until or 0) then
        if not pf.settling then
            pf.settling = true
            pf.seq = pf.seq + 1
            write_text(pf.state, table.concat({ tostring(pf.seq), '', '0', '0', '', 'end', '' }, '\n'))
        end
        pf_check_status()
        return
    end
    pf.settling = false
    pf.seq = pf.seq + 1
    local letter = disc_drive_letter()
    local r
    if letter then
        local ok, res = pcall(map_position, letter:upper(), mp.get_property_number('time-pos'),
                              mp.get_property_number('duration'), current_playlist())
        if ok then r = res else msg.debug('prefetch: ' .. tostring(res)) end
    end
    local lines
    if r then
        lines = { tostring(pf.seq), win_path(r.path), ('%.0f'):format(r.offset), ('%.0f'):format(r.bps),
                  r.next and win_path(r.next) or '', 'end', '' }
        if r.path ~= pf.path then
            msg.verbose(('prefetch: %s item %d/%d, %s.m2ts (%.0f Mbps average, position from %s)')
                        :format(r.playlist, r.item, r.items, r.clip, r.bps * 8 / 1e6, r.how))
        end
        pf.path = r.path
    else
        lines = { tostring(pf.seq), '', '0', '0', '', 'end', '' }
        if pf.path ~= false then msg.verbose('prefetch: position on the disc not found, waiting') end
        pf.path = false
    end
    write_text(pf.state, table.concat(lines, '\n'))
    pf_check_status()
end

stop_prefetch = function(reason)
    if not pf then return end
    local p = pf
    pf = nil
    p.timer:kill()
    if p.job then mp.abort_async_command(p.job) end
    os.remove(p.state)
    os.remove(p.status)
    msg.verbose('prefetch: stopped (' .. reason .. ')')
end

start_prefetch = function()
    if pf or not o.prefetch or mp.get_property_bool('pause') then return end
    local path = mp.get_property('path', '') or ''
    if not (path:match('^bluray://') or path:match('^bd://')) then return end
    local letter = disc_drive_letter()
    if not letter then return end

    local ahead = math.max(5, tonumber(o.prefetch_ahead) or 30)
    local id = 'disc_keepalive_' .. (mp.get_property('pid') or '0')
    pf = { seq = 0, slow_seen = 0, ahead = ahead, settle_until = mp.get_time() + 10,
           state = utils.join_path(tmp_dir, id .. '_position.txt'),
           status = utils.join_path(tmp_dir, id .. '_status.txt') }
    os.remove(pf.status)
    pf_update()
    pf.timer = mp.add_periodic_timer(1, pf_update)

    local this = pf
    msg.verbose(('prefetch: reading %ds ahead of playback on %s:'):format(ahead, letter:upper()))
    this.job = mp.command_native_async({
        name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { 'powershell', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                 '-File', prefetch_helper, '-State', this.state, '-Status', this.status,
                 '-Ahead', tostring(ahead), '-ParentPid', mp.get_property('pid', '0') },
    }, function(_, result, err)
        if result and result.killed_by_us then return end
        local out = (((result and result.stdout) or '') .. ((result and result.stderr) or '')):gsub('%s+$', '')
        msg.warn(('prefetch helper exited (status %s): %s')
                 :format(tostring(result and result.status), out ~= '' and out or (err or '?')))
        if pf == this then
            this.job = nil
            stop_prefetch('helper exited')
        end
    end)
end

mp.register_event('playback-restart', function() if pf then pf_update() end end)
mp.register_event('seek', pf_hold)
mp.observe_property('current-edition', 'number', function()
    if pf then pf_hold(); pf_update() end
end)
mp.register_event('end-file', function() stop_prefetch('end of file') end)
mp.register_event('shutdown', function() stop_prefetch('shutdown') end)
-- Read the disc's playlists and entry-point maps before mpv opens the disc.
-- Reading them once playback has started makes the drive seek back and forth
-- between them and the video, which stalls the first seconds of playback.
mp.add_hook('on_load', 50, function()
    local path = mp.get_property('path', '') or ''
    local letter = disc_drive_letter()
    if letter and (path:match('^bluray://') or path:match('^bd://')) then
        local ok, err = pcall(preload_disc_info, letter:upper())
        if not ok then msg.verbose('could not read the disc\'s playlists: ' .. tostring(err)) end
    end
end)
mp.register_event('file-loaded', start_prefetch)

mp.observe_property('pause', 'bool', on_pause)
-- A disc opened paused (pause=yes, or a paused playlist) never changes the
-- pause state, so start the keepalive once the disc is loaded.
mp.register_event('file-loaded', function()
    if mp.get_property_bool('pause') then on_pause(nil, true) end
end)
mp.register_event('end-file', function() stop('end of file') end)
mp.register_event('shutdown', function() stop('shutdown') end)

mp.add_key_binding(nil, 'toggle', function()
    o.enabled = not o.enabled
    if not o.enabled then
        stop('disabled')
    elseif mp.get_property_bool('pause') then
        start(mp.get_property_number('time-pos'), mp.get_property_number('duration'),
              current_playlist())
    end
    mp.osd_message('disc_keepalive: ' .. (o.enabled and 'on' or 'off'), 2)
end)
