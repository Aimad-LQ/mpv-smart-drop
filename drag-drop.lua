-- drag-drop.lua
-- Advanced Smart Drag & Drop Handler for mpv
-- Features:
-- 1. Direct & nested archive subtitle loading via archive:// (ZIP, RAR, 7Z, TAR)
-- 2. Smart episode/movie matching with currently playing video
-- 3. Dynamic OSD/uosc subtitle naming based on source format:
--    - Archives: "📦 zip > Title - S01E01 [AR]", "📦 rar > ...", "📦 7z > ..."
--    - Direct files: "📄 Title - S01E01 [AR]"
-- 4. Shift+Drop = Queue (Append to end of playlist with smart natural sorting)
-- 5. Ctrl+Drop = Play Next (Consecutive block insertion, bypasses statebox auto-sort)
-- 6. Normal Drop = Play Immediately (Replace)
-- 7. Intelligent Torrent/Magnet URL parser: extracts 'dn=' display name so random links sort by episode

local utils = require 'mp.utils'

-- File extensions
local valid_sub_exts = {
    srt = true, ass = true, ssa = true, vtt = true, sub = true, smi = true
}

local archive_exts = {
    zip = true, rar = true, ["7z"] = true, tar = true
}

local playlist_exts = {
    m3u = true, m3u8 = true, pls = true
}

local media_exts = {
    mkv = true, mp4 = true, webm = true, avi = true, mov = true,
    flv = true, wmv = true, m4v = true, ts = true, m2ts = true,
    mp3 = true, flac = true, m4a = true, wav = true, aac = true,
    ogg = true, mka = true, opus = true
}

-- Disable mpv's internal drag-and-drop so this script handles all drop events cleanly
mp.set_property_bool("input-builtin-drag-and-drop", false)

-- Windows FFI for accurate key modifier state detection (Ctrl / Shift)
local user32 = nil
local ffi_ok, ffi = pcall(require, "ffi")
if ffi_ok and ffi then
    pcall(function()
        ffi.cdef[[
            short GetAsyncKeyState(int vKey);
        ]]
        user32 = ffi.load("user32")
    end)
end

-- Detect drop mode: REPLACE (default), QUEUE (Shift), or PLAY_NEXT (Ctrl)
local function get_drop_mode(val_action)
    local is_ctrl = false
    local is_shift = false

    if user32 then
        local ctrl_state = user32.GetAsyncKeyState(0x11) -- VK_CONTROL
        local shift_state = user32.GetAsyncKeyState(0x10) -- VK_SHIFT
        is_ctrl = (ctrl_state < 0)
        is_shift = (shift_state < 0)
    end

    if is_ctrl or val_action == "insert-next" then
        return "PLAY_NEXT"
    elseif is_shift or val_action == "append" then
        return "QUEUE"
    else
        return "REPLACE"
    end
end

-- Helper: Get lowercase file extension
local function get_ext(filename)
    if not filename then return "" end
    local ext = filename:match("%.([^%.]+)$")
    return ext and ext:lower() or ""
end

-- Helper: Extract a clean sortable name (handles magnet links, URLs, and local files)
local function get_sortable_name(file)
    if file:find("magnet:%?") then
        local dn = file:match("[?&]dn=([^&]+)")
        if dn then
            -- URL decode dn parameter
            dn = dn:gsub("+", " ")
            dn = dn:gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16))
            end)
            return dn
        end
    end
    local _, name = utils.split_path(file)
    return name or file
end

-- Refresh magnet link titles in playlist with clean emoji and name
local function refresh_magnet_titles(custom_titles, media_list)
    local has_custom = custom_titles and next(custom_titles) ~= nil
    local has_magnet = false
    if media_list then
        for i = 1, #media_list do
            if media_list[i]:find("magnet:%?") then
                has_magnet = true
                break
            end
        end
    end

    if not has_custom and not has_magnet then
        return
    end

    mp.add_timeout(0.1, function()
        local pl = mp.get_property_native("playlist") or {}
        for i, item in ipairs(pl) do
            if item.filename then
                if custom_titles and custom_titles[item.filename] then
                    local t = custom_titles[item.filename]
                    if item.filename:find("magnet:%?") and not t:find("^🧲") then
                        t = "🧲 " .. t
                    end
                    pcall(function()
                        mp.set_property("playlist/" .. (i - 1) .. "/title", t)
                    end)
                elseif item.filename:find("magnet:%?") and (not item.title or item.title == "") then
                    local clean_name = get_sortable_name(item.filename)
                    pcall(function()
                        mp.set_property("playlist/" .. (i - 1) .. "/title", "🧲 " .. clean_name)
                    end)
                end
            end
        end
    end)
end

-- Helper: Natural sort key for ordering multiple dropped files/links
local function natural_sort_key(str)
    local name = get_sortable_name(str)
    local key = name:lower():gsub("%d+", function(n) return string.format("%09d", tonumber(n)) end)
    return key:gsub("[%p%s]", "")
end

-- Helper: Natural sort list with memoized keys to avoid redundant regex/decode operations
local function sort_media_list(list)
    local keys = {}
    for i = 1, #list do
        local item = list[i]
        if not keys[item] then
            keys[item] = natural_sort_key(item)
        end
    end
    table.sort(list, function(a, b)
        return keys[a] < keys[b]
    end)
end

-- Check if filename indicates Arabic language (defaults to true for untagged dropped subs unless explicitly English)
local function is_arabic_sub(name)
    local l = name:lower()
    if l:find("ara", 1, true) ~= nil
        or l:find("arabic", 1, true) ~= nil
        or l:find("[._%-%(]ar[._%-%)]") ~= nil
        or l:find("%[ar%]") ~= nil
        or l:find("[._%-%(]ar$") ~= nil then
        return true
    end
    if l:find("english", 1, true) ~= nil
        or l:find("[._%-%(%[]eng[._%-%)%]]") ~= nil
        or l:find("[._%-%(%[]en[._%-%)%]]") ~= nil
        or l:find("[._%-%(]eng?$") ~= nil then
        return false
    end
    return true
end

-- Helper: Get effective video filename for matching (handles local files, torrent streams, URLs)
local function get_effective_video_name()
    local pl_pos = mp.get_property_number("playlist-pos")
    if pl_pos and pl_pos >= 0 then
        local pl_title = mp.get_property("playlist/" .. tostring(pl_pos) .. "/title")
        if pl_title and pl_title ~= "" and not pl_title:find("^https?://") then
            return pl_title
        end
    end
    local media_title = mp.get_property("media-title")
    if media_title and media_title ~= "" and not media_title:find("^https?://") then
        return media_title
    end
    local filename = mp.get_property("filename")
    if filename and filename ~= "" and filename ~= "0" and not filename:find("^https?://") then
        return filename
    end
    local path = mp.get_property("path")
    if path then
        local _, name = utils.split_path(path)
        return name or path
    end
    return nil
end

-- Static tag patterns for title cleaning (hoisted and pre-compiled to prevent GC churn)
local clean_title_tags = {
    "2160p", "1080p", "720p", "480p", "4k", "uhd", "hdr10", "hdr",
    "bluray", "blu%-ray", "bdrip", "brrip", "web%-?dl", "webrip", "web", "hdtv",
    "x264", "x265", "hevc", "h264", "avc", "10bit", "8bit",
    "aac", "dts", "ac3", "eac3", "truehd", "atmos", "flac",
    "arabic", "ara", "ar", "english", "eng", "sub", "subs"
}

local compiled_title_patterns = {}
for _, t in ipairs(clean_title_tags) do
    compiled_title_patterns[#compiled_title_patterns + 1] = {
        "[%s%.%-_]" .. t .. "[%s%.%-_]",
        "[%s%.%-_]" .. t .. "$",
        "^" .. t .. "[%s%.%-_]"
    }
end

-- Parse title, year, season, and episode from filename
local function clean_title_and_ep(filename)
    if not filename then return { title = "", year = nil, season = nil, ep = nil, is_ar = false } end
    local no_ext = filename:match("(.+)%.[^%.]+$") or filename

    -- Strip bracketed resolutions, bit depth, codecs, CRC hashes before ep extraction
    -- to prevent [1080p], [720p], [21B05699] etc. from interfering with episode numbers
    local safe_name = no_ext
        :gsub("%[[^%]]*1080[pPiI][^%]]*%]", " ")
        :gsub("%[[^%]]*720[pPiI][^%]]*%]", " ")
        :gsub("%[[^%]]*480[pPiI][^%]]*%]", " ")
        :gsub("%[[^%]]*2160[pPiI][^%]]*%]", " ")
        :gsub("%[[^%]]*4[kK][^%]]*%]", " ")
        :gsub("%[%d+[xX]%d+%]", " ")
        :gsub("%[[^%]]*10%s*[bB][iI][tT][^%]]*%]", " ")
        :gsub("%[[^%]]*8%s*[bB][iI][tT][^%]]*%]", " ")
        :gsub("%[[^%]]*[hHxX]%.?26[45][^%]]*%]", " ")
        :gsub("%[[^%]]*[hH][eE][vV][cC][^%]]*%]", " ")
        :gsub("%[[^%]]*[aA][vV][cC][^%]]*%]", " ")
        :gsub("%[%x%x%x%x%x%x%x%x%]", " ")
        :gsub("(%W)1080[pPiI]", "%1 ")
        :gsub("(%W)720[pPiI]", "%1 ")
        :gsub("(%W)480[pPiI]", "%1 ")
        :gsub("(%W)2160[pPiI]", "%1 ")

    -- Detect Year (1900 - 2099)
    local yr = safe_name:match("[%s%.%-_%[%]%(]+(19%d%d)[%s%.%-_%[%]%)%]]")
            or safe_name:match("[%s%.%-_%[%]%(]+(20%d%d)[%s%.%-_%[%]%)%]]")
            or safe_name:match("[%s%.%-_%[%]%(]+(19%d%d)$")
            or safe_name:match("[%s%.%-_%[%]%(]+(20%d%d)$")

    -- Detect Season / Episode
    local s, e = safe_name:match("[Ss](%d+)[Ee](%d+%.?%d*)")
    local season_num = s and tonumber(s) or nil
    local ep_num = e and tonumber(e) or nil

    if not ep_num then
        local ep_str = safe_name:match("[Ee]pisode[ %._]*0*(%d+%.?%d*)")
                    or safe_name:match("[Ee]p%.?[ %._]*0*(%d+%.?%d*)")
        
        -- Standalone episode in brackets: [05], [05v1], [1171], [1171v2]
        if not ep_str then
            for num_str in safe_name:gmatch("%[%s*0*(%d+%.?%d*)[Vv]?%d*%s*%]") do
                local n = tonumber(num_str)
                if n and (not yr or n ~= tonumber(yr)) and n < 2000 then
                    ep_str = num_str
                    break
                end
            end
        end

        local clean_outer = safe_name:gsub("%b[]", " "):gsub("%b()", " ")

        -- Standalone hyphen or delimiter anime format: " - 1171 ", " - 1171v1 ", " 1170v1 ", " 1171 "
        if not ep_str then
            ep_str = clean_outer:match("[%s%._]%-%s*0*(%d+%.?%d*)[Vv]?%d*[%s%._]")
                  or clean_outer:match("[%s%._]%-%s*0*(%d+%.?%d*)[Vv]?%d*$")
                  or clean_outer:match("[%s%._]0*(%d+%.?%d*)[Vv]?%d*[%s%._]")
                  or clean_outer:match("[%s%._]0*(%d+%.?%d*)[Vv]?%d*$")
                  or clean_outer:match("^0*(%d+%.?%d*)[Vv]?%d*$")
        end

        if ep_str then
            local n = tonumber(ep_str)
            if n and (not yr or n ~= tonumber(yr)) and n < 2000 then
                ep_num = n
            end
        end
    end

    -- Clean show title
    local title = safe_name
        :gsub("^%s*%[[^%]]+%]%s*", "")
        :gsub("^%s*%([^%)]+%)%s*", "")
        :gsub("%b[]", " ")
        :gsub("%b()", " ")
        :gsub("[Ss]%d+[Ee]%d+.*", " ")
        :gsub("[Ee]pisode%s*%d+.*", " ")
        :gsub("[Ee]p%.?%s*%d+.*", " ")

    if yr then
        title = title:gsub(yr .. ".*", " ")
    end

    if ep_num then
        local ep_clean = string.format("%g", ep_num)
        title = title:gsub("%-%s*0*" .. ep_clean .. "[Vv]?%d*.*", " ")
        title = title:gsub("[%s%.%-_]0*" .. ep_clean .. "[Vv]?%d*.*", " ")
    end

    for i = 1, #compiled_title_patterns do
        local p = compiled_title_patterns[i]
        title = title:gsub(p[1], " "):gsub(p[2], ""):gsub(p[3], "")
    end

    title = title:gsub("[%p%c]", " ")
    title = title:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")

    -- Capitalize title words nicely
    title = title:gsub("(%a)([%w_']*)", function(first, rest)
        return first:upper() .. rest:lower()
    end)

    return {
        title = title,
        year = yr,
        season = season_num,
        ep = ep_num,
        is_ar = is_arabic_sub(no_ext)
    }
end

-- Format clean subtitle title dynamically based on source (zip, rar, 7z, or direct file)
local function format_sub_title(parsed, fallback, source_format)
    local lang_tag = parsed.is_ar and " [AR]" or ""
    local t = (parsed.title and #parsed.title > 0) and parsed.title or fallback:gsub("%.%w+$", "")

    local ep_part = ""
    if parsed.season and parsed.ep then
        ep_part = string.format(" - S%02dE%02d", parsed.season, math.floor(parsed.ep))
    elseif parsed.ep then
        ep_part = string.format(" - Ep %g", parsed.ep)
    elseif parsed.year then
        ep_part = string.format(" (%s)", parsed.year)
    end

    local prefix = "📄 "
    if source_format and archive_exts[source_format:lower()] then
        prefix = string.format("📦 %s > ", source_format:lower())
    end

    return string.format("%s%s%s%s", prefix, t, ep_part, lang_tag)
end

-- Ultra-fast Pure Lua ZIP Central Directory reader (0.1ms, zero subprocess overhead, cross-platform)
local function read_zip_entries_native(zip_path)
    local f = io.open(zip_path, "rb")
    if not f then return nil end

    local size = f:seek("end")
    if not size or size < 22 then
        f:close()
        return nil
    end

    local read_len = math.min(size, 65557)
    f:seek("set", size - read_len)
    local tail = f:read(read_len)
    if not tail then
        f:close()
        return nil
    end

    -- Locate End of Central Directory (EOCD) signature: 0x06054b50 ("PK\5\6")
    local eocd_pos = nil
    for i = #tail - 21, 1, -1 do
        if tail:byte(i) == 0x50 and tail:byte(i + 1) == 0x4b
           and tail:byte(i + 2) == 0x05 and tail:byte(i + 3) == 0x06 then
            eocd_pos = i
            break
        end
    end

    if not eocd_pos then
        f:close()
        return nil
    end

    local b1, b2, b3, b4 = tail:byte(eocd_pos + 12, eocd_pos + 15)
    local cd_size = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    local o1, o2, o3, o4 = tail:byte(eocd_pos + 16, eocd_pos + 19)
    local cd_offset = o1 + o2 * 256 + o3 * 65536 + o4 * 16777216

    if cd_offset == 0xFFFFFFFF or cd_size == 0xFFFFFFFF or cd_offset + cd_size > size then
        f:close()
        return nil
    end

    f:seek("set", cd_offset)
    local cd_data = f:read(cd_size)
    f:close()
    if not cd_data or #cd_data < cd_size then return nil end

    local entries = {}
    local pos = 1
    local len = #cd_data
    while pos + 45 <= len do
        if cd_data:byte(pos) ~= 0x50 or cd_data:byte(pos + 1) ~= 0x4b
           or cd_data:byte(pos + 2) ~= 0x01 or cd_data:byte(pos + 3) ~= 0x02 then
            break
        end
        local n1, n2 = cd_data:byte(pos + 28, pos + 29)
        local name_len = n1 + n2 * 256
        local e1, e2 = cd_data:byte(pos + 30, pos + 31)
        local extra_len = e1 + e2 * 256
        local c1, c2 = cd_data:byte(pos + 32, pos + 33)
        local comment_len = c1 + c2 * 256

        local name_start = pos + 46
        local name_end = name_start + name_len - 1
        if name_end > len then break end

        entries[#entries + 1] = cd_data:sub(name_start, name_end)
        pos = name_end + 1 + extra_len + comment_len
    end

    return entries
end

-- Cross-platform archive listing (Pure Lua for .zip, bsdtar/unzip/7z fallback for .rar/.7z/.tar)
local function list_archive_entries(archive_path)
    local ext = get_ext(archive_path)
    if ext == "zip" then
        local native_list = read_zip_entries_native(archive_path)
        if native_list and #native_list > 0 then
            return native_list
        end
    end

    local fallbacks = {
        { "tar", "-tf", archive_path },
        { "bsdtar", "-tf", archive_path },
        (ext == "zip") and { "unzip", "-Z1", archive_path } or nil,
        { "7z", "l", "-ba", "-slt", archive_path }
    }

    for _, args in ipairs(fallbacks) do
        if args then
            local res = utils.subprocess({ args = args, cancellable = false })
            if res and res.status == 0 and res.stdout and res.stdout ~= "" then
                local list = {}
                local is_7z = (args[1] == "7z")
                for line in res.stdout:gmatch("[^\r\n]+") do
                    if is_7z then
                        local p = line:match("^Path = (.+)$")
                        if p then list[#list + 1] = p end
                    else
                        list[#list + 1] = line
                    end
                end
                if #list > 0 then return list end
            end
        end
    end
    return nil
end

-- Inspect archive contents using native ZIP reader or cross-platform fallback
local function inspect_archive(archive_path)
    local raw_entries = list_archive_entries(archive_path)
    if not raw_entries then
        return nil, nil, nil
    end

    local subs = {}
    local vids = {}
    local inner_zips = {}

    for _, line in ipairs(raw_entries) do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if not line:match("[/\\]$") and not line:find("__MACOSX", 1, true) then
            local fname = line:match("([^/\\]+)$") or line
            if not fname:match("^%.%_") then
                local ext = get_ext(fname)
                if valid_sub_exts[ext] then
                    table.insert(subs, line)
                elseif archive_exts[ext] then
                    table.insert(inner_zips, line)
                elseif media_exts[ext] then
                    table.insert(vids, line)
                end
            end
        end
    end

    return subs, vids, inner_zips
end

-- Handle nested archives (e.g. .zip inside .zip)
local function handle_nested_archive(archive_path, inner_zips, current_vid_info)
    local chosen_zip = inner_zips[1]

    -- Match inner archive with current episode if possible
    if current_vid_info and (current_vid_info.ep or current_vid_info.season) then
        for _, z in ipairs(inner_zips) do
            local p = clean_title_and_ep(z)
            if (current_vid_info.ep and p.ep == current_vid_info.ep) or
               (current_vid_info.season and p.season == current_vid_info.season and p.ep == current_vid_info.ep) then
                chosen_zip = z
                break
            end
        end
    end

    local sys_temp = os.getenv("TEMP") or os.getenv("TMP") or os.getenv("TMPDIR") or "/tmp"
    local temp_base = utils.join_path(sys_temp, "mpv_cache/temp_subs")
    local is_windows = package.config:sub(1, 1) == "\\"
    local temp_info = utils.file_info(temp_base)
    if not (temp_info and temp_info.is_dir) then
        if is_windows then
            utils.subprocess({ args = { "cmd", "/c", "mkdir", temp_base:gsub("/", "\\") }, cancellable = false })
        else
            utils.subprocess({ args = { "mkdir", "-p", temp_base }, cancellable = false })
        end
    end

    -- Extract inner archive to temporary directory (try tar, bsdtar, unzip)
    local extracted_ok = false
    local extract_cmds = {
        { "tar", "-xf", archive_path, "-C", temp_base, chosen_zip },
        { "bsdtar", "-xf", archive_path, "-C", temp_base, chosen_zip },
        { "unzip", "-o", "-q", archive_path, chosen_zip, "-d", temp_base }
    }
    for _, cmd_args in ipairs(extract_cmds) do
        local res = utils.subprocess({ args = cmd_args, cancellable = false })
        if res and res.status == 0 then
            extracted_ok = true
            break
        end
    end
    if not extracted_ok then
        return nil
    end

    local extracted_zip = utils.join_path(temp_base, chosen_zip)
    local inner_ext = get_ext(chosen_zip)
    local subs, _, _ = inspect_archive(extracted_zip)
    if subs and #subs > 0 then
        local normalized = extracted_zip:gsub("\\", "/")
        local result = {}
        for _, s in ipairs(subs) do
            local parsed = clean_title_and_ep(s)
            table.insert(result, {
                url = string.format("archive://%s|%s", normalized, s),
                name = s:match("([^/\\]+)$") or s,
                parsed = parsed,
                title = format_sub_title(parsed, s, inner_ext),
                is_ar = parsed.is_ar
            })
        end
        return result
    end

    return nil
end

-- Clean up legacy drag_drop_playlists.json if present (playlist persistence is now handled by Statebox)
local state_dir = mp.command_native({"expand-path", "~~state/"}) or mp.command_native({"expand-path", "~~/"})
local legacy_s1 = utils.join_path(state_dir, "drag_drop_playlists.json")
local legacy_s2 = utils.join_path(mp.command_native({"expand-path", "~~/"}), "drag_drop_playlists.json")
if utils.file_info(legacy_s1) then os.remove(legacy_s1) end
if utils.file_info(legacy_s2) then os.remove(legacy_s2) end

-- Helper: Resolve dropped items including Windows .url, .website, .webloc, and URL descriptors
local function resolve_dropped_target(raw_file)
    if not raw_file or raw_file == "" then return nil end

    local clean = raw_file:gsub('^["\']+', ''):gsub('["\']+$', ''):gsub("^%s+", ""):gsub("%s+$", "")

    -- Direct magnet or web URL
    local magnet = clean:match("(magnet:%?.*)")
    if magnet then return magnet end
    if clean:find("^%a[%w.+-]-://") then return clean end

    local ext = get_ext(clean)
    -- Check if it is an Internet Shortcut file (.url, .website, .webloc, .desktop) or small temp descriptor
    local check_shortcut = (ext == "url" or ext == "website" or ext == "webloc" or ext == "desktop" or ext == "tmp" or ext == "")
    if check_shortcut then
        local info = utils.file_info(clean)
        if info and info.is_file and info.size and info.size < 8192 then
            local f = io.open(clean, "r")
            if f then
                local content = f:read("*all") or ""
                f:close()

                local target = content:match("[Uu][Rr][Ll]=([^\r\n]+)")
                if target and target ~= "" then
                    target = target:gsub('^["\']+', ''):gsub('["\']+$', ''):gsub("^%s+", ""):gsub("%s+$", "")
                    if target:find("^%a[%w.+-]-://") or target:find("^magnet:%?") then
                        return target
                    end
                end

                target = content:match("<string>(https?://[^<]+)</string>")
                if target and target ~= "" then
                    return target:gsub("^%s+", ""):gsub("%s+$", "")
                end

                target = content:match("^%s*URL=([^\r\n]+)") or content:match("\n%s*URL=([^\r\n]+)")
                if target and target ~= "" then
                    return target:gsub("^%s+", ""):gsub("%s+$", "")
                end
            end
        end
    end

    return clean
end

-- Parse .m3u / .m3u8 playlist file to extract clean entries and linked sub sources
local function parse_playlist_file(pl_path)
    if not pl_path or pl_path == "" then return nil end
    local clean = pl_path:gsub('^["\']+', ''):gsub('["\']+$', ''):gsub("^%s+", ""):gsub("%s+$", "")
    local info = utils.file_info(clean)
    if not info or info.is_dir or (info.size and info.size > 2 * 1024 * 1024) then
        return nil
    end

    local f = io.open(clean, "r")
    if not f then return nil end
    local content = f:read("*all") or ""
    f:close()
    if content == "" then return nil end

    -- Ignore HLS live stream manifests
    if content:find("#EXT%-X%-TARGETDURATION") or content:find("#EXT%-X%-STREAM%-INF") or content:find("#EXT%-X%-MEDIA%-SEQUENCE") then
        return nil
    end

    local dir, _ = utils.split_path(clean)
    local entries = {}
    local sub_source = content:match("#EXT%-X%-SUB%-SOURCE:([^\r\n]+)")
    if sub_source then
        sub_source = sub_source:gsub('^["\']+', ''):gsub('["\']+$', ''):gsub("^%s+", ""):gsub("%s+$", "")
        if not utils.file_info(sub_source) and dir then
            local rel = utils.join_path(dir, sub_source)
            if utils.file_info(rel) then sub_source = rel end
        end
    end

    -- Check if there is a subtitle archive in the playlist folder if no explicit sub source was given
    if (not sub_source or sub_source == "") and dir and utils.file_info(dir) then
        local files = utils.readdir(dir, "files") or {}
        for _, fn in ipairs(files) do
            local fl = fn:lower()
            if fl:find("%.zip$") or fl:find("%.rar$") or fl:find("%.7z$") then
                sub_source = utils.join_path(dir, fn):gsub("\\", "/")
                break
            end
        end
    end

    local has_torrents = false
    local pending_title = nil

    for raw_line in content:gmatch("[^\r\n]+") do
        local line = raw_line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" then
            if line:find("^#EXTINF:") then
                pending_title = line:match("^#EXTINF:[^,]*,(.*)$")
                if pending_title then
                    pending_title = pending_title:gsub("^%s+", ""):gsub("%s+$", "")
                end
            elseif not line:find("^#") then
                local pls_file = line:match("^[Ff]ile%d+%s*=%s*(.+)$")
                local target = pls_file and pls_file:gsub("^%s+", ""):gsub("%s+$", "") or line
                local mag = target:match("(magnet:%?.*)")
                if mag then
                    has_torrents = true
                    table.insert(entries, { url = mag, title = pending_title, is_torrent = true })
                elseif target:find("%.torrent$") or target:find("%.torrent[%?#]") then
                    has_torrents = true
                    local full_path = target
                    if not target:find("^%a[%w.+-]-://") and not target:find("^[/\\]") and not target:find("^%a:") then
                        full_path = dir and utils.join_path(dir, target) or target
                    end
                    table.insert(entries, { url = full_path, title = pending_title, is_torrent = true })
                elseif target:find("^%a[%w.+-]-://") then
                    table.insert(entries, { url = target, title = pending_title, is_torrent = false })
                else
                    local full_path = target
                    if not target:find("^[/\\]") and not target:find("^%a:") then
                        full_path = dir and utils.join_path(dir, target) or target
                    end
                    table.insert(entries, { url = full_path, title = pending_title, is_torrent = false })
                end
                pending_title = nil
            end
        end
    end

    return {
        entries = entries,
        sub_source = sub_source,
        has_torrents = has_torrents,
        dir = dir
    }
end

-- Main drag & drop observer
mp.observe_property("dropped-files", "native", function(_, val)
    if not val or not val.files or #val.files == 0 then return end

    local mode = get_drop_mode(val.action)
    local files = val.files
    local current_vid = mp.get_property("path")
    local is_playing = current_vid ~= nil and current_vid ~= ""

    local current_vid_info = nil
    if is_playing then
        local effective_name = get_effective_video_name()
        current_vid_info = clean_title_and_ep(effective_name or current_vid)
    end

    local subs_to_add = {}
    local sub_sources_to_record = {}
    local media_to_load = {}
    local custom_entry_titles = {}
    local is_single_playlist = false
	local single_pl_file = nil

    for _, raw_file in ipairs(files) do
        local file = resolve_dropped_target(raw_file) or raw_file
        local is_url = file:find("%a+://") ~= nil or file:find("magnet:%?") ~= nil
        local ext = get_ext(file)

        if is_url then
            table.insert(media_to_load, file)
        elseif playlist_exts[ext] then
            local pl = parse_playlist_file(file)
            if pl and pl.entries and #pl.entries > 0 then
                if #files == 1 then
                    is_single_playlist = true
                    single_pl_file = file
                end
                if pl.sub_source and pl.sub_source ~= "" then
                    table.insert(sub_sources_to_record, pl.sub_source:gsub("\\", "/"))
                end
                for _, item in ipairs(pl.entries) do
                    table.insert(media_to_load, item.url)
                    if item.title and item.title ~= "" then
                        custom_entry_titles[item.url] = item.title
                    end
                end
            else
                table.insert(media_to_load, file)
            end
        elseif archive_exts[ext] then
            local subs, vids, inner_zips = inspect_archive(file)
            if subs and #subs > 0 and (#vids == 0 or is_playing) then
                local normalized_zip = file:gsub("\\", "/")
                table.insert(sub_sources_to_record, normalized_zip)
                for _, s in ipairs(subs) do
                    local parsed = clean_title_and_ep(s)
                    table.insert(subs_to_add, {
                        url = string.format("archive://%s|%s", normalized_zip, s),
                        name = s:match("([^/\\]+)$") or s,
                        parsed = parsed,
                        title = format_sub_title(parsed, s, ext),
                        is_ar = parsed.is_ar
                    })
                end
            elseif inner_zips and #inner_zips > 0 and is_playing then
                -- Handle nested archive
                local nested_subs = handle_nested_archive(file, inner_zips, current_vid_info)
                if nested_subs then
                    for _, ns in ipairs(nested_subs) do
                        table.insert(subs_to_add, ns)
                    end
                end
            elseif vids and #vids > 0 then
                table.insert(media_to_load, file)
            else
                table.insert(media_to_load, file)
            end
        elseif valid_sub_exts[ext] then
            local fname = file:match("([^/\\]+)$") or file
            local parsed = clean_title_and_ep(fname)
            table.insert(sub_sources_to_record, file:gsub("\\", "/"))
            table.insert(subs_to_add, {
                url = file,
                name = fname,
                parsed = parsed,
                title = format_sub_title(parsed, fname, nil),
                is_ar = parsed.is_ar
            })
        else
            local f_info = utils.file_info(file)
            if f_info and f_info.is_dir and is_playing then
                local has_sub = false
                local entries = utils.readdir(file, "files")
                if entries then
                    for _, entry_name in ipairs(entries) do
                        local entry_ext = get_ext(entry_name)
                        if valid_sub_exts[entry_ext] or archive_exts[entry_ext] then
                            has_sub = true
                            break
                        end
                    end
                end
                if not has_sub then
                    local sub_dirs = utils.readdir(file, "dirs")
                    if sub_dirs then
                        for _, dname in ipairs(sub_dirs) do
                            local sub_entries = utils.readdir(utils.join_path(file, dname), "files")
                            if sub_entries then
                                for _, entry_name in ipairs(sub_entries) do
                                    local entry_ext = get_ext(entry_name)
                                    if valid_sub_exts[entry_ext] or archive_exts[entry_ext] then
                                        has_sub = true
                                        break
                                    end
                                end
                            end
                            if has_sub then break end
                        end
                    end
                end

                if has_sub then
                    table.insert(sub_sources_to_record, file:gsub("\\", "/"))
                    mp.commandv("script-message", "torrent-record-sub", file)
                else
                    table.insert(media_to_load, file)
                end
            else
                table.insert(media_to_load, file)
            end
        end
    end

    -- 1. Handle Subtitles
    if #subs_to_add > 0 then
        if is_playing or #media_to_load > 0 then
            -- Find best match for current episode / video
            local best_idx = 1
            if current_vid_info and (current_vid_info.ep or current_vid_info.season) then
                for i, item in ipairs(subs_to_add) do
                    local p = item.parsed
                    if p.ep and current_vid_info.ep and p.ep == current_vid_info.ep then
                        if p.is_ar then
                            best_idx = i
                            break
                        elseif best_idx == 1 then
                            best_idx = i
                        end
                    end
                end
            else
                for i, item in ipairs(subs_to_add) do
                    if item.is_ar then
                        best_idx = i
                        break
                    end
                end
            end

            for i, item in ipairs(subs_to_add) do
                local flag = (i == best_idx and #media_to_load == 0) and "select" or "auto"
                local lang_code = item.is_ar and "ara" or "eng"
                mp.commandv("sub-add", item.url, flag, item.title, lang_code)
            end

            -- Directly notify torrent-manager to remember the dropped ZIP/subtitle source
            for _, src in ipairs(sub_sources_to_record) do
                mp.commandv("script-message", "torrent-record-sub", src)
            end
        else
            mp.osd_message("Cannot load subtitles: No video is playing", 3)
        end
    end

    -- 2. Handle Media Files (Statebox handles natural sorting on REPLACE/QUEUE; bypassed on PLAY_NEXT)
    if #media_to_load > 0 then
        if mode == "REPLACE" then
            mp.commandv("script-message", "statebox-clear-pins")
            if is_single_playlist then
                if single_pl_file then
                    mp.commandv("script-message", "statebox-opened-playlist", single_pl_file)
                end
                mp.commandv("script-message", "statebox-skip-sort")
            end
            -- Sort initial batch so the very first episode starts playing immediately (skipped for ordered playlists)
            if #media_to_load > 1 and not is_single_playlist then
                sort_media_list(media_to_load)
            end
            for i, f in ipairs(media_to_load) do
                local act = (i == 1) and "replace" or "append"
                mp.commandv("loadfile", f, act)
            end
            refresh_magnet_titles(custom_entry_titles, media_to_load)

        elseif mode == "QUEUE" then
            -- Shift+Drop: append to playlist and let statebox's natural sorter organize the entire playlist
            for _, f in ipairs(media_to_load) do
                mp.commandv("loadfile", f, "append")
            end
            refresh_magnet_titles(custom_entry_titles, media_to_load)
            mp.osd_message(string.format("Added %d item(s) to Queue", #media_to_load), 2.5)

        elseif mode == "PLAY_NEXT" then
            -- Ctrl+Drop: Tell statebox to skip auto-sort & pin injected items so they stay in place
            if #media_to_load > 1 and not is_single_playlist then
                sort_media_list(media_to_load)
            end
            mp.commandv("script-message", "statebox-skip-sort")

            for _, f in ipairs(media_to_load) do
                mp.commandv("script-message", "statebox-pin-item", f)
                mp.commandv("loadfile", f, "append")
            end
            refresh_magnet_titles(custom_entry_titles, media_to_load)

            -- Immediate repositioning (no need to wait 0.35s since statebox sort is skipped)
            mp.add_timeout(0.05, function()
                local pl = mp.get_property_native("playlist") or {}
                local cur_idx = -1
                for i, item in ipairs(pl) do
                    if item.current then
                        cur_idx = i - 1
                        break
                    end
                end

                if cur_idx == -1 then
                    cur_idx = mp.get_property_number("playlist-pos", 0)
                end

                for k, target_file in ipairs(media_to_load) do
                    local from_idx = -1
                    for j = #pl, 1, -1 do
                        if pl[j].filename == target_file then
                            from_idx = j - 1
                            break
                        end
                    end

                    local desired_pos = cur_idx + k
                    if from_idx ~= -1 and from_idx ~= desired_pos and desired_pos <= #pl then
                        mp.commandv("playlist-move", from_idx, desired_pos)
                        local moved_item = table.remove(pl, from_idx + 1)
                        table.insert(pl, desired_pos + 1, moved_item)
                    end
                end
            end)

            local first_name = get_sortable_name(media_to_load[1])
            if #media_to_load == 1 then
                mp.osd_message("Play Next: " .. first_name, 2.5)
            else
                mp.osd_message(string.format("Play Next: %s (+%d items)", first_name, #media_to_load - 1), 2.5)
            end
        end
    end
end)
