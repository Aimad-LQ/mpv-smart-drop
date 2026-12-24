-- ==============================================================================
-- mpv-drag-drop.lua — Universal Smart Drag & Drop Handler for mpv
-- ------------------------------------------------------------------------------
-- Version     : 2.0.0 (SemVer: MAJOR.MINOR.PATCH)
-- Author      : Aimad-LQ (https://github.com/Aimad-LQ)
-- Target mpv  : v0.38.0+ (optimized for mpv v0.42.0+, compatible with older builds)
-- Platforms   : Windows, Linux, macOS
-- Integrations: Standalone by default; auto-detects uosc (v5+), optional hooks
--               for mpv-stbx (Statebox) and mpv-torr-stream when present.
-- ------------------------------------------------------------------------------
-- MIT License
--
-- Copyright (c) 2026 Aimad-LQ
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.
-- ==============================================================================
--
-- Features:
--   1. Smart Drop Modes:
--        - Normal Drop : Play immediately (replace playlist)
--        - Shift+Drop  : Queue (append-play to end of playlist)
--        - Ctrl+Drop   : Play Next (atomic insert-next in exact sorted order)
--        - Alt+Drop    : Attach dropped audio as external track over active video
--   2. Direct & Nested Subtitle Archives via archive:// (ZIP, RAR, 7Z, TAR):
--        - Pure Lua ZIP Central Directory parser (zero subprocess overhead)
--        - Cross-platform fallback chain: 7z, 7zz, tar, bsdtar, unzip
--        - Automatic cleanup of temporary extracted nested archives on shutdown
--   3. Smart Season/Episode & Language Matching:
--        - Automatically respects mpv's --slang (or custom preferred_langs)
--        - Matches both season and episode numbers; avoids flooding the subtitle
--          menu when dropping full-season subtitle packs
--        - Handles simultaneous Video + Subtitle drops cleanly via file-loaded
--   4. Dynamic Clean Track & Magnet Titles:
--        - Formats archive/file subtitle labels cleanly for OSD & uosc
--        - Decodes magnet:? dn= names for natural episode sorting & playlist display
--        - Resolves .url / .website / .webloc / .desktop shortcuts & .m3u/.pls lists
--   5. Seamless uosc & Ecosystem Integration:
--        - Auto-detects uosc via uosc-version; flashes UI elements and optionally
--          opens uosc/subtitles when multiple candidate subtitles are loaded
--        - Optional inter-script messaging for mpv-stbx and mpv-torr-stream
--
-- Public Properties & Messages:
--   Property       : user-data/mpv-drag-drop/version (string, e.g. "2.0.0")
--   Script Message : mpv-drag-drop-version (logs & displays script version on OSD)
--
-- Optional Configuration (script-opts/mpv-drag-drop.conf):
--   preferred_langs=                 # Comma-separated lang codes; empty = mpv slang
--   only_matching_episode_subs=yes   # Load only matching episode from season packs
--   audio_drop_as_track=no           # Attach audio on normal drop (no = Alt+Drop only)
--   uosc_integration=yes             # Flash uosc elements & open menus when present
--   uosc_open_sub_menu_on_multi=yes  # Auto-open uosc/subtitles on ambiguous drops
--   show_osd=yes                     # Display OSD feedback messages
--   osd_duration=2.5                 # OSD message duration in seconds
--   use_emojis=yes                   # Prefix titles with emojis (no = ASCII tags)
--   clean_temp_on_shutdown=yes       # Delete temp extracted nested archives on exit
--   companion_integrations=yes       # Emit optional mpv-stbx / torrent-manager hooks
-- ==============================================================================

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")
local opt = require("mp.options")

-- Localize hot standard library functions as upvalues for LuaJIT performance
local s_byte = string.byte
local s_char = string.char
local s_find = string.find
local s_format = string.format
local s_gmatch = string.gmatch
local s_gsub = string.gsub
local s_lower = string.lower
local s_match = string.match
local s_sub = string.sub
local s_upper = string.upper
local t_sort = table.sort
local m_floor = math.floor
local m_max = math.max
local m_min = math.min
local io_open = io.open
local os_getenv = os.getenv
local os_remove = os.remove
local tonumber = tonumber
local tostring = tostring
local next = next
local pcall = pcall
local type = type

-- ==============================================================================
-- 1. VERSIONING & METADATA (STRICT SEMVER)
-- ==============================================================================

local SCRIPT_NAME = "mpv-drag-drop"
local VERSION = { major = 2, minor = 0, patch = 0 }
local SCRIPT_VERSION = s_format("%d.%d.%d", VERSION.major, VERSION.minor, VERSION.patch)

mp.set_property("user-data/mpv-drag-drop/version", SCRIPT_VERSION)
msg.verbose(s_format("%s v%s initialized", SCRIPT_NAME, SCRIPT_VERSION))

-- ==============================================================================
-- 2. CONFIGURATION (script-opts/mpv-drag-drop.conf)
-- ==============================================================================

local opts = {
	preferred_langs = "",
	only_matching_episode_subs = true,
	audio_drop_as_track = false,
	uosc_integration = true,
	uosc_open_sub_menu_on_multi = true,
	show_osd = true,
	osd_duration = 2.5,
	use_emojis = true,
	clean_temp_on_shutdown = true,
	companion_integrations = true,
}

opt.read_options(opts, SCRIPT_NAME)

-- ==============================================================================
-- 3. RUNTIME STATE & ENVIRONMENT DETECTION
-- ==============================================================================

local is_windows = (mp.get_property("platform") == "windows") or (os_getenv("OS") == "Windows_NT")
local uosc_version = nil
local pending_subs = nil
local pending_subs_timer = nil
local extracted_temp_files = {}
local missing_bins = {}
local cached_pref_langs = nil

-- Detect uosc presence dynamically
mp.register_script_message("uosc-version", function(ver)
	uosc_version = ver
	msg.verbose("Detected uosc v" .. tostring(ver))
end)

-- Allow querying version via script-message
mp.register_script_message("mpv-drag-drop-version", function()
	local info = s_format("%s v%s", SCRIPT_NAME, SCRIPT_VERSION)
	if uosc_version then
		info = info .. " (uosc v" .. tostring(uosc_version) .. ")"
	end
	msg.info(info)
	if opts.show_osd then
		mp.osd_message(info, opts.osd_duration)
	end
end)

-- Disable mpv's built-in drag-and-drop so this script owns all drop events cleanly
mp.set_property_bool("input-builtin-drag-and-drop", false)

-- Windows FFI for accurate modifier key detection (Ctrl / Shift / Alt)
local user32 = nil
if is_windows then
	local ffi_ok, ffi = pcall(require, "ffi")
	if ffi_ok and ffi then
		pcall(function()
			ffi.cdef([[
				short GetAsyncKeyState(int vKey);
			]])
			user32 = ffi.load("user32")
		end)
	end
end

-- ==============================================================================
-- 4. EXTENSION TABLES & PRECOMPILED LANGUAGE PATTERNS
-- ==============================================================================

local valid_sub_exts = {
	srt = true,
	ass = true,
	ssa = true,
	vtt = true,
	sub = true,
	smi = true,
	sup = true,
	idx = true,
	lrc = true,
	mks = true,
	sbv = true,
	aqt = true,
	rt = true,
	ssf = true,
	usf = true,
}

local archive_exts = {
	zip = true,
	rar = true,
	["7z"] = true,
	tar = true,
}

local playlist_exts = {
	m3u = true,
	m3u8 = true,
	pls = true,
}

local video_exts = {
	mkv = true,
	mp4 = true,
	webm = true,
	avi = true,
	mov = true,
	flv = true,
	wmv = true,
	m4v = true,
	ts = true,
	m2ts = true,
	mpg = true,
	mpeg = true,
	vob = true,
	ogm = true,
	ogv = true,
	rm = true,
	rmvb = true,
	["3gp"] = true,
	asf = true,
	f4v = true,
	mp4v = true,
	y4m = true,
}

local audio_exts = {
	mp3 = true,
	flac = true,
	m4a = true,
	wav = true,
	aac = true,
	ogg = true,
	mka = true,
	opus = true,
	ac3 = true,
	eac3 = true,
	dts = true,
	wma = true,
	aiff = true,
	ape = true,
	alac = true,
	oga = true,
	spx = true,
	wv = true,
	tta = true,
	dsf = true,
}

local image_exts = {
	jpg = true,
	jpeg = true,
	png = true,
	webp = true,
	gif = true,
	bmp = true,
	tif = true,
	tiff = true,
	avif = true,
	jxl = true,
	apng = true,
	svg = true,
}

local shader_exts = {
	glsl = true,
	hook = true,
}

local ignored_sidecar_exts = {
	nfo = true,
	txt = true,
	sfv = true,
	md5 = true,
	sha1 = true,
	sha256 = true,
	ini = true,
	db = true,
	ds_store = true,
	log = true,
	pdf = true,
	exe = true,
	dll = true,
	bat = true,
	cmd = true,
	ps1 = true,
	sh = true,
	json = true,
	xml = true,
	md = true,
}

-- Canonical language definitions with precompiled Lua patterns (zero runtime concat/GC)
local lang_defs = {
	{ code = "ara", tag = "AR", aliases = { "ara", "ar" }, words = { "arabic", "ara" }, short = { "ar" } },
	{ code = "eng", tag = "EN", aliases = { "eng", "en" }, words = { "english", "eng" }, short = { "en" } },
	{
		code = "fre",
		tag = "FR",
		aliases = { "fre", "fra", "fr" },
		words = { "french", "francais", "fre", "fra" },
		short = { "fr" },
	},
	{ code = "spa", tag = "ES", aliases = { "spa", "es" }, words = { "spanish", "espanol", "spa" }, short = { "es" } },
	{
		code = "ger",
		tag = "DE",
		aliases = { "ger", "deu", "de" },
		words = { "german", "deutsch", "ger", "deu" },
		short = { "de" },
	},
	{
		code = "jpn",
		tag = "JP",
		aliases = { "jpn", "ja", "jp" },
		words = { "japanese", "jpn" },
		short = { "ja", "jp" },
	},
	{ code = "tur", tag = "TR", aliases = { "tur", "tr" }, words = { "turkish", "tur" }, short = { "tr" } },
	{ code = "rus", tag = "RU", aliases = { "rus", "ru" }, words = { "russian", "rus" }, short = { "ru" } },
	{ code = "por", tag = "PT", aliases = { "por", "pt" }, words = { "portuguese", "por", "ptbr" }, short = { "pt" } },
	{ code = "ita", tag = "IT", aliases = { "ita", "it" }, words = { "italian", "ita" }, short = { "it" } },
	{ code = "kor", tag = "KO", aliases = { "kor", "ko", "kr" }, words = { "korean", "kor" }, short = { "ko", "kr" } },
	{
		code = "chi",
		tag = "ZH",
		aliases = { "chi", "zho", "zh", "cn" },
		words = { "chinese", "chi", "zho", "chs", "cht" },
		short = { "zh", "cn" },
	},
}

local lang_alias_map = {}
local compiled_lang_matchers = {}

for i = 1, #lang_defs do
	local def = lang_defs[i]
	local patterns = {}
	for j = 1, #def.words do
		local w = def.words[j]
		patterns[#patterns + 1] = "[%.%_%-%[%(%s]" .. w .. "[%.%_%-%)%]%s]"
		patterns[#patterns + 1] = "[%.%_%-%[%(%s]" .. w .. "$"
		patterns[#patterns + 1] = "^" .. w .. "[%.%_%-%)%]%s]"
		patterns[#patterns + 1] = "^" .. w .. "$"
	end
	for j = 1, #def.short do
		local s = def.short[j]
		patterns[#patterns + 1] = "[%.%_%-%[%(%s]" .. s .. "[%.%_%-%)%]%s]"
		patterns[#patterns + 1] = "[%.%_%-%[%(%s]" .. s .. "$"
		patterns[#patterns + 1] = "%[" .. s .. "%]"
	end
	local matcher = { code = def.code, tag = def.tag, patterns = patterns }
	compiled_lang_matchers[#compiled_lang_matchers + 1] = matcher
	for j = 1, #def.aliases do
		lang_alias_map[def.aliases[j]] = matcher
	end
end

-- ==============================================================================
-- 5. GENERAL UTILITIES & SUBPROCESS WRAPPER
-- ==============================================================================

local function trim(s)
	return (s_gsub(s_gsub(s, "^%s+", ""), "%s+$", ""))
end

local function unquote_trim(s)
	return trim(s_gsub(s_gsub(s, "^[\"']+", ""), "[\"']+$", ""))
end

local function show_osd(text)
	if opts.show_osd and text and text ~= "" then
		mp.osd_message(text, opts.osd_duration)
	end
end

local function uosc_flash(elements)
	if opts.uosc_integration and uosc_version then
		mp.commandv("script-message-to", "uosc", "flash-elements", elements)
	end
end

local function is_torrent_session_active()
	if not opts.companion_integrations then
		return false
	end
	local uid = mp.get_property("user-data/torrent-manager/active-uid", "")
	return uid ~= nil and uid ~= ""
end

local function emit_companion_msg(...)
	if opts.companion_integrations then
		mp.commandv("script-message", ...)
	end
end

-- Modern non-deprecated subprocess helper
local function run_subprocess(args)
	return mp.command_native({
		name = "subprocess",
		args = args,
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	})
end

local function get_ext(filename)
	if not filename then
		return ""
	end
	local clean = s_match(filename, "^([^?#]+)") or filename
	local ext = s_match(clean, "%.([^%.]+)$")
	return ext and s_lower(ext) or ""
end

local function is_media_ext(ext)
	return video_exts[ext] or audio_exts[ext] or image_exts[ext]
end

local function is_playing_video()
	local path = mp.get_property("path")
	if not path or path == "" then
		return false
	end
	local tracks = mp.get_property_native("track-list") or {}
	for i = 1, #tracks do
		local t = tracks[i]
		if t.type == "video" and not t.albumart and not t.image then
			return true
		end
	end
	return false
end

-- Detect drop mode: REPLACE (default), QUEUE (Shift), PLAY_NEXT (Ctrl), and Alt flag
local function get_drop_mode(val_action)
	local is_ctrl = false
	local is_shift = false
	local is_alt = false

	if user32 then
		is_ctrl = (user32.GetAsyncKeyState(0x11) < 0) -- VK_CONTROL
		is_shift = (user32.GetAsyncKeyState(0x10) < 0) -- VK_SHIFT
		is_alt = (user32.GetAsyncKeyState(0x12) < 0) -- VK_MENU (Alt)
	end

	local mode = "REPLACE"
	if is_ctrl or val_action == "insert-next" then
		mode = "PLAY_NEXT"
	elseif is_shift or val_action == "append" then
		mode = "QUEUE"
	end

	return mode, is_alt
end

-- Extract clean sortable name (handles magnet links, URLs, and local files)
local function get_sortable_name(file)
	if s_find(file, "magnet:%?") then
		local dn = s_match(file, "[?&]dn=([^&]+)")
		if dn then
			dn = s_gsub(dn, "+", " ")
			dn = s_gsub(dn, "%%(%x%x)", function(h)
				return s_char(tonumber(h, 16))
			end)
			return dn
		end
	end
	local _, name = utils.split_path(file)
	return name or file
end

local function natural_sort_key(str)
	local name = get_sortable_name(str)
	local key = s_gsub(s_lower(name), "%d+", function(n)
		return s_format("%09d", tonumber(n))
	end)
	return (s_gsub(key, "[%p%s]", ""))
end

local function sort_media_list(list)
	local keys = {}
	for i = 1, #list do
		local item = list[i]
		if not keys[item] then
			keys[item] = natural_sort_key(item)
		end
	end
	t_sort(list, function(a, b)
		return keys[a] < keys[b]
	end)
end

-- Build preferred language rank map and primary language (cached; refreshed only when slang changes)
local function build_preferred_langs(slang_val)
	local raw = opts.preferred_langs
	local rank_map = {}
	local primary = nil
	local count = 0

	local function push_code(c)
		if not c then
			return
		end
		c = trim(s_lower(c))
		if c == "" then
			return
		end
		local entry = lang_alias_map[c]
		local norm = entry and entry.code or c
		if not rank_map[norm] then
			count = count + 1
			rank_map[norm] = count
			if count == 1 then
				primary = norm
			end
		end
	end

	if raw and raw ~= "" then
		for token in s_gmatch(raw, "[^,]+") do
			push_code(token)
		end
	else
		local slang = slang_val
		if slang == nil then
			slang = mp.get_property_native("slang")
		end
		if type(slang) == "table" then
			for i = 1, #slang do
				push_code(slang[i])
			end
		elseif type(slang) == "string" and slang ~= "" then
			for token in s_gmatch(slang, "[^,]+") do
				push_code(token)
			end
		end
	end

	return { ranks = rank_map, primary = primary }
end

mp.observe_property("slang", "native", function(_, val)
	cached_pref_langs = build_preferred_langs(val)
end)

local function get_preferred_langs()
	if not cached_pref_langs then
		cached_pref_langs = build_preferred_langs(nil)
	end
	return cached_pref_langs
end

-- Detect subtitle language using precompiled patterns; returns (lang_code, lang_tag, pref_rank)
local function detect_sub_language(name, pref_langs)
	local l = s_lower(name or "")
	local detected_code = nil
	local detected_tag = nil

	for i = 1, #compiled_lang_matchers do
		local m = compiled_lang_matchers[i]
		local pats = m.patterns
		for j = 1, #pats do
			if s_find(l, pats[j]) then
				detected_code = m.code
				detected_tag = m.tag
				break
			end
		end
		if detected_code then
			break
		end
	end

	local rank = 999
	if detected_code then
		if pref_langs and pref_langs.ranks[detected_code] then
			rank = pref_langs.ranks[detected_code]
		end
	elseif pref_langs and pref_langs.primary then
		detected_code = pref_langs.primary
		local entry = lang_alias_map[detected_code]
		detected_tag = entry and entry.tag or s_upper(detected_code)
		rank = 1.5 -- Slightly lower priority than an explicitly tagged primary language
	end

	return detected_code, detected_tag, rank
end

-- Refresh magnet link / custom playlist titles cleanly
local function refresh_playlist_titles(custom_titles, media_list)
	local has_custom = custom_titles and next(custom_titles) ~= nil
	local has_magnet = false
	if media_list then
		for i = 1, #media_list do
			if s_find(media_list[i], "magnet:%?") then
				has_magnet = true
				break
			end
		end
	end

	if not has_custom and not has_magnet then
		return
	end

	local mag_prefix = opts.use_emojis and "🧲 " or "[MAGNET] "

	mp.add_timeout(0.1, function()
		local pl = mp.get_property_native("playlist") or {}
		for i = 1, #pl do
			local item = pl[i]
			local fn = item.filename
			if fn then
				if custom_titles and custom_titles[fn] then
					local t = custom_titles[fn]
					if s_find(fn, "magnet:%?") and not s_find(t, mag_prefix, 1, true) then
						t = mag_prefix .. t
					end
					pcall(mp.set_property, "playlist/" .. (i - 1) .. "/title", t)
				elseif s_find(fn, "magnet:%?") and (not item.title or item.title == "") then
					local clean_name = get_sortable_name(fn)
					pcall(mp.set_property, "playlist/" .. (i - 1) .. "/title", mag_prefix .. clean_name)
				end
			end
		end
	end)
end

-- ==============================================================================
-- 6. TITLE, SEASON & EPISODE PARSER
-- ==============================================================================

local function get_effective_video_name()
	local pl_pos = mp.get_property_number("playlist-pos")
	if pl_pos and pl_pos >= 0 then
		local pl_title = mp.get_property("playlist/" .. tostring(pl_pos) .. "/title")
		if pl_title and pl_title ~= "" and not s_find(pl_title, "^https?://") then
			return pl_title
		end
	end
	local media_title = mp.get_property("media-title")
	if media_title and media_title ~= "" and not s_find(media_title, "^https?://") then
		return media_title
	end
	local filename = mp.get_property("filename")
	if filename and filename ~= "" and filename ~= "0" and not s_find(filename, "^https?://") then
		return filename
	end
	local path = mp.get_property("path")
	if path then
		local _, name = utils.split_path(path)
		return name or path
	end
	return nil
end

local clean_title_tags = {
	"2160p",
	"1080p",
	"720p",
	"480p",
	"4k",
	"uhd",
	"hdr10",
	"hdr",
	"dovi",
	"remux",
	"bluray",
	"blu%-ray",
	"bdrip",
	"brrip",
	"web%-?dl",
	"webrip",
	"web",
	"hdtv",
	"x264",
	"x265",
	"hevc",
	"h264",
	"avc",
	"10bit",
	"8bit",
	"aac",
	"dts",
	"ac3",
	"eac3",
	"truehd",
	"atmos",
	"flac",
	"arabic",
	"ara",
	"ar",
	"english",
	"eng",
	"en",
	"french",
	"fre",
	"fr",
	"spanish",
	"spa",
	"es",
	"german",
	"ger",
	"de",
	"sub",
	"subs",
}

local compiled_title_patterns = {}
for i = 1, #clean_title_tags do
	local t = clean_title_tags[i]
	compiled_title_patterns[i] = {
		"[%s%.%-_]" .. t .. "[%s%.%-_]",
		"[%s%.%-_]" .. t .. "$",
		"^" .. t .. "[%s%.%-_]",
	}
end

local function clean_title_and_ep(filename, pref_langs)
	if not filename then
		return { title = "", year = nil, season = nil, ep = nil, lang_code = nil, lang_tag = nil, lang_rank = 999 }
	end
	local no_ext = s_match(filename, "(.+)%.[^%.]+$") or filename

	-- Strip bracketed resolutions, bit depth, codecs, and CRC hashes before episode extraction
	local safe_name = no_ext
	if s_find(safe_name, "[", 1, true) then
		safe_name = s_gsub(safe_name, "%[[^%]]*1080[pPiI][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*720[pPiI][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*480[pPiI][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*2160[pPiI][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*4[kK][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[%d+[xX]%d+%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*10%s*[bB][iI][tT][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*8%s*[bB][iI][tT][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*[hHxX]%.?26[45][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*[hH][eE][vV][cC][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[[^%]]*[aA][vV][cC][^%]]*%]", " ")
		safe_name = s_gsub(safe_name, "%[%x%x%x%x%x%x%x%x%]", " ")
	end
	safe_name = s_gsub(safe_name, "(%W)1080[pPiI]", "%1 ")
	safe_name = s_gsub(safe_name, "(%W)720[pPiI]", "%1 ")
	safe_name = s_gsub(safe_name, "(%W)480[pPiI]", "%1 ")
	safe_name = s_gsub(safe_name, "(%W)2160[pPiI]", "%1 ")

	-- Detect Year (1900 - 2099)
	local yr = s_match(safe_name, "[%s%.%-_%[%]%(]+(19%d%d)[%s%.%-_%[%]%)%]]")
		or s_match(safe_name, "[%s%.%-_%[%]%(]+(20%d%d)[%s%.%-_%[%]%)%]]")
		or s_match(safe_name, "[%s%.%-_%[%]%(]+(19%d%d)$")
		or s_match(safe_name, "[%s%.%-_%[%]%(]+(20%d%d)$")
	local yr_num = yr and tonumber(yr) or nil

	-- Detect Season / Episode (S01E02 or 1x02)
	local s, e = s_match(safe_name, "[Ss](%d+)[Ee](%d+%.?%d*)")
	if not s then
		s, e = s_match(safe_name, "[%s%.%-_%[%(](%d+)[xX](%d+%.?%d*)[%s%.%-_%]%)%]]")
		if not s then
			s, e = s_match(safe_name, "[%s%.%-_%[%(](%d+)[xX](%d+%.?%d*)$")
		end
	end
	local season_num = s and tonumber(s) or nil
	local ep_num = e and tonumber(e) or nil

	if not ep_num then
		local ep_str = s_match(safe_name, "[Ee]pisode[ %._]*0*(%d+%.?%d*)")
			or s_match(safe_name, "[Ee]p%.?[ %._]*0*(%d+%.?%d*)")

		if not ep_str then
			for num_str in s_gmatch(safe_name, "%[%s*0*(%d+%.?%d*)[Vv]?%d*%s*%]") do
				local n = tonumber(num_str)
				if n and (not yr_num or n ~= yr_num) and n < 2000 then
					ep_str = num_str
					break
				end
			end
		end

		if not ep_str then
			local clean_outer = s_gsub(s_gsub(safe_name, "%b[]", " "), "%b()", " ")
			ep_str = s_match(clean_outer, "[%s%._]%-%s*0*(%d+%.?%d*)[Vv]?%d*[%s%._]")
				or s_match(clean_outer, "[%s%._]%-%s*0*(%d+%.?%d*)[Vv]?%d*$")
				or s_match(clean_outer, "[%s%._]0*(%d+%.?%d*)[Vv]?%d*[%s%._]")
				or s_match(clean_outer, "[%s%._]0*(%d+%.?%d*)[Vv]?%d*$")
				or s_match(clean_outer, "^0*(%d+%.?%d*)[Vv]?%d*$")
		end

		if ep_str then
			local n = tonumber(ep_str)
			if n and (not yr_num or n ~= yr_num) and n < 2000 then
				ep_num = n
			end
		end
	end

	-- Clean show title
	local title = s_gsub(safe_name, "^%s*%[[^%]]+%]%s*", "")
	title = s_gsub(title, "^%s*%([^%)]+%)%s*", "")
	title = s_gsub(title, "%b[]", " ")
	title = s_gsub(title, "%b()", " ")
	title = s_gsub(title, "[Ss]%d+[Ee]%d+.*", " ")
	title = s_gsub(title, "[Ee]pisode%s*%d+.*", " ")
	title = s_gsub(title, "[Ee]p%.?%s*%d+.*", " ")

	if yr then
		title = s_gsub(title, yr .. ".*", " ")
	end

	if ep_num then
		local ep_clean = s_format("%g", ep_num)
		title = s_gsub(title, "%-%s*0*" .. ep_clean .. "[Vv]?%d*.*", " ")
		title = s_gsub(title, "[%s%.%-_]0*" .. ep_clean .. "[Vv]?%d*.*", " ")
	end

	for i = 1, #compiled_title_patterns do
		local p = compiled_title_patterns[i]
		title = s_gsub(s_gsub(s_gsub(title, p[1], " "), p[2], ""), p[3], "")
	end

	title = s_gsub(title, "[%p%c]", " ")
	title = s_gsub(s_gsub(s_gsub(title, "%s+", " "), "^%s+", ""), "%s+$", "")

	title = s_gsub(title, "(%a)([%w_']*)", function(first, rest)
		return s_upper(first) .. s_lower(rest)
	end)

	local lang_code, lang_tag, lang_rank = detect_sub_language(no_ext, pref_langs)

	return {
		title = title,
		year = yr,
		season = season_num,
		ep = ep_num,
		lang_code = lang_code,
		lang_tag = lang_tag,
		lang_rank = lang_rank,
	}
end

local function format_sub_title(parsed, fallback, source_format)
	local lang_tag = (parsed.lang_tag and #parsed.lang_tag > 0) and (" [" .. parsed.lang_tag .. "]") or ""
	local t = (parsed.title and #parsed.title > 0) and parsed.title or s_gsub(fallback, "%.%w+$", "")

	local ep_part = ""
	if parsed.season and parsed.ep then
		ep_part = s_format(" - S%02dE%02d", parsed.season, m_floor(parsed.ep))
	elseif parsed.ep then
		ep_part = s_format(" - Ep %g", parsed.ep)
	elseif parsed.year then
		ep_part = s_format(" (%s)", parsed.year)
	end

	local prefix
	if source_format and archive_exts[s_lower(source_format)] then
		if opts.use_emojis then
			prefix = s_format("📦 %s > ", s_lower(source_format))
		else
			prefix = s_format("[%s] ", s_upper(source_format))
		end
	else
		prefix = opts.use_emojis and "📄 " or "[SUB] "
	end

	return s_format("%s%s%s%s", prefix, t, ep_part, lang_tag)
end

-- ==============================================================================
-- 7. ARCHIVE INSPECTION & NESTED EXTRACTION (PURE LUA ZIP + UNIVERSAL FALLBACK)
-- ==============================================================================

-- Ultra-fast Pure Lua ZIP Central Directory reader (0.1ms, zero subprocess overhead)
local function read_zip_entries_native(zip_path)
	local f = io_open(zip_path, "rb")
	if not f then
		return nil
	end

	local size = f:seek("end")
	if not size or size < 22 then
		f:close()
		return nil
	end

	local read_len = m_min(size, 65557)
	f:seek("set", size - read_len)
	local tail = f:read(read_len)
	if not tail then
		f:close()
		return nil
	end

	local eocd_pos = nil
	for i = #tail - 21, 1, -1 do
		if
			s_byte(tail, i) == 0x50
			and s_byte(tail, i + 1) == 0x4b
			and s_byte(tail, i + 2) == 0x05
			and s_byte(tail, i + 3) == 0x06
		then
			eocd_pos = i
			break
		end
	end

	if not eocd_pos then
		f:close()
		return nil
	end

	local b1, b2, b3, b4 = s_byte(tail, eocd_pos + 12, eocd_pos + 15)
	local cd_size = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
	local o1, o2, o3, o4 = s_byte(tail, eocd_pos + 16, eocd_pos + 19)
	local cd_offset = o1 + o2 * 256 + o3 * 65536 + o4 * 16777216

	if cd_offset == 0xFFFFFFFF or cd_size == 0xFFFFFFFF or cd_offset + cd_size > size then
		f:close()
		return nil
	end

	f:seek("set", cd_offset)
	local cd_data = f:read(cd_size)
	f:close()
	if not cd_data or #cd_data < cd_size then
		return nil
	end

	local entries = {}
	local pos = 1
	local len = #cd_data
	while pos + 45 <= len do
		if
			s_byte(cd_data, pos) ~= 0x50
			or s_byte(cd_data, pos + 1) ~= 0x4b
			or s_byte(cd_data, pos + 2) ~= 0x01
			or s_byte(cd_data, pos + 3) ~= 0x02
		then
			break
		end
		local n1, n2 = s_byte(cd_data, pos + 28, pos + 29)
		local name_len = n1 + n2 * 256
		local e1, e2 = s_byte(cd_data, pos + 30, pos + 31)
		local extra_len = e1 + e2 * 256
		local c1, c2 = s_byte(cd_data, pos + 32, pos + 33)
		local comment_len = c1 + c2 * 256

		local name_start = pos + 46
		local name_end = name_start + name_len - 1
		if name_end > len then
			break
		end

		entries[#entries + 1] = s_sub(cd_data, name_start, name_end)
		pos = name_end + 1 + extra_len + comment_len
	end

	return entries
end

-- Cross-platform archive listing (Pure Lua for .zip; 7z/7zz/tar/bsdtar/unzip fallback)
local function list_archive_entries(archive_path)
	local ext = get_ext(archive_path)
	if ext == "zip" then
		local native_list = read_zip_entries_native(archive_path)
		if native_list and #native_list > 0 then
			return native_list
		end
	end

	local fallbacks = {
		{ cmd = { "7z", "l", "-ba", "-slt", archive_path }, is_7z = true },
		{ cmd = { "7zz", "l", "-ba", "-slt", archive_path }, is_7z = true },
		{ cmd = { "tar", "-tf", archive_path }, is_7z = false },
		{ cmd = { "bsdtar", "-tf", archive_path }, is_7z = false },
	}
	if ext == "zip" then
		fallbacks[#fallbacks + 1] = { cmd = { "unzip", "-Z1", archive_path }, is_7z = false }
	end

	for i = 1, #fallbacks do
		local fb = fallbacks[i]
		local bin = fb.cmd[1]
		if not missing_bins[bin] then
			local res = run_subprocess(fb.cmd)
			if res and res.error_string == "init" then
				missing_bins[bin] = true
			elseif res and res.status == 0 and res.stdout and res.stdout ~= "" then
				local list = {}
				for line in s_gmatch(res.stdout, "[^\r\n]+") do
					if fb.is_7z then
						local p = s_match(line, "^Path = (.+)$")
						if p then
							list[#list + 1] = p
						end
					else
						list[#list + 1] = line
					end
				end
				if #list > 0 then
					return list
				end
			end
		end
	end
	return nil
end

local function inspect_archive(archive_path)
	local raw_entries = list_archive_entries(archive_path)
	if not raw_entries then
		return nil, nil, nil
	end

	local subs = {}
	local vids = {}
	local inner_zips = {}

	for i = 1, #raw_entries do
		local line = s_gsub(s_gsub(raw_entries[i], "^%s+", ""), "%s+$", "")
		if not s_match(line, "[/\\]$") and not s_find(line, "__MACOSX", 1, true) then
			local fname = s_match(line, "([^/\\]+)$") or line
			if not s_match(fname, "^%.%_") then
				local ext = get_ext(fname)
				if valid_sub_exts[ext] then
					subs[#subs + 1] = line
				elseif archive_exts[ext] then
					inner_zips[#inner_zips + 1] = line
				elseif is_media_ext(ext) then
					vids[#vids + 1] = line
				end
			end
		end
	end

	return subs, vids, inner_zips
end

local function get_temp_subs_dir()
	local sys_temp = os_getenv("TEMP") or os_getenv("TMP") or os_getenv("TMPDIR") or "/tmp"
	return utils.join_path(sys_temp, "mpv_cache/drag_drop_subs")
end

local function ensure_dir(path)
	local info = utils.file_info(path)
	if info and info.is_dir then
		return true
	end
	if is_windows then
		run_subprocess({ "cmd", "/c", "mkdir", (s_gsub(path, "/", "\\")) })
	else
		run_subprocess({ "mkdir", "-p", path })
	end
	info = utils.file_info(path)
	return info ~= nil and info.is_dir
end

local function append_archive_subs(dest, archive_path, sub_entries, fmt, pref_langs)
	local norm_arch = s_gsub(archive_path, "\\", "/")
	for i = 1, #sub_entries do
		local s = s_gsub(sub_entries[i], "\\", "/")
		local parsed = clean_title_and_ep(s, pref_langs)
		dest[#dest + 1] = {
			url = s_format("archive://%s|%s", norm_arch, s),
			parsed = parsed,
			title = format_sub_title(parsed, s, fmt),
		}
	end
end

local function handle_nested_archive(archive_path, inner_zips, current_vid_info, pref_langs)
	local chosen_zip = inner_zips[1]

	if current_vid_info and (current_vid_info.ep or current_vid_info.season) then
		local best_score = -1
		for i = 1, #inner_zips do
			local z = inner_zips[i]
			local p = clean_title_and_ep(z, pref_langs)
			local score = 0
			if current_vid_info.ep and p.ep == current_vid_info.ep then
				score = score + 10
				if current_vid_info.season and p.season then
					if p.season == current_vid_info.season then
						score = score + 20
					else
						score = -10
					end
				end
			end
			if score > best_score then
				best_score = score
				chosen_zip = z
			end
		end
	end

	local temp_base = get_temp_subs_dir()
	if not ensure_dir(temp_base) then
		return nil
	end

	local extract_cmds = {
		{ "7z", "x", "-y", "-o" .. temp_base, archive_path, chosen_zip },
		{ "7zz", "x", "-y", "-o" .. temp_base, archive_path, chosen_zip },
		{ "tar", "-xf", archive_path, "-C", temp_base, chosen_zip },
		{ "bsdtar", "-xf", archive_path, "-C", temp_base, chosen_zip },
		{ "unzip", "-o", "-q", archive_path, chosen_zip, "-d", temp_base },
	}

	local extracted_ok = false
	for i = 1, #extract_cmds do
		local cmd_args = extract_cmds[i]
		local bin = cmd_args[1]
		if not missing_bins[bin] then
			local res = run_subprocess(cmd_args)
			if res and res.error_string == "init" then
				missing_bins[bin] = true
			elseif res and res.status == 0 then
				extracted_ok = true
				break
			end
		end
	end
	if not extracted_ok then
		return nil
	end

	local extracted_zip = utils.join_path(temp_base, chosen_zip)
	if utils.file_info(extracted_zip) then
		extracted_temp_files[#extracted_temp_files + 1] = extracted_zip
	end

	local inner_ext = get_ext(chosen_zip)
	local subs = inspect_archive(extracted_zip)
	if subs and #subs > 0 then
		local result = {}
		append_archive_subs(result, extracted_zip, subs, inner_ext, pref_langs)
		return result
	end

	return nil
end

-- Clean up temporary extracted nested archives on mpv shutdown
mp.register_event("shutdown", function()
	if not opts.clean_temp_on_shutdown then
		return
	end
	for i = 1, #extracted_temp_files do
		pcall(os_remove, extracted_temp_files[i])
	end
end)

-- ==============================================================================
-- 8. SHORTCUT & PLAYLIST FILE RESOLVERS
-- ==============================================================================

local function resolve_dropped_target(raw_file)
	if not raw_file or raw_file == "" then
		return nil
	end

	local clean = unquote_trim(raw_file)

	local magnet = s_match(clean, "(magnet:%?.*)")
	if magnet then
		return magnet
	end
	if s_find(clean, "^%a[%w.+-]-://") then
		return clean
	end

	local ext = get_ext(clean)
	local check_shortcut = (
		ext == "url"
		or ext == "website"
		or ext == "webloc"
		or ext == "desktop"
		or ext == "tmp"
		or ext == ""
	)
	if check_shortcut then
		local info = utils.file_info(clean)
		if info and info.is_file and info.size and info.size < 8192 then
			local f = io_open(clean, "r")
			if f then
				local content = f:read("*all") or ""
				f:close()

				local target = s_match(content, "[Uu][Rr][Ll]=([^\r\n]+)")
				if target and target ~= "" then
					target = unquote_trim(target)
					if s_find(target, "^%a[%w.+-]-://") or s_find(target, "^magnet:%?") then
						return target
					end
				end

				target = s_match(content, "<string>(https?://[^<]+)</string>")
				if target and target ~= "" then
					return trim(target)
				end

				target = s_match(content, "^%s*URL=([^\r\n]+)") or s_match(content, "\n%s*URL=([^\r\n]+)")
				if target and target ~= "" then
					return trim(target)
				end
			end
		end
	end

	return clean
end

local function parse_playlist_file(pl_path)
	if not pl_path or pl_path == "" then
		return nil
	end
	local clean = unquote_trim(pl_path)
	local info = utils.file_info(clean)
	if not info or info.is_dir or (info.size and info.size > 2 * 1024 * 1024) then
		return nil
	end

	local f = io_open(clean, "r")
	if not f then
		return nil
	end
	local content = f:read("*all") or ""
	f:close()
	if content == "" then
		return nil
	end

	-- Ignore HLS live stream manifests
	if
		s_find(content, "#EXT%-X%-TARGETDURATION")
		or s_find(content, "#EXT%-X%-STREAM%-INF")
		or s_find(content, "#EXT%-X%-MEDIA%-SEQUENCE")
	then
		return nil
	end

	local dir = utils.split_path(clean)
	local entries = {}
	local sub_source = s_match(content, "#EXT%-X%-SUB%-SOURCE:([^\r\n]+)")
	if sub_source then
		sub_source = unquote_trim(sub_source)
		if not utils.file_info(sub_source) and dir then
			local rel = utils.join_path(dir, sub_source)
			if utils.file_info(rel) then
				sub_source = rel
			end
		end
	end

	if (not sub_source or sub_source == "") and dir and utils.file_info(dir) then
		local files = utils.readdir(dir, "files") or {}
		for i = 1, #files do
			local fl = s_lower(files[i])
			if s_find(fl, "%.zip$") or s_find(fl, "%.rar$") or s_find(fl, "%.7z$") then
				sub_source = s_gsub(utils.join_path(dir, files[i]), "\\", "/")
				break
			end
		end
	end

	local pending_title = nil
	for raw_line in s_gmatch(content, "[^\r\n]+") do
		local line = trim(raw_line)
		if line ~= "" then
			if s_find(line, "^#EXTINF:") then
				pending_title = s_match(line, "^#EXTINF:[^,]*,(.*)$")
				if pending_title then
					pending_title = trim(pending_title)
				end
			elseif not s_find(line, "^#") then
				local pls_file = s_match(line, "^[Ff]ile%d+%s*=%s*(.+)$")
				local target = pls_file and trim(pls_file) or line
				local mag = s_match(target, "(magnet:%?.*)")
				if mag then
					entries[#entries + 1] = { url = mag, title = pending_title }
				elseif s_find(target, "^%a[%w.+-]-://") then
					entries[#entries + 1] = { url = target, title = pending_title }
				else
					local full_path = target
					if not s_find(target, "^[/\\]") and not s_find(target, "^%a:") then
						full_path = dir and utils.join_path(dir, target) or target
					end
					entries[#entries + 1] = { url = full_path, title = pending_title }
				end
				pending_title = nil
			end
		end
	end

	return {
		entries = entries,
		sub_source = sub_source,
	}
end

-- ==============================================================================
-- 9. SUBTITLE SCORING, FILTERING & ATTACHMENT
-- ==============================================================================

-- Score a subtitle candidate against the active video (higher is better)
local function score_subtitle(item, vid_info)
	local p = item.parsed
	local score = 0
	local exact_ep_match = false

	if vid_info and vid_info.ep and p.ep then
		if p.ep == vid_info.ep then
			if vid_info.season and p.season then
				if p.season == vid_info.season then
					score = score + 100
					exact_ep_match = true
				else
					score = score - 50 -- Explicitly wrong season
				end
			else
				score = score + 80
				exact_ep_match = true
			end
		else
			score = score - 20 -- Different episode
		end
	end

	-- Language preference bonus (rank 1 = +25, rank 1.5 = +20, rank 2 = +15, etc.)
	if p.lang_rank and p.lang_rank < 999 then
		score = score + m_max(5, 35 - (p.lang_rank * 10))
	end

	return score, exact_ep_match
end

-- Attach subtitles cleanly (immediately if playing, or deferred after file-loaded)
local function apply_subtitles(subs_list, sub_sources, vid_info)
	if not subs_list or #subs_list == 0 then
		return
	end

	local scored = {}
	local exact_matches = {}
	for i = 1, #subs_list do
		local item = subs_list[i]
		local sc, is_exact = score_subtitle(item, vid_info)
		local entry = { item = item, score = sc, idx = i }
		scored[#scored + 1] = entry
		if is_exact then
			exact_matches[#exact_matches + 1] = entry
		end
	end

	-- If season pack has exact matches for the current episode, optionally load only those
	local to_load = scored
	if opts.only_matching_episode_subs and #exact_matches > 0 and #scored > #exact_matches then
		to_load = exact_matches
	end

	t_sort(to_load, function(a, b)
		if a.score ~= b.score then
			return a.score > b.score
		end
		return a.idx < b.idx
	end)

	-- Collect existing external subtitle paths to avoid duplicates
	local existing_subs = {}
	local tracks = mp.get_property_native("track-list") or {}
	for i = 1, #tracks do
		local t = tracks[i]
		if t.type == "sub" and t.external and t["external-filename"] then
			existing_subs[s_lower(s_gsub(t["external-filename"], "\\", "/"))] = true
		end
	end

	local added_count = 0
	local selected_title = nil

	for i = 1, #to_load do
		local item = to_load[i].item
		local norm_url = s_lower(s_gsub(item.url, "\\", "/"))
		if not existing_subs[norm_url] then
			local flag = (i == 1) and "select" or "auto"
			local lang_code = item.parsed.lang_code or ""
			if lang_code ~= "" then
				mp.commandv("sub-add", item.url, flag, item.title, lang_code)
			else
				mp.commandv("sub-add", item.url, flag, item.title)
			end
			existing_subs[norm_url] = true
			added_count = added_count + 1
			if i == 1 then
				selected_title = item.title
			end
		end
	end

	-- Notify optional companion torrent script to remember subtitle source
	if sub_sources then
		for i = 1, #sub_sources do
			emit_companion_msg("torrent-record-sub", sub_sources[i])
		end
	end

	if added_count > 0 then
		if added_count == 1 then
			show_osd("Subtitle: " .. (selected_title or "Loaded"))
		else
			show_osd(s_format("Subtitles (%d): %s", added_count, selected_title or "Loaded"))
		end
		uosc_flash("controls")

		-- Open uosc subtitle menu only when top candidates are genuinely tied/ambiguous
		if opts.uosc_integration and opts.uosc_open_sub_menu_on_multi and uosc_version then
			local top_tied = (#to_load > 1) and (to_load[1].score == to_load[2].score)
			if added_count > 1 and (top_tied or #exact_matches == 0) then
				mp.add_timeout(0.15, function()
					mp.command("script-binding uosc/subtitles")
				end)
			end
		end
	end
end

-- Attach deferred subtitles when a simultaneously dropped video finishes loading
mp.register_event("file-loaded", function()
	if not pending_subs then
		return
	end
	local job = pending_subs
	pending_subs = nil
	if pending_subs_timer then
		pending_subs_timer:kill()
		pending_subs_timer = nil
	end

	local pref_langs = get_preferred_langs()
	local effective_name = get_effective_video_name() or mp.get_property("path")
	local vid_info = clean_title_and_ep(effective_name, pref_langs)
	apply_subtitles(job.subs, job.sources, vid_info)
end)

-- ==============================================================================
-- 10. MAIN DRAG & DROP HANDLER
-- ==============================================================================

mp.observe_property("dropped-files", "native", function(_, val)
	if not val or not val.files or #val.files == 0 then
		return
	end

	local mode, is_alt = get_drop_mode(val.action)
	local files = val.files
	local current_vid = mp.get_property("path")
	local is_playing = current_vid ~= nil and current_vid ~= ""
	local playing_video = is_playing and is_playing_video()
	local torrent_active = is_torrent_session_active()
	local pref_langs = get_preferred_langs()

	local current_vid_info = nil
	if is_playing then
		local effective_name = get_effective_video_name()
		current_vid_info = clean_title_and_ep(effective_name or current_vid, pref_langs)
	end

	local subs_to_add = {}
	local sub_sources_to_record = {}
	local audio_tracks_to_add = {}
	local shaders_to_add = {}
	local media_to_load = {}
	local custom_entry_titles = {}
	local is_single_playlist = false
	local single_pl_file = nil

	for idx = 1, #files do
		local raw_file = files[idx]
		local file = resolve_dropped_target(raw_file) or raw_file
		local is_url = s_find(file, "%a+://") ~= nil or s_find(file, "magnet:%?") ~= nil
		local ext = get_ext(file)

		if is_url then
			media_to_load[#media_to_load + 1] = file
		elseif playlist_exts[ext] then
			local pl = parse_playlist_file(file)
			if pl and pl.entries and #pl.entries > 0 then
				if #files == 1 then
					is_single_playlist = true
					single_pl_file = file
				end
				if pl.sub_source and pl.sub_source ~= "" then
					sub_sources_to_record[#sub_sources_to_record + 1] = s_gsub(pl.sub_source, "\\", "/")
				end
				for i = 1, #pl.entries do
					local item = pl.entries[i]
					media_to_load[#media_to_load + 1] = item.url
					if item.title and item.title ~= "" then
						custom_entry_titles[item.url] = item.title
					end
				end
			else
				media_to_load[#media_to_load + 1] = file
			end
		elseif archive_exts[ext] then
			local subs, vids, inner_zips = inspect_archive(file)
			local has_vids = vids and #vids > 0
			if subs and #subs > 0 and not has_vids then
				sub_sources_to_record[#sub_sources_to_record + 1] = s_gsub(file, "\\", "/")
				append_archive_subs(subs_to_add, file, subs, ext, pref_langs)
			elseif inner_zips and #inner_zips > 0 and not has_vids and is_playing then
				local nested_subs = handle_nested_archive(file, inner_zips, current_vid_info, pref_langs)
				if nested_subs then
					for i = 1, #nested_subs do
						subs_to_add[#subs_to_add + 1] = nested_subs[i]
					end
				end
			else
				media_to_load[#media_to_load + 1] = file
			end
		elseif valid_sub_exts[ext] then
			local fname = s_match(file, "([^/\\]+)$") or file
			local parsed = clean_title_and_ep(fname, pref_langs)
			sub_sources_to_record[#sub_sources_to_record + 1] = s_gsub(file, "\\", "/")
			subs_to_add[#subs_to_add + 1] = {
				url = file,
				parsed = parsed,
				title = format_sub_title(parsed, fname, nil),
			}
		elseif shader_exts[ext] then
			shaders_to_add[#shaders_to_add + 1] = file
		elseif audio_exts[ext] and playing_video and mode == "REPLACE" and (opts.audio_drop_as_track or is_alt) then
			audio_tracks_to_add[#audio_tracks_to_add + 1] = file
		elseif not ignored_sidecar_exts[ext] then
			local f_info = utils.file_info(file)
			if f_info and f_info.is_dir and is_playing then
				local folder_has_media = false
				local folder_subs = {}
				local function scan_sub_dir(dir_path)
					local entries = utils.readdir(dir_path, "files")
					if not entries then
						return
					end
					for i = 1, #entries do
						local entry_name = entries[i]
						local entry_ext = get_ext(entry_name)
						local full_entry = utils.join_path(dir_path, entry_name)
						if
							is_media_ext(entry_ext)
							or entry_ext == "cbz"
							or entry_ext == "cbr"
							or entry_ext == "iso"
						then
							folder_has_media = true
							return
						elseif valid_sub_exts[entry_ext] then
							local parsed = clean_title_and_ep(entry_name, pref_langs)
							folder_subs[#folder_subs + 1] = {
								url = full_entry,
								parsed = parsed,
								title = format_sub_title(parsed, entry_name, nil),
							}
						elseif archive_exts[entry_ext] then
							local arch_subs, arch_vids = inspect_archive(full_entry)
							if arch_vids and #arch_vids > 0 then
								folder_has_media = true
								return
							elseif arch_subs and #arch_subs > 0 then
								append_archive_subs(folder_subs, full_entry, arch_subs, entry_ext, pref_langs)
							end
						end
					end
				end

				scan_sub_dir(file)
				if not folder_has_media then
					local sub_dirs = utils.readdir(file, "dirs")
					if sub_dirs then
						for i = 1, #sub_dirs do
							scan_sub_dir(utils.join_path(file, sub_dirs[i]))
							if folder_has_media then
								break
							end
						end
					end
				end

				if not folder_has_media and #folder_subs > 0 then
					for i = 1, #folder_subs do
						subs_to_add[#subs_to_add + 1] = folder_subs[i]
					end
					sub_sources_to_record[#sub_sources_to_record + 1] = s_gsub(file, "\\", "/")
				else
					media_to_load[#media_to_load + 1] = file
				end
			else
				media_to_load[#media_to_load + 1] = file
			end
		end
	end

	-- 0. Handle GLSL Shaders (deduplicated against currently active shaders)
	if #shaders_to_add > 0 then
		local existing_shaders = {}
		local cur_shaders = mp.get_property_native("glsl-shaders") or {}
		for i = 1, #cur_shaders do
			existing_shaders[s_lower(s_gsub(cur_shaders[i], "\\", "/"))] = true
		end
		local added = 0
		local first_added = nil
		for i = 1, #shaders_to_add do
			local sh = shaders_to_add[i]
			local norm = s_lower(s_gsub(sh, "\\", "/"))
			if not existing_shaders[norm] then
				mp.commandv("change-list", "glsl-shaders", "append", sh)
				existing_shaders[norm] = true
				added = added + 1
				if not first_added then
					first_added = sh
				end
			end
		end
		if added > 0 then
			local disp = get_sortable_name(first_added)
			show_osd(added == 1 and ("Shader Added: " .. disp) or s_format("Shaders Added (%d): %s", added, disp))
			uosc_flash("controls")
		end
	end

	-- 1. Handle External Audio Tracks (deduplicated; skipped if mpv-torr-stream handles active torrent audio)
	if #audio_tracks_to_add > 0 and not torrent_active then
		local existing_audio = {}
		local tracks = mp.get_property_native("track-list") or {}
		for i = 1, #tracks do
			local t = tracks[i]
			if t.type == "audio" and t.external and t["external-filename"] then
				existing_audio[s_lower(s_gsub(t["external-filename"], "\\", "/"))] = t.id
			end
		end
		local added = 0
		local first_added = nil
		for i = 1, #audio_tracks_to_add do
			local af = audio_tracks_to_add[i]
			local norm = s_lower(s_gsub(af, "\\", "/"))
			local existing_id = existing_audio[norm]
			if existing_id then
				if i == 1 and type(existing_id) == "number" then
					mp.set_property_number("aid", existing_id)
				end
			else
				mp.commandv("audio-add", af, (i == 1) and "select" or "auto")
				existing_audio[norm] = true
				added = added + 1
				if not first_added then
					first_added = af
				end
			end
		end
		if added > 0 then
			local disp = get_sortable_name(first_added)
			show_osd(added == 1 and ("Audio Track: " .. disp) or s_format("Audio Tracks (%d): %s", added, disp))
			uosc_flash("controls")
		end
	end

	-- 2. Handle Subtitles
	if #subs_to_add > 0 then
		if #media_to_load > 0 and (mode == "REPLACE" or not is_playing) then
			-- Defer subtitle loading until the newly dropped video fires file-loaded
			pending_subs = { subs = subs_to_add, sources = sub_sources_to_record }
			if pending_subs_timer then
				pending_subs_timer:kill()
			end
			pending_subs_timer = mp.add_timeout(15, function()
				pending_subs = nil
				pending_subs_timer = nil
			end)
		elseif is_playing then
			apply_subtitles(subs_to_add, sub_sources_to_record, current_vid_info)
		else
			show_osd("Cannot load subtitles: No video is playing")
		end
	end

	-- 3. Handle Media Files
	if #media_to_load > 0 then
		if mode == "REPLACE" then
			emit_companion_msg("statebox-clear-pins")
			if is_single_playlist then
				if single_pl_file then
					emit_companion_msg("statebox-opened-playlist", single_pl_file)
				end
				emit_companion_msg("statebox-skip-sort")
			end
			if #media_to_load > 1 and not is_single_playlist then
				sort_media_list(media_to_load)
			end
			for i = 1, #media_to_load do
				local act = (i == 1) and "replace" or "append"
				mp.commandv("loadfile", media_to_load[i], act)
			end
			refresh_playlist_titles(custom_entry_titles, media_to_load)
		elseif mode == "QUEUE" then
			if #media_to_load > 1 and not is_single_playlist then
				sort_media_list(media_to_load)
			end
			local existing_pl = {}
			local pl = mp.get_property_native("playlist") or {}
			for i = 1, #pl do
				if pl[i].filename then
					existing_pl[s_lower(s_gsub(pl[i].filename, "\\", "/"))] = true
				end
			end
			local queued_count = 0
			for i = 1, #media_to_load do
				local f = media_to_load[i]
				local norm = s_lower(s_gsub(f, "\\", "/"))
				if not existing_pl[norm] then
					local act = (queued_count == 0) and "append-play" or "append"
					mp.commandv("loadfile", f, act)
					existing_pl[norm] = true
					queued_count = queued_count + 1
				end
			end
			if queued_count > 0 then
				refresh_playlist_titles(custom_entry_titles, media_to_load)
				show_osd(s_format("Added %d item(s) to Queue", queued_count))
				uosc_flash("controls")
			else
				show_osd("Already in Queue")
			end
		elseif mode == "PLAY_NEXT" then
			if #media_to_load > 1 and not is_single_playlist then
				sort_media_list(media_to_load)
			end
			emit_companion_msg("statebox-skip-sort")

			if not is_playing then
				for i = 1, #media_to_load do
					local f = media_to_load[i]
					emit_companion_msg("statebox-pin-item", f)
					local act = (i == 1) and "replace" or "append"
					mp.commandv("loadfile", f, act)
				end
			else
				-- Insert in reverse order using native insert-next so items land in exact
				-- sorted order immediately after the current item (atomic, zero timers)
				for i = #media_to_load, 1, -1 do
					local f = media_to_load[i]
					emit_companion_msg("statebox-pin-item", f)
					mp.commandv("loadfile", f, "insert-next")
				end
			end
			refresh_playlist_titles(custom_entry_titles, media_to_load)

			local first_name = get_sortable_name(media_to_load[1])
			if #media_to_load == 1 then
				show_osd("Play Next: " .. first_name)
			else
				show_osd(s_format("Play Next: %s (+%d items)", first_name, #media_to_load - 1))
			end
			uosc_flash("controls")
		end
	end
end)
