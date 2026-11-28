-- scripts/mpv_iptv_menu/main.lua
-- Cross-platform (Windows / macOS / Linux) multi-M3U subscription manager & channel drawer for mpv.
-- Works seamlessly with scripts/mpv_iptv_proxy/ (loadfile automatically triggers mpv_iptv_proxy on_load).

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local options = require("mp.options")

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
local fetch_script = utils.join_path(script_dir, "fetch_m3u.py")

local opts = {
    sources_file = "script-opts/iptv_sources.txt",
    cache_ttl_mins = 360,
    proxy = "auto",
    auto_open_on_idle = true,
    resume_last = false,
    page_size = 14,
    font = "",
    hotkey_menu = "F9",
    hotkey_menu_alt = "TAB",
    hotkey_fav = "Alt+f",
    hotkey_copy = "Ctrl+c",
    hotkey_copy_alt = "Alt+c",
    hotkey_refresh = "Ctrl+r",
    hotkey_prev = "PGUP",
    hotkey_next = "PGDWN",
    hotkey_back = "BS",
}
options.read_options(opts, "mpv_iptv_menu")

local function resolve_mpv_dir()
    local scripts_dir = utils.split_path(script_dir:gsub("[/\\]+$", ""))
    scripts_dir = scripts_dir:gsub("[/\\]+$", "")
    local parent_dir, dir_name = utils.split_path(scripts_dir)
    if dir_name == "scripts" and parent_dir ~= "" then
        return parent_dir:gsub("[/\\]+$", "")
    end
    local p = mp.command_native({"expand-path", "~~/"})
    if type(p) == "string" and p ~= "" then
        return p:gsub("[/\\]+$", "")
    end
    return script_dir:gsub("[/\\]+$", "")
end

local mpv_dir = resolve_mpv_dir()
local function resolve_path(rel_or_abs)
    if rel_or_abs:match("^~~") or rel_or_abs:match("^~[/\\]") then
        local exp = mp.command_native({"expand-path", rel_or_abs})
        if type(exp) == "string" and exp ~= "" then
            return exp
        end
    end
    if rel_or_abs:match("^[/\\]") or rel_or_abs:match("^[A-Za-z]:[/\\]") then
        return rel_or_abs
    end
    return utils.join_path(mpv_dir, rel_or_abs)
end

local function dir_writable(dir)
    if not dir or dir == "" then return false end
    local probe = utils.join_path(dir, ".write_test")
    local f = io.open(probe, "wb")
    if f then
        f:close()
        os.remove(probe)
        return true
    end
    return false
end

local function resolve_cache_dir()
    local local_cache = utils.join_path(script_dir, "_cache")
    if utils.file_info(local_cache) and dir_writable(local_cache) then
        return local_cache
    end
    if dir_writable(script_dir) then
        return local_cache
    end
    local state_dir = mp.command_native({"expand-path", "~~state/"})
    if type(state_dir) == "string" and state_dir ~= "" then
        return utils.join_path(state_dir:gsub("[/\\]+$", ""), "mpv_iptv_menu_cache")
    end
    local fallback_base = is_windows
        and (os.getenv("LOCALAPPDATA") or os.getenv("TEMP") or script_dir)
        or (os.getenv("XDG_CACHE_HOME") or ((os.getenv("HOME") or "/tmp") .. "/.cache"))
    return utils.join_path(fallback_base, "mpv_iptv_menu")
end

local sources_file = resolve_path(opts.sources_file)
local cache_dir = resolve_cache_dir()
local catalog_file = utils.join_path(cache_dir, "catalog.json")
local user_data_file = utils.join_path(cache_dir, "user_data.json")
local progress_file = utils.join_path(cache_dir, "sync_progress.json")

local RES_W, RES_H = 1280, 720
local PAGE_SIZE = math.max(8, math.min(14, tonumber(opts.page_size) or 14))

-- ---------------------------------------------------------------------------
-- Python discovery (cross-platform)
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- Data state: catalog, favorites, recent history
-- ---------------------------------------------------------------------------
local catalog = { sources = {}, total_channels = 0, errors = {} }
local user_data = { favorites = {}, recent = {} }
local fav_urls = {}

local function read_json_file(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local s = f:read("*a")
    f:close()
    if not s or s == "" then
        return nil
    end
    local ok, data = pcall(utils.parse_json, s)
    if ok and type(data) == "table" then
        return data
    end
    return nil
end

local function write_json_file(path, tbl)
    local enc = utils.format_json(tbl)
    if not enc then
        return
    end
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then
        return
    end
    f:write(enc)
    f:close()
    os.remove(path)
    os.rename(tmp, path)
end

local function rebuild_fav_map()
    fav_urls = {}
    for _, ch in ipairs(user_data.favorites or {}) do
        if ch.url then
            fav_urls[ch.url] = true
        end
    end
end

local function load_user_data()
    local d = read_json_file(user_data_file)
    if type(d) == "table" then
        user_data.favorites = type(d.favorites) == "table" and d.favorites or {}
        user_data.recent = type(d.recent) == "table" and d.recent or {}
    else
        user_data = { favorites = {}, recent = {} }
    end
    rebuild_fav_map()
end

local function save_user_data()
    write_json_file(user_data_file, user_data)
end

local function load_catalog()
    local d = read_json_file(catalog_file)
    if type(d) == "table" and type(d.sources) == "table" then
        catalog = d
        return true
    end
    return false
end

-- ---------------------------------------------------------------------------
-- UI State & Filtered Views
-- ---------------------------------------------------------------------------
local overlay = mp.create_osd_overlay("ass-events")
overlay.res_x = RES_W
overlay.res_y = RES_H

local menu_open = false
local syncing = false
local sync_msg = ""
local sync_progress = {}
local sync_poll_timer = nil
local force_sync_active = false
local focus_col = "channels"   -- "groups" or "channels"
local search_mode = false
local prev_input_ime = nil
local search_query = ""

local function set_search_mode(enabled)
    local want = enabled == true
    if want == search_mode then
        return
    end
    search_mode = want
    if want then
        if prev_input_ime == nil then
            local ok, cur = pcall(mp.get_property_native, "input-ime")
            if ok then
                prev_input_ime = cur == true
            end
        end
        pcall(mp.set_property_bool, "input-ime", true)
    elseif prev_input_ime ~= nil then
        pcall(mp.set_property_bool, "input-ime", prev_input_ime)
        prev_input_ime = nil
    end
end

local tabs = {}          -- { kind="fav"|"recent"|"all"|"src", id=..., name=..., src_idx=... }
local tab_idx = 1
local initial_tab_picked = false
local tab_scroll = 1
local tab_state = {}     -- [tab_key] -> { group_idx, group_scroll, chan_idx, chan_scroll }
local groups_view = {}   -- { name=..., count=... }
local group_idx = 1
local group_scroll = 0
local channels_view = {} -- { name=..., group=..., url=..., source=... }
local chan_idx = 1
local chan_scroll = 0

local current_channel = nil
local previous_channel = nil
local pending_play = nil

local function build_tabs()
    tabs = {}
    table.insert(tabs, { kind = "fav", name = string.format("收藏(%d)", #(user_data.favorites or {})) })
    table.insert(tabs, { kind = "recent", name = string.format("最近(%d)", #(user_data.recent or {})) })
    local srcs = catalog.sources or {}
    if #srcs > 1 then
        table.insert(tabs, { kind = "all", name = string.format("全部(%d)", tonumber(catalog.total_channels) or 0) })
    end
    for i, s in ipairs(srcs) do
        table.insert(tabs, {
            kind = "src",
            src_idx = i,
            src_id = s.id,
            name = string.format("%s(%d)", s.name or ("源" .. i), tonumber(s.count) or 0),
            raw_name = s.name or ("源" .. i),
        })
    end
    if not initial_tab_picked and (#srcs > 0 or #(user_data.recent or {}) > 0 or #(user_data.favorites or {}) > 0) then
        initial_tab_picked = true
        if #(user_data.favorites or {}) > 0 then
            tab_idx = 1
        elseif #(user_data.recent or {}) > 0 then
            tab_idx = 2
        elseif #srcs == 1 then
            tab_idx = 3
        elseif #srcs > 1 then
            tab_idx = 4
        end
    end
    if tab_idx > #tabs then
        tab_idx = math.max(1, #tabs)
    end
end

local function split_terms(q)
    local terms = {}
    for w in (q or ""):lower():gmatch("%S+") do
        table.insert(terms, w)
    end
    return terms
end

local function match_terms(terms, ch, src_name)
    if #terms == 0 then
        return true
    end
    local hay = ((ch.name or "") .. " " .. (ch.group or "") .. " " .. (src_name or "")):lower()
    for _, t in ipairs(terms) do
        if not hay:find(t, 1, true) then
            return false
        end
    end
    return true
end

local function rebuild_groups()
    groups_view = {}
    local cur_tab = tabs[tab_idx]
    if not cur_tab then
        return
    end

    if cur_tab.kind == "fav" then
        table.insert(groups_view, { name = "全部收藏", count = #(user_data.favorites or {}) })
    elseif cur_tab.kind == "recent" then
        table.insert(groups_view, { name = "最近观看", count = #(user_data.recent or {}) })
    elseif cur_tab.kind == "src" then
        local src = catalog.sources[cur_tab.src_idx]
        local total = src and (tonumber(src.count) or 0) or 0
        table.insert(groups_view, { name = "全部频道", count = total })
        if src and type(src.groups) == "table" then
            for _, g in ipairs(src.groups) do
                table.insert(groups_view, { name = g.name, count = tonumber(g.count) or 0 })
            end
        end
    elseif cur_tab.kind == "all" then
        table.insert(groups_view, { name = "全部频道", count = tonumber(catalog.total_channels) or 0 })
        local seen = {}
        for _, src in ipairs(catalog.sources or {}) do
            for _, g in ipairs(src.groups or {}) do
                if not seen[g.name] then
                    seen[g.name] = { name = g.name, count = tonumber(g.count) or 0 }
                    table.insert(groups_view, seen[g.name])
                else
                    seen[g.name].count = seen[g.name].count + (tonumber(g.count) or 0)
                end
            end
        end
    end

    if group_idx < 1 or group_idx > #groups_view then
        group_idx = 1
    end
    if group_scroll > math.max(0, #groups_view - PAGE_SIZE) then
        group_scroll = math.max(0, #groups_view - PAGE_SIZE)
    end
end

local function rebuild_channels()
    channels_view = {}
    local cur_tab = tabs[tab_idx]
    if not cur_tab then
        return
    end

    local terms = split_terms(search_query)
    local searching = #terms > 0

    local function push_list(list, src_label, filter_group)
        for _, ch in ipairs(list or {}) do
            if (not filter_group or ch.group == filter_group) and match_terms(terms, ch, src_label) then
                table.insert(channels_view, {
                    name = ch.name,
                    group = ch.group or "未分组",
                    url = ch.url,
                    source = src_label or ch.source or "",
                })
            end
        end
    end

    if searching then
        -- 搜索模式下跨所有 M3U 订阅源查找（若在收藏/最近标签下，则搜收藏/最近）
        if cur_tab.kind == "fav" then
            push_list(user_data.favorites, nil, nil)
        elseif cur_tab.kind == "recent" then
            push_list(user_data.recent, nil, nil)
        else
            for _, src in ipairs(catalog.sources or {}) do
                push_list(src.channels, src.name, nil)
            end
        end
    else
        local grp = groups_view[group_idx]
        local filter_g = (grp and group_idx > 1) and grp.name or nil
        if cur_tab.kind == "fav" then
            push_list(user_data.favorites, nil, nil)
        elseif cur_tab.kind == "recent" then
            push_list(user_data.recent, nil, nil)
        elseif cur_tab.kind == "src" then
            local src = catalog.sources[cur_tab.src_idx]
            if src then
                push_list(src.channels, src.name, filter_g)
            end
        elseif cur_tab.kind == "all" then
            for _, src in ipairs(catalog.sources or {}) do
                push_list(src.channels, src.name, filter_g)
            end
        end
    end

    if #channels_view == 0 then
        chan_idx = 0
        chan_scroll = 0
    else
        if chan_idx < 1 or chan_idx > #channels_view then
            chan_idx = 1
        end
        if chan_idx - 1 < chan_scroll then
            chan_scroll = chan_idx - 1
        elseif chan_idx > chan_scroll + PAGE_SIZE then
            chan_scroll = chan_idx - PAGE_SIZE
        end
        chan_scroll = math.max(0, math.min(chan_scroll, math.max(0, #channels_view - PAGE_SIZE)))
    end
end

local function refresh_views()
    build_tabs()
    rebuild_groups()
    rebuild_channels()
end

-- ---------------------------------------------------------------------------
-- Playback helpers
-- ---------------------------------------------------------------------------
local function record_recent(ch)
    if not ch or not ch.url then
        return
    end
    local out = {
        { name = ch.name, group = ch.group or "", url = ch.url, source = ch.source or "" }
    }
    for _, item in ipairs(user_data.recent or {}) do
        if item.url ~= ch.url and #out < 40 then
            table.insert(out, item)
        end
    end
    user_data.recent = out
    save_user_data()
end

local close_menu, render_menu

local function is_same_channel(a, b)
    if not a or not b or a.url ~= b.url then
        return false
    end
    if a.name and b.name and a.name ~= b.name then
        return false
    end
    if a.source and a.source ~= "" and b.source and b.source ~= "" and a.source ~= b.source then
        return false
    end
    return true
end

local function play_channel(ch, keep_menu)
    if not ch or not ch.url then
        return
    end
    if current_channel and not is_same_channel(current_channel, ch) then
        previous_channel = current_channel
    end
    current_channel = {
        name = ch.name,
        group = ch.group or "",
        url = ch.url,
        source = ch.source or "",
    }
    pending_play = current_channel
    record_recent(current_channel)
    if not keep_menu and menu_open then
        -- 关闭菜单并解除模态键捕获，避免 PgUp/PgDn 等按键继续被隐藏菜单拦截
        close_menu()
    end
    mp.osd_message("正在切换: " .. (ch.name or ch.url), 2.5)
    mp.commandv("loadfile", ch.url, "replace")
end

local function toggle_favorite(ch)
    if not ch or not ch.url then
        return
    end
    local idx = nil
    for i, item in ipairs(user_data.favorites or {}) do
        if item.url == ch.url then
            idx = i
            break
        end
    end
    if idx then
        table.remove(user_data.favorites, idx)
        mp.osd_message("已取消收藏: " .. (ch.name or ""), 1.8)
    else
        table.insert(user_data.favorites, 1, {
            name = ch.name,
            group = ch.group or "",
            url = ch.url,
            source = ch.source or "",
        })
        mp.osd_message("已加入收藏 ★: " .. (ch.name or ""), 1.8)
    end
    rebuild_fav_map()
    save_user_data()
    if menu_open then
        refresh_views()
    end
end

local function copy_to_clipboard(text)
    if type(text) ~= "string" or text == "" then
        return false
    end
    local ok = pcall(mp.set_property, "clipboard/text", text)
    if ok then
        local chk_ok, got = pcall(mp.get_property, "clipboard/text")
        if chk_ok and got == text then
            return true
        end
    end
    local cmds
    if platform == "windows" then
        cmds = { {"clip"} }
    elseif platform == "darwin" then
        cmds = { {"pbcopy"} }
    else
        cmds = {
            {"wl-copy"},
            {"xclip", "-selection", "clipboard"},
            {"xsel", "--clipboard", "--input"},
        }
    end
    for _, cmd in ipairs(cmds) do
        local r = mp.command_native({
            name = "subprocess",
            args = cmd,
            stdin_data = text,
            playback_only = false,
            capture_stdout = false,
            capture_stderr = false,
        })
        if r and r.status == 0 then
            return true
        end
    end
    return false
end

local function read_from_clipboard()
    local ok, clip = pcall(mp.get_property, "clipboard/text")
    if ok and type(clip) == "string" and clip ~= "" then
        return clip
    end
    local cmds
    if platform == "windows" then
        cmds = { {"powershell", "-NoProfile", "-Command",
            "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; Get-Clipboard"} }
    elseif platform == "darwin" then
        cmds = { {"pbpaste"} }
    else
        cmds = {
            {"wl-paste", "--no-newline"},
            {"xclip", "-o", "-selection", "clipboard"},
            {"xsel", "-ob"},
        }
    end
    for _, cmd in ipairs(cmds) do
        local r = mp.command_native({
            name = "subprocess",
            args = cmd,
            playback_only = false,
            capture_stdout = true,
            capture_stderr = false,
        })
        if r and r.status == 0 and type(r.stdout) == "string" and r.stdout ~= "" then
            return r.stdout
        end
    end
    return nil
end

local function copy_channel_url(ch)
    local url = type(ch) == "table" and ch.url or (type(ch) == "string" and ch or nil)
    local label = type(ch) == "table" and ch.name or nil
    if not url or url == "" then
        mp.osd_message("当前没有可复制的频道地址", 1.8)
        return
    end
    if copy_to_clipboard(url) then
        local title = (label and label ~= "") and (label .. "\n") or ""
        mp.osd_message("已复制频道地址:\n" .. title .. url, 2.5)
        if menu_open then
            sync_msg = "已复制: " .. (label and label ~= "" and label or url)
            render_menu()
        end
    else
        mp.osd_message("复制到剪贴板失败", 2.0)
    end
end

-- Run BEFORE mpv_iptv_proxy on_load (priority 50) so mpv_iptv_proxy captures force-media-title
mp.add_hook("on_load", 45, function()
    local url = mp.get_property("stream-open-filename")
    if pending_play and url == pending_play.url and pending_play.name and pending_play.name ~= "" then
        mp.set_property("file-local-options/force-media-title", pending_play.name)
    end
end)

-- ---------------------------------------------------------------------------
-- ASS OSD Rendering (1280x720 virtual coordinate space)
-- ---------------------------------------------------------------------------
local UI_FONT = (type(opts.font) == "string" and opts.font ~= "")
    and opts.font
    or ((platform == "windows") and "Microsoft YaHei UI"
        or ((platform == "darwin") and "PingFang SC" or "Noto Sans CJK SC"))

local function ass_esc(s)
    return tostring(s or ""):gsub("\\", ""):gsub("{", "("):gsub("}", ")")
end

local function display_cols(s)
    s = tostring(s or "")
    local cols = 0
    local i = 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        local n = 1
        if b >= 0xF0 then n = 4
        elseif b >= 0xE0 then n = 3
        elseif b >= 0xC0 then n = 2
        end
        cols = cols + (n > 1 and 2 or 1)
        i = i + n
    end
    return cols
end

local function utf8_trunc(s, max_chars)
    s = tostring(s or "")
    local chars = 0
    local i = 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        local n = 1
        if b >= 0xF0 then n = 4
        elseif b >= 0xE0 then n = 3
        elseif b >= 0xC0 then n = 2
        end
        chars = chars + 1
        if chars > max_chars then
            return s:sub(1, i - 1) .. ".."
        end
        i = i + n
    end
    return s
end

local function utf8_pop(s)
    if not s or #s == 0 then
        return ""
    end
    local i = #s
    while i > 1 do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then
            break
        end
        i = i - 1
    end
    return s:sub(1, i - 1)
end

local function rect(x1, y1, x2, y2, color_bgr, alpha_hex, border_col, border_w)
    local bw = border_w or 0
    local bc = border_col and string.format("\\3c&H%s&", border_col) or ""
    return string.format(
        "{\\pos(0,0)\\an7\\p1\\bord%s\\shad0\\1c&H%s&\\1a&H%s&%s}m %d %d l %d %d %d %d %d %d{\\p0}",
        tostring(bw), color_bgr, alpha_hex or "00", bc,
        x1, y1, x2, y1, x2, y2, x1, y2
    )
end

local function txt(x, y, align, size, color_bgr, content, bold)
    local b = bold and "\\b1" or "\\b0"
    return string.format(
        "{\\pos(%d,%d)\\an%d\\fn%s\\fs%d\\bord0\\shad0\\1c&H%s&%s}%s",
        x, y, align, UI_FONT, size, color_bgr, b, content
    )
end

-- Layout geometry constants (shared between render & mouse hit-testing)
local PANEL_X1, PANEL_Y1, PANEL_X2, PANEL_Y2 = 64, 34, 1216, 686
local TAB_Y1, TAB_Y2 = 88, 122
local SEARCH_Y1, SEARCH_Y2 = 132, 166
local GRP_X1, GRP_X2 = 82, 344
local CHN_X1, CHN_X2 = 360, 1198
local LIST_Y1, ROW_H = 180, 32

local tab_rects = {}

render_menu = function()
    if not menu_open then
        return
    end
    local lines = {}

    -- Backdrop panel
    table.insert(lines, rect(PANEL_X1, PANEL_Y1, PANEL_X2, PANEL_Y2, "181310", "14", "403630", 1.5))

    -- Header bar
    table.insert(lines, rect(PANEL_X1, PANEL_Y1, PANEL_X2, 78, "241D18", "08"))
    table.insert(lines, txt(84, 56, 4, 22, "FFFFFF", "IPTV 订阅系统", true))

    local status_str
    if syncing then
        status_str = (sync_msg ~= "") and sync_msg or "正在同步远程 M3U 订阅..."
    elseif sync_msg ~= "" then
        status_str = sync_msg
    else
        status_str = string.format("共 %d 份订阅 · %d 个频道", #(catalog.sources or {}), tonumber(catalog.total_channels) or 0)
    end
    table.insert(lines, txt(1196, 56, 6, 14, syncing and "41B3E3" or "B5ACA4", ass_esc(utf8_trunc(status_str, 46)), false))

    -- Source Tabs (按显示列宽排版，支持超过宽度时自动左右滑动)
    tab_rects = {}
    local tab_items = {}
    for i, t in ipairs(tabs) do
        local st = (syncing and t.kind == "src")
            and ((t.src_id and sync_progress[t.src_id]) or sync_progress[t.raw_name]) or nil
        local raw_title = t.name
        if st == "fetching" or st == "pending" then
            raw_title = "↻ " .. (t.raw_name or t.name)
        elseif st == "updated" or st == "cached" or st == "local" then
            raw_title = "✓ " .. t.name
        elseif st == "error" or st == "stale_cache" then
            raw_title = "✗ " .. (t.raw_name or t.name)
        end
        local label = utf8_trunc(raw_title, 15)
        local w = math.max(68, math.min(195, display_cols(label) * 8 + 22))
        tab_items[i] = { label = label, w = w, st = st }
    end

    if tab_idx < tab_scroll then
        tab_scroll = tab_idx
    end
    local max_x = 1198
    local gap = 6
    local function fit_from(start_i)
        local x = (start_i > 1) and 100 or 82
        local last_i = start_i - 1
        for i = start_i, #tab_items do
            local right_limit = (i < #tab_items) and (max_x - 20) or max_x
            if x + tab_items[i].w > right_limit and i > start_i then
                break
            end
            x = x + tab_items[i].w + gap
            last_i = i
        end
        return last_i
    end
    while tab_scroll < tab_idx and fit_from(tab_scroll) < tab_idx do
        tab_scroll = tab_scroll + 1
    end

    local tx = (tab_scroll > 1) and 100 or 82
    if tab_scroll > 1 then
        table.insert(lines, txt(86, 105, 4, 16, "9E968E", "‹", true))
    end
    local last_drawn = tab_scroll - 1
    for i = tab_scroll, #tab_items do
        local item = tab_items[i]
        local right_limit = (i < #tab_items) and (max_x - 20) or max_x
        if tx + item.w > right_limit and i > tab_scroll then
            break
        end
        local active = (i == tab_idx)
        local bcol = active and "F5A45B" or "3D332B"
        local tcol = active and "FFFFFF" or "C8C0B8"
        if item.st == "fetching" or item.st == "pending" then
            bcol = "41B3E3"
            tcol = "7DD3FC"
        elseif item.st == "updated" then
            bcol = active and "F5A45B" or "64D356"
            tcol = active and "FFFFFF" or "86EFAC"
        elseif item.st == "error" or item.st == "stale_cache" then
            bcol = "727BFF"
            tcol = "FCA5A5"
        end
        table.insert(lines, rect(tx, TAB_Y1, tx + item.w, TAB_Y2,
            active and "D87E3B" or "2C241E", active and "10" or "20",
            bcol, 1))
        table.insert(lines, txt(math.floor(tx + item.w / 2), 105, 5, 15,
            tcol, ass_esc(item.label), active))
        tab_rects[i] = { x1 = tx, y1 = TAB_Y1, x2 = tx + item.w, y2 = TAB_Y2 }
        tx = tx + item.w + gap
        last_drawn = i
    end
    if last_drawn < #tab_items then
        table.insert(lines, txt(1194, 105, 6, 16, "9E968E", "›", true))
    end

    -- Search bar + Action buttons
    local cur_tab = tabs[tab_idx]
    local has_cur_src = (cur_tab and cur_tab.kind == "src")
    local search_x2 = has_cur_src and 868 or 976
    table.insert(lines, rect(82, SEARCH_Y1, search_x2, SEARCH_Y2,
        search_mode and "2E2620" or "221C17", "15",
        search_mode and "F5A45B" or "3B322B", search_mode and 1.5 or 1))
    local s_text
    if search_mode then
        s_text = "搜索: " .. ass_esc(search_query) .. "_   (支持中文输入法 / " .. (platform == "darwin" and "Cmd+V" or "Ctrl+V") .. " 粘贴)"
    elseif search_query ~= "" then
        s_text = "搜索结果: " .. ass_esc(search_query) .. "  (按 Esc 清空)"
    else
        s_text = "按 / 或 F 搜索频道（支持中文输入法 / " .. (platform == "darwin" and "Cmd+V" or "Ctrl+V") .. " 粘贴 / 空格多词）"
    end
    table.insert(lines, txt(96, 149, 4, 15,
        (search_mode or search_query ~= "") and "FFFFFF" or "888078", s_text, false))

    -- Action pills: Refresh current / Refresh all / Edit sources
    if has_cur_src then
        table.insert(lines, rect(878, SEARCH_Y1, 978, SEARCH_Y2, "2D2520", "15", "453B33", 1))
        table.insert(lines, txt(928, 149, 5, 14, "7DD3FC", "刷当前 (R)", false))
        table.insert(lines, rect(986, SEARCH_Y1, 1088, SEARCH_Y2, "2D2520", "15", "453B33", 1))
        table.insert(lines, txt(1037, 149, 5, 14, "D8D0C8", "刷全部", false))
    else
        table.insert(lines, rect(988, SEARCH_Y1, 1088, SEARCH_Y2, "2D2520", "15", "453B33", 1))
        table.insert(lines, txt(1038, 149, 5, 14, "D8D0C8", "刷全部 (R)", false))
    end
    table.insert(lines, rect(1096, SEARCH_Y1, 1198, SEARCH_Y2, "2D2520", "15", "453B33", 1))
    table.insert(lines, txt(1147, 149, 5, 14, "D8D0C8", "编辑源 (O)", false))

    -- Empty state if no sources
    if #(catalog.sources or {}) == 0 and #(user_data.favorites or {}) == 0 and #(user_data.recent or {}) == 0 then
        table.insert(lines, rect(82, LIST_Y1, 1198, 632, "201A15", "20", "38302A", 1))
        table.insert(lines, txt(640, 320, 5, 22, "FFFFFF", "尚未配置远程 M3U 订阅链接", true))
        table.insert(lines, txt(640, 365, 5, 16, "C0B8B0", "请按键盘 O 键打开订阅配置文件，或手动编辑：", false))
        table.insert(lines, txt(640, 400, 5, 15, "5AC8FA", ass_esc(sources_file), false))
        table.insert(lines, txt(640, 440, 5, 15, "9E968E", "每行写一条：订阅名称 | https://订阅链接   然后按 Ctrl+R 立即拉取", false))
        table.insert(lines, txt(640, 662, 5, 14, "989088", "O 打开订阅配置  |  Ctrl+R 刷新订阅  |  F9 / Tab / Esc 关闭菜单", false))
        overlay.data = table.concat(lines, "\n")
        overlay:update()
        return
    end

    -- Left column: Groups
    local list_bottom = LIST_Y1 + PAGE_SIZE * ROW_H + 8
    table.insert(lines, rect(GRP_X1, LIST_Y1 - 4, GRP_X2, list_bottom,
        "1E1813", "20", focus_col == "groups" and "D87E3B" or "332B24", 1))
    for i = 1, PAGE_SIZE do
        local gi = group_scroll + i
        local g = groups_view[gi]
        if not g then
            break
        end
        local ry1 = LIST_Y1 + (i - 1) * ROW_H
        local ry2 = ry1 + ROW_H - 2
        local selected = (gi == group_idx)
        if selected then
            table.insert(lines, rect(GRP_X1 + 4, ry1, GRP_X2 - 4, ry2,
                focus_col == "groups" and "D87E3B" or "3A312A", "18"))
        end
        local label = utf8_trunc(g.name, 13)
        table.insert(lines, txt(GRP_X1 + 12, ry1 + 15, 4, 15,
            selected and "FFFFFF" or "C2BAB2", ass_esc(label), selected))
        table.insert(lines, txt(GRP_X2 - 10, ry1 + 15, 6, 13,
            selected and "EEEEEE" or "7A726A", tostring(g.count or 0), false))
    end

    -- Right column: Channels
    table.insert(lines, rect(CHN_X1, LIST_Y1 - 4, CHN_X2, list_bottom,
        "1E1813", "20", focus_col == "channels" and "D87E3B" or "332B24", 1))

    if #channels_view == 0 then
        table.insert(lines, txt(779, LIST_Y1 + 160, 5, 18, "8E867E", "当前条件下没有匹配频道", false))
    else
        for i = 1, PAGE_SIZE do
            local ci = chan_scroll + i
            local ch = channels_view[ci]
            if not ch then
                break
            end
            local ry1 = LIST_Y1 + (i - 1) * ROW_H
            local ry2 = ry1 + ROW_H - 2
            local selected = (ci == chan_idx)
            local is_playing = is_same_channel(current_channel, ch)
            local is_fav = fav_urls[ch.url] == true

            if selected and is_playing then
                table.insert(lines, rect(CHN_X1 + 4, ry1, CHN_X2 - 10, ry2,
                    focus_col == "channels" and "D87E3B" or "3A312A", "16", "74E38E", 1.5))
            elseif selected then
                table.insert(lines, rect(CHN_X1 + 4, ry1, CHN_X2 - 10, ry2,
                    focus_col == "channels" and "D87E3B" or "3A312A", "16"))
            elseif is_playing then
                table.insert(lines, rect(CHN_X1 + 4, ry1, CHN_X2 - 10, ry2, "2D3A28", "30", "5AC476", 1))
            end

            local prefix = (is_playing and "▶ " or "") .. (is_fav and "★ " or "")
            local title = prefix .. utf8_trunc(ch.name, 38)
            local col = is_playing and (selected and "B8FFD0" or "74E38E") or (selected and "FFFFFF" or "E4DDD6")
            table.insert(lines, txt(CHN_X1 + 14, ry1 + 15, 4, 16, col, ass_esc(title), selected or is_playing))

            local meta = ""
            if ch.source and ch.source ~= "" and ch.group and ch.group ~= "" then
                meta = ch.source .. " · " .. ch.group
            else
                meta = ch.group or ch.source or ""
            end
            meta = utf8_trunc(meta, 22)
            table.insert(lines, txt(CHN_X2 - 18, ry1 + 15, 6, 13,
                selected and "EAE4DE" or "857D75", ass_esc(meta), false))
        end

        -- Scrollbar
        if #channels_view > PAGE_SIZE then
            local bar_h = list_bottom - LIST_Y1 - 4
            local thumb_h = math.max(24, math.floor(bar_h * PAGE_SIZE / #channels_view))
            local max_scroll = math.max(1, #channels_view - PAGE_SIZE)
            local thumb_y = LIST_Y1 + math.floor((bar_h - thumb_h) * chan_scroll / max_scroll)
            table.insert(lines, rect(CHN_X2 - 6, LIST_Y1, CHN_X2 - 2, list_bottom - 4, "2A231E", "20"))
            table.insert(lines, rect(CHN_X2 - 6, thumb_y, CHN_X2 - 2, thumb_y + thumb_h, "B8783A", "10"))
        end
    end

    -- Footer bar
    local cur_hint = #channels_view > 0
        and string.format("%d / %d", chan_idx, #channels_view)
        or "0 / 0"
    table.insert(lines, txt(84, 662, 4, 14, "9A928A",
        "↑↓/PgUpDn 选台  ←→ 切组  Tab 切源  Enter 播  / 搜  S 收藏  C 复制  R 刷当前/Ctrl+R 全  Esc 关",
        false))
    table.insert(lines, txt(1196, 662, 6, 14, "B8B0A8", cur_hint, false))

    overlay.data = table.concat(lines, "\n")
    overlay:update()
end

-- ---------------------------------------------------------------------------
-- Modal Keybindings & Mouse handling
-- ---------------------------------------------------------------------------
local sync_sources

local function apply_scroll_step(idx, scroll, count, delta)
    if count <= 0 then
        return 0, 0
    end
    local max_scroll = math.max(0, count - PAGE_SIZE)
    if math.abs(delta) >= PAGE_SIZE then
        local rel = math.max(0, math.min(PAGE_SIZE - 1, idx - 1 - scroll))
        local next_scroll = math.max(0, math.min(max_scroll, scroll + delta))
        if next_scroll == scroll then
            -- 已经到第一页或最后一页时，继续按翻页直接跳到首项或末项
            return (delta > 0 and count or 1), next_scroll
        end
        return math.max(1, math.min(count, next_scroll + 1 + rel)), next_scroll
    end
    local next_idx = math.max(1, math.min(count, idx + delta))
    local next_scroll = scroll
    if next_idx - 1 < next_scroll then
        next_scroll = next_idx - 1
    elseif next_idx > next_scroll + PAGE_SIZE then
        next_scroll = next_idx - PAGE_SIZE
    end
    return next_idx, math.max(0, math.min(max_scroll, next_scroll))
end

local function move_selection(delta)
    if focus_col == "groups" then
        if #groups_view == 0 then return end
        group_idx, group_scroll = apply_scroll_step(group_idx, group_scroll, #groups_view, delta)
        chan_idx = 1
        chan_scroll = 0
        rebuild_channels()
    else
        if #channels_view == 0 then return end
        chan_idx, chan_scroll = apply_scroll_step(chan_idx, chan_scroll, #channels_view, delta)
    end
    render_menu()
end

local function tab_key(t)
    if not t then return "" end
    return (t.kind or "") .. ":" .. (t.raw_name or t.name or "")
end

local function ensure_chan_visible(center)
    if #channels_view == 0 then
        chan_idx = 0
        chan_scroll = 0
        return
    end
    chan_idx = math.max(1, math.min(#channels_view, chan_idx))
    local max_scroll = math.max(0, #channels_view - PAGE_SIZE)
    if center then
        chan_scroll = math.max(0, math.min(max_scroll, chan_idx - math.floor(PAGE_SIZE / 2) - 1))
    elseif chan_idx - 1 < chan_scroll then
        chan_scroll = chan_idx - 1
    elseif chan_idx > chan_scroll + PAGE_SIZE then
        chan_scroll = chan_idx - PAGE_SIZE
    end
    chan_scroll = math.max(0, math.min(max_scroll, chan_scroll))
end

local function find_channel_index(target, allow_url_fallback)
    if not target or #channels_view == 0 then
        return nil
    end
    if chan_idx >= 1 and chan_idx <= #channels_view and is_same_channel(channels_view[chan_idx], target) then
        return chan_idx
    end
    for i, ch in ipairs(channels_view) do
        if is_same_channel(ch, target) then
            return i
        end
    end
    if allow_url_fallback or not target.name or target.name == "" then
        for i, ch in ipairs(channels_view) do
            if ch.url == target.url then
                return i
            end
        end
    end
    return nil
end

local function chan_sig(ch)
    if not ch then return "" end
    return (ch.source or "") .. "\0" .. (ch.name or "") .. "\0" .. (ch.url or "")
end

local function locate_current_channel_in_view()
    if not current_channel then
        return false
    end
    local found = find_channel_index(current_channel, false)
    if not found and group_idx > 1 then
        local cur_tab = tabs[tab_idx]
        local belongs_to_tab = cur_tab and (
            cur_tab.kind == "all"
            or (cur_tab.kind == "src" and (current_channel.source == "" or current_channel.source == cur_tab.raw_name))
        )
        if belongs_to_tab then
            local target_gi = 1
            if current_channel.group and current_channel.group ~= "" then
                for gi, g in ipairs(groups_view) do
                    if g.name == current_channel.group then
                        target_gi = gi
                        break
                    end
                end
            end
            group_idx = target_gi
            if group_idx - 1 < group_scroll then
                group_scroll = group_idx - 1
            elseif group_idx > group_scroll + PAGE_SIZE then
                group_scroll = group_idx - PAGE_SIZE
            end
            group_scroll = math.max(0, math.min(group_scroll, math.max(0, #groups_view - PAGE_SIZE)))
            rebuild_channels()
            found = find_channel_index(current_channel, false)
        end
    end
    if found then
        chan_idx = found
        ensure_chan_visible(true)
        focus_col = "channels"
        return true
    end
    return false
end

local function select_tab(target_idx)
    if #tabs == 0 then return end
    local prev = tabs[tab_idx]
    if prev then
        tab_state[tab_key(prev)] = {
            group_idx = group_idx,
            group_scroll = group_scroll,
            chan_idx = chan_idx,
            chan_scroll = chan_scroll,
            played_sig = chan_sig(current_channel),
        }
    end
    tab_idx = ((target_idx - 1) % #tabs) + 1
    local saved = tab_state[tab_key(tabs[tab_idx])]
    if saved then
        group_idx = saved.group_idx or 1
        group_scroll = saved.group_scroll or 0
        chan_idx = saved.chan_idx or 1
        chan_scroll = saved.chan_scroll or 0
    else
        group_idx = 1
        group_scroll = 0
        chan_idx = 1
        chan_scroll = 0
    end
    refresh_views()
    local cur_sig = chan_sig(current_channel)
    if not saved or saved.played_sig ~= cur_sig or (saved.group_idx or 1) == 1 then
        locate_current_channel_in_view()
    end
    render_menu()
end

local function switch_tab(delta)
    select_tab(tab_idx + delta)
end

local function ensure_sources_template()
    if utils.file_info(sources_file) then
        return
    end
    local parent = utils.split_path(sources_file):gsub("[/\\]+$", "")
    if parent ~= "" and not utils.file_info(parent) then
        local py = find_python()
        if py then
            mp.command_native({
                name = "subprocess",
                args = {py, "-c", "import os,sys; os.makedirs(sys.argv[1], exist_ok=True)", parent},
                playback_only = false,
            })
        end
    end
    local f = io.open(sources_file, "wb")
    if f then
        f:write(
            "# IPTV 远程订阅列表（每行一条：订阅名称 | 订阅链接）\n"
            .. "# 可选第3列指定代理：proxy / direct（不写则自动跟随 mpv_iptv_proxy.conf）\n"
            .. "# 示例：\n"
            .. "# 主力源 | http://example.com/playlist.m3u\n"
        )
        f:close()
    end
end

local function open_sources_in_editor()
    ensure_sources_template()
    local args
    if platform == "windows" then
        args = {"notepad.exe", sources_file}
    elseif platform == "darwin" then
        args = {"open", "-t", sources_file}
    else
        args = {"xdg-open", sources_file}
    end
    mp.command_native_async({
        name = "subprocess",
        args = args,
        playback_only = false,
        detach = true,
    }, function() end)
    mp.osd_message("已打开订阅配置，保存后按 Ctrl+R 同步", 3)
end

local last_mouse_px, last_mouse_py = nil, nil

local function get_mouse_virtual()
    local mx, my = mp.get_mouse_pos()
    local osd_w, osd_h = mp.get_osd_size()
    if not mx or not my or not osd_w or osd_w <= 0 or not osd_h or osd_h <= 0 then
        return nil, nil, nil, nil
    end
    return mx * RES_W / osd_w, my * RES_H / osd_h, mx, my
end

local function handle_mouse_move()
    if not menu_open then return end
    local x, y, mx, my = get_mouse_virtual()
    if not x then return end
    if last_mouse_px and math.abs(mx - last_mouse_px) < 4 and math.abs(my - last_mouse_py) < 4 then
        return
    end
    last_mouse_px, last_mouse_py = mx, my
    if x >= CHN_X1 and x <= CHN_X2 and y >= LIST_Y1 and y < LIST_Y1 + PAGE_SIZE * ROW_H then
        local row = math.floor((y - LIST_Y1) / ROW_H) + 1
        local ci = chan_scroll + row
        if ci >= 1 and ci <= #channels_view and ci ~= chan_idx then
            focus_col = "channels"
            chan_idx = ci
            render_menu()
        end
    end
end

local function handle_mouse_click()
    if not menu_open then return end
    local x, y = get_mouse_virtual()
    if not x then return end

    -- Click outside panel closes menu
    if x < PANEL_X1 or x > PANEL_X2 or y < PANEL_Y1 or y > PANEL_Y2 then
        close_menu()
        return
    end

    -- Top tabs
    for i, r in pairs(tab_rects) do
        if x >= r.x1 and x <= r.x2 and y >= r.y1 and y <= r.y2 then
            select_tab(i)
            return
        end
    end

    -- Search bar / Refresh / Edit buttons
    if y >= SEARCH_Y1 and y <= SEARCH_Y2 then
        local cur_tab = tabs[tab_idx]
        local has_cur_src = (cur_tab and cur_tab.kind == "src")
        local search_x2 = has_cur_src and 868 or 976
        if x >= 82 and x <= search_x2 then
            set_search_mode(true)
            focus_col = "channels"
            render_menu()
            return
        elseif has_cur_src and x >= 878 and x <= 978 then
            sync_sources(true, cur_tab.src_id or cur_tab.raw_name, cur_tab.raw_name)
            return
        elseif x >= (has_cur_src and 986 or 988) and x <= 1088 then
            sync_sources(true)
            return
        elseif x >= 1096 and x <= 1198 then
            open_sources_in_editor()
            return
        end
    end

    -- Group row click
    if x >= GRP_X1 and x <= GRP_X2 and y >= LIST_Y1 and y < LIST_Y1 + PAGE_SIZE * ROW_H then
        local row = math.floor((y - LIST_Y1) / ROW_H) + 1
        local gi = group_scroll + row
        if gi >= 1 and gi <= #groups_view then
            group_idx = gi
            focus_col = "channels"
            chan_idx = 1
            chan_scroll = 0
            rebuild_channels()
            render_menu()
        end
        return
    end

    -- Channel row click -> immediate play
    if x >= CHN_X1 and x <= CHN_X2 and y >= LIST_Y1 and y < LIST_Y1 + PAGE_SIZE * ROW_H then
        local row = math.floor((y - LIST_Y1) / ROW_H) + 1
        local ci = chan_scroll + row
        if ci >= 1 and ci <= #channels_view then
            chan_idx = ci
            play_channel(channels_view[ci], false)
        end
        return
    end
end

local modal_names = {}
local function bind_modal(key, name, fn, flags)
    table.insert(modal_names, name)
    mp.add_forced_key_binding(key, name, fn, flags)
end

local function unbind_modal()
    for _, name in ipairs(modal_names) do
        mp.remove_key_binding(name)
    end
    modal_names = {}
end

close_menu = function()
    if not menu_open then
        return
    end
    menu_open = false
    set_search_mode(false)
    if search_query ~= "" then
        search_query = ""
        refresh_views()
    end
    unbind_modal()
    overlay:remove()
end

local function open_menu()
    if menu_open then
        return
    end
    menu_open = true
    focus_col = "channels"
    local mx, my = mp.get_mouse_pos()
    last_mouse_px, last_mouse_py = mx, my
    refresh_views()
    locate_current_channel_in_view()
    unbind_modal()

    bind_modal("UP", "iptv_m_up", function() move_selection(-1) end, {repeatable = true})
    bind_modal("DOWN", "iptv_m_down", function() move_selection(1) end, {repeatable = true})
    bind_modal("KP_UP", "iptv_m_kp_up", function() move_selection(-1) end, {repeatable = true})
    bind_modal("KP_DOWN", "iptv_m_kp_down", function() move_selection(1) end, {repeatable = true})
    bind_modal("WHEEL_UP", "iptv_m_wup", function() move_selection(-3) end)
    bind_modal("WHEEL_DOWN", "iptv_m_wdown", function() move_selection(3) end)
    bind_modal("PGUP", "iptv_m_pgup", function() move_selection(-PAGE_SIZE) end, {repeatable = true})
    bind_modal("PGDWN", "iptv_m_pgdn", function() move_selection(PAGE_SIZE) end, {repeatable = true})
    bind_modal("KP_PGUP", "iptv_m_kp_pgup", function() move_selection(-PAGE_SIZE) end, {repeatable = true})
    bind_modal("KP_PGDWN", "iptv_m_kp_pgdn", function() move_selection(PAGE_SIZE) end, {repeatable = true})
    bind_modal("LEFT", "iptv_m_left", function()
        if focus_col == "channels" then
            focus_col = "groups"
            render_menu()
        else
            switch_tab(-1)
        end
    end)
    bind_modal("RIGHT", "iptv_m_right", function()
        if focus_col == "groups" then
            focus_col = "channels"
            render_menu()
        else
            switch_tab(1)
        end
    end)
    bind_modal("TAB", "iptv_m_tab", function()
        local is_empty = #(catalog.sources or {}) == 0 and #(user_data.favorites or {}) == 0 and #(user_data.recent or {}) == 0
        if is_empty or opts.hotkey_menu == "TAB" then
            close_menu()
        else
            switch_tab(1)
        end
    end)
    bind_modal("Shift+TAB", "iptv_m_stab", function() switch_tab(-1) end)
    if opts.hotkey_menu and opts.hotkey_menu ~= "" and opts.hotkey_menu ~= "TAB" then
        bind_modal(opts.hotkey_menu, "iptv_m_close_key", close_menu)
    end
    bind_modal("ENTER", "iptv_m_enter", function()
        if #channels_view > 0 and channels_view[chan_idx] then
            play_channel(channels_view[chan_idx], false)
        end
    end)
    bind_modal("KP_ENTER", "iptv_m_kpenter", function()
        if #channels_view > 0 and channels_view[chan_idx] then
            play_channel(channels_view[chan_idx], false)
        end
    end)
    bind_modal("ESC", "iptv_m_esc", function()
        if search_mode or search_query ~= "" then
            set_search_mode(false)
            search_query = ""
            refresh_views()
            render_menu()
        else
            close_menu()
        end
    end)
    local function paste_search()
        local clip = read_from_clipboard()
        if not clip then
            return
        end
        clip = clip:gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if clip == "" then
            return
        end
        set_search_mode(true)
        search_query = search_query .. clip
        focus_col = "channels"
        chan_idx = 1
        chan_scroll = 0
        refresh_views()
        render_menu()
    end
    local function copy_focused_or_current()
        if menu_open and channels_view[chan_idx] then
            copy_channel_url(channels_view[chan_idx])
        elseif current_channel then
            copy_channel_url(current_channel)
        else
            copy_channel_url(mp.get_property("path"))
        end
    end
    bind_modal("Ctrl+v", "iptv_m_paste", paste_search)
    bind_modal("Ctrl+V", "iptv_m_paste_upper", paste_search)
    bind_modal("Ctrl+c", "iptv_m_copy_url", copy_focused_or_current)
    bind_modal("Ctrl+C", "iptv_m_copy_url_upper", copy_focused_or_current)
    if opts.hotkey_copy and opts.hotkey_copy ~= "" and opts.hotkey_copy ~= "Ctrl+c" and opts.hotkey_copy ~= "Ctrl+C" then
        bind_modal(opts.hotkey_copy, "iptv_m_copy_hk", copy_focused_or_current)
    end
    if opts.hotkey_fav and opts.hotkey_fav ~= "" then
        bind_modal(opts.hotkey_fav, "iptv_m_fav_hk", function()
            if channels_view[chan_idx] then
                toggle_favorite(channels_view[chan_idx])
                render_menu()
            end
        end)
    end
    if opts.hotkey_copy_alt and opts.hotkey_copy_alt ~= "" then
        bind_modal(opts.hotkey_copy_alt, "iptv_m_copy_alt_hk", copy_focused_or_current)
    end
    if opts.hotkey_refresh and opts.hotkey_refresh ~= "" then
        bind_modal(opts.hotkey_refresh, "iptv_m_refresh_hk", function()
            sync_sources(true)
        end)
    end
    if platform == "darwin" then
        bind_modal("Meta+v", "iptv_m_paste_mac", paste_search)
        bind_modal("Meta+c", "iptv_m_copy_url_mac", copy_focused_or_current)
    end
    bind_modal("BS", "iptv_m_bs", function()
        if search_mode or search_query ~= "" then
            search_query = utf8_pop(search_query)
            chan_idx = 1
            chan_scroll = 0
            refresh_views()
            render_menu()
        else
            focus_col = "groups"
            render_menu()
        end
    end, {repeatable = true})
    bind_modal("any_unicode", "iptv_m_unicode", function(ev)
        if not ev or ev.event == "up" then
            return
        end
        local kt = ev.key_text
        if not kt or kt == "" then
            return
        end
        local b1 = kt:byte(1)
        if b1 < 32 or b1 == 127 then
            return
        end
        if not search_mode then
            -- Shortcut letters outside search mode (including '/', because any_unicode captures '/')
            if kt == "/" then
                set_search_mode(true)
                focus_col = "channels"
                render_menu()
                return
            end
            local low = kt:lower()
            if low == "s" then
                if channels_view[chan_idx] then
                    toggle_favorite(channels_view[chan_idx])
                    render_menu()
                end
                return
            elseif low == "c" then
                if channels_view[chan_idx] then
                    copy_channel_url(channels_view[chan_idx])
                end
                return
            elseif low == "o" then
                open_sources_in_editor()
                return
            elseif low == "f" then
                set_search_mode(true)
                focus_col = "channels"
                render_menu()
                return
            elseif low == "r" then
                local cur_tab = tabs[tab_idx]
                if kt == "R" then
                    sync_sources(true)
                elseif cur_tab and cur_tab.kind == "src" then
                    sync_sources(true, cur_tab.src_id or cur_tab.raw_name, cur_tab.raw_name)
                else
                    sync_sources(true)
                end
                return
            else
                return
            end
        end
        search_query = search_query .. kt
        focus_col = "channels"
        chan_idx = 1
        chan_scroll = 0
        refresh_views()
        render_menu()
    end, {repeatable = true, complex = true})

    bind_modal("MOUSE_MOVE", "iptv_m_mmove", handle_mouse_move)
    bind_modal("MBTN_LEFT", "iptv_m_mleft", handle_mouse_click)
    bind_modal("MBTN_RIGHT", "iptv_m_mright", close_menu)

    render_menu()
end

local function toggle_menu()
    if menu_open then
        close_menu()
    else
        open_menu()
    end
end

-- ---------------------------------------------------------------------------
-- Sync remote M3U subscriptions
-- ---------------------------------------------------------------------------
local sync_only_target = nil

local function stop_sync_poll()
    if sync_poll_timer then
        sync_poll_timer:kill()
        sync_poll_timer = nil
    end
end

local function poll_sync_progress()
    if not syncing then
        stop_sync_poll()
        return
    end
    local p = read_json_file(progress_file)
    if type(p) ~= "table" or type(p.items) ~= "table" then
        return
    end
    sync_progress = {}
    local active_names = {}
    local done_names = {}
    local fail_names = {}
    for _, it in ipairs(p.items) do
        local key = it.id or it.name
        if key then
            sync_progress[key] = it.state
            if it.state == "fetching" then
                table.insert(active_names, it.name or key)
            elseif it.state == "error" or it.state == "stale_cache" then
                table.insert(fail_names, it.name or key)
            elseif it.state ~= "pending" then
                table.insert(done_names, string.format("%s(%d)", it.name or key, tonumber(it.count) or 0))
            end
        end
    end
    local done = tonumber(p.done) or 0
    local total = tonumber(p.total) or #p.items
    local parts = {}
    if sync_only_target and total == 1 then
        if #active_names > 0 then
            table.insert(parts, "正在刷新 [" .. active_names[1] .. "]...")
        elseif #fail_names > 0 then
            table.insert(parts, "刷新失败: " .. fail_names[1])
        else
            table.insert(parts, "刷新完成: " .. (done_names[1] or sync_only_target))
        end
    else
        table.insert(parts, string.format("刷新 %d/%d", done, total))
        if #active_names > 0 then
            table.insert(parts, "拉取中: " .. table.concat(active_names, "、"))
        end
        if #fail_names > 0 then
            table.insert(parts, "失败: " .. table.concat(fail_names, "、"))
        end
    end
    sync_msg = table.concat(parts, " | ")
    if menu_open then
        render_menu()
    elseif force_sync_active then
        local osd = sync_msg
        if #done_names > 0 and not (sync_only_target and total == 1) then
            osd = osd .. "\n已完成: " .. table.concat(done_names, "  ")
        end
        mp.osd_message(osd, 1.5)
    end
end

sync_sources = function(force, only_id, only_label)
    if syncing then
        if force then
            mp.osd_message("正在后台同步中，请稍候...", 1.5)
        end
        return
    end
    local py = find_python()
    if not py then
        sync_msg = "未找到 Python 3，无法拉取订阅"
        if menu_open then render_menu() end
        return
    end
    syncing = true
    force_sync_active = force == true
    sync_only_target = (type(only_id) == "string" and only_id ~= "") and only_id or nil
    local only_disp = (type(only_label) == "string" and only_label ~= "") and only_label or sync_only_target
    sync_progress = {}
    os.remove(progress_file)
    if sync_only_target then
        sync_msg = "正在刷新 [" .. tostring(only_disp) .. "]..."
    else
        sync_msg = force and "正在强制刷新远程订阅..." or "正在同步订阅..."
    end
    if menu_open then render_menu() end
    if force and not menu_open then
        mp.osd_message(sync_msg, 2)
    end
    stop_sync_poll()
    sync_poll_timer = mp.add_periodic_timer(0.25, poll_sync_progress)

    local args = {
        py, "-u", fetch_script,
        "--sources-file", sources_file,
        "--cache-dir", cache_dir,
        "--mpv-dir", mpv_dir,
        "--ttl-mins", tostring(tonumber(opts.cache_ttl_mins) or 360),
        "--default-proxy", tostring(opts.proxy or "auto"),
    }
    if force then
        table.insert(args, "--force")
    end
    if sync_only_target then
        table.insert(args, "--only")
        table.insert(args, sync_only_target)
    end

    mp.command_native_async({
        name = "subprocess",
        args = args,
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
    }, function(ok, res)
        local finished_only = sync_only_target
        syncing = false
        stop_sync_poll()
        sync_progress = {}
        sync_only_target = nil
        if ok and res and res.status == 0 and res.stdout then
            local info = utils.parse_json(res.stdout)
            if type(info) == "table" and info.ok then
                load_catalog()
                refresh_views()
                local err_n = type(info.errors) == "table" and #info.errors or 0
                if err_n > 0 then
                    sync_msg = string.format("同步完成（%d 份失败: %s）", err_n, tostring(info.errors[1] or ""))
                elseif finished_only then
                    local one_cnt = nil
                    local one_disp = only_disp or finished_only
                    for _, s in ipairs(catalog.sources or {}) do
                        if s.name == finished_only or s.id == finished_only then
                            one_cnt = tonumber(s.count) or 0
                            one_disp = s.name or one_disp
                            break
                        end
                    end
                    sync_msg = string.format("已刷新 [%s] (%s 个频道)", one_disp, tostring(one_cnt or "?"))
                else
                    sync_msg = string.format("已同步 %d 份源，共 %d 个频道",
                        tonumber(info.sources_count) or 0, tonumber(info.total_channels) or 0)
                end
                if force_sync_active then
                    mp.osd_message(sync_msg, 3.5)
                end
                force_sync_active = false
                if menu_open then render_menu() end
                return
            end
        end
        force_sync_active = false
        sync_msg = "订阅同步失败"
        msg.warn("sync_sources failed: " .. tostring(res and res.stderr or "unknown"))
        if menu_open then render_menu() end
    end)
end

-- ---------------------------------------------------------------------------
-- Channel stepping & Global keybindings
-- ---------------------------------------------------------------------------
local function step_channel(delta)
    if #channels_view == 0 then
        refresh_views()
    end
    if #channels_view == 0 then
        mp.osd_message("频道列表为空，按 " .. opts.hotkey_menu .. " 打开菜单", 2)
        return
    end
    local idx = find_channel_index(current_channel, true) or chan_idx
    idx = ((idx - 1 + delta) % #channels_view) + 1
    chan_idx = idx
    ensure_chan_visible(false)
    play_channel(channels_view[idx], true)
end

mp.add_key_binding(opts.hotkey_menu, "toggle_menu", toggle_menu)
if opts.hotkey_menu_alt and opts.hotkey_menu_alt ~= "" then
    mp.add_key_binding(opts.hotkey_menu_alt, "toggle_menu_alt", toggle_menu)
end
mp.add_key_binding(opts.hotkey_fav, "toggle_current_fav", function()
    if menu_open and channels_view[chan_idx] then
        toggle_favorite(channels_view[chan_idx])
        render_menu()
    elseif current_channel then
        toggle_favorite(current_channel)
    end
end)
local function copy_active_channel_url()
    if menu_open and channels_view[chan_idx] then
        copy_channel_url(channels_view[chan_idx])
    elseif current_channel then
        copy_channel_url(current_channel)
    else
        copy_channel_url(mp.get_property("path"))
    end
end
if opts.hotkey_copy and opts.hotkey_copy ~= "" then
    mp.add_key_binding(opts.hotkey_copy, "copy_current_url", copy_active_channel_url)
    if opts.hotkey_copy == "Ctrl+c" then
        mp.add_key_binding("Ctrl+C", "copy_current_url_upper", copy_active_channel_url)
    end
end
if opts.hotkey_copy_alt and opts.hotkey_copy_alt ~= "" then
    mp.add_key_binding(opts.hotkey_copy_alt, "copy_current_url_alt", copy_active_channel_url)
end
mp.add_key_binding(opts.hotkey_refresh, "sync_sources", function()
    sync_sources(true)
end)
mp.add_key_binding(opts.hotkey_prev, "prev_channel", function() step_channel(-1) end)
mp.add_key_binding(opts.hotkey_next, "next_channel", function() step_channel(1) end)
if opts.hotkey_prev == "PGUP" then
    mp.add_key_binding("KP_PGUP", "prev_channel_kp", function() step_channel(-1) end)
end
if opts.hotkey_next == "PGDWN" then
    mp.add_key_binding("KP_PGDWN", "next_channel_kp", function() step_channel(1) end)
end
mp.add_key_binding(opts.hotkey_back, "back_channel", function()
    if previous_channel then
        play_channel(previous_channel, true)
    else
        mp.osd_message("暂无上一个频道", 1.5)
    end
end)

-- ---------------------------------------------------------------------------
-- Init & idle handling
-- ---------------------------------------------------------------------------
load_user_data()
load_catalog()
refresh_views()

-- Background sync if expired/missing
sync_sources(false)

mp.add_timeout(0.25, function()
    if mp.get_property_bool("idle-active") then
        if opts.resume_last and user_data.recent and user_data.recent[1] then
            play_channel(user_data.recent[1], true)
        elseif opts.auto_open_on_idle then
            open_menu()
        end
    end
end)

mp.register_event("shutdown", function()
    stop_sync_poll()
    close_menu()
end)
