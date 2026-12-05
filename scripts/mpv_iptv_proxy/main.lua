-- scripts/mpv_iptv_proxy/main.lua
-- Cross-platform (Windows / macOS / Linux) self-contained mpv IPTV/HLS plugin.
-- Automatically spawns the bundled zero-dependency Python HLS proxy on a local
-- port when playing http(s) streams, injects minimal buffering & cross-platform
-- smooth-playback options when mpv.conf is empty, and reconnects on fatal drops.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local options = require("mp.options")

local opts = {
    upstream_proxy = "",
    prefer_port = 8899,
    fullscreen = false,
    lock_window_size = false,
}
options.read_options(opts, "mpv_iptv_proxy")

local is_windows = package.config:sub(1, 1) == "\\"
local platform = mp.get_property_native("platform")
if type(platform) ~= "string" or platform == "" then
    if is_windows then
        platform = "windows"
    elseif utils.file_info("/System/Library") then
        platform = "darwin"
    else
        platform = "linux"
    end
end
local script_dir = mp.get_script_directory()

if opts.fullscreen and (mp.get_property("options/fullscreen") or "no") == "no" then
    mp.set_property("options/fullscreen", "yes")
end
if opts.lock_window_size and (mp.get_property("options/auto-window-resize") or "yes") == "yes" then
    mp.set_property("options/auto-window-resize", "no")
end
if platform == "darwin" and (mp.get_property("options/vo") or "") == "" then
    -- macOS mpv gpu-next (macvk) drops to ~31-38 Hz whenever F9/F10 ASS overlays are shown;
    -- vo=gpu also needs hdr-compute-peak=no on MoltenVK to avoid HDR10/HLG compute-shader blue screen.
    mp.set_property("options/vo", "gpu")
    mp.set_property("options/hdr-compute-peak", "no")
end
local proxy_script = utils.join_path(script_dir, "mpv_iptv_proxy.py")
local mpv_pid = mp.get_property_number("pid") or 0

local tmp_dir = is_windows
    and (os.getenv("TEMP") or os.getenv("TMP") or script_dir)
    or (os.getenv("XDG_RUNTIME_DIR") or os.getenv("TMPDIR") or "/tmp")
local port_file = utils.join_path(tmp_dir, string.format("mpv_iptv_proxy_%d.port", mpv_pid))

local UA = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/124.0.0.0 Mobile Safari/537.36"

local proxy_port = nil
local proxy_starting = false
local wait_callbacks = {}

local active_url = nil
local active_title = nil
local active_is_hls = false
local active_is_live = false
local pending_reconnect_title = nil
local reconnect_target_url = nil
local internal_reload_url = nil
local reconnect_timer = nil
local retry_count = 0
local last_start_time = 0
local played_ok = false
local sid_overridden = false
local sid_changed_by_plugin = false

local function cancel_reconnect()
    if reconnect_timer then
        reconnect_timer:kill()
        reconnect_timer = nil
    end
end

local function is_http_url(url)
    return type(url) == "string" and url:match("^[Hh][Tt][Tt][Pp][Ss]?://") ~= nil
end

local function is_https_url(url)
    return type(url) == "string" and url:match("^[Hh][Tt][Tt][Pp][Ss]://") ~= nil
end

local function url_encode(str)
    return (tostring(str):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function is_hls_url(url)
    return type(url) == "string" and url:lower():find("m3u8", 1, true) ~= nil
end

local function is_live_push_url(url)
    if type(url) ~= "string" then
        return false
    end
    local low = url:lower()
    return low:find("/rtp/", 1, true) ~= nil
        or low:find("/udp/", 1, true) ~= nil
        or low:find("/rtsp/", 1, true) ~= nil
end

local function is_local_direct_stream(url)
    if type(url) ~= "string" or is_hls_url(url) then
        return false
    end
    local auth = url:match("^[Hh][Tt][Tt][Pp][Ss]?://([^/]+)")
    if not auth then
        return false
    end
    auth = auth:gsub("^.-@", "")
    local host = auth:match("^%[([^%]]+)%]") or auth:match("^([^:]+)")
    if not host then
        return false
    end
    host = host:lower()
    if host == "localhost" or host:sub(-6) == ".local" or host == "::1" then
        return true
    end
    local a, b = host:match("^(%d+)%.(%d+)%.%d+%.%d+$")
    if a then
        a, b = tonumber(a), tonumber(b)
        return a == 127 or a == 10 or (a == 192 and b == 168) or (a == 172 and b >= 16 and b <= 31)
    end
    return false
end

local function read_port_file()
    local f = io.open(port_file, "r")
    if not f then
        return nil
    end
    local s = f:read("*a")
    f:close()
    local n = tonumber(s and s:match("^%s*(%d+)%s*$"))
    if n and n > 0 and n < 65536 then
        return n
    end
    return nil
end

local cached_py = nil
local function find_python()
    if cached_py then
        return cached_py
    end
    local cands = is_windows
        and {"pythonw", "pyw", "python", "py"}
        or {"/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3", "python3"}
    local ver_chk = "import sys; raise SystemExit(0 if sys.version_info >= (3, 7) else 1)"
    for _, cand in ipairs(cands) do
        if is_windows or cand:sub(1, 1) ~= "/" or utils.file_info(cand) then
            local r = mp.command_native({
                name = "subprocess",
                args = {cand, "-c", ver_chk},
                playback_only = false,
                capture_stdout = true,
                capture_stderr = true,
            })
            if r and r.status == 0 then
                cached_py = cand
                return cand
            end
        end
    end
    return nil
end

local function finish_waiters(port)
    proxy_starting = false
    local cbs = wait_callbacks
    wait_callbacks = {}
    for _, cb in ipairs(cbs) do
        cb(port)
    end
end

local function ensure_proxy(cb)
    if proxy_port then
        -- Verify port_file still exists (proxy didn't crash)
        local p = read_port_file()
        if p == proxy_port then
            cb(proxy_port)
            return
        end
        proxy_port = nil
    end

    table.insert(wait_callbacks, cb)
    if proxy_starting then
        return
    end
    proxy_starting = true

    local py = find_python()
    if not py then
        msg.warn("Python 3 not found; falling back to direct playback")
        finish_waiters(nil)
        return
    end

    os.remove(port_file)
    local args = {
        py, "-u", proxy_script,
        "--prefer-port", tostring(math.max(0, math.floor(tonumber(opts.prefer_port) or 8899))),
        "--port", "0",
        "--port-file", port_file,
        "--parent-pid", tostring(mpv_pid),
    }
    if type(opts.upstream_proxy) == "string" and opts.upstream_proxy ~= "" then
        table.insert(args, "--upstream-proxy")
        table.insert(args, opts.upstream_proxy)
    end
    mp.command_native_async({
        name = "subprocess",
        args = args,
        playback_only = false,
        detach = true,
        capture_stdout = false,
        capture_stderr = false,
    }, function() end)

    local tries = 0
    local poll
    poll = mp.add_periodic_timer(0.05, function()
        tries = tries + 1
        local p = read_port_file()
        if p then
            poll:kill()
            proxy_port = p
            msg.info("HLS proxy ready on 127.0.0.1:" .. tostring(p))
            finish_waiters(p)
        elseif tries >= 80 then
            poll:kill()
            msg.warn("HLS proxy startup timeout; falling back to direct playback")
            finish_waiters(nil)
        end
    end)
end

local function apply_options(url, port)
    local hls = is_hls_url(url)
    local is_internal = (reconnect_target_url ~= nil and url == reconnect_target_url)
    if not is_internal and url ~= active_url then
        retry_count = 0
        pending_reconnect_title = nil
    end
    reconnect_target_url = nil
    internal_reload_url = nil
    active_url = url
    active_title = mp.get_property("force-media-title")
    if (not active_title or active_title == "") and is_internal and pending_reconnect_title then
        mp.set_property("file-local-options/force-media-title", pending_reconnect_title)
        active_title = pending_reconnect_title
    end
    pending_reconnect_title = nil
    active_is_hls = hls
    active_is_live = hls or is_live_push_url(url)
    played_ok = false

    local local_direct = is_local_direct_stream(url)
    local cur_proxy = mp.get_property("http-proxy") or ""
    if port and cur_proxy == "" and not local_direct then
        mp.set_property("file-local-options/http-proxy", "http://127.0.0.1:" .. tostring(port))
        if is_https_url(url) then
            -- Rewrite https:// entry to local HTTP endpoint so proxy can unwrap TLS,
            -- rewrite M3U8 playlists, prefetch segments, and emit monitor events.
            local open_url = string.format("http://127.0.0.1:%d/__open?url=%s", port, url_encode(url))
            mp.set_property("stream-open-filename", open_url)
        end
    end

    if not local_direct then
        -- Minimal buffering & timeout options (for empty mpv.conf);
        -- skip on LAN push streams (e.g. udpxy /rtp/) to prevent backpressure & audio PTS gaps.
        mp.set_property("file-local-options/cache", "yes")
        mp.set_property("file-local-options/demuxer-readahead-secs", "22")
        mp.set_property("file-local-options/demuxer-hysteresis-secs", "2")
        mp.set_property("file-local-options/cache-pause-initial", "yes")
        mp.set_property("file-local-options/cache-pause-wait", "1")
    end
    mp.set_property("file-local-options/network-timeout", "12")
    mp.set_property("file-local-options/user-agent", UA)

    if hls then
        mp.set_property("file-local-options/aid", "1")
        mp.set_property("file-local-options/demuxer-lavf-o", "live_start_index=-10")
        -- Embedded EIA-608/708 closed captions appear after frame 1 and trigger
        -- [lavf] refresh seek on sid=auto, wiping the entire HLS buffer.
        if (mp.get_property("options/sid") or "auto") == "auto" then
            mp.set_property("file-local-options/sid", "no")
            sid_overridden = true
        else
            sid_overridden = false
        end
    else
        sid_overridden = false
    end

    -- Cross-platform smooth decoding & refresh sync when mpv.conf leaves them at default
    if (mp.get_property("options/hwdec") or "no") == "no" then
        mp.set_property("file-local-options/hwdec", "auto-safe")
    end
    if (mp.get_property("options/video-sync") or "audio") == "audio" then
        mp.set_property("file-local-options/video-sync", "display-resample")
        mp.set_property("file-local-options/interpolation", "yes")
        mp.set_property("file-local-options/tscale", "oversample")
    end
end

mp.add_hook("on_load", 50, function(hook)
    cancel_reconnect()

    local url = mp.get_property("stream-open-filename")
    if sid_changed_by_plugin then
        sid_changed_by_plugin = false
        mp.set_property("sid", "auto")
    end
    if not is_http_url(url) then
        active_url = nil
        active_title = nil
        active_is_hls = false
        active_is_live = false
        pending_reconnect_title = nil
        reconnect_target_url = nil
        internal_reload_url = nil
        retry_count = 0
        played_ok = false
        return
    end

    local cur_proxy = mp.get_property("http-proxy") or ""
    if cur_proxy ~= "" or is_local_direct_stream(url) then
        apply_options(url, nil)
        return
    end

    hook:defer()
    ensure_proxy(function(port)
        apply_options(url, port)
        hook:cont()
    end)
end)

local watchdog_timer = nil
local last_watch_pos = nil
local stall_secs = 0

local function stop_watchdog()
    if watchdog_timer then
        watchdog_timer:kill()
        watchdog_timer = nil
    end
    last_watch_pos = nil
    stall_secs = 0
end

local function start_watchdog()
    stop_watchdog()
    watchdog_timer = mp.add_periodic_timer(3, function()
        if not active_url or not active_is_live or not played_ok then
            return
        end
        if mp.get_property_bool("idle-active") or mp.get_property_bool("pause") then
            stall_secs = 0
            return
        end
        local pos = mp.get_property_number("time-pos")
        if not pos then
            return
        end
        if last_watch_pos and math.abs(pos - last_watch_pos) < 0.05 then
            stall_secs = stall_secs + 3
            local stall_limit = active_is_hls and 20 or 9
            if stall_secs >= stall_limit then
                if mp.get_time() - last_start_time > 30 then
                    retry_count = 0
                end
                if retry_count >= 5 then
                    msg.warn("stall watchdog: max reload attempts (5) reached")
                    stop_watchdog()
                    return
                end
                retry_count = retry_count + 1
                local target_url = active_url
                pending_reconnect_title = active_title
                reconnect_target_url = target_url
                internal_reload_url = target_url
                stop_watchdog()
                msg.warn(string.format("playback stalled >=%ds, reloading (attempt %d/5)...", stall_limit, retry_count))
                mp.osd_message("直播流卡死，正在自动重连...", 2.5)
                mp.commandv("loadfile", target_url, "replace")
            end
        else
            last_watch_pos = pos
            stall_secs = 0
        end
    end)
end

mp.register_event("file-loaded", function()
    played_ok = true
    last_start_time = mp.get_time()
    if sid_overridden then
        local tracks = mp.get_property_native("track-list") or {}
        for _, t in ipairs(tracks) do
            if t.type == "sub" and t.codec ~= "eia_608" and t.codec ~= "eia_708" then
                mp.set_property_number("sid", t.id)
                sid_changed_by_plugin = true
                break
            end
        end
    end
    if active_url and not active_is_hls and mp.get_property("file-format") == "hls" then
        active_is_hls = true
        active_is_live = true
    elseif active_url and not active_is_hls then
        local seekable = mp.get_property_bool("seekable")
        local dur = mp.get_property_number("duration") or 0
        if seekable == false then
            active_is_live = true
        elseif seekable == true and dur > 0 then
            active_is_live = false
        end
    end
    if active_url and active_is_live then
        start_watchdog()
    end
end)

mp.register_event("end-file", function(ev)
    stop_watchdog()
    if not active_url or not active_is_live then
        return
    end
    if ev.reason ~= "eof" and ev.reason ~= "error" then
        if internal_reload_url then
            internal_reload_url = nil
        else
            retry_count = 0
        end
        return
    end

    if played_ok and (mp.get_time() - last_start_time > 30) then
        retry_count = 0
    end

    if retry_count >= 5 then
        msg.warn("max auto-reconnect attempts (5) reached")
        return
    end

    retry_count = retry_count + 1
    local delay = math.min(1.5 * retry_count, 5)
    local target_url = active_url
    pending_reconnect_title = active_title
    reconnect_target_url = target_url

    msg.warn(string.format("stream ended (%s), reconnecting in %.1fs (attempt %d/5)...",
        tostring(ev.reason), delay, retry_count))
    mp.osd_message(string.format("直播流中断，%.1fs 后自动重连 (%d/5)...", delay, retry_count), delay + 0.5)

    cancel_reconnect()
    reconnect_timer = mp.add_timeout(delay, function()
        reconnect_timer = nil
        internal_reload_url = target_url
        mp.commandv("loadfile", target_url, "replace")
    end)
end)

-- ---------------------------------------------------------------------------
-- Live Request Packet Monitor (F10: On-screen ASS OSD | Alt+O: Web Dashboard)
-- ---------------------------------------------------------------------------
local osd_overlay = mp.create_osd_overlay("ass-events")
osd_overlay.res_x = 1280
osd_overlay.res_y = 720
local monitor_on = false
local monitor_timer = nil
local monitor_busy = false

local curl_bin = "curl"
if is_windows then
    local win_curl = (os.getenv("SystemRoot") or "C:\\Windows") .. "\\System32\\curl.exe"
    if utils.file_info(win_curl) then
        curl_bin = win_curl
    end
else
    for _, cand in ipairs({"/usr/bin/curl", "/opt/homebrew/bin/curl", "/usr/local/bin/curl"}) do
        if utils.file_info(cand) then
            curl_bin = cand
            break
        end
    end
end

local function active_monitor_port()
    if proxy_port then
        return proxy_port
    end
    local hp = mp.get_property("http-proxy") or ""
    local p = hp:match("127%.0%.0%.1:(%d+)") or hp:match("localhost:(%d+)")
    return p and tonumber(p) or nil
end

local function ass_esc(s)
    return tostring(s or ""):gsub("[{}\\]", "")
end

local function fmt_bytes(b)
    b = tonumber(b) or 0
    if b <= 0 then return "-" end
    if b < 1024 then return string.format("%dB", b) end
    if b < 1048576 then return string.format("%.0fK", b / 1024) end
    return string.format("%.2fM", b / 1048576)
end

local STAGE_COLOR = {
    CACHE    = "{\\c&H64D356&}", -- green (BGR in ASS)
    PREFETCH = "{\\c&HFFC079&}", -- cyan-blue
    UPSTREAM = "{\\c&HFFA658&}", -- blue
    STREAM   = "{\\c&HC9D158&}", -- teal
    M3U8     = "{\\c&H41B3E3&}", -- yellow
    MASTER   = "{\\c&H41B3E3&}", -- yellow
    RETRY    = "{\\c&H57A6FF&}", -- orange
    REFRESH  = "{\\c&H57A6FF&}", -- orange
    ERR      = "{\\c&H727BFF&}", -- red
}

local osd_font = (platform == "windows") and "Consolas"
    or ((platform == "darwin") and "Menlo" or "monospace")

local function utf8_tail(s, max_bytes)
    s = tostring(s or "")
    if #s <= max_bytes then
        return s
    end
    local idx = #s - max_bytes + 1
    while idx <= #s do
        local b = s:byte(idx)
        if b < 0x80 or b >= 0xC0 then
            break
        end
        idx = idx + 1
    end
    return ".." .. s:sub(idx)
end

local last_monitor_osd = nil

local function set_monitor_osd(text)
    if text ~= last_monitor_osd then
        last_monitor_osd = text
        osd_overlay.data = text
        osd_overlay:update()
    end
end

local function render_osd(data)
    if not monitor_on then
        return
    end
    local s = data.stats or {}
    local mem = tonumber(s.mem_hits) or 0
    local up = tonumber(s.upstream_ok) or 0
    local tot = mem + up
    local hit_pct = tot > 0 and math.floor(mem * 100 / tot + 0.5) or 0
    local ka = tonumber(s.keepalive_reused) or 0
    local ntcp = tonumber(s.new_tcp) or 0
    local ka_tot = ka + ntcp
    local ka_pct = ka_tot > 0 and math.floor(ka * 100 / ka_tot + 0.5) or 0

    local lines = {}
    table.insert(lines, string.format(
        "{\\an7\\fn%s\\fs13\\bord0.8\\shad0\\1c&HFFFFFF&\\3c&H101010&\\b1}"
        .. "IPTV Proxy (mpv_iptv_proxy)  127.0.0.1:%s  |  Upstream: %s  |  Web: http://127.0.0.1:%s/__ui{\\b0}",
        osd_font, tostring(data.port or "?"), ass_esc(data.upstream_proxy or "direct"), tostring(data.port or "?")
    ))
    table.insert(lines, string.format(
        "{\\c&HCCCCCC&}Cache: %d (%d%%)  |  Prefetch: %d  |  KeepAlive: %d/%d (%d%%)  |  Retry: %d  |  Refresh: %d  |  Err: %d",
        mem, hit_pct, tonumber(s.prefetch_ok) or 0, ka, ka_tot, ka_pct,
        tonumber(s.retries) or 0, tonumber(s.refreshes) or 0, tonumber(s.errors) or 0
    ))

    local evs = data.events or {}
    for i = #evs, 1, -1 do
        local e = evs[i]
        local col = STAGE_COLOR[e.stage] or "{\\c&HFFFFFF&}"
        local conn = e.conn == "keepalive" and "KA" or (e.conn == "new" and "NEW" or (e.conn == "mem" and "MEM" or "-"))
        local name = ass_esc(utf8_tail(e.name, 34))
        local note = (e.note and e.note ~= "") and ("  [" .. ass_esc(e.note) .. "]") or ""
        table.insert(lines, string.format(
            "{\\c&H999999&}%s  %s%-8s{\\c&HFFFFFF&} %3s  %-3s  %6.1fms  %6s  %-36s  {\\c&HAAAAAA&}%s%s",
            ass_esc(e.ts), col, ass_esc(e.stage),
            tostring(e.code == 0 and "ERR" or e.code), conn,
            tonumber(e.ms) or 0, fmt_bytes(e.bytes),
            name, ass_esc(e.host), note
        ))
    end

    set_monitor_osd(table.concat(lines, "\\N"))
end

local function poll_monitor()
    if not monitor_on or monitor_busy then
        return
    end
    local port = active_monitor_port()
    if not port then
        set_monitor_osd("{\\an7\\fs14\\bord0.8\\1c&H57A6FF&}IPTV Proxy 未启动（仅在播放 http(s) 流时自动启动）")
        return
    end
    monitor_busy = true
    mp.command_native_async({
        name = "subprocess",
        args = {curl_bin, "-s", "--max-time", "1",
                string.format("http://127.0.0.1:%d/__events?limit=8", port)},
        playback_only = false,
        capture_stdout = true,
        capture_stderr = false,
    }, function(ok, res)
        monitor_busy = false
        if not monitor_on or not ok or not res or res.status ~= 0 or not res.stdout then
            return
        end
        local data = utils.parse_json(res.stdout)
        if type(data) == "table" then
            render_osd(data)
        end
    end)
end

local function stop_monitor()
    monitor_on = false
    last_monitor_osd = nil
    if monitor_timer then
        monitor_timer:kill()
        monitor_timer = nil
    end
    osd_overlay:remove()
end

local function toggle_monitor()
    if monitor_on then
        stop_monitor()
        mp.osd_message("已关闭请求包监控 (F10)", 1.5)
    else
        monitor_on = true
        last_monitor_osd = nil
        poll_monitor()
        monitor_timer = mp.add_periodic_timer(1.5, poll_monitor)
    end
end

local function open_ui()
    local port = active_monitor_port()
    if not port then
        mp.osd_message("IPTV Proxy 尚未启动（请先播放网络直播流）", 2.5)
        return
    end
    local url = string.format("http://127.0.0.1:%d/__ui", port)
    local args
    if platform == "windows" then
        args = {"rundll32.exe", "url.dll,FileProtocolHandler", url}
    elseif platform == "darwin" then
        args = {"open", url}
    else
        args = {"xdg-open", url}
    end
    mp.command_native_async({
        name = "subprocess",
        args = args,
        playback_only = false,
        detach = true,
    }, function() end)
    mp.osd_message("已打开网页监控: " .. url, 2.5)
end

mp.add_key_binding("F10", "toggle_monitor", toggle_monitor)
mp.add_key_binding("Alt+o", "open_ui", open_ui)

mp.register_event("shutdown", function()
    stop_watchdog()
    stop_monitor()
    cancel_reconnect()
    os.remove(port_file)
end)
